# frozen_string_literal: true

require 'json'
require 'base64'
require 'date'
require 'securerandom'
require 'fileutils'
require_relative 'trace_setup'
require_relative 'drawing_packet'
require_relative 'ai_packet_assist'
require_relative 'measurement_units'
require_relative 'imperial_import'
require_relative 'project_library'
require_relative 'construction_defaults'
require_relative 'free_draw_setup'
require_relative 'material_summary'

module SolidBuildingGroupBuild
  module JobInfo
    extend self

    D = 'solid_building_group_build'
    SCHEMA = 2
    DEFAULTS_FILE = File.join(ENV.fetch('LOCALAPPDATA'), 'SBG SketchUp', 'company_defaults.json')
    LEGACY_DEFAULTS_FILE = File.join(__dir__, 'company_defaults.json')
    UI_FILE = File.join(__dir__, 'ui', 'project_setup.html')

    COMPANY = %w[company_name legal_name company_address phone abn acn licence designer company_notes logo_data logo_source default_country default_measurement_system default_save_location output_folder].freeze
    PROJECT = %w[project_name proposed_works client job_address suburb state postcode lot deposited_plan reference revision revision_date project_designer builder storeys stage construction_preset drawing_method dwelling_mode measurement_system country save_location].freeze
    SITE = %w[site_area_m2 wind bal flood soil zoning heritage].freeze
    STAGES = %w[Concept Design Approved].freeze
    DRAWING_TYPES = %w[architectural_packet survey site_plan floor_plan elevation section window_schedule door_schedule other].freeze
    PRESETS = [
      'Use existing SBG assembly selections',
      'SBG brick veneer starting preset',
      'SBG lightweight cladding starting preset',
      'SBG mixed external wall starting preset'
    ].freeze

    def blank_data(defaults = {})
      {
        'schema' => SCHEMA,
        'company' => {'company_name' => '','default_country'=>'Australia','default_measurement_system'=>'metric','default_save_location'=>'','output_folder'=>''}.merge(defaults),
        'project' => {'stage' => 'Concept', 'state' => (defaults.fetch('default_country','Australia')=='Australia' ? 'NSW' : ''), 'storeys' => '1', 'construction_preset' => PRESETS.first, 'drawing_method'=>'', 'dwelling_mode'=>'', 'measurement_system'=>%w[metric imperial].include?(defaults['default_measurement_system']) ? defaults['default_measurement_system'] : 'metric', 'country'=>defaults.fetch('default_country','Australia').to_s, 'save_location'=>defaults['default_save_location'].to_s},
        'free_draw_units' => [],
        'site' => {},
        'drawings' => [],
        'levels' => [default_level],
        'drawing_packets' => {'architectural' => nil, 'survey' => nil}
      }
    end

    def default_level
      {'id' => 'ground-floor', 'name' => 'Ground Floor', 'rl_mm' => '0', 'floor_to_floor_mm' => '2700', 'confirmed' => false}
    end

    def company_defaults
      defaults_path = File.file?(DEFAULTS_FILE) ? DEFAULTS_FILE : LEGACY_DEFAULTS_FILE
      File.file?(defaults_path) ? JSON.parse(File.read(defaults_path)) : {}
    rescue JSON::ParserError
      {}
    end

    def data(model)
      defaults = company_defaults
      stored = model.get_attribute(D, 'job_info_json')
      unless stored
        fresh=blank_data(defaults)
        imperial=[0,1].include?(model.options['UnitsOptions']['LengthUnit'])
        fresh['project']['measurement_system']=imperial ? 'imperial' : 'metric'
        fresh['project']['country']=imperial ? 'United States' : 'Australia'
        return fresh
      end
      clean = normalize(JSON.parse(stored), defaults)
      clean['company']['output_folder'] = defaults['output_folder'].to_s
      clean.merge('regional_setup_locked'=>true)
    rescue JSON::ParserError
      blank_data(defaults)
    end

    def normalize(value, defaults = {})
      source = value.is_a?(Hash) ? value : {}
      clean = blank_data(defaults)
      # Saved projects retain their original settings when company defaults change.
      clean['project'].merge!('state'=>'NSW','measurement_system'=>'metric','country'=>'','save_location'=>'')
      clean['company'].merge!(string_hash(source['company'], COMPANY))
      clean['project'].merge!(string_hash(source['project'], PROJECT))
      clean['project']['drawing_method'] = source.dig('project','drawing_method').to_s
      # Existing imported projects retain their route without a migration prompt.
      clean['project']['drawing_method'] = 'plans' if source['project'].is_a?(Hash) && !source['project'].key?('drawing_method')
      clean['free_draw_units'] = Array(source['free_draw_units']).select { |row| row.is_a?(Hash) }.map { |row| {'id'=>row['id'].to_s,'name'=>row['name'].to_s.strip} }
      clean['site'].merge!(string_hash(source['site'], SITE.flat_map { |key| [key, "#{key}_source"] }))
      clean['drawings'] = Array(source['drawings']).map { |row| normalize_drawing(row) }
      clean['levels'] = Array(source['levels']).map { |row| normalize_level(row) }
      clean['levels'] = [default_level] if clean['levels'].empty?
      packets = source['drawing_packets'].is_a?(Hash) ? source['drawing_packets'] : {}
      clean['drawing_packets'] = {
        'architectural' => packets['architectural'].is_a?(Hash) ? packets['architectural'] : nil,
        'survey' => packets['survey'].is_a?(Hash) ? packets['survey'] : nil
      }
      unless %w[single multi].include?(clean['project']['dwelling_mode'])
        clean['project']['dwelling_mode'] = ''
      end
      clean['project']['measurement_system'] = 'metric' unless %w[metric imperial].include?(clean['project']['measurement_system'])
      inherit_unit_alignment_review(clean.dig('drawing_packets', 'architectural'))
      clean
    end

    def inherit_unit_alignment_review(packet)
      return unless packet.is_a?(Hash) && packet['plan_area_registration_required']
      areas = Array(packet['plan_areas'])
      areas.each do |area|
        next if area['level_id'] == 'ground-level'
        ground = areas.find { |row| row['unit_id'] == area['unit_id'] && row['level_id'] == 'ground-level' }
        next unless ground && ground['alignment_state'] == 'confirmed'
        lower, upper = ground['site_alignment'], area['site_alignment']
        next unless lower.is_a?(Hash) && upper.is_a?(Hash)
        next unless lower['method'] == 'printed_dimensions_with_raster_outline_review' && upper['method'] == lower['method']
        next unless ground['plan_page'] == area['plan_page']
        a, b = lower['source_to_site_pdf'], upper['source_to_site_pdf']
        next unless a.is_a?(Array) && b.is_a?(Array) && a.length == 4 && b.length == 4
        next unless [0, 1, 3].all? { |i| (a[i].to_f - b[i].to_f).abs < 0.000001 }
        area['alignment_state'] = 'confirmed'
        area['alignment_review_inherited_from'] = ground['id']
      end
    end

    def string_hash(source, keys)
      source = {} unless source.is_a?(Hash)
      keys.each_with_object({}) do |key, result|
        result[key] = source[key].to_s if source.key?(key)
      end
    end

    def normalize_drawing(row)
      row = {} unless row.is_a?(Hash)
      kind = row['kind'].to_s
      kind = 'other' unless DRAWING_TYPES.include?(kind)
      {
        'id' => row['id'].to_s.empty? ? SecureRandom.uuid : row['id'].to_s,
        'kind' => kind,
        'title' => row['title'].to_s,
        'path' => row['path'].to_s,
        'sheet' => row['sheet'].to_s,
        'revision' => row['revision'].to_s,
        'level_id' => row['level_id'].to_s,
        'scale_note' => row['scale_note'].to_s,
        'source_pdf' => row['source_pdf'].to_s,
        'page' => row['page'].to_i,
        'detections' => Array(row['detections']).map(&:to_s),
        'confirmed' => row['confirmed'] == true
      }
    end

    def normalize_level(row)
      row = {} unless row.is_a?(Hash)
      {
        'id' => row['id'].to_s.empty? ? SecureRandom.uuid : row['id'].to_s,
        'name' => row['name'].to_s,
        'rl_mm' => number_string(row['rl_mm'], '0'),
        'floor_to_floor_mm' => number_string(row['floor_to_floor_mm'], '2700'),
        'plan_page' => row['plan_page'].to_i,
        'underlay_path' => row['underlay_path'].to_s,
        'model_width_mm' => number_string(row['model_width_mm'], '0'),
        'origin_x_mm' => number_string(row['origin_x_mm'], '0'),
        'origin_y_mm' => number_string(row['origin_y_mm'], '0'),
        'confirmed' => row['confirmed'] == true
      }
    end

    def number_string(value, fallback)
      number = Float(value)
      raise ArgumentError unless number.finite?
      number.to_s
    rescue ArgumentError, TypeError
      fallback
    end

    def validate!(value)
      project = value.fetch('project')
      raise 'Choose Concept, Design or Approved.' unless STAGES.include?(project['stage'])
      storeys = Integer(project['storeys'])
      raise 'Storeys must be between 1 and 4.' unless storeys.between?(1, 4)
      revision_date = project['revision_date'].to_s.strip
      Date.iso8601(revision_date) unless revision_date.empty?
      names = value.fetch('levels').map { |level| level['name'].strip.downcase }
      raise 'Every level needs a name.' if names.any?(&:empty?)
      raise 'Level names must be unique.' unless names.uniq.length == names.length
      value.fetch('levels').each do |level|
        raise "Level #{level['name']} needs a numeric RL." unless Float(level['rl_mm']).finite?
        height = Float(level['floor_to_floor_mm'])
        raise "Level #{level['name']} needs a positive floor-to-floor height." unless height.positive?
      end
      true
    rescue Date::Error
      raise 'Revision date must use YYYY-MM-DD.'
    rescue ArgumentError, TypeError
      raise 'Storeys and level dimensions must be valid numbers.'
    end

    def save(model, value, defaults = false)
      unless value.is_a?(Hash) && value['project'].is_a?(Hash) && value['levels'].is_a?(Array) && value['drawings'].is_a?(Array)
        raise 'Project setup data is incomplete. Reopen Project Setup; the saved setup has not been changed.'
      end
      raise 'The active model changed. Reopen Project Setup.' unless model == Sketchup.active_model
      clean = normalize(value)
      stored_setup=model.get_attribute(D,'job_info_json')
      if stored_setup
        previous_system=normalize(JSON.parse(stored_setup)).dig('project','measurement_system')
        if clean.dig('project','measurement_system')!=previous_system
          raise 'This project keeps the regional setup selected when it was created. Start a new project to use a different setup.'
        end
      else
        clean['project']['country']=clean.dig('project','measurement_system')=='imperial' ? 'United States' : 'Australia'
      end
      clean = DrawingPacket.prepare_trace_handoff(clean) unless clean.dig('project','drawing_method')=='free_draw'
      clean['project']['builder'] = clean.dig('company', 'company_name').to_s
      validate!(clean)
      drawing_default = clean.dig('project','save_location').to_s.strip
      if defaults && !drawing_default.empty?
        drawing_default = project_drawing_folder(clean)
      end
      model.start_operation('SBG save project setup', true)
      begin
        if ConstructionDefaults.new_project?(model)
          imperial = clean.dig('project','measurement_system') == 'imperial'
          if imperial
            model.set_attribute(D, 'project_material_catalogue', 'us_residential')
          else
            model.delete_attribute(D, 'project_material_catalogue')
          end
          unless model.get_attribute(D,ConstructionDefaults::KEY)
            choices = ConstructionDefaults.company(us:imperial)
            model.set_attribute(D,ConstructionDefaults::KEY,JSON.generate(choices))
          end
        end
        model.set_attribute(D, 'job_info_json', JSON.generate(clean))
        model.set_attribute(D, 'project_setup_schema', SCHEMA)
        MeasurementUnits.apply_model_units(model, clean.dig('project','measurement_system'))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      if defaults
        drawing_default = company_defaults['default_save_location'].to_s if drawing_default.empty?
        company = clean['company'].merge('default_save_location'=>drawing_default)
        save_company_defaults(company)
      end
      clean.merge('regional_setup_locked'=>true)
    end

    def save_company_defaults(company)
      clean = string_hash(company, COMPANY)
      folder = clean['output_folder'].to_s.strip
      unless folder.empty? || (File.directory?(folder) && File.absolute_path(folder) == folder.tr('\\', '/'))
        raise ProjectStorageError, 'The SBG output folder must be an existing absolute folder.'
      end
      clean['output_folder'] = folder
      FileUtils.mkdir_p(File.dirname(DEFAULTS_FILE))
      temporary = DEFAULTS_FILE + '.tmp'
      File.write(temporary, JSON.generate(clean))
      File.rename(temporary, DEFAULTS_FILE)
    end

    class ProjectStorageError < StandardError; end

    def output_folder
      folder = company_defaults['output_folder'].to_s.strip
      raise ProjectStorageError, 'Choose an SBG output folder in Company / Defaults and click Save company / defaults.' if folder.empty?
      raise ProjectStorageError, 'The SBG output folder must be an existing absolute folder.' unless File.directory?(folder) && File.absolute_path(folder) == folder.tr('\\', '/')
      folder
    end

    def project_drawing_folder(data)
      folder = data.dig('project', 'save_location').to_s.strip
      folder = data.dig('company', 'default_save_location').to_s.strip if folder.empty?
      raise ProjectStorageError, 'Choose a project save folder in Project Setup, or save the model first.' if folder.empty?
      raise ProjectStorageError, 'The project save location is not an existing absolute folder.' unless File.directory?(folder) && File.absolute_path(folder) == folder.tr('\\', '/')
      folder
    end

    def initial_save_path(model, clean)
      return nil unless model.path.to_s.empty?
      folder = project_drawing_folder(clean)
      name=clean.dig('project','project_name').to_s.strip
      raise 'Enter a project name before saving a new model.' if name.empty?
      name=name.gsub(/[<>:"\\\/|?*\x00-\x1f]/,'_').sub(/[ .]+\z/,'')
      raise 'Use a valid project name before saving a new model.' if name.empty? || name.match?(/\A(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|\z)/i)
      target=File.join(folder,name.sub(/\.skp\z/i,'')+'.skp')
      raise 'A file with this project name already exists. Choose another project name or open that file.' if File.exist?(target)
      target
    end

    def trace_handoff_missing(data)
      return FreeDrawSetup.status(data)['missing'] if FreeDrawSetup.selected?(data)
      return ManualTracePolicy.status(data)['missing'] if ManualTracePolicy.plan_only?(data)
      arch = data.dig('drawing_packets','architectural') || {}
      site = arch['site_registration'] || {}
      missing = []
      missing.concat(DrawingPacket.placement_review_missing(arch))
      finite = ->(value) { Float(value).finite? rescue false }
      if arch['plan_area_registration_required']
        matrix = site['site_to_model_affine']
        missing << 'compatible shared site transform' unless matrix.is_a?(Array) && matrix.length==6 && matrix.all?(&finite)
      elsif Array(arch['plan_areas']).any? { |area|area['site_alignment'].is_a?(Hash) }
        centre = site['rotation_centre_mm']
        missing << 'shared site rotation centre' unless centre.is_a?(Array) && centre.length==2 && centre.all?(&finite)
        missing << 'shared site rotation' unless finite.call(site['rotation_degrees'])
        missing << 'shared site origin' unless %w[origin_x_mm origin_y_mm].all? { |key|finite.call(site.dig('site_plan',key)) }
      end
      terrain = data.dig('drawing_packets','survey','terrain_evidence') || {}
      unless arch['plan_area_registration_required'] || data.dig('project','dwelling_mode') == 'multi'
        Array(arch['levels']).each do |level|
          angle = level['rotation_degrees'].to_f
          remainder = (angle / 90.0 - (angle / 90.0).round).abs
          missing << 'single-dwelling handoff preserving approved X/Y snapping' if remainder > 0.000001
        end
      end
      missing << 'survey overlay converted to approved packet format' if terrain['pdf_to_survey_affine']
      missing
    end

    def project_setup_status(data)
      return FreeDrawSetup.status(data) if FreeDrawSetup.selected?(data)
      status = TraceSetup.intake_status(data)
      arch = data.dig('drawing_packets','architectural') || {}
      handoff_missing = ManualTracePolicy.pending_conversion?(data) ? DrawingPacket.placement_review_missing(arch) : trace_handoff_missing(data)
      missing = status['missing'] + handoff_missing
      packets = data['drawing_packets'] || {}
      missing << 'compatible drawing import engines (reimport both documents with the same project measurement choice)' unless ManualTracePolicy.plan_only?(data) || DrawingPacket.compatible?(packets['architectural'], packets['survey'])
      missing << 'drawing import type selected' unless %w[single multi].include?(data.dig('project','dwelling_mode'))
      arch = data.dig('drawing_packets','architectural') || {}
      if !ManualTracePolicy.plan_only?(data) && arch['single_plan_alignment_required'] && (Array(arch['plan_areas']).empty? || Array(arch['plan_areas']).any? { |area|area['alignment_state']!='confirmed' })
        missing << 'building-to-site alignment reviewed'
      end
      status.merge('ready'=>missing.empty?,'missing'=>missing.uniq)
    end

    def selected_dwelling_mode(data)
      method=data.fetch('project',{}).fetch('drawing_method','plans')
      raise 'Choose Trace imported floor plans or Free Draw first.' unless %w[plans free_draw].include?(method)
      mode = data.dig('project','dwelling_mode')
      raise 'Select Single dwelling or Multiple dwellings before importing drawings.' unless %w[single multi].include?(mode)
      mode
    end

    def infer_drawing_type(path)
      name = File.basename(path).downcase
      return 'architectural_packet' if name.include?('architect') || name.include?('drawing set') || name.include?('plan set')
      return 'survey' if name.include?('survey')
      return 'site_plan' if name.include?('site')
      return 'elevation' if name.include?('elev')
      return 'section' if name.include?('section')
      return 'window_schedule' if name.include?('window') && name.include?('sched')
      return 'door_schedule' if name.include?('door') && name.include?('sched')
      return 'floor_plan' if name.include?('floor') || name.include?('plan')
      'other'
    end

    def drawing_record(path)
      {
        'id' => SecureRandom.uuid,
        'kind' => infer_drawing_type(path),
        'title' => File.basename(path, File.extname(path)),
        'path' => File.expand_path(path),
        'sheet' => '', 'revision' => '', 'level_id' => '', 'scale_note' => '',
        'source_pdf' => '', 'page' => 0, 'confirmed' => false
      }
    end

    def packet_role(role)
      {'elevations' => 'elevation', 'sections' => 'section'}[role.to_s] || role.to_s
    end

    def builder_role(role)
      {'elevation' => 'elevations', 'section' => 'sections', 'other' => nil, 'architectural_packet' => nil}[role.to_s] || role.to_s
    end

    def page_overrides(value, kind)
      Array(value['drawings']).each_with_object({}) do |drawing, result|
        next unless drawing['id'].to_s.start_with?("#{kind}-page-")
        role = builder_role(drawing['kind'])
        result[drawing['page'].to_i.to_s] = role ? [role] : []
      end
    end

    def merge_packet(value, packet, kind)
      clean = normalize(value)
      clean['drawing_packets'][kind] = packet
      source_pdf = packet.dig('source', 'pdf_path').to_s
      packet_levels = Array(packet['levels'])
      level_by_page = packet_levels.each_with_object({}) { |level, result| result[level['plan_page'].to_i] = level }
      relevant_pages = Array(packet['pages']).select do |page|
        role = packet_role(page['role'])
        kind == 'survey' || %w[survey site_plan floor_plan elevation section roof_plan].include?(role) ||
          (Array(page['detections']) & %w[window_schedule door_schedule]).any?
      end
      imported = relevant_pages.map do |page|
        level = level_by_page[page['page'].to_i]
        role = kind == 'survey' && page['role'] == 'supporting' ? 'survey' : packet_role(page['role'])
        {
          'id' => "#{kind}-page-#{page['page']}",
          'kind' => DRAWING_TYPES.include?(role) ? role : 'other',
          'title' => page['title'].to_s,
          'path' => (level && level['underlay_path']).to_s.empty? ? page['thumbnail_path'].to_s : level['underlay_path'].to_s,
          'sheet' => "PDF page #{page['page']}",
          'revision' => clean.dig('project', 'revision').to_s,
          'level_id' => level ? level['id'].to_s : '',
          'scale_note' => page['scale_denominator'] ? "1:#{page['scale_denominator']} - review required" : 'Scale review required',
          'source_pdf' => source_pdf,
          'page' => page['page'].to_i,
          'detections' => Array(page['detections']).map(&:to_s),
          'confirmed' => true
        }
      end
      clean['drawings'].reject! { |row| row['id'].start_with?("#{kind}-page-") }
      clean['drawings'].concat(imported)
      if kind == 'architectural'
        # Mixed unit/floor sheets require region registration before Trace.
        # Do not retain an earlier whole-page floor assignment on re-import.
        if packet['plan_area_registration_required']
          previous = clean['levels'].to_h { |level| [level['id'], level] }
          source_heights = Array(packet['plan_areas']).group_by { |area| area['level_id'] }.transform_values do |areas|
            candidates = areas.map { |area| Array(area['floor_rl_candidates_mm']) }.reduce { |a, b| a & b } || []
            candidates.length == 1 ? candidates.first.to_f : nil
          end
          base_height = source_heights.values.compact.min
          clean['levels'] = Array(packet['plan_areas']).group_by { |area| area['level_id'] }.map do |id, areas|
            existing = previous[id]
            candidates = areas.map { |area| Array(area['floor_rl_candidates_mm']) }.reduce { |a, b| a & b } || []
            proposed = source_heights[id] && base_height ? (source_heights[id] - base_height).to_s : '0'
            if existing && (existing['confirmed'] == true || existing['rl_mm'].to_f != 0)
              existing
            else
              default_level.merge('id' => id, 'name' => areas.first['level_name'], 'rl_mm' => proposed, 'confirmed' => false)
            end
          end
        end
        fields = packet['project_fields'].is_a?(Hash) ? packet['project_fields'] : {}
        {'client' => 'client_name', 'job_address' => 'street_address', 'suburb' => 'suburb', 'state' => 'state', 'postcode' => 'postcode', 'lot' => 'lot', 'deposited_plan' => 'deposited_plan'}.each do |target, source|
          clean['project'][target] = fields[source].to_s if clean['project'][target].to_s.empty? && !fields[source].to_s.empty?
        end
        project_name = fields['street_address'].to_s.strip
        project_name = fields['project_name'].to_s.strip if project_name.empty?
        clean['project']['project_name'] = project_name if clean['project']['project_name'].to_s.empty? && !project_name.empty?
        unless packet_levels.empty?
          clean['levels'] = packet_levels.map do |level|
            # The level datum records the finished-floor separation. This
            # editable construction height is floor-to-ceiling/wall height.
            floor_height = level['default_wall_height_mm'].to_f
            floor_height = 2700.0 unless floor_height.positive?
            {
              'id' => level['id'].to_s,
              'name' => level['name'].to_s,
              'rl_mm' => level['datum_mm'].to_s,
              'floor_to_floor_mm' => floor_height.to_s,
              'plan_page' => level['plan_page'].to_i,
              'underlay_path' => level['underlay_path'].to_s,
              'model_width_mm' => level['model_width_mm'].to_s,
              'origin_x_mm' => level.fetch('origin_x_mm', 0).to_s,
              'origin_y_mm' => level.fetch('origin_y_mm', 0).to_s,
              'confirmed' => true
            }
          end
        end
        site_area = packet.dig('site_evidence', 'basix', 'site_area_m2')
        unless site_area.nil?
          clean['site']['site_area_m2'] = site_area.to_s
          clean['site']['site_area_m2_source'] = "Architectural site plan, PDF page #{packet.dig('site_evidence', 'page')}"
        end
      end
      clean
    end

    def start
      model = Sketchup.active_model
      @dialog&.close
      @dialog = UI::HtmlDialog.new(dialog_title: 'SBG Project Setup', preferences_key: 'SBGProjectSetup', width: 860, height: 780, resizable: true, scrollable: true, style: UI::HtmlDialog::STYLE_DIALOG)
      @dialog.set_file(UI_FILE)
      install_callbacks(@dialog, model)
      current_dialog=@dialog
      @dialog.set_on_closed { ImperialImport.cancel(current_dialog) }
      @dialog.show
    end

    def install_callbacks(dialog, model)
      MaterialSummary.attach(dialog, model)
      ProjectLibrary.attach(dialog, embedded:true)
      ConstructionDefaults.attach(dialog,model)
      dialog.add_action_callback('pickProjectSaveLocation') do |_context|
        folder = UI.select_directory(title: 'Choose project save location')
        dialog.execute_script("window.setProjectSaveLocation(#{folder.to_json})") if folder
      end
      dialog.add_action_callback('pickOutputFolder') do |_context|
        folder = UI.select_directory(title: 'Choose SBG output folder')
        dialog.execute_script("window.setOutputFolder(#{folder.to_json})") if folder
      end
      dialog.add_action_callback('saveCompanyDefaults') do |_context,json|
        begin
          clean=normalize(JSON.parse(json))
          company=clean['company']
          raise 'Choose Metric or Imperial for default measurements.' unless %w[metric imperial].include?(company['default_measurement_system'])
          company['default_save_location'] = company_defaults['default_save_location'].to_s
          save_company_defaults(company)
          dialog.execute_script("window.setStatus('defaultsStatus','Company defaults saved.',false)")
        rescue StandardError=>error
          dialog.execute_script("window.setStatus('defaultsStatus',#{error.message.to_json},true)")
        end
      end
      dialog.add_action_callback('confirmPlanAlignment') do |_context,area_id,json|
        begin
        clean=normalize(JSON.parse(json))
        arch=clean.dig('drawing_packets','architectural') || {}
        survey=clean.dig('drawing_packets','survey') || {}
        area=Array(arch['plan_areas']).find { |row| row['id']==area_id }
        raise 'Review a calculated building alignment first.' unless area && area['alignment_state']=='confirmed' && area['site_alignment'].is_a?(Hash)
        raise 'Review all calculated building overlays before registering the survey.' unless Array(arch['plan_areas']).all? { |row| row['alignment_state']=='confirmed' && row['site_alignment'].is_a?(Hash) }
        raise 'This registration retry needs a verified single-dwelling survey.' unless clean.dig('project','dwelling_mode')=='single' && DrawingPacket.compatible?(arch,survey) && survey.dig('terrain_evidence','status')=='packet_locked'
        clean=save(model,clean,false)
        if DrawingPacket.engine_for(arch)=='metric'
          handle(dialog,'traceStatus') do
            begin
              registered=DrawingPacket.register_site(arch,survey)
            rescue StandardError => error
              warn "SBG reviewed survey registration: #{error.message}"
              next 'Building overlay saved. Survey-to-site registration still needs review.'
            end
            clean=save(model,merge_packet(clean,registered,'architectural'),false)
            dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data'=>clean,'stages'=>STAGES,'presets'=>PRESETS,'drawing_types'=>DRAWING_TYPES)});sketchup.saveProject(payload(),false);")
            'Building overlay accepted. Survey-to-site registration verified.'
          end
          next
        end
        ImperialImport.start(dialog,model,survey.dig('source','pdf_path'),'survey',{},registration:arch,existing_packet:survey) do |_packet,registered,error|
          if registered
            clean=merge_packet(clean,registered,'architectural')
          else
            clean['drawing_packets']['architectural']['site_registration']={'status'=>'review_required','building_alignment_required'=>true,'reason'=>error || 'Survey registration did not return a verified result.'}
          end
          clean=save(model,clean,false)
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data'=>clean,'stages'=>STAGES,'presets'=>PRESETS,'drawing_types'=>DRAWING_TYPES)});sketchup.saveProject(payload(),false);")
          registered ? 'Building overlay accepted. Survey-to-site registration verified.' : 'Building overlay accepted. Survey-to-site registration still needs review; see the trace readiness message.'
        end
        rescue StandardError=>error
          dialog.execute_script("window.setStatus('traceStatus',#{JSON.generate(error.message)},true)")
        end
      end
      dialog.add_action_callback('prepareSingleAlignment') do |_context,json|
        handle(dialog,'traceStatus') do
          clean = normalize(JSON.parse(json))
          packet = clean.dig('drawing_packets','architectural')
          raise 'Import the architectural package first.' unless packet
          clean['drawing_packets']['architectural'] = DrawingPacket.prepare_single_alignment(packet)
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data'=>clean,'stages'=>STAGES,'presets'=>PRESETS,'drawing_types'=>DRAWING_TYPES)})")
          area = clean['drawing_packets']['architectural']['plan_areas'].find { |a|a['alignment_state']!='confirmed' }
          dialog.execute_script("alignPlanArea(#{area['id'].to_json})") if area
          'Choose matching corners, then calculate and review alignment. Survey readiness is checked separately.'
        end
      end
      dialog.add_action_callback('getAiAssistant') do |_context|
        handle(dialog,'aiStatus') do
          dialog.execute_script("window.receiveAiAssistant(#{JSON.generate(AIAssistant.info)})")
          'Choose an installed AI assistant, then Save & Test AI.'
        end
      end
      dialog.add_action_callback('saveAiAssistant') do |_context,json|
        handle(dialog,'aiStatus') do
          AIAssistant.save(JSON.parse(json))
          dialog.execute_script("window.receiveAiAssistant(#{JSON.generate(AIAssistant.info)})")
          'AI assistant preference saved.'
        end
      end
      dialog.add_action_callback('testAiAssistant') do |_context,json|
        handle(dialog,'aiStatus') do
          result = AIAssistant.test(JSON.parse(json))
          dialog.execute_script("window.receiveAiAssistant(#{JSON.generate(result)})")
          result.fetch('message')
        end
      end
      dialog.add_action_callback('aiAssistPackets') do |_context,json,assistant_json|
        handle(dialog,'aiStatus') do
          AIAssistant.save(JSON.parse(assistant_json)) unless assistant_json.to_s.empty?
          AIPacketAssist.start(dialog,model,normalize(JSON.parse(json)))
        end
      end
      dialog.add_action_callback('applyAIPackets') do |_context,json|
        handle(dialog,'aiStatus') { AIPacketAssist.apply(dialog,model,normalize(JSON.parse(json))) }
      end
      dialog.add_action_callback('refinePlanArea') do |_context, area_id, guide_json, json|
        handle(dialog, 'traceStatus') do
          clean = normalize(JSON.parse(json))
          packet = clean.dig('drawing_packets', 'architectural')
          raise 'Import the drawings first.' unless packet.is_a?(Hash)
          guide = JSON.parse(guide_json)
          area = Array(packet['plan_areas']).find { |candidate| candidate['id'] == area_id }
          raise 'Choose a valid unit plan area.' unless area
          area['rough_alignment_guide'] = guide
          area['alignment_state'] = 'rough_guide_saved'
          area.delete('site_alignment')
          clean = save(model, clean, false)
          begin
            survey = clean.dig('drawing_packets', 'survey')
            packet = DrawingPacket.register_site(packet, survey) if packet['plan_area_registration_required'] && survey.is_a?(Hash)
            clean['drawing_packets']['architectural'] = DrawingPacket.refine_plan_area(packet, area_id, guide)
          rescue StandardError
            dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES)})")
            dialog.execute_script("alignPlanArea(#{area_id.to_json})") if packet['single_plan_alignment_required']
            raise
          end
          clean = save(model, clean, false)
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES)})")
          dialog.execute_script("reviewRefinedAlignment(#{area_id.to_json})")
          'Review the building overlay before accepting alignment.'
        end
      end
      dialog.add_action_callback('cropPlanArea') do |_context, area_id, bounds_json, json|
        handle(dialog, 'traceStatus') do
          clean = normalize(JSON.parse(json))
          packet = clean.dig('drawing_packets', 'architectural')
          raise 'Import the drawings first.' unless packet.is_a?(Hash)
          clean['drawing_packets']['architectural'] = DrawingPacket.crop_plan_area(packet, area_id, JSON.parse(bounds_json))
          clean = save(model, clean, false)
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES)})")
          'Crop updated at the original scale. Review its alignment again.'
        end
      end
      dialog.add_action_callback('ready') do |_context|
        handle(dialog,'traceStatus') do
          current = data(model)
          storage_error = nil
          begin
            prepared = FreeDrawSetup.selected?(current) ? current : DrawingPacket.prepare_trace_handoff(current)
            prepared = save(model,prepared,false) unless prepared == current
          rescue ProjectStorageError => error
            prepared = current
            storage_error = error
          end
          payload = {'data' => prepared, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          payload['software_version'] = Sketchup.extensions['Solid Building Group Build']&.version
          payload['software_date'] = SolidBuildingGroupBuild::RELEASE_DATE
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          raise storage_error if storage_error
          'Project Setup loaded.'
        end
      end
      dialog.add_action_callback('pickLogo') do |_context|
        path = UI.openpanel('Choose company logo (PNG or JPEG)', '', 'Images|*.png;*.jpg;*.jpeg||')
        next unless path
        begin
          extension = File.extname(path).downcase
          raise 'Choose a PNG or JPEG under 2 MB.' unless %w[.png .jpg .jpeg].include?(extension) && File.size(path) <= 2_000_000
          mime = extension == '.png' ? 'image/png' : 'image/jpeg'
          encoded = "data:#{mime};base64,#{Base64.strict_encode64(File.binread(path))}"
          dialog.execute_script("window.setProjectLogo(#{encoded.to_json},#{path.to_json})")
        rescue StandardError => e
          UI.messagebox(e.message)
        end
      end
      dialog.add_action_callback('addDrawing') do |_context|
        path = UI.openpanel('Add approved project drawing', '', 'Project drawings|*.pdf;*.png;*.jpg;*.jpeg;*.tif;*.tiff||')
        next unless path
        dialog.execute_script("window.addDrawingRecord(#{JSON.generate(drawing_record(path))})")
      end
      dialog.add_action_callback('importArchitecturals') do |_context, json|
        begin
          input=normalize(JSON.parse(json))
          selected_dwelling_mode(input)
          raise 'Choose Trace imported floor plans before importing an architectural package.' if FreeDrawSetup.selected?(input)
        rescue ArgumentError, RuntimeError => error
          dialog.execute_script("window.setStatus('drawingStatus',#{error.message.to_json},true)")
          dialog.execute_script("window.finishBusy('drawingStatus')")
          next
        end
        next if ImperialImport.active?
        path = UI.openpanel('Import current architectural drawing package', '', 'PDF drawings|*.pdf||')
        unless path
          dialog.execute_script("window.finishBusy('drawingStatus')")
          next
        end
        import_packet(dialog,model,path,'architectural',normalize(JSON.parse(json))) do |packet|
          clean = merge_packet(JSON.parse(json), packet, 'architectural')
          clean = save(model, clean, false)
          payload = {'data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          "Architectural package read: #{packet.dig('source', 'page_count')} pages, #{Array(packet['levels']).length} floor plan#{Array(packet['levels']).length == 1 ? '' : 's'}, #{Array(packet['window_schedule']).length} windows and #{Array(packet['door_schedule']).length} doors. Review every detected sheet."
        end
      end
      dialog.add_action_callback('importSurvey') do |_context, json|
        begin
          selected_dwelling_mode(normalize(JSON.parse(json)))
        rescue ArgumentError, RuntimeError => error
          dialog.execute_script("window.setStatus('drawingStatus',#{error.message.to_json},true)")
          next
        end
        next if ImperialImport.active?
        path = UI.openpanel('Import current survey drawing', '', 'PDF drawings|*.pdf||')
        next unless path
        source = normalize(JSON.parse(json))
        import_packet(dialog,model,path,'survey',source) do |packet,registered,placement_error|
          clean = merge_packet(source, packet, 'survey')
          architectural = clean.dig('drawing_packets', 'architectural')
          if registered
            clean = merge_packet(clean,registered,'architectural')
          elsif placement_error && architectural.is_a?(Hash)
            architectural['site_registration']={'status'=>'review_required','reason'=>placement_error,
              'building_alignment_required'=>packet.dig('terrain_evidence','status')=='packet_locked'}
          elsif source.dig('project','measurement_system')!='imperial' && architectural.is_a?(Hash) && DrawingPacket.compatible?(architectural, packet) && (architectural['plan_area_registration_required'] || packet.dig('terrain_evidence', 'status') == 'packet_locked')
            architectural['site_registration'] = {'status'=>'review_required',
              'building_alignment_required'=>packet.dig('terrain_evidence','status')=='packet_locked'}
            clean = save(model, clean, false)
            begin
              registered = DrawingPacket.register_site(architectural, packet)
              clean = merge_packet(clean, registered, 'architectural')
            rescue StandardError => error
              warn "SBG survey registration: #{error.message}"
              placement_error = 'Align the building in Levels & Trace.'
            end
          end
          clean = save(model, clean, false)
          payload = {'data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          message="Survey read: #{packet.dig('source', 'page_count')} page#{packet.dig('source', 'page_count').to_i == 1 ? '' : 's'}. Review the survey sheet, boundaries and terrain levels."
          placement_error ? "#{message} Align the building in Levels & Trace." : message
        end
      end
      dialog.add_action_callback('reprocessPackets') do |_context, json|
        handle(dialog, 'drawingStatus') do
          clean = normalize(JSON.parse(json))
          %w[architectural survey].each do |kind|
            current = clean.dig('drawing_packets', kind)
            next unless current.is_a?(Hash)
            pdf = current.dig('source', 'pdf_path').to_s
            packet = DrawingPacket.build(
              pdf, model, kind, page_overrides(clean, kind),
              project_lot: (kind == 'survey' ? clean.dig('project', 'lot') : nil),
              project_area_m2: (kind == 'survey' ? clean.dig('site', 'site_area_m2') : nil),
              dwelling_mode: clean.dig('project', 'dwelling_mode'),
              engine: DrawingPacket.engine_for(current)
            )
            clean = merge_packet(clean, packet, kind)
          end
          architectural = clean.dig('drawing_packets', 'architectural')
          survey = clean.dig('drawing_packets', 'survey')
          if architectural.is_a?(Hash) && survey.is_a?(Hash) && DrawingPacket.compatible?(architectural, survey)
            registered = DrawingPacket.register_site(architectural, survey)
            clean = merge_packet(clean, registered, 'architectural')
          end
          clean = save(model, clean, false)
          payload = {'data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          'The reviewed page roles were applied and schedules, levels and underlays were rebuilt. Confirm the refreshed pages.'
        end
      end
      dialog.add_action_callback('assignPacketRole') do |_context, role_name, pages_json, json|
        handle(dialog, 'drawingStatus') do
          clean = normalize(JSON.parse(json))
          packet = clean.dig('drawing_packets', 'architectural')
          raise 'Import the architectural drawing package first.' unless packet.is_a?(Hash)
          selected = Array(JSON.parse(pages_json)).map(&:to_i)
          valid_pages = Array(packet['pages']).map { |page| page['page'].to_i }
          raise 'Choose a valid drawing page.' unless (selected - valid_pages).empty?
          overrides = JSON.parse(JSON.generate(packet['page_overrides'] || {}))
          valid_pages.each do |page_number|
            roles = Array(overrides[page_number.to_s])
            roles = Array(packet['pages'].find { |page| page['page'].to_i == page_number }['detections']) if roles.empty?
            roles.delete(role_name)
            roles << role_name if selected.include?(page_number)
            overrides[page_number.to_s] = roles.uniq
          end
          rebuilt = DrawingPacket.build(packet.dig('source', 'pdf_path'), model, 'architectural', overrides, dwelling_mode: clean.dig('project', 'dwelling_mode'), engine: DrawingPacket.engine_for(packet))
          clean = merge_packet(clean, rebuilt, 'architectural')
          clean = save(model, clean, false)
          payload = {'data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          "#{role_name.tr('_', ' ').capitalize} source updated. Review the compact packet summary."
        end
      end
      dialog.add_action_callback('confirmPacket') do |_context, json|
        handle(dialog, 'drawingStatus') do
          clean = normalize(JSON.parse(json))
          raise 'Import the architectural drawing package first.' unless clean.dig('drawing_packets', 'architectural').is_a?(Hash)
          clean['drawings'].each { |drawing| drawing['confirmed'] = true unless drawing['source_pdf'].to_s.empty? }
          clean['levels'].each { |level| level['confirmed'] = true }
          clean = save(model, clean, false)
          payload = {'data' => clean, 'stages' => STAGES, 'presets' => PRESETS, 'drawing_types' => DRAWING_TYPES}
          dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
          status = project_setup_status(clean)
          status['ready'] ? 'Drawing packet confirmed. Trace views are ready to create.' : "Architectural packet confirmed. Still required: #{status['missing'].join('; ')}."
        end
      end
      dialog.add_action_callback('saveProject') do |_context, json, defaults|
        begin
          current = normalize(JSON.parse(json))
          first_save_path=initial_save_path(model,current)
          prepared = FreeDrawSetup.selected?(current) ? current : DrawingPacket.prepare_trace_handoff(current)
          clean = save(model, prepared, defaults == true)
          if prepared != current
            dialog.execute_script("window.loadProjectSetup(#{JSON.generate('data'=>clean,'stages'=>STAGES,'presets'=>PRESETS,'drawing_types'=>DRAWING_TYPES)})")
          end
          # Match NatHERS: finish the setup transaction before deferring file saving.
          handle(dialog, 'saveStatus') do
            raise 'The active model changed. Reopen Project Setup.' unless model == Sketchup.active_model
            raise 'The SketchUp file could not be saved. Project setup remains in the open model; try saving the file again.' unless (first_save_path ? (!File.exist?(first_save_path) && model.save(first_save_path)) : model.save)
            'Project information and SketchUp file saved.'
          end
        rescue StandardError => error
          dialog.execute_script("window.setStatus('saveStatus',#{error.message.to_json},true)")
          dialog.execute_script("window.finishBusy('saveStatus')")
        end
      end
      dialog.add_action_callback('createTraceViews') do |_context, json|
        handle(dialog, 'traceStatus') do
          clean = normalize(JSON.parse(json))
          clean = DrawingPacket.prepare_trace_handoff(clean) unless FreeDrawSetup.selected?(clean)
          selected_dwelling_mode(clean)
          missing = trace_handoff_missing(clean)
          raise "Project Setup handoff incomplete: #{missing.join('; ')}." unless missing.empty?
          FreeDrawSetup.check_existing!(model,FreeDrawSetup.levels(clean),clean) if FreeDrawSetup.selected?(clean)
          clean = save(model, clean, false)
          TraceViewModes.select_unit(model,'all',switch_box:false) if clean.dig('project','dwelling_mode')=='single' && defined?(TraceViewModes)
          count = FreeDrawSetup.selected?(clean) ? FreeDrawSetup.create(model,clean) : DrawingPacket.create_trace_views(model, clean)
          "Created or updated #{count} confirmed trace view#{count == 1 ? '' : 's'}."
        end
      end
      dialog.add_action_callback('traceUnitPerimeter') do |_context, json|
        handle(dialog, 'traceStatus') do
          clean = normalize(JSON.parse(json))
          raise 'Choose Multiple dwellings for unit tracing.' unless clean.dig('drawing_packets', 'architectural', 'plan_area_registration_required')
          UnitPerimeterWorkflow.start(model, clean)
          'Trace the perimeter, then press Enter to confirm its unit and floor.'
        end
      end
      dialog.add_action_callback('showElevations') do |_context, json|
        handle(dialog, 'traceStatus') do
          clean = save(model, JSON.parse(json), false)
          TraceSetup.show_elevations(model, clean)
          'Imported elevations window opened.'
        end
      end
    end

    def import_packet(dialog,model,path,kind,source,&complete)
      options={measurement_system:source.dig('project','measurement_system')}
      if kind=='architectural'
        options[:dwelling_mode]=source.dig('project','dwelling_mode')
      else
        options[:project_lot]=source.dig('project','lot')
        options[:project_area_m2]=source.dig('site','site_area_m2')
      end
      if options[:measurement_system]=='imperial'
        ImperialImport.start(dialog,model,path,kind,options,registration:(kind=='survey' ? source.dig('drawing_packets','architectural') : nil),&complete)
      else
        handle(dialog,'drawingStatus', survey_import: kind=='survey') do
          complete.call(DrawingPacket.build(path,model,kind,**options))
        end
      end
    end

    def handle(dialog, target, survey_import: false)
      activity = {'drawingStatus'=>'Reading drawings…','aiStatus'=>'Reviewing packet information…','traceStatus'=>'Preparing project setup…','saveStatus'=>'Saving project information…'}[target]
      dialog.execute_script("window.setBusy(#{target.to_json},#{activity.to_json})") if activity
      UI.start_timer(0.05, false) do
        started_at = Time.now.to_f if survey_import
        publish_survey_import_status(started_at, 'running') if started_at
        begin
          message = yield
          publish_survey_import_status(started_at, 'completed') if started_at
          dialog.execute_script("window.setStatus(#{target.to_json},#{message.to_json},false)")
        rescue StandardError => e
          publish_survey_import_status(started_at, 'failed') if started_at
          dialog.execute_script("window.setStatus(#{target.to_json},#{e.message.to_json},true)")
        ensure
          worker = defined?(AIPacketAssist) && AIPacketAssist.instance_variable_get(:@worker)
          dialog.execute_script("window.finishBusy(#{target.to_json})") unless target=='aiStatus' && worker&.alive?
        end
      end
    end

    def publish_survey_import_status(started_at, state)
      require 'tmpdir'
      path = File.join(Dir.tmpdir, "sbg-survey-import-#{Process.pid}.json")
      temporary = "#{path}.tmp"
      File.write(temporary, JSON.generate(
        'pid'=>Process.pid, 'started_at'=>started_at, 'state'=>state
      ))
      File.rename(temporary, path)
    rescue StandardError => error
      warn "SBG survey status unavailable: #{error.class}"
    end
    def install(toolbar)
      @command ||= UI::Command.new('Project Setup') { start }.tap do |command|
        command.small_icon = command.large_icon = File.join(__dir__, 'icons', 'job_info.svg')
        command.tooltip = 'SBG Project Setup - job information, drawings, levels and trace views'
      end
      @installed_toolbar_ids ||= {}
      return if @installed_toolbar_ids[toolbar.object_id]
      toolbar.add_item(@command)
      @installed_toolbar_ids[toolbar.object_id]=true
    end

    def command
      @command
    end
  end
end
