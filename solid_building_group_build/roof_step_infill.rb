require_relative 'roof_step_profile'
require_relative 'skillion_wall_infills'

module SolidBuildingGroupBuild
  module RoofStepInfill
    class Tool
      def initialize(lower = nil)
        @model = Sketchup.active_model
        @highlight = ToolPalette::Picker.new('')
        @picked = []
        @ends = []
        set_lower(lower) if lower
      end

      def set_lower(lower)
        @lower = lower
        @parameters = SkillionWallInfills.roof_data(lower)
        state = SkillionRoofActions.layout(@parameters)
        outline = state.fetch(:outline)
        area = outline.each_with_index.sum do |(x, y), i|
          next_x, next_y = outline[(i + 1) % outline.length]
          x * next_y - y * next_x
        end
        raise 'The lower roof footprint has no usable exterior direction.' if area.abs < 0.01
        @external_side = area.positive? ? 'Left' : 'Right'
        @edges = state.fetch(:abutments).map do |i|
          [i, *[state[:outline][i], state[:outline][(i + 1) % state[:outline].length]].map do |x, y|
            lower.transformation * Geom::Point3d.new(x.mm, y.mm, 0)
          end]
        end
        raise 'Mark the lower roof wall abutment first.' if @edges.empty?
      end

      def activate
        Sketchup.status_text = @lower ? 'Select the upper skillion roof.' : 'Select the lower skillion with the marked wall abutment.'
      end

      def onLButtonDown(_flags, x, y, view)
        pick = view.pick_helper
        pick.do_pick(x, y)
        groups = (0...pick.count).flat_map { |i| pick.path_at(i) || [] }.grep(Sketchup::Group).uniq
        if !@lower
          roof = groups.find { |g| g.get_attribute(SkillionWallInfills::D, 'kind') == 'skillion_roof' }
          return unless roof
          begin
            set_lower(roof)
          rescue StandardError
            @lower = nil
            raise
          end
          @model.selection.clear
          @picked << roof
          Sketchup.status_text = 'Lower roof selected. Click the upper skillion.'
        elsif !@upper
          roof = groups.find { |g| g != @lower && g.get_attribute(SkillionWallInfills::D, 'kind') == 'skillion_roof' }
          return unless roof
          @upper_parameters = SkillionWallInfills.roof_data(roof)
          @upper = roof
          @picked << roof
          Sketchup.status_text = 'Upper roof selected. Click the first wall face facing into the gap.'
        elsif !@preview
          input = view.inputpoint(x, y)
          return unless input.valid?
          point = input.position
          wall = groups.find { |g| g.get_attribute(SkillionWallInfills::D, 'kind') == 'wall' }
          return unless wall
          end_pick = wall_height_reference(wall, point)
          @edge ||= @edges.min_by { |_, a, b| WallJunctions.point_segment_distance_mm(point, a, b) }
          _, a, b = @edge
          direction = (b - a).normalize
          station = (point - a).dot(direction).to_mm
          ends = (@ends + [end_pick.merge(station: station)]).sort_by { |item| item.fetch(:station) }
          if ends.length == 2
            prepare_preview(ends)
            Sketchup.status_text = 'Both walls selected. Press Enter to build the flat infill. Escape cancels.'
          else
            Sketchup.status_text = 'First wall selected. Click the wall at the other end.'
          end
          @ends = ends
          @picked << wall
        end
        view.invalidate
      rescue StandardError => error
        Sketchup.status_text = error.message
      end

      def wall_height_reference(wall, point)
        points = Generators.wall_points(wall)
        index = (0...points.length-1).min_by { |i| WallJunctions.point_segment_distance_mm(point, points[i], points[i+1]) }
        raise 'The selected wall has no usable segment.' unless index
        a = points.fetch(index)
        values = SegmentWalls.parameters(wall, index)
        raise 'The end wall needs a flat frame height for this trial.' unless values.fetch('top_profile', 'standard') == 'standard'
        base = a.z
        unless wall.get_attribute(SkillionWallInfills::D, 'roof_infill_json')
          base += values.fetch('wall_height_mm').to_f.mm
        end
        {wall: wall, base: base, segment: index, point: point}
      end

      def prepare_preview(ends)
        _, a, b = @edge
        direction = (b - a).normalize
        outside = Geom::Vector3d.new(-direction.y, direction.x, 0)
        outside.reverse! if @external_side == 'Right'
        host_values = SegmentWalls.parameters(ends.first.fetch(:wall), ends.first.fetch(:segment))
        existing = existing_infill
        values = existing ? SegmentWalls.parameters(existing, 0) : host_values
        raise 'Select exterior end walls for the infill.' unless values['classification'] == 'external'
        thickness = values.fetch('overall_thickness_mm').to_f.mm
        raise 'The end wall has no usable thickness.' unless thickness.positive?
        # The back of the façade sits on the traced wall line.
        facade_depth = Float(values.fetch('external_finish_mm', 0))
        raise 'The façade thickness must be finite and non-negative.' unless facade_depth.finite? && facade_depth >= 0
        origin = a.offset(outside, facade_depth.mm)
        outer, inner = ends.map do |entry|
          join_end(entry, origin, direction, outside, thickness)
        end.transpose
        length = a.distance(b).to_mm
        unless outer.all? { |point| (point-a).dot(direction).to_mm.between?(-1.0, length+1.0) }
          raise 'The selected wall ends fall outside the marked abutment.'
        end
        centre = outer.zip(inner).map do |outside_corner, inside_corner|
          Geom.linear_combination(0.5, outside_corner, 0.5, inside_corner)
        end
        base = ends.map { |entry| entry.fetch(:base) }.min
        @base = base
        @axis = centre.map { |point| Geom::Point3d.new(point.x, point.y, base) }
        @footprint = [outer.first, outer.last, inner.last, inner.first]
        raise 'The two wall connections cross.' unless [outer, inner].all? { |first, last| (last-first).dot(direction).to_mm > 0.1 }

        bottom = ->(point) { lower_z(point) }
        top = ->(point) { SkillionWallInfills.underside(@upper, @upper_parameters, point).z }
        raise 'The upper roof does not clear the lower roof across this wall.' unless @footprint.all? { |point| top.call(point) > bottom.call(point) }
        @preview = outer.map { |point| Geom::Point3d.new(point.x, point.y, bottom.call(point)) } +
                   outer.reverse.map { |point| Geom::Point3d.new(point.x, point.y, top.call(point)) }
      end

      def existing_infill
        key = [@lower.persistent_id, @upper.persistent_id, @edge.first].join(':')
        groups = @model.entities.grep(Sketchup::Group)
        raise 'This roof-step infill was split. Edit its pieces separately.' if groups.any? { |group| group.get_attribute(SkillionWallInfills::D, 'roof_step_split_parent_key') == key }
        groups.find { |group| group.get_attribute(SkillionWallInfills::D, 'roof_step_key') == key }
      end

      def join_end(entry, origin, direction, outside, thickness)
        wall, segment, point = entry.values_at(:wall, :segment, :point)
        host_outer = SegmentWalls.path(wall, :outer)[segment, 2]
        host_inner = SegmentWalls.path(wall, :inner)[segment, 2]
        host_direction = host_outer.last - host_outer.first
        inside_origin = origin.offset(outside, -thickness)
        along = WallJunctions.segment_parameter(point, *host_outer)
        raise 'The selected wall face has no usable length.' unless along
        near_corner = [along.abs, (1-along).abs].min * host_direction.length <= thickness
        receiving_face = [host_outer, host_inner].min_by { |face| WallJunctions.point_segment_distance_mm(point, *face) }
        first, last = near_corner ? [host_outer, host_inner] : [receiving_face, receiving_face]
        corners = [[origin, first], [inside_origin, last]].map do |rail, face|
          WallJunctions.intersection_xy(rail, direction, face.first, face.last - face.first, origin.z)
        end
        raise 'The selected wall does not cross this abutment.' if corners.any?(&:nil?)
        raise 'The wall connection is too far from the picked face.' if corners.any? { |corner| WallJunctions.xy_distance_mm(point, corner) > WallJunctions::MAX_MITRE_MM }
        corners
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && @preview
        wall, segment = @ends.first.values_at(:wall, :segment)
        base = @base
        start, finish = @axis
        d = SkillionWallInfills::D
        existing = existing_infill
        values = existing ? SegmentWalls.parameters(existing, 0) : SegmentWalls.parameters(wall, segment)
        raise 'Select a framed end wall.' unless values['stud_depth_mm'].to_f.positive?
        tr = Generators.wall_transform_from_world_points([start, finish])
        key = [@lower.persistent_id, @upper.persistent_id, @edge.first].join(':')
        plane = lambda do |&height|
          c = height.call(tr.origin).to_mm
          [c, (height.call(tr * Geom::Point3d.new(1000.mm, 0, 0)).to_mm - c) / 1000,
              (height.call(tr * Geom::Point3d.new(0, 1000.mm, 0)).to_mm - c) / 1000]
        end
        top = ->(p) { SkillionWallInfills.underside(@upper, @upper_parameters, p).z - base }
        heights = [top.call(start).to_mm, top.call(finish).to_mm]
        raise 'The frame base must be below the upper roof across the infill.' unless @footprint.all? { |point| top.call(point).to_mm > 0.1 }
        spec = {'heights_mm'=>heights, 'plane_mm'=>plane.call(&top),
                'finish_base_plane_mm'=>plane.call { |p| lower_z(p) - base },
                'footprint_mm'=>@footprint.map { |point| (tr.inverse * Geom::Point3d.new(point.x, point.y, base)).to_a.map(&:to_mm) },
                'original_thickness_mm'=>values.fetch('overall_thickness_mm').to_f,
                'original_facade_depth_mm'=>values.fetch('external_finish_mm', 0).to_f,
                'parent_pid'=>wall.persistent_id, 'roof_pid'=>@upper.persistent_id}
        @model.start_operation('Build Flat Roof Step Infill', true)
        begin
          group = existing || @model.entities.add_group
          group.name = 'Flat roof step infill'
          group.transformation = tr
          {'kind'=>'wall', 'profile'=>values['profile_name'], 'external_side'=>@external_side,
           'centreline_mm'=>[[0,0,0],[start.distance(finish).to_mm,0,0]].to_json,
           'container_transform_json'=>tr.to_a.to_json, 'openings_json'=>'[]',
           'wall_parameters_json'=>values.merge('wall_height_mm'=>heights.max,'top_profile'=>'standard','floor_base_offset_mm'=>0).to_json,
           'roof_infill_json'=>spec.to_json, 'roof_step_key'=>key,
           'roof_step_lower_pid'=>@lower.persistent_id, 'roof_infill_roof_pid'=>@upper.persistent_id}.each { |k,v| group.set_attribute(d,k,v) }
          BuildingContext.stamp(group, BuildingContext.inherited(@model, wall))
          SkillionWallInfills.build(@model, group)
          raise 'The infill produced no solid wall height.' unless (group.bounds.max.z - group.bounds.min.z).to_mm > 0.1
          trim_picked_returns(d)
          @model.commit_operation
        rescue StandardError
          @model.abort_operation
          raise
        end
        @model.select_tool(nil)
        view.invalidate
        true
      rescue StandardError => error
        UI.messagebox(error.message)
        true
      end

      def trim_picked_returns(dictionary)
        lower_pid = @lower.persistent_id
        edge_index = @edge.first
        @ends.map { |entry| entry.fetch(:wall) }.uniq.each do |wall|
          raw = wall.get_attribute(dictionary, 'roof_infill_json')
          next unless raw && !wall.get_attribute(dictionary, 'roof_step_key')
          spec = JSON.parse(raw)
          next unless spec['roof_pid'] == @upper.persistent_id && spec['footprint_mm']
          if spec['trim_lower_roof_pid'] && [spec['trim_lower_roof_pid'], spec['trim_source_edge']] != [lower_pid, edge_index]
            raise 'A picked return already belongs to a different roof abutment.'
          end
          updated = spec.merge('trim_lower_roof_pid' => lower_pid, 'trim_source_edge' => edge_index)
          distance = SkillionWallInfills.return_trim(@model, wall, updated).fetch(:distance)
          sides = spec['footprint_mm'].map { |x, y, _| distance.call([x.mm, y.mm]) }
          next unless sides.min < -0.01 && sides.max > 0.01
          raise 'Unlock the picked wall return before adding the infill.' if wall.locked?

          wall.set_attribute(dictionary, 'roof_infill_json', updated.to_json)
          SkillionWallInfills.build(@model, wall)
        end
      end

      def lower_z(world)
        p = @parameters
        local = world.transform(@lower.transformation.inverse)
        axis = p.fetch('slope_axis')
        slope = Math.tan(p.fetch('pitch').to_f * Math::PI / 180) * p.fetch('slope_sign')
        local.z = (p.fetch('roof_reference_z_mm') + slope * (local[axis].to_mm - p.fetch('roof_reference_coordinate_mm'))).mm
        (@lower.transformation * local).z
      end

      def draw(view)
        @picked.uniq.each { |object| @highlight.draw_actual_geometry(view, object) if object.valid? }
        return unless @preview
        view.drawing_color = Sketchup::Color.new(255, 130, 0, 150)
        view.draw(GL_POLYGON, @preview)
        view.drawing_color = 'orange'
        view.line_width = 3
        view.draw(GL_LINE_LOOP, @preview)
      end

      def onCancel(_reason, view)
        @model.select_tool(nil)
        view.invalidate
      end
    end
  end
end
