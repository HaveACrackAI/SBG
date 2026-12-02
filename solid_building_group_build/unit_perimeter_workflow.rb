# frozen_string_literal: true
require 'json'
require_relative 'floor_outline'

module SolidBuildingGroupBuild
  # Reuse the normal external-envelope generator after the last unit trace.
  module UnitPerimeterWorkflow
    extend self
    D = 'solid_building_group_build'
    KEY = 'unit_trace_perimeters_json'

    def generate_saved(model, data)
      areas = Array(data.dig('drawing_packets', 'architectural', 'plan_areas'))
      rows = JSON.parse(model.get_attribute(D, KEY, '[]'))
      raise 'Complete every unit and floor perimeter first.' unless areas.length == rows.length && !rows.empty?
      levels = TraceSetup.positioned_levels(data)
      prepared = rows.map do |row|
        area = areas.find { |item| item['id'] == row['plan_area_id'] }
        raise 'Finish calculated site placement before generation.' unless row['placement_state'] == 'registered' && area && area['alignment_state'] == 'confirmed'
        raise 'The unit opening positions have not been read yet.' unless area.dig('plan_evidence', 'coordinate_system') == 'unit_underlay_local_mm'
        existing = model.entities.grep(Sketchup::Group).any? { |g| g.get_attribute(D,'external_envelope_unit_id') == row['unit_id'] && g.get_attribute(D,'external_envelope_level_id') == row['level_id'] }
        raise 'This unit floor already has generated walls. Use the existing Edit tool.' if existing
        image = model.entities.grep(Sketchup::Image).find { |i| i.get_attribute(D,'plan_area_id') == area['id'] }
        raise 'The matching unit drawing is missing.' unless image
        frame = Geom::Transformation.axes(image.transformation.origin, image.transformation.xaxis, image.transformation.yaxis, image.transformation.zaxis)
        evidence = JSON.parse(JSON.generate(area['plan_evidence']))
        %w[opening_callouts door_callouts].each do |key|
          Array(evidence[key]).each do |callout|
            x,y = callout.fetch('anchor_mm')
            point = Geom::Point3d.new(x.mm,y.mm,0).transform(frame)
            callout['anchor_mm'] = [point.x.to_mm,point.y.to_mm]
          end
        end
        level = levels.find { |l| l['id'] == row['level_id'] }
        level = BuildingContext.level(model,level,row['unit_id']) if defined?(BuildingContext)
        [row, level.merge('name'=>"#{area['unit_name']} — #{level['name']}", 'plan_evidence'=>evidence)]
      end
      tool = ExternalEnvelopeTool.allocate
      tool.instance_variable_set(:@model, model)
      tool.instance_variable_set(:@data, data)
      model.start_operation('SBG unit external walls and openings', true)
      begin
        results = prepared.map do |row,level|
          points = row['outline_mm'].map { |x,y| Geom::Point3d.new(x.mm,y.mm,row['rl_mm'].mm) }
          wall, inserted, skipped = tool.send(:build_level, level, points)
          wall.set_attribute(D,'external_envelope_unit_id',row['unit_id'])
          wall.set_attribute(D,'unit_id',row['unit_id'])
          wall.set_attribute(D,'level_id',row['level_id'])
          model.entities.grep(Sketchup::Group).each do |object|
            next unless object.get_attribute(D,'host_wall_pid') == wall.persistent_id || object.get_attribute(D,'host_wall_id') == wall.entityID
            object.set_attribute(D,'unit_id',row['unit_id'])
            object.set_attribute(D,'level_id',row['level_id'])
          end
          [wall,inserted,skipped]
        end
        model.set_attribute(D,'job_info_json',JSON.generate(data))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      model.select_tool(nil)
      page = TraceSetup.find_page(model) { |p| p.get_attribute(D,'project_model_view') == true }
      page ||= model.pages.add('Presentation')
      page.set_attribute(D,'project_model_view',true)
      page.set_attribute(D,'scene_key','complete')
      if page
        model.pages.selected_page = page
        TraceSetup.apply_presentation_scene(model,page,true)
      end
      terrain = model.entities.grep(Sketchup::Group).find { |group| group.get_attribute(D,'site_role') == 'terrain' }
      SceneTool.camera(model, results.map(&:first) + [terrain].compact, [1, -1, 0.55], true)
      TraceSetup.apply_presentation_scene(model,page,true)
      results
    end

    def record(rows, unit_id, level_id, outline, rl_mm, source_area_id)
      points = FloorOutline.validate(outline)
      height = Float(rl_mm)
      raise ArgumentError, 'The floor height must be finite.' unless height.finite?
      raise ArgumentError, 'Confirm both unit and floor.' if unit_id.to_s.empty? || level_id.to_s.empty?
      # Keep the original record intact: editing an existing perimeter is an
      # explicit action, not an accidental second trace on the same floor.
      if rows.any? { |row| row['unit_id'] == unit_id && row['level_id'] == level_id }
        raise ArgumentError, 'This unit and floor already has a saved perimeter. It has been preserved; choose another unit or floor.'
      end
      rows + [{'unit_id' => unit_id, 'level_id' => level_id,
               'outline_mm' => points, 'rl_mm' => height,
               'plan_area_id' => source_area_id, 'placement_state' => 'pending'}]
    end

    def confirm(model, data, outline, level_id)
      areas = Array(data.dig('drawing_packets', 'architectural', 'plan_areas'))
      levels = TraceSetup.positioned_levels(data)
      units = areas.map { |area| [area['unit_name'], area['unit_id']] }.uniq
      raise ArgumentError, 'Review the imported unit and floor assignments first.' if units.empty? || levels.empty?
      floor = levels.find { |level| level['id'] == level_id } || levels.first
      images = model.entities.grep(Sketchup::Image).select do |image|
        image.get_attribute(D, 'trace_level_id') == level_id && outline.all? do |x, y|
          bounds = image.bounds
          x.between?(bounds.min.x.to_mm, bounds.max.x.to_mm) && y.between?(bounds.min.y.to_mm, bounds.max.y.to_mm)
        end
      end
      detected_ids = images.map { |image| image.get_attribute(D, 'unit_id') }.uniq
      detected = units.find { |_name, id| detected_ids.length == 1 && id == detected_ids.first }
      choices = ['Choose unit'] + units.map(&:first)
      answer = UI.inputbox(['Unit', 'Floor'], [detected ? detected.first : 'Choose unit', floor['name']],
                           [choices.join('|'), levels.map { |level| level['name'] }.join('|')],
                           'Confirm traced perimeter')
      return false unless answer
      unit = units.find { |name, _id| name == answer[0] }
      floor = levels.find { |level| level['name'] == answer[1] }
      raise ArgumentError, 'Choose an imported unit and a reviewed floor.' unless unit && floor
      raise ArgumentError, 'Open the other floor Trace view before tracing that floor.' unless floor['id'] == level_id
      source = areas.find { |area| area['unit_id'] == unit.last && area['level_id'] == floor['id'] }
      raise ArgumentError, 'No imported plan area matches that unit and floor.' unless source
      rows = JSON.parse(model.get_attribute(D, KEY, '[]'))
      updated = record(rows, unit.last, floor['id'], outline, floor['rl_mm'], source['id'])
      updated.last['placement_state'] = 'registered' if source['alignment_state'] == 'confirmed'
      model.start_operation('SBG store unit perimeter', true)
      begin
        group = model.entities.add_group
        group.name = "#{unit.first} — #{floor['name']} traced perimeter"
        saved = updated.last
        vertices = saved['outline_mm'].map { |x, y| Geom::Point3d.new(x.mm, y.mm, saved['rl_mm'].mm) }
        group.entities.add_edges(vertices + [vertices.first])
        group.layer = model.layers[TraceSetup.trace_tag_name(floor)]
        group.set_attribute(D, 'kind', 'unit_trace_perimeter')
        group.set_attribute(D, 'unit_id', unit.last)
        group.set_attribute(D, 'level_id', floor['id'])
        group.set_attribute(D, 'outline_json', JSON.generate(saved))
        model.set_attribute(D, KEY, JSON.generate(updated))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      Sketchup.status_text = "#{unit.first} — #{floor['name']} perimeter saved."
      true
    end

    class PickPlan
      def initialize(model, data, level)
        @model, @data, @level = model, data, level
      end
      def activate
        Sketchup.status_text = 'Click the unit plan to open its editable perimeter box. Use the usual corners and double-click controls, then Enter.'
      end
      def onLButtonDown(_flags, x, y, view)
        picker = view.pick_helper
        picker.do_pick(x, y)
        image = picker.all_picked.find { |entity| entity.is_a?(Sketchup::Image) && entity.get_attribute(D, 'trace_level_id') == @level['id'] }
        return UI.beep unless image
        UnitPerimeterWorkflow.open_box(@model, @data, @level, image)
      end
    end

    def open_box(model, data, level, image)
      unless const_defined?(:Box, false)
        const_set(:Box, Class.new(ExternalEnvelopeTool) do
          def initialize(model, data, level, image)
            @unit_image = image
            super(model, data, level, 0, 1)
            key = [image.get_attribute(D, 'unit_id'), level['id']].join(':')
            draft = ExternalEnvelopeTool.draft_for(key)
            @points = draft.map(&:clone) if draft && draft.length >= 3
            saved = image.get_attribute(D, 'unit_initial_box_json')
            @points = JSON.parse(saved).map { |x,y| Geom::Point3d.new(x.mm,y.mm,@z) } if @points.empty? && saved
          end
          def initial_points(_level)
            saved = @unit_image.get_attribute(D, 'unit_initial_box_json')
            if saved
              return JSON.parse(saved).map { |x,y| Geom::Point3d.new(x.mm,y.mm,@z) }
            end
            bounds = @unit_image.bounds
            x0, x1 = bounds.min.x, bounds.max.x
            y0, y1 = bounds.min.y, bounds.max.y
            dx, dy = (x1-x0)*0.1, (y1-y0)*0.1
            [[x0+dx,y0+dy],[x1-dx,y0+dy],[x1-dx,y1-dy],[x0+dx,y1-dy]].map { |x,y| Geom::Point3d.new(x,y,@z) }
          end
          def deactivate(view)
            key = [@unit_image.get_attribute(D, 'unit_id'), @level['id']].join(':')
            ExternalEnvelopeTool.store_draft(key, @points)
            view.invalidate
          end
          def apply(view)
            outline = @points.map { |point| [point.x.to_mm, point.y.to_mm] }
            if UnitPerimeterWorkflow.confirm(@model, @data, outline, @level['id'])
              UnitPerimeterWorkflow.advance(@model, @data)
            end
            view.invalidate
          rescue StandardError => error
            UI.messagebox(error.message)
          end
        end)
      end
      model.select_tool(Box.new(model, data, level, image))
      TraceSetup.restore_top_down_camera(model, model.pages.selected_page)
      UI.start_timer(0.6, false) do
        page = model.pages.selected_page
        TraceSetup.restore_top_down_camera(model, page) if page && !page.get_attribute(D, 'trace_level_id').to_s.empty?
      end
      TraceViewModes.select_unit(model, image.get_attribute(D,'unit_id'), switch_box: false) if defined?(TraceViewModes)
    end

    def next_area(areas, rows, current_floor)
      remaining = areas.reject { |area| rows.any? { |row| row['unit_id'] == area['unit_id'] && row['level_id'] == area['level_id'] } }
      remaining.find { |area| area['level_id'] == current_floor } || remaining.first
    end

    def advance(model, data)
      rows = JSON.parse(model.get_attribute(D, KEY, '[]'))
      current = model.pages.selected_page&.get_attribute(D, 'trace_level_id')
      area = next_area(Array(data.dig('drawing_packets', 'architectural', 'plan_areas')), rows, current)
      unless area
        model.select_tool(nil)
        generate_saved(model, data)
        return
      end
      level = TraceSetup.positioned_levels(data).find { |row| row['id'] == area['level_id'] }
      page = TraceSetup.find_page(model) { |candidate| candidate.get_attribute(D, 'trace_level_id') == area['level_id'] }
      image = model.entities.grep(Sketchup::Image).find { |item| item.get_attribute(D, 'plan_area_id') == area['id'] }
      raise 'The next unit plan is unavailable. Your saved perimeters are preserved.' unless level && page && image
      model.pages.selected_page = page unless model.pages.selected_page == page
      TraceSetup.apply_trace_scene(model, page)
      TraceSetup.fit_unit_trace_camera(model, page, [image])
      open_box(model, data, level.merge('name' => "#{area['unit_name']} — #{level['name']}"), image)
    end

    def start(model, data)
      page = model.pages.selected_page
      level_id = page&.get_attribute(D, 'trace_level_id').to_s
      level = TraceSetup.positioned_levels(data).find { |row| row['id'] == level_id }
      raise ArgumentError, 'Open a reviewed floor Trace view first.' unless level
      advance(model, data)
    end
  end
end
