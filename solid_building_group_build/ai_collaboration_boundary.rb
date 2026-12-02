# frozen_string_literal: true
require_relative 'zone_stage' unless defined?(SolidBuildingGroupBuild::ZoneStage)

module SolidBuildingGroupBuild
  module AICollaboration
    # Reuse the proven point/edge measurements, with an independent save path.
    class BoundaryTool < ZoneStage::BoundaryEditTool
      def initialize(model, row)
        group, spec = row
        level = AICollaboration.context(model, spec['level_id'], spec['unit_id'])
        super(level.merge('rl_mm' => level['rl_mm'].to_f + 4), spec['outline_mm'], spec, group)
      end

      def activate
        super
        Sketchup.status_text = 'Collaboration: orange centre moves the whole zone; corners/edges reshape. Right-click to rename. Enter saves; Esc cancels.'
      end

      def workspace?(view)
        active = view.model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true &&
          AICollaboration.visible_rooms(view.model).any? { |g, _| g == @group }
        view.model.select_tool(nil) unless active
        active
      end

      def snapped_point(view, x, y)
        raw = Geom.intersect_line_plane(view.pickray(x, y), [[0, 0, @z.mm], Z_AXIS])
        return nil unless raw
        candidate = snap_to_square(view, raw, x, y) || raw
        @zone_alignment ||= RectanglePlacement.new(@z.mm, reference_points: AICollaboration.visible_rooms(view.model).flat_map do |group, spec|
          group == @group ? [] : spec['outline_mm'].map { |px, py| Geom::Point3d.new(px.mm, py.mm, @z.mm) }
        end) {}
        @zone_alignment.aligned_point(candidate, view)
      end

      def onLButtonDown(flags, x, y, view)
        return unless workspace?(view)
        onMouseMove(flags, x, y, view)
        @press = [x, y]
        centre = view.screen_coords(centre_point)
        if Math.hypot(centre.x-x, centre.y-y) <= 10
          @selected_index = @hover_index = @cursor = @active_anchor_index = nil
          @edge_index = @edge_from = @edge_points = nil
          @alignment_lines = []
          @snap_line = @snap_label = nil
          @move_from = Geom.intersect_line_plane(view.pickray(x,y), [[0,0,@z.mm],Z_AXIS])
          @move_points = @points.map(&:clone)
          return
        end
        if @selected_index
          commit_corner(view)
        elsif @hover_index
          @selected_index = @hover_index
          @cursor = @points[@selected_index].clone
        elsif (edge = nearest_edge(view, x, y))
          @edge_index = edge
          @edge_from = Geom.intersect_line_plane(view.pickray(x, y), [[0, 0, @z.mm], Z_AXIS])
          @edge_points = @points.map(&:clone)
        end
      end

      def onMouseMove(flags, x, y, view)
        return unless workspace?(view)
        if @move_from
          now = Geom.intersect_line_plane(view.pickray(x,y), [[0,0,@z.mm],Z_AXIS])
          @points = @move_points.map { |point| point + (now - @move_from) } if now
          view.invalidate
        elsif @edge_index && @edge_from
          now = Geom.intersect_line_plane(view.pickray(x, y), [[0, 0, @z.mm], Z_AXIS])
          if now
            delta = now - @edge_from
            direction = @edge_points[(@edge_index + 1) % @points.length] - @edge_points[@edge_index]
            normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
            distance = delta.dot(normal)
            delta = Geom::Vector3d.new(normal.x * distance, normal.y * distance, 0)
            @points = @edge_points.map(&:clone)
            [@edge_index, (@edge_index + 1) % @points.length].each { |i| @points[i] = @edge_points[i] + delta }
          end
          view.invalidate
        else
          super
        end
      end

      def onLButtonUp(flags, x, y, view)
        return unless workspace?(view)
        onMouseMove(flags, x, y, view)
        if @move_from
          @move_from = @move_points = nil
        elsif @edge_index
          @edge_index = @edge_from = @edge_points = nil
        elsif @selected_index && @press && Math.hypot(x - @press[0], y - @press[1]) > 3
          commit_corner(view)
        end
        @press = nil
      end

      def commit_corner(view)
        return unless @cursor && @selected_index
        @points[@selected_index] = @cursor.clone
        @selected_index = @hover_index = @cursor = @active_anchor_index = nil
        @alignment_lines = []
        view.invalidate
      end

      def apply(view)
        return unless workspace?(view)
        polygon = FloorOutline.validate(@points.map { |p| [p.x.to_mm, p.y.to_mm] })
        current = AICollaboration.visible_rooms(view.model).find { |group,_| group == @group }.last
        AICollaboration.put_item(view.model, name: current['name'], outline_mm: polygon,
          existing: @group, item_type: current.fetch('item_type', 'Room'))
        view.model.select_tool(LayoutTool.new)
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end

      def draw(view)
        return unless view.model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true
        points = @points.dup
        points[@selected_index] = @cursor if @selected_index && @cursor
        view.drawing_color = '#1684a6'
        view.line_width = 3
        view.draw(GL_LINE_LOOP, points)
        points.each { |p| draw_square_marker(view, p, 9, '#00a8c6') }
        points.each_with_index { |p, i| draw_square_marker(view, Geom.linear_combination(0.5, p, 0.5, points[(i + 1) % points.length]), 6, '#35c96f') }
        draw_square_marker(view, centre_point, 14, '#ed8b23')
        @zone_alignment&.draw_alignment(view, @cursor) if @cursor
      end

      def centre_point
        polygon = @points.map { |p| [p.x.to_mm,p.y.to_mm] }
        centre = ZoneStage.polygon_centroid(polygon)
        return Geom::Point3d.new(centre[0].mm,centre[1].mm,@z.mm) if FloorOutline.contains?(polygon,centre)
        triangle = FloorOutline.triangles(FloorOutline.validate(polygon)).max_by { |part| FloorOutline.area(part).abs }
        Geom::Point3d.new((triangle.sum(&:first)/3.0).mm,(triangle.sum(&:last)/3.0).mm,@z.mm)
      rescue ArgumentError
        Geom::Point3d.new(@points.sum(&:x)/@points.length,@points.sum(&:y)/@points.length,@z.mm)
      end

      def getMenu(menu, *)
        menu.add_item('Rename zone') { rename_zone(Sketchup.active_model.active_view) }
      end

      def rename_zone(view)
        row = AICollaboration.visible_rooms(view.model).find { |group,_| group == @group }
        name = LayoutTool.new.rename(view,row) if row
        @spec = @spec.merge('name'=>name) if name
      end

      def onLButtonDoubleClick(flags,x,y,view)
        return unless workspace?(view)
        centre = view.screen_coords(centre_point)
        point = Geom.intersect_line_plane(view.pickray(x,y),[[0,0,@z.mm],Z_AXIS])
        inside = point && FloorOutline.contains?(@points.map { |p| [p.x.to_mm,p.y.to_mm] },[point.x.to_mm,point.y.to_mm])
        if Math.hypot(centre.x-x,centre.y-y) <= 10 ||
            (inside && !@selected_index && !nearest_edge(view,x,y) && !nearest_vertex(view,x,y))
          @move_from = @move_points = nil
          rename_zone(view)
        else
          super
        end
      end

      def onCancel(_reason, view)
        view.model.select_tool(LayoutTool.new)
        view.invalidate
      end
    end
  end
end
