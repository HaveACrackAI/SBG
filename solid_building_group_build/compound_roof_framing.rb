# frozen_string_literal: true
require_relative 'roof_truss_blocks'
require_relative 'roof_fit_diagnostics'
require_relative 'roof_junction_infill'

module SolidBuildingGroupBuild
  # Preliminary compound framing generated from the verified roof skeleton.
  # It supports modelling and quantity review only; engineering remains required.
  module CompoundRoofFraming
    extend self

    D = Generators::DICTIONARY

    def build(model, roof, parameters, network)
      CompoundRoofDetails.build_insert_battens(model,roof,parameters) unless Array(parameters['resolved_insert_gables']).empty?
      if parameters['layer_stack']
        surface=CompoundRoof.layer_surface_parameters(parameters)
        lift=surface.fetch('_layer_surface_lift_mm')
        parameters=CompoundRoof.layer_reference_parameters(surface)
        network=network.transform_values{|segments|segments.map{|segment|segment.map{|x,y,z|[x,y,z-lift]}}}
        parameters=parameters.merge('show_blanket'=>true,'show_battens'=>true)
      end
      root = roof.entities.add_group
      construction = parameters.fetch('construction', 'Trussed')
      root.name = "Compound roof framing — #{construction}"
      root.layer = model.layers['SB_ROOF_FRAMING'] || model.layers.add('SB_ROOF_FRAMING')
      # Resolve every generated section through the same size-labelled SBG
      # timber library used by wall framing.  The callable is evaluated by
      # member/plumb_member for the actual width and depth of each piece.
      selected=parameters['roof_framing_material_id'] && ProjectLibrary.material_records.find { |row| row['id']==parameters['roof_framing_material_id'] }
      primary_depth=parameters.fetch(construction=='Trussed' ? 'truss_chord_depth_mm' : 'rafter_depth_mm',construction=='Trussed' ? 140.0 : 190.0)
      material = lambda do |width,depth|
        if selected && (Float(width)-Float(parameters.fetch('member_width_mm',45.0))).abs<0.001 && (Float(depth)-Float(primary_depth)).abs<0.001
          Catalogue.library_material(model,selected['id'],selected['name'],[186,151,105])
        else
          roof_timber_material(model,width,depth)
        end
      end
      skeleton_count = construction == 'Conventional — cut on site' ?
        build_skeleton(root, parameters, network, construction, material) : 0
      frame_count = if construction == 'Conventional — cut on site'
        build_common_rafters(root, parameters, material) +
          build_internal_ridge_jack_rafters(root, parameters, network, material)
      else
        build_trusses(root, parameters, network, material)
      end
      profile_cuts = construction.start_with?('Trussed') ? finish_junction_receiver_profiles(root, parameters, network) : 0
      root.set_attribute(D, 'junction_receiver_profile_cut_count', profile_cuts) if profile_cuts.positive?
      if construction.start_with?('Trussed') && Array(parameters['insert_gables']).empty? &&
         !root.get_attribute(D, 'truss_block_plan_json') && connected_high_hip_junction?(parameters, network)
        frame_count += RoofJunctionInfill.build(root, parameters, network, material)
      end
      verge_parameters=CompoundRoof.gable_support_parameters(parameters,network)
      # Main-member selection must not enlarge the accepted secondary verge section.
      if construction=='Trussed' && parameters['truss_verge_depth_mm']
        verge_parameters=verge_parameters.merge('truss_chord_depth_mm'=>parameters['truss_verge_depth_mm'])
      end
      outrigger_count = build_gable_outriggers(root, verge_parameters, network, construction, material)
      ceiling_joist_count = construction == 'Conventional — cut on site' ?
        build_ceiling_joists(root, parameters, material) : 0
      trimmed_member_count = trim_front_insert_framing(root, parameters, material)
      if construction.start_with?('Trussed')
        RoofTrussBlocks.finish_full_gable_ridge_profiles(self,root)
        frame_count+=RoofTrussBlocks.finish_insert_battens(self,roof,root,parameters,material)
        RoofTrussBlocks.finish_full_gable_cladding(self,roof,root,parameters)
        RoofTrussBlocks.finish_insert_gable_cladding(self,roof,root,parameters)
      end
      if construction == 'Conventional — cut on site'
        finish_conventional_rafters(root, parameters, material)
        frame_count -= finish_conventional_verges(root, parameters, material)
      end
      root.set_attribute(D, 'role', 'roof_framing')
      root.set_attribute(D, 'construction', construction)
      root.set_attribute(D, 'primary_member_count', skeleton_count)
      root.set_attribute(D, 'roof_zone_count', Array(network['ridge']).length)
      if construction.start_with?('Trussed')
        families = root.entities.grep(Sketchup::Group).each_with_object(Hash.new(0)) do |group, counts|
          layout = group.get_attribute(D, 'layout')
          counts[layout] += 1 if layout
        end
        block_plan = root.get_attribute(D,'truss_block_plan_json')
        families = RoofTrussBlocks.family_counts(root,D) if block_plan
        root.set_attribute(D, 'truss_junction_design', 'manufacturer_required')
        root.set_attribute(D, 'truss_layout_version', 3)
        root.set_attribute(D, 'truss_solver', block_plan ? 'complete_blocks_with_valley_overbuilds' : 'ordered_structural_bays')
        root.set_attribute(D, 'truss_family_counts_json', families.to_json)
      end
      root.set_attribute(D, 'front_insert_trimmed_member_count', trimmed_member_count)
      record_fit_diagnostics(root) if construction.start_with?('Trussed')
      begin
        coverage = plan_coverage_report(root, parameters)
      rescue RuntimeError => error
        raise unless construction.start_with?('Trussed') && error.message == 'No framing edges were generated for coverage validation'
        raise "#{error.message}. #{fit_summary(root)}"
      end
      root.set_attribute(D, 'coverage_max_gap_mm', coverage[:max_gap_mm])
      root.set_attribute(D, 'coverage_sample_count', coverage[:sample_count])
      root.set_attribute(D, 'coverage_worst_point_json', coverage[:worst_point].to_json)
      root.set_attribute(D, 'coverage_threshold_mm', coverage[:threshold_mm])
      root.set_attribute(D, 'coverage_passed', coverage[:passed])
      root.set_attribute(D, construction.start_with?('Trussed') ? 'truss_count' : 'common_rafter_count', frame_count)
      root.set_attribute(D, 'gable_outrigger_count', outrigger_count)
      root.set_attribute(D, 'ceiling_joist_count', ceiling_joist_count)
      root.set_attribute(D, 'requires_engineering_review', true)
      root.set_attribute(D, 'scope', 'Preliminary member layout and quantities only; spans, truss design, girders, supports, connections, bracing and tie-downs require engineering')
      root
    end

    def fit_summary(root, generation: false)
      return '' if root.get_attribute(D, 'construction', '').start_with?('Conventional')
      raw = root.get_attribute(D, 'fit_diagnostics_json')
      RoofFitDiagnostics.summary(raw && JSON.parse(raw), generation: generation)
    rescue JSON::ParserError, TypeError
      RoofFitDiagnostics.summary(nil, generation: generation)
    end

    def record_fit_skip(root, name, guard, available, required)
      rows = JSON.parse(root.get_attribute(D, 'fit_skipped_depth_guards_json', '[]'))
      rows << { 'name' => name, 'guard' => guard, 'available_mm' => available, 'required_mm' => required }
      root.set_attribute(D, 'fit_skipped_depth_guards_json', rows.to_json)
    end

    def record_fit_diagnostics(root)
      rows = []
      skipped = []
      candidates = 0
      trimmed = root.get_attribute(D, 'front_insert_trimmed_member_count', 0).to_i > 0
      visit = lambda do |parent|
        skipped.concat(JSON.parse(parent.get_attribute(D, 'fit_skipped_depth_guards_json', '[]')))
        parent.entities.grep(Sketchup::Group).each do |group|
          if group.get_attribute(D, 'role') == 'roof_truss'
            candidates += 1
            parts = group.entities.grep(Sketchup::Group)
            if parts.any? { |part| %w[section_boundary outer_truss_profile junction_receiver_fit].include?(part.get_attribute(D, 'end_cut')) }
              trimmed = true
              next
            end
            read = lambda do |part|
              coordinates = part.get_attribute(D, 'member_coordinates_json')
              section = part.get_attribute(D, 'section_mm')
              coordinates && section && { points: JSON.parse(coordinates), depth: Float(section.first) }
            end
            tops = parts.select { |part| part.name.match?(/top chord/i) }.map { |part| read.call(part) }.compact
            horizontal = parts.find { |part| part.name.match?(/horizontal top chord/i) }
            tops = [read.call(horizontal)].compact if horizontal
            bottom = parts.find { |part| part.name.match?(/bottom chord/i) }
            row = RoofFitDiagnostics.assess(group.name, tops, bottom && read.call(bottom))
            rows << row if row
          end
          visit.call(group)
        end
      end
      visit.call(root)
      report = RoofFitDiagnostics.report(rows, skipped, candidates)
      # Trimmed solids may retain their original member-coordinate metadata.
      report['trimmed_regions_unassessed'] = trimmed
      root.set_attribute(D, 'fit_diagnostics_json', report.to_json)
    end

    def build_ceiling_joists(root, parameters, material)
      polygons = Array(parameters['front_insert_ceiling_polygons_mm'])
      return 0 if polygons.empty?
      spacing = Float(parameters.fetch('ceiling_joist_spacing_mm', parameters.fetch('frame_spacing_mm', 600.0)))
      width = Float(parameters.fetch('ceiling_joist_width_mm', 45.0))
      depth = Float(parameters.fetch('ceiling_joist_depth_mm', 140.0))
      raise 'Ceiling-joist spacing must be 300–1200mm' unless spacing.between?(300, 1200)
      raise 'Ceiling-joist section must be 35–300mm' unless width.between?(35, 90) && depth.between?(70, 300)
      base_z = Float(Array(parameters.fetch('perimeter_mm')).first.fetch(2))
      ceiling_z = Float(parameters.fetch('front_insert_ceiling_level_mm',
        base_z - Float(parameters.fetch('fascia_depth_mm', 180.0))))
      centre_z = ceiling_z + depth / 2.0
      count = 0
      polygons.each_with_index do |record, polygon_index|
        polygon = Array(record['points_mm'] || record[:points_mm]).map do |point|
          [Float(point[0]), Float(point[1])]
        end
        next if polygon.length < 3
        xs = polygon.map(&:first)
        ys = polygon.map(&:last)
        span_x = xs.max - xs.min
        span_y = ys.max - ys.min
        axis = span_x <= span_y ? :x : :y
        station_min, station_max = axis == :x ? [ys.min, ys.max] : [xs.min, xs.max]
        stations = station_distances(station_max - station_min, spacing, 100.0).map { |value| station_min + value }
        stations.each do |station|
          intersections = polygon_scanline_intersections(polygon, axis, station)
          intersections.each_slice(2) do |first_value, second_value|
            next unless second_value && second_value - first_value > 100.0
            coordinates = axis == :x ?
              [[first_value, station, centre_z], [second_value, station, centre_z]] :
              [[station, first_value, centre_z], [station, second_value, centre_z]]
            joist = member(root, "Porch ceiling joist #{polygon_index + 1}:#{count + 1}", coordinates,
              width, depth, material, root.layer)
            next unless joist
            joist.set_attribute(D, 'role', 'ceiling_joist')
            count += 1
          end
        end
      end
      count
    end

    def polygon_scanline_intersections(polygon, axis, station)
      values = []
      polygon.each_with_index do |first, index|
        second = polygon[(index + 1) % polygon.length]
        fixed_first = axis == :x ? first[1] : first[0]
        fixed_second = axis == :x ? second[1] : second[0]
        next if (fixed_first - fixed_second).abs <= 1.0e-6
        next unless station >= [fixed_first, fixed_second].min && station < [fixed_first, fixed_second].max
        fraction = (station - fixed_first) / (fixed_second - fixed_first)
        variable_first = axis == :x ? first[0] : first[1]
        variable_second = axis == :x ? second[0] : second[1]
        values << variable_first + (variable_second - variable_first) * fraction
      end
      values.sort
    end

    # A valid-solid count cannot detect an omitted truss bay. Sample the whole
    # roof footprint in plan and measure every sample to the nearest generated
    # framing edge. This catches large empty pockets independently of truss
    # family names or the number of members produced.
    def plan_coverage_report(root, parameters)
      perimeter = perimeter_points(parameters)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      sample_step = [spacing / 2.0, 300.0].min
      # This is a radial plan-distance audit, not perpendicular truss spacing.
      # Diagonal hip/valley pockets can legitimately measure farther than the
      # nominated centres, while a full omitted bay remains well above 1.25x.
      threshold = spacing * 1.25
      segments = projected_member_segments(root.entities)
      raise 'No framing edges were generated for coverage validation' if segments.empty?

      xs = perimeter.map { |point| point.x.to_mm }
      ys = perimeter.map { |point| point.y.to_mm }
      max_gap = -Float::INFINITY
      worst = nil
      count = 0
      uncovered = []
      x = xs.min + sample_step / 2.0
      while x < xs.max
        y = ys.min + sample_step / 2.0
        while y < ys.max
          sample = Geom::Point3d.new(x.mm, y.mm, perimeter.first.z)
          if CompoundRoof.point_in_polygon_mm?(sample, perimeter) ||
              CompoundRoof.point_on_polygon_boundary_mm?(sample, perimeter)
            sample_xy = [x, y]
            gap = Float::INFINITY
            segments.each do |first, second|
              distance = point_segment_distance_2d(sample_xy, first, second)
              gap = distance if distance < gap
            end
            if gap > max_gap
              max_gap = gap
              worst = [x.round(1), y.round(1)]
            end
            uncovered << [gap, x, y] if gap > threshold
            count += 1
          end
          y += sample_step
        end
        x += sample_step
      end
      max_gap = 0.0 unless max_gap.finite?
      {
        max_gap_mm: max_gap.round(1),
        sample_count: count,
        worst_point: worst,
        uncovered_points: uncovered.sort_by { |gap, _x, _y| -gap },
        threshold_mm: threshold.round(1),
        passed: max_gap <= threshold
      }
    end

    def projected_member_segments(entities, transformation = Geom::Transformation.new, result = [])
      entities.each do |entity|
        if entity.is_a?(Sketchup::Edge)
          first = entity.start.position.transform(transformation)
          second = entity.end.position.transform(transformation)
          next if first.distance(second).to_mm < 5.0
          result << [[first.x.to_mm, first.y.to_mm], [second.x.to_mm, second.y.to_mm]]
        elsif entity.respond_to?(:entities) && entity.respond_to?(:transformation)
          projected_member_segments(entity.entities, transformation * entity.transformation, result)
        end
      end
      result
    end

    def point_segment_distance_2d(point, first, second)
      dx = second[0] - first[0]
      dy = second[1] - first[1]
      length_squared = dx * dx + dy * dy
      return Math.hypot(point[0] - first[0], point[1] - first[1]) if length_squared < 1.0e-9
      fraction = ((point[0] - first[0]) * dx + (point[1] - first[1]) * dy) / length_squared
      fraction = [[fraction, 0.0].max, 1.0].min
      Math.hypot(point[0] - (first[0] + fraction * dx), point[1] - (first[1] + fraction * dy))
    end

    def build_skeleton(root, parameters, network, construction, material)
      count = 0
      %w[ridge hip valley].each do |role|
        Array(network[role]).each_with_index do |points, index|
          section = if role == 'ridge' && construction == 'Conventional — cut on site'
            [Float(parameters.fetch('ridge_width_mm', 35.0)), Float(parameters.fetch('ridge_depth_mm', 240.0))]
          else
            [Float(parameters.fetch('member_width_mm', 45.0)), Float(parameters.fetch('rafter_depth_mm', 190.0))]
          end
          name = if role == 'ridge' && construction == 'Conventional — cut on site'
            "Ridge board #{index + 1} — not a structural ridge beam"
          else
            "#{role.capitalize} #{construction.start_with?('Trussed') ? 'framing chord' : 'rafter'} #{index + 1}"
          end
          first, second = points
          horizontal = Math.hypot(second[0] - first[0], second[1] - first[1])
          spatial = Math.sqrt(horizontal * horizontal + (second[2] - first[2])**2)
          cosine = spatial.zero? ? 1.0 : horizontal / spatial
          cross_slope_clearance = section[0] / 2.0 * Math.tan(Float(parameters['pitch_degrees']).degrees)
          underside_drop = section[1] / (2.0 * [cosine, 0.1].max) + cross_slope_clearance +
            roof_frame_seating_mm(parameters)
          seated_points = points.map { |point| [point[0], point[1], point[2] - underside_drop] }
          member(root, name, seated_points, section[0], section[1], material, root.layer)
          count += 1
        end
      end
      count
    end

    def conventional_bearings(parameters)
      Array(parameters['support_wall_pids']).flat_map do |pid|
        wall = Sketchup.active_model.find_entity_by_persistent_id(pid)
        next [] unless wall&.valid?
        outer = SegmentWalls.path(wall, :frame_outer)
        outer.each_cons(2).with_index.map do |(a, b), index|
          p = SegmentWalls.parameters(wall, index)
          z = [a.z.to_mm, b.z.to_mm].max + Float(p.fetch('wall_height_mm')) + Float(p.fetch('floor_base_offset_mm', 0.0))
          {first:[a.x.to_mm,a.y.to_mm], second:[b.x.to_mm,b.y.to_mm], z:z}
        end
      end
    end

    def conventional_bearing_hit(first, second, bearings)
      dx, dy = second[0]-first[0], second[1]-first[1]
      length = Math.hypot(dx,dy)
      return nil if length < 1.0
      ux, uy = dx/length, dy/length
      bearings.filter_map do |edge|
        a,b = edge.values_at(:first,:second)
        ex,ey = b[0]-a[0],b[1]-a[1]
        cross = ux*ey-uy*ex
        next if cross.abs < 1.0e-8
        ax,ay = a[0]-first[0],a[1]-first[1]
        distance = (ax*ey-ay*ex)/cross
        fraction = (ax*uy-ay*ux)/cross
        next unless distance > 0 && distance < length && fraction.between?(-0.001,1.001)
        edge.merge(distance:distance)
      end.min_by { |hit| hit[:distance] }
    end

    def finish_conventional_rafters(root, parameters, material)
      bearings = conventional_bearings(parameters)
      return if bearings.empty?
      perimeter = perimeter_points(parameters)
      inactive = Array(parameters['gable_edges'])+Array(parameters['abutment_edges'])
      tangent = Math.tan(Float(parameters['pitch_degrees']).degrees)
      count = 0
      descendant_member_groups(root).each do |parent, old|
        next unless old.name.match?(/rafter/i)
        coordinates = JSON.parse(old.get_attribute(D,'member_coordinates_json','null'))
        next unless coordinates && coordinates.length == 2
        coordinates = coordinates.reverse if coordinates.first[2] > coordinates.last[2]
        first,last = coordinates
        soffit = perimeter.first.z.to_mm + CompoundRoof.roof_height_mm(first[0],first[1],perimeter,inactive)*tangent - Float(parameters.fetch('fascia_depth_mm',180.0)) + 1.0
        hit = conventional_bearing_hit(first,last,bearings)
        boundary = CompoundRoof.point_on_polygon_boundary_mm?(Geom::Point3d.new(first[0].mm,first[1].mm,0),perimeter_points(parameters))
        next unless hit || boundary
        depth,width = old.get_attribute(D,'section_mm').map(&:to_f)
        dx,dy = last[0]-first[0],last[1]-first[1]
        length = Math.hypot(dx,dy)
        ux,uy = dx/length,dy/length
        slope = (last[2]-first[2])/length
        next if slope <= 0.001
        half = depth*Math.sqrt(1+slope*slope)/2
        bottom = ->(distance) { first[2]+distance*slope-half }
        top = ->(distance) { first[2]+distance*slope+half }
        seat = hit ? hit[:distance] : length
        notch = hit ? hit[:z]-bottom.call(seat) : 0.0
        raise "#{old.name}: roof height leaves the birdsmouth off its plate" if notch < -0.5
        raise "#{old.name}: birdsmouth #{notch.round(2)}mm exceeds the quarter-depth modelling limit; review the wall bearing and unequal eave offsets" if notch > depth*Math.sqrt(1+slope*slope)*0.25
        seat_end = seat + [notch,0].max/slope
        next if hit && seat_end >= length-1
        start = fascia_end_clearance_mm(parameters) + width/2.0
        next if start >= seat
        profile = [[start,[bottom.call(start),soffit].max]]
        crossing = (soffit-bottom.call(0))/slope
        profile << [crossing,soffit] if crossing > start && crossing < seat
        profile.concat([[seat,bottom.call(seat)],[seat,hit[:z]],[seat_end,hit[:z]]]) if hit
        profile.concat([[length,bottom.call(length)],[length,top.call(length)],[start,top.call(start)]])
        profile = profile.each_with_object([]) { |point,list| list << point if list.empty? || Math.hypot(point[0]-list.last[0],point[1]-list.last[1]) > 0.01 }
        replacement = parent.entities.add_group
        replacement.name = old.name
        replacement.layer = old.layer
        vertices = profile.map { |distance,z| Geom::Point3d.new((first[0]+ux*distance+uy*width/2).mm,(first[1]+uy*distance-ux*width/2).mm,z.mm) }
        face = replacement.entities.add_face(vertices)
        raise 'Unable to form conventional birdsmouth profile' unless face
        across = Geom::Vector3d.new(-uy,ux,0)
        face.reverse! if face.normal.dot(across)<0
        face.pushpull(width.mm)
        applied = resolved_member_material(material,width,depth)
        replacement.entities.grep(Sketchup::Face).each { |f| f.material=applied;f.back_material=applied }
        raise 'Birdsmouth rafter is not solid' unless replacement.manifold?
        (old.attribute_dictionaries || []).each { |dict| dict.each_pair { |key,value| replacement.set_attribute(dict.name,key,value) } }
        replacement.set_attribute(D,'end_cut','plumb_and_level_tail')
        replacement.set_attribute(D,'birdsmouth',!!hit)
        replacement.set_attribute(D,'birdsmouth_seat_z_mm',hit[:z]) if hit
        replacement.set_attribute(D,'birdsmouth_depth_mm',notch) if hit
        replacement.set_attribute(D,'tail_min_z_mm',soffit)
        apply_timber_identity(replacement,applied) if material.respond_to?(:call)
        old.erase!
        count += 1 if hit
      end
      root.set_attribute(D,'birdsmouth_rafter_count',count)
    end

    # The original conventional verge is a ladder: noggins butt against the
    # fly and supporting rafter faces, rather than crossing through a truss.
    def finish_conventional_verges(root, parameters, material)
      rafters=root.entities.grep(Sketchup::Group).select { |part| part.name.start_with?('Common / jack rafter') }
      removed=0
      replace=lambda do |parent,old,coordinates,width,depth,builder|
        part=send(builder,parent,old.name,coordinates,width,depth,material,old.layer)
        raise 'Unable to form conventional verge member' unless part
        (old.attribute_dictionaries || []).each do |dict|
          dict.each_pair do |key,value|
            next if %w[length_mm section_mm member_coordinates_json member_builder end_cut material_id material_name timber_material timber_size_mm].include?(key)
            part.set_attribute(dict.name,key,value)
          end
        end
        old.erase!
        part
      end
      root.entities.grep(Sketchup::Group).select { |part| part.get_attribute(D,'role')=='gable_verge_support' }.each do |support|
        fly_members=support.entities.grep(Sketchup::Group).select { |part| part.name.include?('fly rafter') }
        noggins=support.entities.grep(Sketchup::Group).select { |part| part.name.start_with?('Gable outrigger') }
        next if noggins.empty?
        outside=JSON.parse(noggins.first.get_attribute(D,'member_coordinates_json')).first
        perimeter=parameters.fetch('perimeter_mm')
        carrier=Float(parameters.fetch('fascia_thickness_mm',20.0))+Float(parameters.fetch('outrigger_width_mm',45.0))/2.0
        full_index=Array(parameters['gable_edges']).find do |index|
          a,b=perimeter[index],perimeter[(index+1)%perimeter.length]
          dx,dy=b[0]-a[0],b[1]-a[1]
          length=Math.hypot(dx,dy)
          distance=((outside[0]-a[0])*(-dy)+(outside[1]-a[1])*dx)/length
          (distance-carrier).abs<1.0
        end
        next unless full_index
        a,b=perimeter[full_index],perimeter[(full_index+1)%perimeter.length]
        dx,dy=b[0]-a[0],b[1]-a[1]
        length=Math.hypot(dx,dy)
        inward=[-dy/length,dx/length]
        wall=CompoundRoof.full_gable_wall_edge(parameters,full_index)
        wall_distance=(wall.first[0]-a[0])*inward[0]+(wall.first[1]-a[1])*inward[1]
        setback=Float(parameters.fetch('gable_offsets_mm',{}).transform_keys(&:to_s).fetch(full_index.to_s,wall_distance))
        back_face=setback+15.0+Float(parameters.fetch('gable_truss_cladding_clearance_mm',2.0))
        signed=->(point) { (point[0]-a[0])*inward[0]+(point[1]-a[1])*inward[1]-back_face }
        rafters.select(&:valid?).each do |part|
          coordinates=JSON.parse(part.get_attribute(D,'member_coordinates_json'))
          half_width=Float(part.get_attribute(D,'section_mm')[1])/2.0
          if coordinates.all? { |point| signed.call(point)<half_width }
            part.erase!
            removed+=1
          end
        end
        rafters.select!(&:valid?)
        # The earlier conventional ridge board stops at the gable wall too.
        root.entities.grep(Sketchup::Group).select { |part| part.name.start_with?('Ridge board') }.each do |part|
          coordinates=JSON.parse(part.get_attribute(D,'member_coordinates_json'))
          distances=coordinates.map { |point| signed.call(point) }
          next if distances.all? { |distance| distance>=0 }
          if distances.all? { |distance| distance<0 }
            part.erase!
            next
          end
          fraction=distances[0]/(distances[0]-distances[1])
          cut=interpolate(coordinates[0],coordinates[1],fraction)
          clipped=distances[0]<0 ? [cut,coordinates[1]] : [coordinates[0],cut]
          section=part.get_attribute(D,'section_mm')
          replace.call(root,part,clipped,Float(section[1]),Float(section[0]),:member)
        end
        # The verge ladder uses its existing 90 x 45 section, independently of
        # the deeper main rafters, so it fits inside the 180 mm barge fascia.
        fly_width=Float(fly_members.first.get_attribute(D,'section_mm')[1])
        fly_depth=Float(parameters.fetch('outrigger_depth_mm',90.0))
        pitch=Float(parameters['pitch_degrees']).degrees
        raise 'Conventional verge section does not fit behind its fascia' if fly_depth/Math.cos(pitch)+roof_frame_seating_mm(parameters)>=Float(parameters.fetch('fascia_depth_mm',180.0))-1.0
        fly_members.each do |old|
          section=old.get_attribute(D,'section_mm').map(&:to_f)
          coordinates=JSON.parse(old.get_attribute(D,'member_coordinates_json'))
          delta=(section[0]-fly_depth)/(2.0*Math.cos(pitch))
          coordinates=coordinates.map { |x,y,z| [x,y,z+delta] }
          replace.call(support,old,coordinates,section[1],fly_depth,:plumb_member)
        end
        noggins.each do |old|
          first,last=JSON.parse(old.get_attribute(D,'member_coordinates_json'))
          dx,dy=last[0]-first[0],last[1]-first[1]
          length=Math.hypot(dx,dy)
          next if length<1
          ux,uy=dx/length,dy/length
          contacts=rafters.filter_map do |rafter|
            a,b=JSON.parse(rafter.get_attribute(D,'member_coordinates_json'))
            rx,ry=b[0]-a[0],b[1]-a[1]
            cross=ux*ry-uy*rx
            next if cross.abs<0.0001
            ax,ay=a[0]-first[0],a[1]-first[1]
            run=(ax*ry-ay*rx)/cross
            fraction=(ax*uy-ay*ux)/cross
            next unless run>0 && fraction.between?(-0.001,1.001)
            rlength=Math.hypot(rx,ry)
            width=Float(rafter.get_attribute(D,'section_mm')[1])
            face_run=run-width/2.0/(cross.abs/rlength)
            next if face_run<=0 || face_run>length+1
            {run:face_run,rafter:rafter}
          end
          contact=contacts.min_by { |item| item[:run] }
          raise "#{old.name}: conventional verge has no supporting rafter face" unless contact
          depth,width=old.get_attribute(D,'section_mm').map(&:to_f)
          outside=[first[0]+ux*fly_width/2.0,first[1]+uy*fly_width/2.0,first[2]]
          inside=[first[0]+ux*contact[:run],first[1]+uy*contact[:run],last[2]]
          part=replace.call(support,old,[outside,inside],width,depth,:member)
          part.set_attribute(D,'connection_rule','conventional_ladder_face_to_face')
          part.set_attribute(D,'support_rafter_name',contact[:rafter].name)
          part.set_attribute(D,'support_face_run_mm',contact[:run])
        end
        support.set_attribute(D,'verge_connection_rule','conventional_ladder_face_to_face')
      end
      removed
    end

    def build_common_rafters(root, parameters, material)
      perimeter = perimeter_points(parameters)
      gables = Array(parameters['gable_edges']).map(&:to_i)
      inactive_edges = (gables + Array(parameters['abutment_edges']).map(&:to_i)).uniq
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('rafter_depth_mm', 190.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      underside_drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      raise 'Rafter spacing must be 300–1200mm' unless spacing.between?(300, 1200)
      count = 0
      perimeter.each_with_index do |first, index|
        next if inactive_edges.include?(index)
        second = perimeter[(index + 1) % perimeter.length]
        dx = second.x.to_mm - first.x.to_mm
        dy = second.y.to_mm - first.y.to_mm
        length = Math.sqrt(dx * dx + dy * dy)
        next if length < 400.0
        stations = station_distances(length, spacing, 200.0)
        inward = [-dy / length, dx / length]
        stations.each do |distance|
          start_x = first.x.to_mm + dx * distance / length
          start_y = first.y.to_mm + dy * distance / length
          finish = trace_to_skeleton(start_x, start_y, inward, index, perimeter, inactive_edges)
          next unless finish
          start_z = perimeter.first.z.to_mm + CompoundRoof.roof_height_mm(start_x,start_y,perimeter,inactive_edges)*Math.tan(pitch) - underside_drop
          finish_z = perimeter.first.z.to_mm + CompoundRoof.roof_height_mm(finish[0], finish[1], perimeter, inactive_edges) * Math.tan(pitch) - underside_drop
          # The first point sits on the exposed fascia/eave line.  A standard
          # member ends square to the sloping rafter axis, which lets its lower
          # corners project through the vertical fascia plane.  Common and
          # jack rafters are plumb-cut at that line (and at their ridge/hip
          # termination), so build the solid with vertical end faces.
          plumb_member(root, "Common / jack rafter #{count + 1}", [[start_x, start_y, start_z], [finish[0], finish[1], finish_z]], width, depth, material, root.layer)
          count += 1
        end
      end
      count
    end

    # Some compound roof planes have no outside eave of their own. Their jack
    # rafters run from a ridge to the first hip or valley, so a perimeter-only
    # pass cannot create them. Frame those local triangular planes directly
    # from the verified roof skeleton. Each member stays on one roof plane and
    # stops at the nearest junction boundary; it never crosses into the next
    # bay merely to satisfy a plan-coverage distance.
    def build_internal_ridge_jack_rafters(root, parameters, network, material)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('rafter_depth_mm', 190.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      underside_drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      minimum_span = [width * 2.0, 150.0].max
      count = 0

      Array(network['ridge']).each_with_index do |ridge, ridge_index|
        first, second = ridge
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        length = Math.hypot(dx, dy)
        next if length < spacing / 2.0

        direction = [dx / length, dy / length]
        transverse = [-direction[1], direction[0]]
        station_distances(length, spacing, [spacing / 3.0, 200.0].min).each do |distance|
          fraction = distance / length
          ridge_point = interpolate(first, second, fraction)
          [-1.0, 1.0].each do |sign|
            outward = [transverse[0] * sign, transverse[1] * sign]
            hit = section_boundary(ridge_point, outward, network, minimum_span)
            next unless hit && %w[hip valley].include?(hit[:role])
            next if hit[:distance] < minimum_span

            seated_ridge = [ridge_point[0], ridge_point[1], ridge_point[2] - underside_drop]
            seated_boundary = [hit[:point][0], hit[:point][1], hit[:point][2] - underside_drop]
            member(
              root,
              "Internal junction jack ridge #{ridge_index + 1} — #{count + 1}",
              [seated_ridge, seated_boundary],
              width,
              depth,
              material,
              root.layer
            )
            count += 1
          end
        end
      end
      count
    end

    def trace_to_skeleton(start_x, start_y, inward, edge_index, perimeter, gables)
      last = [start_x + inward[0], start_y + inward[1]]
      return nil unless active_edge(last, perimeter, gables) == edge_index
      start_run=CompoundRoof.roof_height_mm(start_x,start_y,perimeter,gables)
      same_plane=lambda do |point|
        edge=active_edge(point,perimeter,gables)
        next true if edge==edge_index
        next false unless edge
        run=(point[0]-start_x)*inward[0]+(point[1]-start_y)*inward[1]
        # Concave corners can change edge ownership without changing the roof plane.
        (CompoundRoof.roof_height_mm(point[0],point[1],perimeter,gables)-start_run-run).abs<0.001
      end
      step = 50.0
      distance = step
      outside = nil
      1000.times do
        point = [start_x + inward[0] * distance, start_y + inward[1] * distance]
        unless same_plane.call(point)
          outside = point
          break
        end
        last = point
        distance += step
      end
      return nil unless outside
      16.times do
        midpoint = [(last[0] + outside[0]) / 2.0, (last[1] + outside[1]) / 2.0]
        if same_plane.call(midpoint)
          last = midpoint
        else
          outside = midpoint
        end
      end
      last
    end

    def active_edge(point, perimeter, gables)
      sample = Geom::Point3d.new(point[0].mm, point[1].mm, perimeter.first.z)
      return nil unless CompoundRoof.point_in_polygon_mm?(sample, perimeter) || CompoundRoof.point_on_polygon_boundary_mm?(sample, perimeter)
      CompoundRoof.active_roof_edge_index(point[0], point[1], perimeter, gables)
    rescue StandardError
      nil
    end

    def build_trusses(root, parameters, network, material)
      unless Array(parameters['abutment_edges']).empty?
        raise 'Insert Gable with wall abutments needs a complete layered host plan' unless Array(parameters['insert_gables']).empty?
        context = if parameters['stepped_abutment_layout']
          RoofTrussBlocks.abutment_section_plan(parameters, network)
        else
          RoofTrussBlocks.manual_abutment_section_plan(parameters, network)
        end
        plan = context.fetch(:plan)
        if plan[:fields].empty? || plan[:error_mm] > TOLERANCE_FOR_BLOCK_PLAN_MM
          raise 'Wall-abutment section plan does not yet match the roof surface; old framing fallback is disabled'
        end
        topology = RoofTrussBlocks.layered_topology(plan[:fields])
        raise 'Wall-abutment section receivers are unresolved; old framing fallback is disabled' unless topology
        physical = context.fetch(:parameters).merge('_abutment_physical_parameters' => parameters,
          '_abutment_height_parameters' => context.fetch(:height_parameters))
        return RoofTrussBlocks.build_layered_sections(self, nil, root, physical, context.fetch(:network,network), material, plan, topology)
      end
      # The section plan owns junctions; existing member builders retain sizes,
      # orientation and materials. Other roof workflows keep their approved path.
      unless Array(parameters['insert_gables']).empty?
        count = RoofTrussBlocks.build_insert_gables(self,method(:build_ridge_trusses),root,parameters,network,material)
        raise 'Insert Gable needs a complete layered host plan; framing was not generated' if count.nil?
        return count
      end
      plan = RoofTrussBlocks.plan(parameters, network)
      if plan[:fields].empty? || plan[:error_mm] > TOLERANCE_FOR_BLOCK_PLAN_MM
        raise 'Roof section plan does not match the surface; framing was not generated'
      end
      return build_ridge_trusses(root,parameters,network,material) if plan[:fields].length == 1
      RoofTrussBlocks.build(self,method(:build_ridge_trusses),root,parameters,network,material,plan)
    end

    TOLERANCE_FOR_BLOCK_PLAN_MM = 0.1

    def build_ridge_trusses(root, parameters, network, material)
      perimeter = perimeter_points(parameters)
      base_z = perimeter.first.z.to_mm
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      chord_depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      raise 'Truss spacing must be 300–1200mm' unless spacing.between?(300, 1200)
      pitch_radians = Float(parameters['pitch_degrees']).degrees
      tan_pitch = Math.tan(pitch_radians)
      top_chord_drop = chord_depth / (2.0 * Math.cos(pitch_radians)) + roof_frame_seating_mm(parameters)
      hierarchy = ridge_hierarchy(network, base_z)
      count = 0
      hierarchy.each_with_index do |info, zone_index|
        ridge_points = info[:points]
        first, second = ridge_points
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        length = Math.hypot(dx, dy)
        next if length < 300.0
        direction = [dx / length, dy / length]
        transverse = [-direction[1], direction[0]]
        ridge_z = (first[2] + second[2]) / 2.0
        half_run = (ridge_z - base_z) / tan_pitch
        if half_run <= chord_depth
          record_fit_skip(root, "Roof zone #{zone_index + 1}", 'common_half_run', half_run, chord_depth)
          next
        end
        distances = if info[:parent_end]
          # A half-spacing starter closes the internal wedge between the last
          # hip creeper and the first full valley truss. Subsequent stations
          # retain the normal nominated spacing.
          starter_distance = spacing * 0.6
          values = [info[:parent_end].zero? ? starter_distance : length - starter_distance]
          distance = spacing
          # Keep the final branch station when it can sit clear of the ridge
          # junction. The former half-spacing cut-off left an open bay between
          # a valley branch and its hip/truncated girder.
          while distance <= length - width / 2.0
            values << (info[:parent_end].zero? ? distance : length - distance)
            distance += spacing
          end
          values.sort
        else
          station_distances(length, spacing, [spacing / 2.0, width / 2.0].max)
        end
        distances = adjust_truss_stations_for_gable_ends(
          distances, ridge_points, parameters, network, spacing, width
        )
        distances.each_with_index do |distance, station_index|
          fraction = distance / length
          ridge = [first[0] + dx * fraction, first[1] + dy * fraction, first[2] + (second[2] - first[2]) * fraction]
          parent_distance = if info[:parent_end] == 0
            distance
          elsif info[:parent_end] == 1
            length - distance
          end
          # Clip every truss section to the first real roof boundary on each
          # side. This prevents symmetric valley triangles from leaving one
          # side empty, and prevents gap fillers from running through the
          # receiving roof zone.
          left_hit = section_boundary(ridge, [-transverse[0], -transverse[1]], network, width / 2.0)
          right_hit = section_boundary(ridge, transverse, network, width / 2.0)
          left = left_hit ? left_hit[:point] : [ridge[0] - transverse[0] * half_run, ridge[1] - transverse[1] * half_run, base_z]
          right = right_hit ? right_hit[:point] : [ridge[0] + transverse[0] * half_run, ridge[1] + transverse[1] * half_run, base_z]
          left_span = Math.hypot(left[0] - ridge[0], left[1] - ridge[1])
          right_span = Math.hypot(right[0] - ridge[0], right[1] - ridge[1])
          if [left_span, right_span].max < chord_depth
            record_fit_skip(root, "Roof zone #{zone_index + 1} station #{station_index + 1}",
              'common_clipped_span', [left_span, right_span].max, chord_depth)
            next
          end
          valley = [left_hit, right_hit].compact.any? { |hit| hit[:role] == 'valley' }
          near_parent_transition = info[:parent_end] && parent_distance &&
            parent_distance <= half_run + spacing
          near_child_girder = info[:child_points].any? do |child_point|
            Math.hypot(ridge[0] - child_point[0], ridge[1] - child_point[1]) <= spacing
          end
          layout = if valley && parent_distance && parent_distance <= spacing * 0.6 + 1.0
            'valley_junction_truss'
          elsif valley
            'valley_truss'
          elsif near_parent_transition || near_child_girder || (!info[:parent_end] && (station_index.zero? || station_index == distances.length - 1))
            'common_girder_truss'
          else
            'common_truss'
          end
          truss = root.entities.add_group
          truss.name = "Roof zone #{zone_index + 1} — #{layout.tr('_', ' ')} #{station_index + 1}"
          truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          lower_z = base_z - chord_depth / 2.0 - 2.0
          peak = [ridge[0], ridge[1], ridge[2] - top_chord_drop]
          left_top = [left[0], left[1], left[2] - top_chord_drop]
          right_top = [right[0], right[1], right[2] - top_chord_drop]
          if peak[2] - lower_z < chord_depth
            record_fit_skip(root, truss.name, 'common_peak_depth', peak[2] - lower_z, chord_depth)
            truss.erase!
            next
          end
          left_builder = !left_hit || left_hit[:role] == 'eave' ? :plumb_member : :member
          right_builder = !right_hit || right_hit[:role] == 'eave' ? :plumb_member : :member
          end_clearance = fascia_end_clearance_mm(parameters)
          left_top = move_plan_toward(left_top, peak, end_clearance) if left_builder == :plumb_member
          right_top = move_plan_toward(right_top, peak, end_clearance) if right_builder == :plumb_member
          send(left_builder, truss, 'Top chord left', [left_top, peak], width, chord_depth, material, truss.layer)
          send(right_builder, truss, 'Top chord right', [peak, right_top], width, chord_depth, material, truss.layer)
          left_bottom = [left[0], left[1], lower_z]
          right_bottom = [right[0], right[1], lower_z]
          original_left_bottom = left_bottom
          original_right_bottom = right_bottom
          left_bottom = move_plan_toward(original_left_bottom, original_right_bottom, end_clearance) if left_builder == :plumb_member
          right_bottom = move_plan_toward(original_right_bottom, original_left_bottom, end_clearance) if right_builder == :plumb_member
          member(truss, 'Bottom chord', [left_bottom, right_bottom], width, chord_depth, material, truss.layer)
          q1 = interpolate(left_top, peak, 0.5)
          q3 = interpolate(peak, right_top, 0.5)
          bottom_q1 = interpolate(left_bottom, right_bottom, 0.25)
          bottom_q3 = interpolate(left_bottom, right_bottom, 0.75)
          [[q1, bottom_q1], [bottom_q1, peak], [peak, bottom_q3], [bottom_q3, q3]].each_with_index do |points, web_index|
            member(truss, "Web #{web_index + 1}", points, width, web_depth, material, truss.layer)
          end
          truss.set_attribute(D, 'role', 'roof_truss')
          truss.set_attribute(D, 'roof_zone', zone_index + 1)
          truss.set_attribute(D, 'layout', layout)
          truss.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end
      end
      count +=
        build_hip_truss_families(root, parameters, network, material) +
        build_high_hip_transition_trusses(root, parameters, network, material) +
        build_gable_trusses(root, parameters, network, material) +
        build_abutment_trusses(root, parameters, network, material) +
        build_abutment_jack_trusses(root, parameters, network, material)
      count += build_reentrant_valley_trusses(root, parameters, network, material)
      count + build_coverage_jack_trusses(root, parameters, material)
    end

    # Keep the first ordinary truss one nominated frame spacing behind the
    # recessed gable-end truss.  Starting the ordinary grid from the ridge
    # endpoint can otherwise place a full truss in front of, or almost on top
    # of, the gable-end truss when the cladding has a setback.
    def adjust_truss_stations_for_gable_ends(distances, ridge_points, parameters, network, spacing, width)
      first, second = ridge_points
      dx = second[0] - first[0]
      dy = second[1] - first[1]
      length = Math.hypot(dx, dy)
      return distances if length <= 1.0
      direction = [dx / length, dy / length]
      constraints = []
      Array(network['gable']).each do |edge|
        edge_midpoint = interpolate(edge[0], edge[1], 0.5)
        endpoint_index, endpoint_distance = [first, second].each_with_index.map do |point, index|
          [index, Math.hypot(point[0] - edge_midpoint[0], point[1] - edge_midpoint[1])]
        end.min_by(&:last)
        next if endpoint_distance > 250.0
        placement = gable_truss_placement(edge, parameters, width)
        next unless placement
        truss_point = [
          edge_midpoint[0] + placement[:inward][0] * placement[:frame_setback],
          edge_midpoint[1] + placement[:inward][1] * placement[:frame_setback]
        ]
        truss_station = (truss_point[0] - first[0]) * direction[0] +
          (truss_point[1] - first[1]) * direction[1]
        target = endpoint_index.zero? ? truss_station + spacing : truss_station - spacing
        constraints << [endpoint_index, target]
      end
      result = distances.dup
      constraints.each do |endpoint_index, target|
        next unless target.between?(width / 2.0, length - width / 2.0)
        if endpoint_index.zero?
          result.reject! { |distance| distance < target - 1.0 }
        else
          result.reject! { |distance| distance > target + 1.0 }
        end
        result << target
      end
      result.sort.uniq { |distance| distance.round(3) }
    end

    def gable_truss_placement(edge, parameters, width)
      perimeter = perimeter_points(parameters).map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
      perimeter_index = perimeter.each_index.find do |index|
        segment_matches?(edge, [perimeter[index], perimeter[(index + 1) % perimeter.length]], 5.0)
      end
      if perimeter_index
        first = perimeter[perimeter_index]
        second = perimeter[(perimeter_index + 1) % perimeter.length]
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        edge_length = Math.hypot(dx, dy)
        return nil if edge_length <= 1.0
        inward = [-dy / edge_length, dx / edge_length]
        setback = Float(parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
          .fetch(perimeter_index.to_s, 200.0))
        # Full-gable panels extend 15mm inward from the saved finish line.
        setback += 15.0 if Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index)
      else
        insert = Array(parameters['resolved_insert_gables']).find do |candidate|
          candidate['termination'] == 'front_eave' &&
            segment_matches?(edge, [candidate['first'], candidate['second']], 5.0)
        end
        return nil unless insert
        insert_midpoint = interpolate(Array(insert.fetch('first')), Array(insert.fetch('second')), 0.5)
        insert_back = Array(insert.fetch('back'))
        inward_x = Float(insert_back[0]) - insert_midpoint[0]
        inward_y = Float(insert_back[1]) - insert_midpoint[1]
        inward_length = Math.hypot(inward_x, inward_y)
        return nil if inward_length <= 1.0
        inward = [inward_x / inward_length, inward_y / inward_length]
        setback = Float(insert.fetch('cladding_setback_mm', 200.0))
      end
      clearance = Float(parameters.fetch('gable_truss_cladding_clearance_mm', 2.0))
      { inward: inward, frame_setback: setback + width / 2.0 + clearance }
    end

    def section_boundary(origin, direction, network, minimum_distance)
      best = nil
      %w[eave gable abutment hip valley].each do |role|
        Array(network[role]).each do |segment|
          first, second = segment
          sx = second[0] - first[0]
          sy = second[1] - first[1]
          denominator = direction[0] * sy - direction[1] * sx
          next if denominator.abs < 1.0e-9
          ax = first[0] - origin[0]
          ay = first[1] - origin[1]
          ray_distance = (ax * sy - ay * sx) / denominator
          fraction = (ax * direction[1] - ay * direction[0]) / denominator
          next unless ray_distance > minimum_distance
          next unless fraction.between?(-1.0e-6, 1.0 + 1.0e-6)
          point = [
            origin[0] + direction[0] * ray_distance,
            origin[1] + direction[1] * ray_distance,
            first[2] + (second[2] - first[2]) * fraction
          ]
          candidate = { role: role, distance: ray_distance, point: point }
          best = candidate if best.nil? || ray_distance < best[:distance]
        end
      end
      best
    end

    # A lower roof against a higher wall can have no ridge at all. In that
    # case the central structural bay consists of mono trusses running from a
    # real external eave bearing to the wall-abutment line. Hip and creeper
    # families still close the ends; this pass fills only stations whose roof
    # plane actually terminates at a saved abutment edge.
    def build_abutment_trusses(root, parameters, network, material)
      abutment_segments = Array(network['abutment'])
      return 0 if abutment_segments.empty?
      perimeter = perimeter_points(parameters)
      gables = Array(parameters['gable_edges']).map(&:to_i)
      abutments = Array(parameters['abutment_edges']).map(&:to_i)
      inactive_edges = (gables + abutments).uniq
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      base_z = perimeter.first.z.to_mm
      lower_z = base_z - depth / 2.0 - 2.0
      count = 0

      perimeter.each_with_index do |first, edge_index|
        next if inactive_edges.include?(edge_index)
        second = perimeter[(edge_index + 1) % perimeter.length]
        dx = second.x.to_mm - first.x.to_mm
        dy = second.y.to_mm - first.y.to_mm
        edge_length = Math.hypot(dx, dy)
        next if edge_length < spacing
        left = [-dy / edge_length, dx / edge_length]
        centre = [(first.x.to_mm + second.x.to_mm) / 2.0, (first.y.to_mm + second.y.to_mm) / 2.0]
        probe = Geom::Point3d.new((centre[0] + left[0] * 10.0).mm,
          (centre[1] + left[1] * 10.0).mm, perimeter.first.z)
        inward = CompoundRoof.point_in_polygon_mm?(probe, perimeter) ? left : [-left[0], -left[1]]

        station_distances(edge_length, spacing, [spacing / 2.0, width].max).each do |distance|
          start = [first.x.to_mm + dx * distance / edge_length,
            first.y.to_mm + dy * distance / edge_length]
          finish = trace_from_eave_to_skeleton(start, inward, edge_index, perimeter, inactive_edges, pitch)
          next unless finish
          nearest_abutment = abutment_segments.map do |segment|
            [point_segment_distance_2d(finish, segment[0], segment[1]), segment]
          end.min_by(&:first)
          next unless nearest_abutment && nearest_abutment[0] <= 5.0
          span = Math.hypot(finish[0] - start[0], finish[1] - start[1])
          next if span < spacing / 2.0
          end_clearance = [depth / 2.0 * Math.sin(pitch) + 2.0, web_depth / 2.0 + 2.0].max
          finish = interpolate(finish, [start[0], start[1], base_z], [end_clearance / span, 0.25].min)
          finish[2] = base_z + CompoundRoof.roof_height_mm(
            finish[0], finish[1], perimeter, inactive_edges) * Math.tan(pitch)
          span -= end_clearance
          next if span < spacing / 2.0

          truss = root.entities.add_group
          truss.name = "Wall abutment bay — mono truss #{count + 1}"
          truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          top_start = [start[0], start[1], base_z - drop]
          top_finish = [finish[0], finish[1], finish[2] - drop]
          bottom_start = [start[0], start[1], lower_z]
          bottom_finish = [finish[0], finish[1], lower_z]
          member(truss, 'Mono top chord', [top_start, top_finish], width, depth, material, truss.layer)
          member(truss, 'Mono bottom chord', [bottom_start, bottom_finish], width, depth, material, truss.layer)
          member(truss, 'Eave end web', [bottom_start, top_start], width, web_depth, material, truss.layer)
          member(truss, 'Wall end web', [bottom_finish, top_finish], width, web_depth, material, truss.layer)
          if span >= spacing
            [0.33, 0.66].each_with_index do |fraction, web_index|
              member(truss, "Mono web #{web_index + 1}",
                [interpolate(bottom_start, bottom_finish, fraction), interpolate(top_start, top_finish, fraction)],
                width, web_depth, material, truss.layer)
            end
          end
          truss.set_attribute(D, 'role', 'roof_truss')
          truss.set_attribute(D, 'layout', 'wall_abutment_mono_truss')
          truss.set_attribute(D, 'bearing_edge', edge_index)
          truss.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end
      end
      count
    end

    # Concave lower roofs can leave a triangular roof plane between a wall
    # abutment and a hip or valley. These jacks start at the wall side and stop
    # at that first structural junction; they are not allowed to cross into an
    # adjoining bay or run through the upper-storey footprint.
    def build_abutment_jack_trusses(root, parameters, network, material)
      abutments = Array(parameters['abutment_edges']).map(&:to_i)
      return 0 if abutments.empty?
      perimeter = perimeter_points(parameters)
      inactive_edges = (Array(parameters['gable_edges']).map(&:to_i) + abutments).uniq
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      tan_pitch = Math.tan(pitch)
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      clearance = [depth / 2.0 * Math.sin(pitch) + 2.0, web_depth / 2.0 + 2.0].max
      base_z = perimeter.first.z.to_mm
      lower_z = base_z - depth / 2.0 - 2.0
      count = 0

      abutments.each do |edge_index|
        first = perimeter[edge_index]
        second = perimeter[(edge_index + 1) % perimeter.length]
        dx = second.x.to_mm - first.x.to_mm
        dy = second.y.to_mm - first.y.to_mm
        edge_length = Math.hypot(dx, dy)
        next if edge_length < spacing / 2.0
        left = [-dy / edge_length, dx / edge_length]
        centre = [(first.x.to_mm + second.x.to_mm) / 2.0, (first.y.to_mm + second.y.to_mm) / 2.0]
        probe = Geom::Point3d.new((centre[0] + left[0] * 10.0).mm,
          (centre[1] + left[1] * 10.0).mm, perimeter.first.z)
        inward = CompoundRoof.point_in_polygon_mm?(probe, perimeter) ? left : [-left[0], -left[1]]

        station_distances(edge_length, spacing, [spacing / 2.0, width].max).each do |distance|
          boundary = [first.x.to_mm + dx * distance / edge_length,
            first.y.to_mm + dy * distance / edge_length]
          surface_z = base_z + CompoundRoof.roof_height_mm(
            boundary[0], boundary[1], perimeter, inactive_edges) * tan_pitch
          origin = [boundary[0], boundary[1], surface_z]
          hit = section_boundary(origin, inward, network, clearance)
          next unless hit && %w[hip valley].include?(hit[:role])
          next if hit[:distance] < spacing / 2.0
          start = [boundary[0] + inward[0] * clearance, boundary[1] + inward[1] * clearance]
          start_z = base_z + CompoundRoof.roof_height_mm(start[0], start[1], perimeter, inactive_edges) * tan_pitch
          finish = hit[:point]
          span = Math.hypot(finish[0] - start[0], finish[1] - start[1])
          next if span < spacing / 3.0

          truss = root.entities.add_group
          truss.name = "Wall abutment junction — jack truss #{count + 1}"
          truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          top_start = [start[0], start[1], start_z - drop]
          top_finish = [finish[0], finish[1], finish[2] - drop]
          bottom_start = [start[0], start[1], lower_z]
          bottom_finish = [finish[0], finish[1], lower_z]
          member(truss, 'Abutment jack top chord', [top_start, top_finish], width, depth, material, truss.layer)
          member(truss, 'Abutment jack bottom chord', [bottom_start, bottom_finish], width, depth, material, truss.layer)
          member(truss, 'Wall-side web', [bottom_start, top_start], width, web_depth, material, truss.layer)
          member(truss, 'Junction web', [bottom_finish, top_finish], width, web_depth, material, truss.layer)
          truss.set_attribute(D, 'role', 'roof_truss')
          truss.set_attribute(D, 'layout', 'wall_abutment_jack_truss')
          truss.set_attribute(D, 'abutment_edge', edge_index)
          truss.set_attribute(D, 'junction_role', hit[:role])
          truss.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end
      end
      count
    end

    def ridge_hierarchy(network, base_z)
      ridges = Array(network['ridge']).each_with_index.map do |points, source_index|
        { points: points, source_index: source_index, parent: nil, parent_end: nil, child_ends: [], child_points: [] }
      end
      return ridges if ridges.length < 2
      links = []
      Array(network['hip']).each do |hip|
        next unless hip.all? { |point| point[2] > base_z + 100.0 }
        matches = hip.map do |point|
          best = nil
          ridges.each_with_index do |ridge, ridge_index|
            ridge[:points].each_with_index do |endpoint, endpoint_index|
              distance = Math.sqrt(endpoint.zip(point).sum { |a, b| (a - b)**2 })
              candidate = [distance, ridge_index, endpoint_index]
              best = candidate if best.nil? || candidate[0] < best[0]
            end
          end
          best
        end
        next unless matches.all? { |match| match && match[0] <= 250.0 }
        next if matches[0][1] == matches[1][1]
        links << [matches[0][1], matches[0][2], matches[1][1], matches[1][2], hip[0], hip[1]]
      end
      ridges.each_index.to_a.combination(2) do |first_index, second_index|
        next if links.any? { |link| [link[0], link[2]].sort == [first_index, second_index] }
        candidates = []
        [[first_index, second_index], [second_index, first_index]].each do |child_index, parent_index|
          parent_first, parent_second = ridges[parent_index][:points]
          vx = parent_second[0] - parent_first[0]
          vy = parent_second[1] - parent_first[1]
          denominator = vx * vx + vy * vy
          next if denominator < 1.0
          ridges[child_index][:points].each_with_index do |endpoint, endpoint_index|
            fraction = ((endpoint[0] - parent_first[0]) * vx + (endpoint[1] - parent_first[1]) * vy) / denominator
            next unless fraction.between?(0.0, 1.0)
            projection = [parent_first[0] + vx * fraction, parent_first[1] + vy * fraction, parent_first[2] + (parent_second[2] - parent_first[2]) * fraction]
            distance = Math.sqrt(endpoint.zip(projection).sum { |a, b| (a - b)**2 })
            candidates << [distance, parent_index, nil, child_index, endpoint_index, projection, endpoint]
          end
        end
        best = candidates.min_by(&:first)
        links << best.drop(1) if best && best[0] <= 250.0
      end
      # Frame the longest bay at the highest practical ridge first, then add
      # adjoining bays in structural order. Equal-pitch envelope solving can
      # leave otherwise level ridge points a few millimetres apart, so heights
      # within 100mm are treated as the same tier and length decides the main
      # bay. This matches the physical sequence: primary hip bay, adjoining
      # hip/girder bay, then its valley set. A high-degree junction ridge must
      # not become the main bay merely because several branches touch it.
      ridge_height = lambda do |index|
        points = ridges[index][:points]
        points.sum { |point| point[2] } / points.length.to_f
      end
      ridge_length = lambda do |index|
        first, second = ridges[index][:points]
        Math.hypot(second[0] - first[0], second[1] - first[1])
      end
      priority_order = lambda do |indices|
        highest = indices.map { |index| ridge_height.call(index) }.max
        indices.sort_by do |index|
          height_tier = ridge_height.call(index) >= highest - 100.0 ? 1 : 0
          [-height_tier, -ridge_length.call(index), -ridge_height.call(index), index]
        end
      end

      ordered = []
      visited = {}
      remaining = ridges.each_index.to_a
      until remaining.empty?
        root_index = priority_order.call(remaining).first
        visited[root_index] = true
        queue = [root_index]
        until queue.empty?
          parent_index = queue.shift
          ordered << parent_index
          neighbours = links.filter_map do |first_index, first_end, second_index, second_end, first_point, second_point|
            if first_index == parent_index
              [second_index, first_end, second_end, first_point]
            elsif second_index == parent_index
              [first_index, second_end, first_end, second_point]
            end
          end.reject { |child_index, _parent_end, child_end, _parent_point| visited[child_index] || child_end.nil? }
          priority_order.call(neighbours.map(&:first).uniq).each do |child_index|
            child_index, parent_end, child_end, parent_point = neighbours.find { |candidate| candidate[0] == child_index }
            next if visited[child_index]
            visited[child_index] = true
            ridges[child_index][:parent] = parent_index
            ridges[child_index][:parent_end] = child_end
            ridges[parent_index][:child_ends] << parent_end unless parent_end.nil?
            ridges[parent_index][:child_points] << parent_point
            queue << child_index
          end
        end
        remaining = ridges.each_index.reject { |index| visited[index] }
      end
      ordered.map { |index| ridges[index] }
    end

    # Support every full or inserted gable verge as a framing system rather
    # than leaving the roof battens to cantilever unsupported.  The fly/verge
    # rafters carry the barge fascia, while horizontal outriggers return over
    # the recessed cladding line to the next supporting frame.  Exact timber
    # grades, backspan and connections remain fabricator/engineer design.
    def build_gable_outriggers(root, parameters, network, construction, material)
      width = Float(parameters.fetch('outrigger_width_mm', 45.0))
      depth = Float(parameters.fetch('outrigger_depth_mm', 90.0))
      spacing = Float(parameters.fetch('outrigger_spacing_mm', parameters.fetch('frame_spacing_mm', 600.0)))
      frame_spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      fascia_thickness = Float(parameters.fetch('fascia_thickness_mm', 20.0))
      carrier_setback = fascia_thickness + width / 2.0
      fly_depth = construction.start_with?('Trussed') ?
        Float(parameters.fetch('truss_chord_depth_mm', 140.0)) :
        Float(parameters.fetch('rafter_depth_mm', 190.0))
      raise 'Gable outrigger spacing must be 300–1200mm' unless spacing.between?(300, 1200)
      perimeter = perimeter_points(parameters).map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
      setbacks = parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
      inserts = Array(parameters['resolved_insert_gables'])
      count = 0

      Array(network['gable']).each_with_index do |edge, gable_index|
        first, second = edge
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        length = Math.hypot(dx, dy)
        next if length < spacing
        midpoint = interpolate(first, second, 0.5)
        ridge_endpoint = Array(network['ridge']).flatten(1).min_by do |point|
          Math.hypot(point[0] - midpoint[0], point[1] - midpoint[1])
        end
        next unless ridge_endpoint
        next if Math.hypot(ridge_endpoint[0] - midpoint[0], ridge_endpoint[1] - midpoint[1]) > 250.0

        perimeter_index = perimeter.each_index.find do |index|
          perimeter_first = perimeter[index]
          perimeter_second = perimeter[(index + 1) % perimeter.length]
          direct = distance_3d(first, perimeter_first) < 5.0 && distance_3d(second, perimeter_second) < 5.0
          reverse = distance_3d(first, perimeter_second) < 5.0 && distance_3d(second, perimeter_first) < 5.0
          direct || reverse
        end
        insert = inserts.find { |candidate| segment_matches?(edge, [candidate['first'], candidate['second']], 5.0) }
        if perimeter_index
          perimeter_first = perimeter[perimeter_index]
          perimeter_second = perimeter[(perimeter_index + 1) % perimeter.length]
          edge_dx = perimeter_second[0] - perimeter_first[0]
          edge_dy = perimeter_second[1] - perimeter_first[1]
          edge_length = Math.hypot(edge_dx, edge_dy)
          inward = [-edge_dy / edge_length, edge_dx / edge_length]
          setback = Float(setbacks.fetch(perimeter_index.to_s, 200.0))
          # Recess only the cladding backing, not the outer verge's support span.
          setback -= Float(parameters.fetch('gable_extra_setbacks_mm', {}).fetch(perimeter_index.to_s, 0.0))
        elsif insert
          insert_midpoint = interpolate(Array(insert.fetch('first')), Array(insert.fetch('second')), 0.5)
          insert_back = Array(insert.fetch('back'))
          inward_x = insert_back[0] - insert_midpoint[0]
          inward_y = insert_back[1] - insert_midpoint[1]
          inward_length = Math.hypot(inward_x, inward_y)
          next if inward_length <= 1.0
          inward = [inward_x / inward_length, inward_y / inward_length]
          setback = Float(insert.fetch('cladding_setback_mm', 200.0))
        else
          next
        end

        insert_courses=insert && root.get_attribute(D,'insert_receiver_courses_json')
        verge_seating=insert_courses ? RoofTrussBlocks.insert_frame_seating_mm(parameters,insert.fetch('pitch_degrees')) : roof_frame_seating_mm(parameters)
        fly_drop = fly_depth / (2.0 * Math.cos(Float(insert ? insert.fetch('pitch_degrees') : parameters['pitch_degrees']).degrees)) +
          verge_seating
        fly = root.entities.add_group
        fly.name = "Gable #{gable_index + 1} carrier verge — fly rafters and outriggers"
        fly.layer = Sketchup.active_model.layers['SB_ROOF_FRAMING'] || Sketchup.active_model.layers.add('SB_ROOF_FRAMING')
        timber_first = move_plan_toward(first, ridge_endpoint, fascia_end_clearance_mm(parameters))
        timber_second = move_plan_toward(second, ridge_endpoint, fascia_end_clearance_mm(parameters))
        left = [timber_first[0] + inward[0] * carrier_setback,
          timber_first[1] + inward[1] * carrier_setback, timber_first[2] - fly_drop]
        peak = [ridge_endpoint[0] + inward[0] * carrier_setback,
          ridge_endpoint[1] + inward[1] * carrier_setback, ridge_endpoint[2] - fly_drop]
        right = [timber_second[0] + inward[0] * carrier_setback,
          timber_second[1] + inward[1] * carrier_setback, timber_second[2] - fly_drop]
        plumb_member(fly, 'Carrier verge / fly rafter left', [left, peak], width, fly_depth, material, fly.layer)
        plumb_member(fly, 'Carrier verge / fly rafter right', [peak, right], width, fly_depth, material, fly.layer)
        fly.set_attribute(D, 'role', 'gable_verge_support')
        fly.set_attribute(D,'insert_gable_index',inserts.index(insert)) if insert
        fly.set_attribute(D, 'requires_engineering_review', true)
        fly.set_attribute(D, 'perimeter_edge_index', perimeter_index) if perimeter_index && Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index)

        direction = [dx / length, dy / length]
        # Work from each eave corner up to the apex so the fly rafter is
        # supported on both raking sides.  A whole-width spacing pass can
        # otherwise leave only one central outrigger on a narrow porch gable.
        half_length = length / 2.0
        half_bays = [(half_length / spacing).ceil, 1].max
        half_stations = (1..half_bays).map { |index| half_length * index / half_bays }
        stations = (half_stations + half_stations[0...-1].map { |distance| length - distance }).sort
        insert_index=inserts.index(insert) if insert
        receiver_courses=insert && root.get_attribute(D,'insert_receiver_courses_json')
        receiver_courses=receiver_courses && JSON.parse(receiver_courses)[insert_index]
        if receiver_courses
          cross=receiver_courses.fetch('cross')
          stations=receiver_courses.fetch('receiver_courses').map{|station|(station-first[cross])/direction[cross]}.sort
        end
        stations.each do |distance|
          side_distance = [distance, length - distance].min
          fraction = distance <= length / 2.0 ? distance / (length / 2.0) : (length - distance) / (length / 2.0)
          surface_z = if distance <= length / 2.0
            first[2] + (ridge_endpoint[2] - first[2]) * fraction
          else
            second[2] + (ridge_endpoint[2] - second[2]) * fraction
          end
          available_depth = insert ? Float(insert.fetch('runback_mm')) * 2.0 * side_distance / length : setback + frame_spacing + width
          support_depth = [setback + frame_spacing, available_depth - width].min
          next if support_depth <= carrier_setback + width
          boundary_x = first[0] + direction[0] * distance
          boundary_y = first[1] + direction[1] * distance
          full_gable = perimeter_index && construction.start_with?('Trussed') && Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index)
          rolled = (full_gable || receiver_courses) && (distance-half_length).abs>0.000001
          local_pitch=Float(insert ? insert.fetch('pitch_degrees') : parameters['pitch_degrees']).degrees
          across_hint = if rolled
            sign = distance<half_length ? 1.0 : -1.0
            Geom::Vector3d.new(direction[0]*Math.cos(local_pitch),
              direction[1]*Math.cos(local_pitch),sign*Math.sin(local_pitch))
          end
          half_depth = rolled ? depth/(2*Math.cos(local_pitch)) : depth/2.0
          outside = [boundary_x + inward[0] * carrier_setback,
            boundary_y + inward[1] * carrier_setback,
            surface_z - half_depth - verge_seating]
          inside = [boundary_x + inward[0] * support_depth,
            boundary_y + inward[1] * support_depth, outside[2]]
          part = member(fly, "Gable outrigger #{count + 1} — connections unverified",
            [outside, inside], width, depth, material, fly.layer, across_hint)
          part.set_attribute(D,'member_across_hint_json',across_hint.to_a.to_json) if across_hint
          part.set_attribute(D,'gable_ridge_outrigger',true) if (full_gable || receiver_courses) && !rolled
          count += 1
        end
        if receiver_courses
          RoofTrussBlocks.connect_insert_gable(self,root,fly,parameters,inward,material,insert_index)
          RoofTrussBlocks.profile_full_gable_ridge(self,fly)
        elsif perimeter_index && construction.start_with?('Trussed') && root.get_attribute(D,'truss_block_plan_json')
          RoofTrussBlocks.connect_full_gable(self,root,fly,parameters,inward,material)
        end
      end
      count
    end

    def build_gable_trusses(root, parameters, network, material)
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      tan_pitch = Math.tan(pitch)
      # Raking/gable-end trusses sit below the roof plane so the outriggers can
      # pass over their top chords and carry the outside fly rafter.
      drop = depth / (2.0 * Math.cos(pitch)) +
        Float(parameters.fetch('outrigger_depth_mm', 90.0)) + roof_frame_seating_mm(parameters)
      perimeter = perimeter_points(parameters).map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
      setbacks = parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
      insert_gables = Array(parameters['resolved_insert_gables'])
      cladding_clearance = Float(parameters.fetch('gable_truss_cladding_clearance_mm', 2.0))
      raise 'Gable-truss cladding clearance must be 0.5–25mm' unless cladding_clearance.between?(0.5, 25.0)
      count = 0
      removed_count = 0
      Array(network['gable']).each_with_index do |edge, gable_index|
        first, second = edge
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        length = Math.hypot(dx, dy)
        next if length < spacing
        midpoint = interpolate(first, second, 0.5)
        ridge_endpoint = Array(network['ridge']).flatten(1).min_by do |point|
          Math.hypot(point[0] - midpoint[0], point[1] - midpoint[1])
        end
        next unless ridge_endpoint
        next if Math.hypot(ridge_endpoint[0] - midpoint[0], ridge_endpoint[1] - midpoint[1]) > 250.0
        perimeter_index = perimeter.each_index.find do |index|
          perimeter_first = perimeter[index]
          perimeter_second = perimeter[(index + 1) % perimeter.length]
          direct = distance_3d(first, perimeter_first) < 5.0 && distance_3d(second, perimeter_second) < 5.0
          reverse = distance_3d(first, perimeter_second) < 5.0 && distance_3d(second, perimeter_first) < 5.0
          direct || reverse
        end
        front_eave_insert = nil
        if perimeter_index
          perimeter_first = perimeter[perimeter_index]
          perimeter_second = perimeter[(perimeter_index + 1) % perimeter.length]
          edge_dx = perimeter_second[0] - perimeter_first[0]
          edge_dy = perimeter_second[1] - perimeter_first[1]
          edge_length = Math.hypot(edge_dx, edge_dy)
          inward = [-edge_dy / edge_length, edge_dx / edge_length]
          # The saved gable setback locates the cladding face. Move the truss
          # centreline behind its panel back face, then half a member width and
          # a small modelling
          # clearance inward.  The clearance prevents the truss face sharing
          # the cladding back-face plane and showing through in elevations.
          cladding_setback = Float(setbacks.fetch(perimeter_index.to_s, 0.0))
          panel_depth = Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index) ? 15.0 : 0.0
          frame_setback = cladding_setback + panel_depth + width / 2.0 + cladding_clearance
          edge_midpoint = interpolate(perimeter_first, perimeter_second, 0.5)
          edge_direction = [edge_dx / edge_length, edge_dy / edge_length]
          conflicts = root.entities.grep(Sketchup::Group).select do |candidate|
            next false unless %w[common_truss common_girder_truss].include?(candidate.get_attribute(D, 'layout'))
            centre = candidate.bounds.center
            relative = [centre.x.to_mm - edge_midpoint[0], centre.y.to_mm - edge_midpoint[1]]
            normal_offset = relative[0] * inward[0] + relative[1] * inward[1]
            along_offset = relative[0] * edge_direction[0] + relative[1] * edge_direction[1]
            normal_offset < frame_setback + spacing - 1.0 &&
              along_offset.abs <= edge_length / 2.0 + width
          end
          unless conflicts.empty?
            removed_count += conflicts.length
            root.entities.erase_entities(conflicts)
          end
          first, second = finished_wall_gable_endpoints(first, second, perimeter_index, parameters)
          translate = lambda do |point|
            [point[0] + inward[0] * frame_setback, point[1] + inward[1] * frame_setback, point[2]]
          end
          first = translate.call(first)
          second = translate.call(second)
          ridge_endpoint = translate.call(ridge_endpoint)
          dx = second[0] - first[0]
          dy = second[1] - first[1]
          length = Math.hypot(dx, dy)
          midpoint = interpolate(first, second, 0.5)
        else
          insert = insert_gables.find do |candidate|
            candidate['termination'] == 'front_eave' &&
              segment_matches?(edge, [candidate['first'], candidate['second']], 5.0)
          end
          if insert
            front_eave_insert = insert
            insert_first = Array(insert.fetch('first'))
            insert_second = Array(insert.fetch('second'))
            insert_back = Array(insert.fetch('back'))
            insert_midpoint = interpolate(insert_first, insert_second, 0.5)
            inward_x = Float(insert_back[0]) - insert_midpoint[0]
            inward_y = Float(insert_back[1]) - insert_midpoint[1]
            inward_length = Math.hypot(inward_x, inward_y)
            if inward_length > 1.0
              inward = [inward_x / inward_length, inward_y / inward_length]
              frame_setback = Float(insert.fetch('cladding_setback_mm', 200.0)) + width / 2.0 + cladding_clearance
              edge_direction = [dx / length, dy / length]
              conflicts = root.entities.grep(Sketchup::Group).select do |candidate|
                next false unless %w[common_truss common_girder_truss].include?(candidate.get_attribute(D, 'layout'))
                centre = candidate.bounds.center
                relative = [centre.x.to_mm - insert_midpoint[0], centre.y.to_mm - insert_midpoint[1]]
                normal_offset = relative[0] * inward[0] + relative[1] * inward[1]
                along_offset = relative[0] * edge_direction[0] + relative[1] * edge_direction[1]
                normal_offset < frame_setback + spacing - 1.0 &&
                  along_offset.abs <= length / 2.0 + width
              end
              unless conflicts.empty?
                removed_count += conflicts.length
                root.entities.erase_entities(conflicts)
              end
              translate = lambda do |point|
                [point[0] + inward[0] * frame_setback,
                  point[1] + inward[1] * frame_setback, point[2]]
              end
              first = translate.call(first)
              second = translate.call(second)
              ridge_endpoint = translate.call(ridge_endpoint)
              dx = second[0] - first[0]
              dy = second[1] - first[1]
              midpoint = interpolate(first, second, 0.5)
            end
          end
        end
        base_z = [first[2], second[2]].min
        lower_z = base_z - depth / 2.0 - 2.0
        full_gable = perimeter_index && Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index)
        member_drop = drop + (full_gable ? Float(parameters.fetch('outrigger_depth_mm',90.0))*(1/Math.cos(pitch)-1) : 0.0)
        peak = [ridge_endpoint[0], ridge_endpoint[1], ridge_endpoint[2] - member_drop]
        end_clearance = fascia_end_clearance_mm(parameters)
        heel_clearance = end_clearance
        if front_eave_insert
          panel_bottom = Float(parameters.fetch('front_insert_ceiling_level_mm',
            base_z - Float(parameters.fetch('fascia_depth_mm', 180.0))))
          chord_half_vertical = depth / (2.0 * Math.cos(pitch))
          chord_lower_at_eave = base_z - member_drop - chord_half_vertical
          heel_clearance = [heel_clearance,
            (panel_bottom + 2.0 - chord_lower_at_eave) / tan_pitch].max
        end
        chord_first = move_plan_toward(first, ridge_endpoint, heel_clearance)
        chord_second = move_plan_toward(second, ridge_endpoint, heel_clearance)
        bottom_first = move_plan_toward(first, ridge_endpoint, end_clearance)
        bottom_second = move_plan_toward(second, ridge_endpoint, end_clearance)
        if perimeter_index && Array(parameters['gable_edges']).map(&:to_i).include?(perimeter_index)
          source_points = perimeter_points(parameters)
          inactive = Array(parameters['gable_edges']) + Array(parameters['abutment_edges'])
          [chord_first, chord_second].each do |point|
            point[2] = perimeter.first[2] + CompoundRoof.roof_height_mm(point[0], point[1], source_points, inactive) * tan_pitch
          end
        end
        left_top = [chord_first[0], chord_first[1], chord_first[2] - member_drop]
        right_top = [chord_second[0], chord_second[1], chord_second[2] - member_drop]
        truss = root.entities.add_group
        truss.name = "Set-down raking gable-end truss #{gable_index + 1}"
        truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
        plumb_member(truss, 'Gable top chord left', [left_top, peak], width, depth, material, truss.layer)
        plumb_member(truss, 'Gable top chord right', [peak, right_top], width, depth, material, truss.layer)
        left_bottom = [bottom_first[0], bottom_first[1], lower_z]
        right_bottom = [bottom_second[0], bottom_second[1], lower_z]
        member(truss, 'Gable bottom chord', [left_bottom, right_bottom], width, depth, material, truss.layer)
        direction = [dx / length, dy / length]
        chord_undersides = [[left_top, peak], [peak, right_top]].map do |a, b|
          run = (b[0] - a[0]) * direction[0] + (b[1] - a[1]) * direction[1]
          raise 'Gable chord has no horizontal run' if run.abs <= 0.1

          slope = (b[2] - a[2]) / run
          gx, gy = direction.map { |value| value * slope }
          underside = a[2] - depth * Math.sqrt(1.0 + slope**2) / 2.0
          [gx, gy, -1.0, underside - gx * a[0] - gy * a[1]]
        end
        distance = spacing
        stud_index = 0
        while distance < length - spacing / 2.0
          x = first[0] + direction[0] * distance
          y = first[1] + direction[1] * distance
          top_z = chord_undersides.map { |gx, gy, _, offset| gx * x + gy * y + offset }.min
          if top_z > lower_z + web_depth
            stud_across = inward && Geom::Vector3d.new(inward[0], inward[1], 0)
            allowance = chord_undersides.map { |gx, gy, _, _| Math.hypot(gx, gy) }.max * Math.hypot(width, web_depth)
            bottom = [x, y, lower_z]
            vertical = member(truss, "Gable vertical #{stud_index + 1}", [bottom, [x, y, top_z + allowance]],
              width, web_depth, material, truss.layer, stud_across)
            chord_undersides.each { |plane| RoofTrussBlocks.clip_member(vertical, plane) }
            vertical.set_attribute(D, 'member_coordinates_json', [bottom, [x, y, top_z]].to_json)
            vertical.set_attribute(D, 'length_mm', top_z - lower_z)
            stud_index += 1
          end
          distance += spacing
        end
        truss.set_attribute(D, 'role', 'roof_truss')
        truss.set_attribute(D, 'layout', 'gable_truss')
        truss.set_attribute(D, 'requires_engineering_review', true)
        count += 1
      end
      count - removed_count
    end

    # A true hip end is identified by two hips sharing a ridge point and ending
    # at two eave corners. Cross-sections at the truss spacing form trapezoids:
    # the sloping chords follow the side roof planes and the horizontal chord
    # follows the end roof plane. This is the geometric basis of truncated
    # standard and truncated girder trusses.
    def build_hip_truss_families(root, parameters, network, material)
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      count = 0
      perimeter = perimeter_points(parameters).map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
      base_z = perimeter.first[2]
      hips = Array(network['hip']).map { |points| points.sort_by { |point| point[2] } }
      handled = {}
      hips.group_by { |_eave, peak| peak.map { |value| value.round(1) } }.each_with_index do |(_key, pair), hip_end_index|
        next unless pair.length == 2
        next unless pair.all? { |eave, _peak| (eave[2] - base_z).abs < 5.0 }
        pair.each { |hip| handled[hip.object_id] = true }
        first_eave, peak = pair[0]
        second_eave = pair[1][0]
        midpoint = interpolate(first_eave, second_eave, 0.5)
        dx = peak[0] - midpoint[0]
        dy = peak[1] - midpoint[1]
        end_length = Math.hypot(dx, dy)
        next if end_length < spacing
        direction = [dx / end_length, dy / end_length]
        distances = station_distances(end_length, spacing, spacing / 2.0)
        base_fraction = distances.empty? ? 0.5 : [distances.last / end_length, 0.95].min
        own_hip_tops = []
        pair.each_with_index do |(eave, hip_peak), side_index|
          hip = root.entities.add_group
          hip.name = "Hip end #{hip_end_index + 1} — hip truss #{side_index + 1}"
          hip.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          start = [eave[0], eave[1], eave[2] - drop]
          finish = [hip_peak[0], hip_peak[1], hip_peak[2] - drop]
          own_hip_tops << member(hip, 'Hip top chord', [start, finish], width, depth, material, hip.layer)
          lower_z = base_z - depth / 2.0 - 2.0
          bottom_start = [eave[0], eave[1], lower_z]
          base_plan_finish = interpolate(eave, hip_peak, base_fraction)
          bottom_finish = [base_plan_finish[0], base_plan_finish[1], lower_z]
          back_top_surface = interpolate(eave, hip_peak, base_fraction)
          back_top = [back_top_surface[0], back_top_surface[1], back_top_surface[2] - drop]
          member(hip, 'Hip base', [bottom_start, bottom_finish], width, depth, material, hip.layer)
          member(hip, 'Hip back', [bottom_finish, back_top], width, web_depth, material, hip.layer)
          member(hip, 'Hip creeper web', [interpolate(bottom_start, bottom_finish, 0.55), back_top], width, web_depth, material, hip.layer)
          hip.set_attribute(D, 'role', 'roof_truss')
          hip.set_attribute(D, 'layout', 'hip_truss')
          hip.set_attribute(D, 'requires_engineering_review', true)
          count += 1
          count += build_hip_creepers(root, parameters, material, perimeter, eave, hip_peak,
            "Hip end #{hip_end_index + 1}:#{side_index + 1}", drop, lower_z)
        end
        distances.each_with_index do |distance, station_index|
          fraction = distance / end_length
          left_surface = interpolate(first_eave, peak, fraction)
          right_surface = interpolate(second_eave, peak, fraction)
          left_eave = [first_eave[0] + direction[0] * distance, first_eave[1] + direction[1] * distance, first_eave[2]]
          right_eave = [second_eave[0] + direction[0] * distance, second_eave[1] + direction[1] * distance, second_eave[2]]
          lower_z = first_eave[2] - depth / 2.0 - 2.0
          left_top = [left_surface[0], left_surface[1], left_surface[2] - drop]
          right_top = [right_surface[0], right_surface[1], right_surface[2] - drop]
          left_chord_start = [left_eave[0], left_eave[1], left_eave[2] - drop]
          right_chord_start = [right_eave[0], right_eave[1], right_eave[2] - drop]
          if left_top[2] - lower_z < depth / 2.0
            record_fit_skip(root, "Hip end #{hip_end_index + 1} station #{station_index + 1}",
              'truncated_peak_depth', left_top[2] - lower_z, depth / 2.0)
            next
          end
          family = station_index == distances.length - 1 ? 'truncated_girder_truss' : 'truncated_truss'
          truss = root.entities.add_group
          truss.name = "Hip end #{hip_end_index + 1} — #{family.tr('_', ' ')} #{station_index + 1}"
          truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          left_arm = member(truss, 'Left top chord', [left_chord_start, left_top], width, depth, material, truss.layer)
          right_arm = member(truss, 'Right top chord', [right_top, right_chord_start], width, depth, material, truss.layer)
          cap_z = RoofTrussBlocks.truncated_cap_z(own_hip_tops.compact, [left_top, right_top], width, depth, left_top[2])
          cap_ends = [left_top, right_top].map { |point| [point[0], point[1], cap_z] }
          cap = RoofTrussBlocks.build_truncated_cap(self, truss, 'Horizontal top chord', cap_ends, width, depth, material, [left_arm, right_arm].compact)
          left_bottom = [left_eave[0], left_eave[1], lower_z]
          right_bottom = [right_eave[0], right_eave[1], lower_z]
          bottom = member(truss, 'Bottom chord', [left_bottom, right_bottom], width, depth, material, truss.layer)
          unless RoofTrussBlocks.build_truncated_webs(self, truss, parameters, material, [left_arm, cap, right_arm].compact, cap, bottom)
            record_fit_skip(root, "Hip end #{hip_end_index + 1} station #{station_index + 1}", 'fitted_truncated_chord_depth', JSON.parse(cap.get_attribute(D, 'member_coordinates_json')).first[2] - lower_z, depth + 2)
            root.entities.erase_entities(truss)
            next
          end
          truss.set_attribute(D, 'role', 'roof_truss')
          truss.set_attribute(D, 'layout', family)
          truss.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end

      end
      hips.reject { |hip| handled[hip.object_id] }.each_with_index do |(eave, peak), zone_index|
        next unless (eave[2] - base_z).abs < 5.0 && peak[2] > base_z + 100.0
        corner_index = perimeter.each_index.min_by do |index|
          point = perimeter[index]
          Math.hypot(point[0] - eave[0], point[1] - eave[1])
        end
        next unless Math.hypot(perimeter[corner_index][0] - eave[0], perimeter[corner_index][1] - eave[1]) < 5.0
        peak_clearance = [depth / 2.0 * Math.sin(pitch) + 2.0, web_depth / 2.0 + 2.0].max
        framing_peak = trim_point_from_abutment(peak, eave, network, peak_clearance)
        hip_group = root.entities.add_group
        hip_group.name = "One-sided hip zone #{zone_index + 1} — hip truss"
        hip_group.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
        top_start = [eave[0], eave[1], eave[2] - drop]
        top_finish = [framing_peak[0], framing_peak[1], framing_peak[2] - drop]
        lower_z = base_z - depth / 2.0 - 2.0
        bottom_start = [eave[0], eave[1], lower_z]
        hip_run = Math.hypot(framing_peak[0] - eave[0], framing_peak[1] - eave[1])
        base_fraction = [[1.0 - spacing / [hip_run, spacing].max, 0.45].max, 0.9].min
        base_plan_finish = interpolate(eave, framing_peak, base_fraction)
        bottom_finish = [base_plan_finish[0], base_plan_finish[1], lower_z]
        back_top_surface = interpolate(eave, framing_peak, base_fraction)
        back_top = [back_top_surface[0], back_top_surface[1], back_top_surface[2] - drop]
        member(hip_group, 'Hip top chord', [top_start, top_finish], width, depth, material, hip_group.layer)
        member(hip_group, 'Hip base', [bottom_start, bottom_finish], width, depth, material, hip_group.layer)
        member(hip_group, 'Hip back', [bottom_finish, back_top], width, web_depth, material, hip_group.layer)
        member(hip_group, 'Hip creeper web', [interpolate(bottom_start, bottom_finish, 0.55), back_top], width, web_depth, material, hip_group.layer)
        hip_group.set_attribute(D, 'role', 'roof_truss')
        hip_group.set_attribute(D, 'layout', 'hip_truss')
        hip_group.set_attribute(D, 'requires_engineering_review', true)
        count += 1
        count += build_hip_creepers(root, parameters, material, perimeter, eave, framing_peak,
          "One-sided hip zone #{zone_index + 1}", drop, lower_z)
      end
      RoofTrussBlocks.finish_primary_cap_webs(self, root, parameters, material)
      count
    end

    def trim_point_from_abutment(point, toward, network, clearance_mm)
      touching = Array(network['abutment']).any? do |segment|
        point_segment_distance_2d(point, segment[0], segment[1]) <= 5.0
      end
      return point unless touching
      run = Math.hypot(toward[0] - point[0], toward[1] - point[1])
      return point if run <= clearance_mm
      interpolate(point, toward, [clearance_mm / run, 0.25].min)
    end

    # Each hip has creepers from both adjoining eaves. Generating these from
    # the roof-zone boundary prevents the open triangular bays that appeared
    # when only the truncated trusses were created.
    def build_hip_creepers(root, parameters, material, perimeter, eave, peak, label, drop, lower_z)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      base_z = perimeter.first[2]
      corner_index = perimeter.each_index.min_by do |index|
        Math.hypot(perimeter[index][0] - eave[0], perimeter[index][1] - eave[1])
      end
      return 0 unless Math.hypot(perimeter[corner_index][0] - eave[0], perimeter[corner_index][1] - eave[1]) < 5.0
      count = 0
      neighbours = [perimeter[(corner_index - 1) % perimeter.length], perimeter[(corner_index + 1) % perimeter.length]]
      neighbours.each_with_index do |neighbour, side_index|
        edge_dx = neighbour[0] - eave[0]
        edge_dy = neighbour[1] - eave[1]
        edge_length = Math.hypot(edge_dx, edge_dy)
        next if edge_length < spacing
        edge_direction = [edge_dx / edge_length, edge_dy / edge_length]
        projected_run = (peak[0] - eave[0]) * edge_direction[0] + (peak[1] - eave[1]) * edge_direction[1]
        limit = [projected_run, edge_length].min
        next if limit < spacing
        distances = station_distances(limit, spacing, spacing / 2.0)
        tail = limit - width / 2.0
        if tail > 0.0 && (distances.empty? || tail - distances.last > spacing / 4.0)
          distances << tail
        end
        distances.each_with_index do |distance, creeper_index|
          fraction = distance / projected_run
          eave_point = [eave[0] + edge_direction[0] * distance, eave[1] + edge_direction[1] * distance, base_z]
          hip_point = interpolate(eave, peak, fraction)
          creeper = root.entities.add_group
          creeper.name = "#{label} — creeper #{side_index + 1}:#{creeper_index + 1}"
          creeper.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          creeper_top_start = [eave_point[0], eave_point[1], base_z - drop]
          creeper_top_finish = [hip_point[0], hip_point[1], hip_point[2] - drop]
          creeper_bottom_start = [eave_point[0], eave_point[1], lower_z]
          creeper_bottom_finish = [hip_point[0], hip_point[1], lower_z]
          member(creeper, 'Creeper top chord', [creeper_top_start, creeper_top_finish], width, depth, material, creeper.layer)
          member(creeper, 'Creeper bottom chord', [creeper_bottom_start, creeper_bottom_finish], width, depth, material, creeper.layer)
          member(creeper, 'Creeper web', [interpolate(creeper_bottom_start, creeper_bottom_finish, 0.5), interpolate(creeper_top_start, creeper_top_finish, 0.5)], width, web_depth, material, creeper.layer)
          creeper.set_attribute(D, 'role', 'roof_truss')
          creeper.set_attribute(D, 'layout', 'creeper_truss')
          creeper.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end
      end
      count
    end

    # Long high-level hips between two ridge endpoints need their own stations.
    # Generate those stations parallel to the longer receiving bay so the
    # transition closes without sending diagonal gap fillers through it.
    def build_high_hip_transition_trusses(root, parameters, network, material)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      base_z = perimeter_points(parameters).first.z.to_mm
      lower_z = base_z - depth / 2.0 - 2.0
      ridges = Array(network['ridge'])
      count = 0

      high_hips = Array(network['hip']).select { |points| points.all? { |point| point[2] > base_z + 100.0 } }
      high_hips.each_with_index do |hip, hip_index|
        matches = hip.map do |hip_point|
          high_hip_ridge_match(hip_point, ridges, high_hips)
        end
        next unless matches.all?
        parent_match, child_match = matches.sort_by { |_ridge, endpoint, other| -distance_3d(endpoint, other) }
        _parent_ridge, parent_point, parent_far = parent_match
        child_point = child_match[1]
        pdx = parent_far[0] - parent_point[0]
        pdy = parent_far[1] - parent_point[1]
        parent_length = Math.hypot(pdx, pdy)
        next if parent_length < spacing
        parent_direction = [pdx / parent_length, pdy / parent_length]
        projection = ((child_point[0] - parent_point[0]) * parent_direction[0] +
          (child_point[1] - parent_point[1]) * parent_direction[1]).abs
        next if projection < spacing
        transverse = [-parent_direction[1], parent_direction[0]]

        # Start at half-spacing beside the receiving bay. Starting a full
        # spacing away leaves a 900mm transition jump on a 600mm layout.
        station_limit = projection - width / 2.0
        distances = []
        distance = spacing / 2.0
        while distance < station_limit
          distances << distance
          distance += spacing
        end
        # A branch length that is not an exact spacing multiple otherwise
        # leaves a final open strip beside the valley/girder junction. Add a
        # closing station when the remaining tail is more than half a bay.
        if station_limit > 0.0 && (distances.empty? || station_limit - distances.last > spacing / 4.0)
          distances << station_limit
        end
        distances.each_with_index do |distance, station_index|
          fraction = distance / projection
          ridge_point = interpolate(parent_point, child_point, fraction)
          left_hit = section_boundary(ridge_point, [-transverse[0], -transverse[1]], network, width / 2.0)
          right_hit = section_boundary(ridge_point, transverse, network, width / 2.0)
          next unless left_hit && right_hit
          left = left_hit[:point]
          right = right_hit[:point]
          truss = root.entities.add_group
          truss.name = "High hip transition #{hip_index + 1} — truss #{station_index + 1}"
          truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          peak = [ridge_point[0], ridge_point[1], ridge_point[2] - drop]
          left_top = [left[0], left[1], left[2] - drop]
          right_top = [right[0], right[1], right[2] - drop]
          left_bottom = [left[0], left[1], lower_z]
          right_bottom = [right[0], right[1], lower_z]
          member(truss, 'Top chord left', [left_top, peak], width, depth, material, truss.layer)
          member(truss, 'Top chord right', [peak, right_top], width, depth, material, truss.layer)
          member(truss, 'Bottom chord', [left_bottom, right_bottom], width, depth, material, truss.layer)
          q1 = interpolate(left_top, peak, 0.5)
          q3 = interpolate(peak, right_top, 0.5)
          bottom_q1 = interpolate(left_bottom, right_bottom, 0.25)
          bottom_q3 = interpolate(left_bottom, right_bottom, 0.75)
          [[q1, bottom_q1], [bottom_q1, peak], [peak, bottom_q3], [bottom_q3, q3]].each_with_index do |points, web_index|
            member(truss, "Web #{web_index + 1}", points, width, web_depth, material, truss.layer)
          end
          truss.set_attribute(D, 'role', 'roof_truss')
          truss.set_attribute(D, 'layout', 'high_hip_transition_truss')
          truss.set_attribute(D, 'requires_engineering_review', true)
          count += 1
        end
      end
      count
    end

    def high_hip_ridge_match(point, ridges, high_hips)
      match = ridges.filter_map do |ridge|
        endpoint = ridge.min_by { |candidate| distance_3d(candidate, point) }
        next unless distance_3d(endpoint, point) < 250.0
        other = ridge.max_by { |candidate| distance_3d(candidate, point) }
        [ridge, endpoint, other]
      end.max_by { |_ridge, endpoint, other| distance_3d(endpoint, other) }
      return match if match

      incident = high_hips.select { |hip| hip.any? { |endpoint| distance_3d(endpoint, point) <= 0.1 } }
      return unless incident.length >= 3
      return unless incident.all? do |hip|
        opposite = hip.max_by { |endpoint| distance_3d(endpoint, point) }
        ridges.any? { |ridge| ridge.any? { |endpoint| distance_3d(endpoint, opposite) <= 0.1 } }
      end

      # A collapsed connecting ridge remains a shared junction, not a missing connection.
      [nil, point, point]
    end

    def connected_high_hip_junction?(parameters, network)
      base = perimeter_points(parameters).first.z.to_mm
      hips = Array(network['hip']).select { |edge| edge.all? { |point| point[2] > base + 100.0 } }
      hips.flatten(1).any? do |point|
        incident = hips.select { |edge| edge.any? { |endpoint| distance_3d(endpoint, point) <= 0.1 } }
        incident.length >= 3 && incident.all? do |edge|
          opposite = edge.max_by { |endpoint| distance_3d(endpoint, point) }
          Array(network['ridge']).any? { |ridge| ridge.any? { |endpoint| distance_3d(endpoint, opposite) <= 0.1 } }
        end
      end
    end

    def finish_junction_receiver_profiles(root, parameters, network)
      return 0 unless connected_high_hip_junction?(parameters, network)

      cuts = 0
      root.entities.grep(Sketchup::Group).each do |truss|
        next unless %w[truncated_truss truncated_girder_truss].include?(truss.get_attribute(D, 'layout'))
        members = truss.entities.grep(Sketchup::Group)
        tops = members.select { |part| ['Left top chord', 'Right top chord', 'Horizontal top chord'].include?(part.name) }
        planes = tops.map do |part|
          first, last = JSON.parse(part.get_attribute(D, 'member_coordinates_json'))
          dx, dy, dz = last.zip(first).map { |a, b| a - b }
          run2 = dx * dx + dy * dy
          raise 'Receiving top chord has no plan span' if run2 < 0.000001
          gx, gy = dz * dx / run2, dz * dy / run2
          half_depth = Float(part.get_attribute(D, 'section_mm').first) * Math.sqrt(1 + gx * gx + gy * gy) / 2
          [gx, gy, -1.0, first[2] - gx * first[0] - gy * first[1] + half_depth]
        end
        members.select { |part| ['Left web', 'Right web', 'Bottom chord'].include?(part.name) }.each do |part|
          planes.each do |plane|
            outside = part.entities.grep(Sketchup::Face).any? do |face|
              face.vertices.any? do |vertex|
                x, y, z = vertex.position.to_a.map(&:to_mm)
                plane[0] * x + plane[1] * y - z + plane[3] < -0.000001
              end
            end
            next unless outside
            # Preserve the receiver; trim only protrusions above its outer chord faces.
            RoofTrussBlocks.clip_member(part, plane)
            part.set_attribute(D, 'end_cut', 'outer_truss_profile')
            cuts += 1
          end
        end
      end
      cuts
    end

    # Continue the main-bay creepers across the narrow compound junction to
    # the matching contour on the branch roof. Both ends sit at the same roof
    # height, so these remain square section trusses rather than diagonal
    # infill. This closes the mirrored strips between a one-sided hip and the
    # first branch valley trusses.
    def build_junction_jack_extensions(root, parameters, network, material)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      tan_pitch = Math.tan(pitch)
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      base_z = perimeter_points(parameters).first.z.to_mm
      lower_z = base_z - depth / 2.0 - 2.0
      hips = Array(network['hip'])
      ridges = Array(network['ridge'])
      valleys = Array(network['valley'])
      count = 0

      hips.map { |points| points.sort_by { |point| point[2] } }.select do |eave, peak|
        (eave[2] - base_z).abs < 5.0 && peak[2] > base_z + 100.0
      end.each_with_index do |(hip_eave, hip_peak), junction_index|
        high_link = hips.find do |points|
          points.all? { |point| point[2] > base_z + 100.0 } &&
            points.any? { |point| distance_3d(point, hip_peak) < 250.0 }
        end
        next unless high_link
        next if distance_3d(high_link[0], high_link[1]) > spacing * 1.25
        branch_peak = high_link.max_by { |point| distance_3d(point, hip_peak) }
        ridge = ridges.find { |points| points.any? { |point| distance_3d(point, branch_peak) < 250.0 } }
        valley = valleys.find { |points| points.any? { |point| distance_3d(point, branch_peak) < 250.0 } }
        next unless ridge && valley

        ridge_origin = ridge.min_by { |point| distance_3d(point, branch_peak) }
        ridge_far = ridge.max_by { |point| distance_3d(point, branch_peak) }
        ridge_dx = ridge_far[0] - ridge_origin[0]
        ridge_dy = ridge_far[1] - ridge_origin[1]
        ridge_length = Math.hypot(ridge_dx, ridge_dy)
        next if ridge_length < spacing
        ridge_direction = [ridge_dx / ridge_length, ridge_dy / ridge_length]
        transverse = [-ridge_direction[1], ridge_direction[0]]
        valley_eave = valley.max_by { |point| distance_3d(point, branch_peak) }
        valley_vector = [valley_eave[0] - ridge_origin[0], valley_eave[1] - ridge_origin[1]]
        valley_sign = valley_vector[0] * transverse[0] + valley_vector[1] * transverse[1] <=> 0.0
        next if valley_sign.zero?
        outer_transverse = [-transverse[0] * valley_sign, -transverse[1] * valley_sign]
        half_run = (ridge_origin[2] - base_z) / tan_pitch
        run = [half_run, ridge_length].min
        next if run < spacing

        distance = spacing
        station_index = 0
        while distance < run - spacing / 2.0
          fraction = distance / half_run
          hip_surface = interpolate(hip_peak, hip_eave, fraction)
          branch_surface = [
            ridge_origin[0] + ridge_direction[0] * distance + outer_transverse[0] * distance,
            ridge_origin[1] + ridge_direction[1] * distance + outer_transverse[1] * distance,
            ridge_origin[2] - distance * tan_pitch
          ]
          if Math.hypot(branch_surface[0] - hip_surface[0], branch_surface[1] - hip_surface[1]) > width * 2.0
            truss = root.entities.add_group
            truss.name = "Junction jack zone #{junction_index + 1} — extension #{station_index + 1}"
            truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
            hip_top = [hip_surface[0], hip_surface[1], hip_surface[2] - drop]
            branch_top = [branch_surface[0], branch_surface[1], branch_surface[2] - drop]
            hip_bottom = [hip_surface[0], hip_surface[1], lower_z]
            branch_bottom = [branch_surface[0], branch_surface[1], lower_z]
            member(truss, 'Junction top chord', [hip_top, branch_top], width, depth, material, truss.layer)
            member(truss, 'Junction bottom chord', [hip_bottom, branch_bottom], width, depth, material, truss.layer)
            member(truss, 'Junction end web', [branch_bottom, branch_top], width, web_depth, material, truss.layer)
            if distance > spacing
              member(truss, 'Junction centre web', [interpolate(hip_bottom, branch_bottom, 0.5), interpolate(hip_top, branch_top, 0.5)], width, web_depth, material, truss.layer)
            end
            truss.set_attribute(D, 'role', 'roof_truss')
            truss.set_attribute(D, 'layout', 'junction_jack_truss')
            truss.set_attribute(D, 'requires_engineering_review', true)
            count += 1
          end
          station_index += 1
          distance += spacing
        end
      end
      count
    end

    # Two valleys rising from one re-entrant eave can enclose a bay that no
    # perimeter-normal jack reaches. Span that bay between its real valleys.
    def build_reentrant_valley_trusses(root, parameters, network, material)
      report=plan_coverage_report(root,parameters)
      return 0 if report[:passed]
      spacing=Float(parameters.fetch('frame_spacing_mm',600.0))
      width=Float(parameters.fetch('member_width_mm',45.0))
      depth=Float(parameters.fetch('truss_chord_depth_mm',140.0))
      web=Float(parameters.fetch('web_depth_mm',90.0))
      pitch=Float(parameters['pitch_degrees']).degrees
      drop=depth/(2*Math.cos(pitch))+roof_frame_seating_mm(parameters)
      perimeter=perimeter_points(parameters);base=perimeter.first.z.to_mm
      inactive=Array(parameters['gable_edges'])+Array(parameters['abutment_edges'])
      starts=Array(network['valley']).filter_map do |edge|
        low,high=edge.sort_by{|point|point[2]}
        [low,high] if (low[2]-base).abs<5 && high[2]>base+100
      end.group_by{|low,_|low.first(2).map{|value|value.round(3)}}
      count=0
      starts.each_value do |edges|
        next unless edges.length==2
        corner=edges.first.first
        vectors=edges.map{|low,high|[high[0]-low[0],high[1]-low[1]]}
        lengths=vectors.map{|x,y|Math.hypot(x,y)}
        next if lengths.any?{|length|length<=1}
        units=vectors.zip(lengths).map{|(x,y),length|[x/length,y/length]}
        next unless (units[0][0]*units[1][0]+units[0][1]*units[1][1]).abs<0.001
        axis=[units[0][0]+units[1][0],units[0][1]+units[1][1]]
        length=Math.hypot(*axis);axis.map!{|v|v/length}
        projections=vectors.map{|x,y|x*axis[0]+y*axis[1]};limit=projections.min
        next unless Array(report[:uncovered_points]).any? do |_,x,y|
          along=(x-corner[0])*axis[0]+(y-corner[1])*axis[1]
          across=((x-corner[0])*(-axis[1])+(y-corner[1])*axis[0]).abs
          along.between?(0,limit) && across<=along
        end
        station_distances(limit,spacing,spacing/2).each do |station|
          ends=edges.zip(projections).map{|(low,high),projection|interpolate(low,high,station/projection)}
          next if (ends[0][2]-ends[1][2]).abs>0.5
          next unless [0.0,0.25,0.5,0.75,1.0].all? do |fraction|
            point=interpolate(*ends,fraction)
            CompoundRoof.point_in_polygon_mm?(Geom::Point3d.new(point.map(&:mm)),perimeter) &&
              (base+CompoundRoof.roof_height_mm(point[0],point[1],perimeter,inactive)*Math.tan(pitch)-point[2]).abs<0.5
          end
          lower=base-depth/2-2
          if ends.first[2]-drop-lower<depth
            record_fit_skip(root, 'Reentrant valley truss', 'reentrant_peak_depth', ends.first[2]-drop-lower, depth)
            next
          end
          truss=root.entities.add_group;truss.name="Re-entrant valley bay — truss #{count+1}"
          truss.layer=Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
          top=ends.map{|x,y,z|[x,y,z-drop]};bottom=ends.map{|x,y,_|[x,y,lower]}
          plumb_member(truss,'Valley-bay top chord',top,width,depth,material,truss.layer)
          member(truss,'Valley-bay bottom chord',bottom,width,depth,material,truss.layer)
          2.times{|index|member(truss,"Valley-bay end web #{index+1}",[bottom[index],top[index]],width,web,material,truss.layer)}
          member(truss,'Valley-bay centre web',[interpolate(*bottom,0.5),interpolate(*top,0.5)],width,web,material,truss.layer)
          truss.set_attribute(D,'role','roof_truss');truss.set_attribute(D,'layout','reentrant_valley_truss')
          truss.set_attribute(D,'requires_engineering_review',true)
          count+=1
        end
      end
      count
    end

    # Close an isolated perimeter bay only after the structural bay, hip,
    # creeper and valley families have been generated. This is deliberately
    # limited to a modest one-bay miss; a larger gap remains a solver failure.
    # Each added jack runs square from a real eave bearing and stops at the
    # first ridge/hip/valley boundary of that roof plane.
    def build_coverage_jack_trusses(root, parameters, material)
      spacing = Float(parameters.fetch('frame_spacing_mm', 600.0))
      width = Float(parameters.fetch('member_width_mm', 45.0))
      depth = Float(parameters.fetch('truss_chord_depth_mm', 140.0))
      web_depth = Float(parameters.fetch('web_depth_mm', 90.0))
      pitch = Float(parameters['pitch_degrees']).degrees
      drop = depth / (2.0 * Math.cos(pitch)) + roof_frame_seating_mm(parameters)
      perimeter = perimeter_points(parameters)
      gables = Array(parameters['gable_edges']).map(&:to_i)
      inactive_edges = (gables + Array(parameters['abutment_edges']).map(&:to_i)).uniq
      base_z = perimeter.first.z.to_mm
      lower_z = base_z - depth / 2.0 - 2.0
      report = plan_coverage_report(root, parameters)
      return 0 if report[:passed] || report[:max_gap_mm] > spacing * 2.0
      created = []
      count = 0

      Array(report[:uncovered_points]).each do |_point_gap, point_x, point_y|
        break if count >= 8
        worst = [point_x, point_y]

        candidates = perimeter.each_index.filter_map do |edge_index|
          next if inactive_edges.include?(edge_index)
          first = perimeter[edge_index]
          second = perimeter[(edge_index + 1) % perimeter.length]
          a = [first.x.to_mm, first.y.to_mm]
          b = [second.x.to_mm, second.y.to_mm]
          [point_segment_distance_2d(worst, a, b), edge_index, a, b]
        end
        _gap, edge_index, first, second = candidates.min_by(&:first)
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        edge_length = Math.hypot(dx, dy)
        next if edge_length < spacing
        along = ((worst[0] - first[0]) * dx + (worst[1] - first[1]) * dy) / edge_length
        along = [[along, width].max, edge_length - width].min
        from_start = [[(along / spacing).round * spacing, width].max, edge_length - width].min
        from_finish = edge_length - [[((edge_length - along) / spacing).round * spacing, width].max, edge_length - width].min
        station = (from_start - along).abs <= (from_finish - along).abs ? from_start : from_finish
        next if created.any? { |existing_edge, existing_station| existing_edge == edge_index && (existing_station - station).abs < spacing / 4.0 }
        start = [first[0] + dx * station / edge_length, first[1] + dy * station / edge_length]
        left = [-dy / edge_length, dx / edge_length]
        probe = Geom::Point3d.new((start[0] + left[0] * 10.0).mm, (start[1] + left[1] * 10.0).mm, perimeter.first.z)
        inward = if CompoundRoof.point_in_polygon_mm?(probe, perimeter)
          left
        else
          [-left[0], -left[1]]
        end
        finish = trace_from_eave_to_skeleton(start, inward, edge_index, perimeter, inactive_edges, pitch)
        next unless finish
        span = Math.hypot(finish[0] - start[0], finish[1] - start[1])
        next if span < spacing / 2.0

        truss = root.entities.add_group
        truss.name = "Perimeter jack edge #{edge_index + 1} — truss #{count + 1}"
        truss.layer = Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
        top_start = [start[0], start[1], base_z - drop]
        top_finish = [finish[0], finish[1], finish[2] - drop]
        bottom_start = [start[0], start[1], lower_z]
        bottom_finish = [finish[0], finish[1], lower_z]
        member(truss, 'Jack top chord', [top_start, top_finish], width, depth, material, truss.layer)
        member(truss, 'Jack bottom chord', [bottom_start, bottom_finish], width, depth, material, truss.layer)
        member(truss, 'Jack end web', [bottom_finish, top_finish], width, web_depth, material, truss.layer)
        member(truss, 'Jack centre web', [interpolate(bottom_start, bottom_finish, 0.5), interpolate(top_start, top_finish, 0.5)], width, web_depth, material, truss.layer)
        truss.set_attribute(D, 'role', 'roof_truss')
        truss.set_attribute(D, 'layout', 'perimeter_jack_truss')
        truss.set_attribute(D, 'bearing_edge', edge_index)
        truss.set_attribute(D, 'requires_engineering_review', true)
        created << [edge_index, station]
        count += 1
      end
      count
    end

    def trace_from_eave_to_skeleton(start, direction, edge_index, perimeter, gables, pitch)
      step = 20.0
      last = [start[0] + direction[0] * step, start[1] + direction[1] * step]
      return nil unless active_edge(last, perimeter, gables) == edge_index
      last_height = CompoundRoof.roof_height_mm(last[0], last[1], perimeter, gables)
      outside = nil
      distance = step * 2.0
      3000.times do
        point = [start[0] + direction[0] * distance, start[1] + direction[1] * distance]
        current_index = active_edge(point, perimeter, gables)
        current_height = current_index ? CompoundRoof.roof_height_mm(point[0], point[1], perimeter, gables) : nil
        if current_index != edge_index || current_height < last_height - 0.5
          outside = point
          break
        end
        last = point
        last_height = current_height
        distance += step
      end
      return nil unless outside
      16.times do
        midpoint = [(last[0] + outside[0]) / 2.0, (last[1] + outside[1]) / 2.0]
        current_index = active_edge(midpoint, perimeter, gables)
        current_height = current_index ? CompoundRoof.roof_height_mm(midpoint[0], midpoint[1], perimeter, gables) : nil
        if current_index == edge_index && current_height >= last_height - 0.5
          last = midpoint
          last_height = current_height
        else
          outside = midpoint
        end
      end
      [last[0], last[1], perimeter.first.z.to_mm + last_height * Math.tan(pitch)]
    end

    def distance_3d(first, second)
      Math.sqrt(first.zip(second).sum { |a, b| (a - b)**2 })
    end

    def local_zone_span(ridge, ridge_axis, perimeter, gables, pitch_radians)
      transverse = ridge_axis == 'X' ? [0.0, 1.0] : [1.0, 0.0]
      ridge_direction = ridge_axis == 'X' ? [1.0, 0.0] : [0.0, 1.0]
      sides = [-1.0, 1.0].map do |sign|
        direction = [transverse[0] * sign, transverse[1] * sign]
        side = trace_zone_boundary(ridge[0], ridge[1], direction, perimeter, gables, pitch_radians)
        next unless side
        first = perimeter[side[:edge_index]]
        second = perimeter[(side[:edge_index] + 1) % perimeter.length]
        edge_direction = [second.x.to_mm - first.x.to_mm, second.y.to_mm - first.y.to_mm]
        cross = edge_direction[0] * ridge_direction[1] - edge_direction[1] * ridge_direction[0]
        side.merge(parallel: cross.abs < 1.0)
      end
      return nil if sides.any?(&:nil?)
      sides
    end

    def trace_zone_boundary(start_x, start_y, direction, perimeter, gables, pitch_radians)
      seed_distance = 10.0
      seed = [start_x + direction[0] * seed_distance, start_y + direction[1] * seed_distance]
      plane_index = active_edge(seed, perimeter, gables)
      return nil unless plane_index
      last = seed
      last_height = CompoundRoof.roof_height_mm(last[0], last[1], perimeter, gables)
      outside = nil
      monotonic_limit = false
      first_delta = nil
      step = 20.0
      distance = seed_distance + step
      3000.times do
        point = [start_x + direction[0] * distance, start_y + direction[1] * distance]
        current_index = active_edge(point, perimeter, gables)
        current_height = current_index ? CompoundRoof.roof_height_mm(point[0], point[1], perimeter, gables) : nil
        delta = current_height ? current_height - last_height : nil
        # A valid truss top chord travels monotonically down one roof plane.
        # Stop at an internal eave/valley trough instead of drawing a chord
        # across the next roof bay when the envelope begins rising or changes
        # gradient at a reflex-corner transition.
        if delta && (delta > 0.5 || (first_delta && (delta - first_delta).abs > 0.5))
          outside = point
          monotonic_limit = true
          break
        elsif current_index != plane_index
          outside = point
          break
        end
        last = point
        last_height = current_height
        first_delta ||= delta
        distance += step
      end
      return nil unless outside
      unless monotonic_limit
        16.times do
          midpoint = [(last[0] + outside[0]) / 2.0, (last[1] + outside[1]) / 2.0]
          if active_edge(midpoint, perimeter, gables) == plane_index
            last = midpoint
          else
            outside = midpoint
          end
        end
      end
      surface_z = perimeter.first.z.to_mm +
        CompoundRoof.roof_height_mm(last[0], last[1], perimeter, gables) *
        Math.tan(pitch_radians)
      { endpoint: [last[0], last[1], surface_z], support_z: surface_z, edge_index: plane_index }
    end

    def station_distances(length, spacing, margin)
      usable = length - margin * 2
      return [length / 2.0] if usable <= spacing
      count = (usable / spacing).floor + 1
      gap = usable / [count - 1, 1].max
      Array.new(count) { |index| margin + gap * index }
    end

    def interpolate(first, second, fraction)
      first.zip(second).map { |a, b| a + (b - a) * fraction }
    end

    def move_plan_toward(first, second, distance_mm)
      run = Math.hypot(second[0] - first[0], second[1] - first[1])
      return first.dup if run <= distance_mm || distance_mm <= 0.0
      interpolate(first, second, distance_mm / run)
    end

    def finished_wall_gable_endpoints(first, second, perimeter_index, parameters)
      wall_points = CompoundRoof.full_gable_wall_edge(parameters,perimeter_index)
      return [first, second] unless wall_points
      dx = second[0] - first[0]
      dy = second[1] - first[1]
      length_squared = dx * dx + dy * dy
      return [first, second] if length_squared <= 1.0
      fractions = wall_points.map do |point|
        ((point[0] - first[0]) * dx + (point[1] - first[1]) * dy) / length_squared
      end.sort.map { |fraction| [[fraction, 0.0].max, 1.0].min }
      return [first, second] if fractions[1] - fractions[0] <= 1.0 / Math.sqrt(length_squared)
      [interpolate(first, second, fractions[0]), interpolate(first, second, fractions[1])]
    end

    def fascia_end_clearance_mm(parameters)
      Float(parameters.fetch('fascia_thickness_mm', 20.0)) + 2.0
    end

    def perimeter_points(parameters)
      CompoundRoof.parameter_points(parameters)
    end

    # The finished roof surface is the underside reference for the sheet.  The
    # blanket sits immediately below it, then the battens, then the primary
    # roof framing.  Keep a small modelling clearance so coincident faces do
    # not read as interpenetrating members in section views.
    def roof_frame_seating_mm(parameters)
      blanket = parameters.fetch('show_blanket', true) ?
        Float(parameters.fetch('blanket_installed_mm', 10.0)) : 0.0
      battens = parameters.fetch('show_battens', true) ?
        Float(parameters.fetch('batten_depth_mm', 35.0)) : 0.0
      blanket + battens + 2.0
    end

    def roof_timber_material(model, width, depth)
      # SBG library names use the nominal section with the larger dimension
      # first (for example 190x45 rafters and 70x35 battens).
      dimensions = [Float(width).round, Float(depth).round].sort.reverse
      size = dimensions.join('x')
      records = LibraryAdapter.materials_for('wall.framing')
      record = records.find { |item| item['name'] == "#{size} H2 Timber Structural" } ||
        records.find { |item| item['name'] == "#{size} Timber Structural" } ||
        LibraryAdapter.framing_section(*dimensions)
      return Catalogue.material(model, "SB Roof timber — #{size} provisional", [186, 151, 105]) unless record
      Catalogue.library_material(model, record['id'], record['name'], [186, 151, 105])
    end

    def resolved_member_material(material, width, depth)
      material.respond_to?(:call) ? material.call(width, depth) : material
    end

    def apply_timber_identity(group, material)
      return unless material
      library_id = material.get_attribute('solid_building_group_build', 'library_material_id')
      group.set_attribute(D, 'material_id', library_id) if library_id
      group.set_attribute(D, 'timber_material', material.display_name)
    end

    def member(parent, name, coordinates, width, depth, material, layer, across_hint = nil)
      first, second = coordinates.map { |xyz| Geom::Point3d.new(xyz.map { |value| Float(value).mm }) }
      axis = second - first
      return if axis.length.to_mm <= 1.0
      length = axis.length
      axis.normalize!
      across = across_hint ? Geom::Vector3d.new(*across_hint.to_a) : Z_AXIS.cross(axis)
      if !across_hint && across.length.to_f<1.0e-6 && name.match?(/web|hip back/i)
        chord=parent.entities.grep(Sketchup::Group).find { |part| part.name.match?(/bottom chord|hip base/i) && part.get_attribute(D,'member_coordinates_json') }
        if chord
          ends=JSON.parse(chord.get_attribute(D,'member_coordinates_json'))
          span=Geom::Vector3d.new(*ends[1].zip(ends[0]).map { |b,a| (b-a).mm })
          across=Z_AXIS.cross(span)
        end
      end
      across = Geom::Vector3d.new(0, 1, 0) if across.to_a.sum { |value| value.abs } < 1.0e-6
      across.normalize!
      up = axis.cross(across)
      up.reverse! if up.z < 0
      up.normalize!
      points = begin
        [
          first.offset(across, -width.mm / 2.0).offset(up, -depth.mm / 2.0),
          first.offset(across, width.mm / 2.0).offset(up, -depth.mm / 2.0),
          first.offset(across, width.mm / 2.0).offset(up, depth.mm / 2.0),
          first.offset(across, -width.mm / 2.0).offset(up, depth.mm / 2.0)
        ]
      rescue StandardError => error
        raise "#{name} section failed: #{error.message}; axis=#{axis.to_a.inspect}; across=#{across.to_a.inspect}; up=#{up.to_a.inspect}; section=#{width}x#{depth}"
      end
      group = parent.entities.add_group
      group.name = name
      group.layer = layer
      applied_material = resolved_member_material(material, width, depth)
      face = group.entities.add_face(points)
      raise "#{name} could not form its section" unless face
      face.reverse! if face.normal.dot(axis) < 0
      face.pushpull(length)
      group.entities.grep(Sketchup::Face).each { |item| item.material = applied_material; item.back_material = applied_material }
      raise "#{name} is not a valid solid" unless group.manifold?
      group.set_attribute(D, 'length_mm', length.to_mm)
      group.set_attribute(D, 'section_mm', [depth, width])
      group.set_attribute(D, 'member_coordinates_json', coordinates.map { |xyz| xyz.map { |value| Float(value) } }.to_json)
      group.set_attribute(D, 'member_builder', 'standard')
      apply_timber_identity(group, applied_material) if material.respond_to?(:call)
      group
    end

    # Sloping members at a gable terminate on vertical planes, matching the
    # approved rectangular SBG gable assembly instead of projecting through
    # the verge with perpendicular end cuts.
    def plumb_member(parent, name, coordinates, width, depth, material, layer)
      first, second = coordinates.map { |xyz| Geom::Point3d.new(xyz.map { |value| Float(value).mm }) }
      dx = second.x - first.x
      dy = second.y - first.y
      plan = Math.hypot(dx.to_mm, dy.to_mm)
      return member(parent, name, coordinates, width, depth, material, layer) if plan <= 1.0
      slope = (second.z.to_mm - first.z.to_mm) / plan
      half_vertical = depth * Math.sqrt(1.0 + slope * slope) / 2.0
      along = Geom::Vector3d.new(dx, dy, 0)
      along.normalize!
      across = Z_AXIS.cross(along)
      across.normalize!
      origin_first = first.offset(across, -width.mm / 2.0)
      origin_second = second.offset(across, -width.mm / 2.0)
      points = [
        origin_first.offset(Z_AXIS, -half_vertical.mm),
        origin_second.offset(Z_AXIS, -half_vertical.mm),
        origin_second.offset(Z_AXIS, half_vertical.mm),
        origin_first.offset(Z_AXIS, half_vertical.mm)
      ]
      group = parent.entities.add_group
      group.name = name
      group.layer = layer
      applied_material = resolved_member_material(material, width, depth)
      face = group.entities.add_face(points)
      raise "#{name} could not form its plumb section" unless face
      face.reverse! if face.normal.dot(across) < 0
      face.pushpull(width.mm)
      group.entities.grep(Sketchup::Face).each { |item| item.material = applied_material; item.back_material = applied_material }
      raise "#{name} is not a valid plumb-cut solid" unless group.manifold?
      group.set_attribute(D, 'length_mm', first.distance(second).to_mm)
      group.set_attribute(D, 'section_mm', [depth, width])
      group.set_attribute(D, 'end_cut', 'plumb')
      group.set_attribute(D, 'member_coordinates_json', coordinates.map { |xyz| xyz.map { |value| Float(value) } }.to_json)
      group.set_attribute(D, 'member_builder', 'plumb')
      apply_timber_identity(group, applied_material) if material.respond_to?(:call)
      group
    end

    def segment_matches?(first_segment, second_segment, tolerance)
      direct = distance_3d(first_segment[0], second_segment[0]) <= tolerance &&
        distance_3d(first_segment[1], second_segment[1]) <= tolerance
      reverse = distance_3d(first_segment[0], second_segment[1]) <= tolerance &&
        distance_3d(first_segment[1], second_segment[0]) <= tolerance
      direct || reverse
    end

    # A front-eave Insert Gable removes the host framing in front of its
    # recessed cladding plane.  Trim only the generated member centre-lines
    # inside that opening; members on either side remain untouched.  The
    # gable truss itself is created behind this plane above.
    def trim_front_insert_framing(root, parameters, material)
      inserts = Array(parameters['resolved_insert_gables']).select do |insert|
        insert['termination'] == 'front_eave'
      end
      return 0 if inserts.empty?
      changed = 0
      inserts.each do |insert|
        descendant_member_groups(root).each do |parent, group|
          next unless group&.valid?
          stored = group.get_attribute(D, 'member_coordinates_json')
          next unless stored
          coordinates = JSON.parse(stored)
          section = Array(group.get_attribute(D, 'section_mm'))
          depth = Float(section[0])
          width = Float(section[1])
          kept = trim_member_segments_for_insert(coordinates, insert, [width, depth].max / 2.0)
          next if kept.length == 1 && coordinates_close?(kept.first, coordinates)
          name = group.name
          layer = group.layer
          builder = group.get_attribute(D, 'member_builder') == 'plumb' ? :plumb_member : :member
          across_hint = group.get_attribute(D, 'member_across_hint_json')
          across_hint = across_hint && Geom::Vector3d.new(*JSON.parse(across_hint))
          preserved = (group.attribute_dictionaries || []).each_with_object({}) do |dictionary, result|
            result[dictionary.name] = dictionary.to_h
          end
          parent.entities.erase_entities(group)
          kept.each_with_index do |segment, index|
            next if distance_3d(segment[0], segment[1]) <= 1.0
            replacement_name = kept.length > 1 ? "#{name} — part #{index + 1}" : name
            replacement = if builder == :member && across_hint
              member(parent, replacement_name, segment, width, depth, material, layer, across_hint)
            else
              send(builder, parent, replacement_name, segment, width, depth, material, layer)
            end
            next unless replacement
            preserved.each do |dictionary_name, values|
              values.each do |key, value|
                next if %w[length_mm section_mm member_coordinates_json member_builder].include?(key)
                replacement.set_attribute(dictionary_name, key, value)
              end
            end
          end
          changed += 1
        end
      end
      changed
    end

    def descendant_member_groups(parent, result = [])
      parent.entities.grep(Sketchup::Group).each do |group|
        # These assemblies are purpose-built for the Insert Gable opening.
        # The host-framing cutter must not remove their fly rafters,
        # outriggers or the recessed gable-end fixing frame.
        next if group.get_attribute(D, 'role') == 'gable_verge_support'
        next if group.get_attribute(D, 'layout') == 'gable_truss'
        if group.get_attribute(D, 'member_coordinates_json')
          result << [parent, group]
        else
          descendant_member_groups(group, result)
        end
      end
      result
    end

    def trim_member_segments_for_insert(coordinates, insert, clearance)
      first = coordinates[0].map { |value| Float(value) }
      second = coordinates[1].map { |value| Float(value) }
      edge_first = Array(insert.fetch('first')).map { |value| Float(value) }
      edge_second = Array(insert.fetch('second')).map { |value| Float(value) }
      back = Array(insert.fetch('back')).map { |value| Float(value) }
      edge_dx = edge_second[0] - edge_first[0]
      edge_dy = edge_second[1] - edge_first[1]
      edge_length = Math.hypot(edge_dx, edge_dy)
      return [coordinates] if edge_length <= 1.0
      along = [edge_dx / edge_length, edge_dy / edge_length]
      midpoint = interpolate(edge_first, edge_second, 0.5)
      inward = [back[0] - midpoint[0], back[1] - midpoint[1]]
      inward_length = Math.hypot(inward[0], inward[1])
      return [coordinates] if inward_length <= 1.0
      inward.map! { |value| value / inward_length }
      plane = Float(insert.fetch('cladding_setback_mm', 200.0)) + clearance
      along_value = lambda do |point|
        (point[0] - edge_first[0]) * along[0] + (point[1] - edge_first[1]) * along[1]
      end
      depth_value = lambda do |point|
        (point[0] - midpoint[0]) * inward[0] + (point[1] - midpoint[1]) * inward[1] - plane
      end
      a0 = along_value.call(first)
      a1 = along_value.call(second)
      d0 = depth_value.call(first)
      d1 = depth_value.call(second)
      cuts = [0.0, 1.0]
      [[a0, a1, 0.0], [a0, a1, edge_length], [d0, d1, 0.0]].each do |start_value, end_value, target|
        delta = end_value - start_value
        next if delta.abs <= 1.0e-9
        fraction = (target - start_value) / delta
        cuts << fraction if fraction > 1.0e-8 && fraction < 1.0 - 1.0e-8
      end
      cuts = cuts.sort.uniq
      kept = []
      cuts.each_cons(2) do |from, to|
        middle = (from + to) / 2.0
        a = a0 + (a1 - a0) * middle
        d = d0 + (d1 - d0) * middle
        next if d < 0.0 && a.between?(0.0, edge_length)
        segment = [interpolate(first, second, from), interpolate(first, second, to)]
        if kept.any? && distance_3d(kept.last[1], segment[0]) <= 0.01
          kept.last[1] = segment[1]
        else
          kept << segment
        end
      end
      kept
    end

    def coordinates_close?(first_segment, second_segment, tolerance = 0.01)
      distance_3d(first_segment[0], second_segment[0]) <= tolerance &&
        distance_3d(first_segment[1], second_segment[1]) <= tolerance
    end
  end
end
