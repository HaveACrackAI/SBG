# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Input adapter only: the existing footprint solver still builds every stair.
  module StairArrowWorkflow
    extend self

    def line_interval(boundary,point,direction)
      dx,dy=direction;nx,ny=-dy,dx
      hits=boundary.each_index.filter_map do |i|
        a=boundary[i];b=boundary[(i+1)%boundary.length]
        u=(a[0]-point[0])*nx+(a[1]-point[1])*ny
        v=(b[0]-point[0])*nx+(b[1]-point[1])*ny
        next if (u>0)==(v>0)
        t=u/(u-v)
        (a[0]+t*(b[0]-a[0])-point[0])*dx+(a[1]+t*(b[1]-a[1])-point[1])*dy
      end.sort
      hits.each_slice(2).find{|lo,hi|hi && lo<=0.1 && hi>=-0.1}
    end

    def sections(opening,route)
      boundary=FloorOutline.validate(opening)
      outline(route,StairTool::MIN_PROJECT_WIDTH)
      route.each_cons(2).with_index.map do |(a,b),index|
        dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy);dx/=length;dy/=length
        normal=[-dy,dx]
        breaks=([0.0,1.0]+boundary.map{|x,y|((x-a[0])*dx+(y-a[1])*dy)/length}.select{|t|t.between?(0,1)}).sort.each_with_object([]){|t,list|list<<t if list.empty? || (t-list.last)*length>0.1}
        fractions=[0.5,0.25,0.75,0.1]+breaks.each_cons(2).map{|lo,hi|(lo+hi)/2}
        samples=fractions.filter_map do |fraction|
          mid=[a[0]+fraction*(b[0]-a[0]),a[1]+fraction*(b[1]-a[1])]
          interval=line_interval(boundary,mid,normal)
          [interval[1]-interval[0],mid,interval] if interval
        end
        sample=samples.min_by(&:first)
        raise ArgumentError,'Follow each arrow flight through the saved opening.' unless sample
        span,mid,interval=sample;lo,hi=interval
        parallel=route.each_cons(2).with_index.filter_map do |(p,q),j|
          x=q[0]-p[0];y=q[1]-p[1];run=Math.hypot(x,y)
          next if ((x*dx+y*dy)/run).abs<0.98
          t=((mid[0]-p[0])*dx+(mid[1]-p[1])*dy)/(x*dx+y*dy)
          across=(p[0]+t*x-mid[0])*normal[0]+(p[1]+t*y-mid[1])*normal[1]
          [across,j] if t.between?(0,1) && across>=lo-0.1 && across<=hi+0.1
        end.sort_by(&:first)
        {mid:mid,direction:[dx,dy],normal:normal,lo:lo,hi:hi,span:span,parallel:parallel,index:index}
      end
    end

    def inferred_width(opening,route)
      sections(opening,route).map do |section|
        n=section[:parallel].length
        n>1 ? [section[:span]/n,1000.0].min : section[:span]
      end.min.round(3)
    end

    def fitted_route(opening,route,width)
      width=StairTool.finite(width,'stair width')
      lines=sections(opening,route)
      lines.each_with_index do |line,i|
        lo,hi=line.values_at(:lo,:hi);parallel=line[:parallel]
        raise ArgumentError,'The selected stair width exceeds the opening flight.' if width>line[:span]/[parallel.length,1].max+0.1
        if parallel.length>1
          rank=parallel.index{|_across,j|j==i}
          raise ArgumentError,'Cannot identify this flight in the opening.' unless rank
          across=lo+width/2+rank*(hi-lo-width)/(parallel.length-1)
        else
          across=(lo+hi)/2
          if i>0 && i<lines.length-1 && line[:span]>=2*width
            before=lines[i-1][:direction];after=lines[i+1][:direction]
            across=lo.abs<hi.abs ? lo+width/2 : hi-width/2 if before.zip(after).sum{|a,b|a*b}<-0.98
          end
        end
        line[:centre]=line[:mid].zip(line[:normal]).map{|value,normal|value+normal*across}
      end
      boundary=FloorOutline.validate(opening)
      first=lines.first;last=lines.last
      entry=line_interval(boundary,first[:centre],first[:direction])
      exit_interval=line_interval(boundary,last[:centre],last[:direction])
      raise ArgumentError,'Cannot locate the stair arrival or exit at this opening.' unless entry && exit_interval
      points=[first[:centre].zip(first[:direction]).map{|value,d|value+entry[0]*d}]
      lines.each_cons(2) do |a,b|
        dx=b[:centre][0]-a[:centre][0];dy=b[:centre][1]-a[:centre][1]
        u=a[:direction];v=b[:direction];den=u[0]*v[1]-u[1]*v[0]
        t=(dx*v[1]-dy*v[0])/den
        points<<[a[:centre][0]+t*u[0],a[:centre][1]+t*u[1]]
      end
      points<<last[:centre].zip(last[:direction]).map{|value,d|value+exit_interval[1]*d}
      points.each_cons(2).zip(route.each_cons(2)).each do |(a,b),(p,q)|
        raise ArgumentError,'The opening cannot fit these turns in the arrow direction.' unless (b[0]-a[0])*(q[0]-p[0])+(b[1]-a[1])*(q[1]-p[1])>0
      end
      outline(points,width)
      points
    end

    def outline(route, width)
      width=StairTool.finite(width,'stair width')
      raise ArgumentError,'Stair width must be at least 600 mm.' if width<StairTool::MIN_PROJECT_WIDTH
      raise ArgumentError,'Click the TOP, each turn, and the BOTTOM of the stair arrow.' unless route.is_a?(Array) && route.length>=2
      points=route.map do |point|
        raise ArgumentError,'Each arrow point needs two coordinates.' unless point.is_a?(Array) && point.length==2
        point.map{|value|StairTool.finite(value,'arrow coordinate')}
      end
      origin=points.first
      dx,dy=points[1].zip(origin).map{|a,b|a-b};length=Math.hypot(dx,dy)
      raise ArgumentError,'Arrow segments must be at least 100 mm long.' if length<100
      ux,uy=dx/length,dy/length
      local=points.map{|x,y|x-=origin[0];y-=origin[1];[x*ux+y*uy,-x*uy+y*ux]}
      directions=[]
      local.each_cons(2) do |a,b|
        x,y=b.zip(a).map{|v,w|v-w}
        raise ArgumentError,'Arrow segments must be at least 100 mm long.' if Math.hypot(x,y)<100
        raise ArgumentError,'Use square turns aligned with the first arrow segment.' if [x.abs,y.abs].min>0.1
        direction=x.abs>y.abs ? [x<=>0,0] : [0,y<=>0]
        b[direction[0]==0 ? 0 : 1]=a[direction[0]==0 ? 0 : 1]
        if directions.last
          dot=direction.zip(directions.last).sum{|v,w|v*w}
          raise ArgumentError,'Click only at turns; do not reverse or add points along the same flight.' unless dot==0
        end
        directions<<direction
      end
      # Non-neighbouring flight strips must not touch or merge into a shortcut.
      half=width/2.0
      rectangles=local.each_cons(2).map do |a,b|
        a[0].round(3)==b[0].round(3) ? [a[0]-half,[a[1],b[1]].min,a[0]+half,[a[1],b[1]].max] : [[a[0],b[0]].min,a[1]-half,[a[0],b[0]].max,a[1]+half]
      end
      rectangles.each_with_index do |a,i|
        rectangles.each_with_index do |b,j|
          next if j<=i+1
          overlap_x=[a[2],b[2]].min-[a[0],b[0]].max
          overlap_y=[a[3],b[3]].min-[a[1],b[1]].max
          return_pair=j==i+2 && directions[i].zip(directions[j]).sum{|v,w|v*w}==-1
          next if return_pair && [overlap_x,overlap_y].min.abs<=0.1
          raise ArgumentError,'The arrow crosses itself or its flights are too close for this width.' if overlap_x>=-0.1 && overlap_y>=-0.1
        end
      end
      rectangles+=local[1...-1].map{|x,y|[x-half,y-half,x+half,y+half]}
      parts=[]
      rectangles.each do |x0,y0,x1,y1|
        polygon=[[x0,y0],[x1,y0],[x1,y1],[x0,y1]]
        parts.concat(FloorOutline.subtract(FloorOutline.triangles(polygon),parts))
      end
      loops=FloorOutline.union_loops(parts)
      raise ArgumentError,'This arrow does not make one unambiguous stair footprint.' unless loops.length==1
      polygon=FloorOutline.validate(loops.first)
      edge=polygon.each_index.min_by do |i|
        a=polygon[i];b=polygon[(i+1)%polygon.length]
        (a[0].abs+b[0].abs)+(a[1]+b[1]).abs
      end
      polygon=polygon.rotate(edge)
      a,b=polygon[0,2]
      touching_return=points.length==4 && polygon.length==4 && directions[0].zip(directions[2]).sum{|v,w|v*w}==-1 && ((a[1]-b[1]).abs-2*width).abs<0.1
      if touching_return && a[1].abs>b[1].abs
        polygon=[b,a]+polygon[2..].reverse
        a,b=polygon[0,2]
      end
      unless a[0].abs<0.1 && b[0].abs<0.1 && (touching_return || ((a[1]+b[1]).abs<0.1 && ((a[1]-b[1]).abs-width).abs<0.1))
        raise ArgumentError,'The first turn is too close to the TOP for this stair width.'
      end
      polygon=polygon.map{|x,y|[origin[0]+x*ux-y*uy,origin[1]+x*uy+y*ux]}
      cells=StairTraceWorkflow.outline_cells(polygon).first
      if points.length==2 && cells.length!=1
        raise ArgumentError,'This width makes the existing solver read a return stair. Use a narrower straight flight.'
      end
      if touching_return && cells.length==1
        raise ArgumentError,'The existing solver cannot resolve this narrow touching return. Allow a centre gap or revise the route.'
      end
      polygon
    end

    class Draw < StairTraceWorkflow::OutlineDraw
      def activate
        Sketchup.status_text='Stairs: follow the rough arrow from TOP through each turn to BOTTOM. The opening fits the flights. Enter previews; Backspace undoes; Esc cancels.'
      end

      def onMouseMove(flags,x,y,view)
        super
        return unless @point && @points.length>=2
        a,b=@points[0,2];dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
        return if length<1
        ux,uy=dx/length,dy/length
        x=@point[0]-@points.last[0];y=@point[1]-@points.last[1]
        along=x*ux+y*uy;across=-x*uy+y*ux
        along.abs>across.abs ? across=0 : along=0
        @point=[@points.last[0]+along*ux-across*uy,@points.last[1]+along*uy+across*ux]
      end

      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        return unless @point
        return if @points.last && Math.hypot(@point[0]-@points.last[0],@point[1]-@points.last[1])<1
        @points<<@point.dup
        @anchor=Sketchup::InputPoint.new([@point[0].mm,@point[1].mm,@z.mm])
        view.invalidate
      end

      def onKeyDown(key,repeat,flags,view)
        super
        if key==8
          @anchor=@points.empty? ? Sketchup::InputPoint.new : Sketchup::InputPoint.new([@points.last[0].mm,@points.last[1].mm,@z.mm])
        end
      end

      def draw(view)
        @input.draw(view) if @input.valid?
        points=@points.dup;points<<@point if @point && @point!=points.last
        view.drawing_color='magenta';view.line_width=3
        view.draw(GL_LINE_STRIP,points.map{|x,y|[x.mm,y.mm,@z.mm]}) if points.length>=2
        if points.length>=2
          a,b=points[-2,2];dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
          if length>1
            dx/=length;dy/=length
            [-1,1].each{|side|view.draw(GL_LINES,[[b[0].mm,b[1].mm,@z.mm],[(b[0]-dx*180-dy*side*80).mm,(b[1]-dy*180+dx*side*80).mm,@z.mm]])}
          end
        end
        if @floor
          view.drawing_color='cyan'
          view.draw(GL_LINE_LOOP,StairTraceWorkflow.opening(@floor)[1].map{|x,y|[x.mm,y.mm,@z.mm]})
        end
        view.draw_text([20,45],'Rough route: TOP → turns → BOTTOM (DOWN). Enter: preview  Backspace: undo  Esc: cancel',color:'black',size:12)
      end

      def finish
        saved=@values.reject{|key,_value|%w[route_outline_mm drawn_outline].include?(key)}
        width=@floor ? StairArrowWorkflow.inferred_width(StairTraceWorkflow.opening(@floor)[1],@points) : saved.fetch('arrow_width_mm',saved.fetch('width',1000.0))
        values=StairDesignerPrototype.settings(@model,@floor,saved.merge('arrow_route_mm'=>@points.map(&:dup),'arrow_width_mm'=>width))
        StairDesignerPrototype.preview(@model,@floor,values,@replacing) if values
      rescue StandardError=>error
        UI.messagebox("SBG Stair Designer: #{error.message}")
      end
    end
  end
end
