module SolidBuildingGroupBuild
  module SkillionReturnTrim
    module_function

    # Split a wall footprint at the marked abutment. The signed distance
    # must be positive on the side covered by the lower roof.
    def split(footprint, &signed_distance)
      [1, -1].map do |side|
        clipped = []
        footprint.each_with_index do |point, index|
          following = footprint[(index + 1) % footprint.length]
          a = side * signed_distance.call(point)
          b = side * signed_distance.call(following)
          clipped << point if a >= 0
          next unless (a < 0 && b > 0) || (a > 0 && b < 0)
          t = a.to_f / (a - b)
          clipped << point.zip(following).map { |x, y| x + (y - x) * t }
        end
        clipped.length >= 3 ? clipped : []
      end
    end
  end
end
