# frozen_string_literal: true
require_relative 'measurement_units'

module SolidBuildingGroupBuild
  module StairTraceWorkflow
    # Fit the tread polygons to the drawn opening. The first drawn edge is the
    # upper arrival edge; no floor geometry is changed by this tool.
    def outline_cells(outline)
      FloorOutline.validate(outline)
      poly = outline.map{|point|point.map(&:to_f)}
      poly.pop if poly.first==poly.last
      origin = poly[0]; dx = poly[1][0]-origin[0]; dy = poly[1][1]-origin[1]
      length = Math.hypot(dx,dy); axis = [dx/length,dy/length]
      normal = [-axis[1],axis[0]]
      local = poly.map { |x,y| [(x-origin[0])*axis[0]+(y-origin[1])*axis[1],(x-origin[0])*normal[0]+(y-origin[1])*normal[1]] }
      local.each_index do |i|
        a=local[i];b=local[(i+1)%local.length]
        raise ArgumentError,'Draw square or parallel stairwell edges. Angled stairwell corners are not supported yet.' if (a[0]-b[0]).abs>0.1 && (a[1]-b[1]).abs>0.1
      end
      xs=local.map(&:first).sort.each_with_object([]){|v,a|a<<v if a.empty? || (v-a.last).abs>0.1}
      ys=local.map(&:last).sort.each_with_object([]){|v,a|a<<v if a.empty? || (v-a.last).abs>0.1}
      cells=[]
      xs.each_cons(2).with_index do |(x0,x1),ix|
        ys.each_cons(2).with_index do |(y0,y1),iy|
          cells<<{rect:[x0,y0,x1,y1],grid:[ix,iy]} if FloorOutline.contains?(local,[(x0+x1)/2,(y0+y1)/2])
        end
      end
      # A wide rectangular stairwell contains two return flights; its corner
      # nearest the first click is the upper flight. Narrow rectangles are straight.
      if cells.length==1
        r=cells[0][:rect];w=r[2]-r[0];h=r[3]-r[1]
        if w>=2*StairTool::MIN_PROJECT_WIDTH && w>=1500 && h>w/2
          mid=(r[0]+r[2])/2;turn=h-w/2
          top=local[0][1]>=(r[1]+r[3])/2
          y=top ? r[1]+w/2 : r[1]+turn
          cells=top ? [
            {rect:[r[0],y,mid,r[3]],grid:[0,1]}, {rect:[r[0],r[1],mid,y],grid:[0,0]},
            {rect:[mid,r[1],r[2],y],grid:[1,0]}, {rect:[mid,y,r[2],r[3]],grid:[1,1]}
          ] : [
            {rect:[r[0],r[1],mid,y],grid:[0,0]}, {rect:[r[0],y,mid,r[3]],grid:[0,1]},
            {rect:[mid,y,r[2],r[3]],grid:[1,1]}, {rect:[mid,r[1],r[2],y],grid:[1,0]}
          ]
          return [cells.reverse,origin,axis,normal,poly]
        end
        cells[0][:direction]=[0,local[0][1]>(r[1]+r[3])/2 ? 1 : -1]
        return [cells,origin,axis,normal,poly]
      end
      cells.each do |cell|
        cell[:neighbors]=cells.select{|other| !cell.equal?(other) && (cell[:grid][0]-other[:grid][0]).abs+(cell[:grid][1]-other[:grid][1]).abs==1}
        raise ArgumentError,'The traced opening branches or is too broad to identify one stair route.' if cell[:neighbors].length>2
      end
      ends=cells.select{|cell|cell[:neighbors].length==1}
      raise ArgumentError,'Trace one continuous straight, L-shaped or U-shaped stair opening.' unless ends.length==2
      first_mid=[(local[0][0]+local[1][0])/2,(local[0][1]+local[1][1])/2]
      upper=ends.min_by{|cell| r=cell[:rect];Math.hypot((r[0]+r[2])/2-first_mid[0],(r[1]+r[3])/2-first_mid[1])}
      route=[];previous=nil;current=upper
      while current
        route<<current;following=current[:neighbors].find{|cell|!cell.equal?(previous)};previous=current;current=following
        raise ArgumentError,'The opening contains a loop rather than one stair route.' if current && route.any?{|cell|cell.equal?(current)}
      end
      raise ArgumentError,'The opening contains disconnected areas.' unless route.length==cells.length
      route.reverse!
      # A dividing-wall strip belongs to the 180-degree return, not a tiny flight.
      if route.length==5
        directions=route.each_cons(2).map{|a,b|cell_direction(a,b)}
        if directions[1]==directions[2] && directions[0]==directions[3].map{|v|-v} && directions[0]!=directions[1]
          middle=route[1..3].map{|cell|cell[:rect]}
          rect=[middle.map{|r|r[0]}.min,middle.map{|r|r[1]}.min,middle.map{|r|r[2]}.max,middle.map{|r|r[3]}.max]
          route=[route.first,{rect:rect,return_turn:true,incoming:directions[0],across:directions[1],outgoing:directions[3]},route.last]
        end
      end
      [route,origin,axis,normal,poly]
    end

    def cell_direction(a,b)
      r=a[:rect];s=b[:rect];dx=(s[0]+s[2]-r[0]-r[2])/2;dy=(s[1]+s[3]-r[1]-r[3])/2
      dx.abs>dy.abs ? [dx<0 ? -1 : 1,0] : [0,dy<0 ? -1 : 1]
    end

    def outline_settings(saved={})
      keys=%w[turn left_rail right_rail void_guard grab_rail_clearance preferred_min_riser bottom_turn bottom_turn_treatment top_turn top_turn_treatment]
      defaults=[saved.fetch('turn','Winders'),saved.fetch('left_rail','None'),saved.fetch('right_rail','None'),saved.fetch('void_guard','None'),saved.fetch('grab_rail_clearance',50.0),saved.fetch('preferred_min_riser',170.0)]
      defaults += [saved.fetch('bottom_turn','None'),saved.fetch('bottom_turn_treatment',saved.fetch('turn','Winders')),saved.fetch('top_turn','None'),saved.fetch('top_turn_treatment',saved.fetch('turn','Winders'))]
      answers=MeasurementUnits.inputbox(['Existing outline turn treatment','Left side (going upstairs)','Right side (going upstairs)','Upper opening guard','Grab rail clear gap from drawn wall edge (mm)','Preferred minimum riser (mm)','Bottom turn (going upstairs)','Bottom turn treatment','Top turn (going upstairs)','Top turn treatment'],defaults,
        ['Winders|Flat landing','None|Wall grab rail|Balustrade','None|Wall grab rail|Balustrade','None|Balustrade','','','None|Left 90°|Right 90°','Winders|Flat landing','None|Left 90°|Right 90°','Winders|Flat landing'],'Stair settings', lengths: [4,5])
      answers && saved.merge(keys.zip(answers).to_h)
    end

    def fit_outline(model,floor,values,outline)
      if values['designer_prototype'] && values['auto_fit'] && !values['_auto_solving']
        return StairDesignerPrototype.solve(model,floor,values,outline)
      end
      outline=values.fetch('route_outline_mm',outline) if values['designer_prototype']
      cells,origin,axis,normal,poly=outline_cells(outline)
      clearance=StairTool.finite(values.fetch('grab_rail_clearance',50.0),'grab rail clearance')
      raise ArgumentError,'Grab rail clearance cannot be negative.' if clearance<0
      preferred_min=StairTool.finite(values.fetch('preferred_min_riser',170.0),'preferred minimum riser')
      raise ArgumentError,'Preferred minimum riser must be between 115 and 190 mm.' unless preferred_min.between?(StairTool::MIN_RISER,StairTool::MAX_RISER)
      preferred_going=StairTool.finite(values.fetch('preferred_min_going',StairTool::MIN_GOING),'preferred minimum tread going')
      raise ArgumentError,'Preferred minimum tread going must be between 240 and 355 mm.' unless preferred_going.between?(StairTool::MIN_GOING,StairTool::MAX_GOING)
      if values['designer_prototype'] && cells.length==4 && cells[1][:grid] && !cells[1][:neighbors]
        cells[1][:return_split]=true;cells[2][:return_split]=true
      end
      if values.fetch('turn','Winders')=='Flat landing' && cells.length==4 && cells[1][:grid] && !cells[1][:neighbors]
        a=cells[1][:rect];b=cells[2][:rect]
        cells=[cells.first,{rect:[[a[0],b[0]].min,[a[1],b[1]].min,[a[2],b[2]].max,[a[3],b[3]].max],full_landing:true},cells.last]
      end
      low,high=values['upper_level_id'] ? levels(model,values['upper_level_id'],values['unit_id']).map{|l|Float(l['rl_mm'])} : [Float(values['lower_ffl']),Float(values['upper_ffl'])]
      raise ArgumentError,'Upper floor must be above the lower floor.' unless high>low
      to_world=lambda{|p|[origin[0]+axis[0]*p[0]+normal[0]*p[1],origin[1]+axis[1]*p[0]+normal[1]*p[1]]}
      flights=[];turns=[]
      cells.each_with_index do |cell,i|
        before=i>0 ? cell_direction(cells[i-1],cell) : nil
        after=i<cells.length-1 ? cell_direction(cell,cells[i+1]) : nil
        if cell[:return_turn] || (before && after && before!=after)
          turns<<i
          unless cell[:return_turn]
            cell[:incoming]=before;cell[:outgoing]=after
          end
        else
          direction=if i>0 && cells[i-1][:return_turn]
            cells[i-1][:outgoing]
          elsif i<cells.length-1 && cells[i+1][:return_turn]
            cells[i+1][:incoming]
          else
            before || after || cell[:direction]
          end
          cell[:direction]=direction
          r=cell[:rect];cell[:run]=direction[0]==0 ? r[3]-r[1] : r[2]-r[0]
          cell[:width]=direction[0]==0 ? r[2]-r[0] : r[3]-r[1]
          raise ArgumentError,'The drawn flight is narrower than 600 mm.' if cell[:width]<StairTool::MIN_PROJECT_WIDTH-0.1
          flights<<i
        end
      end
      # Adjacent straight grid cells must be joined before fitting, otherwise
      # grid cuts would count as extra flights and produce artificial risers.
      while (pair=flights.each_cons(2).find{|a,b| b==a+1 && cells[a][:direction]==cells[b][:direction] && cells[a][:width]==cells[b][:width]})
        a,b=pair
        first=cells[a];second=cells[b]
        r=first[:rect];s=second[:rect]
        first[:rect]=[[r[0],s[0]].min,[r[1],s[1]].min,[r[2],s[2]].max,[r[3],s[3]].max]
        first[:run]+=second[:run]
        cells.delete_at(b)
        flights=flights.reject{|i|i==b}.map{|i|i>b ? i-1 : i}
        turns=turns.map{|i|i>b ? i-1 : i}
      end
      if values['designer_prototype']
        extension=StairTool.finite(values.fetch('lower_extension_mm',0),'lower flight extension')
        raise ArgumentError,'Lower flight extension cannot be negative.' if extension<0
        first=cells.first
        raise ArgumentError,'The lower end must be a straight flight before adding its extension.' unless first[:direction]
        direction=first[:direction];axis_index=direction[0]==0 ? 1 : 0
        edge=direction[axis_index]>0 ? axis_index : axis_index+2
        first[:rect][edge]-=direction[axis_index]*extension
        first[:run]+=extension
        loops=FloorOutline.union_loops(cells.map{|cell|FloorOutline.validate(rectangle(*cell[:rect]))})
        raise ArgumentError,'The stair route must form one continuous footprint.' unless loops.length==1
        poly=FloorOutline.validate(loops.first.map(&to_world))
      end
      ends=%w[bottom top].select{|end_name|values.fetch("#{end_name}_turn",'None')!='None'}
      unless ends.empty?
        raise ArgumentError,'End turns currently require one straight traced flight. Keep existing L and U turns in their traced outlines.' unless values['designer_prototype'] || (cells.length==1 && turns.empty?)
        added={}
        ends.each do |end_name|
          flight=end_name=='bottom' ? cells.first : cells.last
          raise ArgumentError,'An added end turn must adjoin a straight flight.' unless flight[:direction]
          side=values["#{end_name}_turn"]
          treatment=values.fetch("#{end_name}_turn_treatment",values.fetch('turn','Winders'))
          raise ArgumentError,'Choose None, Left 90° or Right 90° for each end turn.' unless ['Left 90°','Right 90°'].include?(side)
          raise ArgumentError,'Choose Winders or Flat landing for each end turn.' unless ['Winders','Flat landing'].include?(treatment)
          width=flight[:width]
          depth=values['designer_prototype'] ? StairTool.finite(values.fetch("#{end_name}_turn_depth_mm",width),'turn length') : width
          raise ArgumentError,'Turn length must be at least 240 mm.' if depth<StairTool::MIN_GOING
          raise ArgumentError,'The traced footprint is too short for the selected end turns and a straight flight.' unless flight[:run]>depth+StairTool::MIN_GOING
          direction=flight[:direction];axis_index=direction[0]==0 ? 1 : 0
          positive=direction[axis_index]>0
          upper=(end_name=='top')==positive
          rect=flight[:rect].dup
          if upper
            cut=rect[axis_index+2]-depth
            rect[axis_index]=cut
            flight[:rect][axis_index+2]=cut
          else
            cut=rect[axis_index]+depth
            rect[axis_index+2]=cut
            flight[:rect][axis_index]=cut
          end
          flight[:run]-=depth
          rotated=side=='Left 90°' ? [-direction[1],direction[0]] : [direction[1],-direction[0]]
          incoming=end_name=='top' ? direction : rotated.map{|v|-v}
          outgoing=end_name=='top' ? rotated : direction
          winders=values['designer_prototype'] ? Integer(values.fetch('quarter_winders',3)) : 3
          raise ArgumentError,'Choose 2 or 3 winders for a quarter turn.' unless [2,3].include?(winders)
          added[end_name]={rect:rect,incoming:incoming,outgoing:outgoing,width:depth,end_turn:true,turn_steps:treatment=='Flat landing' ? 1 : winders}
        end
        cells=[added['bottom'],*cells,added['top']].compact
        flights=cells.each_index.select{|i|cells[i][:direction]}
        turns=cells.each_index.reject{|i|flights.include?(i)}
      end
      per_turn=values.fetch('turn','Winders')=='Flat landing' ? 1 : (turns.length==1 ? 3 : 2)
      if values['designer_prototype']
        quarter=Integer(values.fetch('quarter_winders',3));half=Integer(values.fetch('half_winders',4))
        raise ArgumentError,'Quarter turns need 2 or 3 winders; half turns need 4 or 6.' unless [2,3].include?(quarter) && [4,6].include?(half)
        turns.each do |i|
          cell=cells[i]
          cell[:turn_steps] ||= values.fetch('turn','Winders')=='Flat landing' ? 1 : cell[:return_turn] ? half : cell[:return_split] ? half/2 : quarter
        end
      end
      turning_steps=turns.sum{|i|cells[i][:turn_steps] || (cells[i][:return_turn] ? (values.fetch('turn','Winders')=='Flat landing' ? 1 : 4) : per_turn)}
      return {cells:cells,flights:flights,turning_steps:turning_steps,low:low,high:high} if values['_dimensions_only']
      fit=nil
      min_count=((high-low)/StairTool::MAX_RISER).ceil
      max_count=((high-low)/preferred_min).floor
      (min_count..max_count).each do |count|
        rise=(high-low)/count
        minimum=[preferred_going,StairTool::MIN_2R_G-2*rise].max
        maximum=[StairTool::MAX_GOING,StairTool::MAX_2R_G-2*rise].min
        ranges=flights.map do |i|
          run=cells[i][:run]
          ([1,(run/maximum).ceil].max..[17,(run/minimum).floor].min).to_a
        end
        combinations=ranges.reduce([[]]){|rows,range|rows.flat_map{|row|range.map{|n|row+[n]}}}
        candidate=combinations.select{|counts|counts.sum+turning_steps==count-1}.min_by do |counts|
          goings=counts.each_with_index.map{|n,j|cells[flights[j]][:run]/n}
          goings.max-goings.min
        end
        if candidate
          fit=[count,rise,candidate];break
        end
      end
      unless fit
        message=ends.empty? ? 'The traced opening cannot fit the floor rise with the current riser and going limits.' : 'The selected end turns leave a straight run that cannot fit the floor rise within the current riser and going limits.'
        raise ArgumentError,"#{message} No stair or opening has been changed."
      end
      count,rise,counts=fit;flights.each_with_index{|i,j|cells[i][:treads]=counts[j]}
      steps=[];rails=[[],[]];index=0
      cells.each do |cell|
        r=cell[:rect]
        if cell[:direction]
          direction=cell[:direction];n=cell[:treads]
          start=direction[0]==0 ? [(r[0]+r[2])/2,direction[1]>0 ? r[1] : r[3]] : [direction[0]>0 ? r[0] : r[2],(r[1]+r[3])/2]
          left=[-direction[1],direction[0]];width=cell[:width]
          (0...n).each do |j|
            a=[start[0]+direction[0]*cell[:run]*j/n,start[1]+direction[1]*cell[:run]*j/n]
            b=[start[0]+direction[0]*cell[:run]*(j+1)/n,start[1]+direction[1]*cell[:run]*(j+1)/n]
            vertices=[a,b].flat_map{|point|[-1,1].map{|sign|[point[0]+left[0]*width/2*sign,point[1]+left[1]*width/2*sign]}}
            index+=1;steps<<{'index'=>index,'poly'=>[vertices[0],vertices[1],vertices[3],vertices[2]].map(&to_world),'kind'=>'Tread','top'=>low+index*rise}
          end
          finish=[start[0]+direction[0]*cell[:run],start[1]+direction[1]*cell[:run]]
          [1,-1].each_with_index do |sign,j|
            a=to_world.call([start[0]+left[0]*width/2*sign,start[1]+left[1]*width/2*sign])+[low+(index-n+1)*rise]
            b=to_world.call([finish[0]+left[0]*width/2*sign,finish[1]+left[1]*width/2*sign])+[low+(index+1)*rise]
            rails[j]<<[a,b]
          end
        else
          per_turn=cell[:turn_steps] || (values.fetch('turn','Winders')=='Flat landing' ? 1 : (turns.length==1 ? 3 : 2))
          incoming=cell[:incoming];outgoing=cell[:outgoing]
          if cell[:full_landing]
            index+=1;steps<<{'index'=>index,'poly'=>rectangle(*r).map(&to_world),'kind'=>'Landing','top'=>low+index*rise}
            near=incoming[1]>0 ? r[1] : r[3];far=incoming[1]>0 ? r[3] : r[1]
            rails[0]<<[[r[0],near],[r[0],far],[r[2],far],[r[2],near]].map{|point|to_world.call(point)+[low+index*rise]}
            next
          end
          if cell[:return_turn]
            incoming=cell[:incoming];across=cell[:across]
            project=lambda{|p|[p[0]*incoming[0]+p[1]*incoming[1],p[0]*across[0]+p[1]*across[1]]}
            unproject=lambda{|p|[p[0]*incoming[0]+p[1]*across[0],p[0]*incoming[1]+p[1]*across[1]]}
            corners=rectangle(*r).map(&project)
            u0,u1=corners.map(&:first).minmax;v0,v1=corners.map(&:last).minmax
            entry_inner=rectangle(*cells[cells.index(cell)-1][:rect]).map(&project).map(&:last).max
            exit_inner=rectangle(*cells[cells.index(cell)+1][:rect]).map(&project).map(&:last).min
            hub=unproject.call([u0,(entry_inner+exit_inner)/2])
            outer=[[u0,v0],[u1,v0],[u1,v1],[u0,v1]].map(&unproject)
            n=cell[:turn_steps] || (values.fetch('turn','Winders')=='Flat landing' ? 1 : 4)
            lengths=outer.each_cons(2).map{|a,b|Math.hypot(b[0]-a[0],b[1]-a[1])}
            cumulative=[0.0];lengths.each{|length|cumulative<<cumulative.last+length};total=cumulative.last
            point_at=lambda do |distance|
              k=lengths.each_index.find{|j|distance<=cumulative[j+1]+0.001} || lengths.length-1
              t=(distance-cumulative[k])/lengths[k]
              [outer[k][0]+(outer[k+1][0]-outer[k][0])*t,outer[k][1]+(outer[k+1][1]-outer[k][1])*t]
            end
            n.times do |j|
              a=total*j/n;b=total*(j+1)/n
              part=n==1 ? rectangle(*r) : [hub,point_at.call(a)]+(1...outer.length-1).select{|k|cumulative[k]>a+0.01 && cumulative[k]<b-0.01}.map{|k|outer[k]}+[point_at.call(b)]
              index+=1;steps<<{'index'=>index,'poly'=>part.map(&to_world),'kind'=>n==1 ? 'Landing' : 'Winder','top'=>low+index*rise}
            end
            cross=incoming[0]*across[1]-incoming[1]*across[0]
            rails[cross>0 ? 1 : 0]<<outer.each_with_index.map{|p,j|to_world.call(p)+[low+(index-n+1+(n-1)*cumulative[j]/total)*rise]}
            next
          end
          # Inner corner joins the arrival-side corner and departure-side corner.
          hub=[outgoing[0]>0 ? r[2] : outgoing[0]<0 ? r[0] : incoming[0]>0 ? r[0] : r[2],
               outgoing[1]>0 ? r[3] : outgoing[1]<0 ? r[1] : incoming[1]>0 ? r[1] : r[3]]
          corners=rectangle(*r)
          entry=corners.find{|p|(p[0]-hub[0]).abs>0.1 && (p[1]-hub[1]).abs<0.1}
          other=corners.find{|p|(p[0]-hub[0]).abs<0.1 && (p[1]-hub[1]).abs>0.1}
          diagonal=corners.find{|p|(p[0]-hub[0]).abs>0.1 && (p[1]-hub[1]).abs>0.1}
          # Choose the outer starting corner on the incoming edge.
          boundary=incoming[0]==0 ? (incoming[1]>0 ? r[1] : r[3]) : (incoming[0]>0 ? r[0] : r[2])
          entry,other=other,entry unless (incoming[0]==0 ? entry[1] : entry[0])==boundary
          outer=[entry,diagonal,other]
          if per_turn==1
            index+=1;steps<<{'index'=>index,'poly'=>corners.map(&to_world),'kind'=>'Landing','top'=>low+index*rise}
          else
            if values['designer_prototype']
              start_angle=Math.atan2(entry[1]-hub[1],entry[0]-hub[0])
              angle=Math.atan2((entry[0]-hub[0])*(other[1]-hub[1])-(entry[1]-hub[1])*(other[0]-hub[0]),(entry[0]-hub[0])*(other[0]-hub[0])+(entry[1]-hub[1])*(other[1]-hub[1]))
              diagonal_angle=Math.atan2((entry[0]-hub[0])*(diagonal[1]-hub[1])-(entry[1]-hub[1])*(diagonal[0]-hub[0]),(entry[0]-hub[0])*(diagonal[0]-hub[0])+(entry[1]-hub[1])*(diagonal[1]-hub[1]))
              corner=diagonal_angle/angle;total=1.0
              point_at=lambda do |fraction|
                direction=[Math.cos(start_angle+angle*fraction),Math.sin(start_angle+angle*fraction)]
                intersections=outer.each_cons(2).filter_map do |a,b|
                  edge=[b[0]-a[0],b[1]-a[1]];delta=[a[0]-hub[0],a[1]-hub[1]]
                  den=direction[0]*edge[1]-direction[1]*edge[0]
                  next if den.abs<0.000001
                  distance=(delta[0]*edge[1]-delta[1]*edge[0])/den
                  t=(delta[0]*direction[1]-delta[1]*direction[0])/den
                  [distance,[hub[0]+direction[0]*distance,hub[1]+direction[1]*distance]] if distance>=-0.01 && t.between?(-0.000001,1.000001)
                end
                raise ArgumentError,'The winder fan could not meet its turning boundary.' if intersections.empty?
                intersections.min_by(&:first).last
              end
            else
              lengths=outer.each_cons(2).map{|a,b|Math.hypot(b[0]-a[0],b[1]-a[1])};total=lengths.sum;corner=lengths[0]
              point_at=lambda do |distance|
                if distance<=lengths[0]
                  t=distance/lengths[0];[entry[0]+(diagonal[0]-entry[0])*t,entry[1]+(diagonal[1]-entry[1])*t]
                else
                  t=(distance-lengths[0])/lengths[1];[diagonal[0]+(other[0]-diagonal[0])*t,diagonal[1]+(other[1]-diagonal[1])*t]
                end
              end
            end
            (0...per_turn).each do |j|
              a=total*j/per_turn;b=total*(j+1)/per_turn;part=[hub,point_at.call(a)]
              part<<diagonal if a<corner-0.000001 && b>corner+0.000001
              part<<point_at.call(b);index+=1
              steps<<{'index'=>index,'poly'=>FloorOutline.validate(part.map(&to_world)),'kind'=>'Winder','top'=>low+index*rise}
            end
          end
          path=outer.each_with_index.map{|p,j|to_world.call(p)+[low+(index-per_turn+1+per_turn*j/2.0)*rise]}
          cross=incoming[0]*outgoing[1]-incoming[1]*outgoing[0]
          rails[cross>0 ? 1 : 0]<<path
        end
      end
      last=cells.last;r=last[:rect];direction=last[:direction] || last[:outgoing];width=last[:width]
      steps.each{|step|step['poly']=FloorOutline.validate(step['poly'])}
      exit_local=direction[0]==0 ? [(r[0]+r[2])/2,direction[1]>0 ? r[3] : r[1]] : [direction[0]>0 ? r[2] : r[0],(r[1]+r[3])/2]
      exit=to_world.call(exit_local);up=[axis[0]*direction[0]+normal[0]*direction[1],axis[1]*direction[0]+normal[1]*direction[1]]
      side=[-up[1],up[0]]
      arrival=[-1,1].map{|s|[exit[0]+side[0]*width/2*s,exit[1]+side[1]*width/2*s]}
      arrival=[arrival[0],arrival[1],arrival[1].zip(up).map{|a,b|a+b*1000},arrival[0].zip(up).map{|a,b|a+b*1000}]
      id,void=floor ? opening(floor) : ['manual',poly]
      raise ArgumentError,'Trace the saved opening: the drawn outline extends outside it.' if floor && !values['designer_prototype'] && outside_area(poly,void)>0.1
      stringer_paths=[]
      rails=rails.each_with_index.map do |paths,side_index|
        next [] if paths.empty?
        joined=[]
        paths.each do |path|
          path.each{|point|joined<<point unless joined.last==point}
        end
        stringer_paths<<joined.map(&:dup)
        if values[side_index==0 ? 'left_rail' : 'right_rail']=='Wall grab rail'
          # Clear gap plus half the 40 mm rail gives the centreline offset.
          amount=clearance+20.0;sign=side_index==0 ? -1.0 : 1.0
          segments=joined.each_cons(2).map do |a,b|
            dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
            length>0.01 ? [-dy/length*sign,dx/length*sign] : nil
          end
          joined=joined.each_with_index.map do |point,i|
            before=i>0 ? segments[0...i].reverse.find{|n|n} : nil
            after=segments[i..]&.find{|n|n}
            n=before || after
            if before && after
              sum=[before[0]+after[0],before[1]+after[1]];den=1+before[0]*after[0]+before[1]*after[1]
              offset=den>0.001 ? sum.map{|v|v*amount/den} : n.map{|v|v*amount}
            else
              offset=n.map{|v|v*amount}
            end
            [point[0]+offset[0],point[1]+offset[1],point[2]]
          end
        end
        [joined]
      end
      result=values.merge('workflow'=>'outline','grab_rail_clearance'=>clearance,'preferred_min_riser'=>preferred_min,'preferred_min_going'=>preferred_going,'drawn_outline'=>poly,'steps'=>steps,'rise'=>rise,'risers'=>count,'width'=>width,
        'going'=>flights.map{|i|cells[i][:run]/cells[i][:treads]}.min,'layout'=>turns.empty? ? 'Straight' : cells.any?{|cell|cell[:full_landing] || cell[:return_turn]} || turns.length>1 ? 'Return' : 'L turn',
        'stringer_paths'=>stringer_paths,'rail_paths'=>rails.flatten(1),'rail_sides'=>rails.each_with_index.flat_map{|paths,i|Array.new(paths.length,i)},'arrival'=>FloorOutline.validate(arrival),
        'exit'=>exit,'origin_mm'=>poly.first,'up_vector'=>up,'lower_ffl'=>low,'upper_ffl'=>high,'host_floor_pid'=>floor&.persistent_id,
        'opening_id'=>id,'opening_outline'=>void,'validation_status'=>'Architectural preview; turning steps and clearances require review')
      result['route_outline_mm']=outline.map(&:dup) if values['designer_prototype']
      if floor
        lower,_upper=levels(model,values['upper_level_id'],values['unit_id']);result['lower_level_id']=lower['id']
        data=StairTool.floor_data(floor);host=world_outline(floor,data['outline_mm'] || FloorOutline.rect(data.fetch('footprint')))
        if values['designer_prototype']
          underside=StairTool.floor_bottom(floor,data)
          steps.each do |step|
            covered=FloorOutline.clip(FloorOutline.triangles(step['poly']),FloorOutline.triangles(host))
            blocked=FloorOutline.subtract(covered,FloorOutline.triangles(void)).sum{|part|FloorOutline.area(part).abs}
            next if blocked<=0.1
            clearance=underside-step['top']
            raise ArgumentError,"Step #{step['index']} has #{clearance.round} mm headroom below the floor; the current minimum is #{StairTool::MIN_HEADROOM.round} mm. Revise the route or opening." if clearance<StairTool::MIN_HEADROOM
          end
        end
        raise ArgumentError,'The upper arrival is outside the floor or overlaps its opening. Start tracing at the upper arrival edge.' if outside_area(result['arrival'],host)>0.1 || FloorOutline.clip(FloorOutline.triangles(result['arrival']),FloorOutline.triangles(void)).sum{|p|FloorOutline.area(p).abs}>0.1
      end
      result
    end

    class OutlineDraw
      def initialize(model,floor,values,replacing=nil)
        @model,@floor,@values,@replacing=model,floor,values,replacing;@points=[];@input=Sketchup::InputPoint.new;@anchor=Sketchup::InputPoint.new
        @z=values['upper_level_id'] ? StairTraceWorkflow.levels(model,values['upper_level_id'])[1]['rl_mm'].to_f : values['upper_ffl'].to_f
      end
      def activate
        Sketchup.status_text='Trace the existing stairwell opening, starting with the upstairs arrival edge. Enter finishes; Shift locks direction.'
      end
      def onMouseMove(_flags,x,y,view)
        @points.empty? ? @input.pick(view,x,y) : @input.pick(view,x,y,@anchor)
        @point=@input.valid? ? [@input.position.x.to_mm,@input.position.y.to_mm] : nil
        if @point && @floor
          corners=StairTraceWorkflow.opening(@floor)[1]
          snap=corners.min_by{|px,py|screen=view.screen_coords([px.mm,py.mm,@z.mm]);Math.hypot(screen.x-x,screen.y-y)}
          screen=view.screen_coords([snap[0].mm,snap[1].mm,@z.mm]);@point=snap.dup if Math.hypot(screen.x-x,screen.y-y)<=12
        end
        view.tooltip=@input.tooltip;view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view);return unless @point
        return finish if @points.length>=3 && Math.hypot(@point[0]-@points.first[0],@point[1]-@points.first[1])<1
        return if @points.last && Math.hypot(@point[0]-@points.last[0],@point[1]-@points.last[1])<1
        @points<<@point.dup;@anchor=Sketchup::InputPoint.new([@point[0].mm,@point[1].mm,@z.mm]);view.invalidate
      end
      def finish
        FloorOutline.validate(@points);outline=@points.map(&:dup)
        values=StairTraceWorkflow.outline_settings(@values)
        return unless values
        @preview=StairTraceWorkflow.fit_outline(@model,@floor,values,outline)
        @model.active_view.invalidate
        StairTraceWorkflow.create(@model,@floor,@preview,replacing:@replacing)
        @model.select_tool(nil)
      rescue StandardError=>e
        UI.messagebox("SBG stairs: #{e.message}")
      end
      def draw(view)
        @input.draw(view) if @input.valid?
        points=@points.dup;points<<@point if @point
        view.drawing_color='red';view.line_width=3
        view.draw(GL_LINE_STRIP,points.map{|x,y|[x.mm,y.mm,@z.mm]}) if points.length>=2
        if points.length>=3
          view.line_stipple='-';view.draw(GL_LINES,[points.last,points.first].map{|x,y|[x.mm,y.mm,@z.mm]});view.line_stipple=''
        end
        if @preview
          view.drawing_color='magenta';@preview['steps'].each{|step|view.draw(GL_LINE_LOOP,step['poly'].map{|x,y|[x.mm,y.mm,@z.mm]})}
        end
      end
      def onKeyDown(key,_repeat,_flags,view)
        return finish if key==13
        view.lock_inference(@anchor,@input) if key==CONSTRAIN_MODIFIER_KEY && !@points.empty? && @input.valid?
        @points.pop if key==8;view.invalidate
      end
      def onKeyUp(key,_repeat,_flags,view);view.lock_inference if key==CONSTRAIN_MODIFIER_KEY;end
      def onCancel(_reason,view);view.lock_inference;@model.select_tool(nil);end
      def deactivate(view);view.lock_inference;view.invalidate;end
    end
  end
end
