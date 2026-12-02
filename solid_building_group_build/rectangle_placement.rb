# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Shared input stage only; existing tools retain construction and confirmation.
  class RectanglePlacement
    def initialize(z, reference_points: [], snap: nil, &complete)
      @z = z
      @snap = snap
      @complete = complete
      @reference_points = reference_points.map { |p| Geom::Point3d.new(p.x, p.y, z) }
      @guides = []
    end

    def point(view, x, y)
      Geom.intersect_line_plane(view.pickray(x, y), [Geom::Point3d.new(0, 0, @z), Z_AXIS])
    end

    def onMouseMove(_flags, x, y, view)
      raw = @snap ? @snap.call(view, x, y) : point(view, x, y)
      @cursor = aligned_point(raw, view, lock_axes: @snap && @snap.call(:locked_axes))
      view.tooltip = @guides.empty? ? '' : 'Aligned with existing zone corner' unless @reference_points.empty?
      view.invalidate
    end

    def aligned_point(raw, view, lock_axes: [])
      @guides = []
      return raw unless raw

      result = raw.clone
      %i[x y].each do |axis|
        match = @reference_points.filter_map do |reference|
          next if Array(lock_axes).include?(axis) && (raw.public_send(axis) - reference.public_send(axis)).abs > 0.001.mm
          projected = raw.clone
          projected.public_send("#{axis}=", reference.public_send(axis))
          distance = view.screen_coords(projected).distance(view.screen_coords(raw))
          [distance, reference.distance(raw), reference] if distance <= 10.0
        end.min_by { |distance, nearest, _reference| [distance, nearest] }
        next unless match

        result.public_send("#{axis}=", match[2].public_send(axis))
        @guides << [match[2], axis]
      end
      @guides.map! { |reference, _axis| [reference, result] }
      result
    end

    def onLButtonDown(flags, x, y, view)
      onMouseMove(flags, x, y, view)
      return unless @cursor
      if @anchor
        finish(view)
      else
        @anchor = @cursor.clone
        @down = [x, y]
      end
    end

    def onLButtonUp(flags, x, y, view)
      return unless @anchor && @down
      onMouseMove(flags, x, y, view)
      finish(view) if Math.hypot(x - @down[0], y - @down[1]) >= 5
    end

    def corners
      return [] unless @anchor && @cursor
      min_x, max_x = [@anchor.x, @cursor.x].minmax
      min_y, max_y = [@anchor.y, @cursor.y].minmax
      return [] if max_x - min_x < 10.mm || max_y - min_y < 10.mm
      [[min_x, min_y], [max_x, min_y], [max_x, max_y], [min_x, max_y]].map do |x, y|
        Geom::Point3d.new(x, y, @z)
      end
    end

    def finish(view)
      points = corners
      return if points.empty?
      callback = @complete
      reset
      callback.call(points)
      view.invalidate
    end

    def draw(view)
      points = corners
      view.drawing_color = '#00aeca'
      view.line_width = 2
      view.draw(GL_LINE_LOOP, points) unless points.empty?
      draw_alignment(view, @cursor)
      view.draw_text([20, 55], 'Place rectangle: click and drag opposite corners. Then adjust the boundary. Esc resets.')
    end

    def draw_alignment(view, cursor)
      unless @guides.empty?
        view.drawing_color = '#00aeca'
        view.line_width = 2
        view.line_stipple = '.'
        @guides.each { |line| view.draw(GL_LINES, line) }
        view.line_stipple = ''
        view.draw_points([cursor], 8, 2, '#00aeca') if cursor
        view.draw_text([20, 96], 'Aligned with existing zone corner')
      end
    end

    def started?; !!@anchor; end

    def reset
      @anchor = @cursor = @down = nil
      @guides = []
    end
  end
end
