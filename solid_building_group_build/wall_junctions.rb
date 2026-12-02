# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Resolves junctions between independently editable SBG wall runs.
  # Continuous walls already mitre themselves; this module handles an internal
  # partition meeting an external lining and two external runs split only by a
  # floor-level change. Internal partitions remain separate editable parents,
  # but their generated layer paths are stopped/extended at the appropriate
  # host face so grouped walls do not overlap, gap, or get pulled off-axis.
  module WallJunctions
    extend self

    D = Generators::DICTIONARY
    ROLES = %i[outer finish frame_outer frame_inner inner].freeze
    END_TOLERANCE_MM = 1.0
    MAX_TRIM_MM = 500.0
    MAX_MITRE_MM = 1000.0

    # A common cut line, not a reversed list of layer names: zero-thickness
    # cavities duplicate boundaries and cannot be paired by list position.
    def mitre_layers(a,side_a,b,side_b)
      da=endpoint_direction(Generators.wall_points(a),side_a).normalize
      db=endpoint_direction(Generators.wall_points(b),side_b).normalize
      origin=endpoint(Generators.wall_points(a),side_a)
      na=endpoint(raw_path(a,:outer),side_a)-origin
      nb=endpoint(raw_path(b,:outer),side_b)-endpoint(Generators.wall_points(b),side_b)
      reverse=na.dot(db)*nb.dot(da)<0
      cuts=[:outer,:inner].map do |role|
        other=reverse ? (role==:outer ? :inner : :outer) : role
        p=endpoint(raw_path(a,role),side_a);q=endpoint(raw_path(b,other),side_b)
        intersection_xy(p,da,q,db,p.z)
      end
      raise 'Cannot calculate mitre cut.' if cuts.any?(&:nil?) || cuts[0].distance(cuts[1]).to_mm<0.01
      [[a,side_a,da],[b,side_b,db]].map do |wall,side,direction|
        ROLES.to_h do |role|
          p=endpoint(raw_path(wall,role),side)
          hit=intersection_xy(p,direction,cuts[0],cuts[1]-cuts[0],p.z)
          raise 'Mitre exceeds allowed reach.' unless hit && xy_distance_mm(hit,p)<=MAX_MITRE_MM
          [role.to_s,[hit.x.to_mm,hit.y.to_mm]]
        end
      end
    end

    def wall_groups(model)
      model.entities.grep(Sketchup::Group).select do |group|
        group.valid? && group.get_attribute(D, 'kind') == 'wall'
      end
    end

    def classification(wall)
      SegmentWalls.parameters(wall, 0)['classification']
    end

    def xy_distance_mm(a, b)
      Math.sqrt((a.x - b.x)**2 + (a.y - b.y)**2).to_mm
    end

    def intersection_xy(a, direction_a, b, direction_b, z)
      cross = direction_a.x * direction_b.y - direction_a.y * direction_b.x
      return nil if cross.abs < 1.0e-10
      dx = b.x - a.x
      dy = b.y - a.y
      t = (dx * direction_b.y - dy * direction_b.x) / cross
      Geom::Point3d.new(a.x + t * direction_a.x, a.y + t * direction_a.y, z)
    end

    def segment_parameter(point, a, b)
      direction = b - a
      denominator = direction.x**2 + direction.y**2
      return nil if denominator < 1.0e-12
      ((point.x - a.x) * direction.x + (point.y - a.y) * direction.y) / denominator
    end

    def compatible_scope?(a, b)
      unit_a = a.get_attribute(D, 'unit')
      unit_b = b.get_attribute(D, 'unit')
      storey_a = a.get_attribute(D, 'storey')
      storey_b = b.get_attribute(D, 'storey')
      return false if unit_a && unit_b && unit_a.to_s != unit_b.to_s
      return false if storey_a && storey_b && storey_a.to_s != storey_b.to_s
      (Generators.wall_points(a).first.z - Generators.wall_points(b).first.z).abs.to_mm < 300.0
    end

    def endpoint(path, side)
      side == 'start' ? path.first : path.last
    end

    def endpoint_direction(path, side)
      side == 'start' ? path[1] - path[0] : path[-2] - path[-1]
    end

    def raw_path(wall, role)
      SegmentWalls.path(wall, role, false)
    end

    def point_segment_distance_mm(point, a, b)
      parameter = segment_parameter(point, a, b)
      return Float::INFINITY unless parameter
      parameter = [[parameter, 0.0].max, 1.0].min
      projected = Geom::Point3d.new(
        a.x + parameter * (b.x - a.x),
        a.y + parameter * (b.y - a.y),
        point.z
      )
      xy_distance_mm(point, projected)
    end

    def endpoint_entries(walls)
      walls.flat_map do |wall|
        path = Generators.wall_points(wall)
        %w[start end].map do |side|
          [wall, side, endpoint(path, side), endpoint_direction(path, side).normalize]
        end
      end
    end

    def path_intersections(line_point, line_direction, host_path, end_allowance_mm = 0.0)
      host_path.each_cons(2).filter_map do |a, b|
        joint = intersection_xy(line_point, line_direction, a, b - a, line_point.z)
        next unless joint
        parameter = segment_parameter(joint, a, b)
        allowance = end_allowance_mm / a.distance(b).to_mm
        next unless parameter && parameter.between?(-allowance - 1.0e-8, 1.0 + allowance + 1.0e-8)
        travel = (joint - line_point).dot(line_direction.normalize).to_mm
        next if travel.abs > MAX_TRIM_MM
        [travel, joint]
      end
    end

    def face_for_approach(target, side, host, travel_sign)
      target_path = Generators.wall_points(target)
      point = endpoint(target_path, side)
      direction = endpoint_direction(target_path, side)
      %i[outer inner].filter_map do |role|
        candidates = path_intersections(point, direction, SegmentWalls.path(host, role), SegmentWalls.profile(target, 0)[:thickness].to_mm / 2.0 + 1.0)
        candidates.select! { |travel, _joint| travel_sign == :positive ? travel >= -0.5 : travel <= 0.5 }
        choice = candidates.min_by { |travel, _joint| travel.abs }
        choice && [choice[0].abs, role]
      end.min_by(&:first)&.last
    end

    def override_against_face(overrides, target, side, host, host_role, travel_sign)
      return unless host_role
      payload = (overrides[target][side] ||= {})
      ROLES.each do |role|
        target_path = raw_path(target, role)
        point = endpoint(target_path, side)
        direction = endpoint_direction(target_path, side)
        # At a T meeting a collinear pair, the host ends at its centreline.
        # Its face must span the branch's full thickness, not just its centre.
        host_path = classification(host) == 'external' ? SegmentWalls.path(host, host_role) : raw_path(host, host_role)
        candidates = path_intersections(point, direction, host_path, SegmentWalls.profile(target, 0)[:thickness].to_mm / 2.0 + 1.0)
        candidates.select! { |travel, _joint| travel_sign == :positive ? travel >= -0.5 : travel <= 0.5 }
        choice = candidates.min_by { |travel, _joint| travel.abs }
        next unless choice
        joint = choice[1]
        payload[role.to_s] = [joint.x.to_mm, joint.y.to_mm]
      end
    end

    def butt_into(overrides, target, side, host, host_role = nil)
      role = host_role || face_for_approach(target, side, host, :positive)
      override_against_face(overrides, target, side, host, role, :positive)
    end

    def extend_through(overrides, target, side, host)
      role = face_for_approach(target, side, host, :negative)
      override_against_face(overrides, target, side, host, role, :negative)
    end

    def external_endpoint_overrides(externals)
      overrides = Hash.new { |hash, wall| hash[wall] = {} }
      ends = externals.flat_map do |wall|
        path = raw_path(wall, :outer)
        %w[start end].map { |side| [wall, side, endpoint(path, side)] }
      end
      ends.combination(2) do |(wall_a, side_a, outer_a), (wall_b, side_b, outer_b)|
        next if wall_a == wall_b || !compatible_scope?(wall_a, wall_b)
        next unless xy_distance_mm(outer_a, outer_b) <= END_TOLERANCE_MM
        ROLES.each do |role|
          path_a = raw_path(wall_a, role)
          path_b = raw_path(wall_b, role)
          point_a = endpoint(path_a, side_a)
          point_b = endpoint(path_b, side_b)
          joint = intersection_xy(point_a, endpoint_direction(path_a, side_a), point_b, endpoint_direction(path_b, side_b), point_a.z)
          next unless joint
          next if xy_distance_mm(joint, point_a) > MAX_MITRE_MM || xy_distance_mm(joint, point_b) > MAX_MITRE_MM
          overrides[wall_a][side_a] ||= {}
          overrides[wall_b][side_b] ||= {}
          overrides[wall_a][side_a][role.to_s] = [joint.x.to_mm, joint.y.to_mm]
          overrides[wall_b][side_b][role.to_s] = [joint.x.to_mm, joint.y.to_mm]
        end
      end
      overrides
    end

    def endpoint_on_path?(point, path, interior_only: false)
      path.each_cons(2).any? do |a, b|
        parameter = segment_parameter(point, a, b)
        next false unless parameter
        range = interior_only ? (0.001..0.999) : (-0.001..1.001)
        range.cover?(parameter) && point_segment_distance_mm(point, a, b) <= END_TOLERANCE_MM
      end
    end

    def internal_endpoint_overrides(internals, externals)
      overrides = Hash.new { |hash, wall| hash[wall] = {} }
      entries = endpoint_entries(internals)

      # External junction: the source centreline stays on the approved outer
      # footprint. Generated internal-wall layers stop at the room-side lining.
      entries.each do |wall, side, point, _direction|
        choices = externals.filter_map do |candidate|
          next unless compatible_scope?(wall, candidate) && %i[outer inner].any?{|role| SegmentWalls.path(candidate,role).each_cons(2).any?{|a,b| point_segment_distance_mm(point,a,b)<=[SegmentWalls.profile(candidate,0)[:thickness].to_mm,150.0].max}}
          trial = Hash.new { |hash, key| hash[key] = {} }
          butt_into(trial, wall, side, candidate, :inner)
          payload = trial[wall][side]
          next unless payload && ROLES.all? { |role| payload.key?(role.to_s) }
          distance = payload.values.map { |x,y| xy_distance_mm(point, Geom::Point3d.new(x.mm,y.mm,point.z)) }.max
          [distance, payload]
        end
        choice = choices.min_by(&:first)
        overrides[wall][side] = choice.last if choice
      end

      # T junction: a branch endpoint on the middle of another internal wall
      # stops at the near lining; the host remains continuous.
      entries.each do |wall, side, point, _direction|
        next if overrides[wall].key?(side)
        host = internals.find do |candidate|
          candidate != wall && compatible_scope?(wall, candidate) &&
            endpoint_on_path?(point, Generators.wall_points(candidate), interior_only: true)
        end
        butt_into(overrides, wall, side, host) if host
      end

      # Endpoint clusters cover internal corners and straight continuations.
      # Prefer a collinear pair as the continuous host; otherwise one wall is
      # extended through the corner and the other is square-butted into it.
      clusters = []
      entries.each do |entry|
        cluster = clusters.find { |items| xy_distance_mm(items.first[2], entry[2]) <= END_TOLERANCE_MM }
        cluster ? cluster << entry : clusters << [entry]
      end
      clusters.select { |items| items.length > 1 }.each do |items|
        straight = items.combination(2).find { |a, b| a[3].dot(b[3]) < -0.999 }
        if straight
          host = straight.first[0]
          items.each do |wall, side, _point, direction|
            next if straight.any? { |entry| entry[0] == wall }
            next unless direction.dot(straight.first[3]).abs < 0.01
            butt_into(overrides, wall, side, host)
          end
          next
        end
        pair = items.combination(2).find { |a, b| a[3].dot(b[3]).abs < 0.01 }
        next unless pair
        a,b=pair
        next unless compatible_scope?(a[0],b[0])
        # Pair room-facing boundaries at an L corner, reversing layer order
        # when the two wall paths have opposite facing conventions.
        normal_a=endpoint(raw_path(a[0],:outer),a[1])-a[2]
        normal_b=endpoint(raw_path(b[0],:outer),b[1])-b[2]
        reverse=normal_a.dot(b[3])*normal_b.dot(a[3])<0
        layers_a,layers_b=mitre_layers(a[0],a[1],b[0],b[1])
        overrides[a[0]][a[1]]=layers_a
        overrides[b[0]][b[1]]=layers_b
      end
      overrides
    end

    def rebuild_with_openings(model, wall, old_lengths, old_outer = nil, preserve_unchanged: false, repair_host_links: true)
      new_outer = SegmentWalls.path(wall, :outer)
      new_lengths = new_outer.each_cons(2).map { |a, b| a.distance(b).to_mm }
      specs = Generators.wall_openings(wall).map do |spec|
        index = spec['segment_index'].to_i
        old_length = old_lengths.fetch(index)
        new_length = new_lengths.fetch(index)
        width = spec['width_mm'].to_f
        offset = spec['offset_mm'].to_f
        if old_outer
          direction=(old_outer[index+1]-old_outer[index]).normalize
          offset+=(old_outer[index]-new_outer[index]).dot(direction).to_mm
        end
        raise "The junction would move an opening outside #{wall.name}." if offset < -0.01
        offset=[offset,0.0].max
        raise "The junction would cut through an opening in #{wall.name}." if offset + width > new_length+0.01
        spec.merge('offset_mm' => offset)
      end
      objects = model.entities.grep(Sketchup::Group).select do |group|
        %w[door window].include?(group.get_attribute(D, 'kind')) && Generators.host_wall_for(model,group,repair:repair_host_links) == wall
      end
      raise "Opening schedule and assemblies disagree for #{wall.name}." unless objects.length == specs.length
      states = objects.to_h do |object|
        kind = object.get_attribute(D, 'kind')
        key = "#{kind}_spec_json"
        spec = JSON.parse(object.get_attribute(D, key, '{}'))
        [spec['id'], {
          object: object,
          hidden: object.hidden?,
          layer: object.layer,
          scene_visibility: model.pages.to_a.to_h { |page| [page, page.get_drawingelement_visibility(object)] },
          door_open: object.get_attribute(D, 'interaction_open', false),
          window_open: object.get_attribute(D, 'is_open', false),
          open_sashes: object.entities.grep(Sketchup::Group).select { |sash| sash.get_attribute(D, 'is_open', false) }.map { |sash| [sash.get_attribute(D, 'sash_index'), sash.get_attribute(D, 'band')] }
        }]
      end
      retained = specs.select do |spec|
        i=spec['segment_index'].to_i
        preserve_unchanged && old_outer &&
          old_outer[i].distance(new_outer[i]).to_mm<0.001 &&
          old_outer[i+1].distance(new_outer[i+1]).to_mm<0.001
      end
      # Cut every scheduled opening in one wall rebuild. Recreate only the
      # changed opening objects below without asking each object to rebuild the
      # same host wall again.
      wall.set_attribute(D, 'openings_json', specs.to_json)
      Generators.rebuild_wall(model, wall)
      specs.each do |spec|
        next if retained.include?(spec)
        state = states.fetch(spec['id'])
        generator = spec['kind'] == 'window' ? :insert_window : :insert_door
        replacement = Generators.public_send(
          generator, model, wall, spec['width_mm'], spec['height_mm'], spec['sill_mm'],
          segment_index: spec['segment_index'].to_i, offset_mm: spec['offset_mm'], options: spec.merge('skip_wall_rebuild' => true)
        )
        replacement.layer=state[:layer]
        replacement.name=state[:object].name
        replacement.hidden=state[:hidden]
        state[:scene_visibility].each do |page, visible|
          page.set_drawingelement_visibility(replacement, visible)
        end
        model.entities.erase_entities(state[:object])
        if spec['kind'] == 'door' && state[:door_open]
          InteractionUpgrade.toggle(model, replacement)
        elsif spec['kind'] == 'window'
          if state[:window_open]
            WindowSashes.toggle(replacement)
          else
            replacement.entities.grep(Sketchup::Group).each do |sash|
              next unless sash.get_attribute(D, 'operation') == 'awning'
              next unless state[:open_sashes].include?([sash.get_attribute(D, 'sash_index'), sash.get_attribute(D, 'band')])
              WindowSashes.toggle(replacement, sash)
            end
          end
        end
      end
      wall
    end

    def resolve(model, rebuild: true)
      walls = wall_groups(model)
      externals = walls.select { |wall| classification(wall) == 'external' }
      internals = walls.select { |wall| classification(wall) == 'internal' }
      overrides = external_endpoint_overrides(externals)
      externals.each do |wall|
        payload = overrides[wall] || {}
        previous = wall.get_attribute(D, 'junction_role_overrides_json', '{}')
        apply_junction(model,wall,payload,rebuild)
      end
      internal_overrides = internal_endpoint_overrides(internals, externals)
      internals.each do |wall|
        payload = internal_overrides[wall] || {}
        previous = wall.get_attribute(D, 'junction_role_overrides_json', '{}')
        apply_junction(model,wall,payload,rebuild)
      end
      TraceSetup.refresh_adjacent_outlines(model) if rebuild && defined?(TraceSetup)
      {
        external_wall_joins: overrides.values.count { |value| !value.empty? },
        internal_wall_junctions: internal_overrides.values.count { |value| !value.empty? }
      }
    end

    def apply_junction(model,wall,payload,rebuild,preserve_unchanged: false)
      old=SegmentWalls.path(wall,:outer)
      previous=wall.get_attribute(D,'junction_role_overrides_json','{}')
      wall.set_attribute(D,'junction_role_overrides_json',payload.to_json)
      return unless rebuild && (previous!=payload.to_json || wall.get_attribute(D,'junction_geometry_version',0)<2)
      if Generators.wall_openings(wall).empty?
        Generators.rebuild_wall(model,wall)
      else
        rebuild_with_openings(model,wall,old.each_cons(2).map{|a,b|a.distance(b).to_mm},old,preserve_unchanged: preserve_unchanged)
      end
      wall.set_attribute(D,'junction_geometry_version',2)
    end
  end
end
