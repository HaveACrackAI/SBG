# frozen_string_literal: true

require 'json'

module SolidBuildingGroupBuild
  module TraceViewModes
    extend self

    D = 'solid_building_group_build'
    ATTRIBUTE = 'trace_overlay_mode'
    PRESENTATION_ATTRIBUTE = 'presentation_level_mode'
    MODES = %w[normal slabs zones roofs ceilings].freeze
    PRESENTATION_MODES = %w[both ground level_1].freeze
    REVIEW_TAG_PREFIXES = %w[SBG_SLAB_FOOTPRINTS_ SBG_ZONES_].freeze
    NATHERS_REVIEW_OVERLAY_IDS = %w[
      solidbuildinggroup.nathers.zones
      solidbuildinggroup.nathers.thermal_floors
    ].freeze
    NATHERS_LABEL_ID = 'solidbuildinggroup.nathers.view_mode_label'

    def mode(model = Sketchup.active_model)
      value = model.get_attribute(D, ATTRIBUTE, 'normal').to_s
      MODES.include?(value) ? value : 'normal'
    end

    def trace_level_id(page = Sketchup.active_model.pages.selected_page)
      page&.get_attribute(D, 'trace_level_id').to_s
    end

    def trace_scene?(page = Sketchup.active_model.pages.selected_page)
      !trace_level_id(page).empty?
    end

    def presentation_scene?(page = Sketchup.active_model.pages.selected_page)
      page && page.name.to_s.casecmp('Presentation').zero?
    end

    def presentation_mode(model = Sketchup.active_model)
      value = model.get_attribute(D, PRESENTATION_ATTRIBUTE, 'both').to_s
      PRESENTATION_MODES.include?(value) ? value : 'both'
    end

    def presentation_storey_id(model, selected)
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      levels = Array(setup['levels']).sort_by { |level| level['rl_mm'].to_f }
      index = selected == 'ground' ? 0 : 1
      levels[index]&.fetch('id', nil) || (index == 0 ? 'ground-level' : 'level-1')
    rescue JSON::ParserError
      selected == 'ground' ? 'ground-level' : 'level-1'
    end

    def apply_presentation(model = Sketchup.active_model)
      apply_unit_visibility(model, false)
      selected = presentation_mode(model)
      %w[SB_ROOM_CEILINGS SB_ROOM_CORNICES].each { |name|tag=model.layers[name];tag.visible=selected=='both' if tag }
      model.entities.each { |entity|entity.hidden=selected!='both' if entity.get_attribute(D,'kind')=='ceiling' && entity.layer.name=='SB_ROOM_CEILINGS' }
      if defined?(ComponentSettings)
        model.entities.each do |entity|
          next unless (rule=ComponentSettings.saved_rule(entity))
          entity.hidden=!ComponentSettings.visible?(rule,:presentation,nil,ComponentSettings.display_level_index(entity,model),selected)
          entity.layer.visible=!entity.hidden?
        end
      end
      model.layers.each { |tag| tag.visible = selected == 'both' if tag.name.upcase.start_with?('SB_LANDSCAP') }
      ground = model.layers[TraceSetup.model_level_tag_name(presentation_storey_id(model,'ground'))]
      level_1 = model.layers[TraceSetup.model_level_tag_name(presentation_storey_id(model,'level_1'))]
      ground.visible = selected != 'level_1' if ground
      level_1.visible = selected != 'ground' if level_1
      %w[SB_SITE_TERRAIN SB_SITE_PROPOSED_TERRAIN].each do |name|
        tag = model.layers[name]
        tag.visible = selected == 'both' if tag
      end
      hide_review_tags(model)
      ComponentSettings.apply_representation_visibility(model,:presentation,nil,selected) if defined?(ComponentSettings)
      model.active_view.invalidate
      selected
    end

    def presentation_entity_level(model, entity)
      saved = entity.get_attribute(D, 'level_id').to_s
      saved = entity.get_attribute(D, 'external_envelope_level_id').to_s if saved.empty?
      return saved unless saved.empty?

      layer_name = entity.layer.name.to_s
      return 'ground-level' if layer_name == 'SBG_MODEL_GROUND_LEVEL'
      return 'level-1' if layer_name == 'SBG_MODEL_LEVEL_1'

      kind = entity.get_attribute(D, 'kind').to_s
      if kind == 'wall'
        parent_pid = entity.get_attribute(D, 'roof_infill_parent_pid')
        parent = model.find_entity_by_persistent_id(parent_pid.to_i) if parent_pid
        if parent && parent != entity
          inherited = parent.get_attribute(D, 'level_id').to_s
          inherited = parent.get_attribute(D, 'external_envelope_level_id').to_s if inherited.empty?
          return inherited unless inherited.empty?
        end
        setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')) rescue {}
        levels = Array(setup['levels'])
        base = entity.bounds.min.z.to_mm
        below = levels.select { |level| level['rl_mm'].to_f <= base + 1.0 }
        nearest = below.max_by { |level| level['rl_mm'].to_f } || levels.min_by { |level| (level['rl_mm'].to_f - base).abs }
        return nearest && nearest['id'].to_s
      end
      if kind == 'column'
        setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')) rescue {}
        nearest = Array(setup['levels']).min_by { |level| (level['rl_mm'].to_f - entity.bounds.min.z.to_mm).abs }
        return nearest && nearest['id'].to_s
      end
      return nil unless %w[slab floor].include?(kind)
      spec = if kind == 'slab'
               JSON.parse(entity.get_attribute(D, 'slab_spec_json', '{}')) rescue {}
             else
               JSON.parse(entity.get_attribute(D, 'timber_floor_spec', '{}')) rescue {}
             end
      saved = spec['level_id'].to_s
      return saved unless saved.empty?

      top = kind == 'slab' ? spec['top_mm'].to_f : entity.get_attribute(D, 'floor_top_mm', 0.0).to_f
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')) rescue {}
      nearest = Array(setup['levels']).min_by { |level| (level['rl_mm'].to_f - top).abs }
      nearest && nearest['id'].to_s
    end

    def toggle_presentation(model = Sketchup.active_model)
      next_mode = PRESENTATION_MODES[(PRESENTATION_MODES.index(presentation_mode(model)) + 1) % PRESENTATION_MODES.length]
      model.set_attribute(D, PRESENTATION_ATTRIBUTE, next_mode)
      page = model.pages.selected_page
      if defined?(TraceSetup) && presentation_scene?(page)
        TraceSetup.apply_presentation_scene(model, page, true)
      else
        apply_presentation(model)
      end
      label = {'both' => 'Both levels', 'ground' => 'Ground floor', 'level_1' => 'Level 1'}[next_mode]
      Sketchup.status_text = "Presentation view: #{label}"
      next_mode
    end

    def level_key(level_id)
      level_id.to_s.upcase.gsub(/[^A-Z0-9]+/, '_')
    end

    def slab_tag_name(level_id)
      "SBG_SLAB_FOOTPRINTS_#{level_key(level_id)}"
    end

    def zone_tag_name(level_id)
      "SBG_ZONES_#{level_key(level_id)}"
    end

    def review_tag?(name)
      REVIEW_TAG_PREFIXES.any? { |prefix| name.to_s.start_with?(prefix) }
    end

    def hide_review_tags(model)
      model.layers.each { |tag| tag.visible = false if review_tag?(tag.name) }
    end

    def roof_level_id(entity)
      saved = presentation_entity_level(Sketchup.active_model, entity).to_s
      return saved unless saved.empty?
      parameters = JSON.parse(entity.get_attribute(D, 'gable_parameters_json', '{}')) rescue {}
      # Older tested roofs preserve their supporting Trace level in this datum.
      parameters['bearing_source'].to_s[/on Trace level (\S+)/, 1].to_s
    end

    def apply_roof_view(model, level_id, show_roofs)
      model.entities.each do |entity|
        next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        kind = entity.get_attribute(D, 'kind').to_s
        next unless %w[skillion_roof compound_roof gable_roof roof].include?(kind)
        roof_level = roof_level_id(entity)
        next if roof_level.empty?
        tag_name = "SB_ROOF_ASSEMBLIES_#{level_key(roof_level)}"
        entity.layer = TagStandard.ensure_tag(model, tag_name)
        entity.set_attribute(D, 'level_id', roof_level)
      end
      model.layers.each do |tag|
        name = tag.name.to_s
        next unless name.start_with?('SB_ROOF')
        visible = show_roofs
        visible = show_roofs && name == "SB_ROOF_ASSEMBLIES_#{level_key(level_id)}" if name.start_with?('SB_ROOF_ASSEMBLIES_')
        visible = false if %w[SB_ROOF_TRACE_GUIDES SB_ROOF_BLANKET SB_ROOF_RAFTERS SB_ROOF_BATTENS SB_ROOF_FRAMING SB_ROOF_TRUSSES SB_ROOF_LOWER_PLAN_LINES SB_ROOF_PLAN_SYMBOLIC_LINES SB_ROOF_PLAN_WALL_BELOW].include?(name)
        tag.visible = visible
      end
    end

    def disable_nathers_review_overlays(model)
      return unless model.respond_to?(:overlays)

      model.overlays.each do |overlay|
        overlay.enabled = false if NATHERS_REVIEW_OVERLAY_IDS.include?(overlay.overlay_id)
      end
    end

    def apply(model = Sketchup.active_model, page = model.pages.selected_page)
      # SBG owns review display in SBG trace scenes. The NatHERS review
      # overlays otherwise draw and intercept picks independently of this
      # three-state controller.
      disable_nathers_review_overlays(model)
      level_id = trace_level_id(page)
      if level_id.empty?
        apply_ceiling_view(model, level_id, false)
        return hide_review_tags(model)
      end

      selected_mode = mode(model)
      index = TraceSetup.fitout_level_index(model, level_id)
      if defined?(ComponentSettings) && !index.nil?
        model.entities.each do |entity|
          next unless (rule=ComponentSettings.saved_rule(entity))
          hidden=!ComponentSettings.visible?(rule,:trace,index,ComponentSettings.display_level_index(entity,model))
          if entity.get_attribute(D,'unit_visibility_hidden_before').nil?
            entity.hidden=hidden unless entity.hidden? == hidden
          elsif entity.get_attribute(D,'unit_visibility_hidden_before') != hidden
            entity.set_attribute(D,'unit_visibility_hidden_before',hidden)
          end
          entity.layer.visible=!hidden unless entity.layer.visible? == !hidden
        end
      end
      model.layers.each { |tag| tag.visible = false if tag.name.upcase.start_with?('SB_LANDSCAP') }
      # Trace uses the level-filtered review outlines, not a concrete solid
      # whose standard container is Untagged and bypasses tag visibility.
      model.entities.grep(Sketchup::Group).each do |entity|
        next unless entity.get_attribute(D, 'kind') == 'slab' && entity.layer.name == 'Layer0'
        entity.hidden = true
      end
      model.entities.grep(Sketchup::Group).each do |entity|
        next unless entity.get_attribute(D, 'kind') == 'wall' && entity.layer.name == 'Layer0'
        wall_level = presentation_entity_level(model, entity)
        next if wall_level.to_s.empty?
        hidden = wall_level.to_s != level_id.to_s
        if entity.get_attribute(D,'unit_visibility_hidden_before').nil?
          entity.hidden = hidden unless entity.hidden? == hidden
        elsif entity.get_attribute(D,'unit_visibility_hidden_before') != hidden
          entity.set_attribute(D,'unit_visibility_hidden_before',hidden)
        end
      end
      wanted = case selected_mode
               when 'slabs' then slab_tag_name(level_id)
               when 'zones', 'ceilings' then zone_tag_name(level_id)
               end
      model.layers.each do |tag|
        tag.visible = !wanted.nil? && tag.name.to_s == wanted if review_tag?(tag.name)
      end
      apply_roof_view(model, level_id, selected_mode == 'roofs')
      apply_ceiling_view(model, level_id, selected_mode == 'ceilings')
      ComponentSettings.apply_representation_visibility(model,:trace,index) if defined?(ComponentSettings) && !index.nil?
      apply_unit_visibility(model)
      model.active_view.invalidate
      selected_mode
    end

    def apply_ceiling_view(model, level_id, enabled)
      @ceiling_view ||= {}
      original = @ceiling_view.delete(model)
      original&.each { |item, visible| item.visible = visible if item.valid? }
      return unless enabled
      state = {}
      %w[SB_CEILINGS SB_ROOM_CEILINGS SB_ROOM_CORNICES].each do |name|
        tag = model.layers[name]
        next unless tag
        state[tag] = tag.visible?
        tag.visible = true
      end
      model.entities.grep(Sketchup::Group).each do |ceiling|
        next unless ceiling.get_attribute(D, 'kind') == 'ceiling'
        spec = JSON.parse(ceiling.get_attribute(D, 'ceiling_spec_json', '{}'))
        state[ceiling] = ceiling.visible?
        ceiling.visible = spec['level_id'].to_s == level_id.to_s
      end
      @ceiling_view[model] = state
    end

    def toggle(model = Sketchup.active_model)
      page = model.pages.selected_page
      if page && defined?(AICollaboration) && page == AICollaboration.page(model)
        return AICollaboration.cycle_floor(model)
      end
      return toggle_presentation(model) if presentation_scene?(page)
      unless trace_scene?(page)
        Sketchup.status_text = 'Level and review layers are available in Presentation or an SBG Trace scene.'
        return
      end

      next_mode = MODES[(MODES.index(mode(model)) + 1) % MODES.length]
      model.set_attribute(D, ATTRIBUTE, next_mode)
      TraceSetup.apply_trace_scene(model, page)
      label = {'normal' => 'Normal', 'slabs' => 'Slab footprints', 'zones' => 'Zones', 'roofs' => 'Roof view', 'ceilings' => 'Ceiling view'}[next_mode]
      zone_tag = model.layers[zone_tag_name(trace_level_id(page))]
      suffix = next_mode == 'zones' && zone_tag.nil? ? ' — no zones on this level yet' : ''
      Sketchup.status_text = "Trace view: #{label}#{suffix}"
      next_mode
    end

    def current_view_label(model = Sketchup.active_model)
      if presentation_scene?(model.pages.selected_page)
        return {'both'=>'PRESENTATION — BOTH LEVELS','ground'=>'GROUND FLOOR','level_1'=>'LEVEL 1'}[presentation_mode(model)]
      end
      return nil unless trace_scene?(model.pages.selected_page)
      {'normal'=>'NORMAL VIEW','slabs'=>'SLAB VIEW','zones'=>'ZONE VIEW','roofs'=>'ROOF VIEW','ceilings'=>'CEILING VIEW'}[mode(model)]
    end

    def unit_choices(model)
      data = JSON.parse(model.get_attribute(D,'job_info_json','{}'))
      if data.dig('project','drawing_method')=='free_draw'
        return [] unless data.dig('project','dwelling_mode')=='multi'
        return Array(data['free_draw_units']).map { |unit| [unit['name'],unit['id']] }
      end
      packet = data.dig('drawing_packets','architectural')
      return [] unless packet && packet['plan_area_registration_required']
      Array(packet['plan_areas']).map { |area| [area['unit_name'],area['unit_id']] }.uniq
    rescue JSON::ParserError
      []
    end

    def active_unit(model)
      (@active_units ||= {})[model.object_id] || 'all'
    end

    def restore_unit_visibility(model)
      model.entities.each do |entity|
        before = entity.get_attribute(D, 'unit_visibility_hidden_before')
        next if before.nil?
        entity.hidden = before
        entity.delete_attribute(D, 'unit_visibility_hidden_before')
      end
    end

    def visibility_unit(model, entity)
      context = BuildingContext.inherited(model, entity)
      return context['unit_id'] unless context['unit_id'].to_s.empty?
      footprint = JSON.parse(entity.get_attribute(D, 'slab_footprint_spec_json', '{}'))
      return footprint['unit_id'] unless footprint['unit_id'].to_s.empty?
      zone_id = entity.get_attribute(D, 'zone_id')
      if zone_id
        zone = model.entities.find do |item|
          raw = item.get_attribute(D, 'zone_spec_json')
          raw && JSON.parse(raw)['id'] == zone_id
        end
        return BuildingContext.inherited(model,zone)['unit_id'] if zone
      end
      return nil unless %w[slab floor].include?(entity.get_attribute(D, 'kind'))
      raw = entity.get_attribute(D, 'slab_spec_json') || entity.get_attribute(D, 'timber_floor_spec')
      spec = JSON.parse(raw || '{}')
      polygon = Array(spec['outline_mm']).map do |x,y|
        point = Geom::Point3d.new(x.mm,y.mm,0).transform(entity.transformation)
        [point.x.to_mm,point.y.to_mm]
      end
      return nil if polygon.length < 3
      triangles = FloorOutline.triangles(polygon)
      owners = model.entities.grep(Sketchup::Group).filter_map do |wall|
        next unless wall.get_attribute(D, 'kind') == 'wall'
        next unless wall.get_attribute(D, 'external_envelope_level_id') == context['level_id']
        path = SegmentWalls.path(wall, :frame_outer)
        next unless path.length > 3 && path.first.distance(path.last).to_mm < 0.1
        outline = path[0...-1].map { |point| [point.x.to_mm,point.y.to_mm] }
        overlap = FloorOutline.clip(triangles,FloorOutline.triangles(outline)).sum { |part| FloorOutline.area(part).abs }
        next unless overlap > 1.0
        BuildingContext.inherited(model, wall)['unit_id']
      end.compact.uniq
      owners.length == 1 ? owners.first : nil
    end

    def apply_unit_visibility(model, in_trace = trace_scene?(model.pages.selected_page))
      selected = in_trace ? active_unit(model) : 'all'
      model.entities.grep(Sketchup::Image).each do |image|
        next unless image.get_attribute(D,'plan_area_id') && image.get_attribute(D,'unit_id')
        hidden = selected != 'all' && image.get_attribute(D,'unit_id') != selected
        image.hidden = hidden unless image.hidden? == hidden
      end
      if selected != 'all' && defined?(BuildingContext)
        model.entities.each do |entity|
          next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          unit = visibility_unit(model, entity)
          before = entity.get_attribute(D, 'unit_visibility_hidden_before')
          if !unit.to_s.empty? && unit != selected
            entity.set_attribute(D, 'unit_visibility_hidden_before', entity.hidden?) if before.nil?
            entity.hidden = true unless entity.hidden?
          elsif !before.nil?
            entity.hidden = before unless entity.hidden? == before
            entity.delete_attribute(D, 'unit_visibility_hidden_before')
          end
        end
      else
        restore_unit_visibility(model)
      end
      model.active_view.invalidate
    end

    def select_unit(model, id, switch_box: true)
      raise 'Choose an imported unit.' unless id == 'all' || unit_choices(model).any? { |_name,value| value == id }
      (@active_units ||= {})[model.object_id] = id
      if switch_box && id != 'all' && defined?(UnitPerimeterWorkflow::Box) && model.tools.active_tool.is_a?(UnitPerimeterWorkflow::Box)
        tool = model.tools.active_tool
        data = tool.instance_variable_get(:@data)
        level_id = trace_level_id(model.pages.selected_page)
        image = model.entities.grep(Sketchup::Image).find { |item| item.get_attribute(D,'unit_id') == id && item.get_attribute(D,'trace_level_id') == level_id }
        level = TraceSetup.positioned_levels(data).find { |row| row['id'] == level_id }
        raise 'This unit has no drawing on the active floor.' unless image && level
        area = data.dig('drawing_packets','architectural','plan_areas').find { |row| row['id'] == image.get_attribute(D,'plan_area_id') }
        UnitPerimeterWorkflow.open_box(model,data,level.merge('name'=>"#{area['unit_name']} — #{level['name']}"),image)
      end
      apply(model)
      @unit_dialog&.execute_script("document.getElementById('unit').value=#{JSON.generate(id)}")
      id
    end

    def show_units(model = Sketchup.active_model)
      choices = unit_choices(model)
      return if choices.empty? || !trace_scene?(model.pages.selected_page)
      @unit_dialog&.close
      @unit_dialog = UI::HtmlDialog.new(dialog_title:'Trace unit',preferences_key:'SBGTraceUnit',width:290,height:125,resizable:false,style:UI::HtmlDialog::STYLE_UTILITY)
      options = [['All units','all']] + choices
      @unit_dialog.set_html("<html><body style='font:14px Arial;margin:12px'><label>Active unit <select id='unit' style='font:14px Arial;padding:6px' onchange='sketchup.selectUnit(this.value)'></select></label><script>const options=#{JSON.generate(options)};for(const [name,id] of options){const o=document.createElement('option');o.textContent=name;o.value=id;document.getElementById('unit').append(o)}document.getElementById('unit').value=#{JSON.generate(active_unit(model))};</script></body></html>")
      @unit_dialog.add_action_callback('selectUnit') do |_context,id|
        next unless model == Sketchup.active_model
        select_unit(model,id)
      rescue StandardError => error
        UI.messagebox(error.message)
      end
      @unit_dialog.show
    end

    def command
      @command ||= UI::Command.new('Trace Layers') { toggle }.tap do |item|
        item.small_icon = item.large_icon = File.join(__dir__, 'icons', 'trace_layers.svg')
        item.tooltip = 'SBG Trace Layers'
        item.status_bar_text = 'Cycle level visibility in Presentation, or review layers in the active Trace scene'
      end
    end

    def install(toolbar)
      toolbar.add_item(command)
      command
    end

    def unit_command
      @unit_command ||= UI::Command.new('Trace Unit') { show_units }.tap do |item|
        item.small_icon = item.large_icon = File.join(__dir__,'icons','trace_unit.svg')
        item.tooltip = 'SBG Trace Unit'
        item.status_bar_text = 'Choose the visible unit drawing without moving the camera'
        item.set_validation_proc { trace_scene? && !unit_choices(Sketchup.active_model).empty? ? MF_ENABLED : MF_GRAYED }
      end
    end
  end


  if defined?(Sketchup::Overlay)
    class TraceModeLabelOverlay < Sketchup::Overlay
      ID='solidbuildinggroup.sbg.trace_mode_label'
      def initialize
        super(ID,'SBG Active Trace View',description:'Shows the active SBG trace review layer.')
      end
      def draw(view)
        FreeDrawSetup.draw_lower_facade(view) if defined?(FreeDrawSetup)
        label=TraceViewModes.current_view_label(view.model)
        return if label.to_s.empty?
        width=390;height=32;left=[(view.vpwidth-width)/2,8].max;top=12
        points=[
          Geom::Point3d.new(left,top,0),Geom::Point3d.new(left+width,top,0),
          Geom::Point3d.new(left+width,top+height,0),Geom::Point3d.new(left,top+height,0)
        ]
        view.drawing_color=Sketchup::Color.new(250,252,253,230);view.draw2d(GL_QUADS,points)
        view.line_width=1;view.drawing_color=Sketchup::Color.new(20,125,135);view.draw2d(GL_LINE_LOOP,points)
        view.draw_text(Geom::Point3d.new(left+12,top+7,0),label,size:12,bold:true,color:Sketchup::Color.new(20,80,88))
      end
      def getExtents;Sketchup.active_model.bounds;end
    end

    module TraceModeLabelOverlayInstaller
      extend self
      def install(model=Sketchup.active_model)
        return unless model.respond_to?(:overlays)
        overlay=model.overlays.find{|item|item.overlay_id==TraceModeLabelOverlay::ID}
        unless overlay
          overlay=TraceModeLabelOverlay.new
          model.overlays.add(overlay)
        end
        overlay.enabled=true
        if model.pages.any?{|page|!page.get_attribute(TraceViewModes::D,'trace_level_id').to_s.empty?}
          nathers=model.overlays.find{|item|item.overlay_id==TraceViewModes::NATHERS_LABEL_ID}
          nathers.enabled=false if nathers
        end
        overlay
      end
    end
  end
end

SolidBuildingGroupBuild::TraceModeLabelOverlayInstaller.install if defined?(SolidBuildingGroupBuild::TraceModeLabelOverlayInstaller)
require_relative 'trace_display_lifecycle'
