# frozen_string_literal: true
module SolidBuildingGroupBuild
  module OpeningTrims
    extend self
    CATEGORY = 'Architraves / Skirtings Profiles'

    def choice(record)
      points = record['profile_outline_mm'] || record['profile_outline_normalized']
      raise ArgumentError, 'Choose a trim product with a profile outline.' unless points.is_a?(Array) && points.size >= 3
      points = points.map { |x,y| [Float(x),Float(y)] }
      xs,ys = points.transpose
      raise ArgumentError, 'The trim profile has invalid dimensions.' unless points.flatten.all?(&:finite?) && xs.max > xs.min && ys.max > ys.min
      result = record.slice('id','name')
      if record['profile_outline_mm']
        result.merge!('width_mm'=>ys.max-ys.min,'thickness_mm'=>xs.max-xs.min)
      end
      result
    end

    def validate(spec)
      %w[internal external].each do |side|
        prefix = "#{side}_architrave"
        next if spec["#{prefix}_product_id"].to_s.empty?
        record = LibraryAdapter.texture_record(spec["#{prefix}_product_id"])
        raise ArgumentError, 'The selected trim is no longer in the library.' unless record
        choice(record)
        %w[width thickness].each do |dimension|
          number = Float(spec["#{prefix}_#{dimension}_mm"])
          raise ArgumentError, 'Trim width and thickness must be positive.' unless number.finite? && number > 0
          spec["#{prefix}_#{dimension}_mm"] = number
        end
      end
      spec
    end

    # Cross-section coordinates are depth out from the wall and width away
    # from the opening. Matching 45-degree end planes preserve the profile.
    def member_rings(outline, member, length, height, door)
      outline.map do |depth,width|
        case member
        when :left then [[-width,depth,door ? 0 : -width],[-width,depth,height+width]]
        when :right then [[length+width,depth,door ? 0 : -width],[length+width,depth,height+width]]
        when :top then [[-width,depth,height+width],[length+width,depth,height+width]]
        when :bottom then [[-width,depth,-width],[length+width,depth,-width]]
        end
      end.transpose
    end

    def build(entities, spec, side, origin, direction, normal, sill, length, height, door: false)
      prefix = "#{side}_architrave"
      id = spec["#{prefix}_product_id"]
      return false if id.to_s.empty? # Legacy openings retain their approved geometry.
      validate(spec)
      record = LibraryAdapter.texture_record(id)
      config = {'profile'=>record['name'],'profile_id'=>id,
        'height_mm'=>spec["#{prefix}_width_mm"], 'thickness_mm'=>spec["#{prefix}_thickness_mm"]}
      outline = WallSkirting.profile_outline(config)
      outline ||= [[0,0],[config['thickness_mm'],0],[config['thickness_mm'],config['height_mm']],[0,config['height_mm']]]
      model = Sketchup.active_model
      material = if record['asset_kind'] == 'profile_geometry'
        Catalogue.material(model,"SBG Trim — #{record['name']}",record['material_rgb'] || [242,242,238])
      else
        Catalogue.library_material(model,id,record['name'],[242,242,238])
      end
      group = entities.add_group
      group.name = "SB #{side.capitalize} architraves — #{record['name']}"
      tag = side == 'external' ? 'SB_EXTERNAL_TRIMS' : (door ? 'SB_DOOR_ARCHITRAVES' : 'SB_WINDOW_ARCHITRAVES')
      group.layer = model.layers[tag] || model.layers.add(tag)
      group.set_attribute(Generators::DICTIONARY,'role',side == 'external' ? 'external_architrave' : (door ? 'internal_door_architraves' : 'internal_window_architraves'))
      group.set_attribute(Generators::DICTIONARY,'product_id',id)
      group.set_attribute(Generators::DICTIONARY,'product_name',record['name'])
      group.set_attribute(Generators::DICTIONARY,'width_mm',config['height_mm'])
      group.set_attribute(Generators::DICTIONARY,'thickness_mm',config['thickness_mm'])
      members = door ? %i[left right top] : %i[left right top bottom]
      members.each do |member|
        part = group.entities.add_group
        rings = member_rings(outline,member,length.to_mm,height.to_mm,door).map do |ring|
          ring.map { |x,y,z| Geom::Point3d.new((x*100).mm,(y*100).mm,(z*100).mm) }
        end
        faces = [rings[0].reverse,rings[1]]
        outline.size.times { |i| j=(i+1)%outline.size; faces << [rings[0][i],rings[0][j],rings[1][j],rings[1][i]] }
        faces.each do |points|
          raise ArgumentError, 'The selected trim profile cannot form a solid member.' unless Generators.face_with_material(part.entities,points,material)
        end
        part.transform!(Geom::Transformation.axes(origin.offset(Z_AXIS,sill),direction,normal.normalize,Z_AXIS) * Geom::Transformation.scaling(0.01))
      end
      true
    end
  end
end
