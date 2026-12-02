# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module SlabTool
    # Counterclockwise perimeter offsets: SW->SE, SE->NE, NE->NW, NW->SW.
    def edge_offset(r,index,x,y)
      [x-r[0],y-r[1],r[2]-x,r[3]-y].fetch(index)
    end

    def local_rebate_rect(r,s)
      a=s['start_mm'];b=s['end_mm'];w=s['width_mm']
      case s['edge_index']
      when 0 then [r[0]+a,r[1],r[0]+b,r[1]+w]
      when 1 then [r[2]-w,r[1]+a,r[2],r[1]+b]
      when 2 then [r[2]-b,r[3]-w,r[2]-a,r[3]]
      when 3 then [r[0],r[3]-b,r[0]+w,r[3]-a]
      end
    end

    def local_rebate_values(spec,r,band,depth,t,infill=false,ft=0,lengths=nil)
      raw=spec.fetch('local_edge_rebates',[])
      raise ArgumentError,'Local rebates must be a list.' unless raw.is_a?(Array)
      result=raw.map do |item|
        raise ArgumentError,'Invalid local rebate record.' unless item.is_a?(Hash)
        s=item.dup
        index=Float(s.fetch('edge_index'))
        raise ArgumentError,'Choose a valid slab perimeter edge.' unless index.finite? && index>=0 && index<(lengths ? lengths.size : 4) && index==index.to_i
        s['edge_index']=index.to_i
        %w[start_mm end_mm width_mm drop_mm].each do |key|
          s[key]=Float(s.fetch(key))
          raise ArgumentError,'Local rebate dimensions must be finite numbers.' unless s[key].finite?
        end
        s['start_mm'],s['end_mm']=[s['start_mm'],s['end_mm']].minmax
        length=lengths ? lengths[index.to_i] : (index.to_i.even? ? r[2]-r[0] : r[3]-r[1])
        raise ArgumentError,'Local rebate start/end must lie on the selected edge and enclose a positive length.' unless s['start_mm']>=0 && s['end_mm']<=length && s['end_mm']-s['start_mm']>=0.01
        raise ArgumentError,'Local rebate width must be positive and less than the perimeter beam or foundation width.' unless s['width_mm']>0 && s['width_mm']<band
        raise ArgumentError,'Local rebate drop must be positive and above the slab base.' unless s['drop_mm']>0 && s['drop_mm']<depth
        raise ArgumentError,'Local rebate intersects the infill footing.' if infill && (!ft.finite? || ft<=0 || ft>=depth-[s['drop_mm'],t].max)
        s
      end
      result.group_by{|s|s['edge_index']}.each_value do |segments|
        segments.sort_by{|s|s['start_mm']}.each_cons(2) do |a,b|
          raise ArgumentError,'Local rebates overlap on this edge. Use separate or exactly touching segments.' if b['start_mm']<a['end_mm']
        end
      end
      result
    rescue KeyError,TypeError
      raise ArgumentError,'Local rebate record is incomplete or invalid.'
    end

    def local_edge_line(slab,index)
      spec=JSON.parse(slab.get_attribute(D,'slab_spec_json'))
      if spec['outline_mm']
        p=spec['outline_mm'];z=spec['top_mm']
        return [p[index],p[(index+1)%p.size]].map{|x,y|Geom::Point3d.new(x.mm,y.mm,z.mm)}
      end
      r=spec['footprint_mm'] || [slab.bounds.min.x.to_mm,slab.bounds.min.y.to_mm,slab.bounds.max.x.to_mm,slab.bounds.max.y.to_mm,slab.bounds.max.z.to_mm]
      z=r[4]
      corners=[[r[0],r[1],z],[r[2],r[1],z],[r[2],r[3],z],[r[0],r[3],z]].map{|p|Geom::Point3d.new(p.map(&:mm))}
      [corners[index],corners[(index+1)%4]]
    end

    def apply_local_rebates(old,locals)
      model=Sketchup.active_model
      UI.start_timer(0.1,false) do
        next unless Sketchup.active_model==model && old.valid?
        SolidBuildingGroupBuild.with_operation('SBG edit local slab rebate'){|m|replace(m,old,{'local_edge_rebates'=>locals})}
      end
    end

    def local_rebate_dialog(old,index,slot=nil,picked=nil)
      previous=JSON.parse(old.get_attribute(D,'slab_spec_json'))
      locals=previous.fetch('local_edge_rebates',[]).map(&:dup)
      existing=slot.nil? ? nil : locals.fetch(slot)
      length=local_edge_line(old,index).first.distance(local_edge_line(old,index).last).to_mm
      defaults=existing ? existing.values_at('start_mm','end_mm','width_mm','drop_mm') : [0,length,270,172]
      defaults[0,2]=picked.minmax if picked
      values=MeasurementUnits.inputbox(['Start from edge origin (mm)','End from edge origin (mm)','Rebate width (mm)','Rebate drop (mm)'],defaults,"SBG local rebate - #{edge_name(previous,index)}", lengths: [0,1,2,3])
      return unless values
      a,b,w,d=values.map{|v|Float(v)}
      item=(existing || {}).merge('edge_index'=>index,'start_mm'=>a,'end_mm'=>b,'width_mm'=>w,'drop_mm'=>d)
      slot.nil? ? locals<<item : locals[slot]=item
      r=previous['footprint_mm'] || FloorOutline.bounds(previous.fetch('outline_mm'));infill=previous['type']=='Infill slab'
      lengths=previous['outline_mm'] && previous['outline_mm'].each_index.map{|i|a,b=local_edge_line(old,i);a.distance(b).to_mm}
      local_rebate_values(previous.merge('local_edge_rebates'=>locals),r,infill ? Float(previous.fetch('foundation_width_mm',230)) : previous['edge_mm'],previous['depth_mm'],previous['topping_mm'],infill,Float(previous.fetch('footing_thickness_mm',200)),lengths)
      apply_local_rebates(old,locals)
    rescue ArgumentError,KeyError=>e
      UI.messagebox(e.message)
    end

    def edit_local_edge(old,index)
      unless old.transformation.identity?
        UI.messagebox('Moved/scaled slabs require reattachment before editing.');return
      end
      previous=JSON.parse(old.get_attribute(D,'slab_spec_json'))
      action=UI.inputbox(['Local edge rebate'],['Add - enter offsets'],['Add - enter offsets|Add - pick endpoints|Edit existing|Remove existing'],"SBG #{edge_name(previous,index)}")
      return unless action
      case action.first
      when 'Add - enter offsets' then local_rebate_dialog(old,index)
      when 'Add - pick endpoints' then Sketchup.active_model.select_tool(LocalRebatePointPicker.new(old,index))
      else
        locals=JSON.parse(old.get_attribute(D,'slab_spec_json')).fetch('local_edge_rebates',[])
        slots=locals.each_index.select{|i|locals[i]['edge_index'].to_i==index}
        if slots.empty?;UI.messagebox('There are no local rebates on this edge.');return;end
        names=slots.map{|i|s=locals[i];"#{i+1}: #{s['start_mm']} to #{MeasurementUnits.format_length_mm(s['end_mm'])}; #{s['width_mm']} wide x #{s['drop_mm']} drop"}
        chosen=UI.inputbox(['Segment'],[names.first],[names.join('|')],'SBG existing local rebate')
        return unless chosen
        slot=slots.fetch(names.index(chosen.first))
        if action.first=='Edit existing'
          local_rebate_dialog(old,index,slot)
        else
          locals.delete_at(slot);apply_local_rebates(old,locals)
        end
      end
    end

    class LocalEdgePicker < EdgePicker
      def activate;Sketchup.status_text='SBG local rebate: select a perimeter edge. Blue line starts at its defined offset origin. Esc cancels.';end
      def onLButtonDown(flags,x,y,view)
        return if @pending
        onMouseMove(flags,x,y,view);return unless @index
        @pending=true;model=Sketchup.active_model;index=@index;slab=@slab
        UI.start_timer(0.1,false){if Sketchup.active_model==model && slab.valid?;model.select_tool(nil);SlabTool.edit_local_edge(slab,index);end}
      end
      def draw(view)
        super
        return unless @line
        view.draw_points([@line.first],10,3,'red')
        view.draw_text(view.screen_coords(@line.first),MeasurementUnits.format_length_mm(0))
      end
    end

    class LocalRebatePointPicker
      def initialize(slab,index);@slab=slab;@index=index;@line=SlabTool.local_edge_line(slab,index);@first=nil;@pending=false;end
      def activate;Sketchup.status_text='SBG local rebate: pick start along highlighted edge, then end. Exact offsets can be corrected in the next dialog. Esc cancels.';end
      def onMouseMove(_flags,x,y,view)
        return unless @slab.valid?
        a,b=@line;p=Geom.intersect_line_plane(view.pickray(x,y),[a,Z_AXIS]);return unless p
        v=(b-a).normalize;@offset=(p-a).dot(v).to_mm
        @point=a.offset(v,@offset.mm);view.invalidate
      end
      def draw(view)
        view.drawing_color='blue';view.line_width=4;view.draw(GL_LINES,@line)
        view.draw_points([@point],8,3,'red') if @point
        view.draw_text(view.screen_coords(@point),"#{MeasurementUnits.format_length_mm(@offset)}") if @point
      end
      def onLButtonDown(flags,x,y,view)
        return if @pending
        onMouseMove(flags,x,y,view);return unless @offset
        unless @offset>=0 && @offset<=@line.first.distance(@line.last).to_mm
          Sketchup.status_text='Point is outside the edge. Pick between the highlighted endpoints.';return
        end
        if @first.nil?
          @first=@offset;Sketchup.status_text='SBG local rebate: now pick the other endpoint.'
        else
          @pending=true;slab=@slab;index=@index;picked=[@first,@offset];model=Sketchup.active_model
          UI.start_timer(0.1,false){if Sketchup.active_model==model && slab.valid?;model.select_tool(nil);SlabTool.local_rebate_dialog(slab,index,nil,picked);end}
        end
      end
      def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end
    end
  end
end
