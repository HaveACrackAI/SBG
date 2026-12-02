# frozen_string_literal: true
module SolidBuildingGroupBuild
  module AICollaboration
    EXTERNAL_TYPES = ['Alfresco', 'Patio', 'Balcony', 'Porch', 'External area'].freeze

    def item_colour(item_type)
      values = item_type == 'Circulation' ? CIRCULATION_FILL : ROOM_FILL
      Sketchup::Color.new(*values)
    end

    def style_label(label)
      if label.respond_to?(:font=) && label.font&.fetch(:size, nil) != LABEL_SIZE
        label.font = {size: LABEL_SIZE}
      end
      label
    end

    # Called inside a collaboration operation; never recreates or moves geometry.
    def upgrade_trial_records(model)
      model.entities.grep(Sketchup::Group).each do |group|
        next unless group.get_attribute(D, 'ai_concept_kind') == KIND
        stored = JSON.parse(group.get_attribute(D, 'ai_concept_json'))
        if stored['item_type'] == 'Envelope'
          group.set_attribute(D, 'ai_concept_retired', true)
        else
          changed = false
          unless stored.key?('zone_scope')
            stored['zone_scope'] = zone_scope(stored)
            changed = true
            if stored['zone_scope'] == 'external'
              type = EXTERNAL_TYPES.find { |name| stored['name'].to_s.casecmp(name).zero? }
              stored['item_type'] = type if type
            end
          end
          label = group.entities.grep(Sketchup::Text).first
          label.text = caption(stored, stored['outline_mm']) if label && changed
          style_label(label) if label
          face = group.entities.grep(Sketchup::Face).first
          if face
            colour = item_colour(stored['item_type'])
            face.material = colour unless face.material&.color&.to_a == colour.to_a
            face.back_material = colour unless face.back_material&.color&.to_a == colour.to_a
          end
          group.set_attribute(D, 'ai_concept_json', stored.to_json) if changed
        end
      end
    end

    def zone_scope(spec)
      return spec['zone_scope'] if %w[internal external annotation].include?(spec['zone_scope'])
      return 'external' if EXTERNAL_TYPES.include?(spec['item_type'])
      # Only older trial records lack classification; new names never control it.
      return 'external' if EXTERNAL_TYPES.any? { |name| spec['name'].to_s.casecmp(name).zero? }
      %w[Room Area Circulation].include?(spec['item_type']) ? 'internal' : 'annotation'
    end

    def caption(spec, outline)
      name = spec['name']
      name = "#{name} / External" if zone_scope(spec) == 'external'
      if %w[internal external].include?(zone_scope(spec))
        "#{name}\n#{(FloorOutline.area(outline).abs / 1_000_000.0).round(1)} m²"
      else
        name
      end
    end

    # Read-only polygon union. Separate islands and courtyard holes remain explicit.
    def internal_outline(model)
      outline_from_specs(rooms(model).map(&:last))
    end

    def outline_from_specs(specs)
      parts = []
      specs.each do |spec|
        next unless zone_scope(spec) == 'internal'
        polygon = FloorOutline.validate(spec['outline_mm'])
        parts.concat(FloorOutline.subtract(FloorOutline.triangles(polygon), parts))
      end
      FloorOutline.union_loops(parts)
    end

    def rename_item(model, group, name)
      row = visible_rooms(model).find { |item, _| item == group }
      raise ArgumentError, 'Choose a collaboration item on this floor.' unless row
      name = name.to_s.strip
      raise ArgumentError, 'Enter a name between 1 and 120 characters.' if name.empty? || name.length > 120
      label = group.entities.grep(Sketchup::Text).first
      raise ArgumentError, 'The collaboration label is missing.' unless label
      transaction(model, 'Rename collaboration item') do
        stored = JSON.parse(group.get_attribute(D, 'ai_concept_json'))
        stored['zone_scope'] = zone_scope(stored)
        stored['name'] = name
        group.set_attribute(D, 'ai_concept_json', stored.to_json)
        group.name = "AI Concept — #{name}"
        label.text = caption(stored, row.last['outline_mm'])
      end
      name
    end
  end
end
