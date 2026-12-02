# frozen_string_literal: true

module SolidBuildingGroupBuild
  module RoofCeilingLining
    extend self
    KEY = 'covered_ceiling_lining'.freeze
    ROLE = 'SBG covered-area ceiling lining'.freeze

    def parameter_key(roof)
      roof.get_attribute('solid_building_group_build', 'kind') == 'compound_roof' ? 'compound_parameters_json' : 'gable_parameters_json'
    end

    def reopen(roof)
      if roof.get_attribute('solid_building_group_build', 'kind') == 'boxed_patio_roof'
        BoxedPatioRoof.edit(roof)
      elsif parameter_key(roof) == 'compound_parameters_json'
        CompoundRoof.edit(roof)
      else
        CompoundRoof.edit_shaped_skillion(roof)
      end
    end

    def underside(roof, parameters, world)
      return SkillionWallInfills.underside(roof, parameters, world) unless parameters['perimeter_mm']
      local = world.transform(roof.transformation.inverse)
      faces = roof.entities.grep(Sketchup::Face).select { |face| face.layer.name == 'SB_ROOFS' }
      candidates = faces.filter_map do |face|
        point = Geom.intersect_line_plane([local, Z_AXIS], face.plane)
        next unless point
        polygon = face.outer_loop.vertices.map(&:position)
        next unless Geom.point_in_polygon_2D(local, polygon, true)
        depth = parameters.fetch('rafter_depth_mm', 190).to_f +
          parameters.fetch('batten_depth_mm', 35).to_f + parameters.fetch('blanket_installed_mm', 10).to_f + 5
        point.z -= (depth / face.normal.z.abs).mm
        point
      end
      raise ArgumentError, 'The ceiling point is outside the selected roof.' if candidates.empty?
      roof.transformation * candidates.min_by(&:z)
    end

    def vertices(roof, parameters, lining)
      outline = FloorOutline.validate(lining.fetch('outline_mm'))
      coverage = FloorOutline.validate((parameters['roof_outline_mm'] || parameters.fetch('perimeter_mm').map { |point| point.first(2) }))
      raise ArgumentError, 'Keep the ceiling outline within the selected roof.' unless ZoneCeiling.contains?(coverage, outline)
      outline.map do |x, y|
        local = Geom::Point3d.new(x.mm, y.mm, 0)
        if lining['shape'] == 'Raked'
          world = roof.transformation * local
          underside(roof, parameters, world).transform(roof.transformation.inverse).to_a.map(&:to_mm)
        else
          [x, y, Float(lining.fetch('top_mm'))]
        end
      end
    end

    def panels(roof, parameters, lining)
      points = vertices(roof, parameters, lining)
      return [points] unless parameters['perimeter_mm'] && lining['shape'] == 'Raked'
      outline = lining.fetch('outline_mm')
      triangles = FloorOutline.triangles(outline)
      roof.entities.grep(Sketchup::Face).filter_map do |face|
        next unless face.layer.name == 'SB_ROOFS'
        boundary = face.outer_loop.vertices.map { |v| [v.position.x.to_mm, v.position.y.to_mm] }
        clipped = FloorOutline.clip(triangles, FloorOutline.triangles(FloorOutline.validate(boundary)))
        clipped.map do |polygon|
          polygon.map do |x, y|
            world = roof.transformation * Geom::Point3d.new(x.mm, y.mm, 0)
            underside(roof, parameters, world).transform(roof.transformation.inverse).to_a.map(&:to_mm)
          end
        end
      end.flatten(1)
    end

    def build(model, roof, parameters)
      lining = parameters[KEY]
      return unless lining
      polygons = panels(roof, parameters, lining)
      raise ArgumentError, 'No ceiling area is covered by this roof.' if polygons.empty?
      thickness = Float(lining.fetch('thickness_mm'))
      raise ArgumentError, 'Ceiling lining thickness must be positive.' unless thickness.finite? && thickness.positive?
      material = Catalogue.library_material(model, lining['material_id'], lining.fetch('material'), [238, 238, 232])
      polygons.each { |points| EavesRidge.sheet(roof, ROLE, points, thickness, material, 'SB_CEILINGS') }
    end

    def update(roof, raw, lining)
      SolidBuildingGroupBuild.with_operation('Edit covered-area ceiling') do |model|
        raise 'The roof changed. Reopen Roof Edit.' unless roof.valid? && !roof.locked? &&
          roof.get_attribute('solid_building_group_build', parameter_key(roof)) == raw
        parameters = JSON.parse(raw)
        existing = roof.entities.grep(Sketchup::Group).select { |group| group.name == ROLE }
        if lining
          parameters[KEY] = lining
          build(model, roof, parameters)
        else
          parameters.delete(KEY)
        end
        roof.entities.erase_entities(existing) unless existing.empty?
        roof.set_attribute('solid_building_group_build', parameter_key(roof), parameters.to_json)
        if roof.get_attribute('solid_building_group_build', 'kind') == 'boxed_patio_roof'
          boxed = JSON.parse(roof.get_attribute('solid_building_group_build', 'boxed_patio_parameters_json'))
          lining ? boxed[KEY] = lining : boxed.delete(KEY)
          roof.set_attribute('solid_building_group_build', 'boxed_patio_parameters_json', boxed.to_json)
        end
      end
    end

  end
end
