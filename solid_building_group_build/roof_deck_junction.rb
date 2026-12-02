# frozen_string_literal: true

module SolidBuildingGroupBuild
  module RoofDeckJunction
    # Panel vertices run around each face with the valley as the first edge.
    # The two loops traverse their common edge in opposite directions.
    def self.panel_faces(upper, normal, lower_edge, thickness_mm)
      raise ArgumentError, 'A deck panel needs at least three vertices.' if upper.length < 3
      depth = Float(thickness_mm)
      normal_length = Math.sqrt(normal.sum { |component| Float(component)**2 })
      vertical_drop = depth * normal_length / Float(normal.last)
      lower = lower_edge + upper.drop(2).map { |x, y, z| [x, y, z - vertical_drop] }
      sides = upper.each_index.map do |index|
        following = (index + 1) % upper.length
        [upper[index], lower[index], lower[following], upper[following]]
      end
      [upper, lower.reverse, *sides]
    end

    # Return the two lower endpoints of a shared upper valley edge.
    def self.lower_seam(edge, first_normal, second_normal, thickness_mm)
      points = Array(edge).map { |point| Array(point).map { |coordinate| Float(coordinate) } }
      unless points.length == 2 && points.all? { |point| point.length == 3 && point.all?(&:finite?) }
        raise ArgumentError, 'A valley edge needs two finite three-dimensional points.'
      end

      direction = points.last.zip(points.first).map { |last, first| last - first }
      length = Math.sqrt(direction.sum { |component| component**2 })
      raise ArgumentError, 'A valley edge must have positive length.' if length < 0.001

      offset = lower_seam_offset(first_normal, second_normal, thickness_mm)
      [first_normal, second_normal].each do |normal|
        normal_length = Math.sqrt(normal.sum { |component| Float(component)**2 })
        out_of_plane = direction.zip(normal).sum { |axis, component| axis * Float(component) }
        if out_of_plane.abs > 1e-6 * length * normal_length
          raise ArgumentError, 'The valley edge must lie on both roof planes.'
        end
      end

      points.map { |point| point.zip(offset).map { |coordinate, shift| coordinate + shift } }
    end

    # Shortest translation from a shared upper edge to the intersection of
    # the two underside planes. Normals point out of the roof.
    def self.lower_seam_offset(first_normal, second_normal, thickness_mm)
      depth = Float(thickness_mm)
      raise ArgumentError, 'Deck thickness must be finite and positive.' unless depth.finite? && depth.positive?

      normals = [first_normal, second_normal].map do |components|
        vector = Array(components).map { |component| Float(component) }
        unless vector.length == 3 && vector.all?(&:finite?) && vector.last.positive?
          raise ArgumentError, 'Deck planes need finite upward normals.'
        end

        length = Math.sqrt(vector.sum { |component| component**2 })
        vector.map { |component| component / length }
      end
      first, second = normals
      dot = first.zip(second).sum { |left, right| left * right }
      raise ArgumentError, 'The deck planes do not define a stable valley.' if dot.abs >= 1.0 - 1e-8

      first.zip(second).map { |left, right| -depth * (left + right) / (1.0 + dot) }
    end
  end
end
