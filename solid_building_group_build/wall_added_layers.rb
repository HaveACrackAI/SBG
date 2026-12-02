# frozen_string_literal: true
require_relative 'layer_sections'
require_relative 'floor_outline'
module SolidBuildingGroupBuild
  module WallAddedLayers
    extend self
    D='solid_building_group_build'
    def finish(parent,wall,p,outside,inside,index,openings,material)
      top=p.fetch('wall_height_mm').to_f.mm
      exterior=SegmentWalls.path_local(wall,:outer)
      Generators.add_multi_opening_solid(parent.entities,outside[index],outside[index+1],inside[index],inside[index+1],openings,top,material,exterior[index],exterior[index+1])
      shape=p.fetch('top_profile','standard')
      if %w[skillion_left skillion_right].include?(shape) || p['ceiling_fit']
        a,b=outside[index,2];direction=(b-a).normalize;run=a.distance(b)
        vertices=parent.entities.grep(Sketchup::Edge).flat_map(&:vertices).uniq.select{|v|(v.position.z-a.z-top).abs<0.001.mm}
        vertices.each do |v|
          point=v.position
          height=if p['ceiling_fit']
            Generators.ceiling_fit_height(p['ceiling_fit'].fetch('outer'),Geom::Point3d.new(point.x,point.y,a.z))
          else
            distance=(point-a).dot(direction)
            top+(shape=='skillion_left' ? run-distance : distance)*Math.tan(p.fetch('top_profile_pitch_degrees',5).to_f.degrees)
          end
          parent.entities.transform_by_vectors([v],[Geom::Vector3d.new(0,0,height-top)])
        end
      elsif shape=='gable'
        Generators.add_wall_top_profile(parent.entities,outside[index,2],inside[index,2],top,shape,p.fetch('top_profile_pitch_degrees',5).to_f,material)
      end
    end
    def build(model,wall,p,original)
      rows=Array(p['assembly_layers']).select{|row|!row['core'] && (!p['layer_stack'] || row['physical']!=false) && row['enabled']!=false && row['representation']=='drawn'}
      {'insulation'=>['insulation_depth_mm','within_frame','insulation'], 'membrane'=>['membrane_depth_mm','outside_face_of_frame','sarking_or_membrane']}.each do |id,(key,position,prefix)|
        core=Array(p['assembly_layers']).find{|row|row['core'] && row['id']==id}
        next unless core && core['representation']=='drawn' && core['enabled']!=false && p.fetch(key,0).to_f>0
        rows<<core.merge('id'=>id,'name'=>core['name'] || id.capitalize,'position'=>position,'thickness_mm'=>p[key], 'material_id'=>p["#{prefix}_material_id"] || core['material_id'],'material_name'=>p["#{prefix}_material_name"] || core['material_name'])
      end
      stack=WallAssembly.stack(p) if p['layer_stack']
      return if rows.empty?
      sign=wall.get_attribute(D,'external_side')=='Left' ? 1 : -1
      offsets=Hash.new(0.0)
      exterior=SegmentWalls.path_local(wall,:outer)
      indices=p.key?('_segment_index') ? [p['_segment_index']] : (0...exterior.length-1).to_a
      rows.each do |row|
        depth=Float(row.fetch('thickness_mm'));position=row.fetch('position')
        raise ArgumentError,'Drawn layers need positive finite thickness.' unless depth.finite? && depth>0
        material=Catalogue.library_material(model,row['material_id'],row['material_name'].to_s.empty? ? row['name'] : row['material_name'],[190,185,170])
        indices.each do |index|
          openings=Generators.wall_openings(wall).select{|o|o['segment_index'].to_i==index}
          layer=Generators.wall_layer_group(model,wall,row['name'],row['id']=='membrane' ? 'SB_WALL_SARKING' : position=='inside_face_of_frame' || position=='inside_lining' ? 'SB_WALL_INTERNAL_LINING' : position=='within_frame' ? 'SB_WALL_INSULATION' : 'SB_WALL_EXTERNAL_FINISH')
          layer.set_attribute(D,'assembly_layer_id',row['id']);layer.set_attribute(D,'material_id',row['material_id'])
          if position=='within_frame'
            offset=stack ? stack['layers'].fetch(row['id'])['start_mm']-stack['layers'].fetch('frame')['start_mm'] : offsets[position]
            raise ArgumentError,'Added insulation exceeds the frame depth.' if offset+depth>p['stud_depth_mm'].to_f+0.001
            a,b=SegmentWalls.path_local(wall,:frame_outer)[index,2]
            direction=(b-a).normalize;normal=Geom::Vector3d.new(-direction.y,direction.x,0);normal.reverse! if sign>0
            basis=Geom::Transformation.axes(a,direction,Z_AXIS,normal)
            envelope=wall.entities.add_group
            begin
              finish(envelope,wall,p,SegmentWalls.path_local(wall,:frame_outer),SegmentWalls.path_local(wall,:frame_inner),index,openings,material)
              lo=offset;hi=lo+depth
              intervals=LayerSections.intervals(original+[envelope],lo,hi,basis.inverse)
              layer.transformation=basis
              intervals.each do |low,high|
                sections=LayerSections.at([envelope],(low+high)/2,basis.inverse)
                clear=FloorOutline.subtract(sections,LayerSections.at(original,(low+high)/2,basis.inverse))
                FloorOutline.solid(layer,row['name'],'SB_WALL_INSULATION',clear,low,high,material)
              end
            ensure
              envelope.erase! if envelope.valid?
            end
          elsif stack
            first=SegmentWalls.path_local(wall,[row['id'],:start])
            last=SegmentWalls.path_local(wall,[row['id'],:end])
            finish(layer,wall,p,first,last,index,openings,material)
          else
            role=%w[outside_finish outside_face_of_frame].include?(position) ? (position=='outside_finish' ? :outer : :frame_outer) : (position=='inside_lining' ? :inner : :frame_inner)
            direction=%w[outside_finish outside_face_of_frame].include?(position) ? sign : -sign
            path=SegmentWalls.path_local(wall,role)
            first=Generators.offset_path(path,direction*offsets[position].mm)
            last=Generators.offset_path(path,direction*(offsets[position]+depth).mm)
            finish(layer,wall,p,first,last,index,openings,material)
          end
        end
        offsets[position]+=depth
      end
    end
  end
end
