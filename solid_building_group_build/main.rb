# frozen_string_literal: true

require 'sketchup.rb'
require 'json'
require 'cgi'
require_relative 'release_state'
release_boot = SolidBuildingGroupBuild::ReleaseState.capture_boot(File.dirname(__dir__))
raise LoadError, release_boot[:state][:issues].join("\n") unless release_boot[:state][:status] == :verified
require_relative 'building_context'
require_relative 'ai_workflow_controller'
require_relative 'window_layout_editor'
require_relative 'window_editor'
require_relative 'draw_wall_tool'
require_relative 'tool_palette'
require File.join(File.dirname(__FILE__), 'catalogue')
require File.join(File.dirname(__FILE__), 'generators')
require_relative 'timber_glazed_entry'
require_relative 'wall_junctions'
require_relative 'wall_edit_tools'
require_relative 'project_orientation'
require_relative 'tag_migration'
require_relative 'project_upgrade'
require File.join(File.dirname(__FILE__), 'hip_roof')
require_relative 'gable_roof'
require_relative 'compound_roof'
require File.join(File.dirname(__FILE__), 'qa')
require File.join(File.dirname(__FILE__), 'library_adapter')
require_relative 'flashings'
require_relative 'wall_library'
require_relative 'roof_library'
require_relative 'ai_collaboration'

