# frozen_string_literal: true
require_relative 'floor_outline' unless defined?(::SolidBuildingGroupBuild::FloorOutline)
require_relative 'skillion_return_trim' unless defined?(::SolidBuildingGroupBuild::SkillionReturnTrim)

module SolidBuildingGroupBuild
  module CeilingAreaSplit
    module_function

    def split(outline, first, last)
      polygon = FloorOutline.validate(outline)
      unless [first, last].all? { |point| point.is_a?(Array) && point.size == 2 && point.all? { |n| n.is_a?(Numeric) && n.finite? } }
        raise ArgumentError, 'Pick two points for the ceiling split.'
      end
      length = Math.hypot(last[0] - first[0], last[1] - first[1])
      raise ArgumentError, 'Pick two distinct points for the ceiling split.' if length < 0.01
      sides = SkillionReturnTrim.split(polygon) { |point| FloorOutline.cross(first, last, point) / length }
      begin
        areas = sides.map { |part| FloorOutline.validate(part) }
      rescue ArgumentError
        raise ArgumentError, 'The split must produce two connected ceiling areas.'
      end
      original = FloorOutline.area(polygon).abs
      difference = (areas.sum { |part| FloorOutline.area(part).abs } - original).abs
      raise ArgumentError, 'The split does not preserve the ceiling area.' if difference > 0.01
      areas
    end
  end
end
