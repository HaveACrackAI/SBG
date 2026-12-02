# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module WallEditTools
    extend self
    def validate(wall, terminal=false)
      m=Sketchup.active_model
      raise 'Exit group editing first.' if m.active_path
      raise 'Choose an SBG wall.' unless wall && wall.valid? && wall.parent==m && wall.get_attribute(Generators::DICTIONARY,'kind')=='wall'
      points=Generators.wall_points(wall)
      raise 'A closed perimeter has no free end to edit.' if terminal && points.first.distance(points.last).to_mm<0.01
    end
    def transaction(label, resolve: false)
      m=Sketchup.active_model;m.start_operation(label,true)
      begin
        yield m
        raise 'Wall edits must not invoke a whole-model rebuild.' if resolve
        m.commit_operation
      rescue
        m.abort_operation
        raise
      end
    end
    def move(wall,vector)
      validate(wall)
      raise 'Move must be horizontal.' if vector.z.abs>0.01.mm
      # Movement is a rigid transform, not a global wall regeneration. Keep
      # existing shape and opening offsets; explicit join tools reconnect it.
      transaction('SBG move wall and openings', resolve: false) do |m|
        objects=m.entities.grep(Sketchup::Group).select{|g|%w[door window].include?(g.get_attribute(Generators::DICTIONARY,'kind')) && Generators.host_wall_for(m,g)==wall}
        tr=Geom::Transformation.translation(vector)
        wall.transformation=tr*wall.transformation
        wall.set_attribute(Generators::DICTIONARY,'container_transform_json',wall.transformation.to_a.to_json)
        raw=JSON.parse(wall.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}'))
        raw.each_value{|roles|roles.each_value{|xy|xy[0]+=vector.x.to_mm;xy[1]+=vector.y.to_mm}}
        wall.set_attribute(Generators::DICTIONARY,'junction_role_overrides_json',raw.to_json)
        objects.each{|g|g.transformation=tr*g.transformation}
      end
    end
    def move_opening(object,offset_mm)
      model=Sketchup.active_model
      kind=object&.get_attribute(Generators::DICTIONARY,'kind')
      raise 'Choose an SBG door or window.' unless %w[door window].include?(kind) && object.valid? && object.parent==model
      wall=Generators.host_wall_for(model,object)
      validate(wall)
      key="#{kind}_spec_json"
      spec=JSON.parse(object.get_attribute(Generators::DICTIONARY,key,'{}'))
      index=spec['segment_index'].to_i
      path=SegmentWalls.path(wall,:outer)
      raise 'The host wall segment is no longer available.' unless index.between?(0,path.length-2)
      updated=spec.merge('offset_mm'=>Float(offset_mm))
      Generators.validate_opening!(wall,updated,path[index].distance(path[index+1]).to_mm)
      name=object.name
      door_open=object.get_attribute(Generators::DICTIONARY,'interaction_open',false)
      window_open=object.get_attribute(Generators::DICTIONARY,'is_open',false)
      original_layer=object.layer
      replacement_layer=original_layer.name.to_s=='Layer0' ? wall.layer : original_layer
      open_sashes=object.entities.grep(Sketchup::Group).select{|g|g.get_attribute(Generators::DICTIONARY,'is_open',false)}.map{|g|[g.get_attribute(Generators::DICTIONARY,'sash_index'),g.get_attribute(Generators::DICTIONARY,'band')]}
      label=OpeningPlanLabels.owned_label(object)
      label_local=label ? label.transformation : OpeningPlanLabels.stored_transform(spec)
      label_world=object.transformation*label_local if label_local
      if !label_world && (legacy_label=OpeningPlanLabels.top_level_candidate(model,object,spec))
        label_world=legacy_label.transformation
      end
      label_origin=OpeningPlanLabels.frame_centre(object,OpeningPlanLabels.frame(object),spec) if label_world
      transaction("SBG move #{kind}") do |m|
        openings=Generators.wall_openings(wall)
        raise 'The opening schedule no longer contains this assembly.' unless openings.any?{|item|item['id']==spec['id']}
        wall.set_attribute(Generators::DICTIONARY,'openings_json',openings.reject{|item|item['id']==spec['id']}.to_json)
        m.entities.erase_entities(object)
        Generators.rebuild_wall(m,wall)
        generator=kind=='window' ? :insert_window : :insert_door
        replacement=Generators.public_send(generator,m,wall,updated['width_mm'],updated['height_mm'],updated['sill_mm'],segment_index:index,offset_mm:updated['offset_mm'],options:updated)
        replacement.name=name
        replacement.layer=replacement_layer if replacement_layer&.valid?
        if label_world && (moved_label=OpeningPlanLabels.owned_label(replacement))
          moved_spec=JSON.parse(replacement.get_attribute(Generators::DICTIONARY,key,'{}'))
          moved_origin=OpeningPlanLabels.frame_centre(replacement,OpeningPlanLabels.frame(replacement),moved_spec)
          moved_label.transformation=replacement.transformation.inverse*Geom::Transformation.translation(moved_origin-label_origin)*label_world
          moved_spec['plan_label_transform']=moved_label.transformation.to_a
          OpeningPlanLabels.persist_spec(replacement,moved_spec,m)
        end
        if kind=='door' && door_open
          InteractionUpgrade.toggle(m,replacement)
        elsif kind=='window'
          if window_open
            WindowSashes.toggle(replacement)
          else
            replacement.entities.grep(Sketchup::Group).each do |sash|
              next unless sash.get_attribute(Generators::DICTIONARY,'operation')=='awning'
              next unless open_sashes.include?([sash.get_attribute(Generators::DICTIONARY,'sash_index'),sash.get_attribute(Generators::DICTIONARY,'band')])
              WindowSashes.toggle(replacement,sash)
            end
          end
        end
        m.selection.clear;m.selection.add(replacement)
      end
    end
    def set_end(m,wall,side,point, repair_host_links: true)
      old=SegmentWalls.path(wall,:outer)
      points=Generators.wall_points(wall)
      previous=Generators.wall_points(wall)
      index=side==0 ? 0 : points.length-1
      neighbour=side==0 ? 1 : points.length-2
      points[index]=point
      raise 'Wall must be longer than 100 mm.' if points[index].distance(points[neighbour])<100.mm
      raise 'An end cannot pass the other end.' if (points[index]-points[neighbour]).dot(previous[index]-previous[neighbour])<=0
      local=points.map{|p|p.transform(wall.transformation.inverse)}
      wall.set_attribute(Generators::DICTIONARY,'centreline_mm',local.map{|p|p.to_a.map(&:to_mm)}.to_json)
      payload=JSON.parse(wall.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}'))
      payload.delete(side==0 ? 'start' : 'end')
      wall.set_attribute(Generators::DICTIONARY,'junction_role_overrides_json',payload.to_json)
      if Generators.wall_openings(wall).empty?
        Generators.rebuild_wall(m,wall)
      else
        WallJunctions.rebuild_with_openings(m,wall,old.each_cons(2).map{|a,b|a.distance(b).to_mm},old,preserve_unchanged: true,repair_host_links:repair_host_links)
      end
    end
    def resize(wall,side,point)
      validate(wall,true)
      transaction('SBG trim or extend wall') do |m|
        detach_end(m,wall,side)
        set_end(m,wall,side,point)
      end
    end
    def released_runs(count,segment,closed)
      raise ArgumentError,'Choose a wall segment.' unless segment.between?(0,count-1)
      if closed
        [[segment],(1...count).map { |step| (segment+step)%count }]
      else
        [[segment],(0...segment).to_a,((segment+1)...count).to_a].reject(&:empty?)
      end
    end

    def release_and_resize(wall,segment,side,length_mm)
      validate(wall)
      d=Generators::DICTIONARY
      raise 'Use the dedicated edit for roof or footing infill.' if wall.get_attribute(d,'roof_infill_json') || wall.get_attribute(d,'footing_infill_json')
      raise 'Resolve the shared cavity pocket before releasing this wall.' unless JSON.parse(wall.get_attribute(d,'cavity_pocket_continuations_json','[]')).empty?
      points=Generators.wall_points(wall)
      raise 'Choose a joined wall run.' if points.length<3
      closed=points.first.distance(points.last).to_mm<0.01
      runs=released_runs(points.size-1,segment,closed)
      outer=SegmentWalls.path(wall,:outer)
      caps=WallJunctions::ROLES.to_h { |role| [role,SegmentWalls.path(wall,role)] }
      parameters=(0...points.size-1).map { |i| SegmentWalls.parameters(wall,i) }
      schedule=Generators.wall_openings(wall)
      model=Sketchup.active_model
      visibility=model.pages.map { |page| [page,page.get_drawingelement_visibility(wall)] }
      attributes=wall.attribute_dictionaries.map { |dictionary| [dictionary.name,dictionary.to_a] }

      transaction('SBG release and trim or extend wall') do |m|
        unless schedule.all? { |spec| spec['segment_index'].to_i.between?(0,points.length-2) }
          raise 'Wall opening segment changed. Select the wall again.'
        end
        # Host lookup can repair saved links; keep those writes undoable and local.
        objects=m.entities.grep(Sketchup::Group).filter_map do |object|
          kind=object.get_attribute(d,'kind')
          next unless %w[door window].include?(kind)
          spec=JSON.parse(object.get_attribute(d,"#{kind}_spec_json",'{}')) rescue next
          next unless schedule.any? { |entry| entry['id']==spec['id'] }
          next unless Generators.host_wall_for(m,object,repair:false)==wall
          [spec.fetch('id'),object]
        end.to_h
        raise 'Wall openings changed. Select the wall again.' unless objects.keys.sort==schedule.map { |spec| spec['id'] }.sort
        parts=runs.each_index.map { |i| i==1 ? wall : wall.copy }
        parts.each_with_index do |part,i|
          unless part==wall
            part.make_unique
            attributes.each do |name,pairs|
              pairs.each { |key,value| part.set_attribute(name,key,value) }
            end
            part.name=wall.name
            part.layer=wall.layer
            part.hidden=wall.hidden?
          end
          indices=runs[i]
          ends=[indices.first,indices.last+1]
          run=[points[indices.first]]+indices.map { |index| points[index+1] }
          inverse=part.transformation.inverse
          part.set_attribute(d,'centreline_mm',run.map { |point| point.transform(inverse).to_a.map(&:to_mm) }.to_json)
          part.set_attribute(d,'segment_parameters_json',indices.each_with_index.to_h { |index,n| [n.to_s,parameters[index]] }.to_json)
          unless part==wall
            base=Generators.wall_parameters(part).merge('stable_sbg_id'=>"wall-#{part.persistent_id}",'revision'=>0)
            part.set_attribute(d,'wall_parameters_json',base.to_json)
            visibility.each { |page,visible| page.set_drawingelement_visibility(part,visible) }
          end
          # Keep the neighboring faces at their original cut lines when a joined run is released.
          overrides=%w[start end].zip(ends).to_h.transform_values do |vertex|
            caps.to_h { |role,path| [role.to_s,path[vertex].to_a.first(2).map(&:to_mm)] }
          end
          part.set_attribute(d,'junction_role_overrides_json',overrides.to_json)
          part.set_attribute(d,'junction_geometry_version',2)
          mapped=schedule.filter_map do |spec|
            index=indices.index(spec['segment_index'].to_i)
            next unless index
            updated=spec.merge('segment_index'=>index)
            object=objects.fetch(spec['id'])
            Generators.link_opening_to_wall(object,part)
            object.set_attribute(d,'host_segment_index',index)
            object.set_attribute(d,"#{spec['kind']}_spec_json",updated.to_json)
            updated
          end
          part.set_attribute(d,'openings_json',mapped.to_json)
        end
        picked=parts.first
        fixed=side.zero? ? 1 : 0
        axis=(outer[segment+side]-outer[segment+fixed]).normalize
        end_on_face=outer[segment+fixed].offset(axis,length_mm.mm)
        target=end_on_face.project_to_line([points[segment+fixed],axis])
        set_end(m,picked,side,target,repair_host_links:false)
        resized=SegmentWalls.path(picked,:outer)
        raise 'The released run did not reach the requested length.' if (resized.first.distance(resized.last).to_mm-length_mm).abs>0.1
        parts.drop(1).zip(runs.drop(1)).each do |part,indices|
          vertices=[indices.first]+indices.map { |index| index+1 }
          caps.each do |role,path|
            expected=vertices.map { |index| path[index] }
            actual=SegmentWalls.path(part,role)
            unless actual.size==expected.size && actual.zip(expected).all? { |a,b| a.distance(b).to_mm<0.1 }
              raise 'This edit would move an adjoining wall. No changes were made.'
            end
          end
          Generators.rebuild_wall(m,part)
        end
        m.selection.clear
        m.selection.add(picked)
      end
    end

    # Release only the other ends sharing the edited endpoint. A remote wall,
    # or the unchanged end of this wall, must not be regenerated by this edit.
    def detach_end(model,wall,side,except=[])
      points=Generators.wall_points(wall)
      point=side==0 ? points.first : points.last
      WallJunctions.wall_groups(model).each do |other|
        next if other==wall || except.include?(other) || !WallJunctions.compatible_scope?(wall,other)
        path=Generators.wall_points(other)
        next if path.first.distance(path.last).to_mm<0.01
        payload=JSON.parse(other.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}'))
        changed=false
        [['start',path.first],['end',path.last]].each do |name,p|
          if p.distance(point)<1.mm && payload.key?(name)
            payload.delete(name);changed=true
          end
        end
        WallJunctions.apply_junction(model,other,payload,true) if changed
      end
    end
    # A connected perimeter corner is not a free wall end. Never silently
    # redirect a click there to a different, distant end of the assembly.
    def mitre_end(points,point)
      raise 'A closed perimeter has no free end. Choose an open wall end.' if points.first.distance(points.last).to_mm<0.01
      index=(0...points.length-1).min_by{|i|WallJunctions.point_segment_distance_mm(point,points[i],points[i+1])}
      side=WallJunctions.xy_distance_mm(point,points[index])<WallJunctions.xy_distance_mm(point,points[index+1]) ? 0 : 1
      vertex=index+side
      raise 'This corner already joins two wall segments. Click a free end.' unless vertex==0 || vertex==points.length-1
      vertex==0 ? 0 : 1
    end
    def mitre_plan(pa,side_a,pb,side_b)
      raise 'Choose start or end.' unless [0,1].include?(side_a) && [0,1].include?(side_b)
      [pa,pb].each do |path|
        raise 'A closed perimeter has no free end to mitre.' if path.first.distance(path.last).to_mm<0.01
      end
      a=side_a==0 ? pa.first : pa.last;b=side_b==0 ? pb.first : pb.last
      da=side_a==0 ? pa[1]-pa[0] : pa[-2]-pa[-1]
      db=side_b==0 ? pb[1]-pb[0] : pb[-2]-pb[-1]
      raise 'Mitre currently supports right-angle wall corners.' if da.normalize.dot(db.normalize).abs>0.01
      joint=WallJunctions.intersection_xy(a,da,b,db,a.z)
      raise 'These walls do not intersect in that direction.' unless joint
      raise 'Mitre exceeds allowed reach.' if [a,b].any?{|p|WallJunctions.xy_distance_mm(p,joint)>WallJunctions::MAX_MITRE_MM}
      joint
    end
    def join(a,side_a,b,side_b,mode,host_segment: nil)
      validate(a,mode!=:mitre);validate(b)
      raise 'Choose two different walls.' if a==b
      raise 'Walls must be on the same level and unit.' unless WallJunctions.compatible_scope?(a,b)
      pa=Generators.wall_points(a);pb=Generators.wall_points(b)
      if mode==:mitre
        joint=mitre_plan(pa,side_a,pb,side_b)
      else
        endpoint_a=side_a==0 ? pa.first : pa.last
        direction_a=side_a==0 ? pa[1]-pa[0] : pa[-2]-pa[-1]
        host_segments = if host_segment.nil?
                          pb.each_cons(2).to_a
                        else
                          raise 'The selected receiving wall segment is no longer available.' unless host_segment.between?(0,pb.length-2)
                          [pb[host_segment,2]]
                        end
        candidates=host_segments.filter_map do |c,d|
        p=WallJunctions.intersection_xy(endpoint_a,direction_a,c,d-c,endpoint_a.z)
        next unless p
        t=WallJunctions.segment_parameter(p,c,d)
        next if mode==:butt && !t.between?(0,1)
        p
      end
        joint=candidates.min_by{|p|p.distance(endpoint_a)}
      end
      raise 'These walls do not intersect in that direction.' unless joint
      transaction(mode==:mitre ? 'SBG mitre two walls' : 'SBG butt wall junction') do |m|
        detach_end(m,a,side_a,[b])
        detach_end(m,b,side_b,[a]) if mode==:mitre
        set_end(m,a,side_a,joint)
        set_end(m,b,side_b,Geom::Point3d.new(joint.x,joint.y,pb[0].z)) if mode==:mitre
        end_a=side_a==0 ? 'start' : 'end'
        payload_a=JSON.parse(a.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}'))
        if mode==:butt
          trial=Hash.new{|h,k|h[k]={}}
          role=WallJunctions.classification(b)=='external' ? :inner : nil
          WallJunctions.butt_into(trial,a,end_a,b,role)
          stop=trial[a][end_a]
          raise 'Cannot fit all wall layers against that face. Choose a different junction.' unless stop && WallJunctions::ROLES.all?{|r|stop.key?(r.to_s)}
          payload_a[end_a]=stop
        else
          end_b=side_b==0 ? 'start' : 'end'
          payload_b=JSON.parse(b.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}'))
          payload_a[end_a],payload_b[end_b]=WallJunctions.mitre_layers(a,end_a,b,end_b)
          WallJunctions.apply_junction(m,b,payload_b,true,preserve_unchanged: true)
        end
        WallJunctions.apply_junction(m,a,payload_a,true,preserve_unchanged: true)
      end
    end
    class ShellDimensionTool
      SNAP_PIXELS=18.0
      def initialize(wall,segment,trim_extend:false,moving_end:nil)
        @wall,@segment,@trim_extend,@moving_end=wall,segment,trim_extend,moving_end
      end
      def activate
        WallEditTools.validate(@wall)
        @hover_end=@moving_vertex=@preview_length=@preview_point=nil
        @moving_vertex=@segment+@moving_end unless @moving_end.nil?
        @input=Sketchup::InputPoint.new if @trim_extend
        Sketchup.status_text= @trim_extend ? 'Click the new end position or type the finished run length and press Enter. Esc cancels.' : 'SBG Pencil: click the end of the cyan wall segment that should move, then type the exact segment length and press Enter. Esc exits.'
        Sketchup.vcb_label="Exact wall length (#{MeasurementUnits.length_unit_label})"
      rescue StandardError=>e
        UI.messagebox(e.message);Sketchup.active_model.select_tool(nil)
      end
      def enableVCB?;true;end
      def onMouseMove(_flags,x,y,view)
        path=SegmentWalls.path(@wall,:outer)
        ends=[path[@segment],path[@segment+1]]
        found=ends.each_with_index.min_by{|p,_i|s=view.screen_coords(p);Math.hypot(s.x-x,s.y-y)}
        if @trim_extend && @moving_vertex
          @input.pick(view,x,y)
          @preview_length=@preview_point=nil
          unless @input.valid?
            view.invalidate
            return
          end
          fixed=path[@moving_vertex==@segment ? @segment+1 : @segment]
          direction=(path[@moving_vertex]-fixed).normalize
          @preview_length=(@input.position-fixed).dot(direction).to_mm
          @preview_point=fixed.offset(direction,@preview_length.mm)
        end
        @hover_end=found && (s=view.screen_coords(found[0]);Math.hypot(s.x-x,s.y-y)<=SNAP_PIXELS) ? found[1] : nil
        view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        return finish_resize(@preview_length,view) if @trim_extend && @moving_vertex && @preview_length
        return unless @hover_end
        @moving_vertex=@segment+@hover_end
        Sketchup.status_text= @trim_extend ? 'Click the new end position or type the finished run length and press Enter.' : 'Moving end selected. Type the exact finished segment length and press Enter.'
        view.invalidate
      end
      def onUserText(text,view)
        raise 'Click the end of the cyan segment that should move first.' unless @moving_vertex
        finish_resize(parse_length_expression(text),view)
      rescue StandardError=>e
        UI.messagebox(e.message)
      end

      def finish_resize(target,view)
        raise 'Enter a wall length of at least 100 mm.' unless target.finite? && target>=100.0
        resize_segment(target)
        Sketchup.status_text="Wall segment set to #{MeasurementUnits.format_length_mm(target)}."
        Sketchup.active_model.select_tool(nil);view.invalidate
      rescue StandardError=>e
        UI.messagebox(e.message)
      end

      def parse_length_expression(text)
        terms=text.to_s.split('+').map(&:strip)
        raise ArgumentError,'Enter lengths separated only by plus signs.' if terms.empty? || terms.any?(&:empty?)
        terms.sum do |term|
          MeasurementUnits.parse_length_mm(term)
        end
      end
      def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end
      def draw(view)
        path=SegmentWalls.path(@wall,:outer)
        line=path[@segment,2]
        ToolPalette::Picker.new('').draw_wall_segment_faces(view,@wall,@segment)
        view.draw_points(line,10,1,'#00a8c6')
        view.draw_points([line[@hover_end]],14,1,'#ffffff') if @hover_end
        view.draw_points([path[@moving_vertex]],14,4,'#00a8c6') if @moving_vertex
        if @preview_point
          fixed=path[@moving_vertex==@segment ? @segment+1 : @segment]
          view.drawing_color='#f47c20'
          view.line_width=3
          view.draw(GL_LINES,[fixed,@preview_point])
          view.draw_points([@preview_point],14,1,'#f47c20')
        end
        view.draw_text(view.screen_coords(line.first),"#{MeasurementUnits.format_length_mm(line.first.distance(line.last).to_mm)}",color:'#007f98')
      end
      def onSetCursor
        @cursor ||= UI.create_cursor(File.join(__dir__,'icons','pencil_cursor.svg'),3,21)
        UI.set_cursor(@cursor)
      end
      private
      def resize_segment(target_mm)
        model=Sketchup.active_model
        old_outer=SegmentWalls.path(@wall,:outer)
        old_lengths=old_outer.each_cons(2).map{|a,b|a.distance(b).to_mm}
        moving_outer=old_outer[@moving_vertex]
        fixed_index=@moving_vertex==@segment ? @segment+1 : @segment
        fixed_outer=old_outer[fixed_index]
        axis=moving_outer-fixed_outer
        old_length=axis.length.to_mm
        raise 'The selected wall segment has no length.' if old_length<0.01
        axis.normalize!
        delta=target_mm-old_length
        points=Generators.wall_points(@wall)
        moving_centre=points[@moving_vertex]
        fixed_centre=points[fixed_index]
        centre_axis=moving_centre-fixed_centre
        centre_length=centre_axis.length.to_mm
        raise 'The selected wall centreline has no length.' if centre_length<0.01
        centre_axis.normalize!
        if @trim_extend
          return WallEditTools.release_and_resize(@wall,@segment,@moving_vertex==@segment ? 0 : 1,target_mm)
        end
        threshold=centre_length-1.0
        moved=points.map do |point|
          projection=(point-fixed_centre).dot(centre_axis).to_mm
          projection>=threshold ? point.offset(axis,delta.mm) : point
        end
        moved.each_cons(2) do |a,b|
          raise 'This adjustment would create a wall shorter than 100 mm.' if a.distance(b).to_mm<100.0
          raise 'This adjustment would take the shell out of square.' unless (a.x-b.x).abs<=1.mm || (a.y-b.y).abs<=1.mm
        end
        wall_layer=@wall.layer
        level_id=@wall.get_attribute(Generators::DICTIONARY,'external_envelope_level_id')
        source=@wall.get_attribute(Generators::DICTIONARY,'source')
        name=@wall.name
        WallEditTools.transaction('SBG exact shell dimension') do |m|
          local=moved.map{|p|p.transform(@wall.transformation.inverse)}
          @wall.set_attribute(Generators::DICTIONARY,'centreline_mm',local.map{|p|p.to_a.map(&:to_mm)}.to_json)
          WallJunctions.rebuild_with_openings(m,@wall,old_lengths,old_outer,preserve_unchanged:true)
          @wall.layer=wall_layer;@wall.name=name
          @wall.set_attribute(Generators::DICTIONARY,'external_envelope_level_id',level_id)
          @wall.set_attribute(Generators::DICTIONARY,'source',source)
          m.entities.grep(Sketchup::Group).each do |g|
            next unless %w[door window].include?(g.get_attribute(Generators::DICTIONARY,'kind'))
            g.layer=wall_layer if Generators.host_wall_for(m,g)==@wall
          end
          m.selection.clear
        end
      end

    end

    class NativePackageMoveObserver < Sketchup::ModelObserver
      def initialize(model, entities, walls, image, level_id)
        @model = model
        @entities = entities
        @walls = walls
        @image = image
        @level_id = level_id
        @image_was_locked = image.respond_to?(:locked?) ? image.locked? : false
        @before = entities.to_h { |entity| [entity.persistent_id, entity.transformation] }
      end

      def onTransactionCommit(model)
        moved = @entities.select do |entity|
          before = @before[entity.persistent_id]
          entity.valid? && before && !same_transform?(before, entity.transformation)
        end
        return if moved.empty?

        model.remove_observer(self)
        UI.start_timer(0, false) { sync_after_move(model, moved) }
      end

      private

      def same_transform?(first, second)
        first.to_a.zip(second.to_a).all? { |a, b| (a - b).abs < 1.0e-9 }
      end

      def sync_after_move(model, moved)
        primary = moved.first
        before = @before.fetch(primary.persistent_id)
        delta = primary.transformation.origin - before.origin
        model.start_operation('Sync SBG native level move', true, false, true)
        if delta.z.abs > 0.01.mm
          correction = Geom::Transformation.translation([0, 0, -delta.z])
          @entities.each { |entity| entity.transform!(correction) if entity.valid? }
          delta = Geom::Vector3d.new(delta.x, delta.y, 0)
        end
        @walls.each do |wall|
          next unless wall.valid?

          wall.set_attribute(Generators::DICTIONARY, 'container_transform_json', wall.transformation.to_a.to_json)
          raw = JSON.parse(wall.get_attribute(Generators::DICTIONARY, 'junction_role_overrides_json', '{}'))
          raw.each_value do |roles|
            roles.each_value do |xy|
              xy[0] = xy[0].to_f + delta.x.to_mm
              xy[1] = xy[1].to_f + delta.y.to_mm
            end
          end
          wall.set_attribute(Generators::DICTIONARY, 'junction_role_overrides_json', raw.to_json)
        end
        @entities.each do |entity|
          next unless entity.valid?
          # Review picking and drawing consume world-space saved outlines.
          key = %w[zone_spec_json slab_footprint_spec_json].find do |candidate|
            entity.get_attribute(Generators::DICTIONARY, candidate)
          end
          next unless key
          raw = entity.get_attribute(Generators::DICTIONARY, key)
          next unless raw
          spec = JSON.parse(raw)
          spec['outline_mm'] = spec.fetch('outline_mm').map do |x, y|
            point = Geom::Point3d.new(x.mm, y.mm, spec['level_rl_mm'].to_f.mm).transform(entity.transformation)
            [point.x.to_mm, point.y.to_mm]
          end
          entity.entities.transform_entities(entity.transformation, entity.entities.to_a)
          entity.transformation = Geom::Transformation.new
          entity.set_attribute(Generators::DICTIONARY, key, spec.to_json)
        end
        update_trace_registration(model, delta.x.to_mm, delta.y.to_mm) if @image
        @image.locked = @image_was_locked if @image&.valid? && @image.respond_to?(:locked=)
        model.commit_operation
      rescue StandardError => e
        model.abort_operation if model
        UI.messagebox("SBG level move metadata: #{e.message}")
      end

      def update_trace_registration(model, dx_mm, dy_mm)
        dictionary = Generators::DICTIONARY
        %w[job_info_json trace_setup_json].each do |key|
          raw = model.get_attribute(dictionary, key, '')
          next if raw.to_s.empty?

          data = JSON.parse(raw)
          Array(data['levels']).each do |level|
            next unless level['id'].to_s == @level_id.to_s

            level['origin_x_mm'] = level.fetch('origin_x_mm', 0).to_f + dx_mm
            level['origin_y_mm'] = level.fetch('origin_y_mm', 0).to_f + dy_mm
          end
          Array(data.dig('drawing_packets', 'architectural', 'levels')).each do |level|
            next unless level['id'].to_s == @level_id.to_s

            level['origin_x_mm'] = level.fetch('origin_x_mm', 0).to_f + dx_mm
            level['origin_y_mm'] = level.fetch('origin_y_mm', 0).to_f + dy_mm
          end
          model.set_attribute(dictionary, key, data.to_json)
        end
      end
    end

    def native_move_package(wall, plan_only: false)
      validate(wall)
      model = Sketchup.active_model
      level_id = wall.get_attribute(Generators::DICTIONARY, 'external_envelope_level_id').to_s
      raise 'This wall is not assigned to a building level.' if level_id.empty?

      tag_name = TraceSetup.model_level_tag_name(level_id)
      model_entities = model.entities.select do |entity|
        next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)

        assigned_level = entity.get_attribute(Generators::DICTIONARY, 'level_id').to_s
        embedded_levels = %w[zone_spec_json slab_spec_json slab_footprint_spec_json timber_floor_spec].filter_map do |key|
          raw = entity.get_attribute(Generators::DICTIONARY, key)
          next unless raw
          JSON.parse(raw).fetch('level_id', '').to_s
        end
        entity.layer.name.to_s == tag_name || assigned_level == level_id ||
          entity.get_attribute(Generators::DICTIONARY, 'external_envelope_level_id').to_s == level_id ||
          embedded_levels.include?(level_id)
      end
      image = TraceSetup.trace_underlay(model, level_id)
      raise 'The trace plan for this level is missing.' unless image&.valid?
      entities = plan_only ? [image] : model_entities + [image]
      raise 'No model assemblies were found for this level.' if !plan_only && model_entities.empty?

      walls = plan_only ? [] : model_entities.grep(Sketchup::Group).select { |entity| entity.get_attribute(Generators::DICTIONARY, 'kind') == 'wall' }
      image.locked = false if image.respond_to?(:locked=)
      model.selection.clear
      entities.each { |entity| model.selection.add(entity) }
      observer = NativePackageMoveObserver.new(model, entities, walls, image, level_id)
      model.add_observer(observer)
      @native_package_move_observer = observer
      Sketchup.status_text = if plan_only
                               'Only this trace plan is selected. Press M or click SketchUp Move and place it over its walls; the other level will not move.'
                             else
                               'This level and its trace plan are selected together. Press M or click SketchUp Move and align them to the other storey; height remains locked.'
                             end
      true
    rescue StandardError => e
      UI.messagebox(e.message)
      false
    end

    def start_native_trace_plan_move(wall)
      native_move_package(wall, plan_only: true)
    end

    def start_native_level_move(wall)
      native_move_package(wall, plan_only: false)
    end

    class Tool
      def initialize(mode,preset=nil,anchor=nil)
        @mode=mode;@input=Sketchup::InputPoint.new;@free=false
        @preset,@preset_anchor=preset,anchor
        @hover_wall=@hover_side=@wall_overlay_key=@wall_overlay_data=nil
      end
      def activate
        Sketchup.status_text= case @mode
        when :move then 'Move: click a wall, door or window. Walls move as one assembly; openings slide along their current wall segment. Esc exits.'
        when :resize then 'Trim / Extend: click a wall run near the end you want to change. Esc exits.'
        when :mitre then 'Mitre: click near the joining end of the first wall, then near the joining end of the second wall.'
        else 'Butt junction: click the terminating wall near its free end, then click the exact receiving wall segment.'
        end
        Sketchup.vcb_label=@mode==:resize ? "Total wall length (#{MeasurementUnits.length_unit_label})" : "Move distance (#{MeasurementUnits.length_unit_label})"
        seed_preset if @preset
      end
      def seed_preset
        kind=@preset.get_attribute(Generators::DICTIONARY,'kind')
        if %w[door window].include?(kind)
          host=Generators.host_wall_for(Sketchup.active_model,@preset);WallEditTools.validate(host)
          spec=JSON.parse(@preset.get_attribute(Generators::DICTIONARY,"#{kind}_spec_json",'{}'))
          segment=spec['segment_index'].to_i;path=SegmentWalls.path(host,:outer)
          raise 'The host wall segment is no longer available.' unless segment.between?(0,path.length-2)
          @wall,@opening,@opening_kind,@opening_spec=host,@preset,kind,spec
          @opening_segment,@opening_offset=segment,spec['offset_mm'].to_f
          axis=(path[segment+1]-path[segment]).normalize
          start_grip=path[segment].offset(axis,@opening_offset.mm)
          end_grip=start_grip.offset(axis,spec['width_mm'].to_f.mm)
          picked=@preset_anchor || start_grip
          @opening_anchor_side=picked.distance(start_grip)<=picked.distance(end_grip) ? :start : :end
          @anchor=@opening_anchor_side==:start ? start_grip : end_grip
          Sketchup.active_model.selection.clear;Sketchup.active_model.selection.add(@opening)
          Sketchup.status_text="Move #{kind}: slide it along the cyan host segment, then click; or point and type the distance. Esc exits."
        elsif kind=='wall'
          @wall=@preset;@anchor=Generators.wall_points(@wall).first;Sketchup.active_model.selection.clear;Sketchup.active_model.selection.add(@wall)
        end
        @preset=nil
      end
      def enableVCB?;[:move,:resize].include?(@mode);end
      def pick(view,x,y)
        ph=view.pick_helper;ph.do_pick(x,y)
        kinds=@mode==:move ? %w[wall door window] : %w[wall]
        (ph.path_at(0)||[]).find{|g|g.is_a?(Sketchup::Group)&&kinds.include?(g.get_attribute(Generators::DICTIONARY,'kind'))}
      end
      def onMouseMove(_flags,x,y,view)
        @input.pick(view,x,y)
        unless @wall
          candidate=pick(view,x,y)
          if candidate&.get_attribute(Generators::DICTIONARY,'kind')=='wall' && @input.valid?
            points=Generators.wall_points(candidate)
            @hover_wall=candidate
            @hover_side=@input.position.distance(points.first)<=@input.position.distance(points.last) ? 0 : 1
          else
            @hover_wall=@hover_side=nil
          end
          view.invalidate
          return
        end
        return unless @input.valid?
        raw=@input.position
        if @opening
          a,b=SegmentWalls.path(@wall,:outer)[@opening_segment,2]
          axis=(b-a).normalize
          projected=(raw-a).dot(axis).to_mm
          @target_offset=@opening_anchor_side==:end ? projected-@opening_spec['width_mm'].to_f : projected
          @target=a.offset(axis,@target_offset.mm)
        elsif @wall && [:move,:resize].include?(@mode)
          p=Generators.wall_points(@wall)
          if @mode==:resize
            moving_index=@side.zero? ? 0 : p.length-1
            fixed_index=@side.zero? ? 1 : p.length-2
            base=p[fixed_index]
            axis=(p[moving_index]-base).normalize
            delta=Geom::Vector3d.new(raw.x-base.x,raw.y-base.y,0)
            @target=base.offset(axis,delta.dot(axis))
          else
            axis=(p[1]-p[0]).normalize
            base=@anchor
            delta=Geom::Vector3d.new(raw.x-base.x,raw.y-base.y,0)
            if @free
            @target=base+delta
            else
              normal=Geom::Vector3d.new(-axis.y,axis.x,0)
              chosen=delta.dot(axis).abs>=delta.dot(normal).abs ? axis : normal
              @target=base.offset(chosen,delta.dot(chosen))
            end
          end
        end
        view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        if !@wall
          candidate=pick(view,x,y)
          kind=candidate&.get_attribute(Generators::DICTIONARY,'kind')
          if @mode==:move && %w[door window].include?(kind)
            return unless @input.valid?
            host=Generators.host_wall_for(Sketchup.active_model,candidate)
            WallEditTools.validate(host)
            spec=JSON.parse(candidate.get_attribute(Generators::DICTIONARY,"#{kind}_spec_json",'{}'))
            segment=spec['segment_index'].to_i
            path=SegmentWalls.path(host,:outer)
            raise 'The host wall segment is no longer available.' unless segment.between?(0,path.length-2)
            @wall,@opening,@opening_kind,@opening_spec=host,candidate,kind,spec
            @opening_segment,@opening_offset=segment,spec['offset_mm'].to_f
            axis=(path[segment+1]-path[segment]).normalize
            start_grip=path[segment].offset(axis,@opening_offset.mm)
            end_grip=start_grip.offset(axis,spec['width_mm'].to_f.mm)
            @opening_anchor_side=@input.position.distance(start_grip)<=@input.position.distance(end_grip) ? :start : :end
            @anchor=@opening_anchor_side==:start ? start_grip : end_grip
            @target=@target_offset=nil
            Sketchup.active_model.selection.clear;Sketchup.active_model.selection.add(@opening)
            Sketchup.status_text="Move #{kind}: slide along its current wall segment, then click; or point in a direction and type the distance. Blue fits; red is invalid. Esc exits."
            return
          end
          WallEditTools.validate(candidate,@mode==:butt)
          return unless @input.valid?
          p=Generators.wall_points(candidate)
          if @mode==:resize
            segment=ToolPalette::WallPicker.segment_at(candidate,@input.position)
            return unless segment
            closed=p.first.distance(p.last).to_mm<0.01
            first=p[segment].distance(@input.position)<=p[segment+1].distance(@input.position)
            vertex=segment+(first ? 0 : 1)
            if closed || (vertex!=0 && vertex!=p.length-1)
              model=Sketchup.active_model
              model.selection.clear;model.selection.add(candidate)
              model.select_tool(ShellDimensionTool.new(candidate,segment,trim_extend:true,moving_end:first ? 0 : 1))
              return
            end
          end
          @side=[:resize,:mitre,:butt].include?(@mode) ? WallEditTools.mitre_end(p,@input.position) : (@input.position.distance(p.first)<@input.position.distance(p.last) ? 0 : 1)
          @wall=candidate
          @anchor=@input.position.clone;@target=nil
          Sketchup.active_model.selection.clear;Sketchup.active_model.selection.add(@wall)
          Sketchup.status_text=case @mode
          when :move then 'Move wall: move the cursor along or across the wall, then click or type the distance. U toggles free movement.'
          when :resize then 'Trim/extend: move the selected free end, then click or type the total terminal-segment length.'
          when :mitre then 'Mitre: first free end selected. Now click the joining free end of the second wall.'
          else 'Butt junction: terminating free end selected. Now click the exact receiving wall segment.'
          end
        elsif [:mitre,:butt].include?(@mode)
          other=pick(view,x,y);WallEditTools.validate(other)
          p=Generators.wall_points(other);side=@mode==:mitre ? WallEditTools.mitre_end(p,@input.position) : (@input.position.distance(p.first)<@input.position.distance(p.last) ? 0 : 1)
          host_segment=@mode==:butt ? ToolPalette::WallPicker.segment_at(other,@input.position) : nil
          WallEditTools.join(@wall,@side,other,side,@mode,host_segment:host_segment);reset(view)
        elsif @target
          apply(view)
        end
      rescue StandardError=>e
        UI.messagebox(e.message)
      end
      def onUserText(text,view)
        return unless @wall && enableVCB?
        length=MeasurementUnits.parse_length_mm(text).mm
        raise 'Enter a positive distance.' unless length.to_f.finite? && length>0
        if @opening
          raise 'Move the cursor left or right to choose a direction first.' unless @target_offset && (@target_offset-@opening_offset).abs>0.01
          sign=@target_offset>@opening_offset ? 1 : -1
          @target_offset=@opening_offset+sign*length.to_mm
          a,b=SegmentWalls.path(@wall,:outer)[@opening_segment,2]
          @target=a.offset((b-a).normalize,@target_offset.mm)
          return apply(view)
        end
        return unless @target
        p=Generators.wall_points(@wall)
        if @mode==:move
          base=@anchor
          direction=@target-base
        else
          moving_index=@side.zero? ? 0 : p.length-1
          fixed_index=@side.zero? ? 1 : p.length-2
          base=p[fixed_index]
          direction=p[moving_index]-base
        end
        raise 'Move the cursor to choose a direction first.' if direction.length<0.01.mm
        @target=base.offset(direction,length);apply(view)
      rescue StandardError=>e
        UI.messagebox(e.message)
      end
      def apply(view)
        if @opening
          WallEditTools.move_opening(@opening,@target_offset)
        elsif @mode==:move
          WallEditTools.move(@wall,@target-@anchor)
        else
          WallEditTools.resize(@wall,@side,@target)
        end
        reset(view)
      end
      def reset(view);@wall=@opening=@opening_kind=@opening_spec=@opening_segment=@opening_offset=@opening_anchor_side=@target_offset=@target=@hover_wall=@hover_side=@wall_overlay_key=@wall_overlay_data=nil;activate;view.invalidate;end
      def onCancel(_reason,view);reset(view);Sketchup.active_model.select_tool(nil);end
      def onKeyDown(key,_repeat,_flags,view);@free=!@free if key==85;view.invalidate;end
      def draw(view)
        # Native inference remains useful while choosing an object. Once a
        # wall or opening is locked, drawing that raw point over other nearby
        # geometry makes it look as though the tool changed targets.
        @input.draw(view) if @input.valid? && !@wall
        unless @wall
          draw_wall_grips(view,@hover_wall,@hover_side,false) if @hover_wall
          return
        end
        if @opening
          path=SegmentWalls.path(@wall,:outer);host_start=path[@opening_segment];host_finish=path[@opening_segment+1];direction=(host_finish-host_start).normalize
          current=host_start.offset(direction,@opening_offset.mm)
          preview_start=@target || current
          finish=preview_start.offset(direction,@opening_spec['width_mm'].to_f.mm)
          bottom=@opening_spec['sill_mm'].to_f.mm;height=@opening_spec['height_mm'].to_f.mm
          grip_z=Generators.wall_points(@wall).first.z+@wall.get_attribute(Generators::DICTIONARY,'height_mm',2700).to_f.mm+10.mm
          host_line=[Geom::Point3d.new(host_start.x,host_start.y,grip_z),Geom::Point3d.new(host_finish.x,host_finish.y,grip_z)]
          left_grip=Geom::Point3d.new(preview_start.x,preview_start.y,grip_z)
          right_grip=Geom::Point3d.new(finish.x,finish.y,grip_z)
          view.drawing_color='#00a8c6';view.line_width=4;view.draw(GL_LINES,host_line)
          first_colour=@opening_anchor_side==:start ? '#f47c20' : '#00dcff'
          second_colour=@opening_anchor_side==:end ? '#f47c20' : '#00dcff'
          view.draw_points([left_grip],14,1,first_colour)
          view.draw_points([right_grip],14,1,second_colour)
          return unless @target

          # Move the complete window/door preview with the cursor, matching
          # the clear NatHERS jamb-grip interaction before rebuilding once.
          delta=@target-current
          preview_faces,preview_edges=ToolPalette::Picker.allocate.geometry(@opening,@opening.transformation)
          view.drawing_color=Sketchup::Color.new(0,190,220,55)
          preview_faces.each{|points|view.draw(GL_POLYGON,points.map{|point|point+delta}) if points.length>=3}
          view.drawing_color='#00a8c6';view.line_width=2
          preview_edges.each{|points|view.draw(GL_LINES,points.map{|point|point+delta})}

          outline=[@target.offset(Z_AXIS,bottom),finish.offset(Z_AXIS,bottom),finish.offset(Z_AXIS,bottom+height),@target.offset(Z_AXIS,bottom+height)]
          valid=true
          begin
            Generators.validate_opening!(@wall,@opening_spec.merge('offset_mm'=>@target_offset),path[@opening_segment].distance(path[@opening_segment+1]).to_mm)
          rescue StandardError
            valid=false
          end
          view.drawing_color=valid ? 'blue' : 'red';view.line_width=3;view.draw(GL_LINE_LOOP,outline)
          return
        end
        draw_wall_grips(view,@wall,@side,true)
        return unless @target
        view.draw_points([@target],14,1,'#f47c20') if [:move,:resize].include?(@mode)
        points=Generators.wall_points(@wall)
        if @mode==:move
          points=points.map{|p|p+(@target-@anchor)}
        elsif @mode==:resize
          points[@side]=@target
        else
          return
        end
        height=@wall.get_attribute(Generators::DICTIONARY,'height_mm',2700).to_f.mm
        view.drawing_color='blue';view.line_width=3
        view.draw(GL_LINE_STRIP,points);view.draw(GL_LINE_STRIP,points.map{|p|p.offset(Z_AXIS,height)})
        points.each{|p|view.draw(GL_LINES,[p,p.offset(Z_AXIS,height)])}
      end
      def draw_wall_grips(view,wall,side,selected)
        return unless wall && side
        whole=@mode==:move
        key=[wall.persistent_id,side,whole]
        if @wall_overlay_key!=key
          outer=SegmentWalls.path(wall,:outer)
          inner=SegmentWalls.path(wall,:inner)
          segments=whole ? (0...(outer.length-1)).to_a : [side.zero? ? 0 : outer.length-2]
          quads=segments.filter_map do |segment|
            next unless outer[segment,2]&.length==2 && inner[segment,2]&.length==2
            height=SegmentWalls.parameters(wall,segment)['wall_height_mm'].to_f.mm
            [outer[segment],outer[segment+1],inner[segment+1],inner[segment]].map{|point|point.offset(Z_AXIS,height)}
          end
          first_height=SegmentWalls.parameters(wall,0)['wall_height_mm'].to_f.mm
          last_index=outer.length-2
          last_height=SegmentWalls.parameters(wall,last_index)['wall_height_mm'].to_f.mm
          grips=[outer.first.offset(Z_AXIS,first_height),outer.last.offset(Z_AXIS,last_height)]
          @wall_overlay_key=key
          @wall_overlay_data=[quads,grips]
        end
        quads,grips=@wall_overlay_data
        base=selected ? Sketchup::Color.new(244,124,32) : Sketchup::Color.new(0,168,198)
        view.drawing_color=Sketchup::Color.new(base.red,base.green,base.blue,85)
        quads.each{|points|view.draw(GL_POLYGON,points)}
        view.drawing_color=base;view.line_width=4
        quads.each{|points|view.draw(GL_LINE_LOOP,points)}
        colours=selected ? ['#00dcff','#00dcff'] : ['#00a8c6','#00a8c6']
        colours[side]='#f47c20' if selected
        colours[side]='#ffffff' unless selected
        view.draw_points([grips[0]],14,1,colours[0])
        view.draw_points([grips[1]],14,1,colours[1])
      end
    end
    def face_selection(wall,segment,point)
      validate(wall)
      raise 'The clicked wall segment is no longer available.' unless segment && segment.between?(0,Generators.wall_points(wall).length-2)
      roles=[:outer,:inner]
      role=roles.min_by do |candidate|
        a,b=SegmentWalls.path(wall,candidate)[segment,2]
        WallJunctions.point_segment_distance_mm(point,a,b)
      end
      a,b=SegmentWalls.path(wall,role)[segment,2]
      base=Generators.wall_points(wall).first.z
      height=wall.get_attribute(Generators::DICTIONARY,'height_mm',2700).to_f.mm
      z=[[point.z,base].max,base+height].min
      {
        wall: wall,
        segment: segment,
        role: role,
        face_line: [Geom::Point3d.new(a.x,a.y,z),Geom::Point3d.new(b.x,b.y,z)]
      }
    end

    def pick_face(view,x,y)
      picker=view.pick_helper
      picker.do_pick(x,y)
      path=picker.path_at(0)
      return nil unless path
      wall=path.find{|entity|entity.is_a?(Sketchup::Group)&&entity.get_attribute(Generators::DICTIONARY,'kind')=='wall'}
      return nil unless wall
      input=Sketchup::InputPoint.new
      input.pick(view,x,y)
      return nil unless input.valid?
      segment=ToolPalette::WallPicker.segment_at(wall,input.position)
      face_selection_from_pick(wall,segment,input.position,view,x,y)
    rescue StandardError
      nil
    end

    def face_selection_from_pick(wall,segment,point,view,x,y)
      picker=view.pick_helper
      picker.do_pick(x,y)
      path=picker.path_at(0)
      face=path&.reverse&.find{|entity|entity.is_a?(Sketchup::Face)}
      transform=picker.transformation_at(0) if face
      vertices=face&.outer_loop&.vertices&.map{|vertex|vertex.position.transform(transform)}
      # InputPoint may snap to a rear edge. Use the surface actually clicked
      # to choose the finish face; retain the clicked height for feedback.
      if vertices && vertices.map(&:z).max.to_mm-vertices.map(&:z).min.to_mm>1.0
        centre=Geom::Point3d.new(*(0..2).map{|i|vertices.sum{|p|p.to_a[i]}/vertices.length})
        selection=face_selection(wall,segment,Geom::Point3d.new(centre.x,centre.y,point.z))
        selection.merge(face:face,face_transform:transform)
      else
        face_selection(wall,segment,point)
      end
    end

    def same_face_segment?(first,second)
      first[:wall]==second[:wall] && first[:segment].to_i==second[:segment].to_i
    end

    def project_to_infinite_line_2d(point,a,b)
      vector=b-a
      denominator=vector.x*vector.x+vector.y*vector.y
      raise 'The reference wall face has no length.' if denominator<=1.0e-9
      ratio=((point.x-a.x)*vector.x+(point.y-a.y)*vector.y)/denominator
      Geom::Point3d.new(a.x+ratio*vector.x,a.y+ratio*vector.y,point.z)
    end

    def distance_to_infinite_line_2d(point,a,b)
      point.distance(project_to_infinite_line_2d(point,a,b))
    end

    def endpoint_on_segment?(point,a,b,tolerance=WallJunctions::END_TOLERANCE_MM)
      parameter=WallJunctions.segment_parameter(point,a,b)
      parameter && parameter.between?(-0.001,1.001) && WallJunctions.point_segment_distance_mm(point,a,b)<=tolerance
    end

    def align_wall_segments(model,reference,targets)
      validate(reference[:wall])
      raise 'Choose at least one target wall face.' if targets.empty?
      ref_a,ref_b=reference[:face_line]
      ref_vector=ref_b-ref_a
      raise 'The reference wall face has no length.' if ref_vector.length<1.mm
      unique=targets.uniq{|selection|[selection[:wall].persistent_id,selection[:segment].to_i]}
      unique.each do |selection|
        validate(selection[:wall])
        raise 'The reference wall must remain fixed; choose another wall as the target.' if selection[:wall]==reference[:wall]
        reference_unit=reference[:wall].get_attribute(Generators::DICTIONARY,'unit')
        target_unit=selection[:wall].get_attribute(Generators::DICTIONARY,'unit')
        raise 'Walls must belong to the same unit.' if reference_unit && target_unit && reference_unit.to_s!=target_unit.to_s
      end

      walls=WallJunctions.wall_groups(model)
      original=walls.to_h do |wall|
        outer=SegmentWalls.path(wall,:outer)
        [wall,{
          points: Generators.wall_points(wall),
          outer: outer,
          lengths: outer.each_cons(2).map{|a,b|a.distance(b).to_mm},
          junction: wall.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}')
        }]
      end
      updated={}
      selected_segments=[]
      unique.each do |selection|
        wall=selection[:wall]
        index=selection[:segment].to_i
        target_a,target_b=selection[:face_line]
        target_vector=target_b-target_a
        parallel=ref_vector.cross(target_vector).length/(ref_vector.length*target_vector.length)
        raise 'Every target face must be parallel to the orange reference.' if parallel>Math.sin(3.degrees)
        offset=[distance_to_infinite_line_2d(target_a,ref_a,ref_b),distance_to_infinite_line_2d(target_b,ref_a,ref_b)].max
        raise 'A selected wall face is more than 250 mm from the reference face.' if offset>250.mm
        projected=project_to_infinite_line_2d(target_a,ref_a,ref_b)
        shift=Geom::Vector3d.new(projected.x-target_a.x,projected.y-target_a.y,0)
        points=(updated[wall]||original.fetch(wall)[:points].map(&:clone))
        old_a=original.fetch(wall)[:points][index]
        old_b=original.fetch(wall)[:points][index+1]
        points[index]=old_a.offset(shift)
        points[index+1]=old_b.offset(shift)
        updated[wall]=points
        selected_segments<<{wall:wall,index:index,old_a:old_a,old_b:old_b,new_a:points[index],new_b:points[index+1]}
      end

      # Preserve the NatHERS behaviour at separate SBG wall objects: any
      # perpendicular wall that met the moved run is extended or trimmed to
      # the new run before junction overrides are recalculated.
      selected_segments.each do |moved|
        walls.each do |wall|
          next if wall==moved[:wall] || !WallJunctions.compatible_scope?(wall,moved[:wall])
          points=(updated[wall]||original.fetch(wall)[:points].map(&:clone))
          next if points.first.distance(points.last).to_mm<0.01
          [['start',0,1],['end',points.length-1,points.length-2]].each do |_name,index,neighbour|
            old_point=original.fetch(wall)[:points][index]
            next unless endpoint_on_segment?(old_point,moved[:old_a],moved[:old_b])
            direction=original.fetch(wall)[:points][neighbour]-old_point
            next if direction.length<1.mm
            moved_direction=moved[:new_b]-moved[:new_a]
            next unless direction.normalize.dot(moved_direction.normalize).abs<Math.sin(3.degrees)
            joint=WallJunctions.intersection_xy(old_point,direction,moved[:new_a],moved_direction,old_point.z)
            next unless joint && WallJunctions.xy_distance_mm(old_point,joint)<=300.0
            points[index]=joint
            updated[wall]=points
          end
        end

        [0,1].each do |side|
          old_point=side.zero? ? moved[:old_a] : moved[:old_b]
          moved_points=updated.fetch(moved[:wall])
          index=side.zero? ? moved[:index] : moved[:index]+1
          direction=moved[:new_b]-moved[:new_a]
          walls.each do |host|
            next if host==moved[:wall] || unique.any?{|selection|selection[:wall]==host}
            next unless WallJunctions.compatible_scope?(host,moved[:wall])
            host_points=original.fetch(host)[:points]
            host_points.each_cons(2) do |a,b|
              next unless endpoint_on_segment?(old_point,a,b)
              joint=WallJunctions.intersection_xy(moved_points[index],direction,a,b-a,moved_points[index].z)
              next unless joint && WallJunctions.xy_distance_mm(moved_points[index],joint)<=300.0
              moved_points[index]=joint
              updated[moved[:wall]]=moved_points
              break
            end
          end
        end
      end

      updated.each do |_wall,points|
        points.each_cons(2){|a,b|raise 'Alignment would leave a wall segment shorter than 100 mm.' if a.distance(b)<100.mm}
      end

      model.start_operation('SBG align wall runs',true)
      begin
        model.selection.clear
        updated.each do |wall,points|
          local=points.map{|point|point.transform(wall.transformation.inverse)}
          wall.set_attribute(Generators::DICTIONARY,'centreline_mm',local.map{|point|point.to_a.map(&:to_mm)}.to_json)
          wall.set_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}')
        end
        WallJunctions.resolve(model,rebuild:false)
        rebuild=walls.select do |wall|
          updated.key?(wall) || wall.get_attribute(Generators::DICTIONARY,'junction_role_overrides_json','{}')!=original.fetch(wall)[:junction]
        end
        rebuild.each do |wall|
          saved=original.fetch(wall)
          if Generators.wall_openings(wall).empty?
            Generators.rebuild_wall(model,wall)
          else
            WallJunctions.rebuild_with_openings(model,wall,saved[:lengths],saved[:outer],preserve_unchanged:true)
          end
          wall.set_attribute(Generators::DICTIONARY,'junction_geometry_version',2)
        end
        CeilingTool.refresh_junctions(model) if defined?(CeilingTool)
        unique.map{|selection|selection[:wall]}.uniq.each{|wall|model.selection.add(wall) if wall.valid?}
        model.commit_operation
        rebuild
      rescue StandardError
        model.abort_operation
        raise
      end
    end

    class AlignWallRuns
      def initialize(reference)
        @reference=reference
        @targets=[]
      end
      def activate
        Sketchup.status_text='Align wall runs: ORANGE is the fixed face. Click matching target faces, then press Enter. Esc cancels.'
        Sketchup.active_model.active_view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        selection=WallEditTools.pick_face(view,x,y)
        return UI.beep unless selection
        return UI.beep if selection[:wall]==@reference[:wall]
        existing=@targets.index{|target|WallEditTools.same_face_segment?(target,selection)}
        existing ? @targets.delete_at(existing) : @targets<<selection
        Sketchup.status_text="Align wall runs: #{@targets.length} cyan target run(s). Press Enter to apply."
        view.invalidate
      end
      def onReturn(view);apply(view);end
      def onKeyDown(key,_repeat,_flags,view)
        return false unless key==13
        apply(view);true
      end
      def onCancel(_reason,view)
        view.invalidate
        Sketchup.active_model.select_tool(nil)
      end
      def draw(view)
        draw_segment(view,@reference,Sketchup::Color.new(244,124,32),6)
        @targets.each{|selection|draw_segment(view,selection,Sketchup::Color.new(0,190,220),5)}
      end
      private
      def apply(view)
        if @targets.empty?
          UI.beep
          Sketchup.status_text='Select at least one cyan target wall face.'
          return
        end
        answer=UI.messagebox("Align #{@targets.length} selected wall run(s) to the orange reference?\n\nConnected junctions will extend or trim automatically.",MB_YESNO)
        return unless answer==IDYES
        WallEditTools.align_wall_segments(Sketchup.active_model,@reference,@targets)
        view.invalidate
        UI.messagebox("Aligned #{@targets.length} wall run(s). One SketchUp Undo reverses the complete alignment.")
        Sketchup.active_model.select_tool(nil)
      rescue StandardError=>error
        UI.messagebox("Wall alignment failed: #{error.message}")
      end
      def draw_segment(view,selection,colour,width)
        if selection[:face]&.valid? && selection[:face_transform]
          mesh=selection[:face].mesh(0)
          view.drawing_color=Sketchup::Color.new(colour.red,colour.green,colour.blue,85)
          mesh.polygons.each{|polygon|view.draw(GL_POLYGON,polygon.map{|i|mesh.point_at(i.abs).transform(selection[:face_transform])})}
        end
        points=selection[:face_line]
        return unless points&&points.length==2
        view.drawing_color=colour
        view.line_width=width
        view.line_stipple=''
        view.draw(GL_LINES,points[0],points[1])
      end
    end

    ACTIONS={
      'Move Wall / Opening'=>:move,
      'Trim / Extend Wall'=>:resize,
      'Mitre Two Walls'=>:mitre,
      'Butt Wall Junction'=>:butt,
      'Split Wall'=>:split
    }.freeze

    def start
      choice=UI.inputbox(['Spanner action'],[ACTIONS.keys.first],[ACTIONS.keys.join('|')],'SBG Spanner')
      return unless choice
      if ACTIONS.fetch(choice.first) == :split
        require_relative 'roof_step_split'
        Sketchup.active_model.select_tool(RoofStepSplit::Tool.new)
        return
      end
      Sketchup.active_model.select_tool(Tool.new(ACTIONS.fetch(choice.first)))
    end

    def command
      @command ||= UI::Command.new('Spanner') { start }.tap do |item|
        item.tooltip='SBG Spanner'
        item.status_bar_text='Move openings or walls, trim or extend walls, and resolve mitre or butt junctions'
        item.small_icon=item.large_icon=File.join(__dir__,'icons','spanner.svg')
      end
    end

    def install(toolbar=nil)
      if @toolbar
        @toolbar.hide
        @toolbar=nil
      end
      return unless toolbar
      @installed_toolbar_ids ||= {}
      return if @installed_toolbar_ids[toolbar.object_id]
      toolbar.add_item(command)
      @installed_toolbar_ids[toolbar.object_id]=true
    end
  end
end
