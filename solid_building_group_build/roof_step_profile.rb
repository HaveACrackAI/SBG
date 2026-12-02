module SolidBuildingGroupBuild
  # Geometry for the roof-step preview. Stations and elevations are in mm.
  module RoofStepProfile
    module_function

    def polygon(stops:, edge_length:, lower:, upper:)
      start, finish = stops
      unless [start, finish, edge_length].all? { |value| value.is_a?(Numeric) && value.finite? } &&
             start >= 0 && finish <= edge_length && finish > start
        raise ArgumentError, 'Pick two distinct wall stops along the abutment.'
      end

      corners = stops.map do |station|
        bottom = lower.call(station)
        top = upper.call(station)
        unless [bottom, top].all? { |value| value.is_a?(Numeric) && value.finite? } && top > bottom
          raise ArgumentError, 'The upper roof must clear the lower roof at both wall stops.'
        end
        [[station, bottom], [station, top]]
      end
      [corners[0][0], corners[1][0], corners[1][1], corners[0][1]]
    end
  end
end
