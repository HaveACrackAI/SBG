# frozen_string_literal: true
require_relative 'garage_motion'
module SolidBuildingGroupBuild
  module InteractionUpgrade
    extend self

    def wall_groups(model)
      d=Generators::DICTIONARY
      model.entities.grep(Sketchup::Group).select{|group|group.valid? && group.get_attribute(d,'kind')=='wall'}
    end

    def clear_pocket_continuations(model,source_id)
      d=Generators::DICTIONARY
      wall_groups(model).select do |candidate|
        records=JSON.parse(candidate.get_attribute(d,'cavity_pocket_continuations_json','[]'))
        kept=records.reject{|record|record['source_door_id']==source_id}
        next false if kept.length==records.length
        candidate.set_attribute(d,'cavity_pocket_continuations_json',kept.to_json)
        true
      end
    end

    # Return a continuous, collinear path away from one end of the host wall.
    # Perpendicular branches at the same junction are deliberately ignored.
    def continuation_chain(model,host,host_point,axis)
      chain=[];used={host.entityID=>true};point=host_point
      loop do
        match=wall_groups(model).filter_map do |candidate|
          next if used[candidate.entityID]
          path=Generators.wall_points(candidate)
          next unless path && path.length==2
          endpoints=[path.first,path.last]
          joined=endpoints.each_index.min_by{|index|endpoints[index].distance(point)}
          next unless endpoints[joined].distance(point).to_mm<=2.0
          vector=(endpoints[1-joined]-endpoints[joined]).normalize
          next unless vector.dot(axis).abs>=0.999
          [candidate,joined,path,vector]
        end.first
        break unless match
        candidate,joined,path,vector=match
        length=path.first.distance(path.last).to_mm
        chain<<[candidate,joined,length]
        used[candidate.entityID]=true
        point=path[1-joined]
        axis=vector
      end
      chain
    end

    def pocket_plan(model,wall,spec,direction,travel,required)
      path=Generators.wall_points(wall);segment=spec['segment_index'].to_i
      a,b=path[segment],path[segment+1];length=a.distance(b).to_mm
      left=direction=='left'
      host_space=left ? spec['offset_mm'].to_f : length-spec['offset_mm'].to_f-spec['width_mm'].to_f
      endpoint=left ? a : b
      axis=left ? (a-b).normalize : (b-a).normalize
      chain=continuation_chain(model,wall,endpoint,axis)
      return nil if host_space+chain.sum{|item|item[2]}<required
      overflow=[travel-host_space,0.0].max
      records=[]
      chain.each do |candidate,joined,wall_length|
        break if overflow<=0.001
        width=[overflow,wall_length].min
        offset=joined==0 ? 0.0 : wall_length-width
        records<<[candidate,{
          'source_door_id'=>spec['id'],'kind'=>'cavity_pocket_continuation',
          'segment_index'=>0,'offset_mm'=>offset,'width_mm'=>width,
          'height_mm'=>spec['height_mm'],'sill_mm'=>0,
          'header_bearing_mm'=>spec.fetch('header_bearing_mm',45),
          'header_depth_mm'=>spec.fetch('header_depth_mm',140),
          'header_thickness_mm'=>spec.fetch('header_thickness_mm',35)
        }]
        overflow-=width
      end
      records
    end
    # The caller owns the Undo operation. Only the selected door's host is rebuilt.
    def cycle_handing(model, door)
      d=Generators::DICTIONARY
      raise ArgumentError,'Exit group editing before changing door handing.' if model.active_path
      spec=JSON.parse(door.get_attribute(d,'door_spec_json','{}'))
      internal=spec['door_class']=='Internal Doors'
      allowed=spec['operation']=='hinged' || (internal && spec['door_type']=='cavity')
      raise ArgumentError,'Handing applies to hinged doors and internal cavity sliders.' unless allowed
      wall=Generators.host_wall_for(model,door)
      raise ArgumentError,'Door host wall is missing.' unless wall && wall.valid?
      dirty_walls=clear_pocket_continuations(model,spec['id'])
      states=if internal
        [
          ['internal_hinged','inside_left','left','inside left'],
          ['internal_hinged','inside_right','right','inside right'],
          ['cavity','inside_left','left','cavity slider'],
          ['internal_hinged','outside_left','left','outside left'],
          ['internal_hinged','outside_right','right','outside right']
        ]
      else
        [
          [spec['door_type'],'inside_left','left','inside left'],
          [spec['door_type'],'inside_right','right','inside right'],
          [spec['door_type'],'outside_left','left','outside left'],
          [spec['door_type'],'outside_right','right','outside right']
        ]
      end
      current=states.index do |door_type,swing,direction,_label|
        if door_type=='cavity'
          spec['door_type']=='cavity'
        else
          spec['door_type']==door_type && spec['swing_position']==swing && spec['opening_direction']==direction
        end
      end || -1
      next_index=(current+1)%states.length
      door_type,state,direction,label=states[next_index]
      if door_type=='cavity'
        path=SegmentWalls.path(wall,:outer)
        segment=spec['segment_index'].to_i
        length=path[segment].distance(path[segment+1]).to_mm
        width=spec['width_mm'].to_f
        travel=width-2*spec.fetch('frame_width_mm',50).to_f
        required=travel+90.0
        left_plan=pocket_plan(model,wall,spec,'left',travel,required)
        right_plan=pocket_plan(model,wall,spec,'right',travel,required)
        if left_plan
          direction='left';continuations=left_plan
        elsif right_plan
          direction='right';continuations=right_plan
        else
          door_type,state,direction,label=states[(next_index+1)%states.length]
          label="#{label} — cavity skipped; insufficient pocket space"
        end
        if door_type=='cavity'
          continuations.each do |candidate,record|
            records=JSON.parse(candidate.get_attribute(d,'cavity_pocket_continuations_json','[]'))
            candidate.set_attribute(d,'cavity_pocket_continuations_json',(records+[record]).to_json)
            dirty_walls<<candidate
          end
        end
      end
      specs=Generators.wall_openings(wall)
      raise ArgumentError,'Door schedule link is missing or duplicated.' unless specs.count{|o|o['id']==spec['id']}==1
      previous_cavity=spec['door_type']=='cavity'
      next_cavity=door_type=='cavity'
      updated=spec.merge('door_type'=>door_type,'swing_position'=>state,'opening_direction'=>direction,
                         'continuous_pocket_fit'=>(door_type=='cavity'))
      # Handing changes move the usable swing sector to the other side of the
      # opening. Recalculate the plan label against that new swing instead of
      # carrying the previous side's saved transform into the replacement.
      updated['plan_label_transform']=nil
      wall.set_attribute(d,'openings_json',specs.map{|o|o['id']==spec['id'] ? o.merge(updated) : o}.to_json)
      name,layer=door.name,door.layer
      Generators.rebuild_wall(model,wall) if previous_cavity != next_cavity
      dirty_walls.uniq.each{|candidate|Generators.rebuild_wall(model,candidate) if candidate.valid? && candidate!=wall}
      replacement=Generators.insert_door(
        model,wall,updated['width_mm'],updated['height_mm'],updated['sill_mm'].to_f,
        segment_index:updated['segment_index'].to_i,offset_mm:updated['offset_mm'].to_f,
        options:updated.merge('skip_wall_rebuild'=>true)
      )
      replacement.name=name;replacement.layer=layer
      model.entities.erase_entities(door)
      model.selection.clear;model.selection.add(replacement)
      label
    end

    def prepare(model,door)
      d=Generators::DICTIONARY
      spec=JSON.parse(door.get_attribute(d,'door_spec_json','{}'))
      return if door.get_attribute(d,'interaction_open',false)
      case spec['operation']
      when 'hinged' then hinged_door(model,door,spec)
      when 'sliding' then sliding_door(model,door)
      end
    end

    def hinged_door(model,door,spec)
      d=Generators::DICTIONARY
      body=Generators.assembly_body(door)
      wall=Generators.host_wall_for(model,door)
      raise ArgumentError,'Door host wall is missing.' unless wall && wall.valid?
      points=Generators.wall_points_local(wall);segment=spec['segment_index'].to_i
      across=(points[segment+1]-points[segment]).normalize
      swing=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='door_swing_indicator'}
      curve=swing && swing.entities.grep(Sketchup::Edge).map(&:curve).find{|c|c.is_a?(Sketchup::ArcCurve)}
      raise ArgumentError,'Door swing reference is missing.' unless curve
      leaf=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='door_leaf'}
      panels=leaf.entities.grep(Sketchup::Group).select{|g|g.get_attribute(d,'role')=='door_panel'}
      raise ArgumentError,'Door panels are missing.' if panels.empty?
      primary=Geom::Transformation.rotation(curve.center,Z_AXIS,curve.normal.z>0 ? 90.degrees : -90.degrees)
      if panels.length==1
        panels.first.set_attribute(d,'door_open_transform',primary.to_a)
      else
        # The existing swing arc locates the chosen hinge. The opposite leaf
        # uses the other outside jamb and rotates the opposite way.
        radius=curve.radius
        right=spec.fetch('swing_position','inside_left').end_with?('right')
        other=curve.center.offset(across,right ? -radius : radius)
        alternate=Geom::Transformation.rotation(other,Z_AXIS,curve.normal.z>0 ? -90.degrees : 90.degrees)
        panels.each_with_index{|panel,i|panel.set_attribute(d,'door_open_transform',((right ? i==panels.length-1 : i==0) ? primary : alternate).to_a)}
      end
      hardware=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='door_hardware'}
      if hardware
        hardware.entities.grep(Sketchup::Group).each do |part|
          next if %w[hinge weather_seal].include?(part.get_attribute(d,'role'))
          nearest=panels.min_by{|panel|panel.bounds.center.distance(part.bounds.center)}
          part.set_attribute(d,'door_open_transform',nearest.get_attribute(d,'door_open_transform'))
        end
      end
      door.set_attribute(d,'interaction_open',false)
      door.set_attribute(d,'interaction_version',2)
      panels
    end

    def moving_parts(door)
      parts=[]
      visit=lambda{|entities|entities.grep(Sketchup::Group).each{|g|parts<<g if g.get_attribute(Generators::DICTIONARY,'door_open_transform');visit.call(g.entities)}}
      visit.call(door.entities)
      parts
    end

    def toggle(model,door)
      spec=JSON.parse(door.get_attribute(Generators::DICTIONARY,'door_spec_json','{}'))
      return GarageMotion.toggle(model,door) if spec.fetch('operation','').start_with?('garage_')
      prepare(model,door) unless door.get_attribute(Generators::DICTIONARY,'interaction_version')
      parts=moving_parts(door)
      raise ArgumentError,'Interaction for this door type is not implemented yet.' if parts.empty?
      state=!door.get_attribute(Generators::DICTIONARY,'interaction_open',false)
      parts.each do |part|
        part.set_attribute(Generators::DICTIONARY,'door_closed_transform',part.transformation.to_a) if state
        part.transformation=Geom::Transformation.new(part.get_attribute(Generators::DICTIONARY,state ? 'door_open_transform' : 'door_closed_transform'))
      end
      door.set_attribute(Generators::DICTIONARY,'interaction_open',state)
    end
    # Add movement metadata to older SBG sliders without rebuilding the host.
    # Call inside an undoable model operation.
    def sliding_door(model,door)
      dictionary=Generators::DICTIONARY
      body=Generators.assembly_body(door)
      spec=JSON.parse(door.get_attribute(dictionary,'door_spec_json','{}'))
      raise ArgumentError,'Select an SBG sliding door.' unless spec['operation']=='sliding'
      raise ArgumentError,'Close the door before upgrading its interaction.' if door.get_attribute(dictionary,'interaction_open',false)
      wall=Generators.host_wall_for(model,door)
      raise ArgumentError,'Host wall is unavailable.' unless wall && wall.valid?
      points=Generators.wall_points_local(wall)
      segment=spec.fetch('segment_index').to_i
      direction=(points[segment+1]-points[segment]).normalize
      leaf=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(dictionary,'role')=='door_leaf'}
      panels=leaf && leaf.entities.grep(Sketchup::Group).select{|g|g.get_attribute(dictionary,'role')=='door_panel'}
      raise ArgumentError,'Expected separate door panels.' unless panels && panels.length>=1
      width=(spec.fetch('width_mm').to_f-2*spec.fetch('frame_width_mm',50).to_f).mm/panels.length
      fixed=spec.fetch('opening_direction','left')=='right' ? panels.length-1 : 0
      if panels.length==1
        motion=Generators.vector_scale(direction,spec.fetch('opening_direction','left')=='right' ? width : -width)
        transform=Geom::Transformation.translation(motion).to_a
        panels.first.set_attribute(dictionary,'door_open_transform',transform)
        hardware=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(dictionary,'role')=='door_hardware'}
        hardware.set_attribute(dictionary,'door_open_transform',transform) if hardware
      end
      panels.each_with_index do |panel,index|
        next if index==fixed
        motion=Generators.vector_scale(direction,(fixed-index)*width)
        panel.set_attribute(dictionary,'door_open_transform',Geom::Transformation.translation(motion).to_a)
      end
      door.set_attribute(dictionary,'interaction_open',false)
      door.set_attribute(dictionary,'interaction_version',1)
      panels
    end
  end
end
