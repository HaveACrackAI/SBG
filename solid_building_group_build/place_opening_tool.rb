# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  class PlaceOpeningTool
    def initialize(kind,wall,segment,spec=nil,first_point=nil)
      @kind,@wall,@segment=kind,wall,segment
      @trace_window=kind==:window && defined?(TraceViewModes) && TraceViewModes.trace_scene?
      @spec=(spec || (kind==:window ? {'window_type'=>'sliding','width_mm'=>1200,'height_mm'=>1200,'sill_mm'=>900,'header_height_mm'=>2100} : {'door_type'=>'external_hinged','width_mm'=>920,'height_mm'=>2100,'sill_mm'=>0,'frame_type'=>'timber_jamb'})).dup
      @spec.delete('id')
      # A newly placed opening may reuse the selected opening's construction
      # settings, but its annotation must start from its own opening centre.
      @spec.delete('plan_label_transform')
      path=SegmentWalls.path(wall,:outer)
      @a,@b=path[segment,2];@direction=(@b-@a).normalize
      @offset=0.0
      @first_offset=first_point ? offset_for(first_point) : nil
      @cursor_offset=@first_offset
      @placement_sign=1.0
    end

    def activate
      if @kind==:door
        Sketchup.status_text=@first_offset ? 'SBG Door: move along the highlighted wall, click the opposite jamb or type the exact width. Esc cancels.' : 'SBG Door: click the first jamb.'
        Sketchup.vcb_label="Door width (#{MeasurementUnits.length_unit_label})"
      elsif @trace_window
        Sketchup.status_text=@first_offset ? 'SBG Window: move to the opposite jamb, click or press Enter to confirm; type an exact width if needed. Esc cancels.' : 'SBG Window: click the first jamb.'
        Sketchup.vcb_label="Window width (#{MeasurementUnits.length_unit_label})"
      else
        Sketchup.status_text="SBG #{@kind}: click position or type offset from highlighted wall start (#{MeasurementUnits.length_unit_label}) + Enter. Esc cancels. Edit size/type after placing."
        Sketchup.vcb_label="Opening start offset (#{MeasurementUnits.length_unit_label})"
      end
    end

    def enableVCB?;true;end

    def onMouseMove(_flags,x,y,view)
      input=Sketchup::InputPoint.new;input.pick(view,x,y)
      return unless input.valid?
      candidate=offset_for(input.position)
      if (@kind==:door || @trace_window) && @first_offset
        @cursor_offset=candidate
        delta=@cursor_offset-@first_offset
        @placement_sign=delta.negative? ? -1.0 : 1.0 if delta.abs>1.0
        Sketchup.vcb_value=MeasurementUnits.format_length_mm(delta.abs)
        Sketchup.status_text="SBG #{@trace_window ? 'Window' : 'Door'}: #{MeasurementUnits.format_length_mm(delta.abs)}. Click the opposite jamb or type the exact width."
      else
        @offset=candidate
        Sketchup.vcb_value=MeasurementUnits.format_length_mm(@offset)
      end
      view.invalidate
    end

    def valid_position?
      @offset.finite? && @offset>=0 && @offset+@spec['width_mm'].to_f<=@a.distance(@b).to_mm
    end

    def draw(view)
      if (@kind==:door || @trace_window) && @first_offset
        first=@a.offset(@direction,@first_offset.mm)
        cursor=@a.offset(@direction,(@cursor_offset || @first_offset).mm)
        width=(@cursor_offset.to_f-@first_offset).abs
        wide_enough=@trace_window ? width>2*@spec.fetch('frame_width_mm',45).to_f : width>=300.0
        view.drawing_color=wide_enough ? '#00bedc' : '#f47c20';view.line_width=5
        view.draw(GL_LINES,[first,cursor])
        view.draw_points([first],12,3,'#f47c20')
        view.draw_points([cursor],12,3,'#00bedc')
        view.draw_text(view.screen_coords(cursor),"#{MeasurementUnits.format_length_mm(width)}",color:'#008aa0') if width>1.0
        return
      end
      p=@a.offset(@direction,@offset.mm)
      q=p.offset(@direction,@spec['width_mm'].to_f.mm)
      z=@spec.fetch('sill_mm',0).to_f.mm;h=@spec['height_mm'].to_f.mm
      outline=[p.offset(Z_AXIS,z),q.offset(Z_AXIS,z),q.offset(Z_AXIS,z+h),p.offset(Z_AXIS,z+h)]
      view.drawing_color=valid_position? ? 'blue' : 'red';view.line_width=3
      view.draw(GL_LINE_LOOP,outline)
      line=[@a,p].map{|point|point.offset(Z_AXIS,100.mm)}
      view.draw(GL_LINES,line)
      view.draw_text(view.screen_coords(line.first),'START')
      view.draw_text(view.screen_coords(line.last),"#{MeasurementUnits.format_length_mm(@offset)} — opening start")
    end

    def onLButtonDown(flags,x,y,view)
      onMouseMove(flags,x,y,view)
      if @trace_window
        unless @first_offset
          @first_offset=@offset;@cursor_offset=@offset
          activate
          return
        end
        place_traced_window
      elsif @kind==:door
        unless @first_offset
          @first_offset=@offset
          @cursor_offset=@first_offset
          Sketchup.status_text='SBG Door: click the opposite jamb or type the exact width.'
          return
        end
        width=(@cursor_offset.to_f-@first_offset).abs
        return UI.messagebox("Move at least #{MeasurementUnits.format_length_mm(300)} from the first jamb, or type the exact door width.") if width<300.0
        place_door(width)
      else
        place
      end
    end

    def onUserText(text,view)
      value=MeasurementUnits.parse_length_mm(text)
      if @trace_window
        raise ArgumentError,'Click the first jamb before entering the window width.' unless @first_offset
        raise ArgumentError,'Window width must be positive.' unless value.finite? && value>0
        @cursor_offset=@first_offset+@placement_sign*value
        view.invalidate
        place_traced_window
      elsif @kind==:door
        raise ArgumentError,'Click the first jamb before entering the door width.' unless @first_offset
        raise ArgumentError,'Door width must be at least 300 mm.' if value<300.0
        @cursor_offset=@first_offset+@placement_sign*value
        view.invalidate
        place_door(value)
      else
        @offset=value;place
      end
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end

    def onReturn(_view);@trace_window ? place_traced_window : (@kind==:door ? nil : place);end
    def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end

    def place
      raise ArgumentError,'Opening must fit within the highlighted wall segment.' unless valid_position?
      success=false
      SolidBuildingGroupBuild.with_operation("SBG place #{@kind}") do |model|
        generator=@kind==:window ? :insert_window : :insert_door
        object=Generators.public_send(generator,model,@wall,@spec['width_mm'],@spec['height_mm'],@spec.fetch('sill_mm',0),segment_index:@segment,offset_mm:@offset,options:@spec)
        model.selection.clear;model.selection.add(object);success=true
      end
      @placed=true if success && @trace_window
      Sketchup.active_model.select_tool(nil) if success
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end

    private

    def place_traced_window
      return if @placed || !@first_offset || !@cursor_offset
      width=(@cursor_offset-@first_offset).abs
      raise ArgumentError,'Click or move to the opposite window jamb before confirming.' unless width>0
      families=Catalogue::WINDOW_FAMILIES
      family=families.fetch(@spec.fetch('window_type','sliding'))
      answer=MeasurementUnits.inputbox(['Window mark','Window family','Window width (mm)','Window height (mm)','Sill above floor (mm)'],
        [@spec.fetch('label',''),family[:label],width,@spec.fetch('height_mm',1200),@spec.fetch('sill_mm',900)],
        ['',families.values.map{|item|item[:label]}.join('|'),'','',''],'SBG Window — confirm traced opening',lengths:[2,3,4])
      return unless answer
      selected=families.find{|_,item|item[:label]==answer[1]}
      raise ArgumentError,'Choose an approved SBG window family.' unless selected
      confirmed=Float(answer[2]);height=Float(answer[3]);sill=Float(answer[4])
      raise ArgumentError,'Window width/height must be positive and sill non-negative.' unless [confirmed,height,sill].all?(&:finite?) && confirmed>0 && height>0 && sill>=0
      start=@placement_sign.negative? ? @first_offset-confirmed : @first_offset
      raise ArgumentError,'Window must fit within the highlighted wall segment.' unless start>=0 && start+confirmed<=@a.distance(@b).to_mm
      @spec=@spec.merge('label'=>answer[0].to_s,'window_type'=>selected[0],'width_mm'=>confirmed,'height_mm'=>height,'sill_mm'=>sill)
      @offset=start
      place
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end

    def offset_for(point)
      [[(point-@a).dot(@direction).to_mm,0.0].max,@a.distance(@b).to_mm].min
    end

    def schedule_for(point)
      raw=Sketchup.active_model.get_attribute(Generators::DICTIONARY,'job_info_json','{}')
      data=JSON.parse(raw)
      packet=data.dig('drawing_packets','architectural') || {}
      context=BuildingContext.inherited(Sketchup.active_model,@wall)
      level_id=context['level_id'].to_s
      evidence=BuildingContext.plan_area_evidence(Sketchup.active_model,packet,level_id,context['unit_id'])
      unless evidence
        level=Array(packet['levels']).find{|item|item['id'].to_s==level_id}
        evidence=level && level['plan_evidence']
      end
      return nil unless evidence
      callout=Array(evidence['door_callouts']).min_by do |item|
        anchor=item['anchor_mm']
        next Float::INFINITY unless anchor.is_a?(Array) && anchor.length>=2
        Math.hypot(point.x.to_mm-anchor[0].to_f,point.y.to_mm-anchor[1].to_f)
      end
      return nil unless callout
      anchor=callout['anchor_mm'].map(&:to_f)
      return nil if Math.hypot(point.x.to_mm-anchor[0],point.y.to_mm-anchor[1])>1600.0
      schedule=Array(packet['door_schedule']).find{|item|item['mark'].to_s==callout['schedule_mark'].to_s}
      schedule && schedule.merge('mark'=>callout['schedule_mark'].to_s)
    rescue JSON::ParserError
      nil
    end

    def inferred_door_type(schedule)
      description=schedule && schedule['description'].to_s
      return 'panel_lift' if description&.match?(/PANEL|GARAGE/i)
      return 'stacker_sliding' if description&.match?(/STACK/i)
      return 'sliding' if description&.match?(/SLID/i)
      return 'external_glass_hinged' if description&.match?(/GLASS/i)
      @spec.fetch('door_type','external_hinged')
    end

    def confirmed_door_spec(measured_width)
      midpoint=@a.offset(@direction,((@first_offset+@cursor_offset.to_f)/2.0).mm)
      schedule=schedule_for(midpoint)
      families=Catalogue::DOOR_FAMILY_LIBRARY
      selected_type=inferred_door_type(schedule)
      selected_label=families.fetch(selected_type,families['external_hinged'])[:label]
      width=schedule ? schedule['opening_width_mm'].to_f : measured_width
      height=schedule ? schedule['opening_height_mm'].to_f : @spec.fetch('height_mm',2100).to_f
      mark=schedule ? schedule['mark'].to_s : @spec.fetch('label','').to_s
      labels=families.values.map{|item|item[:label]}
      answer=MeasurementUnits.inputbox(
        ['Door mark','Door type','Scheduled door width (mm)','Door height (mm)'],
        [mark,selected_label,width.round,height.round],
        ['',labels.join('|'),'',''],
        'SBG Door — confirm traced opening', lengths: [2,3])
      return nil unless answer
      family=families.find{|_id,item|item[:label]==answer[1].to_s}
      raise ArgumentError,'Choose an approved SBG door type.' unless family
      confirmed_width=Float(answer[2]);confirmed_height=Float(answer[3])
      raise ArgumentError,'Door width must be at least 300 mm.' if confirmed_width<300.0
      raise ArgumentError,'Door height must be at least 300 mm.' if confirmed_height<300.0
      result=@spec.merge('label'=>answer[0].to_s,'door_type'=>family[0],'width_mm'=>confirmed_width,'height_mm'=>confirmed_height,'sill_mm'=>0)
      # Internal schedules state the clear door-leaf size. The generated wall
      # opening also includes both jambs; hand-measured placements remain an
      # opening measurement because the two clicked jamb points define it.
      if schedule && %w[internal_hinged cavity].include?(family[0])
        frame_width=result.fetch('frame_width_mm',50).to_f
        result['leaf_width_mm']=confirmed_width
        result['width_mm']=confirmed_width+2.0*frame_width
      end
      result
    end

    def place_door(measured_width)
      spec=confirmed_door_spec(measured_width)
      return unless spec
      width=spec['width_mm'].to_f
      start=@placement_sign.negative? ? @first_offset-width : @first_offset
      raise ArgumentError,'Door must fit within the highlighted wall segment.' unless start>=0.0 && start+width<=@a.distance(@b).to_mm
      success=false
      SolidBuildingGroupBuild.with_operation('SBG place traced door') do |model|
        object=Generators.insert_door(model,@wall,width,spec['height_mm'],0,segment_index:@segment,offset_mm:start,options:spec)
        model.selection.clear;model.selection.add(object);success=true
      end
      if success
        model=Sketchup.active_model
        if defined?(ToolPalette::WallPicker)
          model.select_tool(ToolPalette::WallPicker.new(:door))
        else
          model.select_tool(nil)
        end
      end
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end
  end
end
