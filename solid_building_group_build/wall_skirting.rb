# frozen_string_literal: true
module SolidBuildingGroupBuild
  module WallSkirting
    extend self
    D = 'solid_building_group_build'

    def settings(parameters)
      value = parameters['skirting'] || {}
      value = value.transform_keys(&:to_s)
      result = {'enabled'=>false, 'drawn'=>false, 'profile'=>'Square edge','profile_id'=>'sbg.profile.skirting.square_edge',
        'height_mm'=>70, 'thickness_mm'=>18, 'sides'=>'Both'}.merge(value)
      if result['enabled']
        raise ArgumentError, 'Choose Inside, Outside or Both skirting sides.' unless %w[Inside Outside Both].include?(result['sides'])
        %w[height_mm thickness_mm].each do |key|
          number = Float(result[key]) rescue nil
          raise ArgumentError, 'Choose positive skirting height and thickness.' unless number && number.finite? && number > 0
          result[key] = number
        end
        profile_outline(result) if result['drawn']
      end
      result
    end

    def sides(parameters, config)
      return [:inner] unless parameters['classification']=='internal'
      {'Inside'=>[:inner],'Outside'=>[:outer],'Both'=>[:inner,:outer]}.fetch(config.fetch('sides','Both'))
    end

    def profile_outline(config)
      return nil if config['profile'] == 'Square edge' && config['profile_id'] == 'sbg.profile.skirting.square_edge'
      record = LibraryAdapter.texture_record(config['profile_id'])
      points = record && (record['profile_outline_mm'] || record['profile_outline_normalized'])
      raise ArgumentError, 'Choose a skirting profile with a usable outline.' unless points.is_a?(Array) && points.length >= 3
      points = points.map { |x,y| [Float(x),Float(y)] }
      points.pop if points.first == points.last
      raise ArgumentError, 'Invalid skirting profile coordinates.' unless points.flatten.all?(&:finite?)
      xs,ys = points.transpose
      width,height = xs.max-xs.min,ys.max-ys.min
      raise ArgumentError, 'Invalid skirting profile dimensions.' unless width > 0 && height > 0
      points.map { |x,y| [(x-xs.min)/width*config['thickness_mm'],(y-ys.min)/height*config['height_mm']] }
    end

    def add_profile(entities, origin, direction, normal, length_mm, outline, material)
      # Build enlarged to retain small decorative edges within SketchUp tolerance.
      part = entities.add_group
      face = part.entities.add_face(outline.map { |x,y| Geom::Point3d.new((x*100).mm,(y*100).mm,0) })
      raise ArgumentError, 'The selected skirting outline cannot form a face.' unless face
      face.reverse! if face.normal.z < 0
      face.pushpull((length_mm*100).mm)
      part.entities.grep(Sketchup::Face).each { |f| f.material = material; f.back_material = material }
      part.transform!(Geom::Transformation.axes(origin,normal,Geom::Vector3d.new(0,0,1),direction) * Geom::Transformation.scaling(0.01))
    end

    # Coordinates are scalar distances along the finished face, in millimetres.
    def intervals(length_mm, openings, anchor_shift_mm = 0)
      cuts = openings.select{|o| o['sill_mm'].to_f <= 0.1 && o['height_mm'].to_f > 0}.map do |o|
        start = o['offset_mm'].to_f + anchor_shift_mm
        [start, start + o['width_mm'].to_f]
      end.select{|a,b| b > a}.sort_by(&:first)
      cursor = 0.0
      spans = []
      cuts.each do |a,b|
        a = [[a,0.0].max,length_mm].min
        b = [[b,0.0].max,length_mm].min
        spans << [cursor,a] if a > cursor + 0.01
        cursor = [cursor,b].max
      end
      spans << [cursor,length_mm] if length_mm > cursor + 0.01
      spans
    end

    def build(model, wall, parameters, segment_index: nil)
      config = settings(parameters)
      return [] unless config['enabled'] && config['drawn']
      outline = profile_outline(config)
      outer = SegmentWalls.path_local(wall,:outer)
      inner = SegmentWalls.path_local(wall,:inner)
      openings = Generators.wall_openings(wall)
      indices = segment_index.nil? ? (0...outer.length-1).to_a : [segment_index]
      material = Catalogue.library_material(model,config['material_id'],config['material_name'] || 'Generic skirting',[235,235,230])
      groups = []
      indices.each do |index|
        raise ArgumentError, 'Unknown skirting wall segment.' unless index >= 0 && index < outer.length-1
        faces = sides(parameters,config)
        faces.each do |role|
          path = role == :inner ? inner : outer
          a,b = path[index],path[index+1]
          direction = b-a
          next if direction.length.to_mm <= 0.01
          direction.normalize!
          normal = Geom::Vector3d.new(-direction.y,direction.x,0).normalize
          toward_inside = inner[index]-outer[index]
          normal.reverse! if normal.dot(toward_inside) < 0
          normal.reverse! if role == :outer
          depth = normal.clone
          depth.length = config['thickness_mm'].mm
          shift = (outer[index]-a).dot(direction).to_mm
          relevant = openings.select{|o|o['segment_index'].to_i == index}
          spans = intervals(a.distance(b).to_mm,relevant,shift)
          next if spans.empty?
          group = Generators.wall_layer_group(model,wall,"SB Skirting #{index+1} #{role}",'SB_WALL_INTERNAL_LINING')
          group.set_attribute(D,'role','wall_skirting')
          group.set_attribute(D,'wall_segment_index',index)
          group.set_attribute(D,'skirting_side',role.to_s)
          spans.each do |left,right|
            if outline
              add_profile(group.entities,a.offset(direction,left.mm),direction,normal,right-left,outline,material)
            else
              Generators.add_rect_prism(group.entities,a.offset(direction,left.mm),a.offset(direction,right.mm),depth,0,config['height_mm'].mm,material)
            end
          end
          groups << group
        end
      end
      groups
    end
  end
end
