# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'wall_assembly'
module SolidBuildingGroupBuild
  module SegmentWalls
    extend self
    D='solid_building_group_build'
    def records(wall)
      JSON.parse(wall.get_attribute(D,'segment_parameters_json','{}'))
    end
    def parameters(wall,index)
      Generators.normalize_wall_thickness(records(wall).fetch(index.to_s){Generators.wall_parameters(wall)})
    end
    def profile(wall,index)
      p=parameters(wall,index)
      WallAssembly.profile(p,Catalogue.walls.fetch(p['profile_name']))
    end
    def path(wall,role,apply_junction_overrides=true)
      points=Generators.wall_points(wall)
      sign=wall.get_attribute(D,'external_side')=='Left' ? 1 : -1
      offsets=(0...points.length-1).map do |i|
        p=parameters(wall,i);total=p.fetch('overall_thickness_mm').to_f.mm
        masonry=profile(wall,i)[:masonry_leaves_mm]
        finish=masonry ? masonry.first.mm : p['external_finish_mm'].to_f.mm
        cavity=masonry ? profile(wall,i)[:cavity_mm].mm : p['external_cavity_mm'].to_f.mm
        frame=p['stud_depth_mm'].to_f.mm;lining=p['internal_lining_mm'].to_f.mm
        frame_start=masonry ? finish+cavity : [finish+cavity,total-frame-lining].min
        depth=WallAssembly.depth(p,role).mm if p['layer_stack']
        depth ||= case role
        when :outer then 0
        when :finish then finish
        when :frame_outer then frame_start
        when :frame_inner then masonry ? total : frame_start+frame
        when :inner then total
        end
        sign*(total/2-depth)
      end
      # Compare scalar millimetres: Length#< applies SketchUp's tolerance,
      # which can treat zero and a very small positive length as equal.
      closed=points.first.distance(points.last).to_mm<0.01
      count=points.length-1
      vertices=(closed ? points[0...-1] : points).each_with_index.map do |point,i|
        ids=[];ids<<((i-1)%count) if closed || i>0;ids<<(i%count) if closed || i<count
        lines=ids.map do |j|
          direction=points[j+1]-points[j];normal=Geom::Vector3d.new(-direction.y,direction.x,0).normalize
          [point.offset(normal,offsets[j]),direction]
        end
        if lines.length==1
          lines.first.first
        else
          joint=Geom.intersect_line_line(*lines)
          joint=lines.first.first if !joint && lines.first.first.distance(lines.last.first).to_mm<0.01
          raise ArgumentError,'A straight construction transition needs a dedicated joint; use a corner for this change.' unless joint
          joint
        end
      end
      result=closed ? vertices+[vertices.first] : vertices
      return result unless apply_junction_overrides && !closed
      raw=wall.get_attribute(D,'junction_role_overrides_json','{}')
      overrides=JSON.parse(raw)
      [['start',0],['end',result.length-1]].each do |name,index|
        coordinates=overrides.dig(name,role.to_s)
        next unless coordinates.is_a?(Array) && coordinates.length>=2
        candidate=Geom::Point3d.new(coordinates[0].to_f.mm,coordinates[1].to_f.mm,result[index].z)
        # Stored junctions may predate a thickness edit. Keep their longitudinal
        # stop, but never let an old normal offset stretch a lining layer.
        direction=index==0 ? points[1]-points[0] : points[-1]-points[-2]
        result[index]=candidate.project_to_line([result[index],direction])
      end
      result
    rescue JSON::ParserError
      result
    end

    def path_local(wall,role,apply_junction_overrides=true)
      inverse=wall.transformation.inverse
      path(wall,role,apply_junction_overrides).map{|point|point.transform(inverse)}
    end

    # External construction changes must preserve the reviewed outside face.
    # Recalculate the centreline from that fixed face after segment thicknesses
    # change, so thinner finishes grow inward instead of shrinking the building.
    def preserve_outer_path(wall,outer_path,frame_offsets: {})
      return wall unless Generators.wall_parameters(wall)['classification']=='external'
      points=Generators.wall_points(wall)
      closed=points.first.distance(points.last).to_mm<0.01
      count=points.length-1
      return wall unless count.positive? && outer_path.length==points.length
      sign=wall.get_attribute(D,'external_side')=='Left' ? 1 : -1
      offsets=(0...count).map do |index|
        p=parameters(wall,index)
        offset=p.fetch('overall_thickness_mm').to_f/2.0
        offset += frame_offsets[index]-(WallAssembly.depth(p,:frame_outer) || p['external_finish_mm'].to_f+p['external_cavity_mm'].to_f) if frame_offsets.key?(index)
        -sign*offset.mm
      end
      source=closed ? outer_path[0...-1] : outer_path
      vertices=source.each_with_index.map do |point,index|
        ids=[];ids<<((index-1)%count) if closed || index>0;ids<<(index%count) if closed || index<count
        lines=ids.map do |segment|
          direction=outer_path[segment+1]-outer_path[segment]
          normal=Geom::Vector3d.new(-direction.y,direction.x,0).normalize
          [point.offset(normal,offsets[segment]),direction]
        end
        if lines.length==1
          lines.first.first
        else
          joint=Geom.intersect_line_line(*lines)
          joint=lines.first.first if !joint && lines.first.first.distance(lines.last.first).to_mm<0.01
          raise ArgumentError,'A straight construction transition needs a dedicated joint; use a corner for this change.' unless joint
          joint
        end
      end
      world=closed ? vertices+[vertices.first] : vertices
      inverse=wall.transformation.inverse
      local=world.map{|point|point.transform(inverse)}
      wall.set_attribute(D,'centreline_mm',local.map{|point|[point.x.to_mm,point.y.to_mm,point.z.to_mm]}.to_json)
      wall
    end
    def rebuild(model,wall)
      return SkillionWallInfills.build(model,wall) if wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json')
      points=Generators.wall_points_local(wall);openings=Generators.wall_openings(wall)
      wall.entities.erase_entities(wall.entities.to_a)
      (0...points.length-1).each do |i|
        p=parameters(wall,i).merge('_segment_index'=>i)
        start=wall.entities.to_a
        if profile(wall,i)[:masonry_leaves_mm]
          Generators.rebuild_masonry_wall(model,wall,profile(wall,i),p)
          (wall.entities.to_a-start).each{|g|g.set_attribute(D,'wall_segment_index',i);apply_floor_base(g,p)}
          next
        end
        internal_wall=p['classification']=='internal'
        external=Generators.wall_layer_group(model,wall,"SB Segment #{i+1} #{internal_wall ? 'internal lining A' : 'external'}",internal_wall ? 'SB_WALL_INTERNAL_LINING' : 'SB_WALL_EXTERNAL_FINISH')
        lining=Generators.wall_layer_group(model,wall,"SB Segment #{i+1} lining",'SB_WALL_INTERNAL_LINING')
        height=p['wall_height_mm'].to_f.mm
        Generators.build_solid_finish_layers(model,wall,points,height,openings,p,external,lining)
        Generators.build_wall_systems(model,wall,points,path_local(wall,:outer),path_local(wall,:inner),height,openings,p)
        if p['external_head_infill']
          infill=p['external_head_infill'];g=external.entities.add_group;g.name='SBG roof-fitted brick head infill';g.layer=external.layer
          material=Catalogue.library_material(model,p['external_finish_material_id'],p['external_finish_material_name'],[156,98,76])
          bottom=infill.fetch('base_points_mm').map{|xyz|Geom::Point3d.new(xyz.map(&:mm))}
          top=bottom.each_with_index.map{|pt,j|Geom::Point3d.new(pt.x,pt.y,infill.fetch('top_z_mm')[j].mm)}
          faces=[bottom.reverse,top]+(0...4).map{|j|[bottom[j],bottom[(j+1)%4],top[(j+1)%4],top[j]]}
          faces.each do |verts|
            unique=verts.each_with_object([]){|v,a|a<<v unless a.any?{|q|q.distance(v).to_mm<0.001}}
            Generators.face_with_material(g.entities,unique,material) if unique.size>=3
          end
          raise 'Brick head infill is not solid' unless g.manifold?
        end
        WallRepresentation.apply(wall,p,groups:wall.entities.to_a-start)
        WallSkirting.build(model,wall,p,segment_index:i)
        (wall.entities.to_a-start).each{|g|g.set_attribute(D,'wall_segment_index',i);apply_floor_base(g,p)}
      end
      wall
    end

    def apply_floor_base(group,parameters)
      offset=parameters.fetch('floor_base_offset_mm',0).to_f
      group.transform!(Geom::Transformation.translation([0,0,offset.mm])) if offset.abs>0.001
      group
    end

    # Material-only changes cannot alter wall paths, openings or junctions.
    # Keep all framing and opening instances; replace only the picked finish.
    def change_external_finish(model,wall,index,new_parameters)
      return false if wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json')
      old=parameters(wall,index)
      fresh=Generators.normalize_wall_thickness(new_parameters)
      changed=(old.keys|fresh.keys).select{|key|old[key]!=fresh[key]}
      return false if changed.empty? || (changed-%w[external_finish_material_id external_finish_material_name cladding_colour_hex cladding_finish base_masonry_material_id additional_finish_id bagging_colour_hex masonry_finish masonry_finish_colour_hex masonry_finish_texture_id costing_components]).any?
      return false if profile(wall,index)[:masonry_leaves_mm]
      layers=wall.entities.grep(Sketchup::Group).select do |g|
        g.get_attribute(D,'wall_segment_index')==index && g.layer.name=='SB_WALL_EXTERNAL_FINISH'
      end
      return false unless layers.length==1
      previous=layers.first
      values=records(wall);values[index.to_s]=fresh
      wall.set_attribute(D,'segment_parameters_json',values.to_json)
      replacement=Generators.wall_layer_group(model,wall,previous.name,'SB_WALL_EXTERNAL_FINISH')
      scratch=wall.entities.add_group
      begin
        p=fresh.merge('_segment_index'=>index)
        Generators.build_solid_finish_layers(model,wall,Generators.wall_points_local(wall),
          p['wall_height_mm'].to_f.mm,Generators.wall_openings(wall),p,replacement,scratch)
        replacement.set_attribute(D,'wall_segment_index',index)
        replacement.hidden=previous.hidden?
        apply_floor_base(replacement,p)
        previous.erase!
      ensure
        scratch.erase! if scratch.valid?
      end
      true
    end

    def change(model,wall,index,new_parameters)
      return wall if change_external_finish(model,wall,index,new_parameters)
      change_many(model,wall,{index=>new_parameters})
    end

    def change_many(model,wall,updates,finalize:true)
      if wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json')
        values=records(wall);updates.each{|i,p|values[i.to_s]=Generators.normalize_wall_thickness(p)}
        wall.set_attribute(D,'segment_parameters_json',values.to_json)
        model.selection.clear
        SkillionWallInfills.build(model,wall)
        model.selection.add(wall)
        return wall
      end
      raise ArgumentError,'Exit group editing before changing a wall.' if model.active_path
      raise ArgumentError,'Moved or scaled wall runs must be reset before construction changes.' unless Generators.wall_container_axes_valid?(wall)
      updates=updates.each_with_object({}){|(index,parameters),memo|memo[index.to_i]=parameters}
      raise ArgumentError,'Select at least one wall segment.' if updates.empty?
      old_path=path(wall,:outer)
      frame_offsets=updates.filter_map do |index,p|
        next unless p['assembly_anchor']=='frame' && p['construction_type']!='masonry'
        previous=parameters(wall,index)
        [index,WallAssembly.depth(previous,:frame_outer) || previous['external_finish_mm'].to_f+previous['external_cavity_mm'].to_f]
      end.to_h
      old_lengths=old_path.each_cons(2).map{|a,b|a.distance(b).to_mm}
      side=wall.get_attribute(D,'external_side')
      updates.each do |index,parameters|
        raise ArgumentError,'Invalid wall segment.' unless index.between?(0,old_path.length-2)
        height=Float(parameters['wall_height_mm'])
        raise ArgumentError,'Wall height must be positive.' unless height.finite? && height>0
        updates[index]=parameters.merge('external_side'=>side)
      end
      # Do not rebuild geometry while SketchUp is displaying its selection.
      model.selection.clear
      values=records(wall)
      updates.each{|index,parameters|values[index.to_s]=parameters}
      wall.set_attribute(D,'segment_parameters_json',values.to_json)
      preserve_outer_path(wall,old_path,frame_offsets:frame_offsets)
      openings=Generators.wall_openings(wall).map do |opening|
        index=opening['segment_index'].to_i
        next opening unless updates.key?(index)
        parameters=updates[index]
        opening.merge('include_sill'=>parameters['brick_sill_rule'],'has_lintel'=>opening.fetch('has_lintel',Generators.opening_lintel_default(parameters,parameters['brick_sill_rule'])),'architrave_sides'=>parameters['external_architrave_rule_mm'].to_f>0 ? 'both' : 'internal',
            'external_architrave_product'=>'James Hardie Scyon Axent Trim 405257 — 70x19mm',
            'external_architrave_width_mm'=>70,'external_architrave_thickness_mm'=>19,
            'external_architrave_material'=>'James Hardie Scyon Axent Trim 405257 — 70x19mm')
      end
      wall.set_attribute(D,'openings_json',openings.to_json)
      WallJunctions.rebuild_with_openings(model,wall,old_lengths,old_path,preserve_unchanged:false)
      model.selection.add(wall)
      WallJunctions.resolve(model) if finalize && defined?(WallJunctions)
      CeilingTool.refresh_junctions(model) if finalize && defined?(CeilingTool)
      wall
    end

    def edit(wall,index)
      old=parameters(wall,index)
      profiles=Catalogue.walls.keys
      chosen=UI.inputbox(['Construction for this wall segment'],[old['profile_name']],[profiles.join('|')],"SBG — Wall segment #{index+1}")
      return unless chosen
      name=chosen.first
      p=name==old['profile_name'] ? old.dup : Generators.default_wall_parameters(name,old['wall_height_mm'],wall.get_attribute(D,'external_side'))
      category=name.include?('Cladding') ? 'Cladding' : name.include?('Internal') ? 'Internal Lining' : 'Masonry'
      materials=name.include?('Internal') ? LibraryAdapter::INTERNAL_LINING_CHOICES.to_h{|label|[label,nil]} : LibraryAdapter.texture_choices([category])
      selected=materials.key(LibraryAdapter.texture_record(p['external_finish_material_id'])) || materials.keys.first
      raise ArgumentError,'No material choices are mapped for this construction.' unless selected
      if SolidBuildingGroupBuild.respond_to?(:show_wall_editor_dialog)
        lining=LibraryAdapter::INTERNAL_LINING_CHOICES.to_h{|label|[label,nil]}
        framing=LibraryAdapter.texture_choices(target:'wall.framing')
        frame_default=framing.key(LibraryAdapter.framing_record(p)) || '90x45 Timber Structural'
        type=SolidBuildingGroupBuild::WALL_TYPE_TO_PROFILE.key(name) || name
        SolidBuildingGroupBuild.show_wall_editor_dialog(wall,p,type,materials,lining,framing,selected,p['internal_lining_material_name'] || lining.keys.first,frame_default,segment_index:index)
        return
      end
      double=Catalogue.walls.fetch(name)[:masonry_leaves_mm].length==2
      inner_id=p['internal_masonry_material_id'] || p['external_finish_material_id']
      inner_selected=materials.find{|_label,r|r['id']==inner_id}&.first || selected
      fields=['Wall height (mm)',double ? 'Face 1 — external brick material' : 'External material']
      defaults=[p['wall_height_mm'],selected];lists=['',materials.keys.join('|')]
      if double
        fields << 'Face 2 — opposite brick material';defaults << inner_selected;lists << materials.keys.join('|')
      end
      choices=MeasurementUnits.inputbox(fields,defaults,lists,"SBG — Segment #{index+1} finishes", lengths: [0])
      return unless choices
      p.merge!('wall_height_mm'=>Float(choices[0]),'external_finish_material_id'=>materials[choices[1]]['id'],'external_finish_material_name'=>choices[1])
      p.merge!('internal_masonry_material_id'=>materials.fetch(choices[2]).fetch('id'),'internal_masonry_material_name'=>choices[2]) if double
      SolidBuildingGroupBuild.with_operation('SBG change one wall construction'){|m|change(m,wall,index,p)}
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end

    class MultiEditTool
      def initialize(wall,index)
        @selected=[{wall:wall,index:index}]
        @hover=nil
        @highlight_cache={}
      end

      def activate
        Sketchup.status_text='SBG Edit Walls: click a wall section to select or deselect it. Enter edits the selected sections. Esc cancels.'
        Sketchup.active_model.active_view.invalidate
      end

      def onMouseMove(_flags,x,y,view)
        candidate=pick(x,y,view)
        changed=(@hover.nil? != candidate.nil?) || (@hover && candidate && !same?(@hover,candidate))
        @hover=candidate
        view.invalidate if changed
      end

      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        return unless @hover
        index=@selected.index{|item|same?(item,@hover)}
        if index
          @selected.delete_at(index)
        else
          @selected << @hover
        end
        Sketchup.status_text=if @selected.empty?
          'SBG Edit Walls: select a wall section before pressing Enter.'
        else
          "SBG Edit Walls: #{@selected.length} wall sections selected. Click again to deselect, or press Enter to edit."
        end
        view.invalidate
      end

      def onReturn(view);apply(view);end
      def onKeyDown(key,_repeat,_flags,view);return false unless key==13;apply(view);true;end
      def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end

      def draw(view)
        draw_segment(view,@hover,Sketchup::Color.new(80,210,120),3) if @hover && !@selected.any?{|item|same?(item,@hover)}
        @selected.each_with_index do |item,index|
          draw_segment(view,item,index.zero? ? Sketchup::Color.new(244,124,32) : Sketchup::Color.new(0,190,220),index.zero? ? 5 : 4)
        end
      end

      private

      def same?(a,b);a[:wall]==b[:wall] && a[:index]==b[:index];end

      def pick(x,y,view)
        helper=view.pick_helper;helper.do_pick(x,y)
        path=helper.path_at(0)
        return nil unless path
        wall=path.find{|entity|entity.is_a?(Sketchup::Group) && entity.get_attribute(D,'kind')=='wall'}
        return nil unless wall
        layer=path.reverse.find{|entity|entity.is_a?(Sketchup::Group) && !entity.get_attribute(D,'wall_segment_index').nil?}
        return {wall:wall,index:layer.get_attribute(D,'wall_segment_index').to_i} if layer
        input=Sketchup::InputPoint.new;input.pick(view,x,y)
        return nil unless input.valid?
        {wall:wall,index:ToolPalette::WallPicker.segment_at(wall,input.position)}
      end

      def draw_segment(view,item,colour,width)
        return unless item
        wall,index=item.values_at(:wall,:index)
        if wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json')
          ToolPalette::Picker.new('').draw_actual_geometry(view,wall,colour)
          return
        end
        key=[wall.persistent_id,index]
        top=@highlight_cache[key] ||= begin
          outer=SegmentWalls.path(wall,:outer)[index,2]
          inner=SegmentWalls.path(wall,:inner)[index,2]
          if outer&.length==2 && inner&.length==2
            height=SegmentWalls.parameters(wall,index)['wall_height_mm'].to_f.mm
            [outer[0],outer[1],inner[1],inner[0]].map{|point|point.offset(Z_AXIS,height)}
          else
            []
          end
        end
        return if top.empty?
        view.drawing_color=colour;view.line_width=width
        view.draw(GL_QUADS,top)
        view.draw(GL_LINE_LOOP,top)
      end

      def apply(view)
        return if @selected.empty?

        first=@selected.first
        wall,index=first.values_at(:wall,:index)
        p=SegmentWalls.parameters(wall,index)
        profile_name=p['profile_name']
        category=profile_name.include?('Cladding') ? 'Cladding' : profile_name.include?('Internal') ? 'Internal Lining' : 'Masonry'
        materials=profile_name.include?('Internal') ? LibraryAdapter::INTERNAL_LINING_CHOICES.to_h{|label|[label,nil]} : LibraryAdapter.texture_choices([category])
        raise ArgumentError,'No material choices are mapped for this construction.' if materials.empty?
        lining=LibraryAdapter::INTERNAL_LINING_CHOICES.to_h{|label|[label,nil]}
        framing=LibraryAdapter.texture_choices(target:'wall.framing')
        selected=materials.key(LibraryAdapter.texture_record(p['external_finish_material_id'])) || materials.keys.first
        lining_selected=lining.key(LibraryAdapter.texture_record(p['internal_lining_material_id'])) || p['internal_lining_material_name'] || lining.keys.first
        frame_default=framing.key(LibraryAdapter.framing_record(p)) || '90x45 Timber Structural'
        type=SolidBuildingGroupBuild::WALL_TYPE_TO_PROFILE.key(profile_name) || profile_name
        SolidBuildingGroupBuild.show_wall_editor_dialog(wall,p,type,materials,lining,framing,selected,lining_selected,frame_default,segment_index:index,segment_selections:@selected)
        view.invalidate
      rescue StandardError=>error
        UI.messagebox("Wall construction edit failed: #{error.message}")
      end
    end
  end
  module Generators
    def add_external_trim(parent,spec,a,direction,outward,sill,width,height,door:false)
      return if OpeningTrims.build(parent.entities,spec,'external',a,direction,outward,sill,width,height,door:door)
      trim=spec.fetch('external_architrave_width_mm',70).to_f.mm
      depth=vector_scale(outward,spec.fetch('external_architrave_thickness_mm',19).to_f.mm)
      group=parent.entities.add_group;group.name='SB External FC architrave'
      group.layer=Sketchup.active_model.layers['SB_EXTERNAL_TRIMS'] || Sketchup.active_model.layers.add('SB_EXTERNAL_TRIMS')
      group.set_attribute(DICTIONARY,'role','external_architrave')
      material=Catalogue.material(Sketchup.active_model,spec.fetch('external_architrave_material','James Hardie Scyon Axent Trim 405257'),[222,225,221])
      bottom=door ? 0 : -trim
      polygons=[
        [[-trim,bottom],[0,0],[0,height],[-trim,height+trim]],
        [[width,0],[width+trim,bottom],[width+trim,height+trim],[width,height]],
        [[-trim,height+trim],[0,height],[width,height],[width+trim,height+trim]]]
      polygons<<[[-trim,-trim],[width+trim,-trim],[width,0],[0,0]] unless door
      polygons.each{|poly|add_profile_prism(group.entities,a,direction,depth,sill,poly,material)}
      group
    end
  end
end

require_relative 'wall_edit_face_highlight'
