# frozen_string_literal: true
require 'json'
require_relative 'wall_assembly'
require_relative 'wall_skirting'
require_relative 'project_library'
require_relative 'construction_defaults'

module SolidBuildingGroupBuild
  module WallLibrary
    extend self

    def component_defaults(parameters)
      defaults = parameters['profile_name'].to_s.match?(/brick veneer/i) ? {'lintels'=>true,'wall_ties'=>true,'flashings'=>true} : {}
      defaults['lintels'] = true if parameters['construction_type'] == 'masonry'
      defaults.merge(parameters.fetch('assembly_components', {}))
    end

    def start
      profile = 'Brick veneer - NSW'
      parameters = Generators.default_wall_parameters(profile, 2700, 'Right')
      parameters['assembly_components'] = component_defaults(parameters)
      materials = LibraryAdapter.texture_choices(['Masonry'])
      lining = LibraryAdapter.texture_choices(target: 'wall.internal.lining')
      LibraryAdapter::INTERNAL_LINING_CHOICES.each { |name| lining[name] ||= nil }
      framing = LibraryAdapter.texture_choices(target: 'wall.framing')
      selected = materials.find { |_name, record| record['id'] == parameters['external_finish_material_id'] }&.first || materials.keys.first
      frame = LibraryAdapter.framing_record(parameters)
      frame_name = framing.find { |_name, record| frame && record['id'] == frame['id'] }&.first || framing.keys.first
      lining_default = parameters['internal_lining_material_name'] || 'Gyprock 10mm Standard'
      lining_default = 'Gyprock 10mm Standard' unless lining.key?(lining_default)
      type = SolidBuildingGroupBuild::WALL_TYPE_TO_PROFILE.key(profile)
      SolidBuildingGroupBuild.show_wall_editor_dialog(nil, parameters, type, materials, lining, framing, selected, lining_default, frame_name) do |configured|
        model = Sketchup.active_model
        model.select_tool(DrawWallTool.new(configured.fetch('profile_name'), configured.fetch('wall_height_mm'), configured.fetch('external_side'), parameters: configured))
      end
    end

    def html(html, parameters, new_wall: false, defaults_editor: false, initial_preset: nil, omitted_face: nil)
      layers = WallAssembly.layers_for(parameters)
      if omitted_face
        row = layers.find { |layer| layer['id'] == omitted_face }
        row&.merge!('enabled'=>false, 'thickness_mm'=>0, 'representation'=>'recorded', 'omitted_by_ceiling_fit'=>true)
      end
      previews = {}
      dimensions = {}
      LibraryAdapter.texture_choices.each do |label, record|
        dimensions[label]=record.slice('thickness','dimension_units','dimensions_not_applicable')
        dimensions[label]['section_depth_mm']=record['section_depth_mm'] if record['id'].to_s.start_with?('us.')
        path = LibraryAdapter.preview_path(record)
        next unless path && File.file?(path)
        image = 'file:///'+URI::DEFAULT_PARSER.escape(path.tr('\\','/'))
        previews[label] = image
        previews[record['id']] = image
      end
      data = { anchor: parameters.fetch('assembly_anchor', 'outer'), layer_stack: parameters['layer_stack'], layers: layers, components: component_defaults(parameters), new_wall: new_wall, material_previews: previews, material_dimensions: dimensions, skirting: WallSkirting.settings(parameters), construction_defaults: defaults_editor ? {} : ConstructionDefaults.project, defaults_editor:defaults_editor, initial_preset:initial_preset }
      data[:unresolved_masonry_material_ids]=layers.select { |row| row['role']=='masonry' && !row['material_id'].to_s.empty? && !LibraryAdapter.texture_record(row['material_id']) }.map { |row| row['material_id'] }.uniq
      data[:finish_textures]=LibraryAdapter.texture_materials(['Rendering']).map { |r| {'id'=>r['id'],'name'=>r['name']} }
      data[:us_residential]=LibraryAdapter.us_residential?
      data[:imperial_layer_dimensions]=data[:us_residential] && MeasurementUnits.imperial?
      data[:finish_texture_ids]=%w[external_finish_material_id internal_masonry_material_id].map { |key| BaggedBrick.record(parameters[key]).to_h['finish_texture_material_id'] }
      script = File.read(File.join(__dir__, 'ui', 'ordered_layers.js'))+"\n"+File.read(File.join(__dir__, 'ui', 'wall_library.js'))
      script += "\n" + finish_colour_script
      script += "\n" + File.read(File.join(__dir__, 'ui', 'wall_finish_texture.js'))
      json = JSON.generate(data).gsub('</', '<\\/')
      html.sub('</body>', "<script>window.sbgWallLibrary=#{json};</script><script>#{script}</script></body>")
    end

    def finish_colour_script
      File.read(File.join(__dir__, 'ui', 'wall_finish_colour.js'))
    end

    def finish_colour(record)
      raise 'Choose a swatch from Colours.' unless record['category']=='Colours'
      hex=record['colour'].to_s
      rgb=record['material_rgb']
      if !hex.match?(/\A#[0-9a-f]{6}\z/i) && rgb.is_a?(Array) && rgb.length==3 && rgb.all?{|value|value.is_a?(Integer)&&value.between?(0,255)}
        hex='#'+rgb.map{|value|'%02x'%value}.join
      end
      raise 'This swatch needs a valid colour value.' unless hex.match?(/\A#[0-9a-f]{6}\z/i)
      hex.downcase
    end

    def attach_finish_colours(editor)
      editor.add_action_callback('choose_wall_finish_texture') do |_,field|
        begin
          raise 'Unknown wall finish texture.' unless %w[masonry_finish_texture_id internal_masonry_finish_texture_id].include?(field)
          ProjectLibrary.choose(target:nil,category:'Rendering') do |record|
            raise 'Choose a texture from Rendering.' unless record['category']=='Rendering'
            path=LibraryAdapter.texture_path(record)
            choice={'field'=>field,'id'=>record['id'],'name'=>record['name'],
              'preview_image'=>path && 'file:///'+URI::DEFAULT_PARSER.escape(path.tr('\\','/'))}
            editor.execute_script("window.receiveWallFinishTexture(#{ProjectLibrary.javascript(choice)})") if editor.visible?
          end
        rescue StandardError=>error
          UI.messagebox("Finish texture: #{error.message}")
        end
      end
      editor.add_action_callback('choose_wall_finish_colour') do |_,field|
        begin
          raise 'Unknown wall finish colour.' unless %w[masonry_finish_colour_hex internal_masonry_finish_colour_hex cladding_colour_hex].include?(field)
          ProjectLibrary.choose(target:nil,category:'Colours') do |record|
            choice={'field'=>field,'hex'=>finish_colour(record),'name'=>record['name']}
            editor.execute_script("window.receiveWallFinishColour(#{ProjectLibrary.javascript(choice)})") if editor.visible?
          end
        rescue StandardError=>error
          UI.messagebox("Finish colour: #{error.message}")
        end
      end
    end

    def apply(parameters, payload, optional_lining: false)
      return parameters if payload.nil? || payload.empty?
      data = JSON.parse(payload)
      remove_stack=parameters['layer_stack'] && data.key?('layer_stack') && data['layer_stack'].nil?
      if data.key?('layer_stack')
        parameters=parameters.merge('layer_stack'=>data['layer_stack'])
        parameters=parameters.reject{|key,_|key=='layer_stack'} unless data['layer_stack']
      end
      result=WallAssembly.apply(parameters, layers: data.fetch('layers'), components: data.fetch('components', {}), optional_lining: optional_lining)
      if remove_stack
        result['overall_thickness_mm']=if result['construction_type']=='masonry'
          data.fetch('layers').select{|row|row['core'] && %w[masonry cavity].include?(row['role'])}.sum{|row|row['thickness_mm'].to_f}
        else
          %w[external_finish_mm external_cavity_mm stud_depth_mm internal_lining_mm].sum{|key|result[key].to_f}
        end
      end
      if data.key?('anchor')
        raise ArgumentError, 'Choose outside face or frame face.' unless %w[outer frame].include?(data['anchor'])
        result['assembly_anchor'] = data['anchor'] if data['anchor'] != 'outer' || parameters.key?('assembly_anchor')
      end
      if data.key?('skirting')
        config=WallSkirting.settings('skirting'=>data['skirting'])
        result['skirting']=config if config['enabled'] || parameters.key?('skirting')
      end
      result
    end
  end
end
