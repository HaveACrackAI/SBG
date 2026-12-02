# frozen_string_literal: true
require 'json'
require 'digest'
require 'fileutils'

module SolidBuildingGroupBuild
  module ProjectUpgrade
    extend self
    D = 'solid_building_group_build'
    DATA_VERSION = 1

    RECORDS = {
      'wall' => 'wall_parameters_json', 'compound_roof' => 'compound_parameters_json',
      'gable_roof' => 'gable_parameters_json', 'skillion_roof' => 'gable_parameters_json',
      'door' => 'door_spec_json', 'window' => 'window_spec_json',
      'slab' => 'slab_spec_json', 'ceiling' => 'ceiling_spec_json',
      'stair' => 'stair_spec_json', 'column' => 'structural_spec_json',
      'floor' => 'timber_floor_spec', 'boxed_patio_roof' => 'boxed_patio_parameters_json',
      'zone' => 'zone_spec_json', 'slab_footprint' => 'slab_footprint_spec_json',
      'beam' => 'structural_spec_json', 'driveway' => 'driveway_spec_json',
      'fence_run' => 'fence_run_spec_json', 'garden_bed' => 'garden_bed_spec_json',
      'footing' => 'footing_spec_json', 'patio_canopy' => 'canopy_spec_json',
      'hipped_roof' => 'parameters_json', 'flat_roof' => 'parameters_json',
      'flashing' => 'flashing_parameters_json', 'balustrade_run' => 'balustrade_spec_json'
    }.freeze

    EDITOR_HANDLERS = {
      'wall'=>['SegmentWalls', :edit], 'window'=>[nil, :configure_selected_window],
      'door'=>[nil, :configure_selected_door], 'slab'=>['SlabTool', :edit],
      'floor'=>['TimberFloor', :edit], 'ceiling'=>['CeilingTool', :edit],
      'stair'=>['StairTool', :edit], 'column'=>['StructuralTool', :edit],
      'beam'=>['StructuralTool', :edit], 'zone'=>['ZoneStage', :edit],
      'slab_footprint'=>['SlabStage', :edit], 'driveway'=>['Driveway', :edit],
      'fence_run'=>['FenceRun', :edit], 'garden_bed'=>['GardenBed', :edit],
      'footing'=>['FootingInfills', :start], 'flashing'=>['Flashings', :edit],
      'balustrade_run'=>['BalustradeRun', :edit]
    }.freeze
    STATIC_RECORD_KINDS = %w[patio_canopy].freeze
    ROOF_KINDS = %w[compound_roof gable_roof skillion_roof boxed_patio_roof hipped_roof flat_roof].freeze

    def saved_record(entity, key)
      raw = entity.get_attribute(D, key)
      raw ||= entity.definition.get_attribute(D, key) if key == 'flashing_parameters_json' && entity.respond_to?(:definition)
      raw ||= entity.get_attribute(D, 'parameters_json') if key == 'gable_parameters_json'
      raw
    end

    def reviewed_kind(entity)
      stored = entity.get_attribute(D, 'kind').to_s
      return stored if RETAINED_KINDS.include?(stored)
      keys = RECORDS.values.uniq.select do |key|
        raw = entity.get_attribute(D, key)
        raw ||= entity.definition.get_attribute(D, key) if key == 'flashing_parameters_json' && entity.respond_to?(:definition)
        !raw.nil?
      end
      # Boxed roofs also save the generic gable record; the specific record wins.
      keys.delete('gable_parameters_json') if keys.include?('boxed_patio_parameters_json')
      raise "#{entity.name}: conflicting saved assembly records need review." if keys.length > 1
      return stored if keys.empty?
      key = keys.first
      spec = JSON.parse(saved_record(entity, key))
      raise "#{entity.name}: invalid saved editing record." unless spec.is_a?(Hash) && !spec.empty?
      if key == 'gable_parameters_json'
        return 'skillion_roof' if spec['roof_shape'] == 'Skillion'
        return 'gable_roof' if spec['roof_shape'] == 'Gable'
        return stored if %w[gable_roof skillion_roof].include?(stored)
        raise "#{entity.name}: roof family is unresolved."
      elsif key == 'parameters_json'
        family = spec['family']
        return "#{family}_roof" if %w[hipped gable skillion flat].include?(family)
        return stored if ROOF_KINDS.include?(stored)
        raise "#{entity.name}: roof family is unresolved."
      elsif key == 'structural_spec_json'
        return stored if %w[column beam].include?(stored)
        raise "#{entity.name}: structural member type is unresolved."
      end
      RECORDS.key(key)
    end

    def classification_plan(model)
      return [] unless model.respond_to?(:entities)
      (model.entities.grep(Sketchup::Group) + model.entities.grep(Sketchup::ComponentInstance)).filter_map do |entity|
        before = entity.get_attribute(D, 'kind')
        after = reviewed_kind(entity)
        next if after.to_s.empty? || before == after
        {entity:entity, key:'kind', before:before, after:after, fields:['kind']}
      end
    end

    # Inventory every saved assembly, including unsupported bespoke objects.
    # Passing a JSON read is not a geometry or regeneration acceptance test.
    def ordered_layer_issue(kind, parameters)
      return nil unless parameters.is_a?(Hash) && parameters['layer_stack']
      case kind
      when 'wall' then WallAssembly.stack(parameters)
      when 'floor','slab' then FloorConstruction.stack(parameters)
      when 'gable_roof','skillion_roof','hipped_roof','flat_roof','boxed_patio_roof','compound_roof'
        pitch=parameters.fetch('pitch',parameters.fetch('pitch_degrees',0)).to_f
        roof=parameters
        roof=GableRoof::DEFAULT.merge(parameters) if kind=='gable_roof'
        roof=SkillionRoof.normalise(parameters) if kind=='skillion_roof'
        roof=GableRoof::DEFAULT.merge(parameters).merge('roof_outline_mm'=>parameters['outline_mm']) if kind=='boxed_patio_roof'
        CompoundRoof.layer_surface_parameters(parameters) if kind=='compound_roof'
        RoofAddedLayers.stack(roof,normal_z:Math.cos(pitch*Math::PI/180))
      else
        return 'Ordered layers are not supported by this assembly route; preserve and review it'
      end
      nil
    rescue StandardError=>error
      "Ordered layer recipe needs review: #{error.message}"
    end

    def ordered_assembly_issue(entity, kind, parameters)
      issue=ordered_layer_issue(kind,parameters)
      if kind=='wall'
        segments=JSON.parse(entity.get_attribute(D,'segment_parameters_json','{}'))
        return 'Segment construction records need review' unless segments.is_a?(Hash) && segments.values.all?{|row|row.is_a?(Hash)}
        issue ||= segments.values.filter_map{|row|ordered_layer_issue(kind,row)}.first
      end
      issue
    rescue JSON::ParserError,TypeError
      'Segment construction records need review'
    end

    def assembly_review(model)
      roots = model.entities.grep(Sketchup::Group) + model.entities.grep(Sketchup::ComponentInstance)
      roots.filter_map do |entity|
        kind = reviewed_kind(entity)
        next if kind.empty? || kind == 'trace_adjacent_outline'
        key = RECORDS[kind]
        record = key && saved_record(entity, key)
        issue = nil
        parsed = nil
        if key
          begin
            parsed = record && JSON.parse(record)
            issue = 'Editable assembly record missing or invalid' unless parsed.is_a?(Hash) && !parsed.empty?
          rescue JSON::ParserError, TypeError
            issue = 'Editable assembly record is invalid'
          end
        else
          issue = 'No supported migration adapter; preserve and review existing object'
        end
        if kind == 'compound_roof' && parsed.is_a?(Hash)
          issue = 'Roof footprint or pitch missing' unless Array(parsed['perimeter_mm']).length >= 3 && parsed['pitch_degrees'].to_f.positive?
          hosts = Array(parsed['support_wall_pids'])
          issue = 'Roof support wall link is missing' if hosts.any? { |pid| !model.find_entity_by_persistent_id(pid.to_i) }
        elsif %w[door window].include?(kind)
          host = entity.get_attribute(D, 'host_wall_pid')
          wall = host && model.find_entity_by_persistent_id(host.to_i)
          issue ||= 'Opening host wall link needs recovery' unless wall && reviewed_kind(wall) == 'wall'
        elsif kind == 'floor' && parsed.is_a?(Hash)
          required = %w[type direction joist_depth joist_width spacing rim_depth rim_width sheet]
          missing = required.reject { |field| parsed.key?(field) }
          unless TimberFloor::TYPES.include?(parsed['type']) && missing.empty?
            issue = 'Legacy floor envelope lacks current framing settings; preserve it and obtain the framing design before conversion'
          end
        elsif kind == 'slab' && parsed.is_a?(Hash)
          host = entity.get_attribute(D, 'host_wall_pid')
          issue = 'Slab boundary or host wall is unavailable' unless Array(parsed['outline_mm']).length >= 3 || (host && model.find_entity_by_persistent_id(host.to_i))
          issue = 'Moved or scaled slab needs reattachment before editing' unless entity.transformation.identity?
        end
        issue ||= ordered_assembly_issue(entity,kind,parsed)
        { id: entity.persistent_id, name: entity.name, kind: kind, record: key,
          status: issue ? 'review_required' : 'record_available', issue: issue }
      end
    end

    # Only add missing wall fields using the same compatibility reader as Edit.
    # Existing values, segment overrides, openings and geometry remain intact.
    def wall_metadata_plan(model)
      model.entities.grep(Sketchup::Group).filter_map do |wall|
        next unless reviewed_kind(wall) == 'wall'
        old = JSON.parse(wall.get_attribute(D, 'wall_parameters_json', '{}'))
        raise "Invalid wall record: #{wall.name}" unless old.is_a?(Hash) && !old.empty?
        current = Generators.wall_parameters(wall)
        additions = current.reject { |key, _value| old.key?(key) }
        next if additions.empty?
        { entity: wall, key: 'wall_parameters_json', before: old, after: old.merge(additions), fields: additions.keys }
      end
    end

    # Recover only an unambiguous saved relationship; runtime entity IDs are not evidence.
    def opening_host_plan(model)
      return [] unless model.respond_to?(:entities)
      walls = model.entities.grep(Sketchup::Group).select { |entity| reviewed_kind(entity) == 'wall' }
      model.entities.grep(Sketchup::Group).filter_map do |opening|
        kind = reviewed_kind(opening)
        next unless %w[window door].include?(kind)
        before = opening.get_attribute(D, 'host_wall_pid')
        existing = before && walls.find { |wall| wall.persistent_id == before.to_i }
        next if existing
        spec = JSON.parse(opening.get_attribute(D, "#{kind}_spec_json", '{}'))
        id = spec['id'] if spec.is_a?(Hash)
        next if id.to_s.empty?
        matches = walls.select { |wall| Generators.wall_openings(wall).any? { |record| record['id'] == id } }
        next unless matches.length == 1
        {entity: opening, key: 'host_wall_pid', before: before,
          after: matches.first.persistent_id, fields: ['host_wall_pid']}
      end
    end

    def change_value(change)
      value = change[:entity].get_attribute(D, change[:key])
      change[:key].end_with?('_json') ? JSON.parse(value) : value
    end

    # SketchUp can reuse its model wrapper across files; bind confirmations to path too.
    def project_confirmation_key(model)
      path = model.respond_to?(:path) ? model.path.to_s.tr('\\', '/').downcase : nil
      [model.object_id, path, model.get_attribute(D, 'job_info_json')]
    end

    # Owner confirmations are scoped to this file and the exact reviewed record.
    # Never infer Single merely from absent unit IDs in a legacy project.
    def confirm_project_settings(model, settings)
      allowed = {'dwelling_mode'=>%w[single multi]}
      raise 'Invalid project confirmation.' unless settings.all? { |key, value| allowed.fetch(key, []).include?(value) }
      @project_confirmations ||= {}
      @project_confirmations[project_confirmation_key(model)] = settings.dup
    end

    def project_settings_plan(model, data)
      return nil unless data['project'].is_a?(Hash)
      before = data
      after = JSON.parse(data.to_json)
      project = after['project']
      additions = {}
      packets = data.fetch('drawing_packets', {})
      packets = packets.values.select { |packet| packet.is_a?(Hash) } if packets.is_a?(Hash)
      packets = Array(packets)
      confirmations = (@project_confirmations || {})[project_confirmation_key(model)] || {}
      if project['drawing_method'].to_s.empty? && Array(data['drawings']).any? { |drawing| drawing['kind'] == 'floor_plan' }
        additions['drawing_method'] = 'plans'
      end
      if project['dwelling_mode'].to_s.empty?
        modes = packets.filter_map { |packet| packet['dwelling_mode'] }.select { |value| %w[single multi].include?(value) }.uniq
        selected = confirmations['dwelling_mode'] || (modes.first if modes.length == 1)
        additions['dwelling_mode'] = selected if selected
      end
      if project['measurement_system'].to_s.empty? && model.respond_to?(:options)
        unit = model.options['UnitsOptions']['LengthUnit']
        additions['measurement_system'] = 'imperial' if [0, 1].include?(unit)
        additions['measurement_system'] = 'metric' if [2, 3, 4].include?(unit)
      end
      return nil if additions.empty?
      project.merge!(additions)
      {entity: model, key: 'job_info_json', before: before, after: after,
        fields: additions.keys.map { |field| "project.#{field}" }}
    end

    def apply_wall_metadata(model, plan)
      plan.each do |change|
        wall = change[:entity]
        raise 'Saved information changed after upgrade review; review again.' unless (wall == model || wall.valid?) && change_value(change) == change[:before]
      end
      plan.each do |change|
        value = change[:key].end_with?('_json') ? change[:after].to_json : change[:after]
        change[:entity].set_attribute(D, change[:key], value)
      end
      { updated: plan.length, fields: plan.sum { |change| change[:fields].length } }
    end

    def recovery_directory
      File.join(JobInfo.output_folder, 'backups')
    end

    def verify_recovery!(model, recovery_path)
      raise 'Save this project before applying its upgrade.' if model.modified?
      raise 'The saved live project is unavailable.' unless File.file?(model.path)
      directory = File.expand_path(recovery_directory)
      path = File.expand_path(recovery_path.to_s)
      raise 'Choose a recovery copy in the approved backups folder.' unless File.dirname(path).casecmp(directory).zero?
      raise 'The recovery copy is missing or empty.' unless File.file?(path) && File.size(path).positive?
      raise 'Recovery copy does not match the saved project.' unless Digest::SHA256.file(path).hexdigest == Digest::SHA256.file(model.path).hexdigest
      true
    end

    # Software versions do not trigger migrations. Each supported change has
    # its own eligibility check and completion marker.
    def update_plan(model)
      return { status: :unsupported, changes: [], reason: 'Its saved data format is newer than this software supports.' } if model.get_attribute(D, 'project_data_version', 0).to_i > DATA_VERSION
      data = JSON.parse(model.get_attribute(D, 'job_info_json', '{}'))
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      project_change = project_settings_plan(model, data)
      proposed = project_change ? project_change[:after] : data
      # Unversioned baseline models qualify only with complete current intake.
      versioned = model.get_attribute(D, 'project_data_version') == DATA_VERSION
      ready = !Array(setup['levels']).empty? && (versioned || TraceSetup.intake_status(proposed)['ready'])
      return { status: :unsupported, changes: [], reason: 'Required project settings are unresolved. Review the project setup; existing drawing and model data have been retained.' } unless ready
      classifications = classification_plan(model)
      links = opening_host_plan(model)
      recovered = links.map { |change| change[:entity].persistent_id }
      known = assembly_review(model).select { |item| RECORDS.key?(item[:kind]) }
      issues = known.filter_map do |item|
        next if item[:issue] == 'Opening host wall link needs recovery' && recovered.include?(item[:id])
        item[:issue]
      end.uniq
      return { status: :unsupported, changes: [], reason: issues.join('; ') } unless issues.empty?
      # First supported adapter: persist the existing wall reader's finish
      # compatibility value. No defaults for other fields and no rebuilding.
      changes = wall_metadata_plan(model).filter_map do |change|
        next unless change[:fields].include?('masonry_finish')
        change.merge(after: change[:before].merge('masonry_finish' => change[:after]['masonry_finish']), fields: ['masonry_finish'])
      end
      changes.concat(links)
      changes.concat(classifications)
      changes.unshift(project_change) if project_change
      { status: changes.empty? ? :current : :available, changes: changes }
    rescue StandardError => error
      { status: :unsupported, changes: [], reason: "Saved compatibility information could not be read: #{error.message}" }
    end

    def create_recovery!(model)
      raise 'Save the project before updating it.' unless File.file?(model.path.to_s)
      directory = recovery_directory
      FileUtils.mkdir_p(directory)
      # Existing recovery copies are retained; their count never blocks an update.
      raise 'The project could not be saved. No update was applied.' unless model.save && !model.modified? && File.file?(model.path)
      basename = File.basename(model.path, '.skp')
      path = File.join(directory, "#{basename} before data update #{Time.now.strftime('%Y%m%d-%H%M%S')}.skp")
      raise 'A recovery copy with this name already exists.' if File.exist?(path)
      FileUtils.copy_file(model.path, path)
      verify_recovery!(model, path)
      path
    end

    def apply_update(model, plan, recovery_path:)
      verify_recovery!(model, recovery_path)
      fresh = compatibility_assessment(model)
      raise 'The project changed; check for updates again.' unless fresh[:status] == :available && fresh[:changes] == plan[:changes]
      model.start_operation('SBG update project data', true)
      committed = false
      begin
        apply_wall_metadata(model, plan[:changes])
        plan[:changes].each do |change|
          raise 'Updated saved data failed verification.' unless change_value(change) == change[:after]
        end
        raise 'Project update did not complete.' unless compatibility_assessment(model)[:status] == :current
        model.set_attribute(D, 'project_upgrade_assembly_metadata_revision', 1)
        model.commit_operation
        committed = true
        raise 'The updated project could not be saved.' unless model.save && !model.modified?
        { updated: plan[:changes].length, recovery: recovery_path }
      rescue Exception
        if committed
          model.undo
          raise 'Update rolled back in memory, but saving failed. Keep the recovery copy.' unless model.save
        else
          model.abort_operation
        end
        raise
      end
    end

    # These are the records read by the current Pencil/edit routes. Generated
    # guides and native library instances are retained, not regenerated.
    EDIT_RECORDS = RECORDS
    RETAINED_KINDS = %w[library_component unit_trace_perimeter roof_trace_guides trace_adjacent_outline
      plan_wet_area_grid plan_level_marker cut_fill_plan site_plan_ground_fill
      wall_layer blueboard_frame structural_member structural_post].freeze

    def compatibility_issues(model)
      issues = []
      model.entities.each do |entity|
        next unless entity.respond_to?(:get_attribute)
        begin
          kind = reviewed_kind(entity)
        rescue StandardError => error
          issues << "#{entity.name}: #{error.message}"
          next
        end
        next if kind.empty? || RETAINED_KINDS.include?(kind)
        route = if ROOF_KINDS.include?(kind)
          ToolPalette.roof_editor_route(entity, kind:kind)
        elsif EDITOR_HANDLERS[kind]
          name, action = EDITOR_HANDLERS[kind]
          [name ? SolidBuildingGroupBuild.const_get(name) : SolidBuildingGroupBuild, action]
        end
        unless route || STATIC_RECORD_KINDS.include?(kind)
          issues << "#{entity.name}: unrecognised SBG object type #{kind}; no current editor coverage."
          next
        end
        if route && !route.first.respond_to?(route.last)
          issues << "#{entity.name}: the current #{kind} editor is unavailable."
          next
        end
        key = EDIT_RECORDS[kind]
        if kind == 'flashing'
          raw = saved_record(entity, 'flashing_parameters_json')
        elsif key
          raw = saved_record(entity, key)
        else
          issues << "#{entity.name}: unrecognised SBG object type #{kind}; compatibility needs review."
          next
        end
        begin
          spec = JSON.parse(raw.to_s)
          raise 'saved editing information is missing or invalid' unless spec.is_a?(Hash) && !spec.empty?
          layer_issue=ordered_assembly_issue(entity,kind,spec)
          raise layer_issue if layer_issue
          if %w[door window].include?(kind)
            %w[width_mm height_mm].each do |field|
              value = Float(spec.fetch(field))
              raise "invalid #{field}" unless value.finite? && value > 0
            end
          end
          if kind == 'balustrade_run'
            BalustradeRun.validate(spec,spec.fetch('points_mm'))
            raise 'Balustrade colour selection is missing' if spec['colour_id'].to_s.empty?
            raise 'Balustrade floor ownership is missing' if spec['level_id'].to_s.empty?
            raise 'Balustrade deck host is missing' if spec['host_floor_pid'] && !model.find_entity_by_persistent_id(spec['host_floor_pid'].to_i)
          end
          if kind == 'wall'
            points = JSON.parse(entity.get_attribute(D, 'centreline_mm', 'null'))
            raise 'wall set-out points are missing' unless points.is_a?(Array) && points.length >= 2
            JSON.parse(entity.get_attribute(D, 'openings_json', '[]')).each do |opening|
              raise 'wall opening record is invalid' unless opening.is_a?(Hash)
            end
          end
          if kind == 'stair' && spec['host_floor_pid'] && !model.find_entity_by_persistent_id(spec['host_floor_pid'].to_i)
            raise 'linked stair floor is missing'
          end
          if %w[skillion_roof gable_roof compound_roof].include?(kind)
            links = Array(spec['support_wall_pids'])
            raise 'roof wall link is missing' if links.any? { |id| !model.find_entity_by_persistent_id(id.to_i) }
          end
          if kind == 'slab' && entity.get_attribute(D, 'wet_area_recesses', false)
            raise 'existing slab recesses need a migration not provided by the current slab editor'
          end
        rescue StandardError => error
          issues << "#{entity.name}: #{error.message}"
        end
      end
      issues
    end

    # Compatibility conversions only; optional builder improvements never require
    # regeneration here. Each added conversion needs eligibility, apply and verification.
    def compatibility_assessment(model)
      release = installation_assessment
      unless release[:status] == :verified
        return {status: :installation_required, installation_status: release[:status], changes: [], reason: release[:issues].join("\n"), advisories: []}
      end
      plan = update_plan(model)
      issues = compatibility_issues(model)
      advisories = []
      begin
        missing = saved_material_gaps(model)
        unless missing.empty?
          advisories << "Some materials are no longer available in the current library (#{missing.length}). Existing model materials will not be changed. Consider replacing them through the library if needed."
        end
      rescue StandardError
        advisories << 'Library availability could not be checked. Existing model materials will not be changed.'
      end
      { status: issues.empty? ? plan[:status] : :unsupported, changes: issues.empty? ? plan[:changes] : [],
        reason: ([plan[:reason]] + issues).compact.join("\n"), advisories: advisories }
    rescue StandardError => error
      { status: :unsupported, changes: [], reason: "Compatibility check could not finish: #{error.message}", advisories: [] }
    end

    def installation_assessment
      return {status: :unverified, issues: ['The installed release has not been verified.']} unless defined?(ReleaseState)
      ReleaseState.assessment
    end

    def saved_material_gaps(model)
      pending = [model.entities]
      definitions = {}; used = {}
      until pending.empty?
        pending.pop.each do |entity|
          [:material, :back_material].each do |side|
            material = entity.respond_to?(side) ? entity.public_send(side) : nil
            used[material.name] = material if material
          end
          next unless entity.respond_to?(:definition)
          definition = entity.definition
          next if definitions[definition.persistent_id]
          definitions[definition.persistent_id] = true
          pending << definition.entities
        end
      end
      used.values.filter_map do |material|
        id = material.get_attribute(D, 'library_material_id').to_s
        next if id.empty? || LibraryAdapter.texture_record(id)
        material.name
      end.uniq
    end

    def compatibility_message(assessment)
      heading = case assessment[:status]
      when :installation_required
        "Software installation verification is required. #{assessment[:reason]} Your model has not been changed."
      when :current
        'No model data update is required by the supported compatibility checks. Continue using the current tools.'
      when :available
        details = assessment[:changes].flat_map { |change| change[:fields] }.uniq.map do |field|
          {'project.drawing_method'=>'retain imported-plan drawing mode',
           'project.dwelling_mode'=>'retain the established dwelling type',
           'project.measurement_system'=>'retain the current measurement system',
           'masonry_finish'=>'add missing wall finish compatibility information',
           'host_wall_pid'=>'restore an established opening-to-wall link',
           'kind'=>'restore saved assembly classification for the current tools'}.fetch(field, field)
        end
        "A model data update is available: #{details.join('; ')}. Existing choices, geometry and materials will stay unchanged."
      else
        "This model cannot be converted automatically by the supported update path. #{assessment[:reason]} Your model is unchanged."
      end
      return heading if assessment[:status] == :installation_required
      coverage = 'Saved assembly classifications, current editor routes, editing records and required links are checked. Existing materials are retained.'
      ([heading, coverage] + assessment[:advisories]).join("\n\n")
    end

    def show(model = Sketchup.active_model, automatic: false)
      return {status: :not_applicable} if automatic && !model.get_attribute(D, 'job_info_json')
      assessment = compatibility_assessment(model)
      return assessment if automatic && assessment[:status] == :current
      if automatic && assessment[:status] == :installation_required
        return assessment if assessment[:installation_status] == :unverified
        warning = [assessment[:installation_status], assessment[:reason]]
        return assessment if @installation_warning == warning
        @installation_warning = warning
      elsif assessment[:status] != :installation_required
        @installation_warning = nil
      end
      unless assessment[:status] == :available
        UI.messagebox(compatibility_message(assessment))
        return assessment
      end
      message = compatibility_message(assessment)
      answer = UI.messagebox(message + "\n\nPress OK to update, or Cancel to leave it unchanged. A verified recovery copy is required before updating.", MB_OKCANCEL)
      return assessment unless answer == IDOK
      fresh = compatibility_assessment(model)
      raise 'The project changed; check for updates again.' unless fresh[:status] == :available && fresh[:changes] == assessment[:changes]
      recovery = create_recovery!(model)
      result = apply_update(model, assessment, recovery_path: recovery)
      UI.messagebox('The model data update is complete and saved. Existing geometry and materials were retained. A verified recovery copy has been retained.')
      result
    rescue StandardError => error
      UI.messagebox("The model update could not complete: #{error.message}")
      { status: :failed }
    end

    class Observer < Sketchup::AppObserver
      def onOpenModel(model)
        UI.start_timer(0.5, false) do
          next unless model == Sketchup.active_model
          ProjectUpgrade.show(model, automatic: true)
        end
      end
    end

    def install
      return if @observer
      @observer = Observer.new
      Sketchup.add_observer(@observer)
      # The normal SBG submenu owns the manual command; no duplicate root item.
    end
  end
end
SolidBuildingGroupBuild::ProjectUpgrade.install
