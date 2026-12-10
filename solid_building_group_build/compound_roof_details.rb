# frozen_string_literal: true
require_relative 'roof_finish'

module SolidBuildingGroupBuild
  # Non-structural finishes driven by CompoundRoof's stored roof network.
  # These are editable modelling allowances, not fabrication details.
  module CompoundRoofDetails
    extend self

    D = Generators::DICTIONARY
    TOLERANCE_MM = 0.25
    class CappingRecoveryError < StandardError; end

    def build(model, roof, parameters, network)
      parameters=CompoundRoof.layer_surface_parameters(parameters)
      shingle_cover=parameters['cover_type']=='Asphalt shingles'
      build_blanket(model, roof, parameters) if !shingle_cover && parameters.fetch('show_blanket', true) && (!parameters['layer_stack'] || parameters.dig('roof_layer_enabled','roof_insulation_material_id')!=false)
      build_battens(model, roof, parameters) if !shingle_cover && parameters.fetch('show_battens', true)
      build_fascia(model, roof, parameters, network)
      if parameters.fetch('include_eaves_lining', true)
        reference=CompoundRoof.layer_reference_parameters(parameters)
        build_eaves_lining(model, roof, reference)
        build_gable_verge_lining(model, roof, reference)
        build_front_insert_ceilings(model, roof, reference)
      end
      build_cappings(model, roof, parameters, network) if parameters.fetch('include_cappings', true)
      build_gutters(model, roof, parameters) if parameters.fetch('include_gutters', true)
    end

    def build_fascia(model, roof, parameters, network)
      gable_runs = gable_roof_segments(roof, parameters)
      gable_segments = gable_runs.map(&:last)
      eave_segments = trim_eave_segments_for_front_inserts(Array(network['eave']), parameters)
      exposed_indices = Array(parameters['exposed_abutment_edges']).map(&:to_i)
      exposed_segments = abutment_roof_segments(roof, parameters).filter_map do |perimeter_index, points|
        points if exposed_indices.include?(perimeter_index)
      end
      segments = eave_segments + exposed_segments + gable_segments
      return if segments.empty?
      root = roof.entities.add_group
      root.name = 'Compound roof fascia and gable barge fascia'
      root.layer = model.layers['SB_ROOF_FASCIA'] || model.layers.add('SB_ROOF_FASCIA')
      material_id = parameters['fascia_material_id'] || default_fascia_material_id
      material = RoofDetails.material_for(model,parameters,'fascia','SB Colorbond fascia',material_id)
      thickness = Float(parameters.fetch('fascia_thickness_mm', 20.0))
      raise 'Fascia thickness must be between 10 and 50mm' unless thickness.between?(10, 50)
      eave_count = eave_segments.length
      exposed_count = exposed_segments.length
      segments.each_with_index do |points, index|
        extra_depth=[parameters.fetch('_layer_surface_lift_mm',0.0),0.0].max
        lowered = points.map { |point| [point[0], point[1], point[2] - (180.0+extra_depth)/2] }
        role = if index < eave_count
          'Eaves fascia'
        elsif index < eave_count + exposed_count
          'Exposed abutment fascia'
        else
          'Gable barge fascia'
        end
        member = if index >= eave_count + exposed_count
          build_plumb_cut_barge_fascia(root, "#{role} #{index + 1}", points,
            thickness, 180.0+extra_depth, material, root.layer)
        else
          CompoundRoofFraming.member(root, "#{role} #{index + 1}", lowered,
            thickness, 180.0+extra_depth, material, root.layer)
        end
        member.set_attribute(D, 'role', if index < eave_count
          'eaves_fascia'
        elsif index < eave_count + exposed_count
          'exposed_abutment_fascia'
        else
          'gable_barge_fascia'
        end)
        member.set_attribute(D, 'profile_mm', [thickness, 180.0])
      end
      root.set_attribute(D, 'role', 'roof_fascia')
      root.set_attribute(D, 'member_count', segments.length)
      root.set_attribute(D, 'profile', 'SBG 180mm manufacturer fascia assembly')
      gable_runs.group_by(&:first).each do |perimeter_index, runs|
        points = runs.flat_map(&:last).uniq
        next if points.length < 3
        apex = points.max_by { |point| Float(point[2]) }
        lower = points.reject { |point| point.equal?(apex) }.sort_by { |point| Float(point[2]) }.first(2)
        next unless lower.length == 2
        build_gable_apex_cover(root, "Gable #{perimeter_index + 1} apex cover",
          lower[0], apex, lower[1], material, root.layer)
      end
    end

    def build_eaves_lining(model, roof, parameters)
      wall = Array(parameters['finished_wall_footprint_mm'])
      wall_sources = if wall.empty?
        (0...Array(parameters['wall_footprint_mm']).length).to_a
      else
        original = Array(parameters['wall_footprint_mm']).map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
        offsets = Array(parameters['finished_wall_offsets_mm'])
        offsets = Array.new(original.length, 0.0) unless offsets.length == original.length
        _, mapping = CompoundRoof.offset_external_eaves(original, [], offsets)
        raise 'Finished wall boundary no longer matches its source edges' unless mapping.length == wall.length
        mapping
      end
      wall = Array(parameters['wall_footprint_mm']) if wall.empty?
      perimeter = Array(parameters['perimeter_mm'])
      sources = Array(parameters['perimeter_source_edges'])
      return if wall.empty? || perimeter.empty? || sources.length != perimeter.length
      blocked = (Array(parameters['gable_edges']) + Array(parameters['abutment_edges'])).map(&:to_i).uniq
      style = parameters.fetch('eave_lining_style', 'Level / square')
      raise 'Eaves lining must be Level / square or Raked / splayed' unless ['Level / square', 'Raked / splayed'].include?(style)
      base_z = Float(perimeter.first[2])
      height_points = CompoundRoof.parameter_points(parameters)
      weighted = height_points.instance_variable_get(:@roof_distance_offsets_mm)
      inactive = Array(parameters['gable_edges'])+Array(parameters['abutment_edges'])
      tangent = Math.tan(Float(parameters['pitch_degrees']).degrees)
      outer_z = base_z - Float(parameters.fetch('fascia_depth_mm', 180.0))
      inner_z = style == 'Raked / splayed' ? base_z - 10.0 : outer_z
      material = Catalogue.material(model, 'SB FC eaves lining — indicative', [238, 238, 232])
      root = roof.entities.add_group
      anchor = root.entities.add_cpoint(ORIGIN)
      root.name = "Compound roof eaves lining — #{style}"
      root.layer = model.layers['SB_ROOF_EAVES'] || model.layers.add('SB_ROOF_EAVES')
      built = 0
      perimeter.each_index do |index|
        next if blocked.include?(index)
        source = sources[index]
        next unless source
        source = Integer(source)
        first = perimeter[index]
        second = perimeter[(index + 1) % perimeter.length]
        wall_index = wall_sources.index(source)
        next unless wall_index
        wall_first = wall[wall_index]
        wall_second = wall[(wall_index + 1) % wall.length]
        remaining_edge_intervals(parameters, index).each do |from, to|
          next if to - from <= 0.0001
          inner_first = interpolate_xyz(wall_first, wall_second, from, inner_z)
          inner_second = interpolate_xyz(wall_first, wall_second, to, inner_z)
          outer_first = interpolate_xyz(first, second, from, outer_z)
          outer_second = interpolate_xyz(first, second, to, outer_z)
          # Source wall edges can run opposite to the generated roof perimeter.
          # Pair each inner endpoint with the nearest outer endpoint so the
          # lining panel is a simple quadrilateral, not a crossed bow-tie.
          direct = outer_first.distance(inner_first) + outer_second.distance(inner_second)
          crossed = outer_first.distance(inner_second) + outer_second.distance(inner_first)
          inner_first, inner_second = inner_second, inner_first if crossed < direct
          # A flush eave has no lining strip; SketchUp rejects its collapsed face.
          strip = [inner_first, inner_second, outer_second, outer_first]
          next if strip.drop(1).each_cons(2).all? { |a, b| (a - strip.first).cross(b - strip.first).z.abs <= 1.0e-12 }
          if weighted
            [outer_first,outer_second].each do |point|
              point.z = (outer_z+CompoundRoof.roof_height_mm(point.x.to_mm,point.y.to_mm,height_points,inactive)*tangent).mm
            end
            if style == 'Level / square'
              inner_first.z,inner_second.z = outer_first.z,outer_second.z
            else
              [inner_first,inner_second].each do |point|
                point.z = (base_z-10.0+CompoundRoof.roof_height_mm(point.x.to_mm,point.y.to_mm,height_points,inactive)*tangent).mm
              end
            end
            faces = [[inner_first,inner_second,outer_second],[inner_first,outer_second,outer_first]].filter_map { |vertices| root.entities.add_face(vertices) }
          else
            faces = [root.entities.add_face(inner_first,inner_second,outer_second,outer_first)].compact
          end
          faces.each { |face| face.material=material;face.back_material=material }
          built += 1 unless faces.empty?
        end
      end
      root.entities.erase_entities(anchor) if anchor&.valid?
      if built.zero?
        roof.entities.erase_entities(root) if root.valid?
        return
      end
      root.set_attribute(D, 'role', 'eaves_lining')
      root.set_attribute(D, 'style', style)
      root.set_attribute(D, 'panel_count', built)
      root.set_attribute(D, 'scope', 'Indicative FC eaves lining; joints, trims, vents and fixing layout require detailing')
    end

    # A front-eave insert can cover a porch ceiling whose plan boundary is not
    # the same as either the roof perimeter or the gable overhang.  Store that
    # approved boundary explicitly; do not guess it from the fascia.  The face
    # sits on the underside of generated bottom chords/ceiling joists.
    def build_front_insert_ceilings(model, roof, parameters)
      polygons = Array(parameters['front_insert_ceiling_polygons_mm'])
      return if polygons.empty?
      base_z = Float(Array(parameters.fetch('perimeter_mm')).first.fetch(2))
      support_z = Float(parameters.fetch('front_insert_ceiling_level_mm',
        base_z - Float(parameters.fetch('fascia_depth_mm', 180.0))))
      ceiling_z = support_z - Float(parameters.fetch('ceiling_lining_thickness_mm', 10.0))
      material = Catalogue.material(model, 'SB Plasterboard ceiling — indicative', [238, 238, 232])
      root = roof.entities.add_group
      root.name = 'Insert-gable level ceiling lining'
      root.layer = model.layers['SB_CEILINGS'] || model.layers.add('SB_CEILINGS')
      built = 0
      polygons.each_with_index do |record, index|
        insert_index = Integer(record['insert_gable_index'] || record[:insert_gable_index] || index)
        insert = Array(parameters['resolved_insert_gables'])[insert_index]
        next unless insert && insert['termination'] == 'front_eave'
        points = Array(record['points_mm'] || record[:points_mm]).map do |point|
          Geom::Point3d.new(Float(point[0]).mm, Float(point[1]).mm, ceiling_z.mm)
        end
        next if points.length < 3
        face = root.entities.add_face(points)
        next unless face
        face.reverse! if face.normal.z.negative?
        face.material = material
        face.back_material = material
        face.set_attribute(D, 'role', 'insert_gable_ceiling_lining')
        face.set_attribute(D, 'insert_gable_index', insert_index)
        built += 1
      end
      if built.zero?
        roof.entities.erase_entities(root) if root.valid?
        return
      end
      root.set_attribute(D, 'role', 'insert_gable_ceiling_lining')
      root.set_attribute(D, 'panel_count', built)
      root.set_attribute(D, 'level_mm', ceiling_z)
      root.set_attribute(D, 'support_level_mm', support_z)
      root.set_attribute(D, 'scope', 'Level porch ceiling on approved plan boundary beneath roof framing')
    end

    # Line the underside of a full-gable verge between the outer barge fascia
    # and the set-back gable cladding plane.  Each panel follows its rake and
    # meets the bottom of the 180mm fascia at the outside edge.
    def build_gable_verge_lining(model, roof, parameters)
      runs = gable_roof_segments(roof, parameters)
      return if runs.empty?
      perimeter = Array(parameters['perimeter_mm'])
      offsets = parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
      fascia_depth = Float(parameters.fetch('fascia_depth_mm', 180.0))
      material = Catalogue.material(model, 'SB FC eaves lining — indicative', [238, 238, 232])
      root = roof.entities.add_group
      root.name = 'Compound roof gable verge lining'
      root.layer = model.layers['SB_ROOF_EAVES'] || model.layers.add('SB_ROOF_EAVES')
      built = 0
      runs.each do |perimeter_index, points|
        first = Array(perimeter[perimeter_index]).map { |value| Float(value) }
        second = Array(perimeter[(perimeter_index + 1) % perimeter.length]).map { |value| Float(value) }
        dx = second[0] - first[0]
        dy = second[1] - first[1]
        length = Math.sqrt(dx * dx + dy * dy)
        next if length <= TOLERANCE_MM
        setback = Float(offsets.fetch(perimeter_index.to_s, 200.0))
        next if setback <= TOLERANCE_MM
        inward = Geom::Vector3d.new(-dy / length, dx / length, 0)
        outer = points.map do |point|
          Geom::Point3d.new(Float(point[0]).mm, Float(point[1]).mm,
            (Float(point[2]) - fascia_depth).mm)
        end
        inner = outer.map { |point| point.offset(inward, setback.mm) }
        face = root.entities.add_face(outer[0], outer[1], inner[1], inner[0])
        next unless face
        face.material = material
        face.back_material = material
        face.set_attribute(D, 'role', 'gable_verge_lining_panel')
        face.set_attribute(D, 'perimeter_edge_index', perimeter_index)
        built += 1
      end
      if built.zero?
        roof.entities.erase_entities(root) if root.valid?
        return
      end
      root.set_attribute(D, 'role', 'gable_verge_lining')
      root.set_attribute(D, 'panel_count', built)
      root.set_attribute(D, 'scope', 'Indicative lined gable verge soffit between cladding and barge fascia')
    end


    def build_battens(model, roof, parameters)
      spacing = Float(parameters.fetch('batten_spacing_mm', 900.0))
      width = Float(parameters.fetch('batten_width_mm', 70.0))
      depth = Float(parameters.fetch('batten_depth_mm', 35.0))
      pitch = Float(parameters.fetch('pitch_degrees'))
      raise 'Batten spacing must be 150–2000mm' unless spacing.between?(150, 2000)
      raise 'Batten section must be 20–200mm' unless width.between?(20, 200) && depth.between?(20, 200)
      faces = roof.entities.grep(Sketchup::Face)
      z_values = faces.flat_map { |face| face.vertices.map { |vertex| vertex.position.z.to_mm } }
      rise_step = spacing * Math.sin(pitch.degrees)
      start = z_values.min + [rise_step * 0.35, 100.0].max
      levels = []
      level = start
      while level < z_values.max - 25.0
        levels << level
        level += rise_step
      end
      segments = []
      faces.each do |face|
        normal_key = face.normal.to_a.map { |value| value.abs < 1.0e-5 ? 0.0 : value.round(6) }
        insert_sheet = face.get_attribute(D, 'role') == 'insert_gable_sheet'
        insert = if insert_sheet
          Array(parameters['resolved_insert_gables'])[face.get_attribute(D, 'insert_gable_index').to_i]
        end
        next if insert_sheet && insert_batten_eligible?(parameters,insert)
        levels.each do |height|
          points = triangle_level_intersections(face, height)
          next unless points.length == 2 && points[0].distance(points[1]).to_mm > 1.0
          if insert_sheet && insert
            points = clip_insert_batten_to_cladding(points, insert)
            next unless points && points[0].distance(points[1]).to_mm > 1.0
          end
          segments << {
            'role' => "#{insert_sheet ? 'insert_batten' : 'batten'}:#{normal_key.join(',')}",
            'normal' => normal_key,
            'points_mm' => points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
          }
        end
      end
      normal_by_role = segments.to_h { |segment| [segment['role'], segment['normal']] }
      merged = merge_batten_segments(segments)
      root = roof.entities.add_group
      root.name = 'Compound roof battens'
      root.layer = model.layers['SB_ROOF_BATTENS'] || model.layers.add('SB_ROOF_BATTENS')
      material = CompoundRoofFraming.roof_timber_material(model, width, depth)
      blanket_offset = parameters.fetch('show_blanket', true) ? Float(parameters.fetch('blanket_installed_mm', 10.0)) : 0.0
      if parameters['layer_stack']
        cosine=Math.cos(pitch.degrees)
        blanket_offset=Float(parameters.fetch('blanket_installed_mm',10.0))+RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:cosine)-RoofAddedLayers.offset(parameters,'battens',face:'end',normal_z:cosine)
      end
      merged.each_with_index do |segment, index|
        normal = Geom::Vector3d.new(normal_by_role.fetch(segment['role']))
        clearance=blanket_offset+1.0
        clipped_batten_runs(segment['points_mm'],normal,width,depth,clearance,faces).each_with_index do |run,part|
          build_oriented_member(root, "Roof batten #{index + 1}#{part.zero? ? '' : " part #{part+1}"}", run, normal,
            width, depth, clearance, material, root.layer)
        end
      end
      root.set_attribute(D, 'role', 'roof_battens')
      build_insert_battens(model,roof,parameters,root:root,replace_existing:false)
      root.set_attribute(D, 'member_count', root.entities.grep(Sketchup::Group).length)
      root.set_attribute(D, 'spacing_mm', spacing)
      root.set_attribute(D, 'section_mm', [width, depth])
      root.set_attribute(D, 'scope', 'Automatic roof-plane layout for modelling and preliminary quantities; fixing and span design require verification')
    end

    # Clip the whole rectangular section to its supporting roof plane, not just its centre-line.
    def clipped_batten_runs(coordinates, normal, width, depth, offset, faces)
      first,last=coordinates
      axis=Geom::Vector3d.new(last.zip(first).map{|a,b|a-b});axis.normalize!
      across=normal.cross(axis);across.normalize!
      polygons=faces.select{|face|face.normal.dot(normal)>0.999999}.map{|face|face.outer_loop.vertices.map{|v|[v.position.x.to_mm,v.position.y.to_mm]}}
      intervals=[[0.0,1.0]]
      [-1,1].product([offset,offset+depth]).each do |side,down|
        shift=[across.x*side*width/2-normal.x*down,across.y*side*width/2-normal.y*down]
        start=[first[0]+shift[0],first[1]+shift[1]]
        finish=[last[0]+shift[0],last[1]+shift[1]]
        allowed=polygons.filter_map{|polygon|batten_plane_interval(start,finish,polygon)}.sort_by(&:first)
        union=[]
        allowed.each{|lo,hi|if union.any? && lo<=union.last[1]+1.0e-8;union.last[1]=[union.last[1],hi].max;else;union<<[lo,hi];end}
        intervals=intervals.flat_map{|a,b|union.filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>1.0e-8}}
      end
      length=Math.sqrt(first.zip(last).sum{|a,b|(a-b)**2})
      intervals.filter_map do |lo,hi|
        next if (hi-lo)*length<=1.0
        [lo,hi].map{|t|first.zip(last).map{|a,b|a+(b-a)*t}}
      end
    end

    def batten_plane_interval(first,last,polygon)
      area=polygon.each_index.sum{|i|a=polygon[i];b=polygon[(i+1)%polygon.length];a[0]*b[1]-b[0]*a[1]}
      sign=area>=0 ? 1.0 : -1.0
      lo=0.0;hi=1.0
      polygon.each_index do |i|
        a=polygon[i];b=polygon[(i+1)%polygon.length];dx=b[0]-a[0];dy=b[1]-a[1]
        base=sign*(dx*(first[1]-a[1])-dy*(first[0]-a[0]))
        slope=sign*(dx*(last[1]-first[1])-dy*(last[0]-first[0]))
        if slope.abs<1.0e-9
          return nil if base< -1.0e-6
        else
          crossing=-base/slope
          slope>0 ? lo=[lo,crossing].max : hi=[hi,crossing].min
          return nil if hi<lo
        end
      end
      [lo,hi]
    end

    def insert_batten_eligible?(parameters,insert)
      return false unless parameters.fetch('construction','Trussed').start_with?('Trussed') && insert && insert['termination']=='roof_insert'
      first,second,apex,back=insert.values_at('first','second','apex','back')
      return false unless [first,second,apex,back].all?{|point|point.is_a?(Array) && point.length==3}
      axis=2.times.max_by{|i|(back[i]-apex[i]).abs};cross=1-axis
      (first[axis]-second[axis]).abs<=0.1 && (back[cross]-apex[cross]).abs<=0.1 &&
        (apex[axis]-first[axis]).abs<=0.1 && (apex[2]-back[2]).abs<=0.1 && (back[axis]-apex[axis]).abs>0.1
    end

    def insert_batten_levels(parameters,insert)
      step=Float(parameters.fetch('batten_spacing_mm',900))*Math.sin(Float(insert.fetch('pitch_degrees')).degrees)
      raise 'Insert batten course requires a positive pitch' unless step>0
      level=Float(insert.fetch('first')[2])+[step*0.35,100.0].max
      finish=Float(insert.fetch('apex')[2])-25.0;levels=[]
      while level<finish
        levels<<level;level+=step
      end
      levels
    end

    def legacy_insert_batten?(part,root,faces,parameters)
      return false unless part.name.start_with?('Roof batten') && part.manifold?
      points=part.entities.grep(Sketchup::Face).flat_map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.transform(root.transformation*part.transformation)}}
      return false if points.empty?
      blanket=parameters.fetch('show_blanket',true) ? Float(parameters.fetch('blanket_installed_mm',10)) : 0.0
      if parameters['layer_stack']
        cosine=Math.cos(Float(parameters.fetch('pitch_degrees')).degrees)
        blanket=Float(parameters.fetch('blanket_installed_mm',10))+RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:cosine)-RoofAddedLayers.offset(parameters,'battens',face:'end',normal_z:cosine)
      end
      low=blanket+1;high=low+Float(parameters.fetch('batten_depth_mm',35))
      faces.any? do |face|
        origin=face.vertices.first.position;normal=face.normal
        distances=points.map{|point|normal.dot(point-origin).to_mm}
        (distances.min+high).abs<=0.1 && (distances.max+low).abs<=0.1 && points.all?{|point|(CompoundRoof.point_in_polygon_mm?(point,face.outer_loop.vertices.map(&:position)) || CompoundRoof.point_on_polygon_boundary_mm?(point,face.outer_loop.vertices.map(&:position)))}
      end
    end

    def build_insert_battens(model,roof,parameters,root: nil,replace_existing:true,only_indexes:nil,level_phases:{},level_grids:{})
      root ||= roof.entities.grep(Sketchup::Group).find{|group|group.get_attribute(D,'role')=='roof_battens'}
      return unless parameters.fetch('show_battens',true)
      faces=roof.entities.grep(Sketchup::Face).select{|face|face.get_attribute(D,'role')=='insert_gable_sheet' && insert_batten_eligible?(parameters,Array(parameters['resolved_insert_gables'])[face.get_attribute(D,'insert_gable_index')]) && (!only_indexes || only_indexes.include?(face.get_attribute(D,'insert_gable_index')))}
      return if faces.empty?
      unless root
        root=roof.entities.add_group;root.name='Compound roof battens'
        root.layer=model.layers['SB_ROOF_BATTENS'] || model.layers.add('SB_ROOF_BATTENS')
        root.set_attribute(D,'role','roof_battens')
      end
      if replace_existing
        root.make_unique
        indexes=faces.map{|face|face.get_attribute(D,'insert_gable_index')}.uniq
        owned=root.entities.grep(Sketchup::Group).select{|part|indexes.include?(part.get_attribute(D,'insert_gable_index')) || legacy_insert_batten?(part,root,faces,parameters)}
        root.entities.erase_entities(owned) unless owned.empty?
      end
      width=Float(parameters.fetch('batten_width_mm',70));depth=Float(parameters.fetch('batten_depth_mm',35))
      material=CompoundRoofFraming.roof_timber_material(model,width,depth)
      blanket=parameters.fetch('show_blanket',true) ? Float(parameters.fetch('blanket_installed_mm',10)) : 0.0
      if parameters['layer_stack']
        cosine=Math.cos(Float(parameters.fetch('pitch_degrees')).degrees)
        blanket=Float(parameters.fetch('blanket_installed_mm',10))+RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:cosine)-RoofAddedLayers.offset(parameters,'battens',face:'end',normal_z:cosine)
      end
      faces.each do |face|
        index=face.get_attribute(D,'insert_gable_index');insert=Array(parameters['resolved_insert_gables'])[index];next unless insert
        normal=face.normal;front=insert['termination']=='roof_insert' ? Float(parameters.fetch('fascia_thickness_mm',20)) : nil
        grid=level_grids[index]
        cross=(insert['second'][0]-insert['first'][0]).abs>(insert['second'][1]-insert['first'][1]).abs ? 0 : 1
        levels=grid ? grid.fetch(normal.to_a[cross]<0 ? 'min' : 'max') : insert_batten_levels(parameters,insert).map{|level|level+Float(level_phases.fetch(index,0))}
        levels.each do |level|
          points=triangle_level_intersections(face,level);next unless points.length==2
          points=clip_insert_batten_to_cladding(points,insert,front_setback_mm:front);next unless points
          coordinates=points.map{|point|point.to_a.map(&:to_mm)}
          clipped_batten_runs(coordinates,normal,width,depth,blanket+1,[face]).each_with_index do |run,i|
            part=build_oriented_member(root,"Insert gable #{index+1} batten #{level.round(3)} part #{i+1}",run,normal,width,depth,blanket+1,material,root.layer)
            next unless part
            part.set_attribute(D,'insert_gable_index',index)
            part.set_attribute(D,'batten_surface_normal_json',normal.to_a.to_json)
            part.set_attribute(D,'batten_underside_offset_mm',blanket+1)
            part.set_attribute(D,'insert_batten_grid_phase_mm',Float(level_phases.fetch(index,0)))
            part.set_attribute(D,'surface_level_mm',level)
            axes=run.map{|point|point.zip(normal.to_a).map{|value,n|value-n*(blanket+1+depth/2)}}
            part.set_attribute(D,'member_coordinates_json',axes.to_json)
          end
        end
      end
      root.set_attribute(D,'member_count',root.entities.grep(Sketchup::Group).length)
      root
    end

    def clip_insert_batten_to_cladding(points, insert, front_setback_mm: nil)
      first = Array(insert.fetch('first')).map { |value| Float(value) }
      second = Array(insert.fetch('second')).map { |value| Float(value) }
      back = Array(insert.fetch('back')).map { |value| Float(value) }
      midpoint = [(first[0] + second[0]) / 2.0, (first[1] + second[1]) / 2.0]
      upslope = [back[0] - midpoint[0], back[1] - midpoint[1]]
      length = Math.sqrt(upslope[0]**2 + upslope[1]**2)
      return points if length <= TOLERANCE_MM
      upslope.map! { |value| value / length }
      threshold = front_setback_mm.nil? ? Float(insert.fetch('cladding_setback_mm', 200.0)) + 2.0 : Float(front_setback_mm)
      values = points.map do |point|
        (point.x.to_mm - midpoint[0]) * upslope[0] + (point.y.to_mm - midpoint[1]) * upslope[1]
      end
      return nil if values.all? { |value| value < threshold }
      return points if values.all? { |value| value >= threshold }
      below = values[0] < threshold ? 0 : 1
      above = 1 - below
      span = values[above] - values[below]
      return nil if span.abs <= TOLERANCE_MM
      fraction = (threshold - values[below]) / span
      vector = points[above] - points[below]
      vector.length = vector.length * fraction
      clipped = points[below].offset(vector)
      below.zero? ? [clipped, points[above]] : [points[above], clipped]
    end

    def merge_batten_segments(segments)
      grouped = segments.group_by do |segment|
        first, second = segment['points_mm']
        along_x = (second[0] - first[0]).abs >= (second[1] - first[1]).abs
        fixed = along_x ? (first[1] + second[1]) / 2.0 : (first[0] + second[0]) / 2.0
        [segment['role'], along_x ? 'X' : 'Y', fixed.round(2), ((first[2] + second[2]) / 2.0).round(2)]
      end
      grouped.flat_map do |(role, axis, fixed, height), rows|
        intervals = rows.map do |segment|
          values = segment['points_mm'].map { |point| axis == 'X' ? point[0] : point[1] }
          values.minmax
        end.sort_by(&:first)
        merged = []
        intervals.each do |start_value, finish_value|
          if merged.any? && start_value <= merged.last[1] + 1.0
            merged.last[1] = [merged.last[1], finish_value].max
          else
            merged << [start_value, finish_value]
          end
        end
        merged.map do |start_value, finish_value|
          points = if axis == 'X'
            [[start_value, fixed, height], [finish_value, fixed, height]]
          else
            [[fixed, start_value, height], [fixed, finish_value, height]]
          end
          {'role' => role, 'points_mm' => points}
        end
      end
    end

    def triangle_level_intersections(face, height_mm)
      points = []
      vertices = face.vertices.map(&:position)
      vertices.each_with_index do |first, index|
        second = vertices[(index + 1) % vertices.length]
        first_delta = first.z.to_mm - height_mm
        second_delta = second.z.to_mm - height_mm
        if first_delta.abs <= 1.0e-5
          points << first
        elsif first_delta * second_delta < 0
          fraction = first_delta / (first_delta - second_delta)
          vector = second - first
          vector.length = vector.length * fraction
          points << first.offset(vector)
        end
      end
      points.uniq { |point| [point.x.to_mm.round(3), point.y.to_mm.round(3), point.z.to_mm.round(3)] }
    end

    def build_oriented_member(parent, name, coordinates, normal, width, depth, underside_offset, material, layer)
      first, second = coordinates.map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
      axis = second - first
      return if axis.length.to_mm <= 1.0
      length = axis.length
      axis.normalize!
      normal.normalize!
      across = normal.cross(axis)
      across.normalize!
      offset = normal.reverse
      offset.length = (underside_offset + depth / 2.0).mm
      start = first.offset(offset)
      finish = second.offset(offset)
      half_width = width.mm / 2.0
      half_depth = depth.mm / 2.0
      points = [
        start.offset(across, -half_width).offset(normal, -half_depth),
        start.offset(across, half_width).offset(normal, -half_depth),
        start.offset(across, half_width).offset(normal, half_depth),
        start.offset(across, -half_width).offset(normal, half_depth)
      ]
      member = parent.entities.add_group
      member.name = name
      member.layer = layer
      face = member.entities.add_face(points)
      raise "#{name} could not form its section" unless face
      face.reverse! if face.normal.dot(axis) < 0
      face.pushpull(length)
      member.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
      raise "#{name} is not a valid solid" unless member.manifold?
      member.set_attribute(D, 'length_mm', length.to_mm)
      member.set_attribute(D, 'section_mm', [width, depth])
      CompoundRoofFraming.apply_timber_identity(member, material)
      member
    end

    def build_blanket(model, roof, parameters)
      installed = Float(parameters.fetch('blanket_installed_mm', 10.0))
      nominal = Float(parameters.fetch('blanket_mm', 55.0))
      raise 'Installed blanket depth must be 1–100mm' unless installed.between?(1, 100)
      # Snapshot the finished roof planes before adding nested detail groups.
      # Complex partition cleanup can otherwise leave a stale Face wrapper in
      # SketchUp's entity enumeration while the blanket is being constructed.
      planes = roof.entities.grep(Sketchup::Face).filter_map do |face|
        next unless face.valid?
        normal = face.normal
        inset=installed
        if parameters['layer_stack']
          # Offset vertically so adjacent equal-pitch panels still meet at ridges.
          shift=(RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:normal.z)-RoofAddedLayers.offset(parameters,'blanket',face:'end',normal_z:normal.z))/normal.z
          points=face.vertices.map{|vertex|vertex.position.offset(normal.reverse,installed.mm)+Geom::Vector3d.new(0,0,-shift.mm)}
          [normal,points]
        else
          [normal, face.vertices.map { |vertex| vertex.position.offset(normal.reverse, inset.mm) }]
        end
      end
      group = roof.entities.add_group
      anchor = group.entities.add_cpoint(ORIGIN)
      group.name = "Roof blanket insulation — nominal #{nominal}mm"
      group.layer = model.layers['SB_ROOF_BLANKET_INSULATION'] || model.layers.add('SB_ROOF_BLANKET_INSULATION')
      material = Catalogue.material(model, 'SB Roof blanket — foil facing', [175, 179, 183])
      planes.each do |normal, points|
        copy = group.entities.add_face(points)
        next unless copy
        copy.reverse! if copy.normal.dot(normal) < 0
        copy.material = material
        copy.back_material = material
      end
      group.entities.erase_entities(anchor) if anchor&.valid?
      group.entities.grep(Sketchup::Edge).each do |edge|
        next unless edge.faces.length == 2 && edge.faces[0].normal.dot(edge.faces[1].normal) > 0.999_999
        edge.soft = true
        edge.smooth = true
      end
      group.set_attribute(D, 'role', 'roof_blanket_insulation')
      group.set_attribute(D, 'nominal_thickness_mm', nominal)
      group.set_attribute(D, 'installed_modelling_depth_mm', installed)
      group.set_attribute(D, 'scope', 'Schematic compressed blanket surface; thermal performance and certification are not calculated')
    end

    def capping_finish(model, parameters)
      fallback_id = parameters['roof_material_id']
      fallback_id = parameters['fascia_material_id'] || RoofDetails.default_record('Fascia')&.fetch('id') if parameters['cover_type'] == 'Asphalt shingles'
      plain_roof_material(model, parameters['capping_material_id'] || fallback_id, parameters)
    end

    def build_cappings(model, roof, parameters, network)
      material = capping_finish(model, parameters)
      wing = Float(parameters.fetch('capping_wing_mm', 200.0))
      raise 'Capping wing must be 50–500mm' unless wing.between?(50, 500)
      %w[ridge hip valley].each do |role|
        Array(network[role]).each_with_index do |points, index|
          build_folded_run(model, roof, role, index, points, wing, material, parameters)
        end
      end
      build_barge_runs(model, roof, parameters, material)
      build_wall_apron_runs(model, roof, parameters, material)
      recover_missing_cappings(model, roof, parameters, network, material, wing)
    end

    # Finish-only recovery: thin triangles must not change the shared framing network.
    def recover_missing_cappings(model, roof, parameters, network, material, wing)
      return unless Array(parameters['insert_gables']).empty?
      covered=%w[ridge hip].flat_map{|role|Array(network[role])}
      covered+=roof.entities.grep(Sketchup::Group).filter_map{|g|g.get_attribute(D,'recovered_capping_points_mm')}
      counts=%w[ridge hip].to_h{|role|[role,roof.entities.grep(Sketchup::Group).count{|g|g.get_attribute(D,'role')=="#{role}_capping"}]}
      roof.entities.grep(Sketchup::Edge).each do |edge|
        next if edge.soft? || edge.smooth? || edge.hidden? || CompoundRoof.roof_edge_role(edge)
        role=capping_plane_role(edge)
        next unless role
        first,second=edge.vertices.map(&:position)
        uncovered_capping_intervals(first,second,covered).each do |a,b|
          before=roof.entities.to_a
          counts[role]+=1
          coordinates=[a,b].map{|p|p.to_a.map(&:to_mm)}
          build_folded_run(model,roof,role,counts[role]-1,coordinates,wing,material,parameters)
          group=(roof.entities.to_a-before).find{|g|g.is_a?(Sketchup::Group)}
          raise 'Additional capping did not create its folded profile' unless group
          group.set_attribute(D,'recovered_capping_points_mm',coordinates)
          covered<<coordinates
        end
      end
    rescue StandardError=>error
      raise CappingRecoveryError,"Additional roof capping could not be completed: #{error.message}"
    end

    def capping_plane_role(edge)
      return nil unless edge.faces.length==2
      first,second=edge.vertices.map(&:position)
      axis=second-first
      horizontal=Geom::Vector3d.new(axis.x,axis.y,0)
      return nil if horizontal.length.to_mm<=TOLERANCE_MM
      normals=edge.faces.map(&:normal)
      return nil unless normals.all?{|n|n.z>0.05} && normals[0].dot(normals[1])<0.999999
      across=Geom::Vector3d.new(-horizontal.y,horizontal.x,0).normalize
      sides=edge.faces.map{|f|f.vertices.map{|v|across.dot(v.position-first)}.max_by(&:abs)}
      return nil unless sides[0]*sides[1]<0
      slopes=normals.each_with_index.map{|n,i|-(n.x*across.x+n.y*across.y)/n.z*(sides[i]<0 ? -1 : 1)}
      return nil unless slopes.all?{|s|s< -0.000001}
      (first.z-second.z).abs.to_mm<=CompoundRoof::TOLERANCE_MM ? 'ridge' : 'hip'
    end

    def uncovered_capping_intervals(first,second,covered)
      axis=second-first
      length=axis.length.to_f
      return [] if length.to_mm<=TOLERANCE_MM
      direction=axis.normalize
      intervals=[[0.0,length]]
      covered.each do |points|
        a,b=points.map{|xyz|Geom::Point3d.new(xyz.map(&:mm))}
        other=b-a
        next if other.length.to_mm<=TOLERANCE_MM || direction.cross(other.normalize).length.to_f>0.00001
        next unless [a,b].all?{|p|p.distance_to_line([first,direction]).to_mm<=TOLERANCE_MM}
        low,high=[(a-first).dot(direction),(b-first).dot(direction)].minmax
        intervals=intervals.flat_map do |start,finish|
          if high<=start || low>=finish
            [[start,finish]]
          else
            [[start,[low,finish].min],[[high,start].max,finish]].select{|u,v|(v-u).to_mm>TOLERANCE_MM}
          end
        end
      end
      intervals.map{|a,b|[first.offset(direction,a),first.offset(direction,b)]}
    end

    def build_insert_gable_details(model, roof, parameters)
      inserts = Array(parameters['resolved_insert_gables'])
      return if inserts.empty?
      fascia_material = RoofDetails.material_for(model,parameters,'fascia','SB Colorbond fascia',default_fascia_material_id)
      fallback_id=parameters['roof_material_id']
      fallback_id=parameters['fascia_material_id'] || RoofDetails.default_record('Fascia')&.fetch('id') if parameters['cover_type']=='Asphalt shingles'
      capping_material = plain_roof_material(model, parameters['capping_material_id'] || fallback_id,parameters)
      fascia_tag = model.layers['SB_ROOF_FASCIA'] || model.layers.add('SB_ROOF_FASCIA')
      fascia_root = roof.entities.add_group
      fascia_root.name = 'Insert gable barge fascia'
      fascia_root.layer = fascia_tag
      fascia_count = 0
      wing = Float(parameters.fetch('capping_wing_mm', 200.0))
      inserts.each_with_index do |insert, index|
        first = Array(insert.fetch('first'))
        second = Array(insert.fetch('second'))
        apex = Array(insert.fetch('apex'))
        back = Array(insert.fetch('back'))
        [[first, apex], [apex, second]].each_with_index do |points, side|
          member = build_plumb_cut_barge_fascia(fascia_root,
            "Insert gable #{index + 1} barge fascia #{side + 1}", points,
            Float(parameters.fetch('fascia_thickness_mm', 20.0)), 180.0, fascia_material, fascia_tag)
          next unless member
          member.set_attribute(D, 'role', 'insert_gable_barge_fascia')
          fascia_count += 1
        end
        build_gable_apex_cover(fascia_root, "Insert gable #{index + 1} apex cover",
          first, apex, second, fascia_material, fascia_tag)
        next unless parameters.fetch('include_cappings', true)
        ridge_first = Geom::Point3d.new(apex.map(&:mm))
        ridge_last = Geom::Point3d.new(back.map(&:mm))
        ridge_axis = ridge_last - ridge_first
        ridge_axis.length = 5.mm
        ridge_first = ridge_first.offset(ridge_axis)
        build_folded_run(model, roof, 'ridge', index,
          [[ridge_first.x.to_mm, ridge_first.y.to_mm, ridge_first.z.to_mm], back],
          wing, capping_material, parameters)
        build_insert_valley_flashing(model, roof, parameters, capping_material, index * 2, first, back, wing)
        build_insert_valley_flashing(model, roof, parameters, capping_material, index * 2 + 1, second, back, wing)
        build_insert_barge_capping(model, roof, parameters, capping_material, index, 0, first, apex)
        build_insert_barge_capping(model, roof, parameters, capping_material, index, 1, apex, second)
      end
      fascia_root.set_attribute(D, 'role', 'insert_gable_fascia')
      fascia_root.set_attribute(D, 'member_count', fascia_count)
      build_insert_gable_verge_lining(model, roof, parameters, inserts) if parameters.fetch('include_eaves_lining', true)
    end

    # Close the underside of each Insert Gable overhang with FC lining at the
    # fascia-bottom lip, running back across the setback to the wall/cladding
    # plane in the same manner as the standard eaves lining.
    def build_insert_gable_verge_lining(model, roof, parameters, inserts)
      material = Catalogue.material(model, 'SB FC eaves lining — indicative', [238, 238, 232])
      depth = Float(parameters.fetch('fascia_depth_mm', 180.0))
      root = roof.entities.add_group
      root.name = 'Insert gable verge lining'
      root.layer = model.layers['SB_ROOF_EAVES'] || model.layers.add('SB_ROOF_EAVES')
      built = 0
      inserts.each_with_index do |insert, index|
        first, second, apex, back = %w[first second apex back].map do |key|
          Geom::Point3d.new(Array(insert.fetch(key)).map { |value| Float(value).mm })
        end
        midpoint = Geom.linear_combination(0.5, first, 0.5, second)
        upslope = back - midpoint
        upslope.z = 0
        next if upslope.length.to_mm <= TOLERANCE_MM
        upslope.normalize!
        setback = Float(insert.fetch('cladding_setback_mm', 200.0))
        next if setback <= TOLERANCE_MM
        [[first, apex], [apex, second]].each_with_index do |(run_first, run_second), side|
          outer_first = run_first.offset(Z_AXIS.reverse, depth.mm)
          outer_second = run_second.offset(Z_AXIS.reverse, depth.mm)
          inner_first = run_first.offset(upslope, setback.mm).offset(Z_AXIS.reverse, depth.mm)
          inner_second = run_second.offset(upslope, setback.mm).offset(Z_AXIS.reverse, depth.mm)
          face = root.entities.add_face(outer_first, outer_second, inner_second, inner_first)
          next unless face
          face.material = material
          face.back_material = material
          face.set_attribute(D, 'role', 'insert_gable_verge_lining_panel')
          face.set_attribute(D, 'insert_gable_index', index)
          face.set_attribute(D, 'side', side)
          built += 1
        end
      end
      if built.zero?
        roof.entities.erase_entities(root) if root.valid?
        return
      end
      root.set_attribute(D, 'role', 'insert_gable_verge_lining')
      root.set_attribute(D, 'panel_count', built)
      root.set_attribute(D, 'scope', 'Indicative FC lining beneath Insert Gable verge overhangs')
    end

    def build_gable_apex_cover(parent, name, first_xyz, apex_xyz, second_xyz, material, layer)
      first, apex, second = [first_xyz, apex_xyz, second_xyz].map do |xyz|
        Geom::Point3d.new(xyz.map(&:mm))
      end
      across = second - first
      across.z = 0
      return if across.length.to_mm <= TOLERANCE_MM
      across.normalize!
      half_width = 75.0
      half_span = first.distance(second).to_mm / 2.0
      roof_drop = half_span <= TOLERANCE_MM ? 35.0 :
        (apex.z.to_mm - [first.z.to_mm, second.z.to_mm].sum / 2.0) * half_width / half_span
      left = apex.offset(across.reverse, half_width.mm).offset(Z_AXIS.reverse, roof_drop.mm)
      right = apex.offset(across, half_width.mm).offset(Z_AXIS.reverse, roof_drop.mm)
      top = apex.offset(Z_AXIS, 25.mm)
      bottom = apex.offset(Z_AXIS.reverse, 80.mm)
      cover = parent.entities.add_group
      cover.name = name
      cover.layer = layer
      face = cover.entities.add_face(top, right, bottom, left)
      raise "#{name} could not form" unless face
      face.pushpull(2.mm)
      cover.entities.grep(Sketchup::Face).each do |item|
        item.material = material
        item.back_material = material
      end
      cover.set_attribute(D, 'role', 'gable_apex_cover')
      cover.set_attribute(D, 'scope', 'Indicative manufacturer-style apex cover/joiner; final folded dimensions by roofing supplier')
      cover
    end

    def build_plumb_cut_barge_fascia(parent, name, coordinates, thickness, depth, material, layer)
      first, second = coordinates.map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
      return if first.distance(second).to_mm <= TOLERANCE_MM
      group = parent.entities.add_group
      group.name = name
      group.layer = layer
      lower_second = second.offset(Z_AXIS.reverse, depth.mm)
      lower_first = first.offset(Z_AXIS.reverse, depth.mm)
      face = group.entities.add_face(first, second, lower_second, lower_first)
      raise "#{name} could not form its plumb-cut fascia profile" unless face
      face.pushpull(thickness.mm)
      group.entities.grep(Sketchup::Face).each do |item|
        item.material = material
        item.back_material = material
      end
      raise "#{name} is not a valid solid" unless group.manifold?
      group.set_attribute(D, 'length_mm', first.distance(second).to_mm)
      group.set_attribute(D, 'section_mm', [thickness, depth])
      group.set_attribute(D, 'end_cut', 'plumb')
      group
    end

    def build_insert_barge_capping(model, roof, parameters, material, insert_index, side, first_xyz, second_xyz)
      first, second = [first_xyz, second_xyz].map { |point| Geom::Point3d.new(point.map(&:mm)) }
      axis = second - first
      raise 'Insert-gable barge capping has no usable length' if axis.length.to_mm <= TOLERANCE_MM
      axis.normalize!
      face = supporting_boundary_face(roof, first, second)
      raise 'Insert-gable barge capping could not find its roof plane' unless face
      direction = face.normal.cross(axis)
      midpoint = Geom.linear_combination(0.5, first, 0.5, second)
      direction.reverse! if direction.dot(face_centroid(face) - midpoint) < 0
      direction.normalize!
      wing = Float(parameters.fetch('barge_wing_mm', 160.0))
      drop = Float(parameters.fetch('barge_overlap_mm', 30.0))
      group = roof.entities.add_group
      group.name = "Insert gable #{insert_index + 1} barge capping #{side + 1} — folded Colorbond"
      group.layer = model.layers['SB_ROOF_BARGE_CAPPING'] || model.layers.add('SB_ROOF_BARGE_CAPPING')
      lift = face.normal.clone
      lift.length = 2.mm
      a = first.offset(lift)
      b = second.offset(lift)
      roof_wing = group.entities.add_face(a, b, b.offset(direction, wing.mm), a.offset(direction, wing.mm))
      vertical = group.entities.add_face(a, b, b.offset(Z_AXIS.reverse, drop.mm), a.offset(Z_AXIS.reverse, drop.mm))
      raise 'Insert-gable barge capping could not form both folded legs' unless roof_wing && vertical
      group.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
      group.set_attribute(D, 'role', 'insert_gable_barge_capping')
      group.set_attribute(D, 'wing_mm', wing)
      group.set_attribute(D, 'drop_mm', drop)
    end

    def build_insert_valley_flashing(model, roof, parameters, material, index, first_xyz, second_xyz, wing)
      first, second = [first_xyz, second_xyz].map { |point| Geom::Point3d.new(point.map(&:mm)) }
      axis = second - first
      raise 'Insert-gable valley has no usable length' if axis.length.to_mm <= TOLERANCE_MM
      axis.normalize!
      midpoint = Geom.linear_combination(0.5, first, 0.5, second)
      faces = roof.entities.grep(Sketchup::Face).select do |face|
        next false unless face.valid?
        first.distance_to_plane(face.plane).to_mm <= 1.0 && second.distance_to_plane(face.plane).to_mm <= 1.0
      end
      # The host plane is commonly triangulated, so the valley midpoint may
      # land on a construction edge rather than inside one particular face.
      # The two valley endpoints define the supporting plane reliably; choose
      # the nearest face on each side instead of requiring midpoint ownership.
      insert_face = faces.select { |face| face.get_attribute(D, 'role') == 'insert_gable_sheet' }
        .min_by { |face| face_centroid(face).distance(midpoint) }
      host_face = faces.select { |face| face.get_attribute(D, 'role') != 'insert_gable_sheet' }
        .min_by { |face| face_centroid(face).distance(midpoint) }
      raise "Insert-gable valley #{index + 1} could not find its insert and host roof planes" unless insert_face && host_face
      group = roof.entities.add_group
      group.name = "Insert-gable valley flashing #{index + 1} — folded Colorbond"
      group.layer = model.layers['SB_ROOF_VALLEY_FLASHING'] || model.layers.add('SB_ROOF_VALLEY_FLASHING')
      valley_depth = 5.0
      valley_depth += Float(parameters.fetch('blanket_installed_mm', 10.0)) if parameters.fetch('show_blanket', true)
      valley_depth += Float(parameters.fetch('batten_depth_mm', 35.0)) if parameters.fetch('show_battens', true)
      [insert_face, host_face].each do |face|
        direction = face.normal.cross(axis)
        direction.reverse! if direction.dot(face_centroid(face) - midpoint) < 0
        direction.normalize!
        lift = face.normal.clone
        lift.reverse!
        lift.length = valley_depth.mm
        a = first.offset(lift)
        b = second.offset(lift)
        # The insert valley starts at the gable face. Taper its tray wing to
        # zero there so the concealed flashing cannot project below the face.
        sheet = group.entities.add_face(a, b, b.offset(direction, wing.mm))
        raise "Insert-gable valley flashing #{index + 1} wing failed" unless sheet
        sheet.material = material
        sheet.back_material = material
      end
      group.set_attribute(D, 'role', 'insert_gable_valley_flashing')
      group.set_attribute(D, 'wing_mm', wing)
      group.set_attribute(D, 'below_roof_sheet_mm', valley_depth)
    end

    def build_folded_run(model, roof, role, index, coordinates, wing, material, parameters)
      first, second = coordinates.map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
      axis = second - first
      return if axis.length.to_mm <= TOLERANCE_MM
      axis.normalize!
      faces = supporting_faces(roof, first, second, role)
      raise "#{role.capitalize} capping #{index + 1} could not find both roof planes" unless faces.length == 2
      group = roof.entities.add_group
      detail_name = role == 'valley' ? 'Valley flashing' : "#{role.capitalize} capping"
      group.name = "#{detail_name} #{index + 1} — folded Colorbond"
      tag = role == 'valley' ? 'SB_ROOF_VALLEY_FLASHING' : 'SB_ROOF_RIDGE_CAPPING'
      group.layer = model.layers[tag] || model.layers.add(tag)
      midpoint = Geom.linear_combination(0.5, first, 0.5, second)
      valley_depth = 5.0
      valley_depth += Float(parameters.fetch('blanket_installed_mm', 10.0)) if parameters.fetch('show_blanket', true)
      valley_depth += Float(parameters.fetch('batten_depth_mm', 35.0)) if parameters.fetch('show_battens', true)

      if role != 'valley'
        build_raised_capping_profile(group, first, second, axis, faces, midpoint, wing, material)
        group.set_attribute(D, 'role', "#{role}_capping")
        group.set_attribute(D, 'wing_mm', wing)
        group.set_attribute(D, 'profile', 'SBG raised folded capping')
        group.set_attribute(D, 'scope', 'Raised folded Colorbond capping assembly; laps, closures and fixings are not detailed')
        return
      end

      faces.each do |face|
        direction = face.normal.cross(axis)
        direction.reverse! if direction.dot(face_centroid(face) - midpoint) < 0
        direction.normalize!
        lift = face.normal.clone
        lift.reverse!
        lift.length = valley_depth.mm
        a = first.offset(lift)
        b = second.offset(lift)
        outer_a = a.offset(direction, wing.mm)
        outer_b = b.offset(direction, wing.mm)
        sheet = group.entities.add_face(a, b, outer_b, outer_a)
        raise "#{role.capitalize} capping #{index + 1} wing failed" unless sheet
        sheet.material = material
        sheet.back_material = material
      end
      group.set_attribute(D, 'role', 'valley_flashing')
      group.set_attribute(D, 'wing_mm', wing)
      group.set_attribute(D, 'below_roof_sheet_mm', valley_depth)
      group.set_attribute(D, 'scope',
        'Generic valley flashing located beneath the roof sheets; tray sizing, laps, closures and fixings are not detailed')
    end

    def build_raised_capping_profile(group, first, second, axis, faces, midpoint, wing, material)
      horizontal_axis = Geom::Vector3d.new(axis.x, axis.y, 0)
      raise 'Raised capping cannot follow a vertical run' if horizontal_axis.length < 0.001
      across = Geom::Vector3d.new(-horizontal_axis.y, horizontal_axis.x, 0).normalize
      ordered = faces.sort_by { |face| across.dot(face_centroid(face) - midpoint) }

      profiles = [first, second].map do |origin|
        side_points = ordered.map do |face|
          side = across.clone
          side.reverse! if side.dot(face_centroid(face) - midpoint) < 0
          slope = face.normal.cross(axis)
          slope.reverse! if slope.dot(face_centroid(face) - midpoint) < 0
          slope.normalize!
          horizontal_factor = Math.sqrt(slope.x * slope.x + slope.y * slope.y)
          raise 'Raised capping roof plane is too steep to form the approved profile' if horizontal_factor < 0.01
          shoulder = origin.offset(side, 25.mm)
          outer = shoulder.offset(slope, (wing / horizontal_factor).mm)
          hem = outer.offset(side, 2.403.mm).offset(Z_AXIS.reverse, 16.244.mm)
          intermediate = origin.offset(side, 17.678.mm).offset(Z_AXIS, 17.678.mm)
          [hem, outer, shoulder, intermediate]
        end
        left, right = side_points
        [left[0], left[1], left[2], left[3], origin.offset(Z_AXIS, 25.mm), right[3], right[2], right[1], right[0]]
      end

      (0...8).each do |segment|
        sheet = group.entities.add_face(profiles[0][segment], profiles[1][segment], profiles[1][segment + 1], profiles[0][segment + 1])
        raise 'Raised capping profile could not form a folded segment' unless sheet
        sheet.material = material
        sheet.back_material = material
      end
    end

    def build_barge_runs(model, roof, parameters, material)
      segments = gable_roof_segments(roof, parameters)
      return if segments.empty?
      wing = Float(parameters.fetch('barge_wing_mm', 160.0))
      drop = Float(parameters.fetch('barge_overlap_mm', 30.0))
      segments.each_with_index do |(perimeter_index, coordinates), run_index|
          first, second = coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)) }
          axis = (second - first).normalize
          face = supporting_boundary_face(roof, first, second)
          raise 'Barge capping could not find its roof plane' unless face
          direction = face.normal.cross(axis)
          midpoint = Geom.linear_combination(0.5, first, 0.5, second)
          direction.reverse! if direction.dot(face_centroid(face) - midpoint) < 0
          direction.normalize!
          group = roof.entities.add_group
          group.name = "Barge capping #{perimeter_index + 1}:#{run_index + 1} — folded Colorbond"
          group.layer = model.layers['SB_ROOF_BARGE_CAPPING'] || model.layers.add('SB_ROOF_BARGE_CAPPING')
          lift = face.normal.clone
          lift.length = 2.mm
          a = first.offset(lift)
          b = second.offset(lift)
          roof_wing = group.entities.add_face(a, b, b.offset(direction, wing.mm), a.offset(direction, wing.mm))
          vertical = group.entities.add_face(a, b, b.offset(Z_AXIS.reverse, drop.mm), a.offset(Z_AXIS.reverse, drop.mm))
          raise 'Barge capping could not form both folded legs' unless roof_wing && vertical
          group.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
          group.set_attribute(D, 'role', 'barge_capping')
          group.set_attribute(D, 'wing_mm', wing)
          group.set_attribute(D, 'drop_mm', drop)
      end
    end

    def build_wall_apron_runs(model, roof, parameters, material)
      segments = abutment_roof_segments(roof, parameters)
      return if segments.empty?
      cover = Float(parameters.fetch('wall_apron_cover_mm', 160.0))
      upstand = Float(parameters.fetch('wall_apron_upstand_mm', 150.0))
      raise 'Wall apron cover must be 75–500mm' unless cover.between?(75, 500)
      raise 'Wall apron upstand must be 75–500mm' unless upstand.between?(75, 500)
      segments.each_with_index do |(perimeter_index, coordinates), run_index|
        first, second = coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)) }
        axis = second - first
        next if axis.length.to_mm <= TOLERANCE_MM
        axis.normalize!
        face = supporting_boundary_face(roof, first, second)
        raise 'Wall apron flashing could not find its roof plane' unless face
        direction = face.normal.cross(axis)
        midpoint = Geom.linear_combination(0.5, first, 0.5, second)
        direction.reverse! if direction.dot(face_centroid(face) - midpoint) < 0
        direction.normalize!
        group = roof.entities.add_group
        group.name = "Wall apron flashing #{perimeter_index + 1}:#{run_index + 1} — folded Colorbond"
        group.layer = model.layers['SB_ROOF_BARGE_CAPPING'] || model.layers.add('SB_ROOF_BARGE_CAPPING')
        lift = face.normal.clone
        lift.length = 2.mm
        a = first.offset(lift)
        b = second.offset(lift)
        roof_wing = group.entities.add_face(a, b, b.offset(direction, cover.mm), a.offset(direction, cover.mm))
        upstand_leg = group.entities.add_face(a, b, b.offset(Z_AXIS, upstand.mm), a.offset(Z_AXIS, upstand.mm))
        raise 'Wall apron flashing could not form both folded legs' unless roof_wing && upstand_leg
        group.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
        # The upstand is fixed to the external face of the timber frame and is
        # concealed by the wall cladding. Keep the geometry for quantity and
        # metadata purposes, but do not show it on the finished wall face.
        upstand_leg.hidden = true
        upstand_leg.edges.each { |edge| edge.hidden = true unless edge.faces.include?(roof_wing) }
        group.set_attribute(D, 'role', 'wall_apron_flashing')
        group.set_attribute(D, 'cover_mm', cover)
        group.set_attribute(D, 'upstand_mm', upstand)
        group.set_attribute(D, 'wall_persistent_ids', Array(parameters.dig('abutment_wall_pids', perimeter_index.to_s)))
        group.set_attribute(D, 'scope',
          'Generic wall apron flashing at an automatically detected roof abutment; chases, laps and fixings require detailing')
      end
    end

    def gable_roof_segments(roof, parameters)
      gables = Array(parameters['gable_edges']).map(&:to_i)
      return [] if gables.empty?
      perimeter = parameters.fetch('perimeter_mm').map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
      raw = gables.flat_map do |perimeter_index|
        boundary_first = perimeter[perimeter_index]
        boundary_second = perimeter[(perimeter_index + 1) % perimeter.length]
        roof.entities.grep(Sketchup::Edge).filter_map do |edge|
          next unless edge.faces.length == 1 && edge.vertices.all? do |vertex|
            CompoundRoof.point_on_segment_mm?(vertex.position, boundary_first, boundary_second)
          end
          {
            'role' => "gable_roof_edge:#{perimeter_index}",
            'points_mm' => edge.vertices.map { |vertex| [vertex.position.x.to_mm, vertex.position.y.to_mm, vertex.position.z.to_mm] }
          }
        end
      end
      CompoundRoof.merge_collinear_segments(raw).map do |segment|
        [segment['role'].split(':').last.to_i, segment['points_mm']]
      end
    end

    def abutment_roof_segments(roof, parameters)
      abutments = Array(parameters['abutment_edges']).map(&:to_i)
      return [] if abutments.empty?
      perimeter = parameters.fetch('perimeter_mm').map { |xyz| Geom::Point3d.new(xyz.map(&:mm)) }
      raw = abutments.flat_map do |perimeter_index|
        boundary_first = perimeter[perimeter_index]
        boundary_second = perimeter[(perimeter_index + 1) % perimeter.length]
        roof.entities.grep(Sketchup::Edge).filter_map do |edge|
          next unless edge.faces.length == 1 && edge.vertices.all? do |vertex|
            CompoundRoof.point_on_segment_mm?(vertex.position, boundary_first, boundary_second)
          end
          {
            'role' => "abutment_roof_edge:#{perimeter_index}",
            'points_mm' => edge.vertices.map do |vertex|
              point = vertex.position
              [point.x.to_mm, point.y.to_mm, point.z.to_mm]
            end
          }
        end
      end
      CompoundRoof.merge_collinear_segments(raw).map do |segment|
        [segment['role'].split(':').last.to_i, segment['points_mm']]
      end
    end

    def supporting_boundary_face(roof, first, second)
      roof.entities.grep(Sketchup::Edge).find do |edge|
        edge.faces.length == 1 && edge.vertices.all? { |vertex| point_on_3d_segment?(vertex.position, first, second) }
      end&.faces&.first
    end

    def build_gutters(model, roof, parameters)
      points = CompoundRoof.parameter_points(parameters)
      if points.instance_variable_get(:@roof_distance_offsets_mm)
        network = CompoundRoof.roof_network(roof,points,parameters['gable_edges'],parameters['abutment_edges'])
        material = RoofDetails.material_for(model,parameters,'gutter','SB Colorbond gutter',default_fascia_material_id)
        lip = Float(parameters.fetch('gutter_lip_clearance_mm',10.0))
        trim_eave_segments_for_front_inserts(network['eave'],parameters).each_with_index do |pair,index|
          first,last=pair.map { |x,y,z| [Float(x),Float(y),Float(z)-lip] }
          dx,dy,dz=last.zip(first).map { |a,b| a-b }
          plan=Math.hypot(dx,dy)
          next if plan<=TOLERANCE_MM
          length=Math.sqrt(plan*plan+dz*dz)
          flat=[first[0]+dx/plan*length,first[1]+dy/plan*length,first[2]]
          gutter=GutterRun.build(model,roof,[first,flat],material,side:-1)
          if dz.abs>TOLERANCE_MM
            gutter.transform!(Geom::Transformation.rotation(Geom::Point3d.new(first.map(&:mm)),Geom::Vector3d.new(dy,-dx,0),Math.atan2(dz,plan)))
          end
          gutter.name="Compound roof gutter run #{index+1}"
          gutter.set_attribute(D,'roof_edge_height_path_json',[first,last].to_json)
        end
        return
      end
      material_id = parameters['gutter_material_id'] || default_fascia_material_id
      material = RoofDetails.material_for(model,parameters,'gutter','SB Colorbond gutter',material_id)
      perimeter = parameters.fetch('perimeter_mm').map { |xyz| xyz.map { |value| Float(value) } }
      level = perimeter.first[2] - Float(parameters.fetch('gutter_lip_clearance_mm', 10.0))
      perimeter.each { |point| point[2] = level }
      blocked_edges = (Array(parameters['gable_edges']) + Array(parameters['abutment_edges'])).map(&:to_i).uniq
      front_spans = front_insert_spans(parameters)
      split_at_corners = !Array(parameters['projecting_gables']).empty? || !front_spans.empty?
      paths = if front_spans.empty?
        eave_paths(perimeter, blocked_edges, split_at_corners: split_at_corners)
      else
        perimeter.each_index.filter_map do |edge_index|
          next if blocked_edges.include?(edge_index)
          first = perimeter[edge_index]
          second = perimeter[(edge_index + 1) % perimeter.length]
          remaining_edge_intervals(parameters, edge_index).filter_map do |from, to|
            next if to - from <= 0.0001
            [interpolate_array_at_z(first, second, from, level), interpolate_array_at_z(first, second, to, level)]
          end
        end.flatten(1)
      end
      paths.each_with_index do |path, index|
        gutter = GutterRun.build(model, roof, path, material, side: -1)
        gutter.name = "Compound roof gutter run #{index + 1}"
      end
    end

    # A gable whose baseline is snapped to an outside eave replaces only that
    # width of horizontal eaves work.  The same insert placed upslope is left
    # untouched, preserving the roof, fascia, soffit and gutter beneath it.
    def front_insert_spans(parameters)
      perimeter = Array(parameters['perimeter_mm'])
      Array(parameters['resolved_insert_gables']).filter_map do |insert|
        next unless insert['termination'] == 'front_eave'
        edge_index = insert['front_eave_edge_index']
        next if edge_index.nil? || perimeter.empty?
        edge_index = Integer(edge_index)
        edge_first = perimeter[edge_index]
        edge_second = perimeter[(edge_index + 1) % perimeter.length]
        dx = Float(edge_second[0]) - Float(edge_first[0])
        dy = Float(edge_second[1]) - Float(edge_first[1])
        length_sq = dx * dx + dy * dy
        next if length_sq <= 0.001
        fractions = [insert['eave_first'] || insert.fetch('first'),
          insert['eave_second'] || insert.fetch('second')].map do |point|
          (((Float(point[0]) - Float(edge_first[0])) * dx +
            (Float(point[1]) - Float(edge_first[1])) * dy) / length_sq).clamp(0.0, 1.0)
        end
        {edge_index: edge_index, from: fractions.min, to: fractions.max}
      end
    end

    def remaining_edge_intervals(parameters, edge_index)
      removals = front_insert_spans(parameters).select { |span| span[:edge_index] == edge_index }
        .map { |span| [span[:from], span[:to]] }.sort_by(&:first)
      cursor = 0.0
      intervals = []
      removals.each do |from, to|
        intervals << [cursor, from] if from > cursor + 0.0001
        cursor = [cursor, to].max
      end
      intervals << [cursor, 1.0] if cursor < 0.9999
      intervals
    end

    def trim_eave_segments_for_front_inserts(segments, parameters)
      spans = front_insert_spans(parameters)
      return segments if spans.empty?
      perimeter = Array(parameters['perimeter_mm'])
      segments.flat_map do |segment|
        first = segment.first
        second = segment.last
        dx = Float(second[0]) - Float(first[0])
        dy = Float(second[1]) - Float(first[1])
        length_sq = dx * dx + dy * dy
        next [segment] if length_sq <= 0.001
        removals = spans.filter_map do |span|
          edge_first = perimeter[span[:edge_index]]
          edge_second = perimeter[(span[:edge_index] + 1) % perimeter.length]
          insert_first = interpolate_array(edge_first, edge_second, span[:from])
          insert_second = interpolate_array(edge_first, edge_second, span[:to])
          edge_dx = Float(insert_second[0]) - Float(insert_first[0])
          edge_dy = Float(insert_second[1]) - Float(insert_first[1])
          edge_length = Math.sqrt(edge_dx**2 + edge_dy**2)
          segment_length = Math.sqrt(length_sq)
          next if edge_length <= 0.001
          parallel = ((dx * edge_dx + dy * edge_dy) / (segment_length * edge_length)).abs
          next if parallel < 0.999
          perpendicular = ((Float(insert_first[0]) - Float(first[0])) * dy -
            (Float(insert_first[1]) - Float(first[1])) * dx).abs / segment_length
          next if perpendicular > 25.0
          fractions = [insert_first, insert_second].map do |point|
            (((Float(point[0]) - Float(first[0])) * dx +
              (Float(point[1]) - Float(first[1])) * dy) / length_sq).clamp(0.0, 1.0)
          end
          [fractions.min, fractions.max]
        end.sort_by(&:first)
        cursor = 0.0
        remaining = []
        removals.each do |from, to|
          remaining << [cursor, from] if from > cursor + 0.0001
          cursor = [cursor, to].max
        end
        remaining << [cursor, 1.0] if cursor < 0.9999
        remaining.map do |from, to|
          [interpolate_array(first, second, from), interpolate_array(first, second, to)]
        end
      end
    end

    def interpolate_array(first, second, fraction)
      first.each_index.map { |index| Float(first[index]) + (Float(second[index]) - Float(first[index])) * fraction }
    end

    def interpolate_xyz(first, second, fraction, z_override = nil)
      values = interpolate_array(first, second, fraction)
      values[2] = z_override unless z_override.nil?
      Geom::Point3d.new(values.map(&:mm))
    end

    def interpolate_array_at_z(first, second, fraction, z)
      values = interpolate_array(first, second, fraction)
      values[2] = z
      values
    end

    def eave_paths(perimeter, blocked_edges, split_at_corners: false)
      if split_at_corners
        return perimeter.each_index.filter_map do |index|
          next if blocked_edges.include?(index)
          [perimeter[index], perimeter[(index + 1) % perimeter.length]]
        end
      end
      return [perimeter + [perimeter.first]] if blocked_edges.empty?
      count = perimeter.length
      start = ((blocked_edges.min + 1) % count)
      paths = []
      current = []
      count.times do |offset|
        index = (start + offset) % count
        if blocked_edges.include?(index)
          paths << current if current.length >= 2
          current = []
        else
          current << perimeter[index] if current.empty?
          current << perimeter[(index + 1) % count]
        end
      end
      paths << current if current.length >= 2
      paths
    end

    def supporting_faces(roof, first, second, role)
      edges = roof.entities.grep(Sketchup::Edge).select do |edge|
        next false if edge.soft? || edge.faces.length != 2
        next false unless CompoundRoof.roof_edge_role(edge) == role
        edge.vertices.all? { |vertex| point_on_3d_segment?(vertex.position, first, second) }
      end
      faces = unique_faces_by_normal(edges.flat_map(&:faces))
      return faces if faces.length == 2

      # A merged network run can cross several triangulation edges. SketchUp
      # may soften one of those edges or classify a short piece differently at
      # a multi-bay junction, even though the same two physical roof planes
      # continue along the run. Fall back to every roof edge lying on the
      # stored line, then reduce the adjacent faces to their two plane normals.
      line_edges = roof.entities.grep(Sketchup::Edge).select do |edge|
        edge.faces.any? && edge.vertices.all? do |vertex|
          point_on_3d_segment?(vertex.position, first, second)
        end
      end
      line_faces = unique_faces_by_normal(line_edges.flat_map(&:faces))
      return line_faces if line_faces.length == 2

      # Cappings can be intentionally stopped just behind a gable fascia. In
      # that case their endpoints lie on the same two roof planes but no longer
      # coincide with both vertices of the underlying ridge edge.
      midpoint = Geom.linear_combination(0.5, first, 0.5, second)
      invalid = [Sketchup::Face::PointUnknown, Sketchup::Face::PointOutside, Sketchup::Face::PointNotOnPlane]
      plane_faces = roof.entities.grep(Sketchup::Face).select do |face|
        next false unless first.distance_to_plane(face.plane).to_mm <= 1.0 && second.distance_to_plane(face.plane).to_mm <= 1.0
        !invalid.include?(face.classify_point(midpoint))
      end
      unique_faces_by_normal(plane_faces)
    end

    def unique_faces_by_normal(faces)
      faces.each_with_object({}) do |face, unique|
        key = face.normal.to_a.map { |value| value.abs < 1.0e-5 ? 0.0 : value.round(4) }.join(',')
        unique[key] ||= face
      end.values
    end

    def point_on_3d_segment?(point, first, second)
      line = second - first
      length_squared = line.dot(line)
      return false if length_squared <= 0
      fraction = (point - first).dot(line) / length_squared
      return false unless fraction.between?(-1.0e-5, 1.00001)
      projected_vector = line.clone
      projected_vector.length = line.length * fraction
      projected = first.offset(projected_vector)
      point.distance(projected).to_mm <= TOLERANCE_MM
    end

    def face_centroid(face)
      points = face.vertices.map(&:position)
      Geom::Point3d.new(points.sum(&:x) / points.length, points.sum(&:y) / points.length, points.sum(&:z) / points.length)
    end

    def plain_roof_material(model, material_id, parameters=nil)
      source = if parameters
        RoofDetails.material_for(model,parameters,'capping','SB Roof capping',material_id)
      else
        record = LibraryAdapter.texture_record(material_id)
        colour = record && RoofDetails::COLOURS.find { |name, _rgb| record['name'].include?(name) }
        name = colour ? colour.first : (record ? record['name'] : 'selected finish')
        RoofDetails.material(model, material_id, "SB Roof capping #{name}")
      end
      plain = RoofFinish.plain_material(model,source)
      if plain && plain != source
        %w[library_material_id colour_material_id].each do |key|
          value = source.get_attribute(D,key)
          plain.set_attribute(D,key,value) if value
        end
      end
      plain
    end

    def default_fascia_material_id
      records = RoofDetails.choices('Fascia')
      record = records.find { |item| item['name'].include?('Monument') } || records.first
      raise 'The SBG fascia catalogue is unavailable' unless record
      record['id']
    end
  end
end
