# frozen_string_literal: true
module SolidBuildingGroupBuild
  module AICollaboration
    DOOR_FAMILIES = {'Hinged door' => 'internal_hinged', 'Cavity slider' => 'cavity'}.freeze

    def put_door(model, name:, width_mm: 900, height_mm: 2100, family: 'internal_hinged',
                 x_mm: 0, y_mm: 0, angle_degrees: 0, swing_position: 'inside_left', existing: nil)
      raise ArgumentError, 'Choose a hinged door or cavity slider.' unless DOOR_FAMILIES.value?(family)
      width, height = Float(width_mm), Float(height_mm)
      values = [width, height, Float(x_mm), Float(y_mm), Float(angle_degrees)]
      raise ArgumentError, 'Door dimensions and placement must be finite.' unless values.all?(&:finite?)
      raise ArgumentError, 'Door width and height must exceed 100 mm.' unless width > 100 && height > 100
      raise ArgumentError, 'Choose inside/outside and left/right handing.' unless %w[inside_left inside_right outside_left outside_right].include?(swing_position)
      level = active_context(model)
      pose = existing ? existing.transformation.clone :
        Geom::Transformation.translation([Float(x_mm).mm, Float(y_mm).mm, (level['rl_mm'].to_f + 8).mm]) *
          Geom::Transformation.rotation(ORIGIN, Z_AXIS, Float(angle_degrees).degrees)
      left = swing_position.end_with?('left')
      low, high = left ? [-width, width] : [0, width * 2]
      outline = family == 'cavity' ? [[low, -50], [high, -50], [high, 100], [low, 100]] :
        [[0, -width], [width, -width], [width, width], [0, width]]
      put_item(model, name: name, outline_mm: outline, existing: existing,
               item_type: family == 'cavity' ? 'Cavity slider' : 'Door') do |group, spec|
        group.entities.clear!
        family_record = Catalogue::DOOR_FAMILY_LIBRARY.fetch(family)
        opening = {'door_type' => family, 'operation' => family_record[:operation],
          'leaf_count' => family_record[:leaves], 'opening_direction' => swing_position.end_with?('left') ? 'left' : 'right',
          'swing_position' => swing_position}
        material = Catalogue.material(model, 'SBG AI concept door', [165, 143, 116])
        leaf = Generators.add_door_leaf_assembly(group, model, opening, ORIGIN, X_AXIS, Y_AXIS,
          Geom::Vector3d.new(0, 40.mm, 0), 0, width.mm, height.mm, 50.mm, material)
        if family == 'cavity'
          shift = (width - 100) * (opening['opening_direction'] == 'left' ? -1 : 1)
          leaf.transform!(Geom::Transformation.translation([shift.mm, 0, 0]))
        else
          Generators.add_door_swing_indicator(group, model, opening, ORIGIN, X_AXIS, Y_AXIS, 0, width.mm, 50.mm)
          left = swing_position.end_with?('left')
          angle = (left == swing_position.start_with?('inside') ? 90 : -90).degrees
          leaf.transform!(Geom::Transformation.rotation([left ? 50.mm : (width - 50).mm, 0, 0], Z_AXIS, angle))
        end
        # Keep the native leaf's plan footprint, not its construction-height solids.
        segments = {}
        project = lambda do |entities, transform|
          entities.each do |entity|
            if entity.is_a?(Sketchup::Group)
              project.call(entity.entities, transform * entity.transformation)
            elsif entity.is_a?(Sketchup::Edge)
              points = entity.vertices.map { |vertex| vertex.position.transform(transform) }.map { |p| Geom::Point3d.new(p.x, p.y, 0) }
              next if points[0].distance(points[1]) < 0.001.mm
              key = points.map { |p| [p.x.round(9), p.y.round(9)] }.sort
              segments[key] = points
            end
          end
        end
        project.call(leaf.entities, Geom::Transformation.new)
        leaf.entities.clear!
        segments.each_value { |a, b| leaf.entities.add_line(a, b) }
        # Only descendants generated here are retagged; real building door tags stay untouched.
        untag = lambda do |entities|
          entities.each do |entity|
            entity.layer = model.layers[0] if entity.respond_to?(:layer=)
            untag.call(entity.entities) if entity.is_a?(Sketchup::Group)
          end
        end
        untag.call(group.entities)
        label = group.entities.add_text(name, [width.mm / 2, 0, 3.mm])
        style_label(label)
        spec['door_spec'] = {'family' => family, 'width_mm' => width, 'height_mm' => height,
          'swing_position' => swing_position}
        group.set_attribute(D, 'ai_concept_json', spec.to_json)
        group.transformation = pose
      end
    end
  end
end
