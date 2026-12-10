# frozen_string_literal: true

module SolidBuildingGroupBuild
  module SteppedAbutmentSurface
    def self.boundary(perimeter, cuts)
      points = FloorOutline.validate(perimeter)
      remaining = FloorOutline.subtract(FloorOutline.triangles(points), cuts.map { |box| FloorOutline.rect(box) })
      loops = FloorOutline.union_loops(remaining)
      raise 'Expected one connected roof after trimming' unless loops.one?
      FloorOutline.validate(loops.first)
    end

    def self.calculate(perimeter:, layout_perimeter:, layout_abutments:, cuts:, pitch:, bearing:)
      footprint = FloorOutline.validate(perimeter)
      layout = layout_perimeter.map { |x, y| Geom::Point3d.new(x.mm, y.mm, bearing.mm) }
      CompoundRoof.validate_points!(layout)
      projection = layout_perimeter
      tangent = Math.tan(pitch.degrees)
      target = FloorOutline.subtract(FloorOutline.triangles(footprint), cuts.map { |box| FloorOutline.rect(box) })
      cells = CompoundRoof.precise_partition_cells(layout)
      trimmed = FloorOutline.clip(cells, target)
      expected = target.sum { |loop| FloorOutline.area(loop) }
      actual = trimmed.sum { |loop| FloorOutline.area(loop) }
      raise 'The straight abutment layout does not cover the trimmed footprint' if (actual - expected).abs > 1.0

      heights = {}
      trimmed.map do |loop|
        loop.map do |x, y|
          z = heights[[x, y]] ||= bearing + tangent * CompoundRoof.roof_height_mm(x, y, layout, layout_abutments, projection: projection)
          [x, y, z]
        end
      end
    end

    # Section planes stay independent at a return. The resulting vertical
    # closure is a separate flashing surface, outside the roof-sheet area.
    def self.split_sections(cells, axis:, coordinate:, main_direction:, main_height:, balcony_height:)
      raise ArgumentError, 'Invalid roof return axis' unless [0, 1].include?(axis)
      raise ArgumentError, 'Invalid main roof direction' unless [-1, 1].include?(main_direction)

      coordinate = Float(coordinate)
      line = axis.zero? ? [[coordinate, 1.0], [coordinate, 0.0]] : [[0.0, coordinate], [1.0, coordinate]]
      breaks = []
      sheets = [main_height, balcony_height].each_with_index.flat_map do |height, index|
        positive = index.zero? ? main_direction.positive? : main_direction.negative?
        cells.filter_map do |cell|
          piece = FloorOutline.half(cell, *line, positive)
          next if piece.empty?

          on_join = piece.select { |point| (point[axis] - coordinate).abs <= FloorOutline::EPS }
          if on_join.length >= 2
            low, high = on_join.map { |point| point[1 - axis] }.minmax
            breaks << [low, high, index] if high - low > FloorOutline::EPS
          end
          piece.map { |x, y| [x, y, height.call(x, y)] }
        end
      end
      positions = breaks.flat_map { |low, high, _| [low, high] }.sort
      positions = positions.each_with_object([]) do |value, unique|
        unique << value if unique.empty? || value - unique.last > FloorOutline::EPS
      end
      flashing = positions.each_cons(2).flat_map do |from, to|
        middle = (from + to) / 2.0
        sides = breaks.filter_map { |low, high, side| side if low < middle && middle < high }.uniq
        next [] unless sides.length == 2

        ends = [from, to].map { |offset| axis.zero? ? [coordinate, offset] : [offset, coordinate] }
        pairs = ends.map { |x, y| [main_height.call(x, y), balcony_height.call(x, y)] }
        # A tapered closure can end exactly on the other sheet within rounding.
        pairs.each { |pair| pair[1] = pair[0] if (pair[0] - pair[1]).abs <= FloorOutline::EPS }
        differences = pairs.map { |main, balcony| main - balcony }
        next [] if differences.all? { |difference| difference.abs <= FloorOutline::EPS }
        if differences[0] * differences[1] < 0
          ratio = differences[0] / (differences[0] - differences[1])
          mid = ends[0].zip(ends[1]).map { |a, b| a + (b - a) * ratio }
          z = pairs[0][0] + (pairs[1][0] - pairs[0][0]) * ratio
          [[[*ends[0], pairs[0][0]], [*mid, z], [*ends[0], pairs[0][1]]],
           [[*mid, z], [*ends[1], pairs[1][0]], [*ends[1], pairs[1][1]]]]
        else
          [[[*ends[0], pairs[0][0]], [*ends[1], pairs[1][0]],
            [*ends[1], pairs[1][1]], [*ends[0], pairs[0][1]]].uniq]
        end
      end
      {sheets: sheets, flashing: flashing}
    end
  end
end
