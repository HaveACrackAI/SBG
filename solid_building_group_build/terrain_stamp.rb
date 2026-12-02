# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
require_relative 'cut_fill_plan'

module SolidBuildingGroupBuild
  module TerrainStamp
    extend self

    D = 'solid_building_group_build'
    EXISTING_TAG = 'SB_SITE_TERRAIN'
    PROPOSED_TAG = 'SB_SITE_PROPOSED_TERRAIN'
    CLEARANCE_MM = 1000.0
    TERRAIN_MATERIAL = 'SBG Existing Survey Terrain'
    TERRAIN_COLOR = [154, 170, 118].freeze
    FORMATION_MATERIAL = 'SB Proposed formation'
    FORMATION_COLOR = [166, 142, 103].freeze
    CUT_FILL_MATERIAL = 'SB Proposed cut fill face'
    CUT_FILL_COLOR = [132, 104, 73].freeze

    def terrain?(group)
      group.is_a?(Sketchup::Group) &&
        ([EXISTING_TAG, PROPOSED_TAG].include?(group.layer.name) ||
          %w[terrain proposed_terrain].include?(group.get_attribute(D, 'site_role')))
    end

    def start(source)
      raise ArgumentError, 'Select the existing or proposed terrain.' unless terrain?(source)
      source = source_terrain(Sketchup.active_model, source)
      answer = MeasurementUnits.inputbox(
        ['Terrain action', 'Slab working clearance (mm)'],
        ['Stamp ground slabs and footings', CLEARANCE_MM],
        ['Stamp ground slabs and footings|Generate Cut and Fill plan', ''],
        'SBG proposed terrain', lengths: [1])
      return unless answer
      return CutFillPlan.build(Sketchup.active_model) if answer[0] == 'Generate Cut and Fill plan'

      clearance = Float(answer[1])
      raise ArgumentError, 'Working clearance must be zero or greater.' unless clearance.finite? && clearance >= 0
      build(Sketchup.active_model, source, clearance)
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    def source_terrain(model, selected)
      return selected if selected.layer.name == EXISTING_TAG || selected.get_attribute(D, 'site_role') == 'terrain'
      source_pid = selected.get_attribute(D, 'source_terrain_pid').to_i
      source = model.find_entity_by_persistent_id(source_pid) if source_pid.positive?
      source ||= model.entities.grep(Sketchup::Group).find do |group|
        group.valid? && group.layer && group.layer.name == EXISTING_TAG
      end
      raise ArgumentError, 'The original surveyed terrain could not be found.' unless source&.valid?
      source
    end

    def build(model, source, clearance_mm = CLEARANCE_MM)
      raise ArgumentError, 'Exit group editing first.' if model.active_path
      stamps = stamp_regions(model, clearance_mm)
      raise ArgumentError, 'No ground-contact slabs or footings were found.' if stamps.empty?

      model.start_operation('Stamp SBG proposed terrain', true)
      begin
        old = model.entities.grep(Sketchup::Group).select { |group| group.layer.name == PROPOSED_TAG }
        model.entities.erase_entities(old) unless old.empty?

        terrain = solid_copy(model, source)
        terrain.name = 'SBG Proposed Terrain — Slabs and Footings'
        terrain.layer = model.layers[PROPOSED_TAG] || model.layers.add(PROPOSED_TAG)
        terrain.set_attribute(D, 'site_role', 'proposed_terrain')
        terrain.set_attribute(D, 'source_terrain_pid', source.persistent_id)

        bottom_mm = terrain.bounds.min.z.to_mm
        top_mm = terrain.bounds.max.z.to_mm + 5000.0
        # Cut lower formations first. Later higher cuts only remove material,
        # so overlaps retain the lowest required excavation without creating
        # a non-manifold intermediate solid.
        stamps.sort_by { |stamp| stamp[:level_mm] }.each do |stamp|
          stamp[:polygons].each do |polygon|
            terrain = cut_region(model, terrain, polygon, stamp[:level_mm], top_mm)
          end
        end
        # Restore support only beneath physical footprints after all excavation.
        # Neighbouring working clearances must not excavate this support again.
        # Restore higher supports first so corner-touching lower pads cannot
        # create a non-manifold intermediate solid before adjoining steps join.
        stamps.sort_by { |stamp| -stamp[:level_mm] }.each do |stamp|
          stamp[:support_polygons].each do |polygon|
            fill = prism(model, polygon, bottom_mm - 1.0, stamp[:level_mm], 'Terrain stamp fill')
            terrain = terrain.union(fill)
            raise ArgumentError, 'The proposed-terrain fill operation failed.' unless terrain&.valid? && terrain.manifold?
          end
        end

        terrain.name = 'SBG Proposed Terrain — Slabs and Footings'
        terrain.layer = model.layers[PROPOSED_TAG]
        terrain.set_attribute(D, 'site_role', 'proposed_terrain')
        terrain.set_attribute(D, 'source_terrain_pid', source.persistent_id)
        terrain.set_attribute(D, 'terrain_stamp_spec_json', {
          'clearance_mm' => clearance_mm,
          'ground_slab_count' => stamps.count { |stamp| stamp[:source] == 'slab' },
          'footing_pad_count' => stamps.count { |stamp| stamp[:source] == 'footing' },
          'existing_terrain_preserved' => true
        }.to_json)
        finish_surface_terrain(terrain, stamps)

        source.hidden = true
        terrain.hidden = false
        model.commit_operation
        model.active_view.invalidate
        terrain
      rescue StandardError
        model.abort_operation
        raise
      end
    end

    def stamp_regions(model, clearance_mm)
      slabs = model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.get_attribute(D, 'kind') == 'slab'
        spec = JSON.parse(group.get_attribute(D, 'slab_spec_json', '{}'))
        outline = spec['outline_mm']
        next unless outline.is_a?(Array) && outline.length >= 3
        polygon = clearance_mm.positive? ? offset_outward(outline, clearance_mm) : FloorOutline.validate(outline)
        { source: 'slab', level_mm: group.bounds.min.z.to_mm, polygons: [polygon], support_polygons: [FloorOutline.clean(FloorOutline.validate(outline))] }
      end

      footings = model.entities.grep(Sketchup::Group).flat_map do |parent|
        next [] unless parent.get_attribute(D, 'kind') == 'footing'
        parent.entities.grep(Sketchup::Group).filter_map do |piece|
          polygon = bottom_outline(piece, parent.transformation)
          next unless polygon
          { source: 'footing', level_mm: piece.bounds.min.z.to_mm, polygons: [polygon], support_polygons: [polygon] }
        end
      end
      boundary = site_boundary_outline(model)
      regions = slabs + footings
      return regions unless boundary
      convex = boundary.each_index.all? { |i| FloorOutline.cross(boundary[i - 1], boundary[i], boundary[(i + 1) % boundary.length]) >= -FloorOutline::EPS }
      regions.filter_map do |region|
        polygons = if convex
          region[:polygons].filter_map do |polygon|
            clipped = FloorOutline.intersection(polygon, boundary)
            FloorOutline.validate(clipped) unless clipped.empty?
          end
        else
          FloorOutline.clip(region[:polygons].flat_map { |polygon| FloorOutline.triangles(polygon) }, FloorOutline.triangles(boundary))
        end
        support = region[:support_polygons].flat_map do |polygon|
          if convex
            clipped = FloorOutline.intersection(polygon, boundary)
            clipped.empty? ? [] : [FloorOutline.validate(clipped)]
          else
            FloorOutline.clip(FloorOutline.triangles(polygon), FloorOutline.triangles(boundary))
          end
        end
        region.merge(polygons: polygons, support_polygons: support) unless polygons.empty?
      end
    end

    def site_boundary_outline(model)
      group = model.entities.grep(Sketchup::Group).find { |item| item.layer.name == 'SB_SITE_BOUNDARY' }
      return unless group
      edges = group.entities.grep(Sketchup::Edge)
      raise ArgumentError, 'The surveyed lot boundary has no closed outline.' if edges.empty?
      # Survey linework can close geometrically with distinct coincident vertices.
      points = {}
      segments = edges.map do |edge|
        edge.vertices.map do |vertex|
          point = vertex.position.transform(group.transformation)
          xy = [point.x.to_mm, point.y.to_mm]
          key = xy.map { |value| (value / FloorOutline::EPS).round }
          points[key] ||= xy
          key
        end
      end
      vertices = points.keys
      links = vertices.to_h { |vertex| [vertex, segments.select { |edge| edge.include?(vertex) }] }
      raise ArgumentError, 'The surveyed lot boundary must be one closed outline.' unless links.values.all? { |items| items.length == 2 }
      first = segments.first.first
      current = first
      previous_edge = nil
      visited = []
      loop do
        visited << current
        edge = links.fetch(current).find { |item| item != previous_edge }
        current = edge.first == current ? edge.last : edge.first
        break if current == first
        raise ArgumentError, 'The surveyed lot boundary cannot be joined.' if visited.include?(current)
        previous_edge = edge
      end
      raise ArgumentError, 'The surveyed lot boundary contains separate outlines.' unless visited.length == vertices.length
      FloorOutline.validate(visited.map { |vertex| points.fetch(vertex) })
    end

    def offset_outward(raw, clearance_mm)
      polygon = FloorOutline.clean(FloorOutline.validate(raw))
      width = -clearance_mm.to_f
      result = polygon.each_index.map do |index|
        a = polygon[index - 1]
        b = polygon[index]
        c = polygon[(index + 1) % polygon.length]
        first = [b[0] - a[0], b[1] - a[1]]
        second = [c[0] - b[0], c[1] - b[1]]
        first_length = Math.hypot(*first)
        second_length = Math.hypot(*second)
        x = [b[0] - first[1] / first_length * width, b[1] + first[0] / first_length * width]
        y = [b[0] - second[1] / second_length * width, b[1] + second[0] / second_length * width]
        denominator = first[0] * second[1] - first[1] * second[0]
        if denominator.abs < FloorOutline::EPS
          x
        else
          factor = ((y[0] - x[0]) * second[1] - (y[1] - x[1]) * second[0]) / denominator
          [x[0] + factor * first[0], x[1] + factor * first[1]]
        end
      end
      FloorOutline.validate(result)
    end

    def bottom_outline(piece, parent_transform)
      transform = parent_transform * piece.transformation
      minimum = piece.bounds.min.z.to_mm
      face = piece.entities.grep(Sketchup::Face).find do |candidate|
        points = candidate.outer_loop.vertices.map { |vertex| vertex.position.transform(transform) }
        points.all? { |point| (point.z.to_mm - minimum).abs < 0.5 }
      end
      return unless face
      FloorOutline.validate(face.outer_loop.vertices.map { |vertex| point = vertex.position.transform(transform); [point.x.to_mm, point.y.to_mm] })
    end

    def solid_copy(model, source)
      transform = source.transformation
      group = model.entities.add_group
      material = terrain_material(model)
      faces = source.entities.grep(Sketchup::Face)
      raise ArgumentError, 'The selected terrain has no surface faces.' if faces.empty?

      faces.each do |source_face|
        points = source_face.outer_loop.vertices.map { |vertex| vertex.position.transform(transform) }
        face = group.entities.add_face(points)
        next unless face
        face.reverse! if face.normal.z < 0
        face.material = material
        face.back_material = material
      end

      boundary = source.entities.grep(Sketchup::Edge).select { |edge| edge.faces.length == 1 && !edge.faces.empty? }
      raise ArgumentError, 'The terrain boundary could not be resolved.' if boundary.empty?
      bottom_z = faces.flat_map(&:vertices).map { |vertex| vertex.position.transform(transform).z.to_mm }.min - 5000.0
      boundary_points = boundary.flat_map { |edge| [edge.start.position.transform(transform), edge.end.position.transform(transform)] }
      centre_x = boundary_points.sum(&:x) / boundary_points.length
      centre_y = boundary_points.sum(&:y) / boundary_points.length
      centre = Geom::Point3d.new(centre_x, centre_y, bottom_z.mm)

      boundary.each do |edge|
        first = edge.start.position.transform(transform)
        second = edge.end.position.transform(transform)
        side = group.entities.add_face(first, second, [second.x, second.y, bottom_z.mm], [first.x, first.y, bottom_z.mm])
        bottom = group.entities.add_face([first.x, first.y, bottom_z.mm], [second.x, second.y, bottom_z.mm], centre)
        [side, bottom].compact.each do |face|
          face.material = material
          face.back_material = material
        end
      end
      raise ArgumentError, 'The surveyed terrain could not be converted to a closed proposed-terrain solid.' unless group.manifold?
      group
    end

    def terrain_material(model)
      material = model.materials[TERRAIN_MATERIAL] || model.materials.add(TERRAIN_MATERIAL)
      material.color = Sketchup::Color.new(*TERRAIN_COLOR)
      material
    end

    def formation_material(model)
      material = model.materials[FORMATION_MATERIAL] || model.materials.add(FORMATION_MATERIAL)
      material.color = Sketchup::Color.new(*FORMATION_COLOR)
      material
    end

    def cut_fill_material(model)
      material = model.materials[CUT_FILL_MATERIAL] || model.materials.add(CUT_FILL_MATERIAL)
      material.color = Sketchup::Color.new(*CUT_FILL_COLOR)
      material
    end

    # Huntley/SBG proposed terrain is an open surface. The temporary closed
    # solid is used only for reliable cut/fill booleans, then its artificial
    # bottom and deep outside walls are removed before presentation.
    def finish_surface_terrain(group, stamps)
      green = terrain_material(group.model)
      formation = formation_material(group.model)
      cut_fill = cut_fill_material(group.model)
      transform = group.transformation

      faces = group.entities.grep(Sketchup::Face)
      local_bottom = faces.flat_map(&:vertices).map { |vertex| vertex.position.z }.min
      closure = faces.select do |face|
        normal = face.normal
        # Boolean fill cutters intentionally extend 1 mm below the temporary
        # solid, so the artificial outside walls can finish 1 mm above its
        # bottom face. Treat that tolerance as part of the disposable closure.
        at_bottom = face.vertices.any? { |vertex| (vertex.position.z - local_bottom).abs <= 2.0.mm }
        normal.z < -0.99 || (normal.z.abs < 0.01 && at_bottom)
      end
      group.entities.erase_entities(closure) unless closure.empty?
      loose_edges = group.entities.grep(Sketchup::Edge).select { |edge| edge.faces.empty? }
      group.entities.erase_entities(loose_edges) unless loose_edges.empty?

      group.entities.grep(Sketchup::Face).each do |face|
        normal = face.normal.transform(transform)
        centre = face.bounds.center.transform(transform)
        material = if normal.z.abs < 0.01
          fill_face?(face, transform, stamps) ? formation : cut_fill
        elsif normal.z > 0.99 && formation_face?(centre, stamps)
          formation
        else
          green
        end
        face.material = material
        face.back_material = material
      end

      group.entities.grep(Sketchup::Edge).each do |edge|
        terrain_seam = edge.faces.length == 2 && edge.faces.all? do |face|
          face.material && face.material.display_name == TERRAIN_MATERIAL
        end
        edge.soft = terrain_seam
        edge.smooth = terrain_seam
        edge.hidden = false unless terrain_seam
      end
      group.material = nil
      group.set_attribute(D, 'presentation_edges', 'Internal sloping-terrain triangulation softened; platform and excavation boundaries retained.')
      group
    end

    def formation_face?(point, stamps)
      x = point.x.to_mm
      y = point.y.to_mm
      z = point.z.to_mm
      stamps.any? do |stamp|
        (z - stamp[:level_mm]).abs < 1.0 && stamp[:polygons].any? { |polygon| point_in_polygon?(x, y, polygon) }
      end
    end

    # A perimeter wall is fill when the stamped formation is its upper edge;
    # it is cut when the formation is its lower edge. Where two formation
    # levels meet (slab steps and footing risers), retain the cut/fill finish.
    def fill_face?(face, transform, stamps)
      levels = stamps.map { |stamp| stamp[:level_mm] }.uniq
      z_values = face.vertices.map { |vertex| vertex.position.transform(transform).z.to_mm }
      minimum = z_values.min
      maximum = z_values.max
      upper_is_formation = levels.any? { |level| (maximum - level).abs < 1.0 }
      lower_is_formation = levels.any? { |level| (minimum - level).abs < 1.0 }
      upper_is_formation && !lower_is_formation
    end

    def point_in_polygon?(x, y, polygon)
      inside = false
      previous = polygon.length - 1
      polygon.each_index do |index|
        xi, yi = polygon[index]
        xj, yj = polygon[previous]
        crosses = ((yi > y) != (yj > y)) &&
          (x < (xj - xi) * (y - yi) / (yj - yi).to_f + xi)
        inside = !inside if crosses
        previous = index
      end
      inside
    end

    def prism(model, polygon, bottom_mm, top_mm, name)
      group = model.entities.add_group
      group.name = name
      face = group.entities.add_face(polygon.map { |x, y| [x.mm, y.mm, bottom_mm.mm] })
      raise ArgumentError, 'A terrain stamp boundary could not be formed.' unless face
      face.reverse! if face.normal.z < 0
      face.pushpull((top_mm - bottom_mm).mm)
      raise ArgumentError, 'A terrain stamp cutter was not a valid solid.' unless group.manifold?
      group
    end

    def clamp_region(model, terrain, polygon, level_mm, bottom_mm, top_mm)
      fill = prism(model, polygon, bottom_mm - 1.0, level_mm, 'Terrain stamp fill')
      combined = terrain.union(fill)
      raise ArgumentError, 'The proposed-terrain fill operation failed.' unless combined&.valid?
      cutter = prism(model, polygon, level_mm, top_mm, 'Terrain stamp cut')
      # SketchUp's receiver is the cutting solid: cutter.subtract(target)
      # returns target minus cutter.
      result = cutter.subtract(combined)
      raise ArgumentError, 'The proposed-terrain cut operation failed.' unless result&.valid?
      result
    end

    def cut_region(model, terrain, polygon, level_mm, top_mm)
      cutter = prism(model, polygon, level_mm, top_mm, 'Terrain stamp cut')
      result = cutter.subtract(terrain)
      raise ArgumentError, 'The proposed-terrain cut operation failed.' unless result&.valid? && result.manifold?
      result
    end
  end
end
