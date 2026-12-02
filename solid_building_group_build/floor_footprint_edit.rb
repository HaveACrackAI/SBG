# frozen_string_literal: true

module SolidBuildingGroupBuild
  module FloorFootprintEdit
    extend self
    D='solid_building_group_build'

    def outline(spec)
      return FloorOutline.validate(spec['outline_mm']) if spec['outline_mm']
      rect=spec['footprint_mm'] || spec['footprint']
      raise ArgumentError,'This assembly has no saved editable footprint.' unless rect && rect.length>=4
      FloorOutline.rect(rect[0,4])
    end

    def ordered_sources(points,canonical,sources)
      raise ArgumentError,'Do not reverse the footprint winding.' unless FloorOutline.area(points)>0
      canonical.each_index.map do |i|
        a=canonical[i];b=canonical[(i+1)%canonical.length]
        index=points.each_index.find do |j|
          c=points[j];d=points[(j+1)%points.length]
          a.zip(c).all?{|u,v|(u-v).abs<0.001} && b.zip(d).all?{|u,v|(u-v).abs<0.001}
        end
        raise ArgumentError,'Cannot identify an edited edge.' unless index
        sources.fetch(index)
      end
    end

    def slab_changes(spec,points,sources)
      polygon=FloorOutline.validate(points)
      mapping=ordered_sources(points,polygon,sources)
      top=spec.fetch('top_mm',spec['footprint_mm']&.last)
      raise ArgumentError,'The slab needs a saved top level before editing.' unless top
      changes={'outline_mm'=>polygon,'top_mm'=>top,'footprint_mm'=>FloorOutline.bounds(polygon)+[top]}
      %w[edge_rebates edge_band_widths].each do |key|
        next if spec['type']=='Slab on ground'
        next unless spec[key]
        default=if key=='edge_rebates'
          {'width_mm'=>spec.fetch('rebate_width_mm',SlabTool::REFERENCE['rebate_width_mm']),'drop_mm'=>spec.fetch('rebate_drop_mm',SlabTool::REFERENCE['rebate_drop_mm'])}
        else
          spec['type']=='Infill slab' ? spec.fetch('foundation_width_mm',230.0) : spec.fetch('edge_mm',SlabTool::REFERENCE['edge_mm'])
        end
        changes[key]=mapping.each_with_index.to_h do |old_indices,new_index|
          values=old_indices.map{|old|spec[key].fetch(old.to_s,default)}.uniq
          raise ArgumentError,'Those edges have different rebates or beam settings. Keep their corner or review them first.' unless values.length==1
          [new_index.to_s,values.first]
        end
      end
      if spec['local_edge_rebates']
        changes['local_edge_rebates']=spec['local_edge_rebates'].map do |record|
          old=record.fetch('edge_index');indices=mapping.each_index.select{|i|mapping[i].include?(old)}
          unless indices.length==1 && mapping[indices.first]==[old]
            raise ArgumentError,'Keep this locally rebated edge intact until its rebate is reviewed. No changes made.'
          end
          record.merge('edge_index'=>indices.first)
        end
      end
      changes
    end

    def replace(model,old,spec,points,sources)
      kind=old.get_attribute(D,'kind')
      attributes=old.attribute_dictionaries&.map{|dict|[dict.name,dict.to_a]} || []
      visibility=model.pages.map{|page|[page,page.get_drawingelement_visibility(old)]}
      material=old.material;name=old.name
      if kind=='floor'
        polygon=FloorOutline.validate(points)
        changes={'outline_mm'=>polygon,'footprint'=>FloorOutline.bounds(polygon),'floor_alignment'=>'drawn',
          'floor_source_outline_mm'=>polygon,'floor_frame_outline_mm'=>nil,'floor_edge_offset_mm'=>0.0}
        replacement=TimberFloor.replace(model,old,changes,sync_wall_drop:false)
      else
        changes=slab_changes(spec,points,sources)
        replacement=SlabTool.replace(model,old,changes)
        saved=JSON.parse(replacement.get_attribute(D,'slab_spec_json'))
        saved['footprint_mm']=changes['footprint_mm']
        replacement.set_attribute(D,'slab_spec_json',saved.to_json)
      end
      # Retain custom metadata without overwriting freshly generated geometry data.
      attributes.each do |dictionary,pairs|
        pairs.each do |key,value|
          replacement.set_attribute(dictionary,key,value) if replacement.get_attribute(dictionary,key,:missing)==:missing
        end
      end
      replacement.name=name;replacement.material=material
      visibility.each{|page,visible|page.set_drawingelement_visibility(replacement,visible)}
      replacement
    end

    def start(group)
      model=Sketchup.active_model
      raise ArgumentError,'Exit group editing before editing a footprint.' if model.active_path
      raise ArgumentError,'Select an unscaled, unmoved floor or slab.' unless group&.valid? && group.transformation.identity?
      raise ArgumentError,'Unlock the assembly before editing its footprint.' if group.locked?
      kind=group.get_attribute(D,'kind')
      raise ArgumentError,'Choose a built floor or concrete slab.' unless %w[floor slab].include?(kind)
      key=kind=='floor' ? 'timber_floor_spec' : 'slab_spec_json'
      spec=JSON.parse(group.get_attribute(D,key));polygon=outline(spec)
      top=kind=='floor' ? group.get_attribute(D,'floor_top_mm').to_f : spec.fetch('top_mm',spec['footprint_mm']&.last).to_f
      finish=proc do |points,sources|
        raise ArgumentError,'The active model changed. Restart footprint editing.' unless model==Sketchup.active_model && group.valid?
        raise ArgumentError,'The assembly settings changed. Restart footprint editing.' unless JSON.parse(group.get_attribute(D,key))==spec
        revised=FloorOutline.validate(points)
        slab_changes(spec,points,sources) if kind=='slab'
        message="Replace only this #{kind=='floor' ? 'floor' : 'slab'} footprint?\n#{polygon.length} edges become #{revised.length}. Construction and level remain unchanged. Walls and other assemblies do not move."
        message+="\nUse exactly this edited boundary: As Drawn, with no extra edge offset." if kind=='floor'
        next false unless UI.messagebox(message,MB_YESNO)==IDYES
        SolidBuildingGroupBuild.with_operation('SBG edit assembly footprint'){|m|replace(m,group,spec,points,sources)}
        model.select_tool(nil);ToolPalette.edit
        true
      end
      level={'id'=>spec['level_id'] || group.get_attribute(D,'level_id'),'rl_mm'=>top-2}
      model.select_tool(Tool.new(level,polygon,group,finish))
    rescue ArgumentError,JSON::ParserError=>error
      UI.messagebox(error.message)
    end

    class Tool < ZoneStage::BoundaryEditTool
      def initialize(level,points,group,finish)
        super(level,points,nil,group)
        @finish=finish;@edge_sources=points.each_index.map{|i|[i]}
      end
      def activate
        super
        Sketchup.status_text='Edit footprint: click a cyan corner, move and click. Aim then type the exact edge length. Double-click an edge to add a corner. Enter reviews; Esc cancels.'
      end
      def snapped_point(view,x,y)
        @snap_line=@snap_label=nil
        input=Sketchup::InputPoint.new;input.pick(view,x,y)
        @floor_input=input
        raw=input.valid? ? input.position : Geom.intersect_line_plane(view.pickray(x,y),[Geom::Point3d.new(0,0,@z.mm),Z_AXIS])
        return nil unless raw
        point=Geom::Point3d.new(raw.x,raw.y,@z.mm)
        snap_to_square(view,point,x,y) || point
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        unless @selected_index
          return true if !@hover_index && nearest_edge(view,x,y)
          return UI.beep unless @hover_index
          @selected_index=@hover_index;@cursor=@points[@selected_index].clone
          return
        end
        return UI.beep unless @cursor
        @points[@selected_index]=@cursor
        @selected_index=@hover_index=@cursor=@active_anchor_index=nil
        @snap_line=@snap_label=nil;@alignment_lines=[];Sketchup.vcb_value=''
        Sketchup.status_text='Corner moved. Adjust another corner or press Enter to review.'
        view.invalidate
      end
      def onLButtonDoubleClick(flags,x,y,view)
        return true if @selected_index
        index=nearest_edge(view,x,y);count=@points.length
        super
        @edge_sources.insert(index+1,@edge_sources[index].dup) if index && @points.length>count
        Sketchup.status_text='Footprint corner added. Move it or press Enter to review.'
        true
      end
      def onKeyDown(key,repeat,flags,view)
        index=@hover_index;count=@points.length;previous=@edge_sources.map(&:dup)
        result=super
        if index && @points.length<count
          @edge_sources.delete_at(index)
          @edge_sources[(index-1)%@edge_sources.length]=(previous[(index-1)%count]+previous[index]).uniq
          Sketchup.status_text='Footprint corner removed. Adjust another corner or press Enter to review.'
        end
        result
      end
      def onUserText(text,view)
        before=@last_measurement_commit
        super
        Sketchup.status_text='Footprint edge length set. Adjust another corner or press Enter to review.' if @last_measurement_commit!=before
      end
      def apply(view)
        return if @selected_index
        points=@points.map{|p|[p.x.to_mm,p.y.to_mm]}
        FloorOutline.validate(points)
        @finish.call(points,@edge_sources)
      rescue ArgumentError=>error
        UI.messagebox(error.message)
      end
      def onCancel(_reason,view)
        if @selected_index
          @selected_index=@hover_index=@cursor=@active_anchor_index=nil
          @snap_line=@snap_label=nil;@alignment_lines=[]
          Sketchup.status_text='Corner move cancelled. Continue editing or Esc again exits.'
        else
          view.model.select_tool(nil);ToolPalette.edit
        end
        view.invalidate
      end
      def draw(view)
        @floor_input.draw(view) if @selected_index && @floor_input&.valid?
        points=@points.dup;points[@selected_index]=@cursor if @selected_index && @cursor
        points.each_with_index do |a,i|
          b=points[(i+1)%points.length]
          view.drawing_color=orthogonal_line?(a,b) ? '#35c96f' : '#e24444';view.line_width=4
          view.draw(GL_LINES,a,b)
        end
        points.each{|point|draw_square_marker(view,point,9,'#00a8c6')}
        draw_square_marker(view,points[@hover_index],13,'white') if @hover_index
        if @snap_line && !@snap_line.empty?
          view.drawing_color='#00a8c6';view.line_width=3;view.draw(GL_LINES,@snap_line)
        end
        view.draw_text([22,72],@snap_label,color:'#16873f') if @snap_label
      end
      def getExtents
        box=Geom::BoundingBox.new
        box.add(@group.bounds) if @group.valid?
        @points.each{|point|box.add(point)}
        box.add(@cursor) if @cursor
        box
      end
    end
  end
end
