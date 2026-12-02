# frozen_string_literal: true

module SolidBuildingGroupBuild
  # The final cut callback remains authoritative; this guide only helps drawing.
  class StairVoidDraw < FloorInput::Draw
    CLEARANCE=90.0
    def initialize(outline,on_finish)
      @clearance_outline=FloorOutline.inset(FloorOutline.validate(outline),CLEARANCE)
      super(:stair_void,nil,on_finish,nil,@clearance_outline)
    end

    def activate
      super
      Sketchup.status_text='Stair opening: dashed orange guide leaves 90 mm for trimmers. Near-edge points snap before clicking. Review the outline, then Enter confirms the cut. Esc steps back.'
    end

    def clearance_point(point)
      return point if FloorOutline.contains?(@clearance_outline,point)
      last=@points.last
      candidates=@clearance_outline.each_index.filter_map do |i|
        a=@clearance_outline[i];b=@clearance_outline[(i+1)%@clearance_outline.length]
        dx=b[0]-a[0];dy=b[1]-a[1];length2=dx*dx+dy*dy
        next if length2<0.0001
        if last
          horizontal=(point[1]-last[1]).abs<0.001
          denominator=horizontal ? dy : dx
          if denominator.abs<0.001
            next unless (horizontal ? a[1]-last[1] : a[0]-last[0]).abs<0.001
            t=((point[0]-a[0])*dx+(point[1]-a[1])*dy)/length2
            t=[[t,0].max,1].min
          else
            t=(horizontal ? last[1]-a[1] : last[0]-a[0])/denominator
            next unless t.between?(0,1)
          end
        else
          t=((point[0]-a[0])*dx+(point[1]-a[1])*dy)/length2
          t=[[t,0].max,1].min
        end
        target=[a[0]+t*dx,a[1]+t*dy]
        next if last && ((target[0]-last[0])*(point[0]-last[0])+(target[1]-last[1])*(point[1]-last[1])<=0)
        distance=Math.hypot(target[0]-point[0],target[1]-point[1])
        [distance,target] if distance<=2*CLEARANCE
      end
      candidates.min_by(&:first)&.last || point
    end

    def onMouseMove(flags,x,y,view)
      super
      return unless @current && !@pending
      target=clearance_point(@current)
      if target!=@current
        @current=target;@snap_reference=target;@snap_label='90 mm trimmer clearance'
        if @points.any?
          a=@points.last;Sketchup.vcb_value=MeasurementUnits.format_length_mm(Math.hypot(target[0]-a[0],target[1]-a[1]))
        end
      end
      view.invalidate
    end

    def draw(view)
      super
      level=@level || @hover_level
      return unless level
      view.drawing_color='darkorange';view.line_width=2;view.line_stipple='-'
      screen_overlay(view,GL_LINE_LOOP,@clearance_outline.map{|x,y|Geom::Point3d.new(x.mm,y.mm,level.mm)})
      view.line_stipple=''
      if @current && !FloorOutline.contains?(@clearance_outline,@current)
        view.draw_text(view.screen_coords(Geom::Point3d.new(@current[0].mm,@current[1].mm,level.mm)),'Outside trimmer clearance')
      end
    end
  end
end
