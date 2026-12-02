# frozen_string_literal: true
require_relative 'wall_added_layers'

module SolidBuildingGroupBuild
  # Apply only to fresh geometry, after construction/opening cuts are complete.
  module WallRepresentation
    extend self

    def layer_id(group, parameters)
      case group.layer.name
      when 'SB_WALL_EXTERNAL_FINISH'
        parameters['construction_type'] == 'masonry' ? 'masonry_0' : 'finish'
      when 'SB_WALL_INTERNAL_MASONRY' then 'masonry_1'
      when 'SB_WALL_INTERNAL_LINING'
        group.name.to_s.match?(/internal lining a|infill external finish/i) ? 'finish' : 'lining'
      when 'SB_WALL_FRAMING', 'SB_WALL_HEADERS' then 'frame'
      when 'SB_WALL_SARKING' then 'membrane'
      when 'SB_WALL_INSULATION' then 'insulation'
      end
    end

    def apply(wall, parameters, groups: nil)
      rows = parameters['assembly_layers']
      return wall unless rows.is_a?(Array)

      (groups || wall.entities.to_a).each do |group|
        next unless group.respond_to?(:entities) && group.respond_to?(:layer)
        next if group.respond_to?(:valid?) && !group.valid?
        id = layer_id(group, parameters)
        row = rows.find { |r| r.is_a?(Hash) && r['core'] && r['id'] == id } if id
        next unless row && (row['enabled'] == false || row['representation'] == 'recorded')

        group.entities.clear!
      end
      WallAddedLayers.build(Sketchup.active_model,wall,parameters,groups || wall.entities.to_a) if rows.any?{|row|row.is_a?(Hash) && row['enabled']!=false && row['representation']=='drawn' && (!row['core'] || %w[insulation membrane].include?(row['id']) && row['thickness_mm'].to_f>0)}
      wall
    end
  end
end
