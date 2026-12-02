# frozen_string_literal: true

module SolidBuildingGroupBuild
  module WallCeilingFit
    D = Generators::DICTIONARY
    LABEL = 'Fit selected walls to ceiling'
    module_function

    def internal?(wall)
      points = Generators.wall_points(wall)
      points.length > 1 && (0...points.length - 1).all? do |index|
        SegmentWalls.parameters(wall, index)['classification'] == 'internal'
      end
    end

    def upper_spans(model, wall, clicked)
      context = BuildingContext.inherited(model, wall)
      raise 'The wall needs an assigned level.' if context['level_id'].to_s.empty?
      paths = %i[outer inner].map { |role| SegmentWalls.path(wall, role) }
      side = paths.each_index.min_by do |index|
        paths[index].each_cons(2).map { |a, b| clicked.distance_to_line([a, b]) }.min
      end
      ceilings = model.entities.grep(Sketchup::Group).filter_map do |group|
        raw = group.get_attribute(D, 'ceiling_spec_json')
        next unless raw && group.transformation.identity?
        spec = JSON.parse(raw)
        spec if %w[level_id unit_id].all? { |key| spec[key].to_s == context[key].to_s }
      end
      paths[side].each_cons(2).with_index.flat_map do |(start, finish), index|
        run = finish - start
        outward = Geom::Vector3d.new(-run.y, run.x, 0).normalize
        outward.reverse! if outward.dot(start - paths[1 - side][index]) < 0
        minimum_span = 3 * SegmentWalls.parameters(wall, index).fetch('stud_width_mm', 45).to_f
        spans = [20, 40].lazy.map do |offset|
          line = [start, finish].map { |point| point.offset(outward, offset.mm).to_a.first(2).map(&:to_mm) }
          ceilings.flat_map do |spec|
            SkillionWallInfills.intervals(*line, spec.fetch('points_mm')).map { |lo, hi| [lo, hi, spec] }
          end
        end.find { |matches| matches.any? { |lo, hi, _| (hi - lo) * run.length.to_mm >= minimum_span } } || []
        spans.filter_map do |lo, hi, spec|
          next unless spec['raked_vertices_mm']
          next if (hi - lo) * run.length.to_mm < minimum_span
          raise 'The raked ceiling has an opening that needs review.' if %w[zone_openings stair_openings].any? { |key| Array(spec[key]).any? }
          if spans.any? { |other_lo, other_hi, other| other != spec && [hi, other_hi].min - [lo, other_lo].max > 1e-6 }
            raise 'Two ceilings overlap the selected wall face. Review the ceiling layout first.'
          end
          # Use the parent wall's junction cuts when the traced ceiling stops
          # just shy of an end. Keep the raw span for the existing infill key.
          from = lo * run.length.to_mm <= 40 && spans.none? { |a, b, other| other != spec && [lo, b].min > a } ? 0.0 : lo
          to = (1 - hi) * run.length.to_mm <= 40 && spans.none? { |a, b, other| other != spec && b > [hi, a].max } ? 1.0 : hi
          { index: index, side: side, lo: lo, hi: hi, from: from, to: to, ceiling: spec }
        end
      end
    end

    def plan(model, wall, clicked)
      raise 'Select an internal framed wall.' unless internal?(wall) && Generators.wall_container_axes_valid?(wall)
      openings = Generators.wall_openings(wall)
      context = BuildingContext.inherited(model, wall)
      raise 'The wall needs an assigned level.' if context['level_id'].to_s.empty?
      ceilings = model.entities.grep(Sketchup::Group).filter_map do |group|
        raw = group.get_attribute(D, 'ceiling_spec_json')
        next unless raw && group.transformation.identity?
        spec = JSON.parse(raw)
        spec if %w[level_id unit_id].all? { |key| spec[key].to_s == context[key].to_s }
      end
      outer = SegmentWalls.path(wall, :outer)
      inner = SegmentWalls.path(wall, :inner)
      side = [outer, inner].each_with_index.min_by do |path, _|
        path.each_cons(2).map { |a, b| clicked.distance_to_line([a, b]) }.min
      end.last
      preview = []
      records = SegmentWalls.records(wall)
      outer.each_cons(2).with_index do |(a, b), index|
        parameters = SegmentWalls.parameters(wall, index)
        raise 'Only standard framed wall segments can be fitted.' if SegmentWalls.profile(wall, index)[:masonry_leaves_mm] ||
          parameters.fetch('top_profile', 'standard') != 'standard'
        faces = [[a, b], inner[index, 2]]
        planes = faces.each_with_index.map do |(start, finish), face|
          other = faces[1 - face]
          run = finish - start
          outward = Geom::Vector3d.new(-run.y, run.x, 0).normalize
          outward.reverse! if outward.dot(start - other[0]) < 0
          length = start.distance(finish).to_mm
          probes = [2, 20].map do |offset|
            line = [start, finish].map { |point| point.offset(outward, offset.mm).to_a.first(2).map(&:to_mm) }
            ceilings.filter_map do |spec|
              intervals = SkillionWallInfills.intervals(*line, spec.fetch('points_mm'))
              [spec, intervals] unless intervals.empty?
            end
          end
          primary = probes.map do |coverage|
            coverage.select do |_, intervals|
              intervals.any? { |lo, hi| lo * length <= 120 && (1 - hi) * length <= 120 && hi - lo >= 0.9 }
            end
          end.find { |matches| !matches.empty? } || []
          raise "Wall segment #{index + 1}, face #{face + 1} needs continuous ceiling coverage." unless primary.one?
          spec = primary.first.first
          conflicting = probes.flatten(1).any? do |candidate, _|
            candidate != spec && (candidate['raked_vertices_mm'] || spec['raked_vertices_mm'] ||
              (candidate.fetch('top_mm') - candidate.fetch('thickness_mm', 10) -
                spec.fetch('top_mm') + spec.fetch('thickness_mm', 10)).abs > 0.01)
          end
          raise "Wall segment #{index + 1}, face #{face + 1} crosses different ceiling heights." if conflicting
          raise 'Ceilings with openings need a separate fit check.' if %w[zone_openings stair_openings].any? { |key| Array(spec[key]).any? }
          vertices = spec['raked_vertices_mm'] || spec.fetch('points_mm').map { |x, y| [x, y, spec.fetch('top_mm')] }
          points = vertices.map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
          normal = Geom.fit_plane_to_points(points).first(3)
          normal = Geom::Vector3d.new(normal).normalize
          normal.reverse! if normal.z < 0
          inverse = wall.transformation.inverse
          local = points.map { |point| point.offset(normal, -spec.fetch('thickness_mm', 10).mm).transform(inverse) }
          nx, ny, nz, distance = Geom.fit_plane_to_points(local)
          raise 'The ceiling has no usable underside.' if nz.abs < 1e-8
          [-nx / nz, -ny / nz, -distance.to_mm / nz - parameters.fetch('floor_base_offset_mm', 0).to_f]
        end
        frame = planes.fetch(side)
        segment_openings = openings.select { |opening| opening['segment_index'].to_i == index }
        unless segment_openings.empty?
          head = segment_openings.map { |opening| opening['sill_mm'].to_f + opening['height_mm'].to_f }.max
          clearance = (parameters.fetch('top_plate_count', 2).to_i + 2) * parameters.fetch('stud_width_mm', 45).to_f
          corners = faces.flatten.map { |point| point.transform(wall.transformation.inverse) }
          minimum = ([frame] + planes).product(corners).map { |plane, point| Generators.ceiling_fit_height(plane, point).to_mm }.min
          raise 'The ceiling fit would cut into an opening or its framing.' if minimum <= head + clearance
        end
        faces.zip(planes).each do |points, plane|
          preview << points.map do |point|
            local = point.transform(wall.transformation.inverse)
            height = Generators.ceiling_fit_height(plane, local) + parameters.fetch('floor_base_offset_mm', 0).to_f.mm
            local.offset(Z_AXIS, height).transform(wall.transformation)
          end
        end
        records[index.to_s] = parameters.merge('ceiling_fit'=>{'frame'=>frame, 'outer'=>planes[0], 'inner'=>planes[1]})
      end
      [records, preview]
    end

    def plan_upper(model, wall, clicked)
      raise 'Select an internal framed wall.' unless internal?(wall) && Generators.wall_container_axes_valid?(wall)
      spans = upper_spans(model, wall, clicked)
      raise 'No raked ceiling meets the selected face.' if spans.empty?
      centre = Generators.wall_points(wall)
      paths = %i[outer inner].map { |role| SegmentWalls.path(wall, role) }
      spans.map do |span|
        i, side, lo, hi, from, to, spec = span.values_at(:index, :side, :lo, :hi, :from, :to, :ceiling)
        values = SegmentWalls.parameters(wall, i)
        if SegmentWalls.profile(wall, i)[:masonry_leaves_mm] || values.fetch('top_profile', 'standard') != 'standard' || values['ceiling_fit']
          raise 'Restore the existing wall to a standard framed top before adding infill.'
        end
        base = centre[i].z + (values.fetch('wall_height_mm').to_f + values.fetch('floor_base_offset_mm', 0).to_f).mm
        interpolate = lambda do |path, fraction|
          point = Geom.linear_combination(1.0 - fraction, path[i], fraction, path[i + 1])
          Geom::Point3d.new(point.x, point.y, base)
        end
        endpoints = [from, to].map { |fraction| interpolate.call(centre, fraction) }
        transform = Generators.wall_transform_from_world_points(endpoints)
        inverse = transform.inverse
        footprint = [interpolate.call(paths[0], from), interpolate.call(paths[0], to),
                     interpolate.call(paths[1], to), interpolate.call(paths[1], from)]
        ceiling = spec.fetch('raked_vertices_mm').map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
        normal = Geom::Vector3d.new(Geom.fit_plane_to_points(ceiling).first(3)).normalize
        normal.reverse! if normal.z < 0
        local = ceiling.map { |point| point.offset(normal, -spec.fetch('thickness_mm', 10).mm).transform(inverse) }
        nx, ny, nz, distance = Geom.fit_plane_to_points(local)
        raise 'The ceiling has no usable underside.' if nz.abs < 1e-8
        plane = [-distance.to_mm / nz, -nx / nz, -ny / nz]
        height = ->(point) { p = point.transform(inverse); plane[0] + plane[1] * p.x.to_mm + plane[2] * p.y.to_mm }
        raise 'The rake crosses below the existing top plate.' if footprint.any? { |point| height.call(point) <= 0 }
        record = {'plane_mm'=>plane, 'heights_mm'=>endpoints.map(&height),
                  'footprint_mm'=>footprint.map { |point| point.transform(inverse).to_a.map(&:to_mm) },
                  'original_thickness_mm'=>values.fetch('overall_thickness_mm'),
                  'original_inner_lining_mm'=>values['internal_lining_mm'], 'ceiling_lining_side'=>side,
                  'parent_pid'=>wall.persistent_id, 'marked_return_cut'=>true}
        preview = footprint.map { |point| point.offset(Z_AXIS, height.call(point).mm) }
        [i, lo, hi, transform, endpoints, values, record, preview]
      end
    end

    def join_upper_plans(model, plans)
      neighbours = model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.get_attribute(D, 'ceiling_infill_key')
        spec = JSON.parse(group.get_attribute(D, 'roof_infill_json'))
        next if plans.keys.any? { |wall| wall.persistent_id == spec['parent_pid'] }
        [spec['parent_pid'], spec.fetch('footprint_mm').map { |xyz| group.transformation * Geom::Point3d.new(xyz.map(&:mm)) }]
      end
      footprints = plans.flat_map do |wall, parts|
        parts.map { |part| [wall.persistent_id, part[6].fetch('footprint_mm').map { |xyz| part[3] * Geom::Point3d.new(xyz.map(&:mm)) }] }
      end
      plans.each do |wall, parts|
        parts.each do |part|
          transform, spec = part.values_at(3, 6)
          points = spec.fetch('footprint_mm').map { |xyz| transform * Geom::Point3d.new(xyz.map(&:mm)) }
          [[0, 3, 1, 2], [1, 2, 0, 3]].each do |a, b, c, d|
            next if (footprints + neighbours).any? do |parent, polygon|
              parent != wall.persistent_id && [points[a], points[b]].all? { |point| polygon.any? { |corner| point.distance(corner) < 1.mm } }
            end
            candidates = (footprints + neighbours).flat_map do |parent, polygon|
              next [] if parent == wall.persistent_id || (polygon.first.z - points[a].z).abs > 1.mm
              polygon.each_index.filter_map do |index|
                edge = [polygon[index], polygon[(index + 1) % polygon.size]].map { |p| Geom::Point3d.new(p.x, p.y, points[a].z) }
                first = Geom.intersect_line_line([points[a], points[c]], edge)
                last = Geom.intersect_line_line([points[b], points[d]], edge)
                next unless first && last
                distance = [first.distance(points[a]), last.distance(points[b])].max
                next if distance > 65.mm
                next unless [first, last].any? { |p| p.distance(edge[0]) + p.distance(edge[1]) <= edge[0].distance(edge[1]) + 1.mm }
                [distance, first, last]
              end
            end
            next if candidates.empty?
            _, points[a], points[b] = candidates.min_by(&:first)
          end
          local = points.map { |point| point.transform(transform.inverse) }
          spec['footprint_mm'] = local.map { |point| point.to_a.map(&:to_mm) }
          intercept, dx, dy = spec.fetch('plane_mm')
          part[-1] = local.map { |point| transform * point.offset(Z_AXIS, (intercept + dx * point.x.to_mm + dy * point.y.to_mm).mm) }
        end
      end
      plans
    end

    def build_upper(model, parent, plan)
      index, lo, hi, transform, endpoints, values, record, = plan
      key = [parent.persistent_id, index, lo.round(6), hi.round(6)].join(':')
      wall = model.entities.grep(Sketchup::Group).find { |group| group.get_attribute(D, 'ceiling_infill_key') == key }
      wall ||= model.entities.add_group
      wall.name = "Ceiling-fitted infill — #{parent.name}"
      wall.transformation = transform
      wall.layer = parent.layer
      attrs = {'kind'=>'wall', 'profile'=>values.fetch('profile_name'),
               'external_side'=>parent.get_attribute(D, 'external_side'),
               'centreline_mm'=>endpoints.map { |point| point.transform(transform.inverse).to_a.map(&:to_mm) }.to_json,
               'container_transform_json'=>transform.to_a.to_json, 'openings_json'=>'[]',
               'wall_parameters_json'=>values.merge('wall_height_mm'=>record['heights_mm'].max, 'floor_base_offset_mm'=>0).to_json,
               'ceiling_infill_key'=>key, 'roof_infill_json'=>record.to_json}
      attrs.each { |name, value| wall.set_attribute(D, name, value) }
      BuildingContext.stamp(wall, BuildingContext.inherited(model, parent))
      SkillionWallInfills.build(model, wall)
      assign_structure_visibility(model, wall)
      wall
    end

    def assign_structure_visibility(model, wall)
      context = BuildingContext.inherited(model, wall)
      levels = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')).fetch('levels', [])
      index = levels.sort_by { |level| level['rl_mm'].to_f }.index { |level| level['id'].to_s == context['level_id'].to_s }
      return if index.nil?
      model.pages.each do |page|
        key = page.get_attribute(D, 'scene_key').to_s
        next unless key.match?(/\A(?:structure(?:_\d+|_no_roof)?|roof_structure|bearers_joists)\z/)
        page.set_drawingelement_visibility(wall, key == "structure_#{index}")
      end
    end

    class Tool
      def initialize(wall = nil, point = nil)
        @model = Sketchup.active_model
        @walls = wall ? {wall => point} : {}
        @faces = {}
      end

      def activate
        Sketchup.status_text = 'Click more internal wall faces, then press Enter to preview the ceiling fit.'
      end

      def onLButtonDown(_flags, x, y, view)
        picker = view.pick_helper
        picker.do_pick(x, y)
        wall = Array(picker.path_at(0)).find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'wall' }
        return unless wall && WallCeilingFit.internal?(wall)
        input = Sketchup::InputPoint.new
        input.pick(view, x, y)
        return unless input.valid?
        face = Array(picker.path_at(0)).reverse.find { |item| item.is_a?(Sketchup::Face) }
        return unless face
        transform = picker.transformation_at(0)
        return if ToolPalette::Picker.new('').horizontal_face?(face, transform)
        @walls[wall] = input.position.clone
        (@faces ||= {})[wall] = [face, transform]
        @plans = nil
        view.invalidate
      end

      def draw(view)
        view.drawing_color = Sketchup::Color.new(0, 190, 220)
        view.line_width = 4
        @walls.each do |wall, point|
          next unless wall.valid?
          face, transform = @faces&.[](wall)
          if face&.valid?
            ToolPalette::Picker.new('').draw_face(view, face, transform)
          else
            paths = %i[outer inner].map { |role| SegmentWalls.path(wall, role) }
            path = paths.min_by { |candidate| candidate.each_cons(2).map { |a, b| point.distance_to_line([a, b]) }.min }
            path.each_cons(2).with_index do |(a, b), index|
              height = SegmentWalls.parameters(wall, index).fetch('wall_height_mm').to_f.mm
              polygon = [a, b, b.offset(Z_AXIS, height), a.offset(Z_AXIS, height)]
              view.drawing_color = Sketchup::Color.new(0, 190, 220, 90)
              view.draw(GL_QUADS, polygon)
              view.drawing_color = Sketchup::Color.new(0, 190, 220)
              view.draw(GL_LINE_LOOP, polygon)
            end
          end
        end
        @plans&.each_value { |plans| plans.each { |plan| view.draw(GL_LINE_LOOP, plan.last) } }
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && !@walls.empty?
        unless @plans
          @plans = WallCeilingFit.join_upper_plans(@model, @walls.to_h { |wall, point| [wall, WallCeilingFit.plan_upper(@model, wall, point)] })
          Sketchup.status_text = 'Check the ceiling fit preview. Press Enter again to apply, or Escape to cancel.'
          view.invalidate
          return true
        end
        plans = WallCeilingFit.join_upper_plans(@model, @walls.to_h { |wall, point| [wall, WallCeilingFit.plan_upper(@model, wall, point)] })
        SolidBuildingGroupBuild.with_operation('Fit walls to ceiling') do
          plans.each do |wall, parts|
            parts.each { |part| WallCeilingFit.build_upper(@model, wall, part) }
          end
        end
        @model.select_tool(nil)
        true
      rescue StandardError => error
        @plans = nil
        UI.messagebox(error.message)
        true
      end
    end
  end
end
