# frozen_string_literal: true

require 'json'
require_relative 'measurement_units'
require_relative 'terrain_mesh'

module SolidBuildingGroupBuild
  # Builds the established SBG site objects from reviewed survey evidence.
  # This module only creates site/reference geometry; it does not alter any
  # wall, slab, roof or scene-generation rules.
  module TerrainSetup
    extend self
    D = 'solid_building_group_build'
    MANAGED_ROLES = %w[boundary survey_points terrain survey_overlay plan_ground].freeze
    BOUNDARY_EPS_M = 1.0e-8

    def create(model, data)
      packet = data.dig('drawing_packets', 'survey') || {}
      evidence = packet['terrain_evidence'] || {}
      raise 'The survey terrain evidence is not ready.' unless evidence['status'] == 'packet_locked'
      unless evidence['coordinate_system'] == 'survey_sheet_bottom_left_metres'
        raise 'The survey packet does not use the registered overlay coordinate system.'
      end

      boundary = Array(evidence['lot_boundary_m']).map { |row| [row['x'].to_f, row['y'].to_f] }
      controls = Array(evidence['terrain_points']).map { |row| [row['x'].to_f, row['y'].to_f, row['rl'].to_f] }
      spots = Array(evidence['spot_levels']).map { |row| [row['x'].to_f, row['y'].to_f, row['rl'].to_f] }
      raise 'The survey lot boundary is incomplete.' if boundary.length < 3
      raise 'The survey needs at least three positioned RL controls.' if controls.length < 3

      transform = local_transform(boundary)
      boundary = boundary.map { |x, y| transform_xy(x, y, transform) }
      controls = controls.map { |x, y, rl| [*transform_xy(x, y, transform), rl] }
      spots = spots.map { |x, y, rl| [*transform_xy(x, y, transform), rl] }
      controls.select! { |x, y, _rl| point_in_polygon?([x, y], boundary) }
      spots.select! { |x, y, _rl| point_in_polygon?([x, y], boundary) }
      raise 'The survey RL controls did not fall inside the verified lot boundary.' if controls.length < 3

      datum_rl = datum_rl_m(data, controls)
      tags = ensure_tags(model)
      remove_managed_site(model)
      materials = ensure_materials(model)
      build_plan_ground(model, tags, materials, boundary)
      build_survey_points(model, tags, spots, datum_rl, evidence)
      terrain = build_terrain(model, tags, materials, boundary, controls, datum_rl, evidence)
      build_boundary(model, tags, materials, boundary, evidence, terrain)
      build_overlay(model, tags, evidence, transform)
      model.set_attribute(D, 'project_datum_json', JSON.generate({
        'vertical_datum' => evidence['vertical_datum'] || (%w[ft usft in].include?(evidence.dig('source_units','levels','unit')) ? 'Unspecified source datum' : 'Australian Height Datum (AHD)'),
        'model_z_zero_rl_m' => datum_rl,
        'survey_source' => evidence['source_pdf'],
        'interpolation' => 'Survey-control triangulation with contour and parcel breaklines',
        'survey_title_bearing_degrees' => evidence['survey_title_bearing_degrees'],
        'site_registration_checks' => evidence['registration_checks'],
        'terrain_evidence_version' => evidence['schema_version'] || 1
      }))
      model.set_attribute(D, 'terrain_setup_json', JSON.generate({
        'status' => 'geometry_created',
        'boundary_points' => boundary.length,
        'terrain_controls' => controls.length,
        'terrain_faces' => terrain.entities.grep(Sketchup::Face).length,
        'source_pdf' => evidence['source_pdf'],
        'lot_number' => evidence['lot_number'],
        'site_area_m2' => evidence['site_area_m2'],
        'boundary_method' => evidence['boundary_method'],
        'local_transform' => transform,
        'registration_checks' => evidence['registration_checks']
      }))
      terrain
    end

    def ensure_tags(model)
      %w[SB_SITE_BOUNDARY SB_SITE_SURVEY_POINTS SB_SITE_TERRAIN SB_SITE_SURVEY_OVERLAY SB_SITE_PLAN_GROUND].to_h do |name|
        [name, model.layers[name] || model.layers.add(name)]
      end
    end

    def ensure_materials(model)
      terrain = model.materials['SBG Existing Survey Terrain'] || model.materials.add('SBG Existing Survey Terrain')
      terrain.color = Sketchup::Color.new(154, 170, 118)
      plan = model.materials['SBG Flat Site Plan Ground'] || model.materials.add('SBG Flat Site Plan Ground')
      plan.color = Sketchup::Color.new(112, 166, 86)
      boundary = model.materials['SBG Site Boundary'] || model.materials.add('SBG Site Boundary')
      boundary.color = Sketchup::Color.new(210, 35, 35)
      {'terrain' => terrain, 'plan' => plan, 'boundary' => boundary}
    end

    def remove_managed_site(model)
      managed = model.entities.to_a.select do |entity|
        entity.valid? && MANAGED_ROLES.include?(entity.get_attribute(D, 'site_role').to_s)
      end
      model.entities.erase_entities(managed) unless managed.empty?
    end

    def build_boundary(model, tags, materials, polygon, evidence, terrain)
      raise 'Surveyed terrain is required before creating its boundary.' unless terrain && !terrain.entities.grep(Sketchup::Face).empty?
      elevation = terrain.bounds.min.z - 20.mm
      group = model.entities.add_group
      group.name = "SBG Surveyed Boundary - Lot #{evidence['lot_number']}"
      group.layer = tags['SB_SITE_BOUNDARY']
      group.set_attribute(D, 'site_role', 'boundary')
      group.set_attribute(D, 'source', evidence['source_pdf'])
      points = polygon.map { |x, y| p = point(x, y, 0); p.z = elevation; p }
      group.entities.add_edges(points + [points.first]).each { |edge| edge.material = materials['boundary'] }
      group
    end

    def build_plan_ground(model, tags, materials, polygon)
      group = model.entities.add_group
      group.name = 'SBG Flat Site Plan Ground'
      group.layer = tags['SB_SITE_PLAN_GROUND']
      group.set_attribute(D, 'site_role', 'plan_ground')
      face = group.entities.add_face(polygon.map { |x, y| point(x, y, -0.08) })
      face.material = face.back_material = materials['plan'] if face
      group
    end

    def build_survey_points(model, tags, spots, datum_rl, evidence)
      group = model.entities.add_group
      group.name = 'SBG Survey Level Reference Points'
      group.layer = tags['SB_SITE_SURVEY_POINTS']
      group.set_attribute(D, 'site_role', 'survey_points')
      group.set_attribute(D, 'source', evidence['source_pdf'])
      spots.each_with_index do |(x, y, rl), index|
        centre = point(x, y, rl - datum_rl)
        size = 100.mm
        group.entities.add_edges(centre.offset(X_AXIS, -size), centre.offset(X_AXIS, size))
        group.entities.add_edges(centre.offset(Y_AXIS, -size), centre.offset(Y_AXIS, size))
        shown_rl = MeasurementUnits.imperial?(model) ? MeasurementUnits.format_length_mm(rl*1000,model) : format('%.2f', rl)
        label = group.entities.add_text("S#{format('%02d', index + 1)} RL #{shown_rl}", centre.offset(Z_AXIS, 80.mm))
        label.set_attribute(D, 'survey_rl_m', rl)
      end
      group
    end

    def build_terrain(model, tags, materials, polygon, controls, datum_rl, evidence)
      points, triangles, supports, corners = terrain_mesh(polygon, controls, evidence)
      group = model.entities.add_group
      group.name = 'SBG Existing Contoured Terrain'
      group.layer = tags['SB_SITE_TERRAIN']
      group.set_attribute(D, 'site_role', 'terrain')
      group.set_attribute(D, 'source', evidence['source_pdf'])
      group.set_attribute(D, 'natural_existing_terrain', true)
      group.set_attribute(D, 'interpolation_method', 'Survey-control triangulation with contour and parcel breaklines')
      group.set_attribute(D, 'estimated_boundary_supports_json', JSON.generate(supports))
      group.set_attribute(D, 'estimated_parcel_corners_json', JSON.generate(corners))
      group.set_attribute(D, 'survey_control_count', controls.length)
      vertices = points.map { |x,y,rl| point(x,y,rl-datum_rl) }
      triangles.each do |indices|
        face = group.entities.add_face(indices.map { |index| vertices[index] })
        raise 'A surveyed terrain triangle could not be created.' unless face
        face.material = face.back_material = materials['terrain']
      end
      group.entities.grep(Sketchup::Edge).each { |edge| edge.soft = edge.smooth = true }
      group
    end

    def terrain_mesh(polygon, controls, evidence)
      points = []; lookup = {}
      canonical_xy = lambda do |x,y|
        distance,px,py = boundary_projection(x,y,polygon)
        distance <= BOUNDARY_EPS_M ? [px,py] : [x,y]
      end
      key_for = lambda { |x,y| canonical_xy.call(x,y).map { |value| value.round(7) } }
      insert = lambda do |x,y,rl|
        raise 'Non-finite terrain control.' unless [x,y,rl].all?(&:finite?)
        x,y = canonical_xy.call(x,y)
        key = key_for.call(x,y)
        if lookup.key?(key)
          index = lookup[key]
          raise 'Conflicting survey elevations occupy the same point.' if (points[index][2]-rl).abs > 0.001
          index
        else
          lookup[key] = points.length
          points << [x,y,rl]
          points.length-1
        end
      end
      controls.each { |row| insert.call(*row) }
      measured_hull = TerrainMesh.convex_hull(points, include_collinear: true).map { |index| points[index] }
      raise 'Terrain controls have no planar extent.' if measured_hull.length < 3
      corners = []
      boundary = polygon.map do |x,y|
        key = [x.round(7),y.round(7)]
        if lookup.key?(key)
          lookup[key]
        else
          index = insert.call(x,y,TerrainMesh.boundary_height(x,y,measured_hull))
          corners << {'point_m'=>points[index], 'status'=>'estimated_parcel_corner'}
          index
        end
      end
      segments = boundary.each_with_index.map { |index,i| [index,boundary[(i+1)%boundary.length]] }
      source_boundary = Array(evidence['lot_boundary_m']).map { |row| [row['x'],row['y']] }
      transform = local_transform(source_boundary) unless source_boundary.empty?
      contours = []
      Array(evidence['contour_lines']).each do |contour|
        raise 'Contour coordinate frame is missing.' unless transform
        indices = contour['points'].map do |row|
          x,y = transform_xy(row['x'],row['y'],transform)
          lookup[key_for.call(x,y)]
        end
        raise 'A contour point is missing from the terrain controls.' if indices.any?(&:nil?)
        indices.each_cons(2) { |a,b| segments << [a,b] }
        contours << [contour,indices]
      end
      supports,continuations = boundary_continuations!(points,polygon,contours) { |x,y,rl| insert.call(x,y,rl) }
      segments.concat(continuations)
      triangles = TerrainMesh.triangulate(points)
      TerrainMesh.constrain!(triangles,points,segments)
      triangles.select! do |tri|
        centre = [0,1].map { |axis| tri.sum { |index| points[index][axis] }/3.0 }
        point_in_polygon?(centre,polygon)
      end
      used = triangles.flatten.uniq
      raise 'Terrain mesh omitted survey controls.' unless controls.all? { |x,y,_rl| used.include?(lookup[key_for.call(x,y)]) }
      area = triangles.sum { |a,b,c| TerrainMesh.cross(points[a],points[b],points[c])/2.0 }
      expected = polygon.each_with_index.sum { |a,i| b=polygon[(i+1)%polygon.length]; a[0]*b[1]-b[0]*a[1] }.abs/2.0
      raise 'Terrain mesh does not cover the surveyed parcel.' if (area-expected).abs > [expected*1.0e-8,1.0e-7].max
      edges = Hash.new(0)
      triangles.each { |tri| tri.each_with_index { |a,i| edges[[a,tri[(i+1)%3]].sort] += 1 } }
      raise 'Terrain mesh has overlapping triangle ownership.' if edges.values.any? { |count| count > 2 }
      edges.each do |(a,b),count|
        next unless count == 1
        on_boundary = polygon.each_with_index.any? do |p,i|
          q = polygon[(i+1)%polygon.length]
          [points[a],points[b]].all? do |v|
            TerrainMesh.cross(p,q,v).abs < 1.0e-8 &&
              v[0] >= [p[0],q[0]].min-1.0e-8 && v[0] <= [p[0],q[0]].max+1.0e-8 &&
              v[1] >= [p[1],q[1]].min-1.0e-8 && v[1] <= [p[1],q[1]].max+1.0e-8
          end
        end
        raise 'Terrain mesh contains an internal gap.' unless on_boundary
      end
      [points,triangles,supports,corners]
    end

    def boundary_continuations!(points, polygon, contours)
      supports = []; continuations = []
      contour_edges = contours.flat_map { |_row,indices| indices.each_cons(2).to_a }
      contours.each do |row,indices|
        next unless indices.length >= 2
        reach = indices.each_cons(2).map { |a,b| Math.hypot(points[b][0]-points[a][0],points[b][1]-points[a][1]) }.max
        Array(row['open_source_ends']).first(2).each_with_index do |allowed,end_index|
          next unless allowed == true
          index,previous = end_index == 0 ? indices.first(2) : indices.last(2).reverse
          start = points[index]; prior = points[previous]
          vx,vy = start[0]-prior[0],start[1]-prior[1]
          hits = polygon.each_with_index.filter_map do |a,i|
            b = polygon[(i+1)%polygon.length]; ex,ey = b[0]-a[0],b[1]-a[1]
            denominator = vx*ey-vy*ex
            next if denominator.abs < 1.0e-12
            dx,dy = a[0]-start[0],a[1]-start[1]
            t = (dx*ey-dy*ex)/denominator
            u = (dx*vy-dy*vx)/denominator
            next unless t.positive? && u >= 0 && u <= 1
            [Math.hypot(t*vx,t*vy),start[0]+t*vx,start[1]+t*vy]
          end
          hit = hits.min_by(&:first)
          next unless hit && hit[0] > BOUNDARY_EPS_M && hit[0] <= reach+BOUNDARY_EPS_M
          _distance,x,y = hit; finish = [x,y,start[2]]
          next if points.any? { |p| Math.hypot(p[0]-x,p[1]-y) <= 1.0e-7 }
          next if contour_edges.any? { |a,b| TerrainMesh.crossing?(start,finish,points[a],points[b]) }
          contradictory = points.any? do |p|
            (p[2]-start[2]).abs > 0.001 && boundary_projection(p[0],p[1],[start,finish])[0] <= BOUNDARY_EPS_M
          end
          next if contradictory
          count = points.length
          added = yield(x,y,start[2])
          next unless points.length == count+1
          contour_edges << [index,added]
          continuations << [index,added]
          supports << {'point_m'=>points[added], 'source_curve_index'=>row['source_curve_index'],
                       'source_end'=>end_index, 'extension_m'=>hit[0], 'status'=>'estimated_open_contour_extension'}
        end
      end
      [supports,continuations]
    end

    def build_overlay(model, tags, evidence, transform)
      vector_path = evidence['overlay_vectors_path'].to_s
      if File.file?(vector_path)
        vectors = JSON.parse(File.read(vector_path))
        raise 'Survey overlay vector source differs from its packet.' unless vectors['source'].to_s == evidence['source_pdf'].to_s
        width, height = vectors.fetch('page_points').map(&:to_f)
        scale_mm = evidence.fetch('page_width_m').to_f * 1000.0 / width
        group = model.entities.add_group
        group.name = 'SBG Registered Survey Drawing Overlay - Vector'
        group.layer = tags['SB_SITE_SURVEY_OVERLAY']
        ink = model.materials['SBG Survey Vector Black'] || model.materials.add('SBG Survey Vector Black')
        ink.color = Sketchup::Color.new(0, 0, 0)
        vectors.fetch('segments').each do |pair|
          points = pair.map { |x,y| Geom::Point3d.new((x*scale_mm).mm, ((height-y)*scale_mm).mm, 0) }
          edge = group.entities.add_line(*points)
          edge.material = ink if edge
        end
        group.set_attribute(D, 'site_role', 'survey_overlay')
        group.set_attribute(D, 'source_pdf', evidence['source_pdf'])
        group.set_attribute(D, 'survey_overlay_format', 'native_pdf_vectors')
        group.set_attribute(D, 'overlay_vectors_path', vector_path)
        group.set_attribute(D, 'clip_points_json', vectors['clip_points'].to_json)
        translation = Geom::Transformation.translation([(transform['tx']*1000).mm, (transform['ty']*1000).mm, (-50).mm])
        rotation = Geom::Transformation.rotation(ORIGIN, Z_AXIS, transform['angle'])
        group.transform!(translation * rotation)
        group.locked = true
        return group
      end
      raise 'Re-import the survey packet to create its registered vector overlay.'
    end

    def datum_rl_m(data, controls)
      evidence = data.dig('drawing_packets', 'survey', 'terrain_evidence') || {}
      source = evidence['model_z_zero_rl_m'].to_f
      source.positive? ? source : controls.map { |row| row[2] }.min.floor.to_f
    end

    def local_transform(polygon)
      longest = polygon.each_index.max_by do |index|
        Math.hypot(polygon[(index + 1) % polygon.length][0] - polygon[index][0], polygon[(index + 1) % polygon.length][1] - polygon[index][1])
      end
      start = polygon[longest]
      finish = polygon[(longest + 1) % polygon.length]
      angle = -Math.atan2(finish[1] - start[1], finish[0] - start[0])
      rotated = polygon.map { |x, y| rotate_xy(x, y, angle) }
      min_x = rotated.map(&:first).min
      min_y = rotated.map(&:last).min
      {'angle' => angle, 'tx' => -min_x, 'ty' => -min_y}
    end

    def transform_xy(x, y, transform)
      rx, ry = rotate_xy(x, y, transform['angle'])
      [rx + transform['tx'], ry + transform['ty']]
    end

    def rotate_xy(x, y, angle)
      cosine = Math.cos(angle)
      sine = Math.sin(angle)
      [(x * cosine) - (y * sine), (x * sine) + (y * cosine)]
    end

    def point(x_m, y_m, z_m)
      Geom::Point3d.new((x_m * 1000).mm, (y_m * 1000).mm, (z_m * 1000).mm)
    end

    def interpolate(x, y, controls)
      exact = controls.find { |cx, cy, _rl| ((cx - x)**2) + ((cy - y)**2) < 0.0001 }
      return exact[2] if exact
      weighted = 0.0
      weights = 0.0
      controls.each do |cx, cy, rl|
        distance_squared = ((cx - x)**2) + ((cy - y)**2)
        weight = 1.0 / [distance_squared, 0.04].max
        weighted += weight * rl
        weights += weight
      end
      weighted / weights
    end

    def scanline_intersections(polygon, y)
      values = []
      polygon.each_index do |index|
        x1, y1 = polygon[index]
        x2, y2 = polygon[(index + 1) % polygon.length]
        next if (y < [y1, y2].min) || (y > [y1, y2].max) || (y2 - y1).abs < 1.0e-9
        values << x1 + ((y - y1) * (x2 - x1) / (y2 - y1))
      end
      values.uniq { |value| value.round(6) }.sort
    end

    def point_in_polygon?(point_xy, polygon)
      x, y = point_xy
      return true if boundary_projection(x,y,polygon)[0] <= BOUNDARY_EPS_M
      inside = false
      previous = polygon.length - 1
      polygon.each_index do |current|
        xi, yi = polygon[current]
        xj, yj = polygon[previous]
        crosses = ((yi > y) != (yj > y)) && (x < ((xj - xi) * (y - yi) / ((yj - yi).nonzero? || 1.0e-12)) + xi)
        inside = !inside if crosses
        previous = current
      end
      inside
    end

    def boundary_projection(x,y,polygon)
      polygon.each_with_index.filter_map do |a,i|
        b = polygon[(i+1)%polygon.length]
        dx,dy = b[0]-a[0],b[1]-a[1]
        length2 = dx*dx+dy*dy
        next unless length2.positive?
        fraction = [[((x-a[0])*dx+(y-a[1])*dy)/length2,0.0].max,1.0].min
        px,py = a[0]+fraction*dx,a[1]+fraction*dy
        [Math.hypot(x-px,y-py),px,py]
      end.min_by(&:first)
    end
  end
end
