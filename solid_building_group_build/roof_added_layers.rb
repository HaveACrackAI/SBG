# frozen_string_literal: true
require_relative 'floor_outline'
require_relative 'layer_sections'
require_relative 'layer_stack'
require_relative 'roof_deck_junction'
module SolidBuildingGroupBuild
  module RoofAddedLayers
    extend self
    D='solid_building_group_build'
    def stack(parameters, normal_z:)
      recipe=parameters['layer_stack']
      return nil unless recipe
      raise ArgumentError, 'Unsupported roof layer-stack version.' unless recipe.is_a?(Hash) && recipe['version']==LayerStack::VERSION
      cosine=Float(normal_z)
      raise ArgumentError, 'Roof layer planes need a finite upward normal.' unless cosine.finite? && cosine>0.01 && cosine<=1.000001
      frame=parameters.fetch('rafter_depth',parameters.fetch('chord_depth',parameters.fetch('rafter_depth_mm',parameters.fetch('truss_chord_depth_mm',0)))).to_f
      frame=parameters.fetch('chord_depth',parameters.fetch('truss_chord_depth_mm',frame)).to_f if parameters['construction'].to_s.start_with?('Trussed')
      batten=parameters.fetch('batten_depth',parameters.fetch('batten_depth_mm',0)).to_f
      batten=0.0 if parameters['cover_type']=='Asphalt shingles'
      blanket=parameters.fetch('blanket_installed_mm',0).to_f
      blanket=0.0 if parameters['include_blanket']==false || parameters.dig('roof_layer_enabled','roof_insulation_material_id')==false
      cover=parameters.fetch('skin',parameters.fetch('thickness_mm',0)).to_f*(parameters['roof_outline_mm'] ? 1.0 : cosine)
      rows=[{'id'=>'frame','core'=>true,'thickness_mm'=>frame},{'id'=>'battens','core'=>true,'thickness_mm'=>batten},
            {'id'=>'blanket','core'=>true,'thickness_mm'=>blanket},{'id'=>'covering','core'=>true,'thickness_mm'=>cover}]
      additions=Marshal.load(Marshal.dump(LayerStack.physical_rows(Array(parameters['roof_recorded_layers']))))
      additions.each do |row|
        if row['position']=='within_framing'
          row['infill_of']='frame';row['infill_from']='end'
        elsif row.key?('infill_of')
          raise ArgumentError, 'Roof layer infill metadata disagrees with its position.'
        end
        if row['enabled']!=false
          raise ArgumentError, 'Included physical roof layers need a material and positive thickness.' unless Float(row['thickness_mm'])>0 && !row['material_id'].to_s.empty?
        end
      end
      datum={'id'=>'frame','face'=>'end'}
      raise ArgumentError, 'Use the roof structural datum.' unless recipe['datum']==datum
      raise ArgumentError, 'Keep the existing roof core order.' unless recipe.fetch('order').select{|id|%w[frame battens blanket covering].include?(id)}==%w[frame battens blanket covering]
      LayerStack.resolve(rows+additions,order:recipe.fetch('order'),datum:datum)
    end

    def offset(parameters, id, face:, normal_z:)
      return 0.0 unless parameters['layer_stack']
      desired=stack(parameters,normal_z:normal_z)
      original=parameters.merge('roof_recorded_layers'=>[],'layer_stack'=>{'version'=>1,'order'=>%w[frame battens blanket covering],'datum'=>{'id'=>'frame','face'=>'end'}})
      original=original.reject{|key,_|key=='roof_layer_enabled'}
      baseline=stack(original,normal_z:normal_z)
      desired['layers'].fetch(id).fetch(face+'_mm')-baseline['layers'].fetch(id).fetch(face+'_mm')
    end

    def build_ordered(model,roof,parameters,outline)
      original=roof.entities.grep(Sketchup::Group)
      planes={}
      surfaces(roof,Geom::Transformation.new,roof.get_attribute(D,'roof_envelope_version')==1 && roof.get_attribute(D,'gable_parameters_json').nil?) do |triangle,normal|
        key=normal.to_a.map{|value|value.round(7)}+[-normal.dot(Geom::Vector3d.new(triangle.first.to_a)).round(7)]
        planes[key] ||= {normal:normal,triangles:[]}
        planes[key][:triangles]<<triangle
      end
      raise ArgumentError, 'No roof planes found for ordered layers.' if planes.empty?
      cosines=planes.values.map{|plane|plane[:normal].z}
      if cosines.max-cosines.min>0.0001
        return build_mixed_pitch_deck(model,roof,parameters,planes,outline)
      end
      planes.each_value do |plane|
        normal=plane[:normal];cosine=normal.z;origin=plane[:triangles].first.first
        x=(plane[:triangles].first[1]-origin).normalize;y=normal.cross(x).normalize
        basis=Geom::Transformation.axes(origin,x,y,Z_AXIS);inverse=basis.inverse
        parts=plane[:triangles].map{|triangle|triangle.map{|point|q=point.transform(inverse);[q.x.to_mm,q.y.to_mm]}}
        layout=stack(parameters,normal_z:cosine)
        cover_top=layout['layers']['covering']['end_mm']
        LayerStack.physical_rows(Array(parameters['roof_recorded_layers'])).each do |row|
          bounds=layout['layers'].fetch(row['id']);next unless bounds['drawn']
          low=(bounds['start_mm']-cover_top)/cosine;high=(bounds['end_mm']-cover_top)/cosine
          material=Catalogue.library_material(model,row['material_id'],row['material_name'].to_s.empty? ? row['name'] : row['material_name'],[190,185,170])
          shape=parts
          if outline && row['position']!='above_covering'
            boundary=outline.map do |a,b|
              height=origin.z.to_mm-(normal.x*(a-origin.x.to_mm)+normal.y*(b-origin.y.to_mm))/normal.z
              point=Geom::Point3d.new(a.mm,b.mm,height.mm).transform(inverse)
              [point.x.to_mm,point.y.to_mm]
            end
            shape=FloorOutline.clip(parts,FloorOutline.triangles(boundary))
          end
          layer=roof.entities.add_group;layer.name=row['name'];layer.transformation=basis
          tag=row['position']=='above_covering' ? 'SB_ROOF_COVERING' : row['position']=='below_framing' ? 'SB_ROOF_EAVES' : 'SB_ROOF_BLANKET_INSULATION'
          layer.layer=model.layers[tag] || model.layers.add(tag)
          layer.set_attribute(D,'roof_added_layer',true);layer.set_attribute(D,'assembly_layer_id',row['id']);layer.set_attribute(D,'material_id',row['material_id'])
          infill=row['position']=='within_framing'
          intervals=infill ? LayerSections.intervals(original,low,high,inverse) : [[low,high]]
          intervals.each do |lo,hi|
            clear=infill ? FloorOutline.subtract(shape,LayerSections.at(original,(lo+hi)/2,inverse)) : shape
            FloorOutline.solid(layer,row['name'],tag,clear,lo,hi,material)
          end
          raise ArgumentError, 'Ordered layer has no available roof area.' if layer.entities.grep(Sketchup::Group).empty?
        end
      end
      roof
    end

    def build_mixed_pitch_deck(model, roof, parameters, planes, outline)
      rows=LayerStack.physical_rows(Array(parameters['roof_recorded_layers'])).reject { |row| row['enabled']==false }
      row=rows.first
      unless parameters['cover_type']=='Asphalt shingles' && rows.length==1 && row['representation']!='hidden'
        raise ArgumentError, 'Mixed-pitch shingles require a single drawn structural deck.'
      end
      depth=Float(row.fetch('thickness_mm'))
      touching=Hash.new { |vertices,key| vertices[key]=[] }
      key_for=lambda { |point| point.to_a.map { |axis| axis.to_mm.round(4) } }
      cutters=FloorOutline.triangles(outline) if outline
      panels=planes.values.flat_map do |plane|
        normal=plane[:normal]
        layout=stack(parameters,normal_z:normal.z).fetch('layers')
        deck=layout.fetch(row.fetch('id'))
        unless deck['drawn'] && (deck['end_mm']-layout.fetch('covering')['end_mm']).abs<0.001
          raise ArgumentError, 'The mixed-pitch deck must touch the underside of the roof surface.'
        end
        origin=plane[:triangles].first.first
        footprints=plane[:triangles].map { |triangle| triangle.map { |point| [point.x.to_mm,point.y.to_mm] } }
        footprints=FloorOutline.clip(footprints,cutters) if cutters
        footprints.map do |footprint|
          points=footprint.map do |x,y|
            z=origin.z.to_mm-(normal.x*(x-origin.x.to_mm)+normal.y*(y-origin.y.to_mm))/normal.z
            Geom::Point3d.new(x.mm,y.mm,z.mm)
          end
          [normal,points]
        end
      end
      raise ArgumentError, 'The mixed-pitch deck has no roof area.' if panels.empty?
      vertices=panels.flat_map(&:last).uniq { |point| key_for.call(point) }
      panels=panels.map do |normal,points|
        split=points.each_index.flat_map do |index|
          first=points[index]
          last=points[(index+1)%points.length]
          edge=last-first
          [first]+vertices.filter_map do |point|
            delta=point-first
            fraction=delta.dot(edge)/edge.dot(edge)
            next unless fraction.between?(0.000001,0.999999) && delta.cross(edge).length/edge.length<0.001.mm
            [fraction,point]
          end.sort_by(&:first).map(&:last)
        end
        split.each do |point|
          normals=touching[key_for.call(point)]
          normals << normal unless normals.any? { |other| other.dot(normal)>0.999999 }
        end
        [normal,split]
      end
      lower=touching.transform_values do |normals|
        case normals.length
        when 1 then [0,0,-depth/normals.first.z]
        when 2 then RoofDeckJunction.lower_seam_offset(normals.first.to_a,normals.last.to_a,depth)
        when 3
          first,second,third=normals
          cross=second.cross(third)
          determinant=first.dot(cross)
          raise ArgumentError, 'Three roof planes do not define a stable deck vertex.' if determinant.abs<0.000001
          sum=cross+third.cross(first)+first.cross(second)
          sum.to_a.map { |component| -depth*component/determinant }
        else
          raise ArgumentError, 'Mixed-pitch deck intersections of four or more planes need a separate junction detail.'

        end
      end
      material=Catalogue.library_material(model,row['material_id'],row['name'],[190,185,170])
      layer=roof.entities.add_group
      layer.name=row['name']
      layer.layer=model.layers['SB_ROOF_BLANKET_INSULATION'] || model.layers.add('SB_ROOF_BLANKET_INSULATION')
      layer.set_attribute(D,'roof_added_layer',true)
      layer.set_attribute(D,'assembly_layer_id',row['id'])
      layer.set_attribute(D,'material_id',row['material_id'])
      panels.each do |_normal,upper|
        underside=upper.map do |point|
          shift=lower.fetch(key_for.call(point))
          point.offset(Geom::Vector3d.new(*shift.map(&:mm)))
        end
        piece=layer.entities.add_group
        faces=[upper,underside.reverse]
        upper.each_index do |index|
          following=(index+1)%upper.length
          if (key_for.call(upper[index]) <=> key_for.call(upper[following]))<0
            faces << [upper[index],underside[index],underside[following]]
            faces << [upper[index],underside[following],upper[following]]
          else
            faces << [upper[index],underside[index],upper[following]]
            faces << [underside[index],underside[following],upper[following]]
          end
        end
        faces.each do |vertices|
          face=piece.entities.add_face(vertices)
          raise ArgumentError, 'A mixed-pitch deck panel collapsed.' unless face
          face.material=face.back_material=material
        end
        raise ArgumentError, 'A mixed-pitch deck panel did not close.' unless piece.manifold?
      end
      roof
    rescue StandardError
      layer.erase! if layer&.valid?
      raise
    end

    def surfaces(parent,transform=Geom::Transformation.new,selected=false,&block)
      dominant=parent.entities.grep(Sketchup::Face).select{|face|face.normal.z>0.01}.max_by(&:area) if selected && parent.get_attribute(D,'thickness_mm')
      parent.entities.each do |entity|
        if entity.is_a?(Sketchup::Group)
          next if entity.get_attribute(D,'assembly_layer_id')
          surfaces(entity,transform*entity.transformation,selected || %w[SB_ROOF_COVERING SB_ROOFS].include?(entity.layer.name),&block)
        elsif entity.is_a?(Sketchup::Face) && (selected || %w[SB_ROOFS SB_ROOF_COVERING].include?(entity.layer.name))
          next if dominant && entity.normal.dot(dominant.normal)<0.9999
          mesh=entity.mesh(0)
          mesh.polygons.each do |polygon|
            vertices=polygon.map{|index|mesh.point_at(index.abs).transform(transform)}
            next unless vertices.size==3
            normal=(vertices[1]-vertices[0]).cross(vertices[2]-vertices[0])
            next if normal.length<0.000001 || normal.normalize.z<=0.01
            yield vertices,normal.normalize
          end
        end
      end
    end
    def build(model,roof,p,ordered_outline:nil,ordered_supported:false)
      raise ArgumentError, 'Ordered layers are not yet enabled for this roof workflow.' if p['layer_stack'] && !ordered_supported
      if p['roof_insulation_applied'] && !p['roof_insulation_material_id'].to_s.empty?
        material=Catalogue.library_material(model,p['roof_insulation_material_id'],'Roof insulation',[175,179,183])
        paint=proc do |parent,selected=false|
          parent.entities.each do |entity|
            if entity.is_a?(Sketchup::Group)
              next if entity.get_attribute(D,'roof_added_layer')
              active=selected || entity.layer.name=='SB_ROOF_BLANKET_INSULATION'
              entity.set_attribute(D,'material_id',p['roof_insulation_material_id']) if active
              paint.call(entity,active)
            elsif selected && entity.is_a?(Sketchup::Face)
              entity.material=material;entity.back_material=material
            end
          end
        end
        paint.call(roof)
      end
      return build_ordered(model,roof,p,ordered_outline) if p['layer_stack']
      rows=Array(p['roof_recorded_layers']).select{|row|row['enabled']!=false && row['representation']=='drawn'}
      return roof if rows.empty?
      roof.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'roof_added_layer')}.each(&:erase!)
      original=roof.entities.grep(Sketchup::Group)
      planes={}
      root_envelope=roof.get_attribute(D,'roof_envelope_version')==1 && roof.get_attribute(D,'gable_parameters_json').nil?
      if root_envelope
        roof.entities.grep(Sketchup::Face).each do |face|
          next unless face.normal.z>0.01
          key=face.plane.map{|n|n.round(7)}
          mesh=face.mesh(0)
          planes[key] ||= {normal:face.normal,triangles:[]}
          mesh.polygons.each{|polygon|planes[key][:triangles]<<polygon.map{|index|mesh.point_at(index.abs)}}
        end
      else
        surfaces(roof) do |triangle,normal|
          key=normal.to_a.map{|n|n.round(7)}+[-normal.dot(Geom::Vector3d.new(triangle.first.to_a)).round(7)]
          planes[key] ||= {normal:normal,triangles:[]}
          planes[key][:triangles]<<triangle
        end
      end
      raise ArgumentError,'No roof covering planes were found for the added layer.' if planes.empty?
      cosines=planes.values.map{|plane|plane[:normal].z}
      raise ArgumentError,'Added roof layers require matching plane pitches; mixed-pitch junctions need an explicit layer detail.' if cosines.max-cosines.min>0.0001
      rows.each do |row|
        depth=Float(row.fetch('thickness_mm'));position=row.fetch('position')
        raise ArgumentError,'Drawn roof layers need positive finite thickness and a library material.' unless depth.finite? && depth>0 && !row['material_id'].to_s.empty?
        material=Catalogue.library_material(model,row['material_id'],row['material_name'].to_s.empty? ? row['name'] : row['material_name'],[190,185,170])
        planes.each_value do |plane|
          normal=plane[:normal];cos=normal.z;first=plane[:triangles].first;origin=first.first
          x=(first[1]-origin).normalize;y=normal.cross(x).normalize
          # Vertical extrusion keeps shared hip/valley boundaries coincident.
          basis=Geom::Transformation.axes(origin,x,y,Z_AXIS)
          inverse=basis.inverse
          parts=plane[:triangles].map{|triangle|triangle.map{|point|q=point.transform(inverse);[q.x.to_mm,q.y.to_mm]}}
          cover=p.fetch('skin',p.fetch('thickness_mm',0)).to_f*cos
          blanket=p.fetch('blanket_installed_mm',0).to_f
          batten=p.fetch('batten_depth',p.fetch('batten_depth_mm',0)).to_f
          frame=p.fetch('rafter_depth',p.fetch('chord_depth',p.fetch('rafter_depth_mm',p.fetch('truss_chord_depth_mm',0)))).to_f
          offsets=plane[:offsets] ||= Hash.new(0.0)
          case position
          when 'above_covering'
            low=offsets[position];high=low+depth/cos
          when 'above_framing'
            raise ArgumentError,'This roof has no framing build-up to place that layer.' unless frame>0
            low=-(cover+blanket+batten)/cos+offsets[position];high=low+depth/cos
            raise ArgumentError,'Above-framing layers exceed the available build-up; choose another position.' if high>-cover/cos+0.001
          when 'within_framing'
            raise ArgumentError,'Within-framing layers exceed the frame depth.' unless frame>0 && offsets[position]+depth/cos<=frame/cos+0.001
            high=-(cover+blanket+batten)/cos-offsets[position];low=high-depth/cos
          when 'below_framing'
            raise ArgumentError,'This roof has no framing build-up to place that layer.' unless frame>0
            high=-(cover+blanket+batten+frame)/cos-offsets[position];low=high-depth/cos
          else
            raise ArgumentError,'Choose a supported drawn roof layer position.'
          end
          layer=roof.entities.add_group;layer.name=row['name'];layer.transformation=basis
          tag=position=='above_covering' ? 'SB_ROOF_COVERING' : position=='below_framing' ? 'SB_ROOF_EAVES' : 'SB_ROOF_BLANKET_INSULATION'
          layer.layer=model.layers[tag] || model.layers.add(tag)
          layer.set_attribute(D,'roof_added_layer',true);layer.set_attribute(D,'assembly_layer_id',row['id'] || row['name']);layer.set_attribute(D,'material_id',row['material_id'])
          intervals=position=='above_covering' ? [[low,high]] : LayerSections.intervals(original,low,high,inverse)
          intervals.each do |lo,hi|
            clear=position=='above_covering' ? parts : FloorOutline.subtract(parts,LayerSections.at(original,(lo+hi)/2,inverse))
            FloorOutline.solid(layer,row['name'],tag,clear,lo,hi,material)
          end
          offsets[position]+=depth/cos
        end
      end
      roof
    end
  end
end
