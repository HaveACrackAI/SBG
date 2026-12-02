# frozen_string_literal: true

require 'json'
require_relative 'manual_trace_policy'
require 'cgi'
require 'uri'
require_relative 'terrain_setup'
require_relative 'external_envelope_tool'
require_relative 'unit_perimeter_workflow'

module SolidBuildingGroupBuild
  module TraceSetup
    extend self
    D = 'solid_building_group_build'
    TRACE_PREFIX = 'SBG Trace - '
    TRACE_CONTEXT_PREFIX = 'SBG Trace Context - '
    LOCKED_STYLE_KEY = 'trace_locked_style_name'
    PRESENTATION_STYLE_KEY = 'presentation_locked_style_name'
    TERRAIN_TAGS = %w[SB_SITE_TERRAIN SB_SITE_PROPOSED_TERRAIN SB_SITE_SURVEY_POINTS SB_SITE_SURVEY_OVERLAY SB_SITE_PLAN_GROUND SB_SITE_ASSUMED_GROUND].freeze
    TRACE_HIDDEN_MODEL_TAGS = %w[SB_SLABS SB_PATIO_SLABS SB_ALFRESCO_SLABS SB_FLOOR_SYSTEMS SB_FLOORS SB_BALCONIES].freeze
    TRACE_HIDDEN_DOCUMENTATION_TAGS = %w[SB_PLAN_WET_AREAS SB_GF_PLAN_WET_AREAS SB_L1_PLAN_WET_AREAS].freeze
    IMAGE_EXTENSIONS = %w[.png .jpg .jpeg .gif .webp].freeze
    REQUIRED_DRAWINGS = {
      'site_plan' => ['site plan', 1],
      'survey' => ['survey plan', 1],
      'floor_plan' => ['floor plan', 1],
      'elevation' => ['elevation sheets', 2]
    }.freeze

    class SceneFrameObserver
      def frameChange(_from_page, to_page, percent_done)
        return unless to_page && percent_done.to_f >= 0.999
        trace_scene = !to_page.get_attribute(SolidBuildingGroupBuild::TraceSetup::D, 'trace_level_id').to_s.empty?
        presentation_scene = to_page.get_attribute(SolidBuildingGroupBuild::TraceSetup::D, 'project_model_view') == true
        collaboration_scene = to_page.get_attribute(SolidBuildingGroupBuild::TraceSetup::D, 'ai_collaboration_scene') == true
        return unless trace_scene || presentation_scene || collaboration_scene

        scene_name = to_page.name
        UI.start_timer(0, false) do
          model = Sketchup.active_model
          next unless model.pages.selected_page&.name == scene_name

          if collaboration_scene && defined?(SolidBuildingGroupBuild::AICollaboration)
            SolidBuildingGroupBuild::AICollaboration.refresh_scene(model, to_page)
          elsif to_page.get_attribute(SolidBuildingGroupBuild::TraceSetup::D, 'project_model_view') == true
            SolidBuildingGroupBuild::TraceSetup.apply_presentation_scene(model, to_page)
          else
            SolidBuildingGroupBuild::TraceSetup.apply_trace_scene(model, to_page)
            if !to_page.get_attribute(SolidBuildingGroupBuild::TraceSetup::D, 'free_draw') && defined?(SolidBuildingGroupBuild::ExternalEnvelopeTool) && SolidBuildingGroupBuild::ExternalEnvelopeTool.active_workflow?
              SolidBuildingGroupBuild::ExternalEnvelopeTool.activate_for_page(model, to_page)
            end
          end
        end
      end
    end

    class RenderingLockObserver < Sketchup::RenderingOptionsObserver
      def initialize(model)
        @model = model
      end

      def onRenderingOptionsChanged(_options, _type)
        SolidBuildingGroupBuild::TraceSetup.queue_scene_enforcement(@model)
      end
    end

    class LayersLockObserver < Sketchup::LayersObserver
      def initialize(model)
        @model = model
      end

      def onLayerChanged(_layers, _layer)
        SolidBuildingGroupBuild::TraceSetup.queue_scene_enforcement(@model)
      end

      def onLayerAdded(_layers, _layer)
        SolidBuildingGroupBuild::TraceSetup.queue_scene_enforcement(@model)
      end
    end

    class PagesLockObserver < Sketchup::PagesObserver
      def initialize(model)
        @model = model
      end

      def onContentsModified(_pages)
        SolidBuildingGroupBuild::TraceSetup.queue_scene_enforcement(@model)
      end
    end

    def install_scene_observer
      return @scene_observer_id if @scene_observer_id

      @scene_observer = SceneFrameObserver.new
      @scene_observer_id = Sketchup::Pages.add_frame_change_observer(@scene_observer)
    end

    def install_model_observers(model = Sketchup.active_model)
      @model_observers ||= {}
      observers = @model_observers[model.object_id] || {
        rendering: RenderingLockObserver.new(model),
        layers: LayersLockObserver.new(model),
        pages: PagesLockObserver.new(model)
      }
      { rendering: model.rendering_options, layers: model.layers, pages: model.pages }.each do |key, target|
        target.remove_observer(observers[key])
        raise "Could not attach the SBG #{key} scene observer." unless target.add_observer(observers[key])
      end
      @model_observers[model.object_id] = observers
    end

    def confirmed_levels(data)
      Array(data['levels']).select { |level| level['confirmed'] == true }
    end

    def positioned_levels(data, use_survey_datum: nil)
      use_survey_datum = !ManualTracePolicy.plan_only?(data) if use_survey_datum.nil?
      datum_mm = use_survey_datum ? (data.dig('drawing_packets', 'survey', 'terrain_evidence', 'model_z_zero_rl_m') || 0).to_f * 1000.0 : 0.0
      sources = Array(data.dig('drawing_packets', 'architectural', 'levels')).to_h { |level| [level['id'].to_s, level] }
      confirmed_levels(data).map do |level|
        positioned = level.dup
        source = sources[level['id'].to_s] || {}
        %w[rotation_degrees rotation_centre_mm coordinates_registration_status].each do |key|
          positioned[key] = source[key] if source.key?(key)
        end
        source_rl_mm = (source['source_rl_mm'] || 0).to_f
        multi = data.dig('project','dwelling_mode') == 'multi'
        positioned['rl_mm'] = (source_rl_mm - datum_mm).round(3).to_s if !multi && !level['model_height_override'] && datum_mm.positive? && source_rl_mm.positive?
        positioned
      end
    end

    def find_page(model)
      model.pages.each { |page| return page if yield(page) }
      nil
    end

    def intake_status(data)
      ManualTracePolicy.status(data)
    end

    def trace_tag_name(level)
      "SBG_TRACE_#{level['id'].to_s.upcase.gsub(/[^A-Z0-9]+/, '_')}"
    end

    def model_level_tag_name(level_id)
      "SBG_MODEL_#{level_id.to_s.upcase.gsub(/[^A-Z0-9]+/, '_')}"
    end

    def remove_previous_underlay(model, level_id)
      model.entities.to_a.each do |entity|
        next unless entity.valid?
        next unless entity.get_attribute(D, 'managed_trace_underlay') == true
        next unless entity.get_attribute(D, 'trace_level_id').to_s == level_id.to_s
        entity.erase!
      end
    end

    def attach_underlay(model, level, remove_previous: true)
      path = level['underlay_path'].to_s
      width = level['model_width_mm'].to_f
      raise "The plan underlay for #{level['name']} is missing." unless File.file?(path)
      raise "The plan scale for #{level['name']} must be reviewed." unless width.positive?
      remove_previous_underlay(model, level['id']) if remove_previous
      tag = model.layers[trace_tag_name(level)] || model.layers.add(trace_tag_name(level))
      point = Geom::Point3d.new(level['origin_x_mm'].to_f.mm, level['origin_y_mm'].to_f.mm, level['rl_mm'].to_f.mm)
      image = model.entities.add_image(path, point, width.mm)
      raise "SketchUp could not import the plan underlay for #{level['name']}." unless image
      rotation_degrees = level['rotation_degrees'].to_f
      unless rotation_degrees.zero?
        centre = Array(level['rotation_centre_mm'])
        raise "The plan rotation centre for #{level['name']} is missing." unless centre.length == 2
        pivot = Geom::Point3d.new(centre[0].to_f.mm, centre[1].to_f.mm, level['rl_mm'].to_f.mm)
        image.transform!(Geom::Transformation.rotation(pivot, Z_AXIS, rotation_degrees.degrees))
      end
      image.layer = tag
      # Imported drawings are reference-only. Keep their tags globally hidden
      # and opt them into their matching trace scene explicitly below.
      tag.visible = false
      image.locked = true if image.respond_to?(:locked=)
      image.set_attribute(D, 'managed_trace_underlay', true)
      image.set_attribute(D, 'trace_level_id', level['id'])
      image.set_attribute(D, 'unit_id', level['unit_id']) if level['unit_id']
      image.set_attribute(D, 'plan_area_id', level['plan_area_id']) if level['plan_area_id']
      image.set_attribute(D, 'source_path', path)
      image.set_attribute(D, 'unit_initial_box_json', JSON.generate(level['unit_initial_box_mm'])) if level['unit_initial_box_mm']
      image.set_attribute(D, 'trace_rotation_degrees', rotation_degrees)
      image
    end

    def create_views(model, data, plan_only: nil)
      plan_only = ManualTracePolicy.plan_only?(data) if plan_only.nil?
      if !plan_only && data.dig('drawing_packets', 'architectural', 'plan_area_registration_required')
        return create_unit_trace_views(model, data)
      end
      raise 'The active model changed. Reopen Project Setup.' unless model == Sketchup.active_model
      status = intake_status(data)
      raise "Finish the drawing review first: #{status['missing'].join('; ')}." unless status['ready']
      levels = positioned_levels(data, use_survey_datum: !plan_only)
      raise 'Confirm at least one level before creating trace views.' if levels.empty?
      ManualTracePolicy.preserve_traced_frame!(model,data,levels) if plan_only
      model.start_operation('SBG create trace views', true)
      begin
        terrain = plan_only ? nil : TerrainSetup.create(model, data)
        model_page = find_page(model) { |candidate| candidate.get_attribute(D, 'project_model_view') == true }
        model_page ||= find_page(model) { |candidate| candidate.name == 'Presentation' }
        model_page ||= find_page(model) { |candidate| candidate.get_attribute(D, 'scene_key') == 'complete' }
        model_page ||= find_page(model) { |candidate| candidate.name == 'SBG Model' }
        model_page ||= model.pages.add('Presentation')
        model_page.name = 'Presentation'
        model_page.set_attribute(D, 'project_model_view', true)
        model_page.set_attribute(D, 'scene_key', 'complete')
        model_page.description = 'SBG locked presentation view.'
        level_tags = {}
        areas = Array(data.dig('drawing_packets', 'architectural', 'plan_areas'))
        # Independent single plans retain their original XY evidence frame.
        # Their accepted site overlay remains saved for later registered use.
        areas = [] if plan_only && !data.dig('drawing_packets','architectural','plan_area_registration_required') && data.dig('project','dwelling_mode') != 'multi'
        levels.each do |level|
          matching = areas.select { |area| area['level_id'] == level['id'] && area['alignment_state'] == 'confirmed' }
          if matching.empty?
            level_tags[level['id']] = attach_underlay(model, level).layer
          else
            remove_previous_underlay(model, level['id'])
            matching.each do |area|
              positioned = level.merge(area.slice('underlay_path', 'model_width_mm', 'origin_x_mm', 'origin_y_mm', 'unit_id')).merge('plan_area_id' => area['id'])
              if plan_only
                positioned = ManualTracePolicy.positioned_area(level, area)
              elsif area['site_alignment'].is_a?(Hash)
                site = data.dig('drawing_packets', 'architectural', 'site_registration') || {}
                alignment = area['site_alignment']
                x = alignment['origin_x_mm'].to_f + site.dig('site_plan', 'origin_x_mm').to_f
                y = alignment['origin_y_mm'].to_f + site.dig('site_plan', 'origin_y_mm').to_f
                centre = Array(site['rotation_centre_mm'])
                cx, cy = centre.map(&:to_f)
                raise 'The shared site rotation centre is missing.' unless centre.length == 2
                radians = site['rotation_degrees'].to_f * Math::PI / 180.0
                px = cx + (x-cx)*Math.cos(radians) - (y-cy)*Math.sin(radians)
                py = cy + (x-cx)*Math.sin(radians) + (y-cy)*Math.cos(radians)
                positioned.merge!('origin_x_mm' => px, 'origin_y_mm' => py,
                                  'rotation_degrees' => alignment['rotation_degrees'].to_f + site['rotation_degrees'].to_f,
                                  'rotation_centre_mm' => [px, py])
              end
              level_tags[level['id']] = attach_underlay(model, positioned, remove_previous: false).layer
            end
          end
        end
        model_level_tags = levels.to_h do |level|
          [level['id'], model.layers[model_level_tag_name(level['id'])] || model.layers.add(model_level_tag_name(level['id']))]
        end
        # Plans must never appear in presentation, documentation or any other
        # SBG scene. Only managed trace scenes may opt one plan tag back in.
        model.pages.each do |page|
          next if page.get_attribute(D, 'trace_level_id')
          level_tags.each_value { |tag| page.set_visibility(tag, false) if page.respond_to?(:set_visibility) }
        end
        level_tags.each_value { |tag| model_page.set_visibility(tag, false) if model_page.respond_to?(:set_visibility) }
        levels.each do |level|
          title = TRACE_PREFIX + level.fetch('name').strip
          page = find_page(model) { |candidate| candidate.get_attribute(D, 'trace_level_id') == level['id'] }
          page ||= find_page(model) { |candidate| candidate.name == title }
          page ||= model.pages.add(title)
          page.name = title
          page.set_attribute(D, 'trace_level_id', level['id'])
          page.set_attribute(D, 'trace_level_name', level['name'])
          page.set_attribute(D, 'trace_level_rl_mm', level['rl_mm'])
          page.transition_time = 0
          page.use_camera = true
          page.set_attribute(D, 'trace_view_version', 1)
          page.description = "Trace Scene — #{level['name']}"
          remember_locked_style(page)
          install_model_observers(model)
          model.pages.selected_page = page unless model.pages.selected_page == page
          level_tags.each { |level_id, tag| tag.visible = level_id == level['id'] }
          model_level_tags.each { |level_id, tag| tag.visible = level_id == level['id'] }
          TERRAIN_TAGS.each { |name| model.layers[name].visible = false if model.layers[name] }
          TRACE_HIDDEN_MODEL_TAGS.each { |name| model.layers[name].visible = false if model.layers[name] }
          set_trace_rendering(model)
          set_top_camera(model, level)
          page.update(PAGE_USE_ALL)
          set_trace_rendering_on_page(page)
        end
        # Return to the ordinary SBG presentation scene. Selecting it restores
        # the original perspective camera and hides every trace underlay.
        model.pages.selected_page = model_page unless model.pages.selected_page == model_page
        remove_legacy_presentation_label(model)
        disable_nathers_active_view_overlay(model)
        SceneTool.camera(model, [terrain], [1, -1, 0.55], true) if terrain
        apply_presentation_scene(model, model_page, true)
        model.set_attribute(D, 'trace_setup_json', JSON.generate({'schema' => 1, 'levels' => levels, 'mode' => (plan_only ? 'plan_only' : 'registered_site')}))
        model.set_attribute(D, 'site_registration_json', JSON.generate(data.dig('drawing_packets', 'architectural', 'site_registration') || {}))
        model.set_attribute(D, 'job_info_json', JSON.generate(data))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      ExternalEnvelopeTool.start(model, data)
      levels.length
    end

    def positioned_unit_area(level, area, architectural)
      raise 'Review the calculated unit overlay before creating Trace views.' unless area['alignment_state'] == 'confirmed'
      alignment = area.fetch('site_alignment')
      affine = architectural.dig('site_registration', 'site_to_model_affine')
      raise 'Register the architectural site plan against the survey first.' unless affine.is_a?(Array) && affine.length == 6
      a,b,c,d,tx,ty = affine.map { |value| Float(value) }
      x,y = %w[origin_x_mm origin_y_mm].map { |key| Float(alignment.fetch(key)) }
      raise 'The calculated site placement is invalid.' unless [a,b,c,d,tx,ty,x,y].all?(&:finite?)
      px,py = a*x+c*y+tx, b*x+d*y+ty
      rotation = Math.atan2(b,a)*180.0/Math::PI + Float(alignment.fetch('rotation_degrees'))
      initial_box = nil
      if alignment['source_dimension_bounds_pdf']
        x0,y0,x1,y1 = alignment.fetch('source_dimension_bounds_pdf').map(&:to_f)
        ratio,_,ox,oy = alignment.fetch('source_to_site_pdf').map(&:to_f)
        factor = Float(alignment.fetch('site_mm_per_pdf_point'))
        height = Float(alignment.fetch('site_height_mm'))
        initial_box = [[x0,y1],[x1,y1],[x1,y0],[x0,y0]].map do |sx,sy|
          sx,sy = (sx*ratio+ox)*factor, height-(sy*ratio+oy)*factor
          [a*sx+c*sy+tx,b*sx+d*sy+ty]
        end
      end
      level=BuildingContext.level(Sketchup.active_model,level,area['unit_id']) if defined?(BuildingContext)
      level.merge(area.slice('underlay_path', 'model_width_mm', 'unit_id')).merge(
        'plan_area_id' => area['id'], 'origin_x_mm' => px, 'origin_y_mm' => py,
        'rotation_degrees' => rotation, 'rotation_centre_mm' => [px,py], 'unit_initial_box_mm' => initial_box)
    end

    def create_unit_trace_views(model, data)
      raise 'The active model changed. Reopen Project Setup.' unless model == Sketchup.active_model
      raise 'Save this project before creating its trace underlays.' if model.path.to_s.empty?
      levels = positioned_levels(data)
      areas = Array(data.dig('drawing_packets', 'architectural', 'plan_areas'))
      raise 'Review all floor heights before creating Trace views.' if levels.empty? || levels.length != Array(data['levels']).length
      heights = levels.map { |level| Float(level.fetch('rl_mm')) }
      raise 'Each floor needs its own finite reduced level.' unless heights.all?(&:finite?) && heights.uniq.length == heights.length
      saved_perimeters = JSON.parse(model.get_attribute(D, UnitPerimeterWorkflow::KEY, '[]'))
      restart_perimeters = !saved_perimeters.empty?
      raise 'Import and review the unit plan areas first.' if areas.empty?
      areas.each do |area|
        raise "The plan image is missing for #{area['unit_name']} #{area['level_name']}." unless File.file?(area['underlay_path'].to_s)
        raise 'A unit plan has no reviewed floor assignment.' unless levels.any? { |level| level['id'] == area['level_id'] }
        width = Float(area.fetch('model_width_mm'))
        raise 'A unit drawing has invalid scale.' unless width.finite? && width.positive?
      end
      ExternalEnvelopeTool.clear_drafts
      architectural = data.dig('drawing_packets', 'architectural')
      positioned = areas.to_h do |area|
        level = levels.find { |candidate| candidate['id'] == area['level_id'] }
        [area['id'], positioned_unit_area(level, area, architectural)]
      end
      previous_transforms = saved_perimeters.to_h do |row|
        image = model.entities.grep(Sketchup::Image).find { |item| item.get_attribute(D, 'plan_area_id') == row['plan_area_id'] }
        raise 'A saved perimeter has no matching drawing. Its placement has not been changed.' unless image
        [row['plan_area_id'], image.transformation.clone]
      end
      model.start_operation('SBG unit trace underlays', true)
      begin
        terrain = TerrainSetup.create(model, data)
        model_page = find_page(model) { |candidate| candidate.get_attribute(D, 'project_model_view') == true }
        model_page ||= model.pages.add('Presentation')
        model_page.set_attribute(D, 'project_model_view', true)
        model_page.set_attribute(D, 'scene_key', 'complete')
        levels.each do |level|
          remove_previous_underlay(model, level['id'])
          matching = areas.select { |area| area['level_id'] == level['id'] }
          matching.each do |area|
            attach_underlay(model, positioned.fetch(area['id']), remove_previous: false)
          end
          page = find_page(model) { |candidate| candidate.get_attribute(D, 'trace_level_id') == level['id'] }
          page ||= model.pages.add(TRACE_PREFIX + level['name'])
          page.set_attribute(D, 'trace_level_id', level['id'])
          page.set_attribute(D, 'trace_level_name', level['name'])
          page.set_attribute(D, 'unit_trace_local_workspace', false)
          page.set_attribute(D, 'trace_level_rl_mm', level['rl_mm'])
          page.transition_time = 0
          page.use_camera = true
          remember_locked_style(page)
          install_model_observers(model)
          page.description = 'Unit plans positioned on the registered survey — shared floor Trace'
          levels.each do |other|
            tag = model.layers[trace_tag_name(other)]
            page.set_visibility(tag, other['id'] == level['id']) if tag
          end
          model.pages.selected_page = page
          levels.each do |other|
            tag = model.layers[trace_tag_name(other)]
            tag.visible = other['id'] == level['id'] if tag
          end
          set_trace_rendering(model)
          images = model.entities.grep(Sketchup::Image).select { |image| image.get_attribute(D, 'trace_level_id') == level['id'] }
          fit_unit_trace_camera(model, page, images)
          page.update(PAGE_USE_ALL)
          page.camera.set(model.active_view.camera.eye, model.active_view.camera.target, Y_AXIS)
          page.camera.perspective = false
          page.camera.height = model.active_view.camera.height
        end
        saved_perimeters.each do |row|
          image = model.entities.grep(Sketchup::Image).find { |item| item.get_attribute(D, 'plan_area_id') == row['plan_area_id'] }
          delta = image.transformation * previous_transforms.fetch(row['plan_area_id']).inverse
          row['outline_mm'] = row['outline_mm'].map do |x,y|
            point = Geom::Point3d.new(x.mm,y.mm,row['rl_mm'].mm).transform(delta)
            [point.x.to_mm,point.y.to_mm]
          end
          row['placement_state'] = 'registered'
          group = model.entities.grep(Sketchup::Group).find { |item| item.get_attribute(D,'kind') == 'unit_trace_perimeter' && item.get_attribute(D,'unit_id') == row['unit_id'] && item.get_attribute(D,'level_id') == row['level_id'] }
          raise 'A saved perimeter group is missing. Placement has been cancelled.' unless group
          group.transform!(delta)
          group.set_attribute(D,'outline_json',JSON.generate(row))
        end
        model.set_attribute(D, UnitPerimeterWorkflow::KEY, JSON.generate(saved_perimeters))
        model_page = find_page(model) { |candidate| candidate.get_attribute(D, 'project_model_view') == true }
        model_page ||= model.pages.add('Presentation')
        model_page.set_attribute(D, 'project_model_view', true)
        model_page.set_attribute(D, 'scene_key', 'complete')
        model_page.description = 'SBG locked presentation view.'
        model.pages.selected_page = model_page
        SceneTool.camera(model, [terrain], [1, -1, 0.55], true)
        apply_presentation_scene(model, model_page, true)
        model.set_attribute(D, 'trace_setup_json', JSON.generate({'schema' => 1, 'levels' => levels, 'site_placement_pending' => false}))
        model.set_attribute(D, 'job_info_json', JSON.generate(data))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      unless restart_perimeters
        first_page = find_page(model) { |candidate| candidate.get_attribute(D, 'trace_level_id') == levels.first['id'] }
        model.pages.selected_page = first_page
        apply_trace_scene(model, first_page)
        UnitPerimeterWorkflow.start(model, data)
      end
      levels.length
    end

    def fitout_level_index(model, level_id)
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      return nil unless setup.is_a?(Hash) && setup['levels'].is_a?(Array)
      levels = setup['levels']
      return nil unless levels.all? { |level| level.is_a?(Hash) && Float(level.fetch('rl_mm')).finite? }
      return nil unless levels.count { |level| level['id'].to_s == level_id.to_s } == 1
      ComponentSettings.storey_index(model, level_id) if defined?(ComponentSettings)
    rescue JSON::ParserError, ArgumentError, TypeError, KeyError
      nil
    end

    def apply_trace_scene(model, page)
      level_id = page.get_attribute(D, 'trace_level_id').to_s
      return if level_id.empty?

      @enforcing_models ||= {}
      return if @enforcing_models[model.object_id]

      @enforcing_models[model.object_id] = true
      refresh_stale_adjacent_balconies(model)
      restore_top_down_camera(model, page)
      apply_locked_style(model, page)

      fitout_index = fitout_level_index(model, level_id)
      fitout_tag = ComponentBrowser.component_level_tag_name(fitout_index) if !fitout_index.nil? && defined?(ComponentBrowser)

      model.layers.each do |tag|
        name = tag.name.to_s
        tag.visible = (name == "SBG_TRACE_#{level_id.upcase.gsub(/[^A-Z0-9]+/, '_')}") if name.start_with?('SBG_TRACE_')
        tag.visible = (name == model_level_tag_name(level_id)) if name.start_with?('SBG_MODEL_')
        tag.visible = (name == trace_context_tag_name(level_id)) if name.start_with?(TRACE_CONTEXT_PREFIX)
        if fitout_tag && name.match?(/\ASB_(?:GF|L\d+)_FITOUT_COMPONENTS\z/)
          tag.visible = name == fitout_tag
        end
      end
      TERRAIN_TAGS.each { |name| model.layers[name].visible = false if model.layers[name] }
      TRACE_HIDDEN_MODEL_TAGS.each { |name| model.layers[name].visible = false if model.layers[name] }
      TRACE_HIDDEN_DOCUMENTATION_TAGS.each { |name| model.layers[name].visible = false if model.layers[name] }
      model.layers.each do |tag|
        tag.visible = false if tag.name.to_s == 'Room Labels' || tag.name.to_s.start_with?('Room Labels - ')
      end
      TraceViewModes.apply(model, page) if defined?(TraceViewModes)
      set_trace_rendering(model)
      if trace_scene_state_dirty?(model, page)
        persist_trace_scene(page)
      end
      model.active_view.invalidate
      Sketchup.status_text = 'SBG Trace: could not resolve the saved fittings level; fittings visibility was preserved.' unless fitout_tag
      page
    ensure
      @enforcing_models.delete(model.object_id) if @enforcing_models
    end

    def trace_context_tag_name(level_id)
      TRACE_CONTEXT_PREFIX + level_id.to_s
    end

    def adjacent_trace_level(levels, index)
      levels[index + 1] || levels[index - 1]
    end

    # Project the adjacent storey's reviewed external wall face into each Trace
    # view. The actual storey remains hidden; only this dashed context is shown.
    def adjacent_trace_balconies(model)
      model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.get_attribute(D, 'kind') == 'floor'

        spec = JSON.parse(group.get_attribute(D, 'timber_floor_spec', '{}'))
        next unless spec['type'] == 'Balcony bearer and joist'

        outline = Array(spec['outline_mm'])
        next if outline.length < 3

        level_id = group.get_attribute(D, 'level_id') || spec['level_id']
        [group, level_id.to_s, outline]
      rescue JSON::ParserError
        nil
      end
    end

    def adjacent_balcony_signature(balconies)
      balconies.map { |group, level, outline| [group.persistent_id, level, outline, group.transformation.to_a] }.sort_by(&:first).to_json
    end

    def refresh_stale_adjacent_balconies(model)
      balconies = adjacent_trace_balconies(model)
      signature = adjacent_balcony_signature(balconies)
      return if model.get_attribute(D, 'trace_adjacent_balcony_signature') == signature
      return if balconies.empty? && !model.get_attribute(D, 'trace_adjacent_balcony_signature')

      refresh_adjacent_outlines(model, balconies: balconies)
    end

    def refresh_adjacent_outlines(model, balconies: adjacent_trace_balconies(model))
      levels = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')).fetch('levels', [])
      return [] if levels.length < 2

      walls = model.entities.grep(Sketchup::Group).select do |group|
        next false unless group.get_attribute(D, 'kind') == 'wall'
        JSON.parse(group.get_attribute(D, 'wall_parameters_json', '{}'))['classification'] == 'external'
      rescue JSON::ParserError
        false
      end
      balcony_signature = adjacent_balcony_signature(balconies)
      old = model.entities.grep(Sketchup::Group).select { |group| group.get_attribute(D, 'kind') == 'trace_adjacent_outline' }
      model.entities.erase_entities(old) unless old.empty?

      material = model.materials['SBG Trace adjacent storey'] || model.materials.add('SBG Trace adjacent storey')
      material.color = Sketchup::Color.new(125, 145, 195)
      created = []
      levels.each_with_index do |target, index|
        source = adjacent_trace_level(levels, index)
        next unless source
        source_walls = walls.select do |wall|
          level_id = wall.get_attribute(D, 'external_envelope_level_id').to_s
          level_id = levels.find { |level| wall.layer.name == model_level_tag_name(level['id']) }&.fetch('id', '').to_s if level_id.empty?
          level_id == source['id'].to_s
        end
        source_balconies = balconies.select { |_group, level_id, _outline| level_id == source['id'].to_s }
        next if source_walls.empty? && source_balconies.empty?

        tag = model.layers[trace_context_tag_name(target['id'])] || model.layers.add(trace_context_tag_name(target['id']))
        tag.line_style = model.line_styles['Short dash']
        tag.page_behavior = LAYER_HIDDEN_BY_DEFAULT | LAYER_IS_HIDDEN_ON_NEW_PAGES
        group = model.entities.add_group
        group.name = "SBG Trace adjacent outline — #{source['name']}"
        group.layer = tag
        group.set_attribute(D, 'kind', 'trace_adjacent_outline')
        group.set_attribute(D, 'trace_level_id', target['id'])
        group.set_attribute(D, 'source_level_id', source['id'])
        group.set_attribute(D, 'source_ids', (source_walls + source_balconies.map(&:first)).map(&:persistent_id))
        z = target['rl_mm'].to_f.mm + 2.mm
        source_walls.each do |wall|
          SegmentWalls.path(wall, :outer).each_cons(2) do |a, b|
            edge = group.entities.add_line([a.x, a.y, z], [b.x, b.y, z])
            edge.material = material
          end
        end
        source_balconies.each do |balcony, _level_id, outline|
          points = outline.map do |x, y|
            point = Geom::Point3d.new(x.mm, y.mm, 0).transform(balcony.transformation)
            [point.x, point.y, z]
          end
          points.each_with_index do |point, index|
            edge = group.entities.add_line(point, points[(index + 1) % points.length])
            edge.material = material if edge
          end
        end
        model.pages.each do |page|
          visible = page.get_attribute(D, 'trace_level_id').to_s == target['id'].to_s
          page.set_visibility(tag, visible)
          page.set_drawingelement_visibility(group, visible)
        end
        created << group
      end
      model.set_attribute(D, 'trace_adjacent_balcony_signature', balcony_signature)
      selected_level = model.pages.selected_page&.get_attribute(D, 'trace_level_id').to_s
      model.layers.each do |tag|
        tag.visible = (tag.name == trace_context_tag_name(selected_level)) if tag.name.start_with?(TRACE_CONTEXT_PREFIX)
      end
      created
    end

    def fit_unit_trace_camera(model, page, images)
      bounds = Geom::BoundingBox.new
      images.each { |image| bounds.add(image.bounds) }
      return if bounds.empty?
      centre = bounds.center
      view = model.active_view
      camera = Sketchup::Camera.new([centre.x, centre.y, centre.z + 100_000], centre, Y_AXIS, false)
      camera.height = [bounds.height, bounds.width * view.vpheight.to_f / view.vpwidth].max * 1.1
      view.camera = camera
      page.use_camera = true
      page.update(PAGE_USE_CAMERA)
    end

    def restore_top_down_camera(model, page)
      view = model.active_view
      current = view.camera
      unit_trace = model.entities.grep(Sketchup::Image).any? { |image| !image.get_attribute(D, 'unit_id').to_s.empty? }
      images = model.entities.grep(Sketchup::Image).select { |image| image.get_attribute(D, 'trace_level_id') == page.get_attribute(D, 'trace_level_id') }
      bounds = Geom::BoundingBox.new
      images.each { |image| bounds.add(image.bounds) }
      target = current.target
      off_plan = unit_trace && !bounds.empty? && (target.x < bounds.min.x || target.x > bounds.max.x || target.y < bounds.min.y || target.y > bounds.max.y)
      underlay = images.find { |image| image.get_attribute(D, 'managed_trace_underlay') == true }
      up = underlay && !unit_trace ? underlay.transformation.yaxis : Y_AXIS
      up = Geom::Vector3d.new(up.x, up.y, 0)
      up = Y_AXIS if up.length < 0.001
      straight = current.up.dot(up.normalize) > 0.999999
      saved = page.camera
      saved_straight = !saved.perspective? && saved.direction.z < -0.999999 && saved.up.dot(up.normalize) > 0.999999
      return if !current.perspective? && current.direction.z < -0.999999 && straight && saved_straight && !off_plan

      target = bounds.center if off_plan
      distance = [current.eye.distance(target), 1000.mm].max
      camera = Sketchup::Camera.new(
        Geom::Point3d.new(target.x, target.y, target.z + distance), target, up, false
      )
      camera.height = current.height unless current.perspective?
      camera.height = [bounds.height, bounds.width * view.vpheight.to_f / view.vpwidth].max * 1.1 if off_plan
      view.camera = camera
      if off_plan
        page.update(PAGE_USE_CAMERA)
      else
        # Correct saved orientation without copying the live view's pan/zoom.
        saved_target = saved.target
        saved_distance = [saved.eye.distance(saved_target), 1000.mm].max
        saved_height = saved.height unless saved.perspective?
        saved.set(Geom::Point3d.new(saved_target.x, saved_target.y, saved_target.z + saved_distance), saved_target, up)
        saved.perspective = false
        saved.height = saved_height if saved_height
      end
    end

    def queue_scene_enforcement(model)
      return if @enforcing_models && @enforcing_models[model.object_id]
      page = model.pages.selected_page
      return unless page
      trace_scene = !page.get_attribute(D, 'trace_level_id').to_s.empty?
      presentation_scene = page.get_attribute(D, 'project_model_view') == true
      return unless trace_scene || presentation_scene

      @pending_enforcement ||= {}
      return if @pending_enforcement[model.object_id]

      @pending_enforcement[model.object_id] = true
      UI.start_timer(0, false) do
        @pending_enforcement.delete(model.object_id)
        next unless model == Sketchup.active_model

        selected = model.pages.selected_page
        if selected&.get_attribute(D, 'project_model_view') == true
          apply_presentation_scene(model, selected)
        else
          apply_trace_scene(model, selected) if selected
        end
      end
    end

    def apply_presentation_scene(model, page, force = false)
      return unless page&.get_attribute(D, 'project_model_view') == true
      TraceViewModes.apply_unit_visibility(model, false) if defined?(TraceViewModes)

      @enforcing_models ||= {}
      return if @enforcing_models[model.object_id]

      @enforcing_models[model.object_id] = true
      SceneTool.style(model, false, false)
      style = model.styles.selected_style
      page.set_attribute(D, PRESENTATION_STYLE_KEY, style.name.to_s)
      page.use_style = style unless page.style == style
      presentation_level_mode = if defined?(TraceViewModes)
                                  TraceViewModes.presentation_mode(model)
                                else
                                  'both'
                                end
      model.layers.each do |tag|
        visible = SceneTool.tag_visible_for_scene?(tag.name, :presentation, nil)
        visible = false if tag.name.to_s.start_with?('SBG_TRACE_')
        visible = false if tag.name.to_s.start_with?(TRACE_CONTEXT_PREFIX)
        visible = true if tag.name.to_s.start_with?('SBG_MODEL_')
        visible = presentation_level_mode != 'level_1' if tag.name.to_s == model_level_tag_name(TraceViewModes.presentation_storey_id(model,'ground'))
        visible = presentation_level_mode != 'ground' if tag.name.to_s == model_level_tag_name(TraceViewModes.presentation_storey_id(model,'level_1'))
          visible = presentation_level_mode == 'both' if tag.name.to_s.upcase.start_with?('SB_LANDSCAP')
        if %w[SB_SITE_TERRAIN SB_SITE_PROPOSED_TERRAIN].include?(tag.name.to_s)
          visible = presentation_level_mode == 'both'
        end
        if presentation_level_mode != 'both' && tag.name.to_s.upcase.start_with?('SB_ROOF')
          visible = false
        end
        visible = false if %w[SB_ROOF_BLANKET SB_ROOF_TRACE_GUIDES].include?(tag.name.to_s.upcase)
        tag.visible = visible
        tag.visible = presentation_level_mode == 'both' if %w[SB_ROOM_CEILINGS SB_ROOM_CORNICES].include?(tag.name.to_s)
      end
      model.entities.each do |entity|
        next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        next if defined?(StairDesignerPrototype) && StairDesignerPrototype.instance_variable_get(:@preview_entity)==entity
        if entity.get_attribute(D,'kind')=='ceiling' && entity.layer.name=='SB_ROOM_CEILINGS'
          entity.hidden=presentation_level_mode!='both'
          next
        end
          if defined?(ComponentSettings) && (rule=ComponentSettings.saved_rule(entity))
            index=ComponentSettings.display_level_index(entity,model)
            entity.hidden=!ComponentSettings.visible?(rule,:presentation,nil,index,presentation_level_mode)
            next
          end
          if defined?(GardenBed) && GardenBed.landscaping?(entity)
            entity.hidden = presentation_level_mode != 'both'
            next
          end
        if entity.get_attribute(D, 'kind').to_s.include?('roof')
          entity.hidden = presentation_level_mode != 'both'
          next
        end
        entity.hidden = false if TagStandard.tag_controlled?(entity)
        next unless defined?(TraceViewModes)
        level_id = TraceViewModes.presentation_entity_level(model, entity)
        next if level_id.to_s.empty?
        entity.hidden = case presentation_level_mode
                        when 'ground' then level_id.to_s != TraceViewModes.presentation_storey_id(model,'ground').to_s
                        when 'level_1' then level_id.to_s != TraceViewModes.presentation_storey_id(model,'level_1').to_s
                        else false
                        end
      end
      ComponentSettings.apply_representation_visibility(model,:presentation,nil,presentation_level_mode) if defined?(ComponentSettings)
      if presentation_level_mode == 'both'
        proposed_terrain = model.entities.find do |entity|
          (entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)) &&
            (entity.layer.name.to_s == 'SB_SITE_PROPOSED_TERRAIN' ||
             entity.get_attribute(D, 'site_role').to_s == 'proposed_terrain')
        end
        if proposed_terrain&.valid?
          model.entities.each do |entity|
            next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
            role = entity.get_attribute(D, 'site_role').to_s
            tag = entity.layer.name.to_s
            entity.hidden = true if tag == 'SB_SITE_TERRAIN' || role == 'terrain'
          end
          proposed_terrain.hidden = false
        end
      end
      model.entities.active_section_plane = nil
      model.shadow_info['DisplayShadows'] = false
      page.use_camera = true
      page.use_hidden_objects = true
      page.use_hidden_layers = true
      page.use_section_planes = true
      page.use_rendering_options = true
      page.use_shadow_info = true
      page.transition_time = 0
      page.update(PAGE_USE_ALL) if force || presentation_scene_state_dirty?(model, page)
      model.active_view.invalidate
      page
    ensure
      @enforcing_models.delete(model.object_id) if @enforcing_models
    end

    def presentation_scene_state_dirty?(model, page)
      saved_hidden = page.layers.map(&:name).sort
      live_hidden = model.layers.reject(&:visible?).map(&:name).sort
      return true unless saved_hidden == live_hidden
      return true unless page.style == model.styles.selected_style

      false
    end

    def remove_legacy_presentation_label(model)
      legacy = model.entities.grep(Sketchup::Text).select do |text|
        text.text.to_s.strip.match?(/\AMODEL VIEW\s*[·:\-]\s*ROOF ON\z/i)
      end
      model.entities.erase_entities(legacy) unless legacy.empty?
    end

    def disable_nathers_active_view_overlay(model)
      return unless model.respond_to?(:overlays)

      model.overlays.each do |overlay|
        next unless overlay.respond_to?(:name) && overlay.name.to_s == 'SB NatHERS Active View'

        overlay.enabled = false
      end
    end

    def remember_locked_style(page)
      current = page.get_attribute(D, LOCKED_STYLE_KEY).to_s
      name = current
      name = page.style&.name.to_s if name.empty?
      page.set_attribute(D, LOCKED_STYLE_KEY, name) unless name.empty? || current == name
      name
    end

    def apply_locked_style(model, page)
      name = remember_locked_style(page)
      return nil if name.empty?

      style = model.styles.find { |candidate| candidate.name.to_s == name }
      return nil unless style

      model.styles.selected_style = style unless model.styles.selected_style == style
      page.use_style = style unless page.style == style
      style
    end

    def trace_scene_state_dirty?(model, page)
      locked_style = page.get_attribute(D, LOCKED_STYLE_KEY).to_s
      return true unless locked_style.empty? || page.style&.name.to_s == locked_style

      saved_hidden = page.layers.map(&:name).sort
      live_hidden = model.layers.reject(&:visible?).map(&:name).sort
      return true unless saved_hidden == live_hidden

      %w[ModelTransparency RenderMode Texture].any? do |key|
        page.rendering_options[key] != model.rendering_options[key]
      end
    end

    def persist_trace_scene(page)
      page.update(PAGE_USE_RENDERING_OPTIONS | PAGE_USE_LAYER_VISIBILITY)
    end

    def set_trace_rendering(model)
      options = model.rendering_options
      set_rendering_option(options, 'ModelTransparency', true)
      set_rendering_option(options, 'RenderMode', 0)
      set_rendering_option(options, 'Texture', false)
    end

    def set_trace_rendering_on_page(page)
      options = page.rendering_options
      set_rendering_option(options, 'ModelTransparency', true)
      set_rendering_option(options, 'RenderMode', 0)
      set_rendering_option(options, 'Texture', false)
    end

    def set_rendering_option(options, key, value)
      options[key] = value if options.keys.include?(key) && options[key] != value
    end

    def set_top_camera(model, level)
      # Match the approved NatHERS trace presentation: centre the complete A3
      # plan sheet and let SketchUp fit it to the viewport. Do not use
      # model-wide zoom extents because unrelated geometry makes the plan tiny.
      underlay = trace_underlay(model, level['id'])
      bounds = underlay ? underlay.bounds : active_level_bounds(model, level['id'])
      centre = bounds ? bounds.center : Geom::Point3d.new(0, 0, level['rl_mm'].to_f.mm)
      width = bounds ? bounds.width : 20_000.mm
      height = bounds ? bounds.height : 20_000.mm
      extent = [width, height, 20_000.mm].max
      eye = Geom::Point3d.new(centre.x, centre.y, centre.z + extent * 2.0)
      target = Geom::Point3d.new(centre.x, centre.y, level['rl_mm'].to_f.mm)
      rotation = Geom::Transformation.rotation(ORIGIN, Z_AXIS, level['rotation_degrees'].to_f.degrees)
      camera = Sketchup::Camera.new(eye, target, Y_AXIS.transform(rotation), false)
      camera.perspective = false
      model.active_view.camera = camera
      model.active_view.zoom(underlay) if underlay
    end

    def trace_underlay(model, level_id)
      model.entities.grep(Sketchup::Image).find do |entity|
        entity.get_attribute(D, 'managed_trace_underlay') == true &&
          entity.get_attribute(D, 'trace_level_id').to_s == level_id.to_s
      end
    end

    def active_level_bounds(model, level_id)
      names = [trace_tag_name({'id' => level_id}), "SBG_MODEL_#{level_id.to_s.upcase.gsub(/[^A-Z0-9]+/, '_')}"]
      entities = model.entities.select { |entity| entity.respond_to?(:layer) && names.include?(entity.layer.name.to_s) }
      return nil if entities.empty?

      bounds = Geom::BoundingBox.new
      entities.each { |entity| bounds.add(entity.bounds) }
      bounds
    end

    def elevation_drawings(data)
      Array(data['drawings']).select { |drawing| drawing['kind'] == 'elevation' && drawing['confirmed'] == true }
    end

    def show_elevations(model = Sketchup.active_model, data = nil)
      raise 'The active model changed. Reopen Project Setup.' unless model == Sketchup.active_model
      if @elevation_dialog&.visible?
        @elevation_dialog.close
        return
      end

      data ||= JSON.parse(model.get_attribute(D, 'job_info_json', '{}'))
      viewer_drawings = elevation_drawings(data) + Array(data['drawings']).select { |drawing| drawing['kind'] == 'site_plan' && drawing['confirmed'] == true }
      pages = viewer_drawings.filter_map do |drawing|
        path = drawing['path'].to_s
        next unless File.file?(path) && IMAGE_EXTENSIONS.include?(File.extname(path).downcase)

        {
          'title' => drawing['title'].to_s.strip.empty? ? 'Elevation' : drawing['title'].to_s.strip,
          'sheet' => drawing['sheet'].to_s,
          'revision' => drawing['revision'].to_s,
          'path' => path,
          'source_pdf' => drawing['source_pdf'].to_s,
          'page' => drawing['page'].to_i
        }
      end
      if pages.empty?
        UI.messagebox('No confirmed elevation pages are available. Import the architectural drawings or confirm the elevation pages in Project Information first.')
        return
      end

      @elevation_dialog = UI::HtmlDialog.new(
        dialog_title: 'SBG Elevations',
        preferences_key: 'SBGCompactElevationViewer',
        scrollable: false,
        resizable: true,
        width: 390,
        height: 520,
        min_width: 290,
        min_height: 330,
        style: UI::HtmlDialog::STYLE_UTILITY
      )
      @elevation_dialog.set_html(elevation_html(pages))
      @elevation_dialog.add_action_callback('sharp_preview') do |_context, index|
        begin
          index = Integer(index)
          path = sharp_elevation_preview(pages.fetch(index))
          @elevation_dialog&.execute_script("window.sharpPreviewReady(#{index}, #{JSON.generate(path)});")
        rescue StandardError => error
          warn "SBG elevation preview: #{error.message}"
        end
      end
      @elevation_dialog.add_action_callback('hide') { @elevation_dialog&.close }
      opened_dialog = @elevation_dialog
      @elevation_dialog.set_on_closed { @elevation_dialog = nil if @elevation_dialog.equal?(opened_dialog) }
      @elevation_dialog.show
    rescue JSON::ParserError
      UI.messagebox('The stored project information is invalid. Reopen Project Information and save it before viewing elevations.')
    end

    def elevation_html(pages)
      <<~HTML
        <!doctype html><html><head><meta charset="utf-8"><style>
        *{box-sizing:border-box}html,body{width:100%;height:100%;margin:0;overflow:hidden;font:13px Arial;color:#263238;background:#edf2f4}
        body{display:flex;flex-direction:column}.head{padding:10px 12px 7px;background:#fff;border-bottom:1px solid #ccd6db}.head strong{font-size:15px}.head span{display:block;color:#607d8b;margin-top:3px}
        .viewer{flex:1;min-height:0;padding:8px;display:flex;align-items:center;justify-content:center;overflow:hidden;cursor:grab}.viewer.dragging{cursor:grabbing}.viewer img{display:block;max-width:100%;max-height:100%;object-fit:contain;background:#fff;border:1px solid #cfd8dc;box-shadow:0 1px 4px #0002;user-select:none;transform-origin:center center;will-change:transform}
        .actions{display:grid;grid-template-columns:1fr 1fr 1fr;gap:7px;padding:9px;background:#fff;border-top:1px solid #ccd6db}button{padding:9px 6px;border:1px solid #aebbc1;border-radius:4px;background:#f7f9fa;cursor:pointer}button.primary{background:#176893;color:#fff;border-color:#176893}button:disabled{opacity:.4;cursor:default}
        </style></head><body><div class="head"><strong id="title"></strong><span id="position"></span></div><div class="viewer"><img id="image" alt="Elevation drawing"></div><div class="actions"><button id="previous" onclick="move(-1)">Previous</button><button id="next" class="primary" onclick="move(1)">Next</button><button onclick="sketchup.hide()">Hide</button></div><script>
        const pages=#{ProjectLibrary.javascript(pages)};let index=0,scale=1,panX=0,panY=0,dragging=false,startX=0,startY=0;
        function fileUrl(path){return encodeURI('file:///'+String(path||'').replace(/\\\\/g,'/'))}
        const viewer=document.querySelector('.viewer'),image=document.getElementById('image');
        function applyView(){if(!image.naturalWidth)return;const fit=Math.min((viewer.clientWidth-16)/image.naturalWidth,(viewer.clientHeight-16)/image.naturalHeight);image.style.maxWidth='none';image.style.maxHeight='none';image.style.width=(image.naturalWidth*fit*scale)+'px';image.style.height=(image.naturalHeight*fit*scale)+'px';image.style.willChange='auto';image.style.transform='translate('+panX+'px,'+panY+'px)'}
        image.addEventListener('load',applyView);window.addEventListener('resize',applyView);
        function resetView(){scale=1;panX=0;panY=0;applyView()}
        function render(){let page=pages[index],detail=[page.sheet,page.revision&&('Revision '+page.revision)].filter(Boolean).join(' · ');image.src=fileUrl(page.path);document.getElementById('title').textContent=page.title+(detail?' · '+detail:'');document.getElementById('position').textContent='Drawing '+(index+1)+' of '+pages.length+' · wheel zoom · drag to pan';document.getElementById('previous').disabled=index===0;document.getElementById('next').disabled=index===pages.length-1;resetView()}
        window.sharpPreviewReady=function(pageIndex,path){pages[pageIndex].path=path;if(pageIndex===index)image.src=fileUrl(path)};
        const renderPreview=render;render=function(){renderPreview();if(!pages[index].requested){pages[index].requested=true;setTimeout(()=>sketchup.sharp_preview(index),200)}};
        function move(amount){index=Math.max(0,Math.min(pages.length-1,index+amount));render()}
        viewer.addEventListener('wheel',event=>{event.preventDefault();const old=scale;scale=Math.max(1,Math.min(6,scale*(event.deltaY<0?1.18:1/1.18)));if(scale===1){panX=0;panY=0}else{panX*=scale/old;panY*=scale/old}applyView()},{passive:false});
        viewer.addEventListener('mousedown',event=>{if(scale<=1)return;dragging=true;startX=event.clientX-panX;startY=event.clientY-panY;viewer.classList.add('dragging')});
        window.addEventListener('mousemove',event=>{if(!dragging)return;panX=event.clientX-startX;panY=event.clientY-startY;applyView()});
        window.addEventListener('mouseup',()=>{dragging=false;viewer.classList.remove('dragging')});
        viewer.addEventListener('dblclick',resetView);
        document.addEventListener('keydown',event=>{if(event.key==='ArrowLeft')move(-1);if(event.key==='ArrowRight')move(1);if(event.key==='Escape')sketchup.hide()});
        render();setTimeout(()=>{try{window.moveTo(screen.availLeft+screen.availWidth-window.outerWidth-18,screen.availTop+82)}catch(_error){}},80);
        </script></body></html>
      HTML
    end

    def sharp_elevation_preview(page)
      require 'tmpdir'
      require 'digest'
      require 'fileutils'
      require 'open3'
      pdf = page['source_pdf']
      return page['path'] unless File.file?(pdf) && page['page'].positive?
      key = Digest::SHA256.hexdigest([pdf, File.size(pdf), File.mtime(pdf).to_f, page['page'], 300].join('|'))
      folder = File.join(ENV.fetch('LOCALAPPDATA', Dir.tmpdir), 'SBG', 'elevation-previews')
      FileUtils.mkdir_p(folder)
      output = File.join(folder, "#{key}.png")
      return output if File.file?(output) && File.size(output).positive?
      python = DrawingPacket.send(:find_python)
      raise 'PDF reader unavailable' unless python
      script = File.join(__dir__, 'backend', 'pdf_page_renderer.py')
      _stdout, stderr, status = Open3.capture3(python, script, pdf, page['page'].to_s, output, '300')
      raise "Preview render failed: #{stderr}" unless status.success? && File.file?(output)
      output
    end
  end
end

SolidBuildingGroupBuild::TraceSetup.install_scene_observer
SolidBuildingGroupBuild::TraceSetup.install_model_observers