module SolidBuildingGroupBuild
  extend self

  ICON_DIR = File.join(__dir__, 'icons').freeze unless const_defined?(:ICON_DIR)

  def add_menu_command(menu, title, icon_name, &block)
    command = UI::Command.new(title, &block)
    icon_path = File.join(ICON_DIR, icon_name)
    command.tooltip = title
    command.status_bar_text = title
    command.menu_text = title
    command.small_icon = icon_path
    command.large_icon = icon_path
    menu.add_item(command)
    (@menu_commands ||= []) << command
    @menu_icon_toolbar ||= UI::Toolbar.new('SBG Menu Details')
    @menu_icon_toolbar.add_item(command)
    @menu_icon_toolbar.hide
    command
  end

  WALL_TYPE_TO_PROFILE = {
    'Double Brick Cavity' => 'Double brick cavity - SBG',
    'Solid Double Masonry' => 'Solid double masonry - SBG',
    'Single Masonry' => 'Single masonry - SBG',
    'Masonry Veneer' => 'Brick veneer - NSW',
    'Bagged Brick Veneer' => 'Bagged brick veneer - NSW',
    'Cladding' => 'Cladding - NSW',
    'Internal Only' => 'Internal timber frame - NSW'
  }.freeze
  WINDOW_TYPES = Catalogue::WINDOW_FAMILIES.keys.join('|').freeze
  DOOR_FAMILIES = Catalogue::DOOR_FAMILY_LIBRARY.each_with_object({}) do |(type, details), groups|
    groups[details[:class]] ||= []
    groups[details[:class]] << type
  end.freeze

  def selected_sbg_group(kind)
    Sketchup.active_model.selection.grep(Sketchup::Group).find { |group| group.get_attribute(Generators::DICTIONARY, 'kind') == kind }
  end

  def with_operation(name)
    model = Sketchup.active_model
    context = BuildingContext.current(model, require_unit: false)
    before = model.entities.to_a.map(&:persistent_id)
    selected = model.selection.to_a.map { |entity| [entity, entity.get_attribute(BuildingContext::D, 'kind'), BuildingContext.inherited(model, entity)] }
    model.start_operation(name, true)
    result = yield model
    model.entities.each do |entity|
      next if before.include?(entity.persistent_id)
      kind = entity.get_attribute(BuildingContext::D, 'kind')
      replaced = selected.select { |old, old_kind, _saved| !old.valid? && old_kind == kind }
      saved = replaced.length == 1 ? replaced.first.last : context
      inherited = BuildingContext.inherited(model, entity).reject { |_key, value| value.nil? }
      saved = (saved || {}).merge(inherited) unless inherited.empty?
      BuildingContext.current(model) if kind && context && replaced.empty?
      BuildingContext.stamp(entity, saved)
    end
    model.commit_operation
    result
  rescue StandardError => error
    model.abort_operation if model
    UI.messagebox("Solid Building Group Build: #{error.message}")
  end

  def build_wall
    input = MeasurementUnits.inputbox(['Wall profile', 'Wall height (mm)', 'External face'], [Catalogue.walls.keys.first, 2700, 'Left'], [Catalogue.walls.keys.join('|'), '', 'Left|Right'], 'Solid Building Group continuous wall', lengths: [1])
    return unless input
    with_operation('Solid Building Group continuous wall') do |model|
      wall=Generators.create_wall(model, input[0], input[1].to_f, input[2])
      WallJunctions.resolve(model)
      wall
    end
  end

  def insert_fixed_window(segment_index = nil)
    return ToolPalette.insert(:window) if segment_index.nil?
    wall = Sketchup.active_model.selection.grep(Sketchup::Group).find { |group| group.get_attribute(Generators::DICTIONARY, 'kind') == 'wall' }
    unless wall
      return ToolPalette.insert(:window)
    end
    fields = ['Window family', 'Width (mm)', 'Height (mm)', 'Sill height (mm)', 'Wall segment (zero based)', 'Offset from segment start (mm, blank centres)', 'Label', 'Frame type', 'Opening shape', 'Frame width (mm)', 'Frame depth (mm)', 'Glazing', 'Recess from frame face (mm)', 'Include lintel']
    defaults = ['fixed', 1200, 1200, 900, 0, '', 'W1', 'aluminium', 'square', 45, 90, 'single', 0, true]
    defaults[4] = segment_index || 0
    defaults[13] = Generators.opening_lintel_default(SegmentWalls.parameters(wall, defaults[4]), true)
    lists = [WINDOW_TYPES, '', '', '', '', '', '', 'aluminium|timber|uPVC|steel', 'square|raked|arched|round|gable|skillion|corner', '', '', 'single|double|tinted', '', 'true|false']
    input = MeasurementUnits.inputbox(fields, defaults, lists, 'Solid Building Group window', lengths: [1,2,3,5,9,10,12])
    return unless input
    offset = input[5].to_s.strip.empty? ? nil : input[5].to_f
    options = { 'window_type' => input[0], 'label' => input[6], 'frame_type' => input[7], 'shape' => input[8], 'frame_width_mm' => input[9].to_f, 'frame_depth_mm' => input[10].to_f, 'glazing' => input[11], 'recess_mm' => input[12].to_f, 'has_lintel' => input[13].to_s == 'true' }
    with_operation('Solid Building Group window') { |model| Generators.insert_window(model, wall, input[1].to_f, input[2].to_f, input[3].to_f, segment_index: input[4].to_i, offset_mm: offset, options: options) }
  end

  def configure_selected_wall
    return Sketchup.active_model.select_tool(ToolPalette::WallPicker.new(:edit))
    wall = selected_sbg_group('wall')
    unless wall
      UI.messagebox('Solid Building Group Build: Select one SBG wall first.')
      return
    end
    profile_name = wall.get_attribute(Generators::DICTIONARY, 'profile')
    parameters = Generators.wall_parameters(wall, profile_name)
    current_type = WALL_TYPE_TO_PROFILE.key(profile_name) || 'Masonry Veneer'
    external_categories = current_type == 'Internal Only' ? [] : %w[Masonry Cladding]
    lining_choices = LibraryAdapter::INTERNAL_LINING_CHOICES.to_h { |name| [name, nil] }
    external_choices = current_type == 'Internal Only' ? lining_choices : LibraryAdapter.texture_choices(external_categories)
    framing_choices = LibraryAdapter.texture_choices(target: 'wall.framing')
    external_default = external_choices.key(LibraryAdapter.texture_record(parameters['external_finish_material_id'])) || parameters['external_finish_material_name'] || external_choices.keys.first || ''
    external_default = external_choices.keys.first unless external_choices.key?(external_default)
    lining_default = lining_choices.key(LibraryAdapter.texture_record(parameters['internal_lining_material_id'])) || parameters['internal_lining_material_name'] || lining_choices.keys.first || ''
    lining_default = lining_choices.keys.first unless lining_choices.key?(lining_default)
    framing_default = framing_choices.key(LibraryAdapter.framing_record(parameters)) || '90x45 Timber Structural'
    show_wall_editor_dialog(wall, parameters, current_type, external_choices, lining_choices, framing_choices, external_default, lining_default, framing_default)
    return
    fields = ['Wall height (mm)', 'Header height (mm)', 'Wall type', 'External face', 'Cavity (mm)', 'Load bearing', 'Wall shape', 'Frame type', 'Framing material', 'Stud size', 'Stud spacing (mm)', 'Nog spacing (mm)', 'Top plates', 'External material', 'Internal lining', 'External face extend below base (mm)', 'External face extend above wall top (mm)']
    defaults = [parameters['wall_height_mm'], parameters['header_height_mm'] || 2100, current_type, parameters['external_side'], parameters['external_cavity_mm'], parameters['load_bearing'] || 'Yes (Floor Load & Roof Load)', parameters['top_profile'] || 'standard', parameters['frame_type'], framing_default, "#{parameters['stud_depth_mm']}x#{parameters['stud_width_mm']}", parameters['stud_spacing_mm'], parameters['nog_spacing_mm'], parameters['top_plate_count'], external_default, lining_default, parameters['external_finish_down_mm'] || 0, parameters['external_finish_up_mm'] || 0]
    lists = ['', '', WALL_TYPE_TO_PROFILE.keys.join('|'), 'Left|Right', '', 'Yes (Floor Load & Roof Load)|No', 'standard|skillion_left|skillion_right|gable', 'timber|steel', framing_choices.keys.join('|'), '90x45|140x35|70x45', '', '', '2|1', external_choices.keys.join('|'), lining_choices.keys.join('|'), '', '']
    input = MeasurementUnits.inputbox(fields, defaults, lists, 'Solid Building Group — Edit selected wall', lengths: [0,1,4,10,11,15,16])
    return unless input
    values = fields.zip(input).to_h
    pitch = parameters['top_profile_pitch_degrees'] || 5
    unless %w[standard flat].include?(values['Wall shape'])
      pitch_input = UI.inputbox(['Wall pitch (degrees)'], [pitch], 'Solid Building Group — Wall pitch')
      return unless pitch_input
      pitch = pitch_input.first.to_f
    end
    profile = WALL_TYPE_TO_PROFILE.fetch(values['Wall type'])
    stud_depth, stud_width = values['Stud size'].split('x').map(&:to_f)
    parameters.merge!(
      'profile_name' => profile, 'wall_height_mm' => values['Wall height (mm)'].to_f,
      'header_height_mm' => values['Header height (mm)'].to_f, 'construction_type' => values['Wall type'].downcase.tr(' ', '_'),
      'external_side' => values['External face'], 'external_cavity_mm' => values['Cavity (mm)'].to_f,
      'load_bearing' => values['Load bearing'], 'top_profile' => values['Wall shape'], 'top_profile_pitch_degrees' => pitch,
      'frame_type' => values['Frame type'], 'stud_depth_mm' => stud_depth, 'stud_width_mm' => stud_width,
      'stud_spacing_mm' => values['Stud spacing (mm)'].to_f, 'nog_spacing_mm' => values['Nog spacing (mm)'].to_f,
      'top_plate_count' => values['Top plates'].to_i, 'framing_material_id' => framing_choices[values['Framing material']].to_h['id'],
      'external_finish_material_id' => external_choices[values['External material']].to_h['id'], 'external_finish_material_name' => values['External material'],
      'internal_lining_material_id' => lining_choices[values['Internal lining']].to_h['id'], 'internal_lining_material_name' => values['Internal lining'],
      'external_finish_down_mm' => values['External face extend below base (mm)'].to_f,
      'external_finish_up_mm' => values['External face extend above wall top (mm)'].to_f
    )
    wall.set_attribute(Generators::DICTIONARY, 'profile', profile)
    wall.set_attribute(Generators::DICTIONARY, 'height_mm', parameters['wall_height_mm'])
    wall.set_attribute(Generators::DICTIONARY, 'external_side', parameters['external_side'])
    wall.set_attribute(Generators::DICTIONARY, 'thickness_mm', Catalogue.walls.fetch(profile)[:thickness].to_mm)
    with_operation('Configure Solid Building Group wall') do |model|
      Generators.store_wall_parameters(wall, parameters)
      Generators.rebuild_wall(model, wall)
    end
  end

  def show_wall_editor_dialog(wall, parameters, current_type, external_choices, lining_choices, framing_choices, external_default, lining_default, framing_default, segment_index: nil, segment_selections: nil, defaults_editor: false, initial_preset: nil, &construction_callback)
    segment_selections=Array(segment_selections)
    masonry_categories = ['Masonry']
    masonry_categories << 'Solid Walls' if LibraryAdapter.us_residential? && ['Double Brick Cavity','Solid Double Masonry','Single Masonry'].include?(current_type)
    masonry_choices=LibraryAdapter.texture_choices(masonry_categories).reject{|_label,r|BaggedBrick.record(r['id'])}
    inner_id=parameters['internal_masonry_material_id'] || parameters['external_finish_material_id']
    inner_record=BaggedBrick.record(inner_id)
    inner_mode=inner_record ? inner_record.fetch('finish_kind','Bagged') : 'None'
    inner_colour=inner_record ? inner_record.fetch('finish_colour_hex','#e4e2d5') : parameters.fetch('internal_masonry_finish_colour_hex','#e4e2d5')
    inner_id=inner_record['base_material_id'] if inner_record
    inner_default=masonry_choices.find{|_label,r|r['id']==inner_id}&.first || masonry_choices.keys.first
    finish_record=BaggedBrick.record(parameters['external_finish_material_id'])
    finish_mode=finish_record ? finish_record.fetch('finish_kind','Bagged') : 'None'
    finish_colour=finish_record ? finish_record.fetch('finish_colour_hex',parameters['bagging_colour_hex'] || '#e4e2d5') : parameters.fetch('masonry_finish_colour_hex','#e4e2d5')
    external_choices=external_choices.reject{|_label,record|record && BaggedBrick.record(record['id'])}
    if finish_record
      base_id=finish_record['base_material_id']
      base=LibraryAdapter.texture_record(base_id)
      external_choices[base['name']]=base if base && !external_choices.any?{|_label,r|r['id']==base_id}
      external_default=external_choices.find{|_label,r|r['id']==base_id}&.first || external_default
    end
    wall_type_options=WALL_TYPE_TO_PROFILE.keys
    material_family = lambda do |type|
      next 'cladding' if type == 'Cladding'
      next 'internal' if type == 'Internal Only'
      next 'solid_masonry' if LibraryAdapter.us_residential? && ['Double Brick Cavity','Solid Double Masonry','Single Masonry'].include?(type)
      'masonry'
    end
    material_families={
      'masonry'=>LibraryAdapter.texture_choices(['Masonry']).reject{|_label,record|record && BaggedBrick.record(record['id'])},
      'solid_masonry'=>LibraryAdapter.texture_choices(['Masonry','Solid Walls']).reject{|_label,record|record && BaggedBrick.record(record['id'])},
      'cladding'=>LibraryAdapter.texture_choices(['Cladding']),
      'internal'=>lining_choices
    }
    external_choices=external_choices.merge(lining_choices)
    current_family=material_family.call(current_type)
    initial_external_options=material_families.fetch(current_family).keys
    external_default=initial_external_options.first unless initial_external_options.include?(external_default)
    wall_presets=wall_type_options.to_h do |label|
      profile_name=WALL_TYPE_TO_PROFILE.fetch(label)
      preset=Generators.default_wall_parameters(profile_name,parameters['wall_height_mm'],parameters['external_side'])
      family=material_family.call(label)
      family_choices=material_families.fetch(family)
      preset_finish=BaggedBrick.record(preset['external_finish_material_id'])
      preset_material_id=preset_finish ? preset_finish['base_material_id'] : preset['external_finish_material_id']
      material=family_choices.find{|_name,record|record && record['id']==preset_material_id}&.first
      material=preset['external_finish_material_name'] if material.nil? && family_choices.key?(preset['external_finish_material_name'])
      material ||= family_choices.keys.first
      section="#{preset['stud_depth_mm'].to_f.round}x#{preset['stud_width_mm'].to_f.round}"
      frame_material=framing_choices.keys.find do |name|
        match=name.to_s.match(/(\d+(?:\.\d+)?)\s*[x×]\s*(\d+(?:\.\d+)?)/i)
        match && match.captures.map(&:to_f)==[preset['stud_depth_mm'].to_f,preset['stud_width_mm'].to_f]
      end || framing_default
      [label,{
        'materials'=>family_choices.keys,'external_material'=>material,
        'cladding_colour_mode'=>'Original','cladding_colour_hex'=>'#ffffff',
        'external_cavity_mm'=>preset['external_cavity_mm'],'frame_type'=>preset['frame_type'],
        'framing_material'=>frame_material,'stud_spacing_mm'=>preset['stud_spacing_mm'],
        'nog_spacing_mm'=>preset['nog_spacing_mm'],'top_plate_count'=>preset['top_plate_count'],
        'masonry_finish'=>preset_finish ? preset_finish.fetch('finish_kind','Bagged') : 'None',
        'internal_masonry'=>masonry_choices.keys.first,'internal_masonry_finish'=>'None'
      }]
    end
    wall_presets_json=JSON.generate(wall_presets).gsub('</','<\\/')
    option_tags = lambda do |items, selected|
      items.map do |item|
        value = CGI.escapeHTML(item.to_s)
        "<option value=\"#{value}\"#{item.to_s == selected.to_s ? ' selected' : ''}>#{value}</option>"
      end.join
    end
    input = lambda do |key, value, type = 'number'|
      "<input id=\"#{key}\" name=\"#{key}\" type=\"#{type}\" value=\"#{CGI.escapeHTML(value.to_s)}\">"
    end
    select = lambda do |key, options, selected, onchange = ''|
      "<select id=\"#{key}\" name=\"#{key}\" #{onchange}>#{option_tags.call(options, selected)}</select>"
    end
    html = <<~HTML
      <!doctype html><html><head><meta charset="utf-8"><style>
      body{font:13px Arial;margin:14px;color:#263238}h2{font-size:16px;margin:0 0 12px}.grid{display:grid;grid-template-columns:1fr 1fr;gap:8px 12px}.row{display:flex;flex-direction:column;gap:3px}label{font-weight:600}input,select{box-sizing:border-box;width:100%;padding:5px;border:1px solid #b8c3cc;border-radius:3px}.section{grid-column:1/-1;color:#1784c7;font-weight:bold;margin-top:6px;border-top:1px solid #dbe2e7;padding-top:10px}.actions{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}button{padding:7px 14px;border:0;border-radius:3px;background:#168bd0;color:#fff}button.secondary{background:#78858d}.hidden{display:none}</style></head><body>
      <h2>Solid Building Group — #{segment_index.nil? ? 'Edit wall' : segment_selections.length>1 ? "Edit #{segment_selections.length} selected wall segments" : "Edit wall segment #{segment_index+1} only"}</h2><form id="wallForm"><div class="grid">
      <div class="section">Construction</div>
      <div class="row"><label>Wall height (mm)</label>#{input.call('wall_height_mm', parameters['wall_height_mm'])}</div>
      <div class="row"><label>Header height (mm)</label>#{input.call('header_height_mm', parameters['header_height_mm'] || 2100)}</div>
      <div class="row"><label>Wall type</label>#{select.call('wall_type', wall_type_options, current_type)}</div>
      <div class="row"><label>External face</label>#{select.call('external_side', segment_index.nil? ? %w[Left Right] : [parameters['external_side']], parameters['external_side'])}</div>
      <div class="row"><label>Cavity (mm)</label>#{input.call('external_cavity_mm', parameters['external_cavity_mm'])}</div>
      <div class="row"><label>Load bearing</label>#{select.call('load_bearing', ['Yes (Floor Load & Roof Load)', 'No'], parameters['load_bearing'] || 'Yes (Floor Load & Roof Load)')}</div>
      <div class="row"><label>Wall shape</label>#{select.call('top_profile', %w[standard skillion_left skillion_right gable], parameters['top_profile'] || 'standard', 'onchange="togglePitch()"')}</div>
      <div id="pitchRow" class="row"><label>Wall pitch (degrees)</label>#{input.call('top_profile_pitch_degrees', parameters['top_profile_pitch_degrees'] || 5)}</div>
      <div class="section">Framing</div>
      <div class="row"><label>Frame type</label>#{select.call('frame_type', %w[timber steel], parameters['frame_type'])}</div>
      <div class="row"><label>Framing material</label>#{select.call('framing_material', framing_choices.keys, framing_default)}</div>
      <div class="row"><label>Stud spacing (mm)</label>#{input.call('stud_spacing_mm', parameters['stud_spacing_mm'])}</div>
      <div class="row"><label>Nog spacing (mm)</label>#{input.call('nog_spacing_mm', parameters['nog_spacing_mm'])}</div>
      <div class="row"><label>Top plates</label>#{select.call('top_plate_count', %w[2 1], parameters['top_plate_count'])}</div>
      <div class="section">Finishes and overrides</div>
      <div id="externalMaterialRow" class="row"><label>External material</label>#{select.call('external_material', initial_external_options, external_default)}</div>
      <div id="innerMasonryRow" class="row"><label>Face 2 — opposite brick material</label>#{select.call('internal_masonry', masonry_choices.keys, inner_default)}</div>
      <div id="innerFinishRow" class="row"><label>Face 2 — surface finish</label>#{select.call('internal_masonry_finish', %w[None Bagged Rendered], inner_mode, 'onchange="toggleInnerMasonry()"')}</div>
      <div id="innerColourRow" class="row"><label>Face 2 — bagging / render colour</label>#{input.call('internal_masonry_finish_colour_hex', inner_colour, 'color')}</div>
      <div id="masonryFinishRow" class="row"><label>Masonry surface finish</label>#{select.call('masonry_finish', %w[None Bagged Rendered], finish_mode, 'onchange="toggleMasonryFinish()"')}</div>
      <div id="masonryColourRow" class="row"><label>Bagging / render colour</label>#{input.call('masonry_finish_colour_hex', finish_colour, 'color')}</div>
      <div class="row"><label>Cladding paint</label>#{select.call('cladding_colour_mode', ['Original','Painted'], parameters['cladding_colour_hex'].to_s.empty? ? 'Original' : 'Painted')}</div>
      <div class="row"><label>Cladding colour</label>#{input.call('cladding_colour_hex', parameters['cladding_colour_hex'] || '#ffffff', 'color')}</div>
      <div class="row"><label>Internal lining</label>#{select.call('internal_lining', lining_choices.keys, lining_default)}</div>
      <div class="row"><label>Ceiling junction</label>#{select.call('ceiling_junction', ['Square set','90mm coved cornice'], parameters.fetch('ceiling_junction','Square set'), 'onchange="toggleCornice()"')}</div>
      <div id="corniceRow" class="row"><label>Cornice sides</label>#{select.call('cornice_sides', ['Inside','Outside','Both'], parameters.fetch('cornice_sides',parameters['classification']=='internal' ? 'Both' : 'Inside'))}</div>
      <div class="row"><label>External face extend below base (mm)</label>#{input.call('external_finish_down_mm', parameters['external_finish_down_mm'] || 0)}</div>
      <div class="row"><label>External face extend above wall top (mm)</label>#{input.call('external_finish_up_mm', parameters['external_finish_up_mm'] || 0)}</div>
      </div><div class="actions"><button type="button" class="secondary" onclick="sketchup.close()">Cancel</button><button type="submit">Apply</button></div></form>
      <script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script>
      <script>let wallUnits=null;const initialWallValues=Object.fromEntries(new FormData(document.getElementById('wallForm')));function togglePitch(){let s=document.getElementById('top_profile').value;document.getElementById('pitchRow').className=(s==='standard'?'row hidden':'row')}document.getElementById('wallForm').addEventListener('submit',e=>{e.preventDefault();if(wallUnits&&!wallUnits.sync())return;const values=Object.fromEntries(new FormData(e.target));values._changed_fields=Object.keys(values).filter(k=>values[k]!==initialWallValues[k]||window.sbgExplicitWallMaterials?.has(k));sketchup.save_wall(JSON.stringify(values))});togglePitch();</script>
      <script>function toggleCornice(){document.getElementById('corniceRow').className=document.getElementById('ceiling_junction').value==='Square set'?'row hidden':'row'}toggleCornice();</script>
      <script>function wallModes(){const type=document.getElementById('wall_type').value;return{double:type==='Double Brick Cavity',masonry:['Double Brick Cavity','Solid Double Masonry','Single Masonry'].includes(type),bagged:type==='Bagged Brick Veneer',internal:type==='Internal Only'}}function toggleMasonryFinish(){const mode=wallModes(),finish=document.getElementById('masonry_finish');const colourOn=mode.bagged||(mode.masonry&&finish.value!=='None');document.getElementById('masonryFinishRow').className=(mode.masonry||mode.bagged)?'row':'row hidden';document.getElementById('masonryColourRow').className=colourOn?'row':'row hidden';document.getElementById('masonry_finish_colour_hex').disabled=!colourOn;}toggleMasonryFinish();</script>
      <script>function toggleInnerMasonry(){const mode=wallModes();['innerMasonryRow','innerFinishRow'].forEach(id=>document.getElementById(id).className=mode.double?'row':'row hidden');document.getElementById('innerColourRow').className=mode.double&&document.getElementById('internal_masonry_finish').value!=='None'?'row':'row hidden';document.getElementById('external_material').previousElementSibling.textContent=mode.double?'Face 1 — external brick material':mode.internal?'Face 1 — lining':'External material';document.getElementById('internal_lining').previousElementSibling.textContent=mode.internal?'Face 2 — lining':'Internal lining';document.getElementById('masonry_finish').previousElementSibling.textContent=mode.double?'Face 1 — surface finish':'Masonry surface finish';['frame_type','framing_material','stud_spacing_mm','nog_spacing_mm','top_plate_count','internal_lining','ceiling_junction','top_profile','external_finish_down_mm','external_finish_up_mm'].forEach(id=>document.getElementById(id).parentElement.classList.toggle('hidden',mode.masonry));toggleMasonryFinish();}document.getElementById('wall_type').addEventListener('change',toggleInnerMasonry);toggleInnerMasonry();</script>
      <script>const wallPresets=#{wall_presets_json};function selectPresetValue(id,value){const element=document.getElementById(id);if(!element||value===undefined||value===null)return;element.value=String(value);wallUnits?.refresh()}function applyWallPreset(){const preset=wallPresets[document.getElementById('wall_type').value];if(!preset)return;const material=document.getElementById('external_material');material.replaceChildren(...preset.materials.map(name=>{const option=document.createElement('option');option.value=name;option.textContent=name;return option}));selectPresetValue('external_material',preset.external_material);['external_cavity_mm','frame_type','framing_material','stud_spacing_mm','nog_spacing_mm','top_plate_count','masonry_finish','internal_masonry','internal_masonry_finish','cladding_colour_mode','cladding_colour_hex'].forEach(id=>selectPresetValue(id,preset[id]));toggleInnerMasonry()}document.getElementById('wall_type').addEventListener('change',applyWallPreset);</script>
      <script>if(#{MeasurementUnits.imperial?.to_json})wallUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',#{%w[wall_height_mm header_height_mm external_cavity_mm stud_spacing_mm nog_spacing_mm external_finish_down_mm external_finish_up_mm].map{|key|'#'+key}.to_json});</script>
      </body></html>
    HTML
    infill = wall && JSON.parse(wall.get_attribute(Generators::DICTIONARY, 'roof_infill_json') || '{}')
    omitted_face = infill && {0=>'lining', 1=>'finish'}[infill['ceiling_lining_side']]
    html = WallLibrary.html(html, parameters, new_wall: !construction_callback.nil? && !defaults_editor, defaults_editor:defaults_editor, initial_preset:initial_preset, omitted_face: omitted_face)
    @wall_dialog&.close if @wall_dialog
    @wall_dialog = UI::HtmlDialog.new(dialog_title: 'Solid Building Group — Edit wall', preferences_key: 'sbg_wall_editor', scrollable: true, resizable: true, width: 860, height: 800, style: UI::HtmlDialog::STYLE_DIALOG)
    @wall_dialog.set_html(html)
    editor = @wall_dialog
    WallLibrary.attach_finish_colours(editor)
    edit_model = Sketchup.active_model
    submitted = false
    @wall_dialog.add_action_callback('close') { @wall_dialog.close }
    @wall_dialog.add_action_callback('choose_wall_material') do |_dialog, request_json|
      begin
        request = JSON.parse(request_json)
        row_id = request.fetch('id')
        ProjectLibrary.choose(target: request['target']) do |record|
          choices = if request['target']=='wall.external.brick'
            LibraryAdapter.texture_choices(['Masonry']).reject{|_label,r|BaggedBrick.record(r['id'])}
          elsif request['target']=='wall.external.cladding'
            LibraryAdapter.texture_choices(['Cladding'])
          else
            LibraryAdapter.texture_choices(target:request['target'])
          end
          label = choices.find{|_label,item|item['id']==record['id']}&.first || record['name']
          editor.execute_script("window.receiveWallMaterial(#{ProjectLibrary.javascript({'layer_id'=>row_id,'record'=>record.merge('choice_label'=>label,'preview_image'=>begin;path=LibraryAdapter.preview_path(record);path && 'file:///'+URI::DEFAULT_PARSER.escape(path.tr('\\','/'));end)})})")
        end
      rescue StandardError => error
        UI.messagebox("Material selection: #{error.message}")
      end
    end
    @wall_dialog.add_action_callback('refresh_wall_layers') do |_dialog, type|
      begin
        target = WALL_TYPE_TO_PROFILE.fetch(type)
        defaults = Generators.default_wall_parameters(target, parameters['wall_height_mm'], parameters['external_side'])
        layers = WallAssembly.layers_for(defaults)
        editor.execute_script("window.receiveWallLayers(#{JSON.generate({'layers'=>layers,'components'=>WallLibrary.component_defaults(defaults)}).gsub('</','<\\/')})")
      rescue StandardError => error
        editor.execute_script("window.wallLayerError(#{error.message.to_json})")
      end
    end
    @wall_dialog.add_action_callback('load_wall_presets') do
      begin
        records = ProjectLibrary.request('list_presets').select{|record|record['category']=='wall' || (record['category'].to_s.empty? && record.dig('specification','fields').is_a?(Hash))}
        editor.execute_script("window.sbgWallPresets(#{JSON.generate(records).gsub('</','<\\/')})")
      rescue StandardError => error
        UI.messagebox("Wall presets: #{error.message}")
      end
    end
    @wall_dialog.add_action_callback('save_wall_preset') do |_dialog, payload|
      begin
        record = JSON.parse(payload)
        saved = ProjectLibrary.request('save_preset', 'record' => {'name'=>record.fetch('name'),'category'=>'wall','specification'=>record.reject{|key,_|key=='name'}})
        records = ProjectLibrary.request('list_presets').select{|item|item['category']=='wall' || (item['category'].to_s.empty? && item.dig('specification','fields').is_a?(Hash))}
        editor.execute_script("window.sbgWallPresets(#{JSON.generate(records).gsub('</','<\\/')})")
      rescue StandardError => error
        UI.messagebox("Wall preset not saved: #{error.message}")
      end
    end

    @wall_dialog.add_action_callback('save_wall') do |_dialog, payload|
      next if submitted
      unless Sketchup.active_model == edit_model && !edit_model.active_path
        UI.messagebox('Wall configuration cancelled because the model or editing context changed.')
        next
      end
      parameters = parameters.dup
      values = JSON.parse(payload)
      valid_dimensions = %w[wall_height_mm stud_spacing_mm nog_spacing_mm].all? do |key|
        number = Float(values[key]) rescue nil
        number && number.finite? && number > 0
      end
      unless valid_dimensions
        UI.messagebox('Enter positive finite wall height, stud spacing and nog spacing.')
        next
      end
      changed_fields = values.delete('_changed_fields')
      assembly_payload = values.delete('assembly_payload')
      if omitted_face && !assembly_payload.to_s.empty?
        assembly = JSON.parse(assembly_payload)
        inherited = WallAssembly.layers_for(parameters).find { |layer| layer['id'] == omitted_face }
        assembly.fetch('layers').map! { |layer| layer['id'] == omitted_face ? inherited : layer }
        assembly_payload = assembly.to_json
      end
      material_families['masonry'] = LibraryAdapter.texture_choices(['Masonry']).reject{|_label,r|BaggedBrick.record(r['id'])}
      material_families['solid_masonry'] = LibraryAdapter.texture_choices(['Masonry','Solid Walls']).reject{|_label,r|BaggedBrick.record(r['id'])}
      material_families['cladding'] = LibraryAdapter.texture_choices(['Cladding'])
      lining_choices = lining_choices.merge(LibraryAdapter.texture_choices(target:'wall.internal.lining'))
      material_families['internal'] = lining_choices
      masonry_choices = material_families['masonry']
      framing_choices = LibraryAdapter.texture_choices(target:'wall.framing')
      original_parameters = parameters.dup
      profile = WALL_TYPE_TO_PROFILE.fetch(values['wall_type'],values['wall_type'])
      original_profile = original_parameters['profile_name'] || wall.get_attribute(Generators::DICTIONARY,'profile')
      profile_changed = profile != original_profile
      submitted_family = material_family.call(values['wall_type'])
      masonry_choices = material_families['solid_masonry'] if submitted_family == 'solid_masonry'
      submitted_external_record = material_families.fetch(submitted_family)[values['external_material']]
      if submitted_family != 'internal' && (!submitted_external_record || submitted_external_record['id'].to_s.empty?)
        UI.messagebox("Choose a valid #{submitted_family} external material.")
        next
      end
      if wall && segment_index.nil? && profile_changed
        if !Generators.wall_openings(wall).empty?
          UI.messagebox('Change wall construction before inserting openings. Existing openings have been preserved.')
          next
        end
      end
      profile_defaults = nil
      if profile_changed
        profile_defaults = Generators.default_wall_parameters(profile,original_parameters['wall_height_mm'],values['external_side'])
        %w[external_finish_down_mm external_finish_up_mm floor_base_offset_mm].each do |key|
          profile_defaults[key] = original_parameters[key] if original_parameters.key?(key)
        end
        parameters = profile_defaults.dup
      end
      framing_record = framing_choices[values['framing_material']]
      dimensions = if framing_record && framing_record['id'].to_s.start_with?('us.')
                     LibraryAdapter.section_dimensions(framing_record)
                   else
                     values['framing_material'].to_s.match(/(\d+(?:\.\d+)?)\s*[x×]\s*(\d+(?:\.\d+)?)/i)&.captures&.map(&:to_f)
                   end
      masonry_only = ['Double Brick Cavity', 'Solid Double Masonry', 'Single Masonry'].include?(values['wall_type'])
      unless masonry_only || dimensions
        UI.messagebox('Choose a framing material with a defined section size, for example 90x45 timber.')
        next
      end
      stud_depth, stud_width = dimensions || [parameters['stud_depth_mm'].to_f, parameters['stud_width_mm'].to_f]
      parameters.merge!(
        'profile_name' => profile, 'wall_height_mm' => values['wall_height_mm'].to_f, 'header_height_mm' => values['header_height_mm'].to_f,
        'construction_type' => values['wall_type'].downcase.tr(' ', '_'), 'external_side' => values['external_side'], 'external_cavity_mm' => values['external_cavity_mm'].to_f,
        'load_bearing' => values['load_bearing'], 'top_profile' => values['top_profile'], 'top_profile_pitch_degrees' => values['top_profile_pitch_degrees'].to_f,
        'frame_type' => values['frame_type'], 'framing_material_id' => framing_choices[values['framing_material']].to_h['id'], 'stud_depth_mm' => stud_depth, 'stud_width_mm' => stud_width,
        'stud_spacing_mm' => values['stud_spacing_mm'].to_f, 'nog_spacing_mm' => values['nog_spacing_mm'].to_f, 'top_plate_count' => values['top_plate_count'].to_i,
        'external_finish_material_id' => submitted_external_record.to_h['id'], 'external_finish_material_name' => values['external_material'],
        'internal_lining_material_id' => lining_choices[values['internal_lining']].to_h['id'], 'internal_lining_material_name' => values['internal_lining'],
        'ceiling_junction'=>values['ceiling_junction'] || 'Square set','cornice_sides'=>values['cornice_sides'] || 'Inside',
        'external_finish_down_mm' => values['external_finish_down_mm'].to_f, 'external_finish_up_mm' => values['external_finish_up_mm'].to_f
      )
      if profile_changed && !segment_index.nil?
        construction_fields={
          'external_cavity_mm'=>%w[external_cavity_mm],
          'frame_type'=>%w[frame_type],
          'framing_material'=>%w[framing_material_id stud_material_id stud_depth_mm stud_width_mm],
          'stud_spacing_mm'=>%w[stud_spacing_mm],
          'nog_spacing_mm'=>%w[nog_spacing_mm],
          'top_plate_count'=>%w[top_plate_count],
          'external_material'=>%w[external_finish_material_id external_finish_material_name],
          'internal_lining'=>%w[internal_lining_material_id internal_lining_material_name]
        }
        construction_fields.each do |field,keys|
          next if Array(changed_fields).include?(field)
          keys.each do |key|
            if profile_defaults.key?(key)
              parameters[key]=profile_defaults[key]
            else
              parameters.delete(key)
            end
          end
        end
      end
      parameters['construction_type']='masonry' if masonry_only
      if Catalogue.walls.fetch(profile)[:masonry_leaves_mm]
        unless profile_changed
          parameters=original_parameters.merge(
            'wall_height_mm'=>values['wall_height_mm'].to_f,
            'external_finish_material_id'=>parameters['external_finish_material_id'],
            'external_finish_material_name'=>parameters['external_finish_material_name'])
        end
        if Catalogue.walls.fetch(profile)[:masonry_leaves_mm].length==2
          parameters.merge!('internal_masonry_material_id'=>masonry_choices.fetch(values['internal_masonry']).fetch('id'),'internal_masonry_material_name'=>values['internal_masonry'])
        end
      end
      begin
        if values['wall_type']=='Cladding'
          colour=CladdingColour.validate(values['cladding_colour_mode']=='Painted' ? values['cladding_colour_hex'] : nil)
          parameters['cladding_colour_hex']=colour
          parameters['cladding_finish']=colour ? 'Painted' : 'Original'
        else
          parameters.delete('cladding_colour_hex')
          parameters.delete('cladding_finish')
        end
        masonry_leaves=Catalogue.walls.fetch(profile)[:masonry_leaves_mm]
        if masonry_leaves || profile=='Bagged brick veneer - NSW'
          parameters=BaggedBrick.apply_finish(parameters,parameters['external_finish_material_id'],values.fetch('masonry_finish','None'),values['masonry_finish_colour_hex'],values['masonry_finish_texture_id'])
        end
        if masonry_leaves&.length==2
          inner=BaggedBrick.apply_finish({},parameters['internal_masonry_material_id'],values.fetch('internal_masonry_finish','None'),values['internal_masonry_finish_colour_hex'],values['internal_masonry_finish_texture_id'])
          parameters.merge!('internal_masonry_material_id'=>inner['external_finish_material_id'],
            'internal_masonry_finish'=>inner['masonry_finish'],
            'internal_masonry_finish_colour_hex'=>values['internal_masonry_finish_colour_hex'],
            'internal_masonry_finish_texture_id'=>inner['masonry_finish_texture_id'])
        end
      rescue ArgumentError => error
        parameters=original_parameters
        UI.messagebox(error.message)
        next
      end
      begin
        optional_lining = wall && wall.get_attribute(Generators::DICTIONARY, 'roof_step_key') && parameters['profile_name'] == 'Cladding - NSW'
        parameters = WallLibrary.apply(parameters, assembly_payload, optional_lining: optional_lining)
      rescue ArgumentError, KeyError => error
        parameters = original_parameters
        UI.messagebox(error.message)
        next
      end
      if construction_callback
        submitted = true
        configured = parameters.dup
        editor.close
        construction_callback.call(configured)
        next
      end
      unless segment_index.nil?
        # Do not turn untouched form defaults into unrelated framing/lining edits.
        cladding_changes=parameters['profile_name']=='Cladding - NSW' ? parameters.slice('cladding_colour_hex','cladding_finish') : {}
        paint_intent=!profile_changed && original_parameters['profile_name']=='Cladding - NSW' && changed_fields.is_a?(Array) && (changed_fields-%w[cladding_colour_mode cladding_colour_hex]).empty?
        if paint_intent
          parameters=original_parameters.merge(cladding_changes)
        elsif changed_fields.is_a?(Array) && (changed_fields-%w[assembly_payload external_material cladding_colour_mode cladding_colour_hex masonry_finish masonry_finish_colour_hex masonry_finish_texture_id internal_masonry internal_masonry_finish internal_masonry_finish_colour_hex internal_masonry_finish_texture_id]).empty?
          parameters = BaggedBrick.normalize(original_parameters.merge(
            'external_finish_material_id'=>parameters['external_finish_material_id'],
            'external_finish_material_name'=>parameters['external_finish_material_name'],
            'internal_masonry_material_id'=>parameters['internal_masonry_material_id'],
            'internal_masonry_finish'=>parameters['internal_masonry_finish'],
            'internal_masonry_finish_colour_hex'=>parameters['internal_masonry_finish_colour_hex'],
            'internal_masonry_material_name'=>parameters['internal_masonry_material_name']).merge(cladding_changes))
        end
        begin
          parameters = WallLibrary.apply(parameters, assembly_payload, optional_lining: optional_lining) unless assembly_payload.to_s.empty?
        rescue ArgumentError, KeyError => error
          parameters = original_parameters
          UI.messagebox(error.message)
          next
        end
        submitted = true
        pending_parameters = parameters.dup
        pending_selections = segment_selections.empty? ? [{wall:wall,index:segment_index}] : segment_selections
        pending_changed_fields = Array(changed_fields)
        # Return from the browser callback before replacing picked geometry.
        # Release the picking tool and close this specific dialog first.
        editor.close
        UI.start_timer(0.1, false) do
          valid_selections=pending_selections.all?{|item|item[:wall]&.valid?}
          if Sketchup.active_model == edit_model && valid_selections && !edit_model.active_path
            edit_model.select_tool(nil)
            with_operation("SBG edit #{pending_selections.length} wall segment(s)") do |model|
              field_keys={
                'wall_height_mm'=>%w[wall_height_mm],
                'header_height_mm'=>%w[header_height_mm],
                'external_cavity_mm'=>%w[external_cavity_mm],
                'load_bearing'=>%w[load_bearing],
                'top_profile'=>%w[top_profile],
                'top_profile_pitch_degrees'=>%w[top_profile_pitch_degrees],
                'frame_type'=>%w[frame_type],
                'framing_material'=>%w[framing_material_id stud_depth_mm stud_width_mm],
                'stud_spacing_mm'=>%w[stud_spacing_mm],
                'nog_spacing_mm'=>%w[nog_spacing_mm],
                'top_plate_count'=>%w[top_plate_count],
                'assembly_payload'=>%w[assembly_layers assembly_components skirting external_finish_mm external_cavity_mm internal_lining_mm overall_thickness_mm layer_stack assembly_anchor insulation_depth_mm membrane_depth_mm masonry_leaf_depths_mm masonry_cavity_mm],
                'external_material'=>%w[external_finish_material_id external_finish_material_name],
                'cladding_colour_mode'=>%w[cladding_colour_hex cladding_finish],
                'cladding_colour_hex'=>%w[cladding_colour_hex cladding_finish],
                'internal_lining'=>%w[internal_lining_material_id internal_lining_material_name],
                'ceiling_junction'=>%w[ceiling_junction],
                'cornice_sides'=>%w[cornice_sides],
                'external_finish_down_mm'=>%w[external_finish_down_mm],
                'external_finish_up_mm'=>%w[external_finish_up_mm],
                'masonry_finish'=>%w[masonry_finish external_finish_material_id],
                'masonry_finish_colour_hex'=>%w[masonry_finish_colour_hex bagging_colour_hex external_finish_material_id],
                'masonry_finish_texture_id'=>%w[masonry_finish_texture_id additional_finish_id external_finish_material_id],
                'internal_masonry'=>%w[internal_masonry_material_id internal_masonry_material_name],
                'internal_masonry_finish'=>%w[internal_masonry_finish internal_masonry_material_id],
                'internal_masonry_finish_colour_hex'=>%w[internal_masonry_finish_colour_hex internal_masonry_material_id],
                'internal_masonry_finish_texture_id'=>%w[internal_masonry_finish_texture_id internal_masonry_material_id]
              }
              if optional_lining
                field_keys['assembly_payload'] += %w[internal_lining_mm overall_thickness_mm sarking_enabled insulation_enabled]
              end
              paint_only=true
              pending_selections.group_by{|item|item[:wall]}.each do |target_wall,items|
                updates=items.each_with_object({}) do |item,memo|
                  target=SegmentWalls.parameters(target_wall,item[:index]).dup
                  if pending_changed_fields.include?('wall_type')
                    current=target
                    target=pending_parameters.dup
                    target['wall_height_mm']=current['wall_height_mm'] unless pending_changed_fields.include?('wall_height_mm')
                    %w[external_finish_down_mm external_finish_up_mm floor_base_offset_mm].each do |key|
                      target[key]=current[key] if current.key?(key)
                    end
                  else
                    pending_changed_fields.each do |field|
                      Array(field_keys[field]).each do |key|
                        if pending_parameters.key?(key)
                          target[key]=pending_parameters[key]
                        elsif field=='assembly_payload' && key=='layer_stack'
                          target.delete(key)
                        end
                      end
                    end
                  end
                  memo[item[:index]]=target
                end
                unless CladdingColour.paint_segments(model,target_wall,updates)
                  raise ArgumentError,'The existing cladding finish could not be identified. Paint-only edits do not rebuild wall geometry.' if paint_intent
                  paint_only=false
                  SegmentWalls.change_many(model,target_wall,updates,finalize:false)
                end
              end
              unless paint_only || pending_selections.all?{|item|item[:wall].get_attribute(Generators::DICTIONARY,'roof_infill_json')}
                WallJunctions.resolve(model) if defined?(WallJunctions)
                CeilingTool.refresh_junctions(model) if defined?(CeilingTool)
              end
              model.selection.clear
            end
          else
            UI.messagebox('Wall edit cancelled because the model or editing context changed.')
          end
        end
        next
      end
      if original_parameters['profile_name']=='Cladding - NSW' && !profile_changed && changed_fields.is_a?(Array) && (changed_fields-%w[cladding_colour_mode cladding_colour_hex]).empty?
        painted=false
        with_operation('Paint Solid Building Group cladding') do |model|
          painted=CladdingColour.paint_wall(model,wall,parameters.slice('cladding_colour_hex','cladding_finish'))
        end
        editor.close if painted
        UI.messagebox('The existing cladding finish could not be identified. Wall geometry was not rebuilt.') unless painted
        next
      end
      anchor_path=SegmentWalls.path(wall,:outer) if parameters['assembly_anchor']=='frame' && parameters['construction_type']!='masonry'
      anchor_offsets=anchor_path && (0...anchor_path.length-1).to_h{|index|old=SegmentWalls.parameters(wall,index);[index,WallAssembly.depth(old,:frame_outer) || old['external_finish_mm'].to_f+old['external_cavity_mm'].to_f]}
      with_operation('Configure Solid Building Group wall') do |model|
        wall.set_attribute(Generators::DICTIONARY, 'profile', profile)
        wall.set_attribute(Generators::DICTIONARY, 'height_mm', parameters['wall_height_mm'])
        wall.set_attribute(Generators::DICTIONARY, 'external_side', parameters['external_side'])
        wall.set_attribute(Generators::DICTIONARY, 'thickness_mm', parameters['overall_thickness_mm'])
        Generators.store_wall_parameters(wall, parameters)
        if anchor_path
          SegmentWalls.preserve_outer_path(wall,anchor_path,frame_offsets:anchor_offsets)
          WallJunctions.rebuild_with_openings(model,wall,anchor_path.each_cons(2).map{|a,b|a.distance(b).to_mm},anchor_path,preserve_unchanged:false)
        else
          Generators.rebuild_wall(model, wall)
        end
      end
      @wall_dialog.close
    end
    @wall_dialog.show
  end

  def configure_masonry_wall(wall)
    d=Generators::DICTIONARY
    profile=wall.get_attribute(d,'profile');p=Generators.wall_parameters(wall)
    materials=LibraryAdapter.texture_choices(['Masonry'])
    choice=materials.key(LibraryAdapter.texture_record(p['external_finish_material_id'])) || materials.keys.first
    double=Catalogue.walls.fetch(profile)[:masonry_leaves_mm].length==2
    inner_id=p['internal_masonry_material_id'] || p['external_finish_material_id']
    inner_choice=materials.find{|_label,r|r['id']==inner_id}&.first || choice
    fields=['Height (mm)',double ? 'Face 1 — external brick material' : 'Face brick material']
    defaults=[p['wall_height_mm'],choice];lists=['',materials.keys.join('|')]
    if double
      fields << 'Face 2 — opposite brick material';defaults << inner_choice;lists << materials.keys.join('|')
    end
    values=MeasurementUnits.inputbox(fields,defaults,lists,"SBG #{profile} — #{Catalogue.walls.fetch(profile)[:cavity_mm]} mm cavity; no framing", lengths: [0])
    return unless values
    height=Float(values[0]);raise ArgumentError,'Height must be positive.' unless height.finite? && height>0
    with_operation('SBG edit masonry wall') do |m|
      p.merge!('wall_height_mm'=>height,'external_finish_material_id'=>materials[values[1]].to_h['id'],'external_finish_material_name'=>values[1])
      p.merge!('internal_masonry_material_id'=>materials.fetch(values[2]).fetch('id'),'internal_masonry_material_name'=>values[2]) if double
      wall.set_attribute(d,'height_mm',height);Generators.store_wall_parameters(wall,p);Generators.rebuild_wall(m,wall)
    end
  rescue ArgumentError=>error
    UI.messagebox(error.message)
  end

  def configure_selected_window
    window = selected_sbg_group('window')
    unless window
      UI.messagebox('Solid Building Group Build: Select one SBG window first.')
      return
    end
    model = Sketchup.active_model
    wall = Generators.host_wall_for(model,window)
    spec = JSON.parse(window.get_attribute(Generators::DICTIONARY, 'window_spec_json', '{}'))
    return WindowEditor.show(window,wall,spec)
    fields = ['Window type', 'Header height (mm)', 'Header depth (mm)', 'Header thickness (mm)', 'Header bearing (mm)', 'Frame type', 'Frame finish', 'Range', 'Window label', 'Open direction', 'Height (mm)', 'Width (mm)', 'Frame width (mm)', 'Frame depth (mm)', 'Glass type', 'Include sill', 'Sill height (mm)', 'Sill depth (mm)', 'Sill thickness (mm)', 'Sill pitch (degrees)', 'Architrave sides', 'Internal architrave width (mm)', 'Internal architrave thickness (mm)', 'External trim product', 'External trim width (mm)', 'External trim thickness (mm)', 'Recess (mm)']
    defaults = [spec['window_type'] || 'fixed', spec['header_height_mm'] || 2100, spec['header_depth_mm'] || 140, spec['header_thickness_mm'] || 35, spec['header_bearing_mm'] || 45, spec['frame_type'] || 'aluminium', spec['frame_finish'] || 'Ultra Silver Gloss', spec['range'] || 'residential', spec['label'] || 'W1', spec['opening_direction'] || 'left', spec['height_mm'], spec['width_mm'], spec['frame_width_mm'] || 50, spec['frame_depth_mm'] || 50, spec['glass_type'] || 'Clear Float', spec.fetch('include_sill', true), spec['sill_mm'], spec['sill_depth_mm'] || 230, spec['sill_thickness_mm'] || 110, spec['sill_pitch_degrees'] || 15, spec['architrave_sides'] || 'internal', spec['internal_architrave_width_mm'] || 70, spec['internal_architrave_thickness_mm'] || 18, spec['external_architrave_product'] || Catalogue::EXTERNAL_CLADDING_TRIMS.keys.first, spec['external_architrave_width_mm'] || 70, spec['external_architrave_thickness_mm'] || 19, spec['recess_mm'] || 0]
    lists = [WINDOW_TYPES, '', '', '', '', 'aluminium|timber|uPVC|other', Catalogue::WINDOW_FRAME_FINISHES.keys.join('|'), 'residential|commercial', '', 'left|right', '', '', '', '', Catalogue::WINDOW_GLASS.keys.join('|'), 'true|false', '', '', '', '', 'none|internal|both', '', '', Catalogue::EXTERNAL_CLADDING_TRIMS.keys.join('|'), '', '', '']
    input = MeasurementUnits.inputbox(fields, defaults, lists, 'Solid Building Group — Edit selected window', lengths: [1,2,3,4,10,11,12,13,16,17,18,21,22,24,25,26])
    return unless input
    values = fields.zip(input).to_h
    updated = spec.merge('window_type' => values['Window type'], 'header_height_mm' => values['Header height (mm)'].to_f, 'header_depth_mm' => values['Header depth (mm)'].to_f, 'header_thickness_mm' => values['Header thickness (mm)'].to_f, 'header_bearing_mm' => values['Header bearing (mm)'].to_f, 'frame_type' => values['Frame type'], 'frame_finish' => values['Frame finish'], 'range' => values['Range'], 'label' => values['Window label'], 'opening_direction' => values['Open direction'], 'height_mm' => values['Height (mm)'].to_f, 'width_mm' => values['Width (mm)'].to_f, 'frame_width_mm' => values['Frame width (mm)'].to_f, 'frame_depth_mm' => values['Frame depth (mm)'].to_f, 'glass_type' => values['Glass type'], 'include_sill' => values['Include sill'].to_s == 'true', 'sill_mm' => values['Sill height (mm)'].to_f, 'sill_depth_mm' => values['Sill depth (mm)'].to_f, 'sill_thickness_mm' => values['Sill thickness (mm)'].to_f, 'sill_pitch_degrees' => values['Sill pitch (degrees)'].to_f, 'architrave_sides' => values['Architrave sides'], 'internal_architrave_width_mm' => values['Internal architrave width (mm)'].to_f, 'internal_architrave_thickness_mm' => values['Internal architrave thickness (mm)'].to_f, 'external_architrave_product' => values['External trim product'], 'external_architrave_width_mm' => values['External trim width (mm)'].to_f, 'external_architrave_thickness_mm' => values['External trim thickness (mm)'].to_f, 'external_architrave_material' => values['External trim product'], 'recess_mm' => values['Recess (mm)'].to_f)
    return WindowLayoutEditor.show(window, wall, spec, updated)
    with_operation('Configure Solid Building Group window') do |active_model|
      active_model.entities.erase_entities(window)
      openings = Generators.wall_openings(wall).reject { |opening| opening['id'] == spec['id'] }
      wall.set_attribute(Generators::DICTIONARY, 'openings_json', openings.to_json)
      Generators.rebuild_wall(active_model, wall)
      Generators.insert_window(active_model, wall, updated['width_mm'], updated['height_mm'], updated['sill_mm'], segment_index: updated['segment_index'].to_i, offset_mm: updated['offset_mm'].to_f, options: updated.reject { |key, _| %w[kind segment_index offset_mm width_mm height_mm sill_mm].include?(key) })
    end
  end

  def insert_external_door(segment_index = nil)
    return ToolPalette.insert(:door) if segment_index.nil?
    wall = selected_sbg_group('wall')
    unless wall
      return ToolPalette.insert(:door)
    end
    show_door_editor_dialog(wall, nil, nil, segment_index || 0)
  end

  def show_door_editor_dialog(wall, existing_door = nil, existing_spec = nil, segment_index = 0)
    spec = existing_spec || {
      'door_class' => 'External Doors', 'door_type' => 'external_hinged', 'width_mm' => 920,
      'height_mm' => 2100, 'segment_index' => segment_index, 'offset_mm' => '', 'label' => 'D1',
      'frame_type' => 'timber_jamb', 'jamb_material' => 'Primed timber jamb', 'frame_finish' => 'Ultra Silver Gloss', 'frame_width_mm' => 50,
      'leaf_thickness_mm' => 40, 'opening_direction' => 'left', 'swing_position' => 'inside_left', 'hardware_set' => 'External entry set — lever + deadlock',
      'include_door_stop' => true, 'architrave_sides' => SegmentWalls.parameters(wall, segment_index).fetch('external_architrave_rule_mm', 0).to_f > 0 ? 'both' : 'internal', 'internal_architrave_width_mm' => 70,
      'internal_architrave_thickness_mm' => 18, 'has_lintel' => true, 'lintel_bearing_mm' => 150, 'lintel_recess_mm' => 20,
      'garage_motorised' => true
    }
    spec=spec.dup
    spec['hardware_mode'] ||= existing_spec ? 'Legacy' : 'None'
    legacy_style=spec.fetch('door_style',spec['door_type']=='timber_glazed_entry' ? 'full_glass' : (existing_spec ? 'basic' : 'solid_timber'))
    spec['door_type']='external_hinged' if spec['door_type']=='timber_glazed_entry'
    spec['door_style']=legacy_style
    editor_families=DOOR_FAMILIES.transform_values do |types|
      types.reject { |type|type=='timber_glazed_entry' || (type=='external_glass_hinged' && spec['door_type']!='external_glass_hinged') }
    end
    style_choices=TimberGlazedEntry::LEAF_STYLES.dup
    style_choices[legacy_style]="Keep existing - #{TimberGlazedEntry::STYLES.fetch(legacy_style,legacy_style)}" unless style_choices.key?(legacy_style)
    spec['has_lintel'] = Generators.opening_lintel_default(SegmentWalls.parameters(wall, segment_index), true) unless existing_spec
    spec['door_class'] ||= DOOR_FAMILIES.find { |_klass, types| types.include?(spec['door_type']) }&.first || 'External Doors'
    spec['frame_type'] = 'aluminium_frame' if spec['frame_type'] == 'aluminium'
    spec['frame_type'] = 'timber_jamb' unless %w[timber_jamb aluminium_frame].include?(spec['frame_type'])
    spec['swing_position'] ||= "inside_#{spec['opening_direction'] || 'left'}"
    esc = ->(value) { CGI.escapeHTML(value.to_s) }
    option_tags = ->(items, selected) { items.map { |item| "<option value=\"#{esc.call(item)}\"#{item.to_s == selected.to_s ? ' selected' : ''}>#{esc.call(item.to_s.tr('_', ' ').split.map(&:capitalize).join(' '))}</option>" }.join }
    hardware_options = Catalogue::DOOR_HARDWARE_SETS.keys.map { |name| "<option value=\"#{esc.call(name)}\"#{name == spec['hardware_set'] ? ' selected' : ''}>#{esc.call(name)}</option>" }.join
    family_json = editor_families.to_json
    html = <<~HTML
      <!doctype html><html><head><meta charset="utf-8"><style>
      body{font:13px Arial;margin:14px;color:#263238}.grid{display:grid;grid-template-columns:1fr 1fr;gap:8px 12px}.row{display:flex;flex-direction:column;gap:3px}.section{grid-column:1/-1;color:#1784c7;font-weight:bold;margin-top:6px;border-top:1px solid #dbe2e7;padding-top:10px}label{font-weight:600}input,select{box-sizing:border-box;width:100%;padding:5px;border:1px solid #b8c3cc;border-radius:3px}.hidden{display:none}.actions{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}button{padding:7px 14px;border:0;border-radius:3px;background:#168bd0;color:#fff}button.secondary{background:#78858d}</style></head><body>
      <h2>Solid Building Group — #{existing_door ? 'Edit door' : 'Insert door'}</h2><form id="doorForm"><div class="grid">
      <div class="section">Construction</div>
      <div class="row"><label>Door class</label><select id="door_class" name="door_class" onchange="updateDoorFields()">#{option_tags.call(DOOR_FAMILIES.keys, spec['door_class'])}</select></div>
      <div class="row"><label>Door type</label><select id="door_type" name="door_type"></select></div>
      <div class="row entryStyle"><label>Door style</label><select name="door_style">#{style_choices.map{|value,label| "<option value=\"#{value}\"#{spec['door_style']==value ? ' selected' : ''}>#{label}</option>"}.join}</select></div>
      #{TimberGlazedEntry::PANEL_DEFAULTS.map { |key,default| "<div class=\"row leafLayout\"><label>#{esc.call({'leaf_panel_rows'=>'Panel rows','leaf_panel_columns'=>'Panels across','leaf_left_stile_mm'=>'Left stile (mm)','leaf_right_stile_mm'=>'Right stile (mm)','leaf_top_rail_mm'=>'Top rail (mm)','leaf_bottom_rail_mm'=>'Bottom rail (mm)','leaf_mullion_mm'=>'Panel divider (mm)'}[key])}</label><input type=\"number\" name=\"#{key}\" value=\"#{esc.call(spec.fetch(key,default))}\"></div>" }.join}
      <div class="row leafGlass"><label>Door leaf glass</label><select name="leaf_glass_type">#{option_tags.call(Catalogue::WINDOW_GLASS.keys,spec.fetch('leaf_glass_type','Clear Float'))}</select></div>
      <div class="row slidingPanels"><label>Sliding door panels</label><select name="panel_count">#{option_tags.call((2..6).to_a,spec.fetch('panel_count',spec.fetch('leaf_count',2)))}</select></div>
      <div class="row slidingPanels"><label>Slide towards</label><select name="sliding_direction">#{option_tags.call(%w[left right],spec.fetch('opening_direction','left'))}</select></div>
      <div class="row"><label>Door label</label><input name="label" value="#{esc.call(spec['label'])}"></div>
      <div class="row"><label id="doorWidthLabel">Opening width (mm)</label><input type="number" name="width_mm" value="#{esc.call(spec['width_mm'])}"></div>
      <div class="row cavityDirection"><label>Cavity pocket side</label><select name="cavity_direction">#{option_tags.call(%w[left right],spec.fetch('opening_direction','left'))}</select></div>
      <div class="row"><label>Opening height / lintel height (mm)</label><input type="number" name="height_mm" value="#{esc.call(spec['height_mm'])}"></div>
      <div class="row"><label>Wall segment (zero based)</label><input type="number" name="segment_index" value="#{esc.call(spec['segment_index'])}"></div>
      <div class="row"><label>Offset from segment start (mm; blank centres)</label><input name="offset_mm" value="#{esc.call(spec['offset_mm'])}"></div>
      <div class="row swingOnly"><label>Door swing position</label><select name="swing_position"><option value="inside_left"#{spec['swing_position']=='inside_left' ? ' selected' : ''}>Inside — left hinge</option><option value="inside_right"#{spec['swing_position']=='inside_right' ? ' selected' : ''}>Inside — right hinge</option><option value="outside_left"#{spec['swing_position']=='outside_left' ? ' selected' : ''}>Outside — left hinge</option><option value="outside_right"#{spec['swing_position']=='outside_right' ? ' selected' : ''}>Outside — right hinge</option></select></div>
      <div class="section">Frame, leaf and finish</div>
      <div class="section entryLights">Entry door fixed glazing — included within overall opening size</div>
      <div class="row entryLights"><label>Sidelights</label><select id="sidelights" name="sidelights" onchange="updateLights()">#{option_tags.call(%w[none left right both],spec.fetch('sidelights','none'))}</select></div>
      <div class="row leftLight"><label>Left sidelight width (mm)</label><input name="left_sidelight_mm" type="number" value="#{esc.call(spec.fetch('left_sidelight_mm',300))}"></div>
      <div class="row rightLight"><label>Right sidelight width (mm)</label><input name="right_sidelight_mm" type="number" value="#{esc.call(spec.fetch('right_sidelight_mm',300))}"></div>
      <div class="row entryLights"><label>Highlight above door</label><select id="highlight" name="include_highlight" onchange="updateLights()">#{option_tags.call(%w[false true],spec.fetch('include_highlight',false).to_s)}</select></div>
      <div class="row topLight"><label>Highlight height (mm)</label><input name="highlight_height_mm" type="number" value="#{esc.call(spec.fetch('highlight_height_mm',300))}"></div>
      <div class="row lightGlass"><label>Fixed glazing</label><select name="light_glass_type">#{option_tags.call(Catalogue::WINDOW_GLASS.keys,spec.fetch('light_glass_type','Clear Float'))}</select></div>
      <div class="row nonGarage"><label>Jamb / frame type</label><select id="frame_type" name="frame_type" onchange="updateDoorFields()"><option value="timber_jamb"#{spec['frame_type']=='timber_jamb' ? ' selected' : ''}>Timber jamb</option><option value="aluminium_frame"#{spec['frame_type']=='aluminium_frame' ? ' selected' : ''}>Aluminium frame</option></select></div>
      <div class="row timberJamb"><label>Timber jamb material</label><select name="jamb_material">#{option_tags.call(Catalogue::DOOR_JAMB_MATERIALS.keys, spec['jamb_material'])}</select></div>
      <div class="row aluminiumFrame"><label>Aluminium frame finish</label><select name="frame_finish">#{option_tags.call(Catalogue::WINDOW_FRAME_FINISHES.keys, spec['frame_finish'])}</select></div>
      <div class="row nonGarage"><label>Jamb / frame width (mm)</label><input type="number" name="frame_width_mm" value="#{esc.call(spec['frame_width_mm'])}"></div>
      <div class="row nonGarage"><label>Leaf thickness (mm)</label><input type="number" name="leaf_thickness_mm" value="#{esc.call(spec['leaf_thickness_mm'])}"></div>
      <div class="row garageOnly"><label><input type="checkbox" name="garage_motorised"#{spec['garage_motorised'] ? ' checked' : ''}> Motorised garage door</label></div>
      <div class="section nonGarage">Hardware and trims</div>
      <div class="row nonGarage nonSquare"><label>Hardware set</label><select name="hardware_set">#{hardware_options}</select></div>
      <div class="row hingedOnly"><label><input type="checkbox" name="include_door_stop"#{spec.fetch('include_door_stop', true) ? ' checked' : ''}> Include door stop</label></div>
      <div class="row nonGarage"><label>Architrave sides</label><select name="architrave_sides">#{option_tags.call(%w[none internal both], spec['architrave_sides'])}</select></div>
      <div class="row nonGarage"><label>Internal architrave width (mm)</label><input type="number" name="internal_architrave_width_mm" value="#{esc.call(spec['internal_architrave_width_mm'])}"></div>
      <div class="row nonGarage"><label>Internal architrave thickness (mm)</label><input type="number" name="internal_architrave_thickness_mm" value="#{esc.call(spec['internal_architrave_thickness_mm'])}"></div>
      <div class="row externalOnly"><label><input type="checkbox" name="has_lintel"#{spec.fetch('has_lintel', true) ? ' checked' : ''}> Include masonry lintel</label></div>
      <div class="row externalOnly"><label>Lintel bearing (mm)</label><input type="number" name="lintel_bearing_mm" value="#{esc.call(spec['lintel_bearing_mm'])}"></div>
      <div class="row externalOnly"><label>Lintel face recess (mm)</label><input type="number" name="lintel_recess_mm" value="#{esc.call(spec['lintel_recess_mm'])}"></div>
      </div><div class="actions"><button type="button" class="secondary" onclick="sketchup.close()">Cancel</button><button type="submit">#{existing_door ? 'Apply' : 'Insert'}</button></div></form>
      <script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script><script>let doorUnits=null;
      const families=#{family_json}; const selected='#{esc.call(spec['door_type'])}';
      let leafWidthMode=null;
      function updateEntryStyle(){const on=document.getElementById('door_type').value==='external_hinged',style=document.querySelector('[name="door_style"]').value;document.querySelector('.entryStyle').classList.toggle('hidden',!on);document.querySelector('[name="door_style"]').disabled=!on;for(const [group,visible] of [['leafLayout',on&&['solid_timber','timber_glazed','aluminium_glazed'].includes(style)],['leafGlass',on&&['timber_glazed','aluminium_glazed'].includes(style)]])document.querySelectorAll('.'+group).forEach(row=>{row.classList.toggle('hidden',!visible);row.querySelectorAll('input,select').forEach(input=>input.disabled=!visible)});doorUnits?.refresh();}
      ['door_type','door_class'].forEach(id=>document.getElementById(id).addEventListener('change',()=>setTimeout(updateEntryStyle,0)));document.querySelector('[name="door_style"]').addEventListener('change',updateEntryStyle);setTimeout(updateEntryStyle,0);
      function updateInternalDoorWidth(){const type=document.getElementById('door_type').value,on=['internal_hinged','cavity'].includes(type),width=document.querySelector('[name="width_mm"]'),frame=Number(document.querySelector('[name="frame_width_mm"]').value||50);if(leafWidthMode===null){if(on)width.value=Number(width.value)-2*frame;}else if(on!==leafWidthMode){width.value=on?820:Number(width.value)+2*frame;}leafWidthMode=on;document.getElementById('doorWidthLabel').textContent=on?'Door leaf width (mm) — standard 820':'Opening width (mm)';document.querySelectorAll('.cavityDirection').forEach(e=>{e.classList.toggle('hidden',type!=='cavity');e.querySelector('select').disabled=type!=='cavity'});doorUnits?.refresh();}
      ['door_type','door_class'].forEach(id=>document.getElementById(id).addEventListener('change',()=>setTimeout(updateInternalDoorWidth,0)));setTimeout(updateInternalDoorWidth,0);
      function updateSlidingPanels(){let on=['sliding','stacker_sliding'].includes(document.getElementById('door_type').value);document.querySelectorAll('.slidingPanels').forEach(e=>{e.classList.toggle('hidden',!on);e.querySelectorAll('select').forEach(s=>s.disabled=!on)})}
      ['door_type','door_class'].forEach(id=>document.getElementById(id).addEventListener('change',()=>setTimeout(updateSlidingPanels,0)));setTimeout(updateSlidingPanels,0);
      function updateLights(){let eligible=#{DoorLights::TYPES.to_json}.includes(document.getElementById('door_type').value),side=document.getElementById('sidelights').value,top=document.getElementById('highlight').value==='true';let show={entryLights:eligible,leftLight:eligible&&['left','both'].includes(side),rightLight:eligible&&['right','both'].includes(side),topLight:eligible&&top,lightGlass:eligible&&(side!=='none'||top)};Object.entries(show).forEach(([c,on])=>document.querySelectorAll('.'+c).forEach(e=>{e.classList.toggle('hidden',!on);e.querySelectorAll('input,select').forEach(x=>x.disabled=!on)}));doorUnits?.refresh();}
      ['door_type','door_class','frame_type'].forEach(id=>document.getElementById(id).addEventListener('change',()=>setTimeout(updateLights,0)));setTimeout(updateLights,0);
      function updateDoorFields(){const klass=document.getElementById('door_class').value,type=document.getElementById('door_type');const before=type.value||selected;type.innerHTML=families[klass].map(v=>`<option value="${v}">${v==='external_hinged'?'External door':v.replaceAll('_',' ')}</option>`).join('');type.value=families[klass].includes(before)?before:families[klass][0];const garage=klass==='Garage Doors',external=klass==='External Doors',hinged=['external_hinged','internal_hinged','pivot','french','double_hinged'].includes(type.value),square=type.value==='square_set',aluminium=document.getElementById('frame_type').value==='aluminium_frame';document.querySelectorAll('.garageOnly').forEach(e=>e.classList.toggle('hidden',!garage));document.querySelectorAll('.nonGarage').forEach(e=>e.classList.toggle('hidden',garage));document.querySelectorAll('.externalOnly').forEach(e=>e.classList.toggle('hidden',!external));document.querySelectorAll('.hingedOnly').forEach(e=>e.classList.toggle('hidden',!hinged||garage));document.querySelectorAll('.swingOnly').forEach(e=>e.classList.toggle('hidden',!hinged));document.querySelectorAll('.nonSquare').forEach(e=>e.classList.toggle('hidden',square));document.querySelectorAll('.timberJamb').forEach(e=>e.classList.toggle('hidden',garage||aluminium));document.querySelectorAll('.aluminiumFrame').forEach(e=>e.classList.toggle('hidden',garage||!aluminium));}
      document.getElementById('door_class').addEventListener('change',updateDoorFields);document.getElementById('door_type').addEventListener('change',updateDoorFields);document.getElementById('doorForm').addEventListener('submit',e=>{e.preventDefault();if(doorUnits&&!doorUnits.sync())return;const f=new FormData(e.target),v=Object.fromEntries(f);['garage_motorised','include_door_stop','has_lintel'].forEach(k=>v[k]=f.get(k)==='on');sketchup.save_door(JSON.stringify(v));});updateDoorFields();
      </script><script>if(#{MeasurementUnits.imperial?.to_json})doorUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',#{%w[width_mm height_mm offset_mm left_sidelight_mm right_sidelight_mm highlight_height_mm frame_width_mm leaf_thickness_mm internal_architrave_width_mm internal_architrave_thickness_mm leaf_left_stile_mm leaf_right_stile_mm leaf_top_rail_mm leaf_bottom_rail_mm leaf_mullion_mm lintel_bearing_mm lintel_recess_mm].map{|key|'[name="'+key+'"]'}.to_json});</script></body></html>
    HTML
    @door_dialog&.close if @door_dialog
    @door_dialog = UI::HtmlDialog.new(dialog_title: 'Solid Building Group — Door', preferences_key: 'sbg_door_editor', scrollable: true, resizable: true, width: 600, height: 760, style: UI::HtmlDialog::STYLE_DIALOG)
    component_choices = %w[door jamb architrave hardware].to_h { |slot| [slot, {'id'=>spec[slot+'_product_id'], 'name'=>spec[slot+'_product_name']}] }
    component_style = '<style>body{font:14px "Segoe UI",sans-serif;background:#f7f9fb;color:#17334a;margin:20px}.grid{display:block}details{border-top:1px solid #dbe3e9;margin-top:16px;padding-top:12px}summary{font-weight:600;cursor:pointer}.component-fields{display:grid;grid-template-columns:1fr 1fr;gap:12px 20px;margin-top:14px}.component-choice{grid-column:1/-1;display:flex;align-items:center;gap:12px;padding-bottom:10px;border-bottom:1px solid #e2e7ec}.component-choice span{flex:1}.component-choice button{padding:5px 9px}.hidden{display:none!important}.row input[type=checkbox]{width:auto}.actions{position:sticky;bottom:0;background:#f7f9fb;padding:14px 0;border-top:1px solid #dbe3e9}h2{font-size:20px}</style>'
    components_script = File.read(File.join(__dir__,'ui','opening_colours.js'))+File.read(File.join(__dir__,'ui','opening_trim_choices.js'))+File.read(File.join(__dir__,'ui','door_components.js'))
    html=html.sub('</body>', component_style+'<script>const doorComponents='+ProjectLibrary.javascript(component_choices)+';const doorTrimSpec='+ProjectLibrary.javascript(spec)+';const doorHardwareChoices='+ProjectLibrary.javascript(DoorHardware.catalogue.map { |r|r.slice('id','name','allowed_door_types','hardware_role') })+';'+components_script+'</script></body>')
    @door_dialog.set_html(html)
    OpeningColours.attach(@door_dialog,'choose_door_colour')
    @door_dialog.add_action_callback('choose_door_hardware') do |_,context|
      begin
        DoorHardware.choose(@door_dialog,JSON.parse(context))
      rescue StandardError=>error
        UI.messagebox("SBG hardware selection: #{error.message}")
      end
    end
    @door_dialog.add_action_callback('choose_door_component') do |_,slot|
      raise 'Unknown door component' unless %w[door jamb architrave hardware internal_architrave external_architrave].include?(slot)
      trim = %w[internal_architrave external_architrave].include?(slot)
      category = trim ? OpeningTrims::CATEGORY : (slot=='door' || slot=='hardware' ? 'Doors' : nil)
      ProjectLibrary.choose(target:nil,category:category) do |record|
        record = trim ? OpeningTrims.choice(record) : record.slice('id','name')
        @door_dialog.execute_script("receiveDoorComponent(#{ProjectLibrary.javascript(slot)},#{ProjectLibrary.javascript(record)})") if @door_dialog.visible?
      end
    rescue StandardError=>error
      UI.messagebox("SBG door selection: #{error.message}")
    end
    @door_dialog.add_action_callback('close') { @door_dialog.close }
    @door_dialog.add_action_callback('save_door') do |_dialog, payload|
      values = (existing_spec || {}).merge(JSON.parse(payload))
      begin
        DoorHardware.validate(values)
        OpeningTrims.validate(values)
        OpeningColours.validate(values)
        TimberGlazedEntry.validate_style(values)
      rescue ArgumentError, TypeError => error
        UI.messagebox("SBG door settings: #{error.message}")
        next
      end
      values['include_highlight'] = values['include_highlight']=='true'
      values['door_class'] = values['door_class']
      values['width_mm'] = values['width_mm'].to_f; values['height_mm'] = values['height_mm'].to_f; values['segment_index'] = values['segment_index'].to_i
      values['frame_width_mm'] = values['frame_width_mm'].to_f; values['leaf_thickness_mm'] = values['leaf_thickness_mm'].to_f
      if %w[internal_hinged cavity].include?(values['door_type'])
        values['leaf_width_mm']=values['width_mm'];values['width_mm']+=2*values['frame_width_mm']
      end
      values['internal_architrave_width_mm'] = values['internal_architrave_width_mm'].to_f; values['internal_architrave_thickness_mm'] = values['internal_architrave_thickness_mm'].to_f
      values['lintel_bearing_mm'] = values['lintel_bearing_mm'].to_f; values['lintel_recess_mm'] = values['lintel_recess_mm'].to_f
      values['opening_direction'] = values['swing_position'].to_s.end_with?('right') ? 'right' : 'left'
      values['opening_direction']=values['sliding_direction'] if %w[sliding stacker_sliding].include?(values['door_type'])
      values['opening_direction']=values['cavity_direction'] if values['door_type']=='cavity'
      offset = values['offset_mm'].to_s.strip.empty? ? nil : values['offset_mm'].to_f
      with_operation(existing_door ? 'Configure Solid Building Group door' : 'Insert Solid Building Group door') do |model|
        if existing_door
          previous = existing_spec
          model.entities.erase_entities(existing_door)
          wall.set_attribute(Generators::DICTIONARY, 'openings_json', Generators.wall_openings(wall).reject { |opening| opening['id'] == previous['id'] }.to_json)
          Generators.rebuild_wall(model, wall)
        end
        Generators.insert_door(model, wall, values['width_mm'], values['height_mm'], 0, segment_index: values['segment_index'], offset_mm: offset, options: values)
      end
      @door_dialog.close
    end
    @door_dialog.show
  end

  def configure_selected_door
    door = selected_sbg_group('door')
    unless door
      UI.messagebox('Solid Building Group Build: Select one SBG door first.')
      return
    end
    model = Sketchup.active_model
    wall = Generators.host_wall_for(model,door)
    spec = JSON.parse(door.get_attribute(Generators::DICTIONARY, 'door_spec_json', '{}'))
    show_door_editor_dialog(wall, door, spec)
    return
    fields = ['Door type', 'Door label', 'Opening width (mm)', 'Opening height / lintel height (mm)', 'Frame type', 'Frame finish', 'Frame width (mm)', 'Leaf thickness (mm)', 'Open direction', 'Architrave sides', 'Internal architrave width (mm)', 'Internal architrave thickness (mm)', 'Include masonry lintel', 'Lintel bearing (mm)', 'Lintel recess (mm)']
    defaults = [spec['door_type'], spec['label'], spec['width_mm'], spec['height_mm'], spec['frame_type'], spec['frame_finish'], spec['frame_width_mm'], spec['leaf_thickness_mm'], spec['opening_direction'], spec['architrave_sides'], spec['internal_architrave_width_mm'], spec['internal_architrave_thickness_mm'], spec['has_lintel'], spec['lintel_bearing_mm'], spec['lintel_recess_mm']]
    lists = [DOOR_FAMILIES.values.flatten.join('|'), '', '', '', 'aluminium|timber|uPVC|other', Catalogue::WINDOW_FRAME_FINISHES.keys.join('|'), '', '', 'left|right', 'none|internal|both', '', '', 'true|false', '', '']
    input = MeasurementUnits.inputbox(fields, defaults, lists, 'Solid Building Group — Edit selected door', lengths: [2,3,6,7,10,11,13,14])
    return unless input
    values = fields.zip(input).to_h
    updated = spec.merge('door_type' => values['Door type'], 'label' => values['Door label'], 'width_mm' => values['Opening width (mm)'].to_f, 'height_mm' => values['Opening height / lintel height (mm)'].to_f, 'frame_type' => values['Frame type'], 'frame_finish' => values['Frame finish'], 'frame_width_mm' => values['Frame width (mm)'].to_f, 'leaf_thickness_mm' => values['Leaf thickness (mm)'].to_f, 'opening_direction' => values['Open direction'], 'architrave_sides' => values['Architrave sides'], 'internal_architrave_width_mm' => values['Internal architrave width (mm)'].to_f, 'internal_architrave_thickness_mm' => values['Internal architrave thickness (mm)'].to_f, 'has_lintel' => values['Include masonry lintel'].to_s == 'true', 'lintel_bearing_mm' => values['Lintel bearing (mm)'].to_f, 'lintel_recess_mm' => values['Lintel recess (mm)'].to_f)
    with_operation('Configure Solid Building Group door') do |active_model|
      active_model.entities.erase_entities(door)
      openings = Generators.wall_openings(wall).reject { |opening| opening['id'] == spec['id'] }
      wall.set_attribute(Generators::DICTIONARY, 'openings_json', openings.to_json)
      Generators.rebuild_wall(active_model, wall)
      Generators.insert_door(active_model, wall, updated['width_mm'], updated['height_mm'], updated['sill_mm'].to_f, segment_index: updated['segment_index'].to_i, offset_mm: updated['offset_mm'].to_f, options: updated.reject { |key, _| %w[kind segment_index offset_mm width_mm height_mm sill_mm].include?(key) })
    end
  end

  def install_menu
    menu = UI.menu('Extensions').add_submenu('SBG SketchUp')
    menu.add_item('Check Model Update') { ProjectUpgrade.show }
    menu.add_item('AI Workflow Controller') { AIWorkflowController.show }
    menu.add_item('Start AI Collaboration') { AICollaboration.start }
    ToolPalette.workflow_commands.each { |command| menu.add_item(command) }

    menu.add_separator
    more = menu.add_submenu('More Tools')

    project = more.add_submenu('Project and display')
    add_menu_command(project, 'Align project axes to selected wall', 'edit.svg') { ProjectOrientation.align_selected }
    add_menu_command(project, 'Show SBG wall finishes', 'wall.svg') { with_operation('Show SBG wall finishes') { |model| Generators.set_wall_display(model, :finishes) } }
    add_menu_command(project, 'Show SBG wall framing', 'wall.svg') { with_operation('Show SBG wall framing') { |model| Generators.set_wall_display(model, :framing) } }

    walls = more.add_submenu('Walls and openings')
    add_menu_command(walls, 'Build continuous wall from selected edges', 'wall.svg') { build_wall }
    add_menu_command(walls, 'Edit selected SBG wall', 'edit.svg') { configure_selected_wall }
    add_menu_command(walls, 'Insert window into selected SBG wall', 'window.svg') { insert_fixed_window }
    add_menu_command(walls, 'Edit selected SBG window', 'edit.svg') { configure_selected_window }
    add_menu_command(walls, 'Insert door into selected SBG wall', 'door.svg') { insert_external_door }
    add_menu_command(walls, 'Edit selected SBG door', 'edit.svg') { configure_selected_door }

    floors = more.add_submenu('Floors and structure')
    add_menu_command(floors, 'Build slab from selected face', 'floor.svg') { with_operation('Solid Building Group slab') { |model| Generators.create_face_skin(model, 'Slab', Catalogue.slabs, 'SB_SLABS') } }
    add_menu_command(floors, 'Build bearer and joist floor from selected face', 'floor.svg') { with_operation('Solid Building Group bearer and joist floor') { |model| Generators.create_bearer_joist_floor(model) } }
    add_menu_command(floors, 'Build ceiling from selected face', 'floor.svg') { with_operation('Solid Building Group ceiling') { |model| Generators.create_face_skin(model, 'Ceiling', Catalogue.ceilings, 'SB_CEILINGS') } }
    add_menu_command(floors, 'Build structural member from selected edge', 'beam.svg') { with_operation('Solid Building Group structural member') { |model| Generators.create_structural_member(model) } }
    add_menu_command(floors, 'Build structural post from selected vertex', 'column.svg') { with_operation('Solid Building Group structural post') { |model| Generators.create_structural_post(model) } }
    add_menu_command(floors, 'Build straight stair from selected edge', 'stairs.svg') { with_operation('Solid Building Group straight stair') { |model| Generators.create_straight_stair(model) } }

    roofs = more.add_submenu('Roofs and flashings')
    add_menu_command(roofs, 'Build skillion roof from selected face', 'roof.svg') { with_operation('Solid Building Group skillion roof') { |model| Generators.create_skillion(model) } }
    add_menu_command(roofs, 'Build gable roof from selected face', 'roof.svg') { with_operation('Solid Building Group gable roof') { |model| Generators.create_gable_roof(model) } }
    HipRoof.install_menu(roofs)
    CompoundRoof.install_menu(roofs)
    Flashings.install(roofs)

    documentation = more.add_submenu('Documentation and QA')
    OpeningPlanLabels.install_menu(documentation)
    add_menu_command(documentation, 'Check SBG material library', 'components.svg') { UI.messagebox(LibraryAdapter.status_message) }
    add_menu_command(documentation, 'Run Solid Building Group QA', 'job_info.svg') { QA.audit(Sketchup.active_model) }
    add_menu_command(documentation, 'Show Solid Building Group Build list', 'job_info.svg') { QA.build_list(Sketchup.active_model) }
  end

  def install_context_menu
    return if @sbg_context_menu_installed

    UI.add_context_menu_handler do |menu|
      if selected_sbg_group('wall')
        menu.add_item('Solid Building Group — Edit wall') { configure_selected_wall }
      elsif selected_sbg_group('window')
        menu.add_item('Solid Building Group — Edit window') { configure_selected_window }
      elsif selected_sbg_group('door')
        menu.add_item('Solid Building Group — Edit door') { configure_selected_door }
      end
    end
    @sbg_context_menu_installed = true
  end

  ToolPalette.install
  StairDesignerPrototype.install
  install_menu unless file_loaded?(__FILE__)
  install_context_menu
  WallEditTools.install
  ProjectOrientation.install_defaults
  raise LoadError, 'SBG release changed during startup; restart with one complete release.' unless ReleaseState.complete_boot(File.dirname(__dir__))
  file_loaded(__FILE__)
end
