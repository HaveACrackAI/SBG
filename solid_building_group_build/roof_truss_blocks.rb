# frozen_string_literal: true
require 'json'
require_relative 'roof_measured_sections'
require_relative 'roof_upper_setout'
require_relative 'roof_upper_support'

# Truss arrangement only: section geometry and existing member builders share one owner.
module SolidBuildingGroupBuild
  module RoofTrussBlocks
  extend self
  class PhysicalProfileBoundaryError < RuntimeError;end

  def inside?(x,y,polygon)
    SolidBuildingGroupBuild::CompoundRoof.point_in_polygon_mm?(Geom::Point3d.new(x.mm,y.mm,polygon.first[2].mm),polygon.map{|p|Geom::Point3d.new(p.map(&:mm))})
  end

  def rectangles(polygon,axis)
    xs=polygon.map{|p|p[0].round(1)}.uniq.sort
    ys=polygon.map{|p|p[1].round(1)}.uniq.sort
    primary,secondary=axis==0 ? [xs,ys] : [ys,xs]
    result=[]
    primary.each_cons(2) do |a,b|
      runs=[];first=nil
      secondary.each_cons(2).with_index do |(c,d),i|
        x,y=axis==0 ? [(a+b)/2,(c+d)/2] : [(c+d)/2,(a+b)/2]
        occupied=inside?(x,y,polygon)
        first ||= c if occupied
        if first && (!occupied || i==secondary.length-2)
          runs<<[first,occupied ? d : c];first=nil
        end
      end
      runs.each do |c,d|
        low,high=axis==0 ? [[a,c],[b,d]] : [[c,a],[d,b]]
        previous=result.find{|r| (r[:max][axis]-a).abs<0.1 && (r[:min][1-axis]-c).abs<0.1 && (r[:max][1-axis]-d).abs<0.1}
        previous ? previous[:max][axis]=b : result<<{min:low,max:high}
      end
    end
    result
  end

  # Peel the largest occupied rectangle; never cut a chosen block into slabs.
  def largest_rectangles(polygon)
    xs=polygon.map{|p|p[0].round(1)}.uniq.sort
    ys=polygon.map{|p|p[1].round(1)}.uniq.sort
    cells=Array.new(xs.length-1){|i|Array.new(ys.length-1){|j|inside?((xs[i]+xs[i+1])/2,(ys[j]+ys[j+1])/2,polygon)}}
    result=[]
    loop do
      best=nil
      cells.length.times do |left|
        valid=Array.new(ys.length-1,true)
        (left...cells.length).each do |right|
          valid.each_index{|j|valid[j] &&= cells[right][j]}
          start=nil
          valid.each_index do |j|
            start ||= j if valid[j]
            next unless start && (!valid[j] || j==valid.length-1)
            finish=valid[j] ? j+1 : j
            width=xs[right+1]-xs[left]; depth=ys[finish]-ys[start]
            candidate=[width*depth,[width,depth].max,-left,-start]
            best={score:candidate,left:left,right:right,start:start,finish:finish} if !best || (candidate<=>best[:score])==1
            start=nil
          end
        end
      end
      break unless best
      result<<{min:[xs[best[:left]],ys[best[:start]]],max:[xs[best[:right]+1],ys[best[:finish]]]}
      (best[:left]..best[:right]).each{|i|(best[:start]...best[:finish]).each{|j|cells[i][j]=false}}
    end
    result
  end

  def boundary(a,b)
    2.times do |axis|
      next unless (a[:max][axis]-b[:min][axis]).abs<0.1 || (b[:max][axis]-a[:min][axis]).abs<0.1
      other=1-axis
      lo=[a[:min][other],b[:min][other]].max
      hi=[a[:max][other],b[:max][other]].min
      next unless hi-lo>0.1
      return {axis:axis,at:(a[:max][axis]-b[:min][axis]).abs<0.1 ? a[:max][axis] : a[:min][axis],range:[lo,hi]}
    end
    nil
  end

  def fields(parameters,network,axis,continue_through: false)
    polygon=parameters['perimeter_mm']
    records=axis==:largest ? largest_rectangles(polygon) : rectangles(polygon,axis)
    records.each_with_index do |r,index|
      r[:id]=index
      r[:axis]=r[:max][0]-r[:min][0]>=r[:max][1]-r[:min][1] ? 0 : 1
      r[:gable_ends]=[]
      Array(parameters['gable_edges']).each do |i|
        a,b=polygon[i],polygon[(i+1)%polygon.length]
        side=(a[0]-b[0]).abs<0.1 ? 0 : 1
        transverse=1-side
        next unless [r[:min][side],r[:max][side]].any?{|v|(v-a[side]).abs<0.1}
        next unless [r[:max][transverse],[a[transverse],b[transverse]].max].min-[r[:min][transverse],[a[transverse],b[transverse]].min].max>0.1
        r[:axis]=side
        end_position=[r[:min][side],r[:max][side]].min_by{|v|(v-a[side]).abs}
        r[:gable_ends]<<((end_position-r[:min][side]).abs<0.1 ? :min : :max)
      end
      r[:virtual_min]=r[:min].dup;r[:virtual_max]=r[:max].dup
    end
    records.each do |r|
      2.times do |along|
        next unless r[:gable_ends].empty? || along==r[:axis]
        cross=1-along
        [:min,:max].each do |side|
          loop do
            at=r[side==:min ? :virtual_min : :virtual_max][along]
            neighbours=records.reject{|other|r.equal?(other)}.select do |other|
              entrance=other[side==:min ? :max : :min][along]
              (entrance-at).abs<0.1 &&
                other[:min][cross]<=r[:min][cross]+0.1 &&
                other[:max][cross]>=r[:max][cross]-0.1
            end
            ends=neighbours.map{|other|other[side][along]}
            break if ends.empty?
            finish=side==:min ? ends.min : ends.max
            break if (finish-at).abs<=0.1
            r[side==:min ? :virtual_min : :virtual_max][along]=finish
            break unless continue_through
          end
        end
      end
    end
    records.each do |r|
      r[:axis]=(r[:virtual_max][0]-r[:virtual_min][0]>=r[:virtual_max][1]-r[:virtual_min][1] ? 0 : 1) if r[:gable_ends].empty?
    end
    records
  end

  def rectangular_height(field,x,y)
    point=[x,y]
    return nil unless 2.times.all?{|i|point[i].between?(field[:virtual_min][i]-0.1,field[:virtual_max][i]+0.1)}
    distances=[]
    2.times do |i|
      distances<<point[i]-field[:virtual_min][i] unless i==field[:axis] && field[:gable_ends].include?(:min)
      distances<<field[:virtual_max][i]-point[i] unless i==field[:axis] && field[:gable_ends].include?(:max)
    end
    distances.min
  end

  def framing_height_points(field)
    p=field.fetch(:height_controls)
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(p)
    if field[:regional_role] && p.dig('stepped_abutment_layout','wall_run')
      controls=SolidBuildingGroupBuild::CompoundRoof.stepped_split_controls(points,p.fetch('stepped_abutment_layout'))
      raise 'Regional framing has no actual wall height controls' unless controls
      points.instance_variable_set(:@stepped_split_controls,controls)
    end
    points
  end
  def height(field,x,y)
    return nil if field[:height_regions] && field[:height_regions].none?{|region|[x,y].each_with_index.all?{|value,i|value.between?(region[:min][i]-0.1,region[:max][i]+0.1)}}
    own=rectangular_height(field,x,y)
    own=manual_wall_height(field,x,y,own) if field[:manual_wall_end] && own
    return own unless own && field[:height_controls]
    points=framing_height_points(field)
    actual=regional_source_height(field,x,y,points)
    [own,actual].min
  end

  def regional_source_height(field,x,y,points=nil)
    parameters=field.fetch(:height_controls);polygon=parameters.fetch('perimeter_mm')
    if field[:regional_closed_return_ownership]
      boundary=polygon.each_with_index.any? do |a,index|
        b=polygon[(index+1)%polygon.length];dx=b[0]-a[0];dy=b[1]-a[1];length=dx*dx+dy*dy
        fraction=length.zero? ? 0 : [[((x-a[0])*dx+(y-a[1])*dy)/length.to_f,0].max,1].min
        Math.hypot(x-a[0]-fraction*dx,y-a[1]-fraction*dy)<=0.1
      end
      # Complete profiles extend beyond the physical footprint before clipping.
      # Only that virtual portion uses its own existing rectangular reference.
      return rectangular_height(field,x,y) unless boundary || inside?(x,y,polygon)
    end
    points ||= framing_height_points(field)
    SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(x,y,points,Array(parameters['gable_edges'])+Array(parameters['abutment_edges']))
  end

  def manual_wall_height(field,x,y,own)
    terminal=field.fetch(:manual_wall_end);xy=[x,y];along=terminal.fetch(:along);normal=1-along
    return own unless 2.times.all? { |i| xy[i].between?(field[:min][i]-0.001,field[:max][i]+0.001) }
    lo,hi=terminal.fetch(:span)
    cap=[xy[along]-lo,hi-xy[along]]
    2.times do |axis|
      cap<<xy[axis]-field[:virtual_min][axis] unless axis==normal && terminal[:side]==:min
      cap<<field[:virtual_max][axis]-xy[axis] unless axis==normal && terminal[:side]==:max
    end
    [own,cap.min].max
  end

  def height_slope(field,point,axis)
    before=point.dup;after=point.dup
    # Valley stations can sit less than 1mm from the receiving roof boundary.
    before[axis]=[point[axis]-1,field[:virtual_min][axis]].max
    after[axis]=[point[axis]+1,field[:virtual_max][axis]].min
    first=height(field,*before);last=height(field,*after)
    run=after[axis]-before[axis]
    raise 'Valley slope requires a valid receiving roof section' unless height(field,*point) && first && last && run>0
    (last-first)/run
  end

  def owns_shared_plane?(field,other,point)
    area=->(f){(f[:max][0]-f[:min][0])*(f[:max][1]-f[:min][1])}
    return false unless ([-area.call(field),field[:id]]<=>[-area.call(other),other[:id]])==-1
    # Equal height at a crossing is not a shared plane: both slopes must agree.
    [[0,0],[1,0],[0,1]].all? do |dx,dy|
      a=height(field,point[0]+dx,point[1]+dy)
      b=height(other,point[0]+dx,point[1]+dy)
      a && b && (a-b).abs<1.0e-6
    end
  end

  def regional_rectangle(first,last)
    {min:2.times.map{|axis|[first[axis],last[axis]].min},max:2.times.map{|axis|[first[axis],last[axis]].max}}
  end

  def regional_rectangle_intersection(first,last)
    rect={min:2.times.map{|i|[first[:min][i],last[:min][i]].max},max:2.times.map{|i|[first[:max][i],last[:max][i]].min}}
    rect if 2.times.all?{|i|rect[:max][i]-rect[:min][i]>0.1}
  end

  def regional_physical_course(edge,polygon)
    a,b=edge;dx=b[0]-a[0];dy=b[1]-a[1];cuts=[0.0,1.0]
    polygon.each_with_index do |c,index|
      d=polygon[(index+1)%polygon.length];ex=d[0]-c[0];ey=d[1]-c[1];denominator=dx*ey-dy*ex
      next if denominator.abs<=1.0e-6
      x=c[0]-a[0];y=c[1]-a[1];along=(x*ey-y*ex)/denominator;across=(x*dy-y*dx)/denominator
      cuts<<along if along.between?(0,1) && across.between?(0,1)
    end
    intervals=profile_breaks(cuts).each_cons(2).select do |lo,hi|
      fraction=(lo+hi)/2.0;inside?(a[0]+fraction*dx,a[1]+fraction*dy,polygon)
    end
    return unless intervals.last && (intervals.last.last-1.0).abs<=1.0e-6
    first=intervals.last.first
    intervals.reverse.drop(1).each do |lo,hi|
      break unless (hi-first).abs<=1.0e-6
      first=lo
    end
    [first,1.0].map{|fraction|a.zip(b).map{|x,y|x+(y-x)*fraction}}
  end

  def regional_hip_courses(fields,parameters,network,points)
    roof=SolidBuildingGroupBuild::CompoundRoof;base=parameters.fetch('perimeter_mm').first[2]
    tangent=Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    walls=Array(parameters['abutment_edges']);polygon=parameters.fetch('perimeter_mm')
    real_eave=lambda do |point|
      polygon.each_with_index.any? do |a,i|
        b=polygon[(i+1)%polygon.length];next false if walls.include?(i)
        2.times.any?{|axis|(a[axis]-b[axis]).abs<=0.1 && (point[axis]-a[axis]).abs<=0.1 && point[1-axis].between?([a[1-axis],b[1-axis]].min-0.1,[a[1-axis],b[1-axis]].max+0.1)}
      end
    end
    matches=lambda do |field,edge|
      [0,0.25,0.5,0.75,1].all? do |fraction|
        p=edge.first.zip(edge.last).map{|a,b|a+(b-a)*fraction}
        next false unless field[:height_regions].any?{|rect|2.times.all?{|i|p[i].between?(rect[:min][i]-0.1,rect[:max][i]+0.1)}}
        own=rectangular_height(field,*p.first(2));actual=roof.roof_height_mm(*p.first(2),points,walls)
        own && (base+[own,actual].min*tangent-p[2]).abs<=0.1
      end
    end
    fields.each{|field|field[:hip_courses]=[];field[:hip_wall_terminals]=[];field[:hip_internal_terminals]=[]}
    actual=Array(network['hip'])
    fields.select{|field|field[:complete_primary]}.each do |field|
      rectangle_context(parameters,field).last.fetch('hip').each do |control|
        course=regional_physical_course(control,polygon);next unless course
        below=[0,0.25,0.5,0.75,1].all? do |fraction|
          point=course.first.zip(course.last).map{|a,b|a+(b-a)*fraction}
          sheet=base+roof.roof_height_mm(*point.first(2),points,walls)*tangent
          point[2]<=sheet+0.1
        end
        raise 'Complete primary hip rises above the accepted roof' unless below
        field[:hip_courses]<<[control,course]
        point=course.first
        if control.first.zip(point).all?{|a,b|(a-b).abs<=0.1}
          unless real_eave.call(point)
            receiver=fields.reject{|candidate|candidate==field}.filter_map do |candidate|
              axis=candidate.fetch(:construction_axis,candidate[:axis])
              candidate[:body_regions].filter_map do |body|
                next unless point[1-axis].between?(body[:min][1-axis]-0.1,body[:max][1-axis]+0.1)
                side=[:min,:max].find{|key|(point[axis]-body[key][axis]).abs<=0.1};next unless side
                station=point[axis]+(side==:min ? 1 : -1)*(Float(parameters.fetch('member_width_mm',45))/2+2)
                {receiving_section:candidate[:id],axis:axis,side:side,station:station}
              end
            end.flatten.first
            raise 'Internal primary hip toe has no finite receiving section' unless receiver
            field[:hip_internal_terminals]<<receiver.merge(control_edge:control,actual_edge:course,point:point,gap_mm:2.0)
          end
          next
        end
        wall=walls.find do |index|
          a,b=polygon[index],polygon[(index+1)%polygon.length]
          2.times.any?{|axis|(a[axis]-b[axis]).abs<=0.1 && (point[axis]-a[axis]).abs<=0.1 && point[1-axis].between?(*[a[1-axis],b[1-axis]].minmax)}
        end
        raise 'Clipped primary hip has no actual wall termination' unless wall
        a,b=polygon[wall],polygon[(wall+1)%polygon.length];length=Math.hypot(b[0]-a[0],b[1]-a[1])
        winding=polygon.each_with_index.sum{|p,i|q=polygon[(i+1)%polygon.length];p[0]*q[1]-q[0]*p[1]}<=>0
        inward=[-(b[1]-a[1]),b[0]-a[0]].map{|v|v/length*winding};axis=field.fetch(:construction_axis)
        station=point[axis]+inward[axis]*(Float(parameters.fetch('member_width_mm',45))/2+2)
        field[:hip_wall_terminals]<<{control_edge:control,actual_edge:course,point:point,edge:wall,inward:inward,axis:axis,station:station}
      end
    end
    complete=fields.flat_map{|field|field[:hip_courses].map(&:last)}
    actual.each do |edge|
      eave=edge.min_by(&:last);next unless (eave[2]-base).abs<=0.1 && real_eave.call(eave)
      next if complete.any?{|course|finite_course_contains?(course,edge)}
      owners=fields.select do |field|
        field[:body_regions].any?{|rect|2.times.all?{|i|eave[i].between?(rect[:min][i]-0.1,rect[:max][i]+0.1)}} && matches.call(field,edge)
      end
      owner=owners.min_by{|field|[field[:regional_root] ? 0 : 1,field[:id]]}
      raise 'Physical regional hip has no complete supporting field' unless owner
      owner[:hip_courses]<<[edge,edge]
    end
  end

  # A wall-high roof has a hidden half for full profiles, not an invented physical ridge.
  def regional_closed_return_partition(fields,parameters)
    polygon=parameters.fetch('perimeter_mm')
    rectangle=->(field){{min:field[:virtual_min].dup,max:field[:virtual_max].dup}}
    area=->(rect){(rect[:max][0]-rect[:min][0])*(rect[:max][1]-rect[:min][1])}
    subtract=lambda do |rect,cut|
      common=regional_rectangle_intersection(rect,cut)
      next [rect] unless common
      lo=rect[:min];hi=rect[:max];a=common[:min];b=common[:max]
      [[lo,[a[0],hi[1]]],[[b[0],lo[1]],hi],[[a[0],lo[1]],[b[0],a[1]]],[[a[0],b[1]],[b[0],hi[1]]]].filter_map do |first,last|
        {min:first.dup,max:last.dup} if 2.times.all?{|i|last[i]-first[i]>0.1}
      end
    end
    physical_area=lambda do |rect|
      xs=(polygon.map(&:first)+[rect[:min][0],rect[:max][0]]).sort.uniq
      ys=(polygon.map{|p|p[1]}+[rect[:min][1],rect[:max][1]]).sort.uniq
      xs.each_cons(2).sum do |a,b|
        ys.each_cons(2).sum do |c,d|
          x=(a+b)/2;y=(c+d)/2
          [x,y].each_with_index.all?{|value,i|value.between?(rect[:min][i],rect[:max][i])} && inside?(x,y,polygon) ? (b-a)*(d-c) : 0.0
        end
      end
    end
    roots=fields.select{|f|f[:complete_primary]};mains=fields.select{|f|f[:regional_role]==:wall_main}
    raise 'Closed-return preparation needs one rear body and one wall-high source' unless roots.one? && mains.one?
    rear=roots.first;main=mains.first
    raise 'Closed-return rear body must be finite' unless rear[:body_regions].one?
    rear_body=rear[:body_regions].first
    cross=fields.reject{|f|f==rear || f==main}.select{|f|f[:axis]!=rear[:axis]}
    inner=cross.select{|f|axis=f[:axis];f[:virtual_min][axis]<rear_body[:min][axis]-0.1 && f[:virtual_max][axis]>rear_body[:max][axis]+0.1}
    raise 'Closed-return preparation has no unique cross source' unless inner.one?
    inner=inner.first;axis=inner[:axis]
    alternatives=[:min,:max].filter_map do |side|
      body=rectangle.call(inner)
      side==:max ? body[:min][axis]=rear_body[:max][axis] : body[:max][axis]=rear_body[:min][axis]
      [side,body] if area.call(body)>0.1 && physical_area.call(body)>0.1
    end
    raise 'Closed-return extension side is ambiguous' unless alternatives.one?
    side=alternatives.first.first
    outer=cross.reject{|f|f==inner}.select{|f|side==:max ? f[:virtual_max][axis]>inner[:virtual_max][axis]+0.1 : f[:virtual_min][axis]<inner[:virtual_min][axis]-0.1}
    raise 'Closed-return preparation has no unique outer source' unless outer.one? && fields.length==4
    outer=outer.first;outer_body=rectangle.call(outer)
    side==:max ? outer_body[:min][axis]=inner[:virtual_max][axis] : outer_body[:max][axis]=inner[:virtual_min][axis]
    raise 'Closed-return outer source has no physical body' unless physical_area.call(outer_body)>0.1
    inner_bodies=subtract.call(rectangle.call(inner),rear_body)
    [[inner,inner_bodies,rear,[rear_body]],[outer,[outer_body],inner,inner_bodies]].each do |field,bodies,parent,parent_bodies|
      overlaps=parent_bodies.filter_map{|body|regional_rectangle_intersection(rectangle.call(field),body)}
      raise 'Closed-return source has no finite parent body' if overlaps.empty?
      field[:body_regions]=bodies
      field[:min]=2.times.map{|i|bodies.map{|r|r[:min][i]}.min};field[:max]=2.times.map{|i|bodies.map{|r|r[:max][i]}.max}
      field[:regional_parent_regions]=overlaps.map{|overlap|{parent_id:parent[:id],rect:overlap,axis:axis,side:side}}
      field[:overbuild_regions]=[]
    end
    main[:body_regions]=inner_bodies.reduce(main.fetch(:body_regions)){|regions,body|regions.flat_map{|rect|subtract.call(rect,body)}}.flat_map{|rect|subtract.call(rect,outer_body)}
    raise 'Closed-return wall-high source has no body' if main[:body_regions].empty?
    main[:min]=2.times.map{|i|main[:body_regions].map{|r|r[:min][i]}.min};main[:max]=2.times.map{|i|main[:body_regions].map{|r|r[:max][i]}.max}
    main[:overbuild_regions]=main.fetch(:height_regions).flat_map do |region|
      inner_bodies.filter_map do |body|
        overlap=regional_rectangle_intersection(region,body)
        {parent_id:inner[:id],rect:overlap,axis:main[:axis],course_axis:main[:axis]} if overlap
      end
    end
    fields.each{|field|field[:regional_closed_return_ownership]=true}
    fields
  end

  def abutment_regional_section_plan(parameters,network)
    roof=SolidBuildingGroupBuild::CompoundRoof
    layout=parameters.fetch('stepped_abutment_layout');points=roof.parameter_points(parameters,include_finished_sections:false)
    controls=roof.stepped_split_controls(points,layout)
    raise 'Wall-run sections need resolved regional height controls' unless controls
    axis,direction,coordinate=controls;cross=1-axis
    outline=layout.fetch('outline');inactive=layout.fetch('inactive');first=layout.fetch('wall_run')[2]
    wall=outline.fetch(first+1)[cross]
    area=outline.each_with_index.sum{|a,i|b=outline[(i+1)%outline.length];a[0]*b[1]-b[0]*a[1]}
    inward=(axis.zero? ? direction : -direction)*(area<=>0)
    parallel=outline.each_index.filter_map do |i|
      next if inactive.include?(i)
      a,b=outline[i],outline[(i+1)%outline.length]
      next unless (a[cross]-b[cross]).abs<=0.1 && (a[cross]-wall)*inward>0.1
      next unless [a[axis],b[axis]].any?{|value|(value-coordinate)*direction>0.1}
      a[cross]
    end
    eave=parallel.min_by{|value|(value-wall)*inward}
    raise 'Wall-run main section has no opposing eave' unless eave
    rise=(eave-wall).abs
    tip=outline.map{|p|p[axis]}.max_by{|value|(value-coordinate)*direction}
    a=[0,0];b=[0,0];a[cross]=wall-inward*rise;b[cross]=eave
    a[axis]=tip;b[axis]=coordinate-direction*rise
    bounds=regional_rectangle(a,b)
    base=Float(parameters.fetch('perimeter_mm').first[2]);tangent=Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    fields=Array(network['ridge']).each_with_index.map do |edge,index|
      left,right=edge;along=2.times.max_by{|i|(right[i]-left[i]).abs};across=1-along
      raise 'Regional ridge must be horizontal and orthogonal' unless (left[2]-right[2]).abs<=0.1 && (left[across]-right[across]).abs<=0.1
      run=(left[2]-base)/tangent;raise 'Regional ridge has no positive rise' unless run>0
      lo=[0,0];hi=[0,0];lo[along]=[left[along],right[along]].min-run;hi[along]=[left[along],right[along]].max+run
      lo[across]=left[across]-run;hi[across]=left[across]+run
      {id:index,axis:along,min:lo.dup,max:hi.dup,virtual_min:lo,virtual_max:hi,gable_ends:[],height_controls:parameters,height_network:network}
    end
    raise 'Regional abutments need actual ridge sections' if fields.empty?
    main={id:fields.length,axis:axis,min:bounds[:min].dup,max:bounds[:max].dup,virtual_min:bounds[:min].dup,virtual_max:bounds[:max].dup,
      gable_ends:[],height_controls:parameters,height_network:network,construction_axis:axis,regional_role: :wall_main}
    half=lambda do |rect,main_side|
      result={min:rect[:min].dup,max:rect[:max].dup}
      side=(direction==1)==main_side ? :min : :max
      result[side][axis]=side==:min ? [result[:min][axis],coordinate].max : [result[:max][axis],coordinate].min
      result if 2.times.all?{|i|result[:max][i]-result[:min][i]>0.1}
    end
    rear_candidates=fields.select do |field|
      edge=network.fetch('ridge').fetch(field[:id])
      edge.all?{|point|(point[axis]-coordinate)*direction<=0.1} && field[:axis]==axis
    end
    rear=rear_candidates.max_by{|field|network.fetch('ridge').fetch(field[:id]).first[2]}
    raise 'Regional wall run has no rear support section' unless rear
    rear[:regional_root]=true;rear[:regional_role]=:regional_main;rear[:complete_primary]=true;rear[:construction_axis]=axis
    rear_body={min:rear[:virtual_min].dup,max:rear[:virtual_max].dup}
    rear[:body_regions]=[rear_body];rear[:height_regions]=[rear_body]
    rear[:regional_parent_regions]=[];rear[:overbuild_regions]=[]
    main[:height_regions]=[half.call({min:main[:virtual_min],max:main[:virtual_max]},true)]
    front=direction>0 ? :max : :min
    main_body={min:main[:virtual_min].dup,max:main[:virtual_max].dup}
    main_body[front==:max ? :min : :max][axis]=rear_body[front][axis]
    raise 'Wall-high section has no external primary body' unless 2.times.all?{|i|main_body[:max][i]-main_body[:min][i]>0.1}
    main[:body_regions]=[main_body];main[:min]=main_body[:min].dup;main[:max]=main_body[:max].dup
    wall_overlap=regional_rectangle_intersection(main[:height_regions].first,rear_body)
    raise 'Wall-high section has no complete primary receiver' unless wall_overlap
    main[:regional_parent_regions]=[{parent_id:rear[:id],rect:wall_overlap,axis:axis,side:front}]
    main[:overbuild_regions]=[]
    fields.reject{|field|field.equal?(rear)}.each do |field|
      virtual={min:field[:virtual_min],max:field[:virtual_max]}
      field[:body_regions]=[];field[:regional_parent_regions]=[];field[:overbuild_regions]=[]
      field[:height_regions]=field[:axis]==cross ? [virtual] : [half.call(virtual,false)].compact
      field[:height_regions].each do |region|
        parent=rear
        overlap=regional_rectangle_intersection(region,rear_body);next unless overlap
        side=[:min,:max].find do |candidate|
          candidate==:min ? region[:min][field[:axis]]<parent[:min][field[:axis]]-0.1 : region[:max][field[:axis]]>parent[:max][field[:axis]]+0.1
        end
        if side
          body={min:region[:min].dup,max:region[:max].dup}
          side==:min ? body[:max][field[:axis]]=parent[:min][field[:axis]] : body[:min][field[:axis]]=parent[:max][field[:axis]]
          field[:body_regions]<<body
          field[:regional_parent_regions]<<{parent_id:parent[:id],rect:overlap,axis:field[:axis],side:side}
        else
          field[:overbuild_regions]<<{parent_id:parent[:id],rect:overlap,course_axis:field[:axis]}
        end
      end
      raise 'Regional ridge has no finite supporting owner' if field[:regional_parent_regions].empty? && field[:overbuild_regions].empty?
      field[:regional_role]=field[:body_regions].empty? ? :overbuild : (field[:axis]==cross ? :wing : :tail)
      unless field[:body_regions].empty?
        field[:min]=2.times.map{|i|field[:body_regions].map{|rect|rect[:min][i]}.min}
        field[:max]=2.times.map{|i|field[:body_regions].map{|rect|rect[:max][i]}.max}
      end
    end
    fields<<main
    regional_closed_return_partition(fields,parameters) unless Array(layout['closed_return_wall_pids']).empty?
    points.instance_variable_set(:@stepped_split_controls,controls)
    regional_hip_courses(fields,parameters,network,points)
    polygon=parameters.fetch('perimeter_mm');samples=[]
    xs=polygon.map(&:first).minmax;ys=polygon.map{|point|point[1]}.minmax
    (xs.first+173).step(xs.last,617) do |x|
      (ys.first+173).step(ys.last,617) do |y|
        next unless inside?(x,y,polygon) && ([x,y][axis]-coordinate).abs>0.1
        samples<<[x,y]
      end
    end
    errors=samples.map do |x,y|
      xy=[x,y];expected=roof.roof_height_mm(x,y,points,Array(parameters['gable_edges'])+Array(parameters['abutment_edges']))
      available=fields.filter_map do |field|
        next unless field[:height_regions].any?{|rect|2.times.all?{|i|xy[i].between?(rect[:min][i]-0.1,rect[:max][i]+0.1)}}
        raw=rectangular_height(field,x,y);[raw,expected].min if raw
      end.max
      available ? (available-expected).abs : 1.0e100
    end
    calculation=parameters.reject{|key,_|key=='stepped_abutment_layout'}.merge('abutment_edges'=>[],
      'perimeter_mm'=>[[rear_body[:min][0],rear_body[:min][1],base],[rear_body[:max][0],rear_body[:min][1],base],[rear_body[:max][0],rear_body[:max][1],base],[rear_body[:min][0],rear_body[:max][1],base]])
    {parameters:calculation,height_parameters:parameters,plan:{fields:fields,error_mm:errors.max || 1.0e100,samples:samples.length,
      complete_primary_section:rear[:id],regional_wall_run:{axis:axis,direction:direction,coordinate:coordinate,main_id:rear[:id],wall_id:main[:id]}}}
  end

  # Saved ridge controls recover the accepted sheets; physical wall limits still own timber.
  def peak_primary_section_plan(parameters,network,context)
    fields=context.fetch(:plan).fetch(:fields)
    return context unless fields.length==2 && !parameters.dig('stepped_abutment_layout','wall_run')
    main=fields.find{|field|field[:complete_primary]};axis=main[:axis];cross=1-axis
    ridge=network.fetch('ridge').fetch(main[:id]);base=parameters.fetch('perimeter_mm').first[2]
    tangent=Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    rise=(ridge.first[2]-base)/tangent
    polygon=parameters.fetch('perimeter_mm');walls=Array(parameters['abutment_edges'])
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(context.fetch(:height_parameters))
    candidates=ridge.filter_map do |peak|
      lo=peak.first(2).map{|value|value-rise};hi=peak.first(2).map{|value|value+rise}
      core=main.merge(min:lo.dup,max:hi.dup,virtual_min:lo,virtual_max:hi)
      courses=[[lo[0],lo[1]],[hi[0],lo[1]],[hi[0],hi[1]],[lo[0],hi[1]]].map{|corner|[[*corner,base],peak]}
      next unless courses.all? do |course|
        physical=regional_physical_course(course,polygon)
        physical && physical.flatten.zip(course.flatten).all?{|a,b|(a-b).abs<=0.1} &&
          (0..20).all? do |index|
            p=course.first.zip(course.last).map{|a,b|a+(b-a)*index/20.0}
            actual=base+SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(*p.first(2),points,walls)*tangent
            (p[2]-actual).abs<=0.1
          end
      end
      children=fields.map do |field|
        child=field.dup;direction=field[:axis];other=1-direction
        next unless field[:virtual_min][other]>=lo[other]-0.1 && field[:virtual_max][other]<=hi[other]+0.1
        sides=[:min,:max].select{|side|side==:min ? field[:virtual_min][direction]<lo[direction]-0.1 : field[:virtual_max][direction]>hi[direction]+0.1}
        next unless sides.length==1
        side=sides.first;body={min:field[:virtual_min].dup,max:field[:virtual_max].dup}
        side==:max ? body[:min][direction]=hi[direction] : body[:max][direction]=lo[direction]
        overlap=regional_rectangle_intersection({min:lo,max:hi},{min:field[:virtual_min],max:field[:virtual_max]})
        next unless overlap
        child.merge(id:field==main ? fields.map{|f|f[:id]}.max+1 : field[:id],complete_primary:false,
          min:body[:min],max:body[:max],construction_axis:field==main ? 1-direction : direction,regional_root:false,regional_role: :extension,
          body_regions:[body],height_regions:[{min:field[:virtual_min],max:field[:virtual_max]}],
          regional_parent_regions:[{parent_id:main[:id],rect:overlap,axis:direction,course_axis:direction,side:side==:max ? :min : :max}],overbuild_regions:[])
      end
      next if children.any?(&:nil?)
      core=core.merge(complete_primary:true,construction_axis:axis,regional_root:true,regional_role: :peak_primary,peak_primary:true,
        body_regions:[{min:lo,max:hi}],height_regions:[{min:lo,max:hi}],regional_parent_regions:[],overbuild_regions:[])
      [core,*children]
    end
    return context unless candidates.length==1
    revised=candidates.first
    regional_hip_courses(revised,context.fetch(:height_parameters),network,points)
    core=revised.find{|field|field[:complete_primary]}
    calculation=context.fetch(:parameters).merge('perimeter_mm'=>[[core[:min][0],core[:min][1],base],[core[:max][0],core[:min][1],base],[core[:max][0],core[:max][1],base],[core[:min][0],core[:max][1],base]])
    context.merge(parameters:calculation,plan:context.fetch(:plan).merge(fields:revised,peak_primary_sections:true))
  end

  def abutment_section_plan(parameters,network,peak_primary: true)
    raise 'Abutment section plan requires wall edges' if Array(parameters['abutment_edges']).empty?
    raise 'Abutment ridge sections need the saved stepped outline' unless parameters['stepped_abutment_layout'].is_a?(Hash)
    raise 'Combined gable/abutment sections need explicit mapping' unless Array(parameters['gable_edges']).empty?
    return abutment_regional_section_plan(parameters,network) if parameters.dig('stepped_abutment_layout','wall_run')
    ridges=Array(network['ridge'])
    raise 'Abutment sections need one main ridge and at most one secondary ridge' unless ridges.length.between?(1,2)
    base=Float(parameters.fetch('perimeter_mm').first[2]);tangent=Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    main=ridges.each_index.max_by{|i|ridges[i].first[2]}
    raise 'Abutment sections need one highest main ridge' if ridges.each_index.any?{|i|i!=main && (ridges[i].first[2]-ridges[main].first[2]).abs<=0.1}
    actual=parameters.merge('abutment_ridge_extension_mm'=>ridges.fetch(main))
    controls=actual.select{|key,_|%w[perimeter_mm pitch_degrees gable_edges abutment_edges stepped_abutment_layout abutment_ridge_extension_mm].include?(key)}
    fields=ridges.each_with_index.map do |edge,index|
      a,b=edge;axis=2.times.max_by{|i|(b[i]-a[i]).abs};cross=1-axis
      raise 'Abutment ridge must be horizontal and orthogonal' unless (a[2]-b[2]).abs<=0.1 && (a[cross]-b[cross]).abs<=0.1
      rise=(Float(a[2])-base)/tangent;raise 'Abutment ridge has no positive roof rise' unless rise>0
      lo=[0,0];hi=[0,0];lo[axis]=[a[axis],b[axis]].min-rise;hi[axis]=[a[axis],b[axis]].max+rise
      lo[cross]=a[cross]-rise;hi[cross]=a[cross]+rise
      {id:index,axis:axis,min:lo.dup,max:hi.dup,virtual_min:lo,virtual_max:hi,gable_ends:[],height_controls:controls,height_network:network}
    end
    primary=fields.fetch(main);primary[:complete_primary]=true;primary[:construction_axis]=1-primary[:axis]
    fields.each do |field|
      next if field==primary
      axis=field[:axis];cross=1-axis
      extensions=[:min,:max].select{|side|side==:min ? field[:min][axis]<primary[:min][axis]-0.1 : field[:max][axis]>primary[:max][axis]+0.1}
      raise 'Secondary abutment section has no single main support handoff' unless extensions.length==1 && field[:min][cross]>=primary[:min][cross]-0.1 && field[:max][cross]<=primary[:max][cross]+0.1
      extensions.first==:max ? field[:min][axis]=primary[:max][axis] : field[:max][axis]=primary[:min][axis]
    end
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(actual);inactive=Array(actual['gable_edges'])+Array(actual['abutment_edges'])
    polygon=actual.fetch('perimeter_mm');samples=network.values.flatten(1).flatten(1).select{|point|point.is_a?(Array) && point.length==3}
    xs=polygon.map(&:first).minmax;ys=polygon.map{|point|point[1]}.minmax
    x=xs.first+150
    while x<xs.last
      y=ys.first+150
      while y<ys.last
        samples<<[x,y,0] if inside?(x,y,polygon)
        y+=600
      end
      x+=600
    end
    errors=samples.map do |x,y,_z|
      expected=SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(x,y,points,inactive)
      ((fields.filter_map{|field|height(field,x,y)}.max || -1.0e100)-expected).abs
    end
    calculation=actual.reject{|key,_|key=='stepped_abutment_layout'}.merge('abutment_edges'=>[],
      'perimeter_mm'=>[[primary[:min][0],primary[:min][1],base],[primary[:max][0],primary[:min][1],base],[primary[:max][0],primary[:max][1],base],[primary[:min][0],primary[:max][1],base]])
    context={parameters:calculation,height_parameters:actual,plan:{fields:fields,error_mm:errors.max || 1.0e100,samples:samples.length,complete_primary_section:main,actual_abutment_ridge:true}}
    peak_primary ? peak_primary_section_plan(parameters,network,context) : context
  end

  # A finite manual wall removes one end-distance term; its adjacent real
  # corners retain the triangular terminal cap. Existing bodies and grids stay.
  def manual_abutment_section_plan(parameters,network)
    walls=Array(parameters['abutment_edges'])
    connected=connected_wall_section_plan(parameters,network)
    return connected if connected
    unless walls.one?
      measured=MeasuredRoofSections.try_prepare(parameters,network)
      return measured if measured
    end
    raise 'Manual end planning requires one wall and no combined gable/insert' unless walls.one? &&
      %w[gable_edges insert_gables].all? { |key| Array(parameters[key]).empty? } && !parameters['stepped_abutment_layout']
    candidate=plan(parameters,network)
    fields=Marshal.load(Marshal.dump(candidate.fetch(:fields)))
    polygon=parameters.fetch('perimeter_mm')
    # The general planner rounds rectangle coordinates for its search. Restore
    # their unique physical datum before exact endpoint/role classification.
    fields.each do |field|
      [:min,:max,:virtual_min,:virtual_max].each do |key|
        [1-field[:axis]].each do |axis|
          matches=polygon.map { |point| point[axis] }.uniq.select { |value| value.round(1)==field[key][axis] && (value-field[key][axis]).abs<=0.1 }
          field[key][axis]=matches.first if matches.one?
        end
      end
    end
    first,last=polygon.values_at(walls.first,(walls.first+1)%polygon.length)
    along=(first[0]-last[0]).abs>0.1 ? 0 : 1;normal=1-along
    raise 'Manual wall is not orthogonal' unless (first[normal]-last[normal]).abs<=0.001
    span=[first[along],last[along]].minmax;coordinate=first[normal]
    matches=fields.filter_map do |field|
      next unless field[:axis]==along && span.first<=field[:min][along]+0.1 && span.last>=field[:max][along]-0.1
      side=[:min,:max].find { |key| (field[key][normal]-coordinate).abs<=0.1 }
      [field,side] if side
    end
    raise 'Manual wall has no unique complete section owner' unless matches.one?
    terminal,side=matches.first
    terminal[:manual_wall_end]={edge:walls.first,along:along,span:span,coordinate:coordinate,side:side}
    topology=layered_topology(fields)
    roots=topology && topology[:parents].select { |_,parent| parent.nil? }.keys
    raise 'Manual wall plan has no unique complete receiver' unless roots && roots.one?
    main=fields.find { |field| field[:id]==roots.first }
    main[:complete_primary]=true
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(parameters)
    samples={};add=->(x,y) { samples[[Float(x).round(9),Float(y).round(9)]]=true }
    network.each_value do |edges|
      Array(edges).each do |a,b|
        (0..20).each { |i| t=i/20.0;add.call(a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t) }
      end
    end
    polygon.each_with_index do |a,index|
      b=polygon[(index+1)%polygon.length]
      (0..40).each { |i| t=i/40.0;add.call(a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t) }
    end
    roof=SolidBuildingGroupBuild::CompoundRoof
    roof.precise_partition_cells(points).each do |cell|
      cell.each_with_index { |a,i| b=cell[(i+1)%cell.length];add.call(*a);add.call((a[0]+b[0])/2,(a[1]+b[1])/2) }
      add.call(cell.sum(&:first)/cell.length,cell.sum(&:last)/cell.length)
    end
    errors=samples.keys.map do |x,y|
      actual=roof.roof_height_mm(x,y,points,walls)
      available=fields.filter_map { |field| height(field,x,y) }.max
      available ? (available-actual).abs : 1.0e100
    end
    maximum=errors.max || 1.0e100
    raise "Manual wall plan does not match the actual roof: #{maximum}mm" if maximum>0.1
    base=polygon.first[2];tangent=Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    ridges=Array(network['ridge'])
    receiving=ridges.each_index.select do |i|
      edge=ridges[i]
      edge.all? { |point| (base+height(main,*point.first(2)).to_f*tangent-point[2]).abs<=0.1 }
    end
    peak=ridges.map { |edge| edge.first[2] }.max
    receiving.select! { |i| (ridges[i].first[2]-peak).abs<=0.1 }
    raise 'Manual wall has no unique measured main receiving ridge' unless receiving.one?
    ridge=ridges.fetch(receiving.first)
    direction=2.times.max_by { |axis| (ridge.last[axis]-ridge.first[axis]).abs }
    unless (ridge.last[direction]-ridge.first[direction]).abs>0.1 &&
        (ridge.last[1-direction]-ridge.first[1-direction]).abs<=0.1 && (ridge.last[2]-ridge.first[2]).abs<=0.1 &&
        direction==main[:axis]
      raise 'Manual receiving ridge does not match its existing construction axis'
    end
    main[:construction_axis]=direction
    construction=ridges.dup;construction[main[:id]],construction[receiving.first]=construction[receiving.first],construction[main[:id]]
    raise 'Main receiving ridge index is outside the roof network' unless construction.all?
    result=candidate.merge(fields:fields,error_mm:maximum,samples:samples.length,complete_primary_section:main[:id],manual_wall_end:true)
    {parameters:parameters,height_parameters:parameters,network:network.merge('ridge'=>construction),plan:result}
  end

  def connected_wall_section_plan(parameters,network)
    walls=Array(parameters['abutment_edges']);polygon=parameters.fetch('perimeter_mm')
    return unless [4,5,6].include?(walls.length) && %w[gable_edges insert_gables].all?{|key|Array(parameters[key]).empty?} && !parameters['stepped_abutment_layout']
    owners=parameters['abutment_wall_pids']
    return unless owners
    closed=walls.length>=5
    if closed
      runs=walls.group_by{|index|Array(owners[index.to_s] || owners[index]).map(&:to_s).sort}.filter_map do |ids,edges|
        next unless !ids.empty? && edges.length==4
        start=edges.find{|index|!edges.include?((index-1)%polygon.length)}
        run=start && (0...4).map{|offset|(start+offset)%polygon.length}
        run if run && run.sort==edges.sort
      end
      return unless runs.one?
      first=runs.first.first
    else
      first=walls.find{|index|!walls.include?((index-1)%polygon.length)}
    end
    return unless first
    run=(0...4).map{|offset|(first+offset)%polygon.length}
    return unless closed || run.sort==walls.sort
    return unless owners && run.map{|index|Array(owners[index.to_s] || owners[index]).map(&:to_s).sort}.then{|sets|!sets.first.empty? && sets.uniq.one?}
    if walls.length==6
      sources=parameters['perimeter_source_edges'];before=(first-1)%polygon.length;after=(run.last+1)%polygon.length
      if sources.is_a?(Array) && sources.length==polygon.length && sources[before].nil? && !sources[after].nil? &&
          walls.sort==(run+[before,after]).sort
        n=polygon.length;map=->(index){n-1-index}
        reversed=parameters.merge('perimeter_mm'=>[polygon.first,*polygon.drop(1).reverse],
          'perimeter_source_edges'=>sources.reverse,'abutment_edges'=>walls.map(&map).sort,
          'abutment_wall_pids'=>owners.to_h{|key,value|[map.call(Integer(key)).to_s,value]},
          'exposed_abutment_edges'=>Array(parameters['exposed_abutment_edges']).map(&map))
        reversed['generated_return_wall_roles']=parameters.fetch('generated_return_wall_roles',{}).to_h{|key,value|[map.call(Integer(key)).to_s,value]}
        context=connected_wall_section_plan(reversed,network)
        return unless context
        context[:plan][:fields].each do |field|
          provenance=field[:measured_source]
          %i[wall_edge closed_return_edge finite_end_wall_edge].each{|key|provenance[key]=map.call(provenance[key]) if provenance && provenance[key]}
          %i[hip_wall_terminals hip_internal_terminals].each do |key|
            Array(field[key]).each{|terminal|terminal[:edge]=map.call(terminal[:edge]) if terminal[:edge]}
          end
        end
        %i[closed_wall_return finite_end_wall_edge].each{|key|context[:plan][key]=map.call(context[:plan][key]) if context[:plan][key]}
        context[:plan][:regional_wall_run][:edges]=context[:plan][:regional_wall_run][:edges].map(&map)
        root=context[:plan][:fields].find{|field|field[:complete_primary]}
        context[:parameters]=rectangle_context(parameters,root).first;context[:height_parameters]=parameters
        return context
      end
    end
    if closed
      connector=(run.last+1)%polygon.length
      sources=parameters['perimeter_source_edges']
      return unless walls.include?(connector) && !Array(owners[connector.to_s] || owners[connector]).empty? &&
        sources.is_a?(Array) && sources.length==polygon.length && sources[connector].nil? && !walls.include?((connector+1)%polygon.length)
      if walls.length==6
        extra=(first-1)%polygon.length
        return unless walls.sort==(run+[connector,extra]).sort && !sources[extra].nil?
      end
    end
    a,b,c=(0..2).map{|offset|polygon[(first+offset)%polygon.length]}
    vectors=[[a[0]-b[0],a[1]-b[1]],[c[0]-b[0],c[1]-b[1]]]
    return unless vectors.all?{|v|v.count{|value|value.abs>0.001}==1}
    basis=vectors.map{|v|length=Math.hypot(*v);v.map{|value|value/length}}
    return unless basis[0].zip(basis[1]).sum{|x,y|x*y}.abs<0.001
    local_point=->(point){[basis[0].zip(point).sum{|x,y|x*y},basis[1].zip(point).sum{|x,y|x*y},*point.drop(2)]}
    world_point=->(point){[basis[0][0]*point[0]+basis[1][0]*point[1],basis[0][1]*point[0]+basis[1][1]*point[1],*point.drop(2)]}
    p=parameters.merge('perimeter_mm'=>polygon.map(&local_point),'abutment_edges'=>closed ? walls : run)
    n=network.transform_values{|edges|edges.map{|edge|edge.map(&local_point)}}
    context=closed ? closed_return_wall_local_plan(p,n,run) : connected_wall_local_plan(p,n,run)
    return unless context
    rectangle=->(rect){corners=[rect[:min],rect[:max],[rect[:min][0],rect[:max][1]],[rect[:max][0],rect[:min][1]]].map(&world_point);{min:2.times.map{|i|corners.map{|q|q[i]}.min},max:2.times.map{|i|corners.map{|q|q[i]}.max}}}
    axis_map=->(axis){basis[axis][0].abs>0.5 ? 0 : 1}
    context[:plan][:fields].each do |field|
      old_axis=field[:axis]
      physical=rectangle.call(min:field[:min],max:field[:max]);virtual=rectangle.call(min:field[:virtual_min],max:field[:virtual_max])
      field[:min]=physical[:min];field[:max]=physical[:max];field[:virtual_min]=virtual[:min];field[:virtual_max]=virtual[:max]
      field[:axis]=axis_map.call(old_axis);field[:construction_axis]=axis_map.call(field.fetch(:construction_axis,old_axis))
      [:body_regions,:height_regions].each{|key|field[key]=field[key].map(&rectangle)}
      [:regional_parent_regions,:overbuild_regions].each do |key|
        field[key].each do |row|
          old=row[:axis];row[:rect]=rectangle.call(row[:rect]);row[:axis]=axis_map.call(old)
          row[:course_axis]=axis_map.call(row[:course_axis])
          row[:side]=row[:side]==:min ? :max : :min if basis[old].sum<0
        end
      end
      virtual_parameters,virtual_network=rectangle_context(parameters,field)
      field[:height_controls]=virtual_parameters.slice('perimeter_mm','pitch_degrees','gable_edges','abutment_edges')
      boundaries=field[:height_regions].flat_map do |rect|
        lo,hi=rect[:min],rect[:max];z=polygon.first[2]
        corners=[[lo[0],lo[1],z],[hi[0],lo[1],z],[hi[0],hi[1],z],[lo[0],hi[1],z]]
        corners.each_index.map{|i|[corners[i],corners[(i+1)%4]]}
      end
      field[:height_network]=virtual_network.merge('physical_controls'=>network.values.flatten(1),'ownership_controls'=>boundaries)
    end
    fields=context[:plan][:fields]
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(parameters)
    regional_hip_courses(fields,parameters,network,points)
    raise 'Connected wall sections have no finite hierarchy' unless layered_topology(fields)
    connected_wall_creeper_controls(fields,parameters,network)
    connected_tail_infill_plan(context[:plan],parameters,network) unless closed
    raise 'Connected tail sections have no finite hierarchy' unless layered_topology(fields)
    root=fields.find{|field|field[:complete_primary]}
    {parameters:rectangle_context(parameters,root).first,height_parameters:parameters,network:network,
      plan:context[:plan].merge(regional_wall_run:{edges:run})}
  end

  def closed_return_wall_local_plan(parameters,network,walls)
    polygon=parameters.fetch('perimeter_mm');blocked=parameters.fetch('abutment_edges')
    a,b,c,d,e=(0..4).map{|offset|polygon[(walls.first+offset)%polygon.length]}
    connector=(walls.last+1)%polygon.length;f=polygon[(connector+1)%polygon.length]
    return unless a[1]==b[1] && b[0]==c[0] && c[1]==d[1] && d[0]==e[0] && a[0]>b[0] && c[1]>b[1] && c[0]>d[0] && e[1]>d[1] && f[1]==e[1] && f[0]>e[0]
    front=polygon.each_index.reject{|index|blocked.include?(index)}.filter_map do |index|
      u,v=polygon[index],polygon[(index+1)%polygon.length]
      u[1] if (u[1]-v[1]).abs<=0.001 && u[1]<a[1] && [u[0],v[0]].min<=d[0] && [u[0],v[0]].max>=a[0]
    end.max
    return unless front
    left=polygon.map(&:first).min;rear=polygon.map{|point|point[1]}.max
    extra=blocked-walls-[connector]
    manual_end=nil
    unless extra.empty?
      return unless extra.one? && extra.first==(walls.first-1)%polygon.length
      index=extra.first;u,v=polygon.values_at(index,(index+1)%polygon.length)
      # An explicit finite end wall removes the front source's natural hip.
      # Reflect only its virtual control; retain the actual body and edge roles.
      return unless (u[0]-a[0]).abs<=0.1 && (v[0]-a[0]).abs<=0.1 &&
        ([u[1],v[1]].min-front).abs<=0.1 && ([u[1],v[1]].max-a[1]).abs<=0.1
      manual_end=index
    end
    width=f[0]-e[0];north=e[1]+width
    # The closed wall return adds its real travel to the opposing eave source.
    shift=d[0]-(e[1]-d[1]+width)
    vertical=Array(network['ridge']).select{|edge|(edge.first[0]-edge.last[0]).abs<=0.1 && (edge.first[1]-edge.last[1]).abs>0.1}
    return unless vertical.one? && Array(network['ridge']).length==2
    ridge=vertical.first;base=polygon.first[2];tangent=Math.tan(Float(parameters['pitch_degrees']).degrees)
    rise=(ridge.first[2]-base)/tangent
    return unless rise>0 && (ridge.first[2]-ridge.last[2]).abs<=0.1
    upper_lo=[ridge.first[0]-rise,ridge.map{|point|point[1]}.min-rise]
    upper_hi=[ridge.first[0]+rise,ridge.map{|point|point[1]}.max+rise]
    return unless (upper_lo[0]-left).abs<=0.1 && (upper_hi[0]-f[0]).abs<=0.1 && (upper_hi[1]-rear).abs<=0.1
    occupied=rectangles(polygon,0)
    if manual_end
      occupied.each do |rect|
        [:min,:max].each do |side|
          2.times do |axis|
            candidates=polygon.map{|point|point[axis]}.uniq.select{|value|value.round(1)==rect[side][axis].round(1) && (value-rect[side][axis]).abs<=0.1}
            raise 'Finite end has an ambiguous physical rectangle datum' if candidates.empty? || candidates.max-candidates.min>1.0e-6
            rect[side][axis]=candidates.first
          end
        end
      end
    end
    clip=->(rect){occupied.filter_map{|part|regional_rectangle_intersection(part,rect)}}
    make=lambda do |id,axis,lo,hi,body,height,role|
      bounds=body.empty? ? height : body
      return if bounds.empty?
      {id:id,axis:axis,construction_axis:axis,min:2.times.map{|i|bounds.map{|rect|rect[:min][i]}.min},
        max:2.times.map{|i|bounds.map{|rect|rect[:max][i]}.max},virtual_min:lo,virtual_max:hi,
        gable_ends:[],regional_role:role,body_regions:body,height_regions:height,regional_parent_regions:[],overbuild_regions:[]}
    end
    upper_body=clip.call(min:[left,north],max:[f[0],rear])+clip.call(min:e.first(2),max:[f[0],north])
    upper=make.call(0,1,upper_lo,upper_hi,upper_body,[{min:upper_lo.dup,max:upper_hi.dup}],:wing)
    front_virtual_max=manual_end ? 2*a[0]-left : a[0]
    front_field=make.call(1,0,[left,front],[front_virtual_max,2*a[1]-front],clip.call(min:[b[0],front],max:[a[0],a[1]]),clip.call(min:[left,front],max:[a[0],a[1]]),:wall_main)
    corner=make.call(2,0,[shift,front],[2*b[0]-shift,2*c[1]-front],[],clip.call(min:[shift,front],max:[b[0],c[1]]),:overbuild)
    # The parent reaches its natural toe only left of the real wall corner.
    root_body=clip.call(min:[left,front],max:[b[0],e[1]])+clip.call(min:[left,e[1]],max:[e[0],north])
    root=make.call(3,0,[left,front],[2*d[0]-left,north],root_body,root_body,:regional_main)
    return unless [upper,front_field,corner,root].all?
    front_field[:measured_source]={source: :front_wall_reflection,wall_edge:walls[0]}
    front_field[:measured_source][:finite_end_wall_edge]=manual_end if manual_end
    corner[:measured_source]={source: :corner_source_reflection,wall_edge:walls[1],closed_return_edge:connector,closed_return_cost_mm:width}
    root[:measured_source]={source: :return_wall_reflection,wall_edge:walls[3],closed_return_edge:connector,closed_return_cost_mm:width}
    front_field[:regional_root]=true;root.merge!(regional_root:true,complete_primary:true)
    fields=[upper,front_field,corner,root]
    [[upper,:regional_parent_regions],[corner,:overbuild_regions]].each do |field,key|
      overlap=field[:height_regions].product(root[:height_regions]).filter_map{|x,y|regional_rectangle_intersection(x,y)}
      return if overlap.empty?
      field[key]=overlap.map{|rect|{parent_id:root[:id],rect:rect,axis:field[:axis],course_axis:field==corner ? 1-root[:construction_axis] : field[:axis],side: :max}}
    end
    fields.each{|field|rectangle_context(parameters,field)}
    roof=SolidBuildingGroupBuild::CompoundRoof;points=roof.parameter_points(parameters);maximum=0.0
    geometry=SolidBuildingGroupBuild::FloorOutline
    physical=geometry.triangles(geometry.validate(polygon.map{|point|point.first(2)}))
    body_polygons=fields.map{|field|field[:body_regions].map{|rect|geometry.rect([*rect[:min],*rect[:max]])}}
    missing=geometry.subtract(physical,body_polygons.flatten(1))
    outside=body_polygons.flatten(1).flat_map{|region|geometry.subtract(geometry.triangles(region),physical)}
    overlap=body_polygons.combination(2).flat_map{|first,last|geometry.clip(first.flat_map{|region|geometry.triangles(region)},last)}
    physical_area=physical.sum{|region|geometry.area(region).abs}
    body_area=body_polygons.flatten(1).sum{|region|geometry.area(region).abs}
    raise 'Closed wall-return sections do not uniquely cover the physical roof area' unless missing.empty? && outside.empty? && overlap.empty? && (physical_area-body_area).abs<=geometry::EPS
    boundary_samples=[]
    roof.precise_partition_cells(points,blocked).each do |cell|
      centre=[cell.sum(&:first)/cell.length,cell.sum(&:last)/cell.length]
      owners=fields.select{|field|field[:body_regions].any?{|rect|2.times.all?{|axis|centre[axis].between?(rect[:min][axis],rect[:max][axis])}}}
      raise 'Closed wall-return sections do not own the physical roof sample' if owners.empty?
      boundary_samples<<centre if owners.length>1 && boundary_samples.length<10
      (cell+[centre]).each do |x,y|
        offered=fields.filter_map{|field|field[:height_regions].any?{|rect|2.times.all?{|axis|[x,y][axis].between?(rect[:min][axis]-0.001,rect[:max][axis]+0.001)}} ? rectangular_height(field,x,y) : nil}.max
        expected=roof.roof_height_mm(x,y,points,blocked)
        raise 'Closed wall-return sections do not match the accepted roof' unless offered && (offered-expected).abs<=0.1
        maximum=[maximum,(offered-expected).abs].max
      end
    end
    result={plan:{fields:fields,error_mm:maximum,complete_primary_section:root[:id],closed_wall_return:connector,closed_return_source_cost_mm:width,
      body_partition_area_mm2:body_area,physical_partition_area_mm2:physical_area,shared_boundary_samples:boundary_samples}}
    result[:plan][:finite_end_wall_edge]=manual_end if manual_end
    result
  end

  def connected_tail_infill_plan(plan,parameters,network)
    fields=plan.fetch(:fields)
    pairs=fields.product(fields).select do |source,tail|
      source!=tail && !source[:measured_source] && !tail[:measured_source] &&
        !Array(source[:body_regions]).empty? && !Array(tail[:body_regions]).empty? &&
        source.fetch(:construction_axis,source[:axis])!=tail.fetch(:construction_axis,tail[:axis]) &&
        Array(tail[:regional_parent_regions]).any?{|row|row[:parent_id]==source[:id]}
    end
    raise 'Connected tail has no unique existing source hierarchy' unless pairs.one?
    source,tail=pairs.first
    overlap=Array(source[:height_regions]).product(tail[:body_regions]).filter_map do |first,last|
      regional_rectangle_intersection(first,last)
    end
    raise 'Connected tail has no finite source-plane overlap' if overlap.empty?
    axis=source.fetch(:construction_axis,source[:axis]);cross=1-axis
    entry=overlap.product(Array(source[:regional_parent_regions])).filter_map do |rect,opposite|
      old=opposite[:rect]
      if (rect[:min][axis]-old[:max][axis]).abs<=0.1
        [rect[:min][axis],1,opposite[:parent_id]]
      elsif (rect[:max][axis]-old[:min][axis]).abs<=0.1
        [rect[:max][axis],-1,opposite[:parent_id]]
      end
    end.uniq
    raise 'Connected tail has no unique opposite closing support' unless entry.one?
    attachment=((tail[:min][cross]+tail[:max][cross])-(source[:min][cross]+source[:max][cross]))<=>0
    raise 'Connected tail source attachment direction is ambiguous' if attachment.zero?
    shared=Array(network['valley']).select do |edge|
      edge.all?{|point|overlap.any?{|rect|2.times.all?{|i|point[i].between?(rect[:min][i]-0.1,rect[:max][i]+0.1)}}} &&
        [0,0.25,0.5,0.75,1].all? do |fraction|
          point=edge.first.zip(edge.last).map{|a,b|a+(b-a)*fraction}
          a=height(source,*point.first(2));b=height(tail,*point.first(2))
          a && b && (a-b).abs<=0.1
        end
    end
    raise 'Connected tail has no actual shared valley' if shared.empty?
    clearance=plan.fetch(:tail_joint_datum).fetch(:existing_clearance_mm)
    raise 'Connected tail has no positive existing stock clearance' unless clearance>0
    infill=Marshal.load(Marshal.dump(source))
    infill[:id]=fields.map{|field|field[:id]}.max+1
    infill[:source_section_id]=source[:id]
    infill[:regional_role]=:overbuild
    infill[:body_regions]=[];infill[:regional_parent_regions]=[]
    %i[hip_courses upper_hip_courses upper_creeper_courses hip_wall_terminals hip_internal_terminals].each{|key|infill[key]=[]}
    %i[regional_root complete_primary manual_wall_end measured_source fitted_primary_stations required_support_stations].each{|key|infill.delete(key)}
    infill[:min]=2.times.map{|i|overlap.map{|rect|rect[:min][i]}.min}
    infill[:max]=2.times.map{|i|overlap.map{|rect|rect[:max][i]}.max}
    infill[:overbuild_regions]=overlap.map{|rect|{parent_id:tail[:id],rect:rect,axis:infill[:axis],course_axis:axis,side: :max}}
    infill[:tail_infill]={source_section_id:source[:id],parent_section_id:tail[:id],axis:axis,
      entry_coordinate:entry.first[0],entry_direction:entry.first[1],opposite_parent_id:entry.first[2],
      attachment_direction:attachment,clearance_mm:clearance}
    fields<<infill
    parents=fields.to_h{|field|[field[:id],field[:regional_root] ? nil : (Array(field[:regional_parent_regions])+Array(field[:overbuild_regions])).first&.fetch(:parent_id)]}
    raise 'Connected tail support hierarchy is cyclic' unless parents.keys.all? do |id|
      seen=[]
      while id && !seen.include?(id)
        seen<<id;id=parents[id]
      end
      id.nil?
    end
    plan
  end

  def tail_infill_profiles(solver,parameters,field,parent,station)
    field.fetch(:overbuild_regions).flat_map do |relation|
      rect=relation.fetch(:rect);axis=relation.fetch(:course_axis);cross=1-axis
      run=[station-parent[:virtual_min][axis],parent[:virtual_max][axis]-station,
        (parent[:virtual_max][cross]-parent[:virtual_min][cross])/2.0].min
      bounds=[[rect[:min][cross],parent[:virtual_min][cross]+run].max,
        [rect[:max][cross],parent[:virtual_max][cross]-run].min]
      next [] unless bounds.last-bounds.first>0.1
      minimum=2/Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
      valley_ranges(field,parent,[field,parent],axis,station,minimum,bounds:bounds).flat_map do |left,right|
        next [] unless right-left>2
        raw=full_valley_profile(solver,parameters,field,parent,axis,station,left+1,right-1)
        raw ? regional_profile_rows(raw,parameters,[rect],reject_corner:true) : []
      end
    end
  end

  def tail_infill_board_bounds(board,axis)
    a,b=board.fetch(:coordinates);along=b.zip(a).map{|x,y|x-y};length=Math.sqrt(along.sum{|v|v*v})
    raise 'Tail board has no finite stock axis' unless length>1.0e-6
    along.map!{|v|v/length};across=board.fetch(:across)
    projection=across.zip(along).sum{|x,y|x*y};across=across.zip(along).map{|x,y|x-y*projection}
    length=Math.sqrt(across.sum{|v|v*v});raise 'Tail board has no stock section' unless length>1.0e-6
    across.map!{|v|v/length}
    normal=[along[1]*across[2]-along[2]*across[1],along[2]*across[0]-along[0]*across[2],along[0]*across[1]-along[1]*across[0]]
    half=board.fetch(:width)*across[axis].abs/2+board.fetch(:depth)*normal[axis].abs/2
    lo,hi=[a[axis],b[axis]].minmax;[lo-half,hi+half]
  end

  def tail_infill_primary_rows(solver,block,axis)
    block.entities.grep(Sketchup::Group).filter_map do |row|
      next unless %w[common_truss common_girder_truss truncated_truss truncated_girder_truss].include?(row.get_attribute(solver::D,'layout'))
      bottom=row.entities.grep(Sketchup::Group).find{|part|part.get_attribute(solver::D,'member_role')=='structural_bottom_chord'}
      next unless bottom
      ends=JSON.parse(bottom.get_attribute(solver::D,'member_coordinates_json'))
      next unless (ends.first[axis]-ends.last[axis]).abs<=1.0e-6
      {frame:row,station:ends.first[axis]}
    end.sort_by{|row|row[:station]}
  end

  def tail_infill_required_station(existing,closing_vertices,template,axis,direction,width,clearance)
    raise 'Tail infill has no existing primary support rows' if existing.empty?
    old_edge=closing_vertices.map{|point|point[axis]*direction}.max
    raise 'Tail infill has no measured opposite board stock' unless old_edge
    template_station=template.fetch(:bottom).first[axis]
    offset=tail_infill_board_bounds(template.fetch(:board),axis).map{|v|v*direction}.min-template_station*direction
    target=old_edge+clearance-offset
    ordered=existing.map{|station|station*direction}.sort
    ordered.length.times do
      near=ordered.find{|station|(station-target).abs<width+clearance-1.0e-6}
      break unless near
      return near*direction if near>=target-1.0e-6
      target=near+width+clearance
    end
    target*direction
  end

  def tail_infill_end_face(part,cross,direction,seam: nil)
    matches=member_planes(part).select do |plane|
      (plane[cross]-direction).abs<=1.0e-6 && [0,1,2].reject{|i|i==cross}.all?{|i|plane[i].abs<=1.0e-6} &&
        (!seam || (-plane[3]/plane[cross]-seam).abs<=0.1)
    end
    return unless matches.one?
    {part:part,plane:matches.first,coordinate:-matches.first[3]/matches.first[cross]}
  end

  def tail_infill_move_endpoint(line,index,cross,coordinate)
    a,b=index.zero? ? line.first(2) : line.last(2)
    raise 'Tail infill has no finite endpoint segment' if (b[cross]-a[cross]).abs<=1.0e-6
    t=(coordinate-a[cross])/(b[cross]-a[cross]);a.zip(b).map{|x,y|x+(y-x)*t}
  end

  def tail_infill_section_inside?(part,point,axis,width,half_height)
    [-1,1].product([-1,1]).all? do |side,vertical|
      corner=point.dup;corner[axis]+=side*width/2;corner[2]+=vertical*half_height
      member_contains_point?(part,corner)
    end
  end

  def tail_infill_fit_source(solver,profile,row,axis,direction,seam,width,depth)
    cross=1-axis;index=direction>0 ? 0 : -1
    parts=row.entities.grep(Sketchup::Group)
    tops=parts.select{|part|part.name.match?(/top chord/i)}.filter_map{|part|tail_infill_end_face(part,cross,direction,seam:seam)}
    return unless tops.one?
    top=tops.first;fitted=Marshal.load(Marshal.dump(profile))
    fitted[:top][index]=tail_infill_move_endpoint(fitted[:top],index,cross,top[:coordinate])
    a,b=index.zero? ? fitted[:top].first(2) : fitted[:top].last(2)
    slope=(b[2]-a[2])/(b[cross]-a[cross])
    return unless tail_infill_section_inside?(top[:part],fitted[:top][index],axis,width,depth*Math.sqrt(1+slope*slope)/2)
    posts=parts.select{|part|part.get_attribute(solver::D,'member_role')=='wall_terminal_web'}.filter_map do |part|
      face=tail_infill_end_face(part,cross,direction);next unless face
      point=tail_infill_move_endpoint(profile[:bottom],index,cross,face[:coordinate])
      face.merge(point:point) if tail_infill_section_inside?(part,point,axis,width,depth/2)
    end
    return unless posts.one?
    post=posts.first;fitted[:bottom][index]=post[:point]
    if fitted[:board]
      fitted[:board][:coordinates][index]=tail_infill_move_endpoint(fitted[:board][:coordinates],index,cross,post[:coordinate])
    end
    raise 'Tail infill must not invent a wall terminal' if Array(fitted[:wall_terminals]).any?{|terminal|terminal[:role]==:wall}
    {profile:fitted,top:top[:part],post:post[:part]}
  end

  def tail_infill_overlap!(solver,created,retained)
    parts=created.flat_map{|frame|solver.descendant_member_groups(frame)}
    raise 'Tail infill contains an open stock member' unless parts.all?{|_frame,part|part.manifold?}
    parts.each do |_frame,part|
      retained.each do |_old_frame,old|
        a=part.bounds;b=old.bounds
        next unless 3.times.all?{|i|[a.max[i],b.max[i]].min-[a.min[i],b.min[i]].max>1.0e-6}
        raise 'Tail infill overlaps retained full stock' if manual_profile_overlap?(part,old)
      end
    end
    parts.combination(2).each do |(a_parent,a),(b_parent,b)|
      next if a_parent==b_parent
      raise 'Tail infill frames overlap each other' if manual_profile_overlap?(a,b)
    end
  end

  def build_connected_tail_infills(solver,root,parameters,material,fields,blocks,tops,all_hips)
    count=0;created=[];infill_frames=[];retained=solver.descendant_member_groups(root)
    fields.select{|field|field[:tail_infill]}.each do |field|
      info=field.fetch(:tail_infill);axis=info[:axis];cross=1-axis
      source=fields.find{|item|item[:id]==info[:source_section_id]};parent=fields.find{|item|item[:id]==info[:parent_section_id]}
      raise 'Tail infill lost its source or receiving section' unless source && parent
      source_block=blocks.fetch(source[:id]);rows=tail_infill_primary_rows(solver,source_block,axis)
      p=parameters.merge('_regional_profile_unclipped'=>true)
      template=rows.filter_map{|row|items=tail_infill_profiles(solver,p,field,parent,row[:station]);items.first if items.one? && items.first[:board]}.first
      raise 'Tail infill has no genuine stock profile' unless template
      closing=root.entities.grep(Sketchup::Group).select do |frame|
        frame.get_attribute(solver::D,'section_id')==source[:id] && frame.get_attribute(solver::D,'supporting_section')==info[:opposite_parent_id]
      end.flat_map{|frame|solver.descendant_member_groups(frame).map(&:last)}.select{|part|part.name=='Inclined valley side board'}
      vertices=closing.flat_map{|part|part.entities.grep(Sketchup::Face).flat_map{|face|face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}}}
      width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));spacing=Float(p.fetch('frame_spacing_mm',600))
      required=tail_infill_required_station(rows.map{|row|row[:station]},vertices,template,axis,info[:entry_direction],width,info[:clearance_mm])
      unless rows.any?{|row|(row[:station]-required).abs<=1.0e-6}
        raise 'Tail required row violates primary stock separation' if rows.any?{|row|(row[:station]-required).abs<width+info[:clearance_mm]-1.0e-6}
        stations=(rows.map{|row|row[:station]}+[required]).sort
        raise 'Tail required row violates primary cadence' unless stations.each_cons(2).all?{|a,b|b-a<=spacing+1.0e-6}
        primary=rectangle_context(p,source).first.merge('_abutment_height_parameters'=>source[:height_controls])
        raw=primary_section_profile(source,axis,required,primary,seating:solver.roof_frame_seating_mm(primary))
        profiles=regional_profile_rows(raw,primary,source.fetch(:body_regions))
        raise 'Tail required ordinary row has no unique full profile' unless profiles.one?
        hip_roles=section_hip_receivers(tops.fetch(source[:id])+Array(p['_abutment_upper_receivers']),primary)
        family=profiles.first[:truncated] ? 'truncated_truss' : 'common_truss'
        built=build_full_profile(solver,source_block,primary,profiles.first,material,family,'Complete primary required tail support',
          receivers:tops.fetch(source[:id])+Array(p['_abutment_upper_receivers']),hips:hip_roles[:own],all_hips:hip_roles[:all])
        raise 'Tail required ordinary row failed its unchanged builder' unless built
        created<<built;count+=1;rows<<{frame:built,station:required};rows.sort_by!{|row|row[:station]}
        source[:required_support_stations]=(Array(source[:required_support_stations])+[required]).uniq
      end
      seam=source[:body_regions].map{|rect|rect[info[:attachment_direction]>0 ? :max : :min][cross]}.then{|values|info[:attachment_direction]>0 ? values.max : values.min}
      selected=[]
      rows.each do |row|
        items=tail_infill_profiles(solver,p,field,parent,row[:station]);next unless items.one?
        profile=items.first;next unless valley_profile_fits?(profile,p,[],[])
        board_edge=tail_infill_board_bounds(profile.fetch(:board),axis).map{|v|v*info[:entry_direction]}.min
        closing_edge=vertices.map{|point|point[axis]*info[:entry_direction]}.max
        next if board_edge<closing_edge+info[:clearance_mm]-1.0e-6
        fitted=tail_infill_fit_source(solver,profile,row[:frame],axis,info[:attachment_direction],seam,width,depth)
        next unless fitted
        local=p.merge('perimeter_mm'=>p.fetch('_abutment_physical_parameters').fetch('perimeter_mm'),
          '_abutment_height_parameters'=>source[:height_controls])
        frame=build_full_profile(solver,root,local,fitted[:profile],material,'valley_overbuild_truss','Regional bounded tail infill',
          receivers:[fitted[:top],fitted[:post]],hips:[],all_hips:all_hips,require_web:false)
        raise 'Tail infill failed its unchanged builder' unless frame
        parts=frame.entities.grep(Sketchup::Group)
        top_area=parts.select{|part|part.name.match?(/top chord/i)}.sum{|part|manual_profile_contact_area(part,fitted[:top])}
        bottom=parts.find{|part|part.get_attribute(solver::D,'member_role')=='structural_bottom_chord'}
        bottom_area=bottom && manual_profile_contact_area(bottom,fitted[:post])
        raise 'Tail infill has no finite source chord/post bearing' unless top_area>1.0e-6 && bottom_area && bottom_area>1.0e-6
        frame.set_attribute(solver::D,'section_id',field[:id]);frame.set_attribute(solver::D,'supporting_section',parent[:id])
        frame.set_attribute(solver::D,'source_receiver_contacts_json',[
          {receiver_pid:fitted[:top].persistent_id,area_mm2:top_area,role:'top'},
          {receiver_pid:fitted[:post].persistent_id,area_mm2:bottom_area,role:'bottom'}].to_json)
        created<<frame;infill_frames<<frame;selected<<row[:station];count+=1
      end
      raise 'Tail required support has no fitted infill course' unless selected.any?{|station|(station-required).abs<=1.0e-6}
      raise 'Tail fitted infill courses exceed selected spacing' unless selected.sort.each_cons(2).all?{|a,b|b-a<=spacing+1.0e-6}
      field[:fitted_infill_stations]=selected
    end
    tail_infill_overlap!(solver,created,retained) unless created.empty?
    {count:count,frames:infill_frames}
  end

  def validate_connected_tail_infill_boards(solver,frames)
    frames.each do |frame|
      boards=frame.entities.grep(Sketchup::Group).select{|part|part.name=='Inclined valley side board'}
      raise 'Tail infill has no actual receiving board' if boards.empty?
      boards.each do |board|
        contacts=JSON.parse(board.get_attribute(solver::D,'regional_support_contacts_json') || '[]')
        raise 'Tail infill board has no finite parent bearing' if contacts.empty? || contacts.any?{|row|row['area_mm2']<=1.0e-6}
      end
    end
  end

  def connected_wall_creeper_controls(fields,parameters,network)
    polygon=parameters.fetch('perimeter_mm');walls=Array(parameters['abutment_edges'])
    roof=SolidBuildingGroupBuild::CompoundRoof;points=roof.parameter_points(parameters)
    fields.select{|field|!field[:complete_primary] && !field[:body_regions].empty?}.each do |field|
      field[:upper_creeper_courses]=rectangle_context(parameters,field).last.fetch('hip').filter_map do |control|
        toe=control.min_by(&:last)
        real_eave=polygon.each_index.any? do |index|
          next false if walls.include?(index)
          a,b=polygon[index],polygon[(index+1)%polygon.length]
          2.times.any?{|axis|(a[axis]-b[axis]).abs<=0.1 && (toe[axis]-a[axis]).abs<=0.1 && toe[1-axis].between?(*[a[1-axis],b[1-axis]].minmax)}
        end
        next unless real_eave
        next unless (0..20).all? do |index|
          q=control.first.zip(control.last).map{|x,y|x+(y-x)*index/20.0}
          roof.projected_polygon_contains_mm?(*q.first(2),polygon) &&
            q[2]<=polygon.first[2]+roof.roof_height_mm(*q.first(2),points,walls)*Math.tan(Float(parameters['pitch_degrees']).degrees)+0.1
        end
        matches=Array(network['hip']).select do |edge|
          edge.all?{|q|q[2]>polygon.first[2]+0.1} && finite_course_contains?(control,edge) &&
            [0,0.25,0.5,0.75,1].all? do |fraction|
              q=edge.first.zip(edge.last).map{|x,y|x+(y-x)*fraction};own=rectangular_height(field,*q.first(2))
              own && (polygon.first[2]+own*Math.tan(Float(parameters['pitch_degrees']).degrees)-q[2]).abs<=0.1
            end
        end
        next if matches.empty?
        raise 'Regional controlled hip has ambiguous actual receiver' unless matches.one?
        next if field[:hip_courses].any?{|owned,_piece|finite_course_contains?(owned,control)}
        {control_edge:control,actual_edge:matches.first}
      end
    end
  end

  def connected_wall_local_plan(parameters,network,walls)
    polygon=parameters.fetch('perimeter_mm');a,b,c,d,e=(0..4).map{|offset|polygon[(walls.first+offset)%polygon.length]}
    return unless a[1]==b[1] && b[0]==c[0] && c[1]==d[1] && d[0]==e[0] && a[0]>b[0] && c[1]>b[1] && c[0]>d[0] && e[1]>d[1]
    front=polygon.each_index.reject{|i|walls.include?(i)}.filter_map do |i|
      u,v=polygon[i],polygon[(i+1)%polygon.length]
      u[1] if (u[1]-v[1]).abs<0.001 && u[1]<a[1] && [u[0],v[0]].min<=d[0] && [u[0],v[0]].max>=a[0]
    end.max
    return unless front
    return_edge=(walls.last+1)%polygon.length;r,s=polygon[return_edge],polygon[(return_edge+1)%polygon.length]
    return unless r[1]==s[1] && s[0]>r[0] && !walls.include?(return_edge)
    candidate=plan(parameters,network);baseline=candidate.fetch(:fields)
    return unless baseline.length==4 && baseline.count{|field|field[:axis]==1}==1
    fields=Marshal.load(Marshal.dump(baseline)).map do |field|
      field.merge(regional_role: :regional_main,body_regions:[{min:field[:min].dup,max:field[:max].dup}],
        height_regions:[{min:field[:virtual_min].dup,max:field[:virtual_max].dup}],regional_parent_regions:[],overbuild_regions:[])
    end
    left=polygon.map(&:first).min;shift=d[0]-(e[1]-d[1])
    specs=[[[left,front],[a[0],2*a[1]-front],[left,front],[a[0],a[1]],:front_wall_reflection,walls[0]],
      [[shift,front],[2*b[0]-shift,2*c[1]-front],[shift,front],[b[0],c[1]],:corner_source_reflection,walls[1]],
      [[left,front],[2*d[0]-left,e[1]],[left,front],[b[0],e[1]],:return_wall_reflection,walls[3]]]
    derived=specs.map do |lo,hi,body_lo,body_hi,source,wall_edge|
      regions=rectangles(polygon,0).filter_map{|rect|regional_rectangle_intersection(rect,{min:body_lo,max:body_hi})}
      field={id:fields.length,axis:0,construction_axis:0,min:body_lo,max:body_hi,virtual_min:lo,virtual_max:hi,
        gable_ends:[],regional_role: :wall_main,body_regions:regions,height_regions:regions,
        regional_parent_regions:[],overbuild_regions:[],measured_source:{source:source,wall_edge:wall_edge}}
      rectangle_context(parameters,field);fields<<field;field
    end
    front_field,corner,root=derived
    upper=fields.find{|field|field[:axis]==1}
    tail=fields.first(4).find{|field|field[:min][1]>=root[:max][1]-0.1}
    return unless tail && tail[:axis]==0
    root.merge!(regional_root:true,complete_primary:true,regional_role: :regional_main)
    front_field.merge!(regional_root:true,body_regions:[{min:[root[:max][0],front_field[:min][1]],max:front_field[:max].dup}])
    upper[:body_regions]=[{min:[upper[:min][0],root[:max][1]],max:upper[:max].dup}]
    base=polygon.first[2];tangent=Math.tan(Float(parameters['pitch_degrees']).degrees)
    receiving=Array(network['ridge']).select do |edge|
      [0,0.5,1].all? do |fraction|
        q=edge.first.zip(edge.last).map{|x,y|x+(y-x)*fraction};own=rectangular_height(tail,*q.first(2))
        own && (base+own*tangent-q[2]).abs<=0.1
      end
    end
    return unless receiving.one?
    joint=receiving.first.map(&:first).min
    return unless joint<tail[:min][0] && joint>upper[:min][0]
    tail[:min]=tail[:min].dup;tail[:min][0]=joint
    tail[:body_regions]=[{min:tail[:min].dup,max:tail[:max].dup}]
    entry=regional_primary_stations([],tail,{'_abutment_physical_parameters'=>parameters},0,Float(parameters.fetch('frame_spacing_mm',600))).select{|station|station>joint}.min
    return unless entry
    clearance=entry-joint-Float(parameters.fetch('member_width_mm',45))/2
    return unless clearance>=0
    cut=joint-clearance;tail[:min][0]=cut;tail[:body_regions].first[:min][0]=cut
    upper[:max]=upper[:max].dup;upper[:max][0]=cut;upper[:body_regions].each{|rect|rect[:max]=rect[:max].dup;rect[:max][0]=cut}
    corner.merge!(body_regions:[],regional_role: :overbuild)
    [[upper,root],[tail,upper],[corner,root]].each do |child,parent|
      overlaps=child[:height_regions].product(parent[:height_regions]).filter_map{|x,y|regional_rectangle_intersection(x,y)}
      return if overlaps.empty?
      shared=Array(network['valley']).any? do |edge|
        Math.hypot(edge.last[0]-edge.first[0],edge.last[1]-edge.first[1])>Float(parameters.fetch('member_width_mm',45))+4 &&
          [0,0.25,0.5,0.75,1].all? do |fraction|
            q=edge.first.zip(edge.last).map{|x,y|x+(y-x)*fraction}
            overlaps.any?{|rect|2.times.all?{|axis|q[axis].between?(rect[:min][axis]-0.1,rect[:max][axis]+0.1)}} &&
              [child,parent].all?{|field|own=rectangular_height(field,*q.first(2));own && (base+own*tangent-q[2]).abs<=0.1}
          end
      end
      return unless shared
      rows=overlaps.map{|rect|{parent_id:parent[:id],rect:rect,axis:child[:axis],course_axis:child==corner ? 1-parent[:construction_axis] : child[:axis],side: :max}}
      child[:body_regions].empty? ? child[:overbuild_regions]=rows : child[:regional_parent_regions]=rows
    end
    selected=[upper,tail,front_field,corner,root]
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(parameters)
    maximum_error=0.0
    SolidBuildingGroupBuild::CompoundRoof.precise_partition_cells(points,walls).each do |cell|
      probes=cell+[[cell.sum(&:first)/cell.length,cell.sum(&:last)/cell.length]]
      centre=probes.last
      owners=selected.count{|field|field[:body_regions].any?{|rect|2.times.all?{|axis|centre[axis]>rect[:min][axis]-0.001 && centre[axis]<rect[:max][axis]+0.001}}}
      raise 'Connected wall sections do not uniquely own the physical roof' unless owners==1
      probes.each do |x,y|
        offered=selected.filter_map{|field|field[:height_regions].any?{|rect|x.between?(rect[:min][0]-0.001,rect[:max][0]+0.001)&&y.between?(rect[:min][1]-0.001,rect[:max][1]+0.001)} ? rectangular_height(field,x,y) : nil}.max
        expected=SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(x,y,points,walls)
        raise 'Connected wall sections do not match the accepted roof' unless offered && (offered-expected).abs<=0.1
        maximum_error=[maximum_error,(offered-expected).abs].max
      end
    end
    {plan:{fields:selected,error_mm:maximum_error,complete_primary_section:root[:id],tail_joint_datum:{receiving_plane:joint,internal_body_plane:cut,existing_clearance_mm:clearance}}}
  end

  def plan(parameters,network,sample_parameters: nil)
    parameters=parameters.merge('perimeter_mm'=>parameters.fetch('perimeter_mm').map{|row|row.map{|v|Float(v)}})
    sample_parameters ||= parameters
    polygon=sample_parameters.fetch('perimeter_mm')
    points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(sample_parameters)
    inactive=Array(sample_parameters['gable_edges'])+Array(sample_parameters['abutment_edges'])
    xs=polygon.map(&:first).minmax;ys=polygon.map{|p|p[1]}.minmax
    samples=[]
    x=xs.first+150
    while x<xs.last
      y=ys.first+150
      while y<ys.last
        samples<<[x,y,SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(x,y,points,inactive)] if inside?(x,y,polygon)
        y+=600
      end
      x+=600
    end
    return {fields:[],error_mm:1.0e100} if samples.empty?
    evaluate=lambda do |axis,continuation|
      blocks=fields(parameters,network,axis,continue_through: continuation)
      errors=samples.map{|x,y,h|((blocks.filter_map{|f|height(f,x,y)}.max || 0)-h).abs}
      {axis:axis,fields:blocks,error_mm:errors.max,mean_error_mm:errors.sum/errors.length,samples:samples.length,continued:continuation}
    end
    candidates=[0,1,:largest].map{|axis|evaluate.call(axis,false)}
    # A surface-equivalent largest rectangle can absorb an intermediate hip end.
    candidates += [0,1,:largest].map{|axis|evaluate.call(axis,true)}
    preferred = if parameters['truss_section_layout'] == 'largest'
      candidates.find { |candidate| candidate[:axis] == :largest && candidate[:error_mm] <= 0.1 }
    end
    selected = preferred || candidates.min_by do |candidate|
      crosswise_expansion=candidate[:fields].sum do |field|
        cross=1-field[:axis]
        1.0-(field[:max][cross]-field[:min][cross])/(field[:virtual_max][cross]-field[:virtual_min][cross])
      end
      [candidate[:error_mm] <= 0.1 ? 0 : candidate[:error_mm], crosswise_expansion, candidate[:fields].length,
       candidate[:axis] == :largest ? 1 : 0,
       -candidate[:fields].map { |field| field[:max][field[:axis]] - field[:min][field[:axis]] }.max,
       candidate[:continued] ? 1 : 0]
    end
    complete_primary_support(parameters,selected).merge(candidates: candidates.map { |candidate| candidate.reject { |key, _| key == :fields } })
  end

  def physical_row_intervals(polygon,axis,station)
    across=1-axis
    hits=polygon.each_with_index.filter_map do |a,index|
      b=polygon[(index+1)%polygon.length]
      next unless (a[axis]<=station && station<b[axis]) || (b[axis]<=station && station<a[axis])
      a[across]+(b[across]-a[across])*(station-a[axis])/(b[axis]-a[axis]).to_f
    end.sort
    raise 'Wall row has an unpaired perimeter crossing' unless hits.length.even?
    hits.each_slice(2).select{|lo,hi|hi-lo>1.0e-6}
  end

  # Fit profiles before building timber, rather than cutting disconnected chord ends afterwards.
  def abutment_row_profiles(profile,parameters)
    polygon=parameters.fetch('perimeter_mm');axis=profile.fetch(:axis);across=1-axis
    station=profile.fetch(:bottom).first[axis];width=Float(parameters.fetch('member_width_mm',45))
    intervals=[profile[:bottom].map{|point|point[across]}.minmax]
    [station-width/2,station,station+width/2].each do |course|
      limits=physical_row_intervals(polygon,axis,course)
      intervals=intervals.flat_map{|a,b|limits.filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>1.0e-6}}
    end
    at=lambda do |line,u|
      first,last=line.each_cons(2).find{|a,b|lo,hi=[a[across],b[across]].minmax;u.between?(lo-1.0e-6,hi+1.0e-6)}
      raise 'Wall limit lies outside the complete truss profile' unless first && last
      u=[[u,[first[across],last[across]].min].max,[first[across],last[across]].max].min
      fraction=(u-first[across])/(last[across]-first[across]).to_f
      first.zip(last).map{|a,b|a+(b-a)*fraction}
    end
    intervals.map do |lo,hi|
      original=profile[:bottom].map{|point|point[across]}.minmax
      terminal=profile[:manual_wall_terminal]
      terminals=terminal && [lo,hi].any? { |value| (value-terminal[:coordinate]).abs<=0.1 } ? [terminal] : []
      [lo,hi].each_with_index do |value,index|
        next if (value-original[index]).abs<=1.0e-6
        xy=[0,0];xy[axis]=station;xy[across]=value
        edge=(0...polygon.length).find do |i|
          a=polygon[i];b=polygon[(i+1)%polygon.length]
          (a[across]-value).abs<=0.1 && (b[across]-value).abs<=0.1 && station.between?(*[a[axis],b[axis]].minmax)
        end
        raise PhysicalProfileBoundaryError,"Clipped profile end has no actual physical boundary: axis #{axis}, station #{station}, coordinate #{value}" unless edge
        terminals<<{side:index.zero? ? :min : :max,edge:edge,coordinate:value,role:Array(parameters['abutment_edges']).include?(edge) ? :wall : :eave}
      end
      top=[at.call(profile[:top],lo)]+profile[:top].select{|point|point[across]>lo+1.0e-6 && point[across]<hi-1.0e-6}+[at.call(profile[:top],hi)]
      fitted=profile.merge(top:top,bottom:[at.call(profile[:bottom],lo),at.call(profile[:bottom],hi)],wall_terminals:terminals)
      fitted[:truncated]=top.each_cons(2).any?{|a,b|(a[2]-b[2]).abs<=1.0e-6}
      if profile[:board]
        board=profile[:board]
        fitted[:board]=board.merge(coordinates:[at.call(board[:coordinates],lo),at.call(board[:coordinates],hi)])
      end
      fitted
    end
  end

  # Body ownership is clipped before stock is built. An internal region edge is
  # an attachment terminal, never a newly invented exterior eave or hip.
  def regional_profile_rows(profile,parameters,regions,reject_corner: false)
    physical=parameters.fetch('_abutment_physical_parameters')
    axis=profile[:axis];cross=1-axis;station=profile[:bottom].first[axis]
    width=Float(parameters.fetch('member_width_mm',45))
    physical_rows=abutment_row_profiles(profile,physical)
    physical_rows.flat_map do |row|
      intervals=[row[:bottom].map{|point|point[cross]}.minmax]
      [station-width/2,station,station+width/2].each do |probe|
        owned=regions.filter_map do |region|
          next unless probe.between?(region[:min][axis]-0.1,region[:max][axis]+0.1)
          [region[:min][cross],region[:max][cross]]
        end.sort
        merged=[];owned.each{|a,b|!merged.empty? && a<=merged.last[1]+0.1 ? merged.last[1]=[merged.last[1],b].max : merged<<[a,b]}
        intervals=intervals.flat_map{|a,b|merged.filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>0.1}}
      end
      at=lambda do |line,u|
        a,b=line.each_cons(2).find{|x,y|lo,hi=[x[cross],y[cross]].minmax;u.between?(lo-1.0e-6,hi+1.0e-6)}
        raise 'Regional terminal lies outside its full profile' unless a && b
        u=[[u,[a[cross],b[cross]].min].max,[a[cross],b[cross]].max].min
        fraction=(u-a[cross])/(b[cross]-a[cross]).to_f
        a.zip(b).map{|x,y|x+(y-x)*fraction}
      end
      original=row[:bottom].map{|point|point[cross]}.minmax
      intervals.map do |lo,hi|
        terminals=Array(row[:wall_terminals]).select{|end_point|end_point[:coordinate].between?(lo-0.1,hi+0.1)}
        [lo,hi].each_with_index{|value,index|terminals<<{side:index.zero? ? :min : :max,coordinate:value,role: :attachment} if (value-original[index]).abs>0.1}
        top=[at.call(row[:top],lo)]+row[:top].select{|point|point[cross]>lo+1.0e-6 && point[cross]<hi-1.0e-6}+[at.call(row[:top],hi)]
        fitted=row.merge(top:top,bottom:[at.call(row[:bottom],lo),at.call(row[:bottom],hi)],wall_terminals:terminals,
          truncated:top.each_cons(2).any?{|a,b|(a[2]-b[2]).abs<1.0e-6})
        fitted[:board]=row[:board].merge(coordinates:[at.call(row[:board][:coordinates],lo),at.call(row[:board][:coordinates],hi)]) if row[:board]
        field=Array(parameters['_abutment_section_fields']).find{|item|item[:id]==profile[:section_id]}
        if field && field.dig(:measured_source,:source)==:corner_source_reflection
          edge=field[:measured_source][:wall_edge]
          if Array(physical['abutment_edges']).include?(edge)
            a,b=physical['perimeter_mm'].values_at(edge,(edge+1)%physical['perimeter_mm'].length)
            span=[a[axis],b[axis]].minmax
            if (a[cross]-b[cross]).abs<=0.001 && station-width/2>=span.first && station+width/2<=span.last
              side=[:min,:max].min_by{|candidate|(fitted[:bottom].map{|point|point[cross]}.minmax[candidate==:min ? 0 : 1]-a[cross]).abs}
              endpoint=fitted[:bottom].map{|point|point[cross]}.minmax[side==:min ? 0 : 1]
              gap=(a[cross]-endpoint)*(side==:max ? 1 : -1)
              if (gap-1.0).abs<=1.0e-6
                terminal={side:side,edge:edge,coordinate:a[cross],role: :wall}
                fitted=fitted.merge(manual_wall_terminal:terminal,manual_wall_receiver:true,wall_terminals:(Array(fitted[:wall_terminals])+[terminal]).uniq)
              end
            end
          end
        end
        fitted
      end
    end
  rescue PhysicalProfileBoundaryError
    raise unless reject_corner
    []
  end
  def physical_profile(profile,parameters)
    physical=parameters['_abutment_physical_parameters']
    return profile unless physical
    rows=abutment_row_profiles(profile,physical)
    raise 'One section row spans multiple wall-separated bays' if rows.length>1
    rows.first
  end

  def physical_field_has_body?(field,parameters)
    physical=parameters['_abutment_physical_parameters'];return true unless physical
    polygon=physical.fetch('perimeter_mm')
    cuts=2.times.map{|axis|([field[:min][axis],field[:max][axis]]+polygon.map{|point|point[axis]}).select{|value|value.between?(field[:min][axis],field[:max][axis])}.uniq.sort}
    cuts[0].each_cons(2).any?{|a,b|cuts[1].each_cons(2).any?{|c,d|inside?((a+b)/2.0,(c+d)/2.0,polygon)}}
  end

  # Physical wall edges stay walls even when a calculation rectangle continues beyond them.
  def physical_section_boundaries(field,parameters)
    polygon=parameters.fetch('perimeter_mm');walls=Array(parameters['abutment_edges'])
    area=polygon.each_with_index.sum{|a,i|b=polygon[(i+1)%polygon.length];a[0]*b[1]-b[0]*a[1]}
    raise 'Physical section perimeter has no winding' if area.abs<1.0e-6
    result=[]
    polygon.each_with_index do |a,index|
      b=polygon[(index+1)%polygon.length];axis=(a[0]-b[0]).abs<1.0e-6 ? 1 : 0;cross=1-axis
      raise 'Physical section boundary must be orthogonal' if (a[cross]-b[cross]).abs>1.0e-6
      next unless a[cross].between?(field[:min][cross]-0.1,field[:max][cross]+0.1)
      lo=[[a[axis],b[axis]].min,field[:min][axis]].max;hi=[[a[axis],b[axis]].max,field[:max][axis]].min
      next unless hi-lo>1.0e-6
      first=a.first(2).dup;last=b.first(2).dup
      first[axis]=b[axis]>a[axis] ? lo : hi;last[axis]=b[axis]>a[axis] ? hi : lo
      normal=[-(b[1]-a[1]),b[0]-a[0]].map{|v|v/(b[axis]-a[axis]).abs*(area<=>0)}
      next unless 2.times.all?{|i|((first[i]+last[i])/2.0+normal[i]*0.2).between?(field[:min][i]-0.1,field[:max][i]+0.1)}
      result<<{first:first,last:last,role:walls.include?(index) ? :wall : :eave,edge:index,inward:normal}
    end
    2.times do |axis|
      cross=1-axis
      [:min,:max].each do |side|
        at=field[side][axis]
        cuts=([field[:min][cross],field[:max][cross]]+polygon.map{|point|point[cross]}).select{|value|value.between?(field[:min][cross],field[:max][cross])}.uniq.sort
        cuts.each_cons(2) do |lo,hi|
          centre=[0.0,0.0];centre[axis]=at;centre[cross]=(lo+hi)/2.0
          next if result.any?{|row|(row[:first][axis]-at).abs<=0.1 && (row[:last][axis]-at).abs<=0.1 && centre[cross].between?(*[row[:first][cross],row[:last][cross]].minmax)}
          # Probe toward this field, never across a wall into the neighbouring void.
          probe=centre.dup;probe[axis]+=side==:min ? 0.2 : -0.2
          next unless physical_row_intervals(polygon,axis,probe[axis]).any?{|a,b|centre[cross]>a && centre[cross]<b}
          first=centre.dup;last=centre.dup;first[cross]=lo;last[cross]=hi
          normal=[0,0];normal[axis]=side==:min ? 1 : -1
          result<<{first:first,last:last,role: :attachment,edge:nil,inward:normal}
        end
      end
    end
    result
  end

  def abutment_upper_courses(solver,parameters,network)
    physical=parameters.fetch('_abutment_physical_parameters')
    polygon=physical.fetch('perimeter_mm');perimeter=solver.perimeter_points(parameters['_abutment_height_parameters'] || physical)
    bounds={min:2.times.map{|i|polygon.map{|point|point[i]}.min},max:2.times.map{|i|polygon.map{|point|point[i]}.max}}
    boundaries=physical_section_boundaries(bounds,physical);walls=boundaries.select{|row|row[:role]==:wall}
    inactive=Array(physical['gable_edges'])+Array(physical['abutment_edges'])
    pitch=Float(physical.fetch('pitch_degrees')).degrees;spacing=Float(physical.fetch('frame_spacing_mm',600))
    width=Float(physical.fetch('member_width_mm',45));depth=Float(physical.fetch('truss_chord_depth_mm',140))
    drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(physical)
    scoped=parameters['_closed_return_wall_upper_owned']
    if scoped
      raise 'Prepared wall upper courses require a finite closed-return source' unless physical.dig('stepped_abutment_layout','closed_return_wall_pids')&.any? &&
        Array(parameters['_abutment_section_fields']).any?{|field|field[:regional_closed_return_ownership] && field[:regional_role]==:wall_main}
    end
    courses=boundaries.select{|row|row[:role]==:eave}.flat_map do |boundary|
      a,b=boundary.values_at(:first,:last);run=Math.hypot(b[0]-a[0],b[1]-a[1]);next [] if run<spacing
      margin=[spacing/2,width].max
      stations=scoped ? abutment_station_grid(margin,run-margin,spacing) : solver.station_distances(run,spacing,margin)
      stations.filter_map do |distance|
        start=a.zip(b).map{|x,y|x+(y-x)*distance/run}
        finish=solver.trace_from_eave_to_skeleton(start,boundary[:inward],boundary[:edge],perimeter,inactive,pitch)
        next unless finish
        wall=walls.min_by{|row|solver.point_segment_distance_2d(finish,row[:first],row[:last])}
        next unless wall && solver.point_segment_distance_2d(finish,wall[:first],wall[:last])<=5.0
        span=Math.hypot(finish[0]-start[0],finish[1]-start[1]);next if span<spacing/2
        # The saved height field owns the high side, including reversed wall returns.
        ends=[start,finish].map{|point|[point[0],point[1],polygon.first[2]+SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(point[0],point[1],perimeter,inactive)*Math.tan(pitch)-drop]}
        raise 'Abutment upper course falls into its wall' if ends.last[2]<ends.first[2]-0.1
        {coordinates:ends,eave_edge:boundary[:edge],wall_edge:wall[:edge],inward:boundary[:inward],wall_inward:wall[:inward]}
      end
    end
    if parameters['_closed_return_wall_upper_keys']
      raise 'Prepared wall upper courses require a finite closed-return source' unless parameters['_closed_return_wall_upper_owned']
      keys=parameters.fetch('_closed_return_wall_upper_keys')
      courses.select!{|course|keys.include?(wall_upper_course_key(course))}
      raise 'Prepared wall upper course changed before construction' unless courses.length==keys.length
    end
    courses
  end

  def wall_upper_course_key(course)
    [course.fetch(:eave_edge),course.fetch(:wall_edge),course.fetch(:coordinates).flatten.map{|value|value.round(6)}]
  end

  def finite_member_line_interval(planes,line)
    return unless !planes.empty? && line.length==2
    lo=0.0;hi=1.0;a,b=line
    planes.each do |plane|
      first=plane.first(3).zip(a).sum{|n,v|n*v}+plane[3]
      change=plane.first(3).zip(a,b).sum{|n,x,y|n*(y-x)}
      return if change.abs<=1.0e-12 && first>1.0e-6
      next if change.abs<=1.0e-12
      fraction=-first/change
      change>0 ? hi=[hi,fraction].min : lo=[lo,fraction].max
      return if hi-lo<=1.0e-6
    end
    [lo,hi]
  end

  def wall_upper_fitted_line(course)
    a,b=course.fetch(:coordinates);delta=b.zip(a).map{|x,y|x-y};lo=0.0;hi=1.0
    [[:first,:inward],[:last,:wall_inward]].each do |point_key,normal_key|
      point=course[:coordinates].send(point_key);normal=course.fetch(normal_key)
      offset=normal.zip(a,point).sum{|n,x,y|n*(x-y)}-2
      change=normal.zip(delta).sum{|n,v|n*v}
      raise 'Wall upper course has no finite existing end fit' if change.abs<=1.0e-12
      fraction=-offset/change
      change>0 ? lo=[lo,fraction].max : hi=[hi,fraction].min
    end
    raise 'Wall upper course loses its finite span at existing end cuts' unless hi>lo
    [lo,hi].map{|t|a.zip(delta).map{|x,v|x+t*v}}
  end

  def wall_upper_stock_vertices(course,width,depth)
    a,b=wall_upper_fitted_line(course);dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy)
    raise 'Wall upper course has no finite plumb-stock run' unless run>1.0
    half=depth*Math.sqrt(1+((b[2]-a[2])/run)**2)/2.0
    [a,b].flat_map{|point|[-1,1].product([-1,1]).map{|side,vertical|[point[0]-side*dy/run*width/2,point[1]+side*dx/run*width/2,point[2]+vertical*half]}}
  end

  def closed_return_wall_upper_courses(solver,parameters,network,fields,parts)
    physical=parameters.fetch('_abutment_physical_parameters')
    return [] unless physical.dig('stepped_abutment_layout','closed_return_wall_pids')&.any?
    sources=fields.select{|field|field[:regional_closed_return_ownership] && field[:regional_role]==:wall_main}
    return [] if sources.empty?
    roof=SolidBuildingGroupBuild::CompoundRoof
    points=solver.perimeter_points(physical);inactive=Array(physical['gable_edges'])+Array(physical['abutment_edges'])
    spacing=Float(physical.fetch('frame_spacing_mm',600));width=Float(physical.fetch('member_width_mm',45));depth=Float(physical.fetch('truss_chord_depth_mm',140))
    existing=parts.select{|part|part.name.match?(/top chord|upper chord|upper rafter/i)}.map{|part|member_planes(part)}
    selected=abutment_upper_courses(solver,parameters.merge('_closed_return_wall_upper_owned'=>true),network).filter_map do |course|
      a,b=course.fetch(:coordinates);matches=sources.select do |field|
        axis=field.fetch(:construction_axis,field[:axis]);cross=1-axis
        next false unless (a[cross]-b[cross]).abs<=0.1 && [:min,:max].any?{|side|(a[axis]-field["virtual_#{side}".to_sym][axis]).abs<=0.1}
        wall=physical.fetch('perimeter_mm').values_at(course[:wall_edge],(course[:wall_edge]+1)%physical['perimeter_mm'].length)
        next false unless (wall.first[axis]-wall.last[axis]).abs<=0.1
        (0..20).all? do |index|
          q=solver.interpolate(a,b,index/20.0)
          [-width/2,0,width/2].all? do |offset|
            probe=q.dup;probe[cross]+=offset
            own=height(field,*probe.first(2))
            roof.projected_polygon_contains_mm?(*probe.first(2),physical['perimeter_mm']) && own &&
              (own-roof.roof_height_mm(*probe.first(2),points,inactive)).abs<=0.1
          end
        end
      end
      next if matches.empty?
      raise 'Wall upper course has ambiguous source ownership' unless matches.one?
      line=wall_upper_fitted_line(course)
      stock=wall_upper_stock_vertices(course,width,depth)
      next if existing.any?{|planes|!planes.empty? && stock.all?{|point|planes.all?{|plane|plane.first(3).zip(point).sum{|n,v|n*v}+plane[3]<=1.0e-6}}}
      intervals=existing.filter_map{|planes|finite_member_line_interval(planes,line)}.sort
      merged=[];intervals.each{|lo,hi|!merged.empty? && lo<=merged.last[1]+1.0e-6 ? merged.last[1]=[merged.last[1],hi].max : merged<<[lo,hi]}
      raise 'Wall upper course needs a bounded existing-stock junction' unless merged.empty?
      course.merge(source_section:matches.first[:id],station_axis:1-matches.first.fetch(:construction_axis,matches.first[:axis]))
    end
    selected.group_by{|course|[course[:source_section],course[:eave_edge],course[:wall_edge]]}.each_value do |courses|
      axis=courses.first.fetch(:station_axis);stations=courses.map{|course|course[:coordinates].first[axis]}.sort
      raise 'Finite wall upper-course setout exceeds selected spacing' unless stations.each_cons(2).all?{|a,b|b-a<=spacing+0.1}
    end
    selected
  end

  def build_closed_return_wall_upper_courses(solver,root,parameters,network,material,fields)
    retained=solver.descendant_member_groups(root).map(&:last)
    courses=closed_return_wall_upper_courses(solver,parameters,network,fields,retained)
    return [] if courses.empty?
    prepared=parameters.merge('_closed_return_wall_upper_owned'=>true,'_closed_return_wall_upper_keys'=>courses.map{|course|wall_upper_course_key(course)})
    created=build_abutment_upper_courses(solver,root,prepared,network,material,include_high:false,include_main:false)
    raise 'Finite wall upper-course builder lost a prepared course' unless created.length==courses.length
    created.each_with_index do |part,index|
      raise 'Finite wall upper course is not closed full stock' unless part.manifold?
      raise 'Finite wall upper course intersects accepted timber' if retained.any?{|old|manual_profile_overlap?(part,old)}
      part.set_attribute(solver::D,'supporting_section',courses[index][:source_section])
    end
    raise 'Finite wall upper courses intersect each other' if created.combination(2).any?{|a,b|manual_profile_overlap?(a,b)}
    created
  end

  def build_abutment_upper_courses(solver,root,parameters,network,material,include_high: true,include_main: true)
    physical=parameters.fetch('_abutment_physical_parameters')
    width=Float(physical.fetch('member_width_mm',45));depth=Float(physical.fetch('truss_chord_depth_mm',140))
    parts=abutment_upper_courses(solver,parameters,network).map.with_index do |course,index|
      holder=root.entities.add_group;holder.name="Wall-aware upper course #{index+1}";holder.layer=root.layer
      part=solver.plumb_member(holder,'Abutment upper chord',course[:coordinates],width,depth,material,holder.layer)
      raise 'Abutment upper course could not be built' unless part
      [[:first,:inward],[:last,:wall_inward]].each do |end_key,normal_key|
        point=course[:coordinates].send(end_key);normal=course.fetch(normal_key)
        clip_member(part,[normal[0],normal[1],0,-normal[0]*point[0]-normal[1]*point[1]-2])
      end
      part.set_attribute(solver::D,'member_role','abutment_upper_course')
      part.set_attribute(solver::D,'bearing_edge',course[:eave_edge]);part.set_attribute(solver::D,'abutment_edge',course[:wall_edge])
      part.set_attribute(solver::D,'end_support_status','requires_connection_review')
      holder.set_attribute(solver::D,'layout','wall_abutment_upper_course');holder.set_attribute(solver::D,'requires_engineering_review',true)
      part
    end
    main=parameters.fetch('_abutment_section_fields').find{|field|field[:complete_primary]}
    if include_main
    ridge=network.fetch('ridge').fetch(main[:id]);axis=main[:axis];cross=1-axis
    low,high=ridge.map{|point|point[axis]}.minmax;inset=width/2+2
    abutment_station_grid(low+inset,high-inset,Float(parameters.fetch('frame_spacing_mm',600))).each do |station|
      first,last=ridge;fraction=(station-first[axis])/(last[axis]-first[axis]).to_f
      peak=solver.interpolate(first,last,fraction)
      [-1,1].each do |sign|
        # Continue the main receiving roof beneath the secondary layer. A valley
        # line is a roof-plane junction, not necessarily a finite timber receiver.
        ranges=[[main[:virtual_min][cross],main[:virtual_max][cross]]]
        [station-width/2,station,station+width/2].each do |probe|
          ranges=ranges.flat_map{|a,b|physical_row_intervals(physical.fetch('perimeter_mm'),axis,probe).filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>0.1}}
        end
        interval=ranges.find{|a,b|peak[cross]>a && peak[cross]<b}
        raise 'Main upper course has no full-width physical bay' unless interval
        surface=peak.dup;surface[cross]=interval[sign<0 ? 0 : 1]
        tangent=Math.tan(Float(physical.fetch('pitch_degrees')).degrees)
        surface[2]=physical.fetch('perimeter_mm').first[2]+height(main,surface[0],surface[1])*tangent
        hit={role:'physical_or_section_end',point:surface}
        valid=[0,0.25,0.5,0.75,1].all? do |t|
          point=solver.interpolate(peak,surface,t)
          own=height(main,point[0],point[1])
          own && (physical['perimeter_mm'].first[2]+own*tangent-point[2]).abs<=0.1
        end
        raise 'Main upper course crosses a different actual roof plane' unless valid
        pitch=Float(physical.fetch('pitch_degrees')).degrees;drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(physical)
        holder=root.entities.add_group;holder.name='Complete main upper rafter';holder.layer=root.layer
        part=solver.plumb_member(holder,'Main upper chord',[surface,peak].map{|x,y,z|[x,y,z-drop]},width,depth,material,holder.layer)
        raise 'Main upper course cannot form its full stock' unless part
        part.set_attribute(solver::D,'member_role','main_upper_course');part.set_attribute(solver::D,'surface_course_json',[surface,peak].to_json)
        part.set_attribute(solver::D,'terminal_target_json',hit.to_json);part.set_attribute(solver::D,'bay_span_json',[low,high].to_json)
        part.set_attribute(solver::D,'bay_key',"main:#{sign}")
        part.set_attribute(solver::D,'end_support_status','requires_connection_review')
        holder.set_attribute(solver::D,'layout','main_upper_course');holder.set_attribute(solver::D,'requires_engineering_review',true)
        clip_physical_member_ends(solver,part,parameters)
        parts<<part
      end
    end
    end
    return parts unless include_high
    main_parameters,main_network=rectangle_context(parameters,main)
    parent_hips=section_eave_hip_courses(solver,main_parameters,main,main_network).map(&:last)
    Array(network['hip']).each_with_index do |edge,index|
      next if physical_eave_hip?(solver,edge,parameters)
      # A continuous buried parent hip subsumes its visible upper segment.
      next if parent_hips.any? do |course|
        edge.all? do |point|
          a,b=course;vector=b.zip(a).map{|x,y|x-y};squared=vector.sum{|value|value*value}
          fraction=point.zip(a,vector).sum{|x,y,v|(x-y)*v}/squared
          projected=a.zip(vector).map{|x,v|x+fraction*v}
          fraction.between?(0,1) && projected.zip(point).all?{|x,y|(x-y).abs<=0.1}
        end
      end
      holder=root.entities.add_group;holder.name="Wall-aware high hip #{index+1}";holder.layer=root.layer
      pitch=Float(physical.fetch('pitch_degrees')).degrees
      drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(physical)
      part=solver.member(holder,'Hip top chord',edge.map{|x,y,z|[x,y,z-drop]},width,depth,material,holder.layer)
      raise 'High abutment hip could not be built' unless part
      part.set_attribute(solver::D,'member_role','abutment_high_hip')
      part.set_attribute(solver::D,'surface_course_json',edge.to_json)
      clip_physical_member_ends(solver,part,parameters)
      part.set_attribute(solver::D,'end_support_status','requires_connection_review')
      holder.set_attribute(solver::D,'layout','wall_abutment_high_hip');holder.set_attribute(solver::D,'requires_engineering_review',true)
      parts<<part
    end
    parts
  end

  def physical_eave_hip?(solver,edge,parameters)
    physical=parameters['_abutment_physical_parameters'];return true unless physical
    point=edge.min_by(&:last);polygon=physical.fetch('perimeter_mm')
    return false unless (point[2]-polygon.first[2]).abs<=0.1
    polygon.each_with_index.any?{|a,i|!Array(physical['abutment_edges']).include?(i) && solver.point_segment_distance_2d(point,a,polygon[(i+1)%polygon.length])<=0.1}
  end

  def finite_concave_end_plane(solver,part,point,polygon,boundaries,dictionary)
    ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    outside=ends.max_by{|end_point|Math.hypot(end_point[0]-point[0],end_point[1]-point[1])}
    dx=outside[0]-point[0];dy=outside[1]-point[1];length=Math.hypot(dx,dy)
    return unless length>1.0e-6
    ux=dx/length;uy=dy/length
    span=Float(part.get_attribute(dictionary,'section_mm',[90,45]).max)*2+2
    zone=[-ux,-uy,0,ux*point[0]+uy*point[1]+span]
    faces=part.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}}
    candidates=boundaries.select{|boundary|[boundary[:first],boundary[:last]].any?{|end_point|Math.hypot(end_point[0]-point[0],end_point[1]-point[1])<=0.1}}
    candidates.filter_map do |boundary|
      normal=boundary[:inward];plane=[normal[0],normal[1],0,-normal[0]*point[0]-normal[1]*point[1]-2]
      clipped=faces.map{|face|insert_polygon_clip(insert_polygon_clip(face,zone),plane)}.reject(&:empty?)
      next if clipped.empty?
      valid=clipped.all? do |face|
        face.each_with_index.all? do |a,index|
          b=face[(index+1)%face.length];cuts=[0.0,1.0]
          polygon.each_with_index do |c,i|
            e=polygon[(i+1)%polygon.length];dx=b[0]-a[0];dy=b[1]-a[1];ex=e[0]-c[0];ey=e[1]-c[1]
            determinant=dx*ey-dy*ex;next if determinant.abs<1.0e-9
            fraction=((c[0]-a[0])*ey-(c[1]-a[1])*ex)/determinant
            edge_fraction=((c[0]-a[0])*dy-(c[1]-a[1])*dx)/determinant
            cuts<<fraction if fraction.between?(0,1) && edge_fraction.between?(0,1)
          end
          probes=cuts.sort.uniq;probes+=probes.each_cons(2).map{|x,y|(x+y)/2}
          probes.all? do |fraction|
            xy=a.zip(b).map{|x,y|x+(y-x)*fraction}
            inside?(*xy.first(2),polygon) || polygon.each_with_index.any?{|c,i|solver.point_segment_distance_2d(xy,c,polygon[(i+1)%polygon.length])<=0.1}
          end
        end
      end
      plane if valid && normal[0]*ux+normal[1]*uy>0
    end.first
  end
  def clip_physical_member_ends(solver,part,parameters)
    physical=parameters['_abutment_physical_parameters'];return unless physical && part
    polygon=physical.fetch('perimeter_mm')
    bounds={min:2.times.map{|i|polygon.map{|point|point[i]}.min},max:2.times.map{|i|polygon.map{|point|point[i]}.max}}
    ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
    winding=polygon.each_with_index.sum{|a,i|b=polygon[(i+1)%polygon.length];a[0]*b[1]-b[0]*a[1]}<=>0
    boundaries=physical_section_boundaries(bounds,physical);concave=[]
    polygon.each_with_index do |point,index|
      before=polygon[(index-1)%polygon.length];after=polygon[(index+1)%polygon.length]
      turn=(point[0]-before[0])*(after[1]-point[1])-(point[1]-before[1])*(after[0]-point[0])
      next unless turn*winding<0 && ends.any?{|end_point|Math.hypot(end_point[0]-point[0],end_point[1]-point[1])<=0.1}
      plane=parameters['_regional_wall_run'] && finite_concave_end_plane(solver,part,point,polygon,boundaries,solver::D)
      raise 'Concave wall corner needs finite timber fitting before an end cut' unless plane
      clip_member(part,plane);concave<<point
    end
    boundaries.each do |boundary|
      next if concave.any?{|corner|[boundary[:first],boundary[:last]].any?{|end_point|Math.hypot(end_point[0]-corner[0],end_point[1]-corner[1])<=0.1}}
      next unless ends.any?{|point|solver.point_segment_distance_2d(point,boundary[:first],boundary[:last])<=0.1}
      normal=boundary[:inward];point=boundary[:first]
      clip_member(part,[normal[0],normal[1],0,-normal[0]*point[0]-normal[1]*point[1]-2])
    end
  end

  def finite_abutment_receivers(profile,parameters,receivers)
    axis=profile[:axis];cross=1-axis;station=profile[:bottom].first[axis]
    width=Float(parameters.fetch('member_width_mm',45))
    flat=profile[:top].each_cons(2).find{|a,b|(a[2]-b[2]).abs<=1.0e-6 && (a[cross]-b[cross]).abs>1.0e-6}
    receivers.select do |part|
      role=part.get_attribute('solid_building_group_build','member_role')
      next true unless %w[abutment_upper_course main_upper_course abutment_high_hip].include?(role)
      next false if role=='main_upper_course' && !profile[:main_upper_support]
      if parameters['_regional_wall_run'] && role=='abutment_high_hip'
        parent=part.get_attribute('solid_building_group_build','cap_supporting_section') || part.get_attribute('solid_building_group_build','supporting_section')
        next false unless parent==profile[:section_id]
      end
      next false unless flat
      a,b=JSON.parse(part.get_attribute('solid_building_group_build','member_coordinates_json'))
      next false unless (a[axis]-b[axis]).abs>1.0e-6
      lo,hi=flat.map{|point|point[cross]}.minmax
      along=(b[axis]-a[axis]).abs;across=(b[cross]-a[cross]).abs
      centre=a[cross]+(b[cross]-a[cross])*(station-a[axis])/(b[axis]-a[axis]).to_f
      extent=width*(across+Math.hypot(along,across))/(2*along)
      station-width/2>=[a[axis],b[axis]].min-0.1 && station+width/2<=[a[axis],b[axis]].max+0.1 && centre-extent>=lo-0.1 && centre+extent<=hi+0.1
    end
  end

  def section_hip_receivers(receivers,parameters)
    upper=Array(parameters['_abutment_upper_receivers'])
    own=receivers.reject{|part|upper.include?(part)}.select{|part|part.name=='Hip top chord'}
    {own:own,all:(own+upper.select{|part|part.name=='Hip top chord'}).uniq}
  end

  def abutment_primary_stations(solver,parameters,field,axis)
    physical=parameters['_abutment_physical_parameters'];return [] unless physical
    width=Float(parameters.fetch('member_width_mm',45));polygon=physical.fetch('perimeter_mm')
    Array(parameters['_abutment_upper_receivers']).flat_map do |part|
      if part.get_attribute(solver::D,'member_role')=='abutment_upper_course'
        edge=part.get_attribute(solver::D,'abutment_edge');a=polygon[edge];b=polygon[(edge+1)%polygon.length]
        next [] unless (a[axis]-b[axis]).abs<0.1
        ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
        direction=ends.last[axis]>ends.first[axis] ? -1 : 1
        [a[axis]+direction*(width/2+2)]
      elsif part.get_attribute(solver::D,'member_role')=='abutment_high_hip'
        JSON.parse(part.get_attribute(solver::D,'surface_course_json')).filter_map do |point|
          next unless 2.times.all?{|i|point[i].between?(field[:min][i]-0.1,field[:max][i]+0.1)}
          next if polygon.each_with_index.any?{|a,i|solver.point_segment_distance_2d(point,a,polygon[(i+1)%polygon.length])<=0.1}
          point[axis]
        end
      else
        []
      end
    end.select{|station|station.between?(field[:min][axis]+width/2,field[:max][axis]-width/2)}.uniq
  end

  def abutment_station_grid(lo,hi,spacing)
    return [(lo+hi)/2.0] if hi<=lo
    count=[((hi-lo)/spacing.to_f).ceil,1].max
    (0..count).map{|index|lo+(hi-lo)*index/count.to_f}
  end

  def abutment_primary_grid(stations,mandatory,spacing)
    anchors=([stations.first,stations[1],stations[-2],stations.last].compact+mandatory).sort.uniq{|station|station.round(3)}
    anchors.each_cons(2).flat_map{|a,b|abutment_station_grid(a,b,spacing)}.sort.uniq{|station|station.round(3)}
  end
  def abutment_bearing_rails(solver,parameters,profile)
    physical=parameters['_abutment_physical_parameters'];return [] unless physical && profile[:truncated]
    axis=profile[:axis];cross=1-axis;station=profile[:bottom].first[axis]
    flat=profile[:top].each_cons(2).find{|a,b|(a[2]-b[2]).abs<=1.0e-6 && (a[cross]-b[cross]).abs>1.0e-6};return [] unless flat
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    polygon=physical.fetch('perimeter_mm');perimeter=solver.perimeter_points(parameters['_abutment_height_parameters'] || physical)
    inactive=Array(physical['gable_edges'])+Array(physical['abutment_edges'])
    pitch=Float(physical.fetch('pitch_degrees')).degrees;drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(physical)
    courses=Array(parameters['_abutment_upper_receivers']).select do |part|
      role=part.get_attribute(solver::D,'member_role')
      next false unless %w[abutment_upper_course main_upper_course].include?(role)
      next false if role=='main_upper_course' && !profile[:main_upper_support]
      a,b=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      lo,hi=profile[:bottom].map{|point|point[cross]}.minmax
      (b[axis]-a[axis]).abs>1.0e-6 && (b[cross]-a[cross]).abs<=0.1 && station.between?(*[a[axis],b[axis]].minmax) && a[cross]-width/2>=lo-0.1 && a[cross]+width/2<=hi+0.1
    end
    courses.group_by{|part|part.get_attribute(solver::D,'bay_key') || [part.get_attribute(solver::D,'bearing_edge'),part.get_attribute(solver::D,'abutment_edge')]}.filter_map do |key,upper|
      first,last=JSON.parse(upper.first.get_attribute(solver::D,'member_coordinates_json'))
      slope=(last[2]-first[2])/(last[axis]-first[axis]);cosine=1/Math.sqrt(1+slope*slope)
      board=valley_lower_profile(axis,station,0,1,0,slope,width,depth)[:board]
      samples=[-1,1].product([-1,1]).map{|a,b|board[:coordinates].first[axis]+a*depth*cosine/2+b*width*slope.abs*cosine/2}.minmax
      samples<<station
      own_field=nil
      if upper.first.get_attribute(solver::D,'member_role')=='main_upper_course'
        own_field=parameters.fetch('_abutment_section_fields').find{|field|field[:complete_primary]}
        wall_span=eave_span=JSON.parse(upper.first.get_attribute(solver::D,'bay_span_json'))
      else
        eave,wall=key
        wall_span=[polygon[wall][cross],polygon[(wall+1)%polygon.length][cross]].minmax
        eave_span=[polygon[eave][cross],polygon[(eave+1)%polygon.length][cross]].minmax
      end
      ranges=[[[wall_span.first,eave_span.first].max,[wall_span.last,eave_span.last].min]]
      samples.each{|course|ranges=ranges.flat_map{|a,b|physical_row_intervals(polygon,axis,course).filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>0.1}}}
      cuts=ranges.flatten+parameters.fetch('_abutment_physical_network').values.flat_map do |edges|
        edges.flat_map do |a,b|
          samples.filter_map do |course|
            next if (b[axis]-a[axis]).abs<=1.0e-6
            fraction=(course-a[axis])/(b[axis]-a[axis]).to_f
            a[cross]+fraction*(b[cross]-a[cross]) if fraction.between?(0,1)
          end
        end
      end
      valid=ranges.flat_map do |lo,hi|
        cuts.select{|u|u.between?(lo,hi)}.uniq.sort.each_cons(2).select do |a,b|
          samples.all? do |course|
            expected=first[2]+(course-first[axis])*slope+drop
            [a,(a+b)/2.0,b].all? do |u|
              xy=[0,0];xy[axis]=course;xy[cross]=u
              run=own_field ? height(own_field,*xy) : SolidBuildingGroupBuild::CompoundRoof.roof_height_mm(*xy,perimeter,inactive)
              run && (polygon.first[2]+run*Math.tan(pitch)-expected).abs<=0.1
            end
          end
        end
      end
      joined=[];valid.each{|a,b|!joined.empty? && (joined.last[1]-a).abs<=0.1 ? joined.last[1]=b : joined<<[a,b]}
      feet=upper.map{|part|JSON.parse(part.get_attribute(solver::D,'member_coordinates_json')).first[cross]}.minmax
      feet=[feet.first-width/2,feet.last+width/2]
      limit=joined.find{|a,b|feet.first>=a-0.1 && feet.last<=b+0.1}
      raise 'Wall bearing course has no complete physical roof-plane bay' unless limit
      bearing=[[flat.map{|point|point[cross]}.min,limit.first].max,[flat.map{|point|point[cross]}.max,limit.last].min]
      # A lower parent course can pass inside a secondary profile's bottom span
      # without crossing its finite cap. It is not that cap's bearing receiver.
      next if [feet.last,bearing.last].min-[feet.first,bearing.first].max<=0.1
      raise "Wall bearing course has no full-width primary cap bearing: #{ {axis:axis,station:station,key:key,flat:flat,limit:limit,feet:feet,bearing:bearing,width:width}.to_json}" unless bearing.last-bearing.first>=width
      lo=feet.first;hi=feet.last
      raise 'Wall bearing course footprints have no full-width cap bearing' unless [hi,bearing.last].min-[lo,bearing.first].max>=width-0.1
      soffit=actual_soffit_plane(upper.first,solver::D);raise 'Wall bearing course has no real upper soffit' unless soffit
      u=(lo+hi)/2.0;xy=[0,0];xy[axis]=board[:coordinates].first[axis];xy[cross]=u
      top_z=-(soffit[0]*xy[0]+soffit[1]*xy[1]+soffit[3])/soffit[2]-2
      z=top_z-width/(2*cosine)
      board.merge(coordinates:[lo,hi].map{|value|point=[0,0,z];point[axis]=xy[axis];point[cross]=value;point},upper:upper)
    end
  end

  def build_abutment_bearing_rails(solver,root,parameters,profile,material)
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    abutment_bearing_rails(solver,parameters,profile).map do |board|
      selected=material.respond_to?(:call) ? material.call(width,depth) : material
      holder=root.entities.add_group;holder.name='Wall abutment bearing course';holder.layer=root.layer
      part=solver.member(holder,'Abutment inclined bearing board',board[:coordinates],board[:width],board[:depth],selected,holder.layer,Geom::Vector3d.new(*board[:across]))
      raise 'Wall bearing course could not form its complete stock' unless part
      part.set_attribute(solver::D,'member_role','abutment_bearing_course')
      part.set_attribute(solver::D,'upper_member_pids_json',board[:upper].map(&:persistent_id).to_json)
      holder.set_attribute(solver::D,'layout','wall_abutment_bearing_course');holder.set_attribute(solver::D,'requires_engineering_review',true)
      parameters.fetch('_abutment_bearing_courses')<<part
      part
    end
  end

  # Plumb terminal stock may reach a receiver even when its centre axis misses.
  # Only a finite positive-area patch on an actual terminal face permits a cut.
  def abutment_stock_terminal_fit(part,receiver,dictionary)
    ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    dx=ends.last[0]-ends.first[0];dy=ends.last[1]-ends.first[1];run=Math.hypot(dx,dy)
    return unless run>0.1
    along=[dx/run,dy/run]
    planes=member_planes(receiver)
    hits=part.entities.grep(Sketchup::Face).filter_map do |face|
      normal=face.normal.to_a
      planar=Math.hypot(normal[0],normal[1])
      next unless planar>1.0e-6 && (normal[0]*along[0]+normal[1]*along[1]).abs/planar>0.1
      polygon=face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}
      centre=polygon.transpose.map{|values|values.sum/values.length.to_f}
      side=ends.each_index.min_by{|i|Math.hypot(centre[0]-ends[i][0],centre[1]-ends[i][1])}
      # A cut created elsewhere in the member is not an original end receiver.
      width=Float(part.get_attribute(dictionary,'member_width_mm',45))
      next if Math.hypot(centre[0]-ends[side][0],centre[1]-ends[side][1])>width*2
      planes.each{|plane|polygon=insert_polygon_clip(polygon,plane.map{|value|-value})}
      next if polygon.length<3
      origin=polygon.first
      area=polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(origin).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(origin).map{|x,y|x-y})).length.to_f/2}
      next if area<=1.0e-6
      target=polygon.transpose.map{|values|values.sum/values.length.to_f}
      outside=ends[1-side]
      entries=planes.filter_map do |plane|
        a=plane.first(3).zip(outside).sum{|x,y|x*y}+plane[3]
        b=plane.first(3).zip(target).sum{|x,y|x*y}+plane[3]
        next unless a>1.0e-6 && b<=1.0e-6
        fraction=a/(a-b);point=outside.zip(target).map{|x,y|x+(y-x)*fraction}
        [fraction,plane] if member_contains_point?(receiver,point)
      end
      entry=entries.max_by(&:first)
      [side,entry.last,outside] if entry
    end
    return unless hits.map(&:first).uniq.length==1
    hits.first.drop(1)
  end
  def fit_abutment_high_hip_ends(solver,root,parameters)
    return unless parameters['_abutment_physical_parameters']
    upper=Array(parameters['_abutment_upper_receivers'])
    high=upper.select{|part|part.get_attribute(solver::D,'member_role')=='abutment_high_hip'}
    main=upper.select{|part|part.get_attribute(solver::D,'member_role')=='main_upper_course'}
    parts=solver.descendant_member_groups(root).map(&:last)
    receivers=parts.reject{|part|high.include?(part)}.select{|part|part.name=='Hip top chord' || part.name.match?(/Primary top chord/i)}
    receivers.sort_by!{|part|part.name=='Hip top chord' ? 0 : 1}
    (high+main).each do |part|
      ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'));fits={}
      receivers.each do |receiver|
        outside=incoming_hip_end(part,receiver,solver::D) || board_terminal_receiver(part,receiver,solver::D)
        stock=outside ? nil : abutment_stock_terminal_fit(part,receiver,solver::D)
        next unless outside || stock
        outside=stock.last if stock
        endpoint=ends.each_index.max_by{|i|ends[i].zip(outside).sum{|a,b|(a-b)**2}}
        fits[[endpoint,receiver.persistent_id]]=[receiver,stock ? stock.first : RoofTerminalReceiverHandoff.resolve(self,part,receiver,outside,solver::D,parameters)]
      end
      fits.each_value{|receiver,plane|clip_member(part,plane)}
      part.set_attribute(solver::D,'terminal_receiver_pids_json',fits.values.map{|receiver,_plane|receiver.persistent_id}.to_json)
    end
    local_hips=parts.select{|part|part.name=='Hip top chord'}
    local_hips.select{|part|part.get_attribute(solver::D,'member_role')=='abutment_parent_hip'}.each do |part|
      local_hips.reject{|receiver|receiver==part || receiver.get_attribute(solver::D,'member_role')=='abutment_parent_hip'}.each do |receiver|
        stock=abutment_stock_terminal_fit(part,receiver,solver::D)
        clip_member(part,stock.first) if stock
      end
    end
    primary_receivers=(high+local_hips).uniq
    parts.select{|part|part.name.match?(/Primary top chord/i)}.each do |part|
      primary_receivers.each do |receiver|
        outside=incoming_hip_end(part,receiver,solver::D) || board_terminal_receiver(part,receiver,solver::D)
        stock=outside ? nil : abutment_stock_terminal_fit(part,receiver,solver::D)
        clip_member(part,outside ? RoofTerminalReceiverHandoff.resolve(self,part,receiver,outside,solver::D,parameters) : stock.first) if outside || stock
      end
    end
  end
  def fit_profile_wall_ends(profile,tops)
    cross=1-profile[:axis]
    Array(profile[:wall_terminals]).each do |terminal|
      inward=terminal[:side]==:min ? 1 : -1
      plane=[0.0,0.0,0.0,-inward*terminal[:coordinate]];plane[cross]=inward
      tops.each{|part|clip_member(part,plane)}
    end
  end

  def abutment_terminal_plane(part,receiver,outside,dictionary)
    ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    target=ends.max_by{|point|point.zip(outside).sum{|a,b|(a-b)**2}}
    hit=member_planes(receiver).filter_map do |plane|
      first=plane.first(3).zip(outside).sum{|a,b|a*b}+plane[3]
      last=plane.first(3).zip(target).sum{|a,b|a*b}+plane[3]
      next unless first>1.0e-6 && last<=1.0e-6
      fraction=first/(first-last)
      point=outside.zip(target).map{|a,b|a+(b-a)*fraction}
      [fraction,plane] if member_contains_point?(receiver,point)
    end.max_by(&:first)
    raise 'High hip terminal has no finite receiving entry face' unless hit
    hit.last
  end

  def physical_hip_courses(edge,parameters)
    return [edge] unless parameters['_abutment_physical_parameters']
    a,b=edge;vector=b.zip(a).map{|x,y|x-y};length=vector.first(2).sum{|v|v*v}.to_f
    return [] if length<=1.0e-6
    Array(parameters.fetch('_abutment_physical_network')['hip']).filter_map do |actual|
      values=actual.map do |point|
        fraction=point.first(2).zip(a,vector).sum{|x,y,v|(x-y)*v}/length
        projected=a.zip(vector).map{|x,v|x+fraction*v}
        next unless projected.zip(point).all?{|x,y|(x-y).abs<=0.1}
        fraction
      end
      next if values.any?(&:nil?)
      lo=[values.min,0.0].max;hi=[values.max,1.0].min;next if hi-lo<=1.0e-6
      [lo,hi].map{|fraction|a.zip(vector).map{|x,v|x+fraction*v}}
    end
  end

  def section_eave_hip_courses(solver,parameters,field,network)
    return Array(network['hip']).map{|edge|[edge,edge]} unless parameters['_abutment_physical_parameters']
    return field[:hip_courses] if field[:regional_role] && field[:hip_courses]
    fields=parameters.fetch('_abutment_section_fields')
    actual=Array(parameters.fetch('_abutment_physical_network')['hip'])
    physical=parameters.fetch('_abutment_physical_parameters');polygon=physical.fetch('perimeter_mm')
    buried=field[:complete_primary] ? Array(network['hip']).select do |edge|
      eave=edge.min_by(&:last)
      real_eave=polygon.each_with_index.any?{|a,i|!Array(physical['abutment_edges']).include?(i) && solver.point_segment_distance_2d(eave,a,polygon[(i+1)%polygon.length])<=0.1}
      absent=actual.none?{|candidate|candidate.all?{|point|edge.any?{|other|point.zip(other).sum{|a,b|(a-b)**2}<0.01}}}
      real_eave && absent && [0.25,0.5,0.75].all?{|f|point=solver.interpolate(*edge,f); own=height(field,*point.first(2)); own && (physical['perimeter_mm'].first[2]+own*Math.tan(Float(parameters['pitch_degrees']).degrees)-point[2]).abs<=0.1}
    end : []
    (actual+buried).filter_map do |edge|
      next unless physical_eave_hip?(solver,edge,parameters)
      eave=edge.min_by(&:last)
      owners=fields.select{|candidate|2.times.all?{|i|eave[i].between?(candidate[:min][i]-0.1,candidate[:max][i]+0.1)}}
      owner=owners.min_by{|candidate|[candidate[:complete_primary] ? 0 : 1,candidate[:id]]}
      next unless owner && owner[:id]==field[:id]
      base=parameters['_abutment_physical_parameters']['perimeter_mm'].first[2];tangent=Math.tan(Float(parameters['pitch_degrees']).degrees)
      next unless [0,0.5,1].all? do |fraction|
        point=edge.first.zip(edge.last).map{|a,b|a+(b-a)*fraction};h=height(field,point[0],point[1])
        h && (base+h*tangent-point[2]).abs<=0.1
      end
      [edge,edge]
    end
  end

  def record_abutment_upper_supports(solver,root,parameters)
    courses=Array(parameters['_abutment_upper_receivers'])+Array(parameters['_abutment_bearing_courses']);return if courses.empty?
    caps=solver.descendant_member_groups(root).map(&:last).select do |part|
      next false unless part.name.match?(/top chord/i) || part.get_attribute(solver::D,'member_role')=='abutment_bearing_course'
      first,last=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      (first[2]-last[2]).abs<=1.0e-6
    end
    courses.each do |course|
      a,b=JSON.parse(course.get_attribute(solver::D,'member_coordinates_json'));u=b.zip(a).map{|x,y|x-y}
      soffit=actual_soffit_plane(course,solver::D);raise 'Wall-aware upper chord has no finite soffit' unless soffit
      contacts=caps.filter_map do |cap|
        next if cap==course
        c,d=JSON.parse(cap.get_attribute(solver::D,'member_coordinates_json'));v=d.zip(c).map{|x,y|x-y}
        top=member_planes(cap).select{|plane|plane[2]>1.0e-6}.max_by{|plane|plane[2]};next unless top
        denominator=u[0]*v[1]-u[1]*v[0]
        if denominator.abs<1.0e-6
          along=2.times.max_by{|i|u[i].abs};cross=1-along
          lo=[course.bounds.min.to_a[along],cap.bounds.min.to_a[along]].max.to_mm
          hi=[course.bounds.max.to_a[along],cap.bounds.max.to_a[along]].min.to_mm
          next unless hi-lo>1.0e-6
          candidates=[cap.bounds.min.to_a[cross].to_mm,cap.bounds.max.to_a[cross].to_mm].filter_map do |value|
            point=[0,0,0];point[along]=(lo+hi)/2.0;point[cross]=value
            point[2]=-(top[0]*point[0]+top[1]*point[1]+top[3])/top[2]
            next unless member_contains_point?(cap,point)
            underside=-(soffit[0]*point[0]+soffit[1]*point[1]+soffit[3])/soffit[2]
            next unless member_contains_point?(course,[point[0],point[1],underside])
            gap=underside-point[2];next unless gap.between?(-0.1,2.1)
            {member_pid:cap.persistent_id,gap_mm:gap,point:point}
          end
          next candidates.min_by{|contact|contact[:gap_mm].abs}
        end
        delta=c.zip(a).map{|x,y|x-y}
        t=(delta[0]*v[1]-delta[1]*v[0])/denominator
        fraction=(delta[0]*u[1]-delta[1]*u[0])/denominator
        next unless t.between?(0,1) && fraction.between?(0,1)
        fixed=2.times.min_by{|i|v[i].abs};next if u[fixed].abs<1.0e-6
        run=Math.hypot(u[0],u[1]);normal=[-u[1]/run,u[0]/run]
        cap_width=cap.get_attribute(solver::D,'section_mm').last
        course_width=course.get_attribute(solver::D,'section_mm').last
        candidates=[-cap_width/2.0,cap_width/2.0].product([-course_width/2.0,course_width/2.0]).filter_map do |cap_side,course_side|
          fraction=(c[fixed]+cap_side-a[fixed]-normal[fixed]*course_side)/u[fixed]
          next unless fraction.between?(0,1)
          point=2.times.map{|i|a[i]+fraction*u[i]+normal[i]*course_side}
          point<<-(top[0]*point[0]+top[1]*point[1]+top[3])/top[2]
          next unless member_contains_point?(cap,point)
          underside=-(soffit[0]*point[0]+soffit[1]*point[1]+soffit[3])/soffit[2]
          next unless member_contains_point?(course,[point[0],point[1],underside])
          gap=underside-point[2];next unless gap.between?(-0.1,2.1)
          {member_pid:cap.persistent_id,gap_mm:gap,point:point}
        end
        candidates.min_by{|contact|contact[:gap_mm].abs}
      end
      course.set_attribute(solver::D,'supporting_member_pids_json',contacts.map{|contact|contact[:member_pid]}.to_json)
      course.set_attribute(solver::D,'support_contacts_json',contacts.to_json)
      course.set_attribute(solver::D,'support_status',contacts.empty? ? 'no_verified_cap_contact' : 'cap_contacts_found_end_connections_unverified')
    end
  end

  def complete_primary_support(parameters,plan)
    return plan unless Array(parameters['abutment_edges']).empty?
    return plan if parameters['truss_section_layout']=='largest'
    fields=plan[:fields]
    return plan if fields.empty?
    primary=fields.max_by{|field|height(field,*2.times.map{|i|(field[:virtual_min][i]+field[:virtual_max][i])/2.0})}
    unless Array(parameters['gable_edges']).empty?
      return plan if fields.all?{|field|field[:gable_ends].empty?} || !primary[:gable_ends].empty?
      return plan unless exterior_gable_ends?(fields)
    end
    centre=2.times.map{|i|(primary[:virtual_min][i]+primary[:virtual_max][i])/2.0}
    return plan if 2.times.all?{|i|centre[i].between?(primary[:min][i],primary[:max][i])}
    lo=primary[:virtual_min];hi=primary[:virtual_max]
    cuts=2.times.map{|i|([lo[i],hi[i]]+fields.flat_map{|field|[field[:min][i],field[:max][i]]}).select{|v|v.between?(lo[i],hi[i])}.uniq.sort}
    contained=cuts[0].each_cons(2).all? do |a,b|
      cuts[1].each_cons(2).all? do |c,d|
        fields.any?{|field|((a+b)/2.0).between?(field[:min][0],field[:max][0]) && ((c+d)/2.0).between?(field[:min][1],field[:max][1])}
      end
    end
    return plan unless contained
    revised=fields.map do |field|
      if field==primary
        axis=(hi[0]-lo[0])<=(hi[1]-lo[1]) ? 0 : 1
        next field.merge(min:lo.dup,max:hi.dup,complete_primary:true,construction_axis:axis)
      end
      overlap_lo=2.times.map{|i|[lo[i],field[:min][i]].max}
      overlap_hi=2.times.map{|i|[hi[i],field[:max][i]].min}
      next field unless 2.times.all?{|i|overlap_hi[i]>overlap_lo[i]}
      pieces=[
        [[field[:min][0],field[:min][1]],[overlap_lo[0],field[:max][1]]],
        [[overlap_hi[0],field[:min][1]],[field[:max][0],field[:max][1]]],
        [[overlap_lo[0],field[:min][1]],[overlap_hi[0],overlap_lo[1]]],
        [[overlap_lo[0],overlap_hi[1]],[overlap_hi[0],field[:max][1]]]
      ].select{|a,b|2.times.all?{|i|b[i]-a[i]>0.1}}
      # Keep the existing representation when a primary repair needs a non-rectangular owner.
      return plan unless pieces.length==1
      field.merge(min:pieces.first[0],max:pieces.first[1])
    end
    plan.merge(fields:revised,complete_primary_section:primary[:id])
  end

  def rectangle_context(parameters,field)
    lo,hi=field[:virtual_min],field[:virtual_max]
    z=Float(parameters['perimeter_mm'].first[2])
    polygon=[[lo[0],lo[1],z],[hi[0],lo[1],z],[hi[0],hi[1],z],[lo[0],hi[1],z]]
    p=parameters.dup
    %w[perimeter_source_edges resolved_insert_gables insert_gables].each{|key|p.delete(key)}
    p['perimeter_mm']=polygon
    p['gable_edges']=polygon.each_index.select do |i|
      a,b=polygon[i],polygon[(i+1)%4]
      next false unless (a[field[:axis]]-b[field[:axis]]).abs<0.1
      end_key=(a[field[:axis]]-lo[field[:axis]]).abs<0.1 ? :min : :max
      field[:gable_ends].include?(end_key)
    end
    p['gable_offsets_mm']=p['gable_edges'].to_h do |i|
      original=Array(parameters['gable_edges']).find do |j|
        a=parameters['perimeter_mm'][j]; (a[field[:axis]]-polygon[i][field[:axis]]).abs<0.1
      end
      [i.to_s,parameters.fetch('gable_offsets_mm',{}).fetch(original.to_s,200)]
    end
    if parameters.key?('gable_extra_setbacks_mm')
      p['gable_extra_setbacks_mm']=p['gable_edges'].to_h do |i|
        original=Array(parameters['gable_edges']).find do |j|
          (parameters['perimeter_mm'][j][field[:axis]]-polygon[i][field[:axis]]).abs<0.1
        end
        [i.to_s,parameters['gable_extra_setbacks_mm'].fetch(original.to_s,0.0)]
      end
    end
    p['abutment_edges']=[]
    points=polygon.map{|xyz|Geom::Point3d.new(xyz.map(&:mm))}
    # Analytical rectangle skeleton, independently of the finished sheet mesh.
    axis=field[:axis];cross=1-axis;half=(hi[cross]-lo[cross])/2.0
    centre=(hi[cross]+lo[cross])/2.0
    pitch=Float(parameters['pitch_degrees']).degrees
    ends=[:min,:max].map do |side|
      along=side==:min ? lo[axis] : hi[axis]
      inset=field[:gable_ends].include?(side) ? 0 : half
      along+= side==:min ? inset : -inset
      xy=[0,0];xy[axis]=along;xy[cross]=centre
      [*xy,z+half*Math.tan(pitch)]
    end
    delta=ends[0][axis]-ends[1][axis]
    raise 'Block requires truncated-only profile' if delta>1.0e-6
    if delta.abs<=1.0e-6
      centre=(ends[0][axis]+ends[1][axis])/2.0
      ends.each{|point|point[axis]=centre}
    end
    net={'ridge'=>[ends],'hip'=>[],'valley'=>[],'eave'=>[],'gable'=>[],'abutment'=>[]}
    polygon.each_index do |i|
      segment=[polygon[i],polygon[(i+1)%4]]
      net[p['gable_edges'].include?(i) ? 'gable' : 'eave']<<segment
    end
    [:min,:max].each_with_index do |side,index|
      next if field[:gable_ends].include?(side)
      polygon.select{|pt|(pt[axis]-(side==:min ? lo[axis] : hi[axis])).abs<0.1}.each{|pt|net['hip']<<[pt,ends[index]]}
    end
    [p,net]
  end

  def primary_section_profile(field,axis,station,parameters,seating: 0.0)
    raise 'Primary station lies outside its section' unless station.between?(field[:virtual_min][axis],field[:virtual_max][axis])
    across=1-axis;lo=field[:virtual_min][across];hi=field[:virtual_max][across]
    point=->(u){q=[0,0];q[axis]=station;q[across]=u;q}
    cap=rectangular_height(field,*point.call((lo+hi)/2.0))
    base=Float(parameters.fetch('perimeter_mm').first[2])
    pitch=Float(parameters.fetch('pitch_degrees')).degrees
    depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    drop=depth/(2*Math.cos(pitch))+seating
    breaks=profile_breaks([lo,lo+cap,hi-cap,hi])
    if (terminal=field[:manual_wall_end]) && across==1-terminal[:along]
      amount=[station-terminal[:span].first,terminal[:span].last-station].min
      boundary=terminal[:coordinate]+(terminal[:side]==:min ? 1 : -1)*amount
      breaks=profile_breaks(breaks+[boundary]) if amount>0 && boundary.between?(lo,hi)
    end
    breaks=bounded_profile_breaks(field,axis,station,breaks) if field[:height_controls]
    top=breaks.map{|u|[*point.call(u),base+(height(field,*point.call(u)) || rectangular_height(field,*point.call(u)))*Math.tan(pitch)-drop]}
    top=simplify_profile_top(top,across) if field[:height_controls] || field[:manual_wall_end]
    bottom=[lo,hi].map{|u|[*point.call(u),base-depth/2-2]}
    result={axis:axis,top:top,bottom:bottom,cap_run:cap,truncated:hi-lo>2*cap+1.0e-6,main_upper_support:!!field[:complete_primary],section_id:field[:id]}
    if (terminal=field[:manual_wall_end]) && axis==terminal[:along]
      result[:manual_wall_terminal]={side:terminal[:side],edge:terminal[:edge],coordinate:terminal[:coordinate],role: :wall}
    end
    result
  end

  def bounded_profile_breaks(field,axis,station,own_breaks)
    cross=1-axis;controls=field.fetch(:height_controls);lo,hi=own_breaks.minmax
    edges=field.fetch(:height_network).values.flatten(1)+controls.fetch('perimeter_mm').each_with_index.map{|a,i|[a,controls['perimeter_mm'][(i+1)%controls['perimeter_mm'].length]]}
    cuts=own_breaks+edges.flat_map do |a,b|
      if (b[axis]-a[axis]).abs<=1.0e-6
        (station-a[axis]).abs<=0.1 ? [a[cross],b[cross]] : []
      else
        fraction=(station-a[axis])/(b[axis]-a[axis]).to_f
        fraction.between?(0,1) ? [a[cross]+fraction*(b[cross]-a[cross])] : []
      end
    end
    cuts=profile_breaks(cuts.select{|value|value.between?(lo,hi)})
    points=framing_height_points(field)
    difference=lambda do |u|
      xy=[0,0];xy[axis]=station;xy[cross]=u
      rectangular_height(field,*xy)-regional_source_height(field,*xy,points)
    end
    extra=cuts.each_cons(2).filter_map do |a,b|
      first=difference.call(a);last=difference.call(b)
      a+(b-a)*first/(first-last) if first*last< -1.0e-12
    end
    profile_breaks(cuts+extra)
  end

  def simplify_profile_top(points,across)
    points.each_with_object([]) do |point,result|
      result<<point
      while result.length>=3
        a,b,c=result.last(3);run=c[across]-a[across]
        break if ((b[2]-a[2])-(c[2]-a[2])*(b[across]-a[across])/run).abs>1.0e-6
        result.delete_at(-2)
      end
    end
  end

  def profile_breaks(values)
    values.sort.each_with_object([]){|value,points|points<<value if points.empty? || value-points.last>1.0e-6}
  end

  def regional_primary_seated_cap(profile,parameters,hips,cap)
    return cap unless profile[:truncated]
    axis=profile[:axis];cross=1-axis;station=profile[:bottom].first[axis]
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    ceiling=profile[:top].each_cons(2).filter_map do |a,b|
      next if (a[2]-b[2]).abs<1.0e-6
      dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy);normal=[-dy/run,dx/run]
      half=depth*Math.sqrt(1+((b[2]-a[2])/run)**2)/2
      polygon=[a,b].flat_map{|point|[-1,1].map{|side|[point[0]+side*normal[0]*width/2,point[1]+side*normal[1]*width/2,point[2]-half]}}
      polygon=[polygon[0],polygon[2],polygon[3],polygon[1]]
      hips.each do |hip|
        first,last=JSON.parse(hip.get_attribute('solid_building_group_build','member_coordinates_json'))
        delta=last[axis]-first[axis];next if delta.abs<1.0e-6
        fraction=(station-first[axis])/delta;next unless fraction.between?(0,1)
        shoulder=first[cross]+(last[cross]-first[cross])*fraction
        next unless [a,b].any?{|point|(point[cross]-shoulder).abs<0.1}
        midpoint=a.zip(b).map{|x,y|(x+y)/2}
        polygon=insert_polygon_clip(polygon,RoofJunctionInfill.receiving_side_plane(hip,midpoint))
      end
      next if polygon.empty?
      [-width/2,width/2].filter_map do |offset|
        target=station+offset
        points=polygon.select{|point|(point[axis]-target).abs<1.0e-6}
        polygon.each_with_index do |first,index|
          last=polygon[(index+1)%polygon.length];sa=first[axis]-target;sb=last[axis]-target
          next unless sa*sb<0
          fraction=sa/(sa-sb);points<<first.zip(last).map{|x,y|x+(y-x)*fraction}
        end
        points.map(&:last).max
      end.min
    end.min
    ceiling ? [cap,ceiling-depth/2].min : cap
  end

  def regional_primary_profile_fits?(profile,parameters,receivers,hips: [])
    axis=profile[:axis];station=profile[:bottom].first[axis]
    depth=Float(parameters.fetch('truss_chord_depth_mm',140));width=Float(parameters.fetch('member_width_mm',45));web=Float(parameters.fetch('web_depth_mm',90))
    cap=profile[:top].map(&:last).max
    cap=valley_cap_z(longitudinal_cap_receivers(finite_abutment_receivers(profile,parameters,receivers),axis),axis,station,width,depth,cap) if profile[:truncated]
    cap=regional_primary_seated_cap(profile,parameters,hips,cap)
    half=profile[:truncated] ? depth/2 : depth/(2*Math.cos(Float(parameters['pitch_degrees']).degrees))
    cap-profile[:bottom].first[2]>half+depth/2+2+web+2
  end

  def refit_regional_boundary_rows(solver,field,parameters,rows,receivers,hips)
    axis=field[:construction_axis];spacing=Float(parameters.fetch('frame_spacing_mm',600))
    profiles=lambda do |station|
      raw=primary_section_profile(field,axis,station,parameters,seating:solver.roof_frame_seating_mm(parameters))
      regional_profile_rows(raw,parameters,field.fetch(:body_regions))
    end
    fits=lambda do |station|
      items=profiles.call(station)
      !items.empty? && items.all?{|profile|regional_primary_profile_fits?(profile,parameters,receivers,hips:hips)}
    rescue PhysicalProfileBoundaryError
      false
    end
    stations=rows.map(&:first).uniq.sort
    [0,stations.length-1].uniq.each do |index|
      next if fits.call(stations[index])
      neighbour=index.zero? ? 1 : index-1
      raise 'Regional boundary girder has no feasible interior full-family row' unless stations[neighbour] && fits.call(stations[neighbour])
      bad=stations[index];good=stations[neighbour]
      40.times{middle=(bad+good)/2;fits.call(middle) ? good=middle : bad=middle}
      stations[index]=good+(index.zero? ? 0.001 : -0.001)
    end
    width=Float(parameters.fetch('member_width_mm',45))
    corners=parameters.fetch('_abutment_physical_parameters').fetch('perimeter_mm').map{|point|point[axis]}
    corners+=field.fetch(:body_regions).flat_map{|rect|[rect[:min][axis],rect[:max][axis]]}
    breaks=corners.flat_map{|value|[value-width/2,value,value+width/2]}
    unless regional_station_spacing?(stations,spacing,breaks) do |station|
      begin
        !profiles.call(station).empty?
      rescue PhysicalProfileBoundaryError
        false
      end
    end
      raise "Regional full-family girder spacing failed: section #{field[:id]}, axis #{axis}, stations #{stations.inspect}"
    end
    raise 'Regional interior row cannot contain its fitted chord family' unless stations.all?{|station|fits.call(station)}
    stations.flat_map{|station|profiles.call(station).map{|profile|[station,profile]}}
  end

  def regional_station_spacing?(stations,spacing,breaks)
    stations.each_cons(2).all? do |a,b|
      next true if b-a<=spacing+1.0e-6
      cuts=([a,b]+breaks.select{|value|value>a && value<b}).sort.uniq
      active=[]
      cuts.each_cons(2) do |lo,hi|
        next unless yield((lo+hi)/2.0)
        !active.empty? && (lo-active.last[1]).abs<=1.0e-6 ? active.last[1]=hi : active<<[lo,hi]
      end
      active.all?{|lo,hi|hi-lo<=spacing+1.0e-6 && ((lo-a).abs<=1.0e-6 || (hi-b).abs<=1.0e-6)}
    end
  end

  def finish_regional_hip_body(solver,root,parameters,field,course,rows,material)
    hip,eave,peak,chord,control_edge=course;axis=field[:construction_axis]
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140));web=Float(parameters.fetch('web_depth_mm',90))
    lower=Float(parameters['perimeter_mm'].first[2])-depth/2-2
    drop=depth/(2*Math.cos(Float(parameters['pitch_degrees']).degrees))+solver.roof_frame_seating_mm(parameters)
    end_station=eave[axis]<(field[:min][axis]+field[:max][axis])/2.0 ? rows.first[0] : rows.last[0]
    wall_terminal=Array(field[:hip_wall_terminals]).find{|terminal|finite_course_contains?(control_edge,terminal.fetch(:actual_edge))}
    if wall_terminal
      direction=peak[axis]<=>eave[axis]
      hip_length=Math.hypot(peak[0]-eave[0],peak[1]-eave[1])
      unit=[(peak[0]-eave[0])/hip_length,(peak[1]-eave[1])/hip_length]
      complete_web=wall_hip_web_inset(unit,wall_terminal.fetch(:inward),width,web)+web/2+2
      choices=rows.map(&:first).select do |station|
        fraction=(station-eave[axis])/(peak[axis]-eave[axis])
        fraction.between?(0,1) && hip_length*fraction>=complete_web
      end
      raise 'Primary wall hip has no complete interior receiving row' if choices.empty?
      end_station=choices.min_by{|station|(station-eave[axis])*direction}
    end
    fraction=(end_station-eave[axis])/(peak[axis]-eave[axis]);finish=solver.interpolate(eave,peak,[[fraction,0.0].max,1.0].min)
    base=[[eave[0],eave[1],lower],[finish[0],finish[1],lower]]
    solver.member(hip,'Hip base',base,width,depth,material,hip.layer)
    Array(field[:hip_wall_terminals]).each do |terminal|
      next unless finite_course_contains?(control_edge,terminal.fetch(:actual_edge))
      dx=peak[0]-eave[0];dy=peak[1]-eave[1];length=Math.hypot(dx,dy)
      inset=wall_hip_web_inset([dx/length,dy/length],terminal.fetch(:inward),width,web)
      point=[eave[0]+dx/length*inset,eave[1]+dy/length*inset,lower+depth/2+2]
      plane=actual_soffit_plane(chord,solver::D)
      raise 'Primary wall hip has no finite soffit' unless plane
      upper=-(plane[0]*point[0]+plane[1]*point[1]+plane[3])/plane[2]
      web_finish=point.dup;web_finish[2]=upper+(plane[0]*dx/length+plane[1]*dy/length).abs/plane[2].abs*web/2
      raise 'Primary wall hip cannot fit its complete terminal web' unless upper>point[2]
      part=solver.member(hip,'Hip wall terminal web',[point,web_finish],width,web,material,hip.layer,Geom::Vector3d.new(-dy,dx,0))
      raise 'Primary wall hip terminal web could not be built' unless part
      clip_member(part,plane)
      part.set_attribute(solver::D,'member_role','wall_terminal_web')
      part.set_attribute(solver::D,'abutment_edge',terminal[:edge])
      part.set_attribute(solver::D,'receiving_member_pid',chord.persistent_id)
      part.set_attribute(solver::D,'wall_bearing_status','unverified_actual_receiver')
    end
    top=[finish[0],finish[1],finish[2]-drop]
    if top[2]-lower>web
      [base.last,solver.interpolate(*base,0.55)].each_with_index do |first,index|
        part=solver.member(hip,index.zero? ? 'Hip back' : 'Hip creeper web',[first,top],width,web,material,hip.layer)
        clip_member(part,RoofJunctionInfill.soffit_plane(chord)) if part
      end
    end
    hip.entities.grep(Sketchup::Group).reject{|part|part==chord}.each{|part|clip_physical_member_ends(solver,part,parameters)}
    control_eave,control_peak=control_edge.sort_by(&:last)
    actual=Array(parameters.dig('_abutment_physical_network','hip'));buried=actual.none?{|edge|edge==control_edge}
    chord.set_attribute(solver::D,'member_role','abutment_parent_hip') if buried
    p=buried ? parameters.merge('_buried_parent_course'=>true) : parameters
    perimeter=buried ? [[field[:virtual_min][0],field[:virtual_min][1]],[field[:virtual_max][0],field[:virtual_min][1]],[field[:virtual_max][0],field[:virtual_max][1]],[field[:virtual_min][0],field[:virtual_max][1]]] : parameters['_abutment_physical_parameters']['perimeter_mm']
    build_controlled_creepers(solver,root,p,perimeter,control_eave,control_peak,axis,end_station,drop,lower,material,chord)
  end

  def build_complete_primary(solver,root,parameters,field,network,material)
    axis=field.fetch(:construction_axis);across=1-axis
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    web=Float(parameters.fetch('web_depth_mm',90));spacing=Float(parameters.fetch('frame_spacing_mm',600))
    pitch=Float(parameters.fetch('pitch_degrees')).degrees
    seating=solver.roof_frame_seating_mm(parameters)
    drop=depth/(2*Math.cos(pitch))+seating
    lower=Float(parameters['perimeter_mm'].first[2])-depth/2-2
    stations=solver.station_distances(field[:max][axis]-field[:min][axis],spacing,spacing/2).map{|distance|field[:min][axis]+distance}
    stations=abutment_station_grid(field[:min][axis]+spacing/2,field[:max][axis]-spacing/2,spacing) if parameters['_abutment_physical_parameters']
    mandatory=abutment_primary_stations(solver,parameters,field,axis)
    if parameters['_abutment_physical_parameters'] && !mandatory.empty?
      anchors=([stations.first,stations[1],stations[-2],stations.last].compact+mandatory).sort.uniq{|station|station.round(3)}
      stations=anchors.each_cons(2).flat_map{|a,b|abutment_station_grid(a,b,spacing)}.sort.uniq{|station|station.round(3)}
    else
      stations=(stations+mandatory).sort.uniq{|station|station.round(3)}
    end
    stations=regional_primary_stations(stations,field,parameters,axis,spacing) if field[:regional_role]
    rows=stations.flat_map do |station|
      raw=primary_section_profile(field,axis,station,parameters,seating: seating)
      profiles=field[:regional_role] ? regional_profile_rows(raw,parameters,field.fetch(:body_regions)) : [physical_profile(raw,parameters)].compact
      profiles.filter_map do |profile|
        available=profile[:top].map(&:last).max-depth/2-(lower+depth/2)
        if available<=web+4
          solver.record_fit_skip(root,"Complete primary station #{station}",'primary_web_depth',available,web+4)
          next
        end
        [station,profile]
      end
    end
    return 0 if rows.empty? && parameters['_abutment_physical_parameters']
    raise 'Complete primary section has no full-depth truss stations' if rows.empty?
    perimeter=parameters['_abutment_physical_parameters'] ? parameters['_abutment_physical_parameters']['perimeter_mm'] : parameters['perimeter_mm']
    pending_hips=[]
    section_eave_hip_courses(solver,parameters,field,network).each_with_index do |(control_edge,edge),index|
      eave,peak=edge.sort_by{|point|point[2]}
      hip=root.entities.add_group;hip.name="Complete primary hip #{index+1}";hip.layer=root.layer
      chord=solver.member(hip,'Hip top chord',[eave,peak].map{|point|[point[0],point[1],point[2]-drop]},width,depth,material,hip.layer)
      if field[:regional_role]
        hip.set_attribute(solver::D,'role','roof_truss');hip.set_attribute(solver::D,'layout','hip_truss')
        clip_physical_member_ends(solver,chord,parameters)
        pending_hips<<[hip,eave,peak,chord,control_edge]
        next
      end
      end_station=eave[axis]<(field[:min][axis]+field[:max][axis])/2.0 ? rows.first[0] : rows.last[0]
      fraction=(end_station-eave[axis])/(peak[axis]-eave[axis])
      finish=solver.interpolate(eave,peak,[[fraction,0.0].max,1.0].min)
      base=[[eave[0],eave[1],lower],[finish[0],finish[1],lower]]
      solver.member(hip,'Hip base',base,width,depth,material,hip.layer)
      top=[finish[0],finish[1],finish[2]-drop]
      if top[2]-lower>web
        [base.last,solver.interpolate(*base,0.55)].each_with_index do |first,i|
          part=solver.member(hip,i.zero? ? 'Hip back' : 'Hip creeper web',[first,top],width,web,material,hip.layer)
          clip_member(part,RoofJunctionInfill.soffit_plane(chord)) if part
        end
      end
      hip.set_attribute(solver::D,'role','roof_truss');hip.set_attribute(solver::D,'layout','hip_truss')
      hip.set_attribute(solver::D,'requires_engineering_review',true)
      hip.entities.grep(Sketchup::Group).each{|part|clip_physical_member_ends(solver,part,parameters)}
      control_eave,control_peak=control_edge.sort_by(&:last)
      actual=Array(parameters.dig('_abutment_physical_network','hip'))
      buried=parameters['_abutment_physical_parameters'] && actual.none?{|candidate|candidate==edge}
      chord.set_attribute(solver::D,'member_role','abutment_parent_hip') if buried
      creeper_parameters=buried ? parameters.merge('_buried_parent_course'=>true) : parameters
      creeper_perimeter=buried ? [[field[:virtual_min][0],field[:virtual_min][1]],[field[:virtual_max][0],field[:virtual_min][1]],[field[:virtual_max][0],field[:virtual_max][1]],[field[:virtual_min][0],field[:virtual_max][1]]] : perimeter
      build_controlled_creepers(solver,root,creeper_parameters,creeper_perimeter,control_eave,control_peak,axis,end_station,drop,lower,material,chord)
    end
    receivers=solver.descendant_member_groups(root).map(&:last).select{|part|['Hip top chord','Creeper top chord'].include?(part.name)}+Array(parameters['_abutment_upper_receivers'])
    hip_receivers=section_hip_receivers(receivers,parameters);hips=hip_receivers[:own]
    if field[:regional_role]
      rows=refit_regional_boundary_rows(solver,field,parameters,rows,receivers,hips)
      3.times do |attempt|
        root.entities.grep(Sketchup::Group).select{|group|group.name=='Controlled primary creeper'}.each(&:erase!)
        pending_hips.each do |course|
          hip,_eave,_peak,chord,_edge=course
          hip.entities.grep(Sketchup::Group).reject{|part|part==chord}.each(&:erase!)
          finish_regional_hip_body(solver,root,parameters,field,course,rows,material)
        end
        receivers=solver.descendant_member_groups(root).map(&:last).select{|part|['Hip top chord','Creeper top chord'].include?(part.name)}+Array(parameters['_abutment_upper_receivers'])
        fitted=refit_regional_boundary_rows(solver,field,parameters,rows,receivers,hips)
        same=rows.map(&:first).zip(fitted.map(&:first)).all?{|a,b|b && (a-b).abs<1.0e-6} && rows.length==fitted.length
        rows=fitted
        break if same
        raise 'Regional hip and full-family girder setout did not converge' if attempt==2
      end
    end
    field[:fitted_primary_stations]=rows.map(&:first) if field[:regional_role] && !Array(field[:upper_creeper_courses]).empty?
    rows.each_with_index do |(_station,profile),index|
      family=(index.zero? || index==rows.length-1) ? 'truncated_girder_truss' : (profile[:truncated] ? 'truncated_truss' : 'common_truss')
      frame=build_full_profile(solver,root,parameters,profile,material,family,"Complete primary #{family.tr('_',' ')} #{index+1}",receivers:receivers,hips:hips,all_hips:hip_receivers[:all])
      raise 'Primary boundary girder cannot contain fitted full chords and webs' unless frame
      if field[:regional_role] && field[:body_regions].any?{|rect|[:min,:max].any?{|side|(rect[side][axis]-field["virtual_#{side}".to_sym][axis]).abs>0.1 && (_station-rect[side][axis]-(side==:min ? 1 : -1)*(width/2+2)).abs<=0.1}}
        frame.set_attribute(solver::D,'boundary_girder',true)
      end
    end
  end

  def reuse_regional_upper_creepers(solver,root,parameters,field,rows,drop,lower,material)
    raise 'Regional controlled infill has no fitted primary rows' if rows.empty?
    axis=field.fetch(:construction_axis,field[:axis])
    perimeter=[[field[:virtual_min][0],field[:virtual_min][1]],[field[:virtual_max][0],field[:virtual_min][1]],
      [field[:virtual_max][0],field[:virtual_max][1]],[field[:virtual_min][0],field[:virtual_max][1]]]
    Array(field[:upper_creeper_courses]).each do |course|
      control=course.fetch(:control_edge);actual=course.fetch(:actual_edge)
      raise 'Regional controlled infill receiver is outside its control' unless finite_course_contains?(control,actual)
      matches=Array(parameters['_abutment_upper_receivers']).select do |part|
        next false unless part.valid? && part.get_attribute(solver::D,'supporting_section')==field[:id]
        saved=JSON.parse(part.get_attribute(solver::D,'surface_course_json') || 'null')
        saved && finite_course_contains?(saved,actual) && finite_course_contains?(actual,saved)
      end
      raise 'Regional controlled infill needs one actual owned hip receiver' unless matches.one?
      eave,peak=control.sort_by(&:last)
      end_station=eave[axis]<(field[:min][axis]+field[:max][axis])/2 ? rows.first[0] : rows.last[0]
      direction=eave[axis]>end_station ? 1 : -1
      bottoms=solver.descendant_member_groups(root).map(&:last).select do |part|
        next false unless part.get_attribute(solver::D,'member_role')=='structural_bottom_chord'
        ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
        ends.all?{|q|(q[axis]-end_station).abs<=0.1}
      end
      raise 'Regional reused infill has no unique actual girder bottom' unless bottoms.one?
      face=member_planes(bottoms.first).find{|plane|plane[axis]*direction>0.999999 && plane[1-axis].abs<1.0e-6 && plane[2].abs<1.0e-6}
      raise 'Regional reused infill has no actual girder face' unless face
      before=root.entities.grep(Sketchup::Group)
      build_controlled_creepers(solver,root,parameters.merge('_buried_parent_course'=>true),perimeter,
        eave,peak,axis,end_station,drop,lower,material,matches.first)
      (root.entities.grep(Sketchup::Group)-before).each do |infill|
        finish_reused_creeper_webs(solver,infill,parameters,axis,direction,face,material)
      end
    end
  end

  def actual_soffit_plane(part,dictionary='solid_building_group_build')
    a,b=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    direction=b.zip(a).map{|x,y|x-y};length=Math.sqrt(direction.sum{|value|value*value})
    member_planes(part).find{|plane|plane[2]< -1.0e-6 && plane.first(3).zip(direction).sum{|x,y|x*y}.abs/length<1.0e-6}
  end

  def reused_post_lower_footprint(post,bottom,dictionary)
    faces=post.entities.grep(Sketchup::Face).filter_map do |face|
      polygon=face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}
      polygon if polygon.length>=3 && polygon.map(&:last).minmax.then{|lo,hi|hi-lo<=1.0e-6}
    end
    polygon=faces.min_by{|points|points.first[2]};return unless polygon
    upper=member_planes(bottom).find{|plane|plane[2]>0.999999 && plane.first(2).all?{|value|value.abs<1.0e-6}}
    return unless upper && polygon.all?{|point|(point[2]+upper[3]/upper[2]-2).abs<=1.0e-6}
    projected=polygon.map{|point|[point[0],point[1],point[2]-2]}
    area=lambda do |points|
      return 0.0 if points.length<3
      origin=points.first
      points.drop(1).each_cons(2).sum{|a,b|((a[0]-origin[0])*(b[1]-origin[1])-(a[1]-origin[1])*(b[0]-origin[0])).abs/2}
    end
    original=area.call(projected)
    clipped=projected
    member_planes(bottom).each{|plane|clipped=insert_polygon_clip(clipped,plane.map{|value|-value})}
    retained=area.call(clipped)
    return unless original>1.0e-6 && (retained-original).abs<=1.0e-6
    {clearance_mm:2.0,projected_footprint_mm2:retained}
  end

  def finish_reused_creeper_webs(solver,infill,parameters,axis,direction,girder_face,material)
    parts=infill.entities.grep(Sketchup::Group)
    top=parts.find{|part|part.name=='Creeper top chord'}
    post=parts.find{|part|part.name=='Creeper end web'}
    return unless post
    raise 'Reused creeper has no original top chord' unless top
    ends=JSON.parse(post.get_attribute(solver::D,'member_coordinates_json'))
    raise 'Reused creeper end post is not vertical' unless 2.times.all?{|i|(ends.first[i]-ends.last[i]).abs<=1.0e-6}
    raise 'Reused creeper end post is not on actual girder face' unless ends.all?{|q|(girder_face.first(3).zip(q).sum{|a,b|a*b}+girder_face[3]).abs<=0.1}
    width=Float(parameters.fetch('member_width_mm',45));web=Float(parameters.fetch('web_depth_mm',90))
    shifted=ends.map{|q|q.dup.tap{|point|point[axis]+=direction*(web/2+2)}}
    replacement=solver.member(infill,post.name,shifted,width,web,material,post.layer)
    raise 'Reused creeper end post cannot retain full stock' unless replacement
    post.erase!
    infill.entities.grep(Sketchup::Group).select{|part|part.name.match?(/Creeper.*web/)}.each do |part|
      clip_member(part,RoofJunctionInfill.soffit_plane(top))
      point=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json')).min_by(&:last)
      bearing=lower_web_bearing_plane(infill,point,solver::D)
      raise 'Reused creeper web has no actual lower bearing' unless bearing
      clip_member(part,bearing)
    end
    bottom=infill.entities.grep(Sketchup::Group).find{|part|part.name=='Creeper bottom chord'}
    raise 'Reused creeper has no original bottom chord' unless bottom
    if manual_profile_overlap?(bottom,top)
      fit=abutment_stock_terminal_fit(bottom,top,solver::D)
      raise 'Reused creeper toe has no existing stock fit' unless fit
      clip_member(bottom,fit.first)
      raise 'Reused creeper toe lacks finite bearing' unless !manual_profile_overlap?(bottom,top) && manual_profile_contact_area(bottom,top)>1.0e-6
    end
    diagonal=infill.entities.grep(Sketchup::Group).find{|part|part.name=='Creeper diagonal web'}
    if diagonal && manual_profile_overlap?(diagonal,replacement)
      plane=member_planes(replacement).find{|q|q[axis]*direction>0.999999 && q[1-axis].abs<1.0e-6 && q[2].abs<1.0e-6}
      raise 'Reused creeper post has no finite eave-facing side' unless plane
      q=JSON.parse(diagonal.get_attribute(solver::D,'member_coordinates_json'))
      signs=q.map{|point|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]}
      raise 'Reused creeper post fit is not a longitudinal terminal cut' unless signs.first*signs.last<0
      clip_member(diagonal,plane)
      raise 'Reused creeper diagonal lacks finite post bearing' unless !manual_profile_overlap?(diagonal,replacement) && manual_profile_contact_area(diagonal,replacement)>1.0e-6
    end
    footprint=reused_post_lower_footprint(replacement,bottom,solver::D)
    raise 'Reused creeper post lost its existing lower-clearance footprint' unless footprint && !manual_profile_overlap?(replacement,bottom)
    raise 'Reused creeper post lacks finite top bearing' unless !manual_profile_overlap?(replacement,top) && manual_profile_contact_area(replacement,top)>1.0e-6
    replacement.set_attribute(solver::D,'lower_bearing_clearance_mm',footprint[:clearance_mm])
    replacement.set_attribute(solver::D,'lower_bearing_projected_footprint_mm2',footprint[:projected_footprint_mm2])
    stock=infill.entities.grep(Sketchup::Group)
    raise 'Reused creeper contains open stock' unless stock.all?(&:manifold?)
    raise 'Reused creeper contains intersecting stock' if stock.combination(2).any?{|a,b|manual_profile_overlap?(a,b)}
    infill.set_attribute(solver::D,'reused_source_hip_infill',true)
  end

  def truncated_cap_ends(slopes,axis,station,width,depth,ends,dictionary: 'solid_building_group_build')
    origin=ends.first;dx=ends.last[0]-origin[0];dy=ends.last[1]-origin[1];run=Math.hypot(dx,dy)
    along=[dx/run,dy/run];normal=[-along[1],along[0]];cap=origin[2];lo=0.0;hi=run
    planes=slopes.filter_map{|part|actual_soffit_plane(part,dictionary)}
    planes.each do |plane|
      coefficient=plane.first(2).zip(along).sum{|a,b|a*b}
      offset=plane.first(2).zip(origin).sum{|a,b|a*b}+plane[2]*(cap-depth/2)+plane[3]
      root=-offset/coefficient
      margin=plane.first(2).zip(normal).sum{|a,b|a*b}.abs*width/(2*coefficient.abs)
      coefficient>0 ? lo=[lo,root-margin].min : hi=[hi,root+margin].max
    end
    result=[lo,hi].map{|distance|[origin[0]+along[0]*distance,origin[1]+along[1]*distance,cap]}
    [result,planes]
  end

  def build_truncated_cap(solver,frame,name,ends,width,depth,material,slopes)
    origin=ends.first;dx=ends.last[0]-origin[0];dy=ends.last[1]-origin[1];run=Math.hypot(dx,dy)
    along=[dx/run,dy/run];normal=[-along[1],along[0]]
    ceiling=slopes.filter_map do |part|
      plane=actual_soffit_plane(part,solver::D)
      next unless plane
      face=part.entities.grep(Sketchup::Face).find do |candidate|
        candidate.outer_loop.vertices.all?{|vertex|point=vertex.position.to_a.map(&:to_mm);(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-6}
      end
      next unless face
      polygon=face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}
      coordinate=->(point){point.first(2).zip(origin,normal).sum{|value,base,unit|(value-base)*unit}}
      [-width/2,width/2].filter_map do |offset|
        points=polygon.select{|point|(coordinate.call(point)-offset).abs<=1.0e-6}
        polygon.each_with_index do |a,index|
          b=polygon[(index+1)%polygon.length];sa=coordinate.call(a)-offset;sb=coordinate.call(b)-offset
          next unless sa*sb<0
          fraction=sa/(sa-sb)
          points<<a.zip(b).map{|x,y|x+(y-x)*fraction}
        end
        points.map(&:last).max
      end.min
    end.min
    ends=ends.map(&:dup)
    ends.each{|point|point[2]=[point[2],ceiling-depth/2].min} if ceiling
    fitted,planes=truncated_cap_ends(slopes,nil,nil,width,depth,ends,dictionary:solver::D)
    part=solver.plumb_member(frame,name,fitted,width,depth,material,frame.layer)
    planes.each{|plane|clip_member(part,plane)} if part
    part
  end

  def build_truncated_webs(solver,frame,p,material,tops,flat,bottom)
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));web=Float(p.fetch('web_depth_mm',90))
    lower=JSON.parse(bottom.get_attribute(solver::D,'member_coordinates_json'))
    upper=JSON.parse(flat.get_attribute(solver::D,'member_coordinates_json'))
    dx=upper.last[0]-upper.first[0];dy=upper.last[1]-upper.first[1];run=Math.hypot(dx,dy)
    along=[dx/run,dy/run];across=[-along[1],along[0]]
    bottom_z=lower.first[2]+depth/2;top_z=upper.first[2]-depth/2
    return false if top_z-bottom_z<=2
    normal=Geom::Vector3d.new(across[0],across[1],0)
    if top_z-bottom_z>web+4
      bottom_points=[0.25,0.75].map{|fraction|point=solver.interpolate(*lower,fraction);point[2]=bottom_z+2;point}
      top_points=[0.25,0.5,0.75].map{|fraction|solver.interpolate(*upper,fraction)}
      [[top_points[0],bottom_points[0]],[bottom_points[0],top_points[1]],[top_points[1],bottom_points[1]],[bottom_points[1],top_points[2]]].each_with_index do |ends,index|
        part=solver.member(frame,"Truncated internal web #{index+1}",ends,width,web,material,frame.layer,normal)
        next unless part
        clip_member(part,[0,0,1,-bottom_z-2])
        tops.each{|top|clip_member(part,RoofJunctionInfill.soffit_plane(top))}
      end
    else
      lo=0.0;hi=run
      member_planes(flat).each do |plane|
        coefficient=plane.first(2).zip(along).sum{|a,b|a*b}
        offset=plane.first(2).zip(upper.first).sum{|a,b|a*b}+plane[2]*top_z+plane[3]+
          plane.first(2).zip(across).sum{|a,b|a*b}.abs*width/2+coefficient.abs*web/2
        if coefficient.abs<1.0e-9
          return false if offset>1.0e-6
        elsif coefficient>0
          hi=[hi,-offset/coefficient].min
        else
          lo=[lo,-offset/coefficient].max
        end
      end
      return false if hi<lo-1.0e-6
      spacing=Float(p.fetch('frame_spacing_mm',600))
      positions=hi-lo<=spacing ? [(lo+hi)/2] : solver.station_distances(hi-lo,spacing,0).map{|distance|lo+distance}
      positions.each_with_index do |u,index|
        first=[upper.first[0]+along[0]*u,upper.first[1]+along[1]*u,bottom_z]
        last=first.dup;last[2]=top_z
        solver.member(frame,"Truncated vertical cripple #{index+1}",[first,last],width,web,material,frame.layer,normal)
      end
    end
    true
  end

  def primary_cap_web_receiver(part,cap,dictionary)
    ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json')).sort_by(&:last)
    web_planes=member_planes(part);cap_planes=member_planes(cap)
    return nil if web_planes.empty? || cap_planes.empty?
    patches=cap.entities.grep(Sketchup::Face).zip(cap_planes).filter_map do |face,plane|
      polygon=face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}
      web_planes.each do |cut|
        output=[]
        polygon.each_with_index do |a,index|
          b=polygon[(index+1)%polygon.length]
          sa=cut.first(3).zip(a).sum{|x,y|x*y}+cut[3];sb=cut.first(3).zip(b).sum{|x,y|x*y}+cut[3]
          output<<a if sa<=0
          if sa*sb<0
            fraction=sa/(sa-sb);output<<a.zip(b).map{|x,y|x+(y-x)*fraction}
          end
        end
        polygon=output.uniq;break if polygon.empty?
      end
      next if polygon.length<3
      origin=polygon.first
      area=polygon.each_with_index.sum do |a,index|
        b=polygon[(index+1)%polygon.length]
        u=a.zip(origin).map{|x,y|x-y};v=b.zip(origin).map{|x,y|x-y}
        cross=[u[1]*v[2]-u[2]*v[1],u[2]*v[0]-u[0]*v[2],u[0]*v[1]-u[1]*v[0]]
        cross.zip(plane).sum{|x,y|x*y}
      end.abs/2
      centre=polygon.transpose.map{|values|values.sum/values.length.to_f}
      next unless area>1.0e-6 && member_contains_point?(part,centre,strict:true)
      distances=ends.map{|point|plane.first(3).zip(point).sum{|x,y|x*y}+plane[3]}
      {plane:plane,area:area,distances:distances}
    end
    return nil if patches.empty?
    plane=cap_planes.find{|face|face[2]< -0.999999 && face.first(2).all?{|value|value.abs<1.0e-6}}
    return nil unless plane
    point=ends.last.dup
    point[2]=-(plane[0]*point[0]+plane[1]*point[1]+plane[3])/plane[2]
    unless point[2]>ends.first[2]+1.0e-6 && point[2]<ends.last[2]-1.0e-6 && member_contains_point?(cap,point)
      corner=patches.select{|patch|patch[:distances].all?{|distance|distance>1.0e-6}}.max_by{|patch|patch[:area]}
      return corner ? {plane:corner[:plane],corner:true} : nil
    end
    {point:point,plane:plane}
  end

  def lower_web_bearing_plane(parent,point,dictionary)
    parent.entities.grep(Sketchup::Group).each do |base|
      next unless ['Hip base','Creeper bottom chord'].include?(base.name)
      plane=member_planes(base).find{|face|face[2]>0.999999 && face.first(2).all?{|value|value.abs<1.0e-6}}
      next unless plane
      height=-plane[3]/plane[2]
      next unless (point[2]-height-2).abs<=0.1
      projected=[point[0],point[1],height]
      next unless member_contains_point?(base,projected)
      return [plane[0],plane[1],plane[2],plane[3]-2*plane[2]]
    end
    nil
  end

  def fit_reframed_web_post_corners(solver,root)
    parts=solver.descendant_member_groups(root).map(&:last)
    posts=parts.select do |part|
      next false unless part.name=='Creeper end web' && part.get_attribute(solver::D,'end_cut')=='reframed_to_own_primary_cap'
      a,b=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      2.times.all?{|axis|(a[axis]-b[axis]).abs<=1.0e-6}
    end
    parts.each do |part|
      next unless ['Hip diagonal web','Creeper diagonal web'].include?(part.name) && part.get_attribute(solver::D,'end_cut')=='reframed_to_own_primary_cap'
      cap=part.get_attribute(solver::D,'receiving_member_pid');next unless cap
      posts.each do |post|
        next unless post.get_attribute(solver::D,'receiving_member_pid')==cap
        fit=primary_cap_web_receiver(part,post,solver::D)
        next unless fit && fit[:corner]
        clip_member(part,fit[:plane])
        part.set_attribute(solver::D,'corner_cut','fitted_to_adjacent_end_web_face')
        part.set_attribute(solver::D,'receiving_post_pid',post.persistent_id) if post.respond_to?(:persistent_id)
      end
    end
  end

  def finish_primary_cap_webs(solver,root,p,material)
    caps=root.entities.grep(Sketchup::Group).filter_map do |frame|
      next unless %w[truncated_truss truncated_girder_truss common_girder_truss].include?(frame.get_attribute(solver::D,'layout'))
      frame.entities.grep(Sketchup::Group).find do |part|
        next unless part.name.match?(/top chord/i)
        coordinates=part.get_attribute(solver::D,'member_coordinates_json');next unless coordinates
        a,b=JSON.parse(coordinates);(a[2]-b[2]).abs<=1.0e-6
      end
    end
    solver.descendant_member_groups(root).each do |parent,part|
      next unless ['Hip back','Hip diagonal web','Hip creeper web','Creeper end web','Creeper diagonal web'].include?(part.name)
      receiver=caps.filter_map{|cap|fit=primary_cap_web_receiver(part,cap,solver::D);[cap,fit] if fit}.min_by{|cap,fit|JSON.parse(cap.get_attribute(solver::D,'member_coordinates_json')).first[2]}
      next unless receiver
      cap,fit=receiver
      if fit[:corner]
        clip_member(part,fit[:plane])
        part.set_attribute(solver::D,'end_cut','bounded_own_cap_face_bevel')
        next
      end
      original=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      ends=original.map(&:dup);ends[ends.each_index.max_by{|i|ends[i][2]}]=fit[:point]
      depth,width=part.get_attribute(solver::D,'section_mm')
      builder=part.get_attribute(solver::D,'member_builder')=='plumb' ? :plumb_member : :member
      replacement=solver.send(builder,parent,part.name,ends,width,depth,material,part.layer)
      raise 'Supporting web could not reach its actual primary cap' unless replacement
      clip_member(replacement,fit[:plane])
      bearing=lower_web_bearing_plane(parent,ends.min_by(&:last),solver::D)
      clip_member(replacement,bearing) if bearing
      if part.respond_to?(:attribute_dictionaries)
        (part.attribute_dictionaries || []).each do |dictionary|
          dictionary.each_pair do |key,value|
            next if %w[length_mm section_mm member_coordinates_json member_builder end_cut].include?(key)
            replacement.set_attribute(dictionary.name,key,value)
          end
        end
      end
      replacement.set_attribute(solver::D,'end_cut','reframed_to_own_primary_cap')
      replacement.set_attribute(solver::D,'original_member_coordinates_json',original.to_json)
      replacement.set_attribute(solver::D,'receiving_member_pid',cap.persistent_id) if cap.respond_to?(:persistent_id)
      parent.entities.erase_entities(part)
    end
    fit_reframed_web_post_corners(solver,root)
  end

  def build_full_profile(solver,root,parameters,profile,material,family,name,receivers: [],hips: [],all_hips: [],require_web: true)
    if (local=manual_wall_profile_layout(profile))
      return build_manual_wall_profile(solver,root,parameters,profile,material,family,name,local,receivers:receivers,hips:hips,all_hips:all_hips,require_web:require_web)
    end
    axis=profile[:axis];across=1-axis;station=profile[:bottom].first[axis]
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    web=Float(parameters.fetch('web_depth_mm',90));pitch=Float(parameters.fetch('pitch_degrees')).degrees
    lower=profile[:bottom].first[2]
    cap=profile[:top].map(&:last).max
    cap=valley_cap_z(longitudinal_cap_receivers(finite_abutment_receivers(profile,parameters,receivers),axis),axis,station,width,depth,cap) if profile[:truncated]
    rails=build_abutment_bearing_rails(solver,root,parameters,profile,material)
    if !rails.empty?
      flat=profile[:top].each_cons(2).find{|a,b|(a[2]-b[2]).abs<=1.0e-6}
      cap=truncated_cap_z(rails,flat,width,depth,cap)
    end
    half=profile[:truncated] ? depth/2 : depth/(2*Math.cos(pitch))
    needs_web=require_web
    required=half+depth/2+2+(needs_web ? web+2 : 0)
    if cap-lower<=required
      solver.record_fit_skip(root,name,'complete_profile_depth',cap-lower,required)
      rails.each do |part|
        parameters.fetch('_abutment_bearing_courses').delete(part)
        part.parent.instances.first.erase!
      end
      return nil
    end
    frame=root.entities.add_group;frame.name=name;frame.layer=root.layer
    prefix=family=='valley_overbuild_truss' ? 'Valley' : 'Primary'
    flat=nil
    segments=profile[:top].each_cons(2).with_index.to_a
    segments.sort_by!{|(a,b),index|(a[2]-b[2]).abs<1.0e-6 ? 1 : 0}
    sloped_tops=[]
    tops=segments.filter_map do |(a,b),index|
      ends=[a.dup,b.dup];horizontal=(a[2]-b[2]).abs<1.0e-6
      ends.each{|point|point[2]=cap} if horizontal
      part=if horizontal
        build_truncated_cap(solver,frame,"#{prefix} top chord #{index+1}",ends,width,depth,material,sloped_tops)
      else
        solver.plumb_member(frame,"#{prefix} top chord #{index+1}",ends,width,depth,material,frame.layer)
      end
      (horizontal ? [] : hips).each do |hip|
        first,last=JSON.parse(hip.get_attribute(solver::D,'member_coordinates_json'))
        run=last[axis]-first[axis];next if run.abs<1.0e-6
        fraction=(station-first[axis])/run;next unless fraction.between?(0,1)
        shoulder=first[across]+(last[across]-first[across])*fraction
        next unless [a,b].any?{|point|(point[across]-shoulder).abs<0.1}
        clip_member(part,RoofJunctionInfill.receiving_side_plane(hip,solver.interpolate(*ends,0.5))) if part
      end
      fit_incoming_hip_end(part,all_hips,hips,solver::D) if part
      flat=part if horizontal
      sloped_tops<<part if part && !horizontal
      part
    end
    fit_profile_wall_ends(profile,tops)
    cap=JSON.parse(flat.get_attribute(solver::D,'member_coordinates_json')).first[2] if flat
    if cap-lower<=required
      raise 'Fitted truncated cap cannot contain its complete chord family'
    end
    bottom=solver.member(frame,"#{prefix} structural bottom chord",profile[:bottom],width,depth,material,frame.layer)
    bottom.set_attribute(solver::D,'member_role','structural_bottom_chord')
    if profile[:board]
      board=profile[:board]
      selected=material.respond_to?(:call) ? material.call(width,depth) : material
      part=solver.member(frame,'Inclined valley side board',board[:coordinates],board[:width],board[:depth],selected,frame.layer,Geom::Vector3d.new(*board[:across]))
      Array(profile[:planes]).each{|plane|clip_member(part,plane)}
      all_hips.each do |hip|
        next if hips.include?(hip)
        outside=board_terminal_receiver(part,hip,solver::D)
        clip_member(part,RoofJunctionInfill.receiving_side_plane(hip,outside)) if outside
      end
      solver.apply_timber_identity(part,selected) if selected.respond_to?(:name)
      part.set_attribute(solver::D,'member_role','inclined_side_board')
      part.set_attribute(solver::D,'contact_convention','structural_lower_edge_to_board_upslope_side')
    end
    if needs_web
      a,b=profile[:bottom]
      terminal_bay=!Array(profile[:wall_terminals]).empty?
      if terminal_bay
        a,b=terminal_web_bay(profile,web)
      end
      quarter=solver.interpolate(a,b,0.25);three_quarter=solver.interpolate(a,b,0.75)
      [quarter,three_quarter].each{|point|point[2]+=depth/2+2}
      if flat
        ends=JSON.parse(flat.get_attribute(solver::D,'member_coordinates_json'))
        upper_quarter,upper_middle,upper_three_quarter=if terminal_bay
          [quarter[across],(a[across]+b[across])/2,three_quarter[across]].map do |u|
            solver.interpolate(*ends,(u-ends.first[across])/(ends.last[across]-ends.first[across]))
          end
        else
          [0.25,0.5,0.75].map{|t|solver.interpolate(*ends,t)}
        end
      else
        top_at=lambda do |u|
          first,last=profile[:top].each_cons(2).find{|p,q|u.between?(p[across],q[across])}
          solver.interpolate(first,last,(u-first[across])/(last[across]-first[across]))
        end
        upper_quarter=top_at.call(quarter[across]);upper_middle=top_at.call((a[across]+b[across])/2);upper_three_quarter=top_at.call(three_quarter[across])
      end
      normal=Geom::Vector3d.new(*(axis.zero? ? [1,0,0] : [0,1,0]))
      [[upper_quarter,quarter],[quarter,upper_middle],[upper_middle,three_quarter],[three_quarter,upper_three_quarter]].each_with_index do |ends,index|
        part=solver.member(frame,"#{prefix} web #{index+1}",ends,width,web,material,frame.layer,normal)
        next unless part
        clip_member(part,[0,0,1,-lower-depth/2-2])
        tops.each{|top|clip_member(part,RoofJunctionInfill.soffit_plane(top))}
      end
    elsif profile[:truncated]
      raise 'Truncated valley has no finite horizontal chord' unless flat
      top_z=cap-depth/2;bottom_z=lower+depth/2
      spacing=Float(parameters.fetch('frame_spacing_mm',600))
      positions=vertical_cripple_stations(solver,flat,axis,station,top_z,width,web,spacing)
      raise 'Truncated valley cannot fit a full-section vertical cripple' if positions.empty?
      normal=Geom::Vector3d.new(*(axis.zero? ? [1,0,0] : [0,1,0]))
      positions.each_with_index do |u,index|
        first=[0.0,0.0,bottom_z];first[axis]=station;first[across]=u
        last=first.dup;last[2]=top_z
        part=solver.member(frame,"Valley vertical cripple #{index+1}",[first,last],width,web,material,frame.layer,normal)
        part.set_attribute(solver::D,'member_role','vertical_cripple') if part
      end
    end
    closing=Array(profile[:finite_closing_terminals])
    post_profile=closing.empty? ? profile : profile.merge(wall_terminals:Array(profile[:wall_terminals])+closing)
    build_wall_terminal_webs(solver,frame,parameters,post_profile,material,tops,bottom,terminal_hips:all_hips) unless Array(post_profile[:wall_terminals]).empty?
    frame.set_attribute(solver::D,'role','roof_truss');frame.set_attribute(solver::D,'layout',family)
    frame.set_attribute(solver::D,'profile_family',profile[:truncated] ? 'truncated' : 'full_valley')
    frame.set_attribute(solver::D,'requires_engineering_review',true)
    frame.set_attribute(solver::D,'construction_axis',axis)
    frame.set_attribute(solver::D,'terminal_apex',true) if profile[:terminal_apex]
    frame
  end

  def manual_wall_profile_layout(profile)
    return nil unless profile[:manual_wall_terminal]
    segments=profile.fetch(:top).each_cons(2).to_a
    flats=segments.each_index.select { |i| (segments[i][0][2]-segments[i][1][2]).abs<=1.0e-6 }
    if profile[:manual_wall_receiver]
      wall_flat=profile[:manual_wall_terminal][:side]==:min ? 0 : segments.length-1
      raise 'Manual receiver must have one finite cap at its actual wall' unless flats.one? && flats.first==wall_flat &&
        Array(profile[:wall_terminals]).any? { |row| row[:role]==:wall && row[:edge]==profile[:manual_wall_terminal][:edge] }
      return {main:flats.first,receiver:true}
    end
    return nil if flats.map { |i| segments[i][0][2].round(6) }.uniq.length<=1
    raise 'Manual wall needs one finite terminal flat and one main cap' unless flats.length==2
    main=flats.max_by { |i| segments[i][0][2] };low=(flats-[main]).first
    terminal=profile.fetch(:manual_wall_terminal)
    expected=terminal[:side]==:min ? 0 : segments.length-1
    raise 'Manual wall lower flat is not at its actual wall end' unless low==expected &&
      Array(profile[:wall_terminals]).any? { |row| row[:role]==:wall && row[:edge]==terminal[:edge] }
    {main:main,low:low}
  end

  def manual_profile_contact_area(first, second)
    planes=member_planes(second)
    first.entities.grep(Sketchup::Face).map do |face|
      polygon=face.outer_loop.vertices.map { |vertex| vertex.position.to_a.map(&:to_mm) }
      planes.each { |plane| polygon=insert_polygon_clip(polygon,plane.map { |value| -value }) }
      next 0.0 if polygon.length<3
      origin=polygon.first
      polygon.drop(1).each_cons(2).sum do |a,b|
        Geom::Vector3d.new(*a.zip(origin).map { |x,y| x-y }).cross(Geom::Vector3d.new(*b.zip(origin).map { |x,y| x-y })).length/2
      end
    end.max || 0.0
  end

  def manual_profile_web_receiver(part, tops, axis, dictionary, receivers: [])
    cross=1-axis
    vertices=part.entities.grep(Sketchup::Face).flat_map(&:vertices).uniq.map { |vertex| vertex.position.to_a.map(&:to_mm) }
    lo,hi=vertices.map { |point| point[cross] }.minmax
    candidates=tops.filter_map do |top|
      ends=JSON.parse(top.get_attribute(dictionary,'member_coordinates_json'))
      first,last=ends.sort_by { |point| point[cross] }
      next unless [hi,last[cross]].min-[lo,first[cross]].max>1.0e-6
      [top,first,last,(last[2]-first[2])/(last[cross]-first[cross])]
    end.sort_by { |_,first,_,_| first[cross] }
    continuous=!candidates.empty? && lo>=candidates.first[1][cross]-0.001 && hi<=candidates.last[2][cross]+0.001 &&
      candidates.each_cons(2).all? do |a,b|
        bearing=manual_profile_contact_area(a[0],b[0])>1.0e-6 || receivers.any? do |receiver|
          manual_profile_contact_area(a[0],receiver)>1.0e-6 && manual_profile_contact_area(b[0],receiver)>1.0e-6
        end
        a[2][cross]>=b[1][cross]-0.001 && a[3]>=b[3]-1.0e-6 && bearing
      end
    raise 'Manual wall web crosses incompatible finite chord envelopes' unless continuous
    candidates.map(&:first)
  end

  def manual_profile_overlap?(first,second)
    planes=member_planes(first)+member_planes(second)
    vertices=planes.combination(3).filter_map do |a,b,c|
      line=Geom.intersect_plane_plane(a,b);point=line && Geom.intersect_line_plane(line,c)
      next unless point
      xyz=point.to_a
      xyz if planes.all? { |plane| plane.first(3).zip(xyz).sum { |x,y| x*y }+plane[3]<=1.0e-6 }
    end.uniq { |point| point.map { |value| value.round(6) } }
    return false if vertices.length<4
    origin=vertices.first
    vectors=vertices.drop(1).map { |point| Geom::Vector3d.new(*point.zip(origin).map { |x,y| x-y }) }
    first_vector=vectors.find { |vector| vector.length>1.0e-6 };return false unless first_vector
    normal=vectors.map { |vector| first_vector.cross(vector) }.find { |vector| vector.length>1.0e-6 }
    return false unless normal
    normal.normalize!
    vectors.any? { |vector| normal.dot(vector).abs>1.0e-6 }
  end

  def manual_wall_heel_connection(solver,frame,parameters,profile,tops,bottom,local)
    terminal=profile.fetch(:manual_wall_terminal)
    raise 'Manual heel needs one actual wall terminal' unless Array(profile[:wall_terminals])==[terminal]
    low=tops.fetch(local.fetch(:low));ramp_index=local[:low]+(terminal[:side]==:min ? 1 : -1);ramp=tops.fetch(ramp_index)
    raise 'Manual heel has no real intersecting terminal chords' unless manual_profile_overlap?(bottom,low) && manual_profile_overlap?(bottom,ramp)
    raise 'Manual heel top chords have no finite mutual bearing' unless manual_profile_contact_area(low,ramp)>1.0e-6
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    axis=profile[:axis];cross=1-axis;sign=terminal[:side]==:min ? 1 : -1
    main=JSON.parse(tops.fetch(local[:main]).get_attribute(solver::D,'member_coordinates_json'))
    limit=main.map { |point| point[cross] }.minmax.fetch(terminal[:side]==:min ? 0 : 1)+sign*width
    centre=profile[:bottom].first;section=bottom.get_attribute(solver::D,'section_mm')
    protected_points=[-1,1].product([-1,1]).map do |a,b|
      point=centre.dup;point[axis]+=a*width/2;point[cross]=limit;point[2]+=b*depth/2;point
    end
    protected_points+=bottom.entities.grep(Sketchup::Face).flat_map(&:vertices).uniq.map { |vertex| vertex.position.to_a.map(&:to_mm) }.select { |point| sign*(point[cross]-limit)>=-1.0e-6 }
    raise 'Manual heel has no intact interior full section' unless protected_points.all? { |point| member_contains_point?(bottom,point) }
    cuts=[low,ramp].map do |receiver|
      fit=abutment_stock_terminal_fit(bottom,receiver,solver::D)
      raise 'Manual heel has no finite original terminal fitting patch' unless fit
      clip_member(bottom,fit.first)
      {receiver_pid:receiver.persistent_id,plane:fit.first}
    end
    raise 'Manual heel changed interior stock or its specified section' unless bottom.get_attribute(solver::D,'section_mm')==section && protected_points.all? { |point| member_contains_point?(bottom,point) }
    raise 'Manual heel is not a closed stock member' unless bottom.manifold?
    raise 'Manual heel retains intersecting local chord volumes' if [low,ramp].any? { |top| manual_profile_overlap?(bottom,top) }
    bearing=manual_profile_contact_area(bottom,ramp)
    raise 'Manual heel has no finite fitted chord bearing' unless bearing>1.0e-6
    bottom.set_attribute(solver::D,'end_cut','manual_wall_finite_heel')
    bottom.set_attribute(solver::D,'receiving_member_pid',ramp.persistent_id)
    frame.set_attribute(solver::D,'wall_terminals_json',profile[:wall_terminals].to_json)
    frame.set_attribute(solver::D,'manual_wall_heel_json',{edge:terminal[:edge],cuts:cuts,bearing_area_mm2:bearing,
      top_joint_area_mm2:manual_profile_contact_area(low,ramp),protected_stock_points:protected_points.length}.to_json)
    other=tops.reject { |top| [low,ramp].include?(top) }.select { |top| manual_profile_overlap?(bottom,top) }
    frame.set_attribute(solver::D,'manual_wall_other_overlap_context_json',other.map { |top| {member_pid:top.persistent_id,name:top.name,status:'requires_actual_receiver_context'} }.to_json)
  end

  def build_manual_wall_profile(solver,root,parameters,profile,material,family,name,local,receivers: [],hips: [],all_hips: [],require_web: true)
    raise 'Manual wall profile has an incompatible web family' unless local[:receiver] ? !require_web : require_web
    axis=profile[:axis];cross=1-axis
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140));web=Float(parameters.fetch('web_depth_mm',90))
    lower=profile[:bottom].first[2];cap=profile[:top].map(&:last).max
    required=local[:receiver] ? depth+2 : depth+web+4
    raise 'Manual wall main cap cannot contain its full chord and web family' unless cap-lower>required
    frame=root.entities.add_group;frame.name=name;frame.layer=root.layer
    prefix=family=='valley_overbuild_truss' ? 'Valley' : 'Primary'
    tops=profile[:top].each_cons(2).with_index.map do |(a,b),index|
      part=solver.plumb_member(frame,"#{prefix} top chord #{index+1}",[a,b],width,depth,material,frame.layer)
      raise 'Manual wall chord could not retain its full stock' unless part
      hips.each do |hip|
        first,last=JSON.parse(hip.get_attribute(solver::D,'member_coordinates_json'))
        run=last[axis]-first[axis];next if run.abs<1.0e-6
        fraction=(a[axis]-first[axis])/run;next unless fraction.between?(0,1)
        shoulder=first[cross]+(last[cross]-first[cross])*fraction
        next unless [a,b].any? { |point| (point[cross]-shoulder).abs<0.1 }
        clip_member(part,RoofJunctionInfill.receiving_side_plane(hip,solver.interpolate(a,b,0.5)))
      end
      fit_incoming_hip_end(part,all_hips,hips,solver::D)
      part
    end
    fit_profile_wall_ends(profile,tops)
    joints=tops.each_cons(2).map do |a,b|
      area=manual_profile_contact_area(a,b)
      shared=(receivers+all_hips+hips).uniq.find do |receiver|
        manual_profile_contact_area(a,receiver)>1.0e-6 && manual_profile_contact_area(b,receiver)>1.0e-6
      end unless area>1.0e-6
      raise 'Manual wall top chords have no finite joint bearing' unless area>1.0e-6 || shared
      {first:a.persistent_id,last:b.persistent_id,area_mm2:area,receiving_member_pid:shared&.persistent_id}
    end
    bottom=solver.member(frame,"#{prefix} structural bottom chord",profile[:bottom],width,depth,material,frame.layer)
    raise 'Manual wall bottom chord could not retain its full stock' unless bottom
    bottom.set_attribute(solver::D,'member_role','structural_bottom_chord')
    if local[:receiver]
      tops.reject { |top| top==tops[local[:main]] }.each do |top|
        next unless manual_profile_overlap?(bottom,top)
        fit=abutment_stock_terminal_fit(bottom,top,solver::D)
        raise 'Manual receiver toe has no finite existing stock fit' unless fit
        clip_member(bottom,fit.first)
        raise 'Manual receiver toe lacks finite bearing' unless !manual_profile_overlap?(bottom,top) && manual_profile_contact_area(bottom,top)>1.0e-6
      end
      flat=tops.fetch(local[:main]);z=cap-depth/2
      bay=terminal_web_bay(profile,web).map { |point| point[cross] }.minmax
      positions=vertical_cripple_stations(solver,flat,axis,profile[:bottom].first[axis],z,width,web,
        Float(parameters.fetch('frame_spacing_mm',600)),center_bounds:[bay.first+web/2,bay.last-web/2])
      raise 'Manual receiver has no complete finite vertical post family' if positions.empty?
      positions.each do |coordinate|
        first=[0,0,lower+depth/2];first[axis]=profile[:bottom].first[axis];first[cross]=coordinate
        last=first.dup;last[2]=z
        part=solver.member(frame,'Primary vertical cripple',[first,last],width,web,material,frame.layer,Geom::Vector3d.new(*(axis.zero? ? [1,0,0] : [0,1,0])))
        raise 'Manual receiver vertical post could not retain its stock' unless part
        clip_member(part,actual_soffit_plane(flat,solver::D))
        clip_member(part,[0,0,1,-lower-depth/2])
        raise 'Manual receiver post lacks finite top/bottom bearing' unless
          manual_profile_contact_area(part,flat)>1.0e-6 && manual_profile_contact_area(part,bottom)>1.0e-6 &&
          !manual_profile_overlap?(part,flat) && !manual_profile_overlap?(part,bottom)
        part.set_attribute(solver::D,'member_role','vertical_cripple')
      end
    else
    a,b=terminal_web_bay(profile,web)
    quarter=solver.interpolate(a,b,0.25);three_quarter=solver.interpolate(a,b,0.75)
    [quarter,three_quarter].each { |point| point[2]+=depth/2+2 }
    main=tops.fetch(local.fetch(:main));ends=JSON.parse(main.get_attribute(solver::D,'member_coordinates_json'))
    first,last=ends.map { |point| point[cross] }.minmax
    upper=[quarter[cross],(a[cross]+b[cross])/2,three_quarter[cross]].map do |coordinate|
      raise 'Manual wall ordinary web node leaves its main cap' unless coordinate.between?(first,last)
      solver.interpolate(*ends,(coordinate-ends.first[cross])/(ends.last[cross]-ends.first[cross]))
    end
    normal=Geom::Vector3d.new(*(axis.zero? ? [1,0,0] : [0,1,0]))
    [[upper[0],quarter],[quarter,upper[1]],[upper[1],three_quarter],[three_quarter,upper[2]]].each_with_index do |coordinates,index|
      part=solver.member(frame,"#{prefix} web #{index+1}",coordinates,width,web,material,frame.layer,normal)
      raise 'Manual wall ordinary web could not retain its full stock' unless part
      web_receivers=manual_profile_web_receiver(part,tops,axis,solver::D,receivers:(receivers+all_hips+hips).uniq)
      clip_member(part,[0,0,1,-lower-depth/2-2])
      web_receivers.each do |receiver|
        plane=actual_soffit_plane(receiver,solver::D)
        raise 'Manual wall web has no actual finite chord soffit' unless plane
        clip_member(part,plane)
      end
      bearing=web_receivers.select { |receiver| manual_profile_contact_area(part,receiver)>1.0e-6 }
      raise 'Manual wall web has no finite top bearing' if bearing.empty?
      part.set_attribute(solver::D,'receiving_member_pid',bearing.first.persistent_id)
      part.set_attribute(solver::D,'receiving_member_pids_json',bearing.map(&:persistent_id).to_json)
    end
    end
    begin
      build_wall_terminal_webs(solver,frame,parameters,profile,material,tops,bottom)
    rescue RuntimeError=>error
      raise unless !local[:receiver] && error.message=='Wall end web has no finite top-chord receiver'
      manual_wall_heel_connection(solver,frame,parameters,profile,tops,bottom,local)
    end
    parts=solver.descendant_member_groups(frame).map(&:last)
    raise 'Manual wall profile contains an open stock member' unless parts.all?(&:manifold?)
    frame.set_attribute(solver::D,'role','roof_truss');frame.set_attribute(solver::D,'layout',family)
    frame.set_attribute(solver::D,'profile_family','manual_wall_finite_caps')
    frame.set_attribute(solver::D,'construction_axis',axis)
    frame.set_attribute(solver::D,'finite_chord_joints_json',joints.to_json)
    frame.set_attribute(solver::D,'requires_engineering_review',true)
    frame
  end

  # Reserve complete terminal posts before setting out the ordinary web nodes.
  # Their side faces bound this bay; the end posts retain their original seats.
  def terminal_web_bay(profile,web)
    across=1-profile[:axis]
    a,b=profile[:bottom].map(&:dup)
    Array(profile[:wall_terminals]).each do |terminal|
      if terminal[:side]==:min
        a[across]=[a[across],terminal[:coordinate]+web+4].max
      else
        b[across]=[b[across],terminal[:coordinate]-web-4].min
      end
    end
    raise 'Terminal posts leave no complete ordinary web bay' unless b[across]-a[across]>=2*web+4
    [a,b]
  end

  def build_wall_terminal_webs(solver,frame,p,profile,material,tops,bottom,terminal_hips: [])
    axis=profile[:axis];across=1-axis;station=profile[:bottom].first[axis]
    width=Float(p.fetch('member_width_mm',45));web=Float(p.fetch('web_depth_mm',90));depth=Float(p.fetch('truss_chord_depth_mm',140))
    lower=profile[:bottom].first[2]+depth/2
    normal=Geom::Vector3d.new(*(axis.zero? ? [1,0,0] : [0,1,0]))
    profile[:wall_terminals].each do |terminal|
      side=terminal[:side]==:min ? 1 : -1
      u=terminal[:coordinate]+side*(web/2+2)
      if Array(profile[:finite_closing_terminals]).include?(terminal) && terminal.key?(:web_center_mm)
        u=RoofFiniteTerminalHandoff.verified_center(profile,terminal,p,terminal_hips)
      end
      raise 'Wall terminal cannot fit its complete end web' unless u.between?(*profile[:bottom].map{|point|point[across]}.minmax)
      point=[0.0,0.0,lower];point[axis]=station;point[across]=u
      receivers=tops.filter_map do |part|
        ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
        next unless u.between?(*ends.map{|end_point|end_point[across]}.minmax)
        plane=actual_soffit_plane(part,solver::D);next unless plane
        upper=-(plane[0]*point[0]+plane[1]*point[1]+plane[3])/plane[2]
        [part,plane,upper]
      end
      receiver,plane,upper=receivers.min_by{|_part,_plane,z|z}
      raise 'Wall end web has no finite top-chord receiver' unless receiver && upper>lower+1.0e-6
      finish=point.dup;finish[2]=upper+(plane[across]/plane[2]).abs*web/2
      part=solver.member(frame,'Wall terminal web',[point,finish],width,web,material,frame.layer,normal)
      raise 'Wall terminal web could not be built' unless part
      clip_member(part,plane)
      part.set_attribute(solver::D,'abutment_edge',terminal[:edge])
      part.set_attribute(solver::D,'member_role','wall_terminal_web')
      part.set_attribute(solver::D,'receiving_member_pid',receiver.persistent_id) if receiver.respond_to?(:persistent_id)
      part.set_attribute(solver::D,'bearing_member_pid',bottom.persistent_id) if bottom.respond_to?(:persistent_id)
    end
    frame.set_attribute(solver::D,'wall_terminals_json',profile[:wall_terminals].to_json)
  end

  def controlled_creeper_stations(solver,parameters,limit,eave,direction,axis)
    spacing=Float(parameters.fetch('frame_spacing_mm',600));width=Float(parameters.fetch('member_width_mm',45))
    stations=solver.station_distances(limit,spacing,spacing/2)
    stations=abutment_station_grid(spacing/2,limit-spacing/2,spacing) if parameters['_abutment_physical_parameters']
    tail=limit-width/2
    stations<<tail if tail>0 && (stations.empty? || tail-stations.last>spacing/4)
    if direction[axis].abs<1.0e-6
      cross=1-axis
      Array(parameters['_insert_creeper_courses']).each do |course|
        distance=(course-eave[cross])/direction[cross]
        stations<<distance if distance>0 && distance<limit && stations.none?{|old|(old-distance).abs<1.0e-6}
      end
    end
    stations.sort
  end

  def physical_creeper_course(start,finish,physical,width)
    axis=2.times.max_by{|i|(finish[i]-start[i]).abs};fixed=1-axis
    raise 'Parent creeper needs an orthogonal physical course' if (finish[fixed]-start[fixed]).abs>0.1
    polygon=physical.fetch('perimeter_mm');intervals=[[start[axis],finish[axis]].minmax]
    [start[fixed]-width/2,start[fixed],start[fixed]+width/2].each do |station|
      intervals=intervals.flat_map{|a,b|physical_row_intervals(polygon,fixed,station).filter_map{|c,d|lo=[a,c].max;hi=[b,d].min;[lo,hi] if hi-lo>0.1}}
    end
    range=intervals.find{|a,b|finish[axis].between?(a-0.1,b+0.1)}
    return unless range
    direction=finish[axis]>start[axis] ? 1 : -1
    coordinate=direction>0 ? range.first : range.last
    return {start:start.dup,terminal:nil} if (coordinate-start[axis]).abs<=0.1
    edge=polygon.each_index.find do |i|
      a,b=polygon[i],polygon[(i+1)%polygon.length]
      (a[axis]-coordinate).abs<=0.1 && (b[axis]-coordinate).abs<=0.1 &&
        [start[fixed]-width/2,start[fixed]+width/2].all?{|value|value.between?(*[a[fixed],b[fixed]].minmax)}
    end
    return unless edge
    fraction=(coordinate-start[axis])/(finish[axis]-start[axis]).to_f
    point=start.zip(finish).map{|a,b|a+(b-a)*fraction}
    {start:point,terminal:{edge:edge,role:Array(physical['abutment_edges']).include?(edge) ? :wall : :eave}}
  end

  def build_controlled_creepers(solver,root,parameters,perimeter,eave,peak,axis,girder,drop,lower,material,hip)
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    web=Float(parameters.fetch('web_depth_mm',90));spacing=Float(parameters.fetch('frame_spacing_mm',600))
    corner=perimeter.each_index.min_by{|i|Math.hypot(perimeter[i][0]-eave[0],perimeter[i][1]-eave[1])}
    inward=girder>eave[axis] ? 1 : -1
    body_limit=(girder-eave[axis])*inward-width/2
    [perimeter[(corner-1)%perimeter.length],perimeter[(corner+1)%perimeter.length]].each do |neighbour|
      dx=neighbour[0]-eave[0];dy=neighbour[1]-eave[1];length=Math.hypot(dx,dy)
      direction=[dx/length,dy/length]
      projected=(peak[0]-eave[0])*direction[0]+(peak[1]-eave[1])*direction[1]
      limit=[projected,length].min
      next unless limit>=spacing
      stations=controlled_creeper_stations(solver,parameters,limit,eave,direction,axis)
      stations=RoofUpperSetout.creeper_stations(solver,parameters,stations,eave,peak,direction,axis,girder,drop,lower,hip,limit) if parameters['_measured_section_handoff']
      stations.each do |distance|
        start=[eave[0]+direction[0]*distance,eave[1]+direction[1]*distance,eave[2]-drop]
        next if (start[axis]-eave[axis])*inward>body_limit+0.1
        surface=solver.interpolate(eave,peak,distance/projected)
        finish=[surface[0],surface[1],surface[2]-drop]
        wall_terminal=nil
        if (physical=parameters['_abutment_physical_parameters'])
          polygon=physical.fetch('perimeter_mm')
          next unless parameters['_buried_parent_course'] || polygon.each_with_index.any?{|a,i|!Array(physical['abutment_edges']).include?(i) && solver.point_segment_distance_2d(start,a,polygon[(i+1)%polygon.length])<=0.1}
          ends=JSON.parse(hip.get_attribute(solver::D,'member_coordinates_json'))
          next unless solver.point_segment_distance_2d(finish,*ends)<=0.1
          course_axis=2.times.max_by{|i|(finish[i]-start[i]).abs};fixed=1-course_axis
          if parameters['_regional_primary_restoration'] && parameters['_buried_parent_course']
            fitted=physical_creeper_course(start,finish,physical,width)
            next unless fitted
            start=fitted[:start];wall_terminal=fitted[:terminal]
          else
            next unless [start[fixed]-width/2,start[fixed],start[fixed]+width/2].all? do |station|
              physical_row_intervals(polygon,fixed,station).any?{|lo,hi|[start[course_axis],finish[course_axis]].min>=lo-0.1 && [start[course_axis],finish[course_axis]].max<=hi+0.1}
            end
          end
        end
        body=finish.dup
        if (body[axis]-eave[axis])*inward>body_limit
          fraction=(eave[axis]+inward*body_limit-start[axis])/(body[axis]-start[axis])
          body=solver.interpolate(start,finish,fraction)
        end
        frame=root.entities.add_group;frame.name='Controlled primary creeper';frame.layer=root.layer
        top=solver.member(frame,'Creeper top chord',[start,finish],width,depth,material,frame.layer)
        clip_member(top,RoofJunctionInfill.receiving_side_plane(hip,start)) if top
        base=[[start[0],start[1],lower],[body[0],body[1],lower]]
        bottom=solver.member(frame,'Creeper bottom chord',base,width,depth,material,frame.layer)
        bottom.set_attribute(solver::D,'member_role','structural_bottom_chord') if bottom
        if wall_terminal
          course_axis=2.times.max_by{|i|(finish[i]-start[i]).abs};fixed=1-course_axis
          web_direction=finish[course_axis]>start[course_axis] ? 1 : -1
          point=start.dup;point[course_axis]+=web_direction*(web/2+2);point[2]=lower+depth/2+2
          plane=actual_soffit_plane(top,solver::D)
          raise 'Wall-fitted parent creeper has no complete terminal receiver' unless plane && (body[course_axis]-point[course_axis])*web_direction>web/2+2
          upper=-(plane[0]*point[0]+plane[1]*point[1]+plane[3])/plane[2]
          web_finish=point.dup;web_finish[2]=upper+(plane[course_axis]/plane[2]).abs*web/2
          raise 'Wall-fitted parent creeper cannot fit its full end web' unless upper>point[2]
          normal=[0,0,0];normal[fixed]=1
          part=solver.member(frame,'Wall parent creeper end web',[point,web_finish],width,web,material,frame.layer,Geom::Vector3d.new(*normal))
          raise 'Wall-fitted parent creeper end web could not be built' unless part
          clip_member(part,plane)
          part.set_attribute(solver::D,'member_role','wall_terminal_web');part.set_attribute(solver::D,'abutment_edge',wall_terminal[:edge])
          part.set_attribute(solver::D,'receiving_member_pid',top.persistent_id);part.set_attribute(solver::D,'bearing_member_pid',bottom.persistent_id)
          part.set_attribute(solver::D,'wall_bearing_status','unverified_actual_receiver')
        end
        if body[2]-lower>depth+web+4
          [base.last,solver.interpolate(*base,0.5)].each_with_index do |point,i|
            first=point.dup;first[2]+=depth/2+2
            part=solver.member(frame,i.zero? ? 'Creeper end web' : 'Creeper diagonal web',[first,body],width,web,material,frame.layer)
            clip_member(part,RoofJunctionInfill.soffit_plane(top)) if part
          end
        end
        frame.set_attribute(solver::D,'role','roof_truss');frame.set_attribute(solver::D,'layout','creeper_truss')
        frame.set_attribute(solver::D,'requires_engineering_review',true)
        frame.entities.grep(Sketchup::Group).each{|part|clip_physical_member_ends(solver,part,parameters)}
      end
    end
  end

  def members(group,solver)
    group.entities.flat_map do |part|
      c=part.get_attribute(solver::D,'member_coordinates_json')
      c ? JSON.parse(c) : members(part,solver)
    end
  end

  def family_counts(root,dictionary)
    counts=Hash.new(0)
    visit=lambda do |entities|
      entities.grep(Sketchup::Group).each do |group|
        layout=group.get_attribute(dictionary,'layout')
        counts[layout]+=1 if layout
        visit.call(group.entities) unless group.get_attribute(dictionary,'member_coordinates_json')
      end
    end
    visit.call(root.entities)
    counts
  end

  def layered_topology(fields)
    return regional_layered_topology(fields) if fields.any?{|field|field[:regional_role]}
    return nil unless exterior_gable_ends?(fields)
    return nil unless fields.all?{|field|(field[:min][1-field[:axis]]-field[:virtual_min][1-field[:axis]]).abs<0.1 && (field[:max][1-field[:axis]]-field[:virtual_max][1-field[:axis]]).abs<0.1}
    parents={};sides={};attachments={}
    fields.each do |field|
      axis=field[:axis]
      ends=[:min,:max].select{|side|(field[side][axis]-field[side==:min ? :virtual_min : :virtual_max][axis]).abs>0.1}
      if ends.length==2
        half=(field[:virtual_max][1-axis]-field[:virtual_min][1-axis])/2.0
        return nil unless field[:min][axis]>=field[:virtual_min][axis]+half-0.1 && field[:max][axis]<=field[:virtual_max][axis]-half+0.1
        receivers=ends.to_h{|side|[side,receiving_section(field,fields,axis,side)]}
        return nil unless receivers.values.all? && receivers.values.map{|parent|parent[:id]}.uniq.length==2
        return nil unless receivers.values.all?{|parent|parent[:axis]!=axis}
        attachments[field[:id]]=receivers.transform_values{|parent|parent[:id]}
        parents[field[:id]]=nil
      elsif ends.empty?
        parents[field[:id]]=nil
      else
        parent=receiving_section(field,fields,axis,ends.first)
        return nil unless parent
        parents[field[:id]]=parent[:id];sides[field[:id]]=ends.first
      end
    end
    return nil if fields.any?{|field|!field[:gable_ends].empty? && parents[field[:id]].nil?}
    highest=fields.max_by{|field|height(field,*2.times.map{|i|(field[:virtual_min][i]+field[:virtual_max][i])/2.0})}
    return nil unless parents[highest[:id]].nil?
    depths={}
    visit=lambda do |id,seen|
      return depths[id] if depths.key?(id)
      return nil if seen.include?(id)
      receiver_ids=attachments[id] ? attachments[id].values : [parents[id]].compact
      receiver_depths=receiver_ids.map{|parent|visit.call(parent,seen+[id])}
      return nil if receiver_depths.any?(&:nil?)
      depths[id]=receiver_ids.empty? ? 0 : receiver_depths.max+1
    end
    return nil unless fields.all?{|field|!visit.call(field[:id],[]).nil?}
    result={parents:parents,sides:sides,depths:depths}
    result[:attachments]=attachments unless attachments.empty?
    result
  end

  def exterior_gable_ends?(fields)
    fields.all? do |field|
      field[:gable_ends].all? do |side|
        axis=field[:axis];cross=1-axis;at=field[side][axis]
        (at-field[side==:min ? :virtual_min : :virtual_max][axis]).abs<0.1 &&
          fields.none? do |other|
            other!=field && (other[side==:min ? :max : :min][axis]-at).abs<0.1 &&
              [field[:max][cross],other[:max][cross]].min>[field[:min][cross],other[:min][cross]].max+0.1
          end
      end
    end
  end

  def section_end_girder(solver,p,field,side,girder)
    axis=field[:axis];outer=side==:min ? :max : :min
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));web=Float(p.fetch('web_depth_mm',90))
    lower=Float(p['perimeter_mm'].first[2])-depth/2-2
    end_girder=girder
    hip_run=(field[:virtual_max][1-axis]-field[:virtual_min][1-axis])/2.0
    inward=side==:min ? -1 : 1
    spacing=Float(p.fetch('frame_spacing_mm',600))
    if (girder-field[outer][axis]).abs>hip_run+width
      candidate=solver.station_distances(hip_run,spacing,spacing/2).find do |distance|
        station=field[outer][axis]+inward*distance
        profile=physical_profile(primary_section_profile(field,axis,station,p,seating:solver.roof_frame_seating_mm(p)),p)
        next false unless profile
        profile[:top].map(&:last).max-depth/2-(lower+depth/2)>web+4
      end
      raise 'Long section has no full-depth hip-end girder station' unless candidate
      end_girder=field[outer][axis]+inward*candidate
    end
    end_girder
  end

  def shortened_eave_hip_end?(parameters,field,side)
    return false unless parameters['_shortened_eave_end_profile'] && !parameters['_abutment_physical_parameters']
    axis=field[:axis];outer=side==:min ? :max : :min
    direction=side==:min ? -1 : 1
    half=(field[:virtual_max][1-axis]-field[:virtual_min][1-axis])/2.0
    # Continue only an exterior hip whose internal seam falls before its peak.
    (field[outer][axis]-field[outer==:min ? :virtual_min : :virtual_max][axis]).abs<=0.1 &&
      (field[side][axis]-field[side==:min ? :virtual_min : :virtual_max][axis]).abs>0.1 &&
      direction*(field[side][axis]-field[outer][axis])>0.1 &&
      direction*(field[outer][axis]+direction*half-field[side][axis])>0.1
  end

  def manual_wall_raised_hip_receiver?(solver,parameters,field,edges)
    wall=field[:manual_wall_end]
    return false unless wall && edges.one? && parameters['_abutment_physical_parameters']
    same=->(a,b) { a.zip(b).all? { |x,y| (x-y).abs<=0.1 } }
    eave,peak=edges.first.last.sort_by(&:last)
    physical=parameters.fetch('_abutment_physical_parameters')
    base=physical.fetch('perimeter_mm').first[2]
    network=parameters.fetch('_abutment_physical_network')
    candidates=Array(network['hip']).select do |edge|
      low,high=edge.sort_by(&:last)
      low[2]>base+0.1 && same.call(high,peak) &&
        2.times.all? { |axis| low[axis].between?(field[:min][axis]-0.1,field[:max][axis]+0.1) }
    end
    return false unless candidates.one?
    partner=candidates.first;low=partner.min_by(&:last)
    ridges=Array(network['ridge']).select do |ridge|
      first,last=ridge.sort_by { |point| (point[1-wall[:along]]-wall[:coordinate]).abs }
      same.call(last,low) && (first[1-wall[:along]]-wall[:coordinate]).abs<=0.1 &&
        first[wall[:along]].between?(*wall[:span]) && (first[2]-last[2]).abs<=0.1
    end
    return false unless ridges.one?
    receivers=Array(parameters['_abutment_upper_receivers']).select do |part|
      next false unless part.get_attribute(solver::D,'member_role')=='abutment_high_hip'
      course=JSON.parse(part.get_attribute(solver::D,'surface_course_json','null'))
      course.is_a?(Array) && course.length==2 &&
        (same.call(course.first,partner.first) && same.call(course.last,partner.last) ||
         same.call(course.first,partner.last) && same.call(course.last,partner.first))
    end
    receivers.one?
  end

  def build_section_end(solver,root,p,field,network,side,material)
    axis=field[:axis];width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140))
    web=Float(p.fetch('web_depth_mm',90));pitch=Float(p.fetch('pitch_degrees')).degrees
    drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(p)
    lower=Float(p['perimeter_mm'].first[2])-depth/2-2
    girder=field[side][axis]+(side==:min ? 1 : -1)*(width/2+2)
    raise 'Section control extent cannot contain its full boundary girder' unless girder.between?(field[:min][axis]+width/2,field[:max][axis]-width/2)
    outer=side==:min ? :max : :min
    return build_gabled_section_end(solver,root,p,field,network,side,material,girder) if field[:gable_ends].include?(outer)
    end_girder=section_end_girder(solver,p,field,side,girder)
    raw=primary_section_profile(field,axis,girder,p,seating:solver.roof_frame_seating_mm(p))
    narrow_end=(p['_two_receiver_complete_layout'] || shortened_eave_hip_end?(p,field,side)) &&
      raw[:top].map(&:last).max-raw[:bottom].first[2]<=depth+web+4
    if narrow_end
      # A calculation seam is not a timber end: retain the complete hip triangle.
      half=(field[:virtual_max][1-axis]-field[:virtual_min][1-axis])/2.0
      end_girder=field[outer][axis]+(side==:min ? -1 : 1)*half
    end
    spacing=Float(p.fetch('frame_spacing_mm',600))
    edges=section_eave_hip_courses(solver,p,field,network).select{|_control,edge|eave=edge.min_by{|point|point[2]};(eave[axis]-field[outer][axis]).abs<0.1}
    unless edges.length==2 || manual_wall_raised_hip_receiver?(solver,p,field,edges)
      raise 'Section end needs its complete hip pair'
    end
    edges.each_with_index do |(control_edge,edge),index|
      eave,peak=edge.sort_by{|point|point[2]}
      hip=root.entities.add_group;hip.name="Section end hip #{index+1}";hip.layer=root.layer
      top=solver.member(hip,'Hip top chord',[eave,peak].map{|point|[point[0],point[1],point[2]-drop]},width,depth,material,hip.layer)
      fraction=(end_girder-eave[axis])/(peak[axis]-eave[axis])
      body=solver.interpolate(eave,peak,[[fraction,0.0].max,1.0].min)
      base=[[eave[0],eave[1],lower],[body[0],body[1],lower]]
      solver.member(hip,'Hip base',base,width,depth,material,hip.layer)
      high=[body[0],body[1],body[2]-drop]
      if high[2]-lower>depth+web+4
        [base.last,solver.interpolate(*base,0.5)].each_with_index do |first,i|
          first=first.dup;first[2]+=depth/2+2
          part=solver.member(hip,i.zero? ? 'Hip back' : 'Hip diagonal web',[first,high],width,web,material,hip.layer)
          clip_member(part,RoofJunctionInfill.soffit_plane(top)) if part
        end
      end
      hip.set_attribute(solver::D,'role','roof_truss');hip.set_attribute(solver::D,'layout','hip_truss')
      hip.set_attribute(solver::D,'requires_engineering_review',true)
      hip.entities.grep(Sketchup::Group).each{|part|clip_physical_member_ends(solver,part,p)}
      control_eave,control_peak=control_edge.sort_by(&:last)
      perimeter=p['_abutment_physical_parameters'] ? p['_abutment_physical_parameters']['perimeter_mm'] : p['perimeter_mm']
      build_controlled_creepers(solver,root,p,perimeter,control_eave,control_peak,axis,end_girder,drop,lower,material,top)
    end
    receivers=solver.descendant_member_groups(root).map(&:last).select{|part|['Hip top chord','Creeper top chord'].include?(part.name)}+Array(p['_abutment_upper_receivers'])
    hip_receivers=section_hip_receivers(receivers,p);hips=hip_receivers[:own]
    lo,hi=[girder,end_girder].minmax
    stations=p['_abutment_physical_parameters'] ? abutment_station_grid(lo,hi,spacing) : section_primary_stations(solver,lo,hi,spacing)
    stations=(stations+Array(field[:insert_primary_stations])).select{|station|station.between?(lo,hi)}.sort
    mandatory=field[:manual_wall_end] ? abutment_primary_stations(solver,p,field,axis) : []
    stations+=mandatory
    stations.uniq.each do |station|
      profile=physical_profile(primary_section_profile(field,axis,station,p,seating:solver.roof_frame_seating_mm(p)),p)
      next unless profile
      receiver_row=mandatory.include?(station) && !station.between?(lo,hi)
      profile=profile.merge(manual_wall_receiver:true) if receiver_row
      boundary=(station-girder).abs<1.0e-6;hip_end=(station-end_girder).abs<1.0e-6
      family=if boundary || hip_end || receiver_row
        profile[:truncated] ? 'truncated_girder_truss' : 'common_girder_truss'
      else
        profile[:truncated] ? 'truncated_truss' : 'common_truss'
      end
      frame=build_full_profile(solver,root,p,profile,material,family,"Complete section #{family.tr('_',' ')}",receivers:receivers,hips:hips,all_hips:hip_receivers[:all],require_web:!receiver_row)
      next if !frame && narrow_end && !hip_end
      raise 'Section girder or primary row cannot contain its complete chords and webs' unless frame
      frame.set_attribute(solver::D,'boundary_girder',true) if boundary
      frame.set_attribute(solver::D,'hip_end_girder',true) if hip_end
      frame.set_attribute(solver::D,'manual_wall_receiver',true) if receiver_row
    end
    build_manual_wall_creepers(solver,root,p,field,material,drop,lower) if field[:manual_wall_end]
  end

  def build_manual_wall_creepers(solver,root,parameters,field,material,drop,lower)
    axis=field[:axis];cross=1-axis;wall=field.fetch(:manual_wall_end)
    network=parameters.fetch('_abutment_physical_network');physical=parameters.fetch('_abutment_physical_parameters')
    base=physical.fetch('perimeter_mm').first[2];width=Float(parameters.fetch('member_width_mm',45))
    depth=Float(parameters.fetch('truss_chord_depth_mm',140));web=Float(parameters.fetch('web_depth_mm',90))
    raised=Array(parameters['_abutment_upper_receivers']).select do |part|
      next false unless part.get_attribute(solver::D,'member_role')=='abutment_high_hip'
      course=JSON.parse(part.get_attribute(solver::D,'surface_course_json'))
      low=course.min_by(&:last)
      2.times.all? { |i| low[i].between?(field[:min][i]-0.1,field[:max][i]+0.1) }
    end
    raise 'Manual wall needs one finite raised hip receiver' unless raised.one?
    hip=raised.first;course=JSON.parse(hip.get_attribute(solver::D,'surface_course_json'));low,peak=course.sort_by(&:last)
    ridge=network.fetch('ridge').find { |edge| edge.any? { |point| point.zip(low).all? { |a,b| (a-b).abs<=0.1 } } }
    raise 'Manual wall has no finite low ridge' unless ridge
    direction=peak.zip(low).map { |a,b| a-b };fraction=(base-low[2])/direction[2]
    control=low.zip(direction).map { |value,delta| value+fraction*delta }
    raise 'Manual hip grid control is not its actual wall/eave corner' unless
      (control[cross]-wall[:coordinate]).abs<=0.1 && [field[:min][axis],field[:max][axis]].any? { |value| (control[axis]-value).abs<=0.1 }
    build_controlled_creepers(solver,root,parameters,physical['perimeter_mm'],control,peak,axis,low[axis],drop,lower,material,hip)
    caps=solver.descendant_member_groups(root).map(&:last).select do |part|
      next false unless part.name.match?(/Primary top chord/)
      ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      ends.all? { |point| (point[axis]-low[axis]).abs<=0.1 && (point[2]-(low[2]-drop)).abs<=0.1 } &&
        ends.map { |point| point[cross] }.min<=ridge.map { |point| point[cross] }.min+0.1 &&
        ends.map { |point| point[cross] }.max>=ridge.map { |point| point[cross] }.max-0.1
    end
    raise 'Manual low ridge has no complete actual cap receiver' unless caps.one?
    receiver=caps.first;ends=ridge.sort_by { |point| point[cross] };length=ends.last[cross]-ends.first[cross]
    origin=ridge.min_by { |point| (point[cross]-wall[:coordinate]).abs }
    direction=[0,0];direction[cross]=(ridge.find { |point| point!=origin }[cross]-origin[cross])<=>0
    distances=controlled_creeper_stations(solver,parameters,length,origin,direction,axis)
    bottoms=solver.descendant_member_groups(root).map(&:last).select do |part|
      next false unless part.get_attribute(solver::D,'member_role')=='structural_bottom_chord'
      coordinates=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
      coordinates.all? { |point| (point[axis]-low[axis]).abs<=0.1 && (point[2]-lower).abs<=0.1 } &&
        coordinates.map { |point| point[cross] }.min<=ends.first[cross]+0.1 &&
        coordinates.map { |point| point[cross] }.max>=ends.last[cross]-0.1
    end
    raise 'Manual low ridge has no complete bottom receiver' unless bottoms.one?
    bottom_receiver=bottoms.first
    distances.each do |distance|
      coordinate=origin[cross]+direction[cross]*distance
      finish=[0,0,low[2]-drop];finish[axis]=low[axis];finish[cross]=coordinate
      start=finish.dup;start[axis]=control[axis];start[2]=base-drop
      next unless [coordinate-width/2,coordinate,coordinate+width/2].all? do |station|
        physical_row_intervals(physical['perimeter_mm'],cross,station).any? { |a,b| [start[axis],finish[axis]].min>=a-0.1 && [start[axis],finish[axis]].max<=b+0.1 }
      end
      frame=root.entities.add_group;frame.name='Manual low-ridge creeper';frame.layer=root.layer
      top=solver.member(frame,'Creeper top chord',[start,finish],width,depth,material,frame.layer)
      clip_member(top,RoofJunctionInfill.receiving_side_plane(receiver,start))
      bottom_ends=[start,finish].map { |point| [point[0],point[1],lower] }
      bottom=solver.member(frame,'Creeper bottom chord',bottom_ends,width,depth,material,frame.layer)
      bottom.set_attribute(solver::D,'member_role','structural_bottom_chord')
      clip_member(bottom,RoofJunctionInfill.receiving_side_plane(bottom_receiver,start))
      raise 'Manual low-ridge creeper bottom has no finite row bearing' unless
        manual_profile_contact_area(bottom,bottom_receiver)>1.0e-6 && !manual_profile_overlap?(bottom,bottom_receiver)
      bottom.set_attribute(solver::D,'receiving_member_pid',bottom_receiver.persistent_id)
      if finish[2]-lower>depth+web+4
        [bottom_ends.last,solver.interpolate(*bottom_ends,0.5)].each_with_index do |point,index|
          first=point.dup;first[2]+=depth/2+2
          part=solver.member(frame,index.zero? ? 'Creeper end web' : 'Creeper diagonal web',[first,finish],width,web,material,frame.layer)
          clip_member(part,RoofJunctionInfill.soffit_plane(top)) if part
        end
      end
      frame.entities.grep(Sketchup::Group).each { |part| clip_physical_member_ends(solver,part,parameters) }
      raise 'Manual low-ridge creeper has no finite cap bearing' unless manual_profile_contact_area(top,receiver)>1.0e-6
      raise 'Manual low-ridge creeper contains open stock' unless frame.entities.grep(Sketchup::Group).all?(&:manifold?)
      frame.set_attribute(solver::D,'role','roof_truss');frame.set_attribute(solver::D,'layout','creeper_truss')
      frame.set_attribute(solver::D,'requires_engineering_review',true)
      top.set_attribute(solver::D,'receiving_member_pid',receiver.persistent_id)
    end
  end

  def section_primary_stations(solver,lo,hi,spacing)
    return [lo,hi].uniq if hi-lo<=spacing
    solver.station_distances(hi-lo,spacing,0).map{|distance|lo+distance}
  end

  def build_gabled_section_end(solver,root,p,field,network,side,material,girder)
    axis=field[:axis];cross=1-axis;width=Float(p.fetch('member_width_mm',45));spacing=Float(p.fetch('frame_spacing_mm',600))
    outer=side==:min ? :max : :min
    raise 'A section gable must face away from its receiving frame' unless field[:gable_ends]==[outer]
    edges=Array(network['gable']).select{|edge|edge.all?{|point|(point[axis]-field[outer][axis]).abs<0.1}}
    raise 'Section gable needs its real exterior gable edge' unless edges.length==1
    centre=(field[:min][cross]+field[:max][cross])/2.0
    reference=[:min,:max].map do |end_key|
      point=[0.0,0.0,Float(p['perimeter_mm'].first[2])];point[axis]=field[end_key][axis];point[cross]=centre;point
    end
    length=field[:max][axis]-field[:min][axis]
    limits=solver.adjust_truss_stations_for_gable_ends([0.0,length],reference,p,network,spacing,width)
    target=field[:min][axis]+(outer==:max ? limits.max : limits.min)
    inward=outer==:max ? -1 : 1
    raise 'Section gable setback leaves no complete ordinary support row' unless inward*(girder-target)>=-1.0e-6 &&
      target.between?(field[:min][axis]+width/2,field[:max][axis]-width/2)
    lo,hi=[girder,target].minmax
    intervals=[((hi-lo)/spacing).ceil,1].max
    stations=(0..intervals).map{|index|lo+(hi-lo)*index/intervals.to_f}.uniq
    stations.each do |station|
      profile=physical_profile(primary_section_profile(field,axis,station,p,seating:solver.roof_frame_seating_mm(p)),p)
      next unless profile
      boundary=(station-girder).abs<1.0e-6
      frame=build_full_profile(solver,root,p,profile,material,boundary ? 'common_girder_truss' : 'common_truss','Complete gable section primary')
      raise 'Section gable primary row cannot contain complete chords and webs' unless frame
      frame.set_attribute(solver::D,'boundary_girder',true) if boundary
    end
    solver.build_gable_trusses(root,p,network,material)
  end

  def longitudinal_cap_receivers(receivers,axis)
    receivers.select do |part|
      first,last=JSON.parse(part.get_attribute('solid_building_group_build','member_coordinates_json'))
      (last[axis]-first[axis]).abs>1.0e-6
    end
  end

  def full_valley_profile(solver,p,field,parent,axis,station,left,right,root: nil)
    across=1-axis;width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140))
    pitch=Float(p.fetch('pitch_degrees')).degrees;tangent=Math.tan(pitch)
    base=Float(p['perimeter_mm'].first[2]);seating=solver.roof_frame_seating_mm(p)
    return nil unless station.between?(*receiving_bounds(parent,axis)) && station.between?(field[:virtual_min][axis],field[:virtual_max][axis])
    xy=->(u){point=[0,0];point[axis]=station;point[across]=u;point}
    heights=[left,(left+right)/2,right].map{|u|height(parent,*xy.call(u))}
    return nil if heights.any?(&:nil?)
    raise 'Complete valley needs one real horizontal receiving course' if heights.max-heights.min>0.1
    bearing=base+heights.max*tangent-seating
    slope=height_slope(parent,xy.call((left+right)/2),axis)*tangent
    lower=valley_lower_profile(axis,station,left,right,bearing,slope,width,depth)
    bottom=lower[:bottom].first[2]
    drop=depth/(2*Math.cos(pitch))+seating
    toe=(bottom+depth/2+2-base+drop+depth/(2*Math.cos(pitch)))/tangent
    a=[left,field[:virtual_min][across]+toe].max
    b=[right,field[:virtual_max][across]-toe].min
    if b-a<=Float(p.fetch('frame_spacing_mm',600))/2
      solver.record_fit_skip(root,"Section #{field[:id]+1} station #{station}",'complete_valley_span',b-a,Float(p.fetch('frame_spacing_mm',600))/2) if root
      return nil
    end
    profile=primary_section_profile(field,axis,station,p,seating:seating)
    cap=profile[:cap_run]
    breaks=profile_breaks([a,field[:virtual_min][across]+cap,field[:virtual_max][across]-cap,b].select{|u|u.between?(a,b)})
    breaks=bounded_profile_breaks(field,axis,station,breaks) if field[:height_controls]
    profile[:top]=breaks.map{|u|[*xy.call(u),base+height(field,*xy.call(u))*tangent-drop]}
    profile[:top]=simplify_profile_top(profile[:top],across) if field[:height_controls]
    profile[:bottom]=[a,b].map{|u|[*xy.call(u),bottom]}
    profile[:truncated]=profile[:top].each_cons(2).any?{|first,last|last[across]-first[across]>1.0e-6 && (first[2]-last[2]).abs<1.0e-6}
    profile[:board]=lower[:board]
    profile[:planes]=roof_planes(field,base-seating-2,tangent)
    profile[:bearing]=bearing;profile[:slope]=slope
    p['_regional_profile_unclipped'] ? profile : physical_profile(profile,p)
  end

  def overbuild_course(field,parent,axis,side,minimum)
    bounds=2.times.map{|i|[[field[:virtual_min][i],receiving_bounds(parent,i).first].max,[field[:virtual_max][i],receiving_bounds(parent,i).last].min]}
    attachment=field[side][axis]
    side==:min ? bounds[axis][1]=[bounds[axis][1],attachment].min : bounds[axis][0]=[bounds[axis][0],attachment].max
    return nil unless bounds.all?{|lo,hi|hi-lo>1.0e-6}
    x,y=bounds
    rectangle=[[x[0],y[0]],[x[1],y[0]],[x[1],y[1]],[x[0],y[1]]]
    upper=roof_planes(field,0.0,1.0).map{|plane|[plane[0],plane[1],plane[3]]}
    lower=roof_planes(parent,0.0,1.0).map{|plane|[plane[0],plane[1],plane[3]]}
    intervals=lower.filter_map do |active|
      polygon=rectangle
      constraints=lower.map{|plane|plane.zip(active).map{|a,b|a-b}}+
        upper.map{|plane|line=plane.zip(active).map{|a,b|a-b};line[2]-=minimum;line}
      constraints.each do |line|
        output=[]
        polygon.each_with_index do |a,index|
          b=polygon[(index+1)%polygon.length]
          sa=line[0]*a[0]+line[1]*a[1]+line[2];sb=line[0]*b[0]+line[1]*b[1]+line[2]
          output<<a if sa>=0
          if sa*sb<0
            fraction=sa/(sa-sb)
            output<<a.zip(b).map{|u,v|u+(v-u)*fraction}
          end
        end
        polygon=output.uniq
        break if polygon.empty?
      end
      next if polygon.length<3
      origin=polygon.first
      area=polygon.each_with_index.sum{|a,i|b=polygon[(i+1)%polygon.length];(a[0]-origin[0])*(b[1]-origin[1])-(a[1]-origin[1])*(b[0]-origin[0])}.abs/2.0
      next if area<=1.0e-6
      polygon.map{|point|point[axis]}.minmax
    end
    connected=[]
    intervals.sort.each do |lo,hi|
      if !connected.empty? && lo<=connected.last[1]+1.0e-6
        connected.last[1]=[connected.last[1],hi].max
      else
        connected<<[lo,hi]
      end
    end
    connected.find{|lo,hi|attachment.between?(lo-1.0e-6,hi+1.0e-6)}
  end

  def manual_receiver_cap_planes(profile,width,depth,all_hips)
    axis=profile[:axis];cross=1-axis
    flat=profile[:top].each_cons(2).find{|a,b|(a[2]-b[2]).abs<=1.0e-6}
    return unless flat
    bounds=Array.new(3);bounds[axis]=[flat.first[axis]-width/2,flat.first[axis]+width/2]
    bounds[cross]=flat.map{|point|point[cross]}.minmax;bounds[2]=[flat.first[2]-depth/2,flat.first[2]+depth/2]
    planes=bounds.each_with_index.flat_map do |(lo,hi),i|
      first=[0.0,0.0,0.0,lo];first[i]=-1.0
      last=[0.0,0.0,0.0,-hi];last[i]=1.0
      [first,last]
    end
    contains=->(point){planes.all?{|plane|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]<=1.0e-6}}
    all_hips.each do |hip|
      inside=flat.map{|point|member_contains_point?(hip,point,strict:true)}
      next unless inside.count(true)==1
      incoming=flat[inside[0] ? 0 : 1];outside=flat[inside[0] ? 1 : 0]
      next if member_contains_point?(hip,outside)
      unless contains.call(incoming)
        direction=incoming.zip(outside).map{|a,b|a-b};length=Math.sqrt(direction.sum{|v|v*v})
        next if length<=1.0e-6
        heel=planes.combination(3).any? do |a,b,c|
          line=Geom.intersect_plane_plane(a,b);point=line && Geom.intersect_line_plane(line,c)
          next false unless point
          xyz=point.to_a
          projection=xyz.zip(incoming,direction).sum{|v,origin,d|(v-origin)*d}/length
          contains.call(xyz) && projection.abs<=1.0e-6 && member_contains_point?(hip,xyz,strict:true)
        end
        next unless heel
      end
      planes<<RoofJunctionInfill.receiving_side_plane(hip,outside).map{|value|-value}
    end
    Array(profile[:wall_terminals]).each do |terminal|
      inward=terminal[:side]==:min ? 1 : -1
      plane=[0.0,0.0,0.0,inward*terminal[:coordinate]];plane[cross]=-inward
      planes<<plane
    end
    planes
  end

  def manual_receiver_post_bounds(profile,p,all_hips)
    local=manual_wall_profile_layout(profile)
    return unless local && local[:receiver]
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));web=Float(p.fetch('web_depth_mm',90))
    cap=profile[:top].map(&:last).max
    return unless cap-profile[:bottom].first[2]>depth+2
    planes=manual_receiver_cap_planes(profile,width,depth,all_hips)
    return unless planes
    axis=profile[:axis];bay=terminal_web_bay(profile,web).map{|point|point[1-axis]}.minmax
    vertical_cripple_center_bounds(planes,axis,profile[:bottom].first[axis],cap-depth/2,width,web,
      center_bounds:[bay.first+web/2,bay.last-web/2])
  rescue RuntimeError=>error
    expected=['Manual receiver must have one finite cap at its actual wall','Terminal posts leave no complete ordinary web bay']
    raise unless expected.include?(error.message)
    nil
  end

  def valley_profile_fits?(profile,p,receivers,hips,all_hips: nil)
    return false unless profile
    if all_hips && profile[:manual_wall_receiver]
      raise 'Connected wall receiver has unsupported own hip constraints' unless hips.empty?
      return !!manual_receiver_post_bounds(profile,p,all_hips)
    end
    axis=profile[:axis];across=1-axis;station=profile[:bottom].first[axis]
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));web=Float(p.fetch('web_depth_mm',90))
    cap=profile[:top].map(&:last).max
    cap=valley_cap_z(longitudinal_cap_receivers(finite_abutment_receivers(profile,p,receivers),axis),axis,station,width,depth,cap) if profile[:truncated]
    half=profile[:truncated] ? depth/2 : depth/(2*Math.cos(Float(p['pitch_degrees']).degrees))
    return false if cap-profile[:bottom].first[2]<=half+depth/2+2
    return true unless profile[:truncated]
    flat=profile[:top].each_cons(2).find{|a,b|(a[2]-b[2]).abs<1.0e-6 && b[across]-a[across]>1.0e-6}
    return false unless flat
    lo=flat.first[across]+web/2;hi=flat.last[across]-web/2
    middle=flat.transpose.map{|values|values.sum/2.0};middle[2]=cap
    hips.each do |hip|
      plane=RoofJunctionInfill.receiving_side_plane(hip,middle)
      offset=plane[axis]*station+plane[2]*(cap-depth/2)+plane[3]-plane[axis].abs*width/2-plane[across].abs*web/2
      if plane[across].abs<1.0e-9
        return false if offset< -1.0e-6
      elsif plane[across]>0
        lo=[lo,-offset/plane[across]].max
      else
        hi=[hi,-offset/plane[across]].min
      end
    end
    hi>=lo-1.0e-6
  end

  def complete_valley_stations(solver,p,field,parent,axis,side,course,receivers: [],hips: [])
    spacing=Float(p.fetch('frame_spacing_mm',600));minimum=2/Math.tan(Float(p['pitch_degrees']).degrees)
    profiles=->(station){valley_ranges(field,parent,[field,parent],axis,station,minimum).filter_map{|left,right|full_valley_profile(solver,p,field,parent,axis,station,left+1,right-1)}}
    fits=->(station){rows=profiles.call(station);!rows.empty? && rows.all?{|profile|valley_profile_fits?(profile,p,receivers,hips)}}
    lo,hi=course
    stations=if p['_abutment_physical_parameters']
      abutment_station_grid(lo+spacing/2,hi-spacing/2,spacing)
    else
      solver.station_distances(hi-lo,spacing,spacing/2).map{|distance|lo+distance}
    end
    stations.reverse! if side==:min
    return stations if stations.all?{|station|fits.call(station)}
    across=1-axis;half=(field[:virtual_max][across]-field[:virtual_min][across])/2
    a=[lo,field[:virtual_min][axis]+half].max;b=[hi,field[:virtual_max][axis]-half].min
    return stations if b<=a
    centre=[a,(a+b)/2,b].find{|station|fits.call(station)}
    return stations unless centre
    left=a;right=centre
    40.times{middle=(left+right)/2;fits.call(middle) ? right=middle : left=middle} unless fits.call(a)
    a= fits.call(a) ? a : right
    left=centre;right=b
    40.times{middle=(left+right)/2;fits.call(middle) ? left=middle : right=middle} unless fits.call(b)
    b= fits.call(b) ? b : left
    closing=p['_abutment_physical_parameters'] ? (side==:min ? a : b) : (a+b)/2
    attachment=field[side][axis]
    first=attachment+(side==:max ? spacing/2 : -spacing/2)
    # Re-set out the same connected course to a feasible full-family finish.
    count=[((closing-first).abs/spacing).ceil,1].max
    adjusted=(0..count).map{|index|first+(closing-first)*index/count.to_f}
    adjusted.all?{|station|fits.call(station)} ? adjusted : stations
  end

  def apex_valley_terminal_stations(stations,field,axis,side,p,course)
    cross=1-axis;half=(field[:virtual_max][cross]-field[:virtual_min][cross])/2.0
    inset=Float(p.fetch('member_width_mm',45))/2+2
    target=side==:min ? field[:virtual_min][axis]+half+inset : field[:virtual_max][axis]-half-inset
    raise 'Terminal apex is outside its receiving course' unless target.between?(*course)
    result=stations.dup;result[-1]=target
    sign=side==:min ? -1 : 1
    spacing=Float(p.fetch('frame_spacing_mm',600))
    raise 'Terminal apex cannot retain the existing adjacent rows' unless result.length>=2 && (result[-1]-result[-2])*sign>0 && (result[-1]-result[-2]).abs<=spacing+1.0e-6
    result
  end

  def fit_attachment_toes(solver,fields,blocks,topology)
    fields.each do |child|
      parent_id=topology[:parents][child[:id]];next if parent_id.nil?
      parent=fields.find{|field|field[:id]==parent_id}
      axis=child[:axis];side=topology[:sides].fetch(child[:id]);boundary=child[side][axis]
      next unless [parent[:virtual_min][axis],parent[:virtual_max][axis]].any?{|value|(value-boundary).abs<=0.1}
      girders=blocks.fetch(child[:id]).entities.grep(Sketchup::Group).select{|frame|frame.get_attribute(solver::D,'boundary_girder')}
      receivers=girders.flat_map{|frame|solver.descendant_member_groups(frame).map(&:last)}
      solver.descendant_member_groups(blocks.fetch(parent_id)).map(&:last).each do |part|
        coordinates=part.get_attribute(solver::D,'member_coordinates_json');next unless coordinates
        ends=JSON.parse(coordinates)
        next if (ends.last[axis]-ends.first[axis]).abs<=1.0e-6
        next unless ends.any?{|point|(point[axis]-boundary).abs<=0.1}
        next unless receivers.any?{|receiver|board_terminal_receiver(part,receiver,solver::D)}
        # Only a proven terminal toe at this real girder handoff is plumb fitted.
        sign=side==:min ? -1.0 : 1.0
        plane=[0.0,0.0,0.0,-sign*boundary];plane[axis]=sign
        clip_member(part,plane)
      end
    end
  end

  def regional_layered_topology(fields)
    roots=fields.select{|field|field[:regional_root]}.map{|field|field[:id]}
    return nil if roots.empty?
    parents={};depths={};sides={}
    fields.each do |field|
      rows=Array(field[:regional_parent_regions])+Array(field[:overbuild_regions])
      return nil unless rows.all?{|row|fields.any?{|other|other[:id]==row[:parent_id]}}
      parents[field[:id]]=roots.include?(field[:id]) ? nil : rows.first&.fetch(:parent_id)
      depths[field[:id]]=roots.include?(field[:id]) ? 0 : 1
    end
    {parents:parents,depths:depths,sides:sides,regional:true}
  end

  def regional_primary_stations(stations,field,parameters,axis,spacing)
    width=Float(parameters.fetch('member_width_mm',45));clearance=width/2+2
    polygon=parameters.fetch('_abutment_physical_parameters').fetch('perimeter_mm')
    corners=(polygon.map{|point|point[axis]}+field.fetch(:body_regions).flat_map{|rect|[rect[:min][axis],rect[:max][axis]]}).uniq
    snap=lambda do |station|
      nearest=corners.min_by{|value|(value-station).abs}
      if (nearest-station).abs<clearance-0.1
        [nearest-clearance,nearest+clearance].min_by{|value|(value-station).abs}
      else
        station
      end
    end
    entries=field.fetch(:body_regions).flat_map do |rect|
      values=[]
      values<<rect[:min][axis]+clearance if (rect[:min][axis]-field.fetch(:virtual_min,rect[:min])[axis]).abs>0.1
      values<<rect[:max][axis]-clearance if (rect[:max][axis]-field.fetch(:virtual_max,rect[:max])[axis]).abs>0.1
      values
    end
    terminals=Array(field[:hip_wall_terminals]).select{|terminal|terminal[:axis]==axis}.map{|terminal|terminal.fetch(:station)}
    result=(stations+entries+terminals).map(&snap).sort.uniq{|station|station.round(3)}
    10.times do
      break if result.each_cons(2).all?{|a,b|b-a<=spacing+1.0e-6}
      result=result.each_cons(2).flat_map{|a,b|abutment_station_grid(a,b,spacing)}.map(&snap).sort.uniq{|station|station.round(3)}
    end
    raise 'Regional full-stock wall setout cannot retain selected spacing' unless result.each_cons(2).all?{|a,b|b-a<=spacing+1.0e-6}
    result
  end
  def regional_closed_return_setout_breaks(fields,network,axis,width)
    cross=1-axis
    corners=network.values.flatten(1).flat_map{|edge|edge.map{|point|point[axis]}}
    corners+=fields.flat_map do |source|
      half=(source[:virtual_max][cross]-source[:virtual_min][cross])/2.0
      [source[:virtual_min][axis]+half,source[:virtual_max][axis]-half]+
        Array(source[:body_regions]).flat_map{|body|[body[:min][axis],body[:max][axis]]}
    end
    corners.flat_map{|station|[station-width/2-2,station,station+width/2+2]}.uniq
  end

  def regional_closed_return_fitted_stations(lo,hi,spacing,width,breaks: [],&fits)
    prepared=breaks.dup
    8.times do
      last_probe=nil
      checked=lambda do |station|
        result=fits.call(station);last_probe=[station,result];result
      end
      begin
        stations=regional_fitted_stations(lo,hi,spacing,breaks:prepared,&checked).sort
      rescue StandardError=>error
        raise unless error.message=='Regional upper setout lost a required finite support row' && last_probe && !last_probe.last
        rejected=last_probe.first
        raise if prepared.any?{|station|(station-rejected).abs<=1.0e-6}
        prepared<<rejected
        next
      end
      raise 'Closed-return prepared setout lost a stock-feasible row' unless stations.all?(&fits)
      raise 'Closed-return prepared setout exceeded selected spacing' unless stations.each_cons(2).all?{|a,b|b-a<=spacing+1.0e-6}
      raise 'Closed-return prepared setout overlaps full-width rows' unless stations.each_cons(2).all?{|a,b|b-a>=width-0.001}
      return stations
    end
    raise 'Closed-return stock setout preparation did not converge'
  end

  def regional_fitted_stations(lo,hi,spacing,breaks: [],&fits)
    return [] if hi<=lo
    probes=(abutment_station_grid(lo,hi,spacing/4)+breaks.select{|station|station.between?(lo,hi)}).sort.uniq
    accepted=probes.each_index.select{|i|fits.call(probes[i])}
    return [] if accepted.empty?
    groups=accepted.chunk_while{|a,b|b==a+1}.to_a
    groups.flat_map do |indices|
      a=probes[indices.first];b=probes[indices.last]
      if indices.first>0
        left=probes[indices.first-1];right=a
        35.times{mid=(left+right)/2;fits.call(mid) ? right=mid : left=mid};a=right+0.001
      end
      if indices.last<probes.length-1
        left=b;right=probes[indices.last+1]
        35.times{mid=(left+right)/2;fits.call(mid) ? left=mid : right=mid};b=left-0.001
      end
      stations=abutment_station_grid(a,b,spacing)
      raise 'Regional upper setout lost a required finite support row' unless stations.all?{|station|fits.call(station)}
      raise 'Regional upper setout exceeded selected spacing' unless stations.each_cons(2).all?{|x,y|y-x<=spacing+1.0e-6}
      stations
    end
  end

  def record_regional_board_supports(solver,root,blocks,upper_receivers: [])
    frames=root.entities.grep(Sketchup::Group).select{|group|group.get_attribute(solver::D,'supporting_section') && group.get_attribute(solver::D,'layout')=='valley_overbuild_truss'}
    frames.each do |frame|
      parent=frame.get_attribute(solver::D,'supporting_section')
      raw=frame.get_attribute(solver::D,'receiver_section_ids_json')
      if raw
        receiver_ids=JSON.parse(raw)
        raise 'Saved upper receiver union is invalid' unless receiver_ids.is_a?(Array)&&!receiver_ids.empty?&&receiver_ids.uniq==receiver_ids&&receiver_ids.include?(parent)&&receiver_ids.all?{|id|id.is_a?(Integer)&&blocks.key?(id)}
        parents=receiver_ids.map{|id|blocks.fetch(id)}
      else
        parents=[blocks.fetch(parent)]+frames.select{|candidate|candidate!=frame && candidate.get_attribute(solver::D,'section_id')==parent}
      end
      receivers=parents.flat_map{|group|solver.descendant_member_groups(group).map(&:last)}.select{|part|part.name.match?(/top chord/i)}
      receivers+=if raw
        upper_receivers.select{|part|receiver_ids.include?(part.get_attribute(solver::D,'supporting_section'))}
      else
        upper_receivers.select{|part|part.get_attribute(solver::D,'supporting_section')==parent}
      end
      solver.descendant_member_groups(frame).map(&:last).select{|part|part.name=='Inclined valley side board'}.each do |board|
        contacts=receivers.filter_map do |receiver|
          planes=member_planes(receiver)
          patches=board.entities.grep(Sketchup::Face).filter_map do |face|
            normal=face.normal.to_a;next unless normal[2]< -1.0e-6
            polygon=face.outer_loop.vertices.map{|vertex|point=vertex.position.to_a.map(&:to_mm);point[2]-=2;point}
            planes.each{|plane|polygon=insert_polygon_clip(polygon,plane.map{|value|-value})}
            next if polygon.length<3
            top=planes.find{|plane|plane[2]>1.0e-6 && polygon.all?{|point|(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=0.1}}
            next unless top
            origin=polygon.first
            area=polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(origin).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(origin).map{|x,y|x-y})).length.to_f/2}
            area if area>1.0e-6
          end
          {receiver_pid:receiver.persistent_id,gap_mm:2.0,area_mm2:patches.sum} unless patches.empty?
        end
        board.set_attribute(solver::D,'regional_support_contacts_json',contacts.to_json)
        board.set_attribute(solver::D,'regional_support_status',contacts.empty? ? 'unverified_parent_bearing' : 'finite_parent_bearing_found_end_connections_unverified')
      end
    end
  end

  def wall_hip_web_inset(direction,inward,width,depth)
    normal_projection=direction.zip(inward).sum{|a,b|a*b}
    raise 'Primary wall hip does not enter its physical roof' unless normal_projection>1.0e-6
    across=[-direction[1],direction[0]]
    half_extent=(depth*normal_projection.abs+width*across.zip(inward).sum{|a,b|a*b}.abs)/2.0
    (half_extent+2)/normal_projection
  end

  def finite_course_contains?(course,edge)
    a,b=course;vector=b.zip(a).map{|x,y|x-y};squared=vector.sum{|value|value*value}
    return false if squared<=1.0e-12
    edge.all? do |point|
      fraction=point.zip(a,vector).sum{|x,y,v|(x-y)*v}/squared.to_f
      projected=a.zip(vector).map{|x,v|x+fraction*v}
      fraction.between?(-1.0e-8,1+1.0e-8) && projected.zip(point).all?{|x,y|(x-y).abs<=0.1}
    end
  end

  def build_regional_layered_sections(solver,root,parameters,network,material,plan,topology)
    fields=plan.fetch(:fields);blocks={};tops={};hips={};count=0
    measured=plan[:measured_upper_handoff]==true
    RoofUpperDomains.validate_capability!(plan,parameters.fetch('_abutment_physical_parameters',parameters)) if measured
    local=parameters.merge('_regional_wall_run'=>true,'_regional_primary_restoration'=>!!plan[:regional_primary_restoration],'_abutment_physical_network'=>network,'_abutment_section_fields'=>fields,
      '_abutment_upper_receivers'=>[],'_abutment_bearing_courses'=>[])
    local=local.merge('_measured_section_handoff'=>true) if measured
    width=Float(parameters.fetch('member_width_mm',45));depth=Float(parameters.fetch('truss_chord_depth_mm',140))
    pitch=Float(parameters.fetch('pitch_degrees')).degrees;drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(parameters)
    owned=fields.flat_map{|field|Array(field[:hip_courses]).map(&:last)}
    explicit=fields.flat_map{|field|Array(field[:upper_hip_courses])}
    courses=(Array(network['hip'])+explicit).uniq
    length=->(edge){edge.first.zip(edge.last).sum{|a,b|(a-b)**2}}
    courses=courses.reject{|edge|owned.any?{|course|finite_course_contains?(course,edge)} || courses.any?{|course|length.call(course)>length.call(edge)+0.01 && finite_course_contains?(course,edge)}}
    upper=courses.map do |edge|
      owners=fields.select do |field|
        [0,0.25,0.5,0.75,1].all? do |fraction|
          point=solver.interpolate(*edge,fraction);run=height(field,*point.first(2))
          run && (parameters['perimeter_mm'].first[2]+run*Math.tan(pitch)-point[2]).abs<=0.1
        end
      end
      owner=owners.min_by{|field|[field[:regional_role].to_s=='regional_main' ? 0 : 1,field[:id]]}
      raise 'Actual regional upper hip has no finite roof owner' unless owner
      holder=root.entities.add_group;holder.name='Regional actual upper hip';holder.layer=root.layer
      part=solver.member(holder,'Hip top chord',edge.map{|x,y,z|[x,y,z-drop]},width,depth,material,holder.layer)
      raise 'Actual regional upper hip could not retain full stock' unless part
      part.set_attribute(solver::D,'member_role','abutment_high_hip');part.set_attribute(solver::D,'supporting_section',owner[:id])
      part.set_attribute(solver::D,'cap_supporting_section',plan.fetch(:complete_primary_section)) if plan[:regional_primary_restoration] && explicit.include?(edge)
      part.set_attribute(solver::D,'surface_course_json',edge.to_json);part.set_attribute(solver::D,'end_support_status','requires_connection_review')
      clip_physical_member_ends(solver,part,local);part
    end
    roof_courses=if plan[:peak_primary_sections] || plan[:regional_primary_restoration]
      build_abutment_upper_courses(solver,root,local,network,material,include_high:false,include_main:!plan[:peak_primary_sections])
    else
      []
    end
    roof_courses.each{|part|part.set_attribute(solver::D,'supporting_section',plan.fetch(:complete_primary_section)) if part.get_attribute(solver::D,'member_role')=='main_upper_course'}
    local=local.merge('_abutment_upper_receivers'=>upper+roof_courses)
    fields.sort_by{|field|[field[:regional_root] ? 0 : 1,field[:id]]}.each do |field|
      block=root.entities.add_group;block.name="Regional complete section #{field[:id]+1}";block.layer=root.layer
      block.set_attribute(solver::D,'section_id',field[:id]);block.set_attribute(solver::D,'regional_role',field[:regional_role].to_s)
      blocks[field[:id]]=block
      unless Array(field[:body_regions]).empty?
        p,net=rectangle_context(local,field)
        field[:construction_axis] ||= field[:axis]
        build_complete_primary(solver,block,p,field,net,material)
        finish_primary_cap_webs(solver,block,p,material)
        unless Array(field[:upper_creeper_courses]).empty?
          stations=field[:fitted_primary_stations] || raise('Reused source infill lost its fitted primary stations')
          reuse_regional_upper_creepers(solver,block,p,field,stations.map{|station|[station,nil]},drop,
            Float(p['perimeter_mm'].first[2])-depth/2-2,material)
        end
      end
      parts=solver.descendant_member_groups(block).map(&:last)
      tops[field[:id]]=parts.select{|part|['Hip top chord','Creeper top chord'].include?(part.name)}+upper.select{|part|part.get_attribute(solver::D,'supporting_section')==field[:id]}
      hips[field[:id]]=parts.select{|part|part.name=='Hip top chord'}
      count+=block.entities.grep(Sketchup::Group).length
    end
    fields.each do |child|
      Array(child[:regional_parent_regions]).each do |relation|
        parent=fields.find{|candidate|candidate[:id]==relation[:parent_id]};axis=relation.fetch(:axis,child[:axis])
        Array(child[:body_regions]).each do |body|
          side=relation[:side]==:min ? :max : :min
          parent_side=side==:min ? :max : :min
          next unless (body[side][axis]-parent["virtual_#{parent_side}".to_sym][axis]).abs<=0.1
          cross=1-axis;rect=relation[:rect]
          next unless [body[:max][cross],rect[:max][cross]].min>[body[:min][cross],rect[:min][cross]].max+0.1
          copy=child.merge(axis:axis,min:body[:min],max:body[:max])
          fit_attachment_toes(solver,[copy,parent],blocks,{parents:{child[:id]=>parent[:id],parent[:id]=>nil},sides:{child[:id]=>side}})
        end
      end
    end
    fit_abutment_high_hip_ends(solver,root,local)
    all_hips=(hips.values.flatten+upper).uniq
    if measured
      selection=RoofUpperSetout.solve(plan:plan,parameters:local,network:network,primary_root:root,outer_operation_owned:true,support_certifier:RoofUpperSupport.method(:certify))
      raise 'Measured upper handoff lacks complete actual-stock support certification' unless selection[:complete_layout_certified]
      plan=selection.fetch(:plan);fields=plan.fetch(:fields)
      local=local.merge('_abutment_section_fields'=>fields)
    end
    fields.each do |field|
      next if field[:tail_infill]
      regions=measured ? field.fetch(:upper_course_relations) : Array(field[:regional_parent_regions])+Array(field[:overbuild_regions])
      regions.each do |region|
        parent=fields.find{|candidate|candidate[:id]==region[:parent_id]}
        raise 'Regional upper course has no actual parent section' unless parent
        rect=region.fetch(:rect);axis=region[:course_axis] || field[:axis];cross=1-axis
        width=Float(parameters.fetch('member_width_mm',45));spacing=Float(parameters.fetch('frame_spacing_mm',600))
        minimum=2/Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
        p=local.merge('_regional_profile_unclipped'=>true)
        profiles=lambda do |station|
          parent_run=[station-parent[:virtual_min][axis],parent[:virtual_max][axis]-station,(parent[:virtual_max][cross]-parent[:virtual_min][cross])/2.0].min
          finite=[ [rect[:min][cross],parent[:virtual_min][cross]+parent_run].max,
            [rect[:max][cross],parent[:virtual_max][cross]-parent_run].min ]
          next [] if finite.last-finite.first<=0.1
          competitors=(field[:regional_closed_return_ownership] || measured) ? fields : [field,parent]
          valley_ranges(field,parent,competitors,axis,station,minimum,bounds:finite,global_ownership:measured).flat_map do |left,right|
            next [] if right-left<=0.1
            inset=measured ? 0.0 : 1.0
            profile=full_valley_profile(solver,p,field,parent,axis,station,left+inset,right-inset)
            profile=RoofFiniteTerminalHandoff.decorate(profile,p,field,axis,station,left+inset,right-inset,seating:solver.roof_frame_seating_mm(p),relation:region) if profile && measured
            rows=profile ? regional_profile_rows(profile,p,[rect],reject_corner:true) : []
            measured ? rows.map{|row|RoofFiniteTerminalHandoff.prepare(row,p,all_hips)} : rows
          end
        end
        connected_corner=field.dig(:measured_source,:source)==:corner_source_reflection
        fits=lambda do |station|
          rows=profiles.call(station)
          !rows.empty? && rows.all?{|profile|valley_profile_fits?(profile,p,tops.fetch(field[:id]),hips.fetch(field[:id]),all_hips:connected_corner ? all_hips : nil)}
        end
        lo=rect[:min][axis]+width/2+2;hi=rect[:max][axis]-width/2-2
        breaks=[]
        if plan[:peak_primary_sections]
          half=(field[:virtual_max][cross]-field[:virtual_min][cross])/2.0
          corners=local.fetch('_abutment_physical_parameters').fetch('perimeter_mm').map{|point|point[axis]}
          corners+=[field[:virtual_min][axis]+half,field[:virtual_max][axis]-half]
          breaks=corners.flat_map{|station|[station-width/2-2,station,station+width/2+2]}
        elsif (field[:regional_closed_return_ownership] || measured)
          breaks=regional_closed_return_setout_breaks(fields,network,axis,width)
        end
        stations=if measured
          selected=region.fetch(:selected_upper_stations)
          raise 'Measured upper setout must be finite sorted unique stations' unless selected.is_a?(Array)&&selected.all?{|v|v.is_a?(Numeric)&&v.finite?}&&selected==selected.sort&&selected.uniq==selected
          raise 'Measured upper setout lost full stock bounds or spacing' unless selected.all?{|v|v>=lo-1e-6&&v<=hi+1e-6}&&selected.each_cons(2).all?{|a,b|b-a<=spacing+1e-6&&b-a>=width+2-1e-6}
          raise 'Measured selected upper profile no longer fits unchanged stock rules' unless selected.all?{|station|fits.call(station)}
          selected
        elsif field[:regional_closed_return_ownership]
          regional_closed_return_fitted_stations(lo,hi,spacing,width,breaks:breaks,&fits)
        else
          regional_fitted_stations(lo,hi,spacing,breaks:breaks,&fits)
        end
        if connected_corner && stations.each_cons(2).any?{|a,b|b-a<width-0.001}
          courses=upper.select{|part|part.get_attribute(solver::D,'supporting_section')==field[:id]}
          raise 'Connected corner has no unique actual hip course' unless courses.one?
          course=JSON.parse(courses.first.get_attribute(solver::D,'surface_course_json'))
          span=course.map{|point|point[axis]}.minmax.then{|a,b|b-a}
          raise 'Connected corner cannot retain selected course spacing' if span>spacing
          middle=(stations.first+stations.last)/2.0
          raise 'Connected corner has no complete single stock course' unless fits.call(middle)
          stations=[middle]
        end
        if stations.empty?
          solver.record_fit_skip(root,"Regional section #{field[:id]+1} parent #{parent[:id]+1}",'regional_full_profile',hi-lo,spacing)
          next
        end
        stations.each do |station|
          construction_profiles=profiles.call(station)
          raise 'Measured upper station lost its witnessed complete profile' if measured&&construction_profiles.empty?
          construction_profiles.each do |profile|
            frame=build_full_profile(solver,root,p,profile,material,'valley_overbuild_truss',"Regional upper course #{field[:id]+1}",
              receivers:tops.fetch(field[:id]),hips:hips.fetch(field[:id]),all_hips:all_hips,require_web:false)
            raise 'Measured upper builder rejected its witnessed complete family' if measured&&!frame
            next unless frame
            frame.set_attribute(solver::D,'section_id',field[:id]);frame.set_attribute(solver::D,'supporting_section',parent[:id])
            if measured
              frame.set_attribute(solver::D,'receiver_section_ids_json',region.fetch(:receiver_section_ids).to_json)
              frame.set_attribute(solver::D,'receiver_plane_json',region.fetch(:receiver_plane).to_json)
            end
            frame.set_attribute(solver::D,'regional_parent_rect_json',rect.to_json);count+=1
          end
        end
      end
    end
    tail_infill=build_connected_tail_infills(solver,root,local,material,fields,blocks,tops,all_hips)
    count+=tail_infill[:count]
    count+=build_closed_return_wall_upper_courses(solver,root,local,network,material,fields).length
    record_regional_board_supports(solver,root,blocks,upper_receivers:roof_courses)
    validate_connected_tail_infill_boards(solver,tail_infill[:frames])
    root.set_attribute(solver::D,'truss_block_plan_json',plan.merge(support_section_parents:topology[:parents],complete_profile_layout:true).to_json)
    root.set_attribute(solver::D,'regional_connections_status','requires_native_joint_review')
    count
  end

  def build_between_receiver_body(solver,root,p,field,material)
    axis=field[:axis];width=Float(p.fetch('member_width_mm',45));spacing=Float(p.fetch('frame_spacing_mm',600))
    lo=field[:min][axis]+width/2+2;hi=field[:max][axis]-width/2-2
    raise 'Connecting section has no full-width body' unless hi>=lo
    stations=section_primary_stations(solver,lo,hi,spacing)
    stations.each_with_index do |station,index|
      profile=physical_profile(primary_section_profile(field,axis,station,p,seating:solver.roof_frame_seating_mm(p)),p)
      raise 'Connecting body must retain its full apex' unless profile && !profile[:truncated]
      family=(index.zero? || index==stations.length-1) ? 'common_girder_truss' : 'common_truss'
      frame=build_full_profile(solver,root,p,profile,material,family,'Complete connecting section truss')
      raise 'Connecting body cannot fit its complete chord and web family' unless frame
      frame.set_attribute(solver::D,'boundary_girder',true) if family=='common_girder_truss'
    end
  end

  def build_layered_sections(solver,legacy,root,parameters,network,material,plan,topology)
    return build_regional_layered_sections(solver,root,parameters,network,material,plan,topology) if plan[:regional_wall_run] || plan[:regional_primary_restoration] || plan[:peak_primary_sections]
    fields=plan[:fields];blocks={};tops={};hips={};count=0
    parameters=parameters.merge('_two_receiver_complete_layout'=>true) if topology[:attachments]
    if parameters['_abutment_physical_parameters']
      parameters=parameters.merge('_abutment_physical_network'=>network,'_abutment_bearing_courses'=>[],'_abutment_section_fields'=>fields)
      parameters=parameters.merge('_abutment_upper_receivers'=>build_abutment_upper_courses(solver,root,parameters,network,material))
    end
    ordered=fields.sort_by{|field|[topology[:depths].fetch(field[:id]),field[:id]]}
    ordered.each do |field|
      p,net=rectangle_context(parameters,field)
      p=p.merge('_insert_creeper_courses'=>field[:insert_creeper_courses]) if field[:insert_creeper_courses]
      block=root.entities.add_group;block.name="Complete section #{field[:id]+1}";block.layer=root.layer
      block.set_attribute(solver::D,'section_id',field[:id]);blocks[field[:id]]=block
      if !physical_field_has_body?(field,p)
        # An external calculation section can still own valley rows inside a parent.
      elsif topology.fetch(:attachments,{}).key?(field[:id])
        build_between_receiver_body(solver,block,p,field,material)
      elsif topology[:parents][field[:id]]
        build_section_end(solver,block,p,field,net,topology[:sides].fetch(field[:id]),material)
      elsif field[:complete_primary]
        build_complete_primary(solver,block,p,field,net,material)
      else
        build_complete_primary(solver,block,p,field.merge(construction_axis:field[:axis]),net,material)
      end
      finish_primary_cap_webs(solver,block,p,material)
      parts=solver.descendant_member_groups(block).map(&:last)
      tops[field[:id]]=parts.select{|part|['Hip top chord','Creeper top chord'].include?(part.name)}+Array(parameters['_abutment_upper_receivers'])
      hips[field[:id]]=section_hip_receivers(parts,parameters)[:own]
      count+=block.entities.grep(Sketchup::Group).length
    end
    fit_attachment_toes(solver,fields,blocks,topology)
    fit_abutment_high_hip_ends(solver,root,parameters)
    all_hips=(hips.values.flatten+section_hip_receivers([],parameters)[:all]).uniq
    ordered.each do |field|
      parent_id=topology[:parents][field[:id]]
      relations=topology.fetch(:attachments,{}).fetch(field[:id],parent_id ? {topology[:sides].fetch(field[:id])=>parent_id} : {})
      relations.each do |side,parent_id|
      parent=fields.find{|candidate|candidate[:id]==parent_id}
      axis=field[:axis]
      spacing=Float(parameters.fetch('frame_spacing_mm',600));tangent=Math.tan(Float(parameters['pitch_degrees']).degrees)
      course=overbuild_course(field,parent,axis,side,2/tangent)
      next unless course
      stations=complete_valley_stations(solver,parameters,field,parent,axis,side,course,receivers:tops.fetch(field[:id]),hips:hips.fetch(field[:id]))
      if topology.fetch(:attachments,{}).key?(field[:id])
        # End at the real ridge shoulder; squeezing a flat course leaves it below the batten plane.
        stations=apex_valley_terminal_stations(stations,field,axis,side,parameters,course)
      end
      stations.each do |station|
        valley_ranges(field,parent,[field,parent],axis,station,2/tangent).each do |left,right|
          profile=full_valley_profile(solver,parameters,field,parent,axis,station,left+1,right-1,root:root)
          next unless profile
          profile=profile.merge(terminal_apex:true) if topology.fetch(:attachments,{}).key?(field[:id]) && (station-stations.last).abs<=1.0e-6
          raise 'Terminal course did not reach its natural apex' if profile[:terminal_apex] && profile[:truncated]
          frame=build_full_profile(solver,root,parameters,profile,material,'valley_overbuild_truss',"Section #{field[:id]+1} complete valley #{count+1}",receivers:tops.fetch(field[:id]),hips:hips.fetch(field[:id]),all_hips:all_hips,require_web:false)
          next unless frame
          frame.set_attribute(solver::D,'supporting_section',parent_id)
          frame.set_attribute(solver::D,'bearing_z_mm',profile[:bearing]);frame.set_attribute(solver::D,'bearing_slope',profile[:slope])
          count+=1
        end
      end
      end
    end
    record_abutment_upper_supports(solver,root,parameters)
    saved_plan=plan.merge(support_section_parents:topology[:parents],complete_profile_layout:true)
    saved_plan[:support_section_attachments]=topology[:attachments] if topology[:attachments]
    root.set_attribute(solver::D,'truss_block_plan_json',saved_plan.to_json)
    count
  end

  def insert_host_network(parameters,network)
    host=network.transform_values{|edges|edges.map(&:dup)}
    Array(parameters['resolved_insert_gables']).each do |insert|
      additions={'gable'=>[[insert['first'],insert['second']]],'ridge'=>[[insert['apex'],insert['back']]],
        'valley'=>[[insert['first'],insert['back']],[insert['second'],insert['back']]]}
      additions.each do |role,edges|
        edges.each do |edge|
          index=Array(host[role]).index{|candidate|candidate==edge || candidate==edge.reverse}
          return nil unless index
          host[role].delete_at(index)
        end
      end
    end
    host
  end

  def insert_plane_context(parameters,insert,fields)
    return nil unless insert['termination']=='roof_insert'
    first,second,apex,back=insert.values_at('first','second','apex','back')
    axis=2.times.max_by{|i|(back[i]-apex[i]).abs};cross=1-axis
    return nil unless (first[axis]-second[axis]).abs<=0.1 && (back[cross]-apex[cross]).abs<=0.1
    centre=(first[cross]+second[cross])/2.0
    return nil unless (apex[cross]-centre).abs<=0.1 && (apex[axis]-first[axis]).abs<=0.1
    sign=back[axis]>first[axis] ? 1.0 : -1.0
    run=(back[axis]-first[axis])*sign
    return nil unless run>0 && (apex[2]-back[2]).abs<=0.1
    controls=[first,second,back];base=Float(parameters['perimeter_mm'].first[2])
    tangent=Math.tan(Float(parameters['pitch_degrees']).degrees)
    fields.sort_by{|field|field[:id]}.each do |field|
      next unless controls.all?{|point|2.times.all?{|i|point[i].between?(field[:min][i]-0.1,field[:max][i]+0.1)}}
      plane=roof_planes(field,base,tangent).find do |candidate|
        controls.all? do |point|
          z=candidate[0]*point[0]+candidate[1]*point[1]+candidate[3]
          (z-point[2]).abs<=0.1 && (base+height(field,*point.first(2))*tangent-z).abs<=0.1
        end
      end
      next unless plane && plane[axis]*sign>0
      return {axis:axis,cross:cross,front:first[axis],centre:centre,sign:sign,run:run,
        width:(second[cross]-first[cross]).abs,apex_z:apex[2],pitch:Float(insert['pitch_degrees']),
        host:field,host_plane:plane,insert:insert}
    end
    nil
  end

  def insert_frame_seating_mm(parameters,pitch)
    return 2.0 if !parameters['layer_stack'] && !parameters.fetch('show_battens',true) && !parameters.fetch('show_blanket',true)
    cosine=Math.cos(Float(pitch).degrees)
    blanket=parameters.fetch('show_blanket',true) ? Float(parameters.fetch('blanket_installed_mm',10)) : 0.0
    if parameters['layer_stack']
      host_cosine=Math.cos(Float(parameters.fetch('pitch_degrees')).degrees)
      blanket=Float(parameters.fetch('blanket_installed_mm',10))+RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:host_cosine)-RoofAddedLayers.offset(parameters,'battens',face:'end',normal_z:host_cosine)
    end
    batten=parameters.fetch('show_battens',true) ? Float(parameters.fetch('batten_depth_mm',35)) : 0.0
    (blanket+batten+1)/cosine+2
  end

  def insert_valley_profile(solver,p,context,distance,setdown: 0.0)
    return nil unless distance.between?(0,context[:run])
    axis=context[:axis];cross=context[:cross];station=context[:front]+context[:sign]*distance;centre=context[:centre]
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140))
    pitch=context[:pitch].degrees;tangent=Math.tan(pitch);seating=solver.roof_frame_seating_mm(p)
    plane=context[:host_plane];point=[0,0];point[axis]=station;point[cross]=centre
    host_z=plane[0]*point[0]+plane[1]*point[1]+plane[3]
    raw_half=[context[:width]/2.0,(context[:apex_z]-host_z-2)/tangent].min
    return nil unless raw_half>0
    lower=valley_lower_profile(axis,station,centre-raw_half,centre+raw_half,host_z-seating,plane[axis],width,depth)
    bottom_z=lower[:bottom].first[2];half_depth=depth/(2*Math.cos(pitch));drop=half_depth+insert_frame_seating_mm(p,context[:pitch])+setdown
    half=(context[:apex_z]-drop-half_depth-bottom_z-depth/2-2)/tangent
    return nil unless half>depth*Math.sin(pitch)+1.0e-6
    xy=->(u){q=[0.0,0.0];q[axis]=station;q[cross]=u;q}
    top=[centre-half,centre,centre+half].map{|u|[*xy.call(u),context[:apex_z]-(u-centre).abs*tangent-drop]}
    bottom=[centre-half,centre+half].map{|u|[*xy.call(u),bottom_z]}
    lower[:board][:coordinates].each_with_index{|point,index|point[cross]=centre+(index.zero? ? -half : half)}
    planes=[1.0,-1.0].map do |direction|
      face=[0.0,0.0,-1.0,context[:apex_z]-insert_frame_seating_mm(p,context[:pitch])-2-direction*tangent*centre]
      face[cross]=direction*tangent;face
    end
    return nil if context[:receiving_members] && !extend_insert_bearing_board(context,lower[:board],axis,centre,planes:planes)
    {axis:axis,top:top,bottom:bottom,truncated:false,board:lower[:board],planes:planes,
      bearing:host_z-seating,slope:plane[axis]}
  end

  def extend_insert_bearing_board(context,board,axis,centre,planes:)
    parents=context[:receiving_members];return true unless parents
    cross=1-axis;original=board[:coordinates].map(&:dup)
    candidates=parents.sort_by do |part|
      ends=JSON.parse(part.get_attribute('solid_building_group_build','member_coordinates_json'))
      ((ends.first[cross]+ends.last[cross])/2-centre).abs
    end
    candidates.combination(2).each do |pair|
      bounds=pair.flat_map{|part|part.entities.grep(Sketchup::Face).flat_map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a[cross].to_mm}}}
      left=[original.first[cross],bounds.min].min;right=[original.last[cross],bounds.max].max
      board[:coordinates]=original.map(&:dup);board[:coordinates].first[cross]=left;board[:coordinates].last[cross]=right
      direction=Geom::Vector3d.new(*board[:coordinates].last.zip(board[:coordinates].first).map{|a,b|a-b}).normalize
      across=Geom::Vector3d.new(*board[:across]);normal=direction.cross(across);normal.reverse! if normal.z<0;normal.normalize!
      corners=board[:coordinates].flat_map{|point|[-1,1].product([-1,1]).map{|a,b|3.times.map{|i|point[i]+a*across.to_a[i]*board[:width]/2+b*normal.to_a[i]*board[:depth]/2}}}
      next if planes && corners.any?{|point|planes.any?{|plane|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]< -1.0e-6}}
      bottom=board[:coordinates].flat_map{|point|[-1,1].map{|side|3.times.map{|i|point[i]+side*across.to_a[i]*board[:width]/2-normal.to_a[i]*board[:depth]/2-(i==2 ? 2 : 0)}}}
      # Order the full lower face around its two actual bearing edges.
      bottom=[bottom[0],bottom[1],bottom[3],bottom[2]]
      bearings=pair.all? do |part|
        polygon=bottom
        member_planes(part).each{|plane|polygon=insert_polygon_clip(polygon,plane.map{|value|-value})}
        polygon.length>=3 && polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(polygon.first).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(polygon.first).map{|x,y|x-y})).length.to_f/2}>1.0e-6
      end
      return true if bearings
    end
    board[:coordinates]=original;false
  end

  def build_insert_overlay(solver,root,p,context,index,material)
    d=solver::D;axis=context[:axis];width=Float(p.fetch('member_width_mm',45))
    owner=root.parent
    panel=owner.entities.grep(Sketchup::Group).find{|part|part.get_attribute(d,'role')=='insert_gable_cladding' && part.get_attribute(d,'insert_gable_index')==index}
    raise 'Insert gable needs its actual cladding back face' unless panel
    back=8.times.map{|i|(panel.bounds.corner(i).to_a[axis].to_mm-context[:front])*context[:sign]}.max
    first=back+width/2+2
    backing=insert_valley_profile(solver,p,context,first)
    raise 'Insert gable setback cannot contain its complete ordinary backing frame' unless backing
    context[:backing_distance]=first
    stations=[first]
    group=root.entities.add_group;group.name="Insert gable #{index+1} complete framing";group.layer=root.layer
    group.set_attribute(d,'insert_gable_index',index);group.set_attribute(d,'supporting_section',context[:host][:id]);group.set_attribute(d,'section_id',context[:section_id])
    local=p.merge('pitch_degrees'=>context[:pitch])
    stations.each_with_index do |distance,row|
      profile=row.zero? ? backing : insert_valley_profile(solver,p,context,distance)
      frame=build_full_profile(solver,group,local,profile,material,'valley_overbuild_truss',"Insert gable #{index+1} #{row.zero? ? 'ordinary backing' : 'valley row'}",require_web:false)
      raise 'Insert gable could not build its complete supported profile' unless frame
      frame.set_attribute(d,'insert_gable_index',index);frame.set_attribute(d,'supporting_section',context[:host][:id])
    end
    stations.length
  end

  def insert_outer_stock_core(p,context,course)
    pitch=context[:pitch].degrees;relative=course-context[:centre]
    width=Float(p.fetch('outrigger_width_mm',45));depth=Float(p.fetch('outrigger_depth_mm',90))
    axis_z=context[:apex_z]-relative.abs*Math.tan(pitch)-insert_frame_seating_mm(p,context[:pitch])-depth/(2*Math.cos(pitch))
    xy=[0.0,0.0];xy[context[:axis]]=context[:front];xy[context[:cross]]=course
    plane=context[:host_plane];host=plane[0]*xy[0]+plane[1]*xy[1]+plane[3]
    rise=plane[context[:axis]]*context[:sign]
    return -Float::INFINITY unless rise>0
    host_seating=(p.fetch('show_blanket',true) ? Float(p.fetch('blanket_installed_mm',10)) : 0)+(p.fetch('show_battens',true) ? Float(p.fetch('batten_depth_mm',35)) : 0)+2
    finish=(axis_z-host+host_seating)/rise
    start=Float(p.fetch('fascia_thickness_mm',20))+width
    radius=width/2*Math.sin(pitch).abs+depth/2*Math.cos(pitch)
    finish-start-radius/rise
  end

  def insert_host_batten_grid(p,context,existing)
    return nil unless p.fetch('show_battens',true)
    pitch=context[:pitch].degrees
    maximum=Float(p.fetch('batten_spacing_mm',900))*Math.cos(pitch)
    width=Float(p.fetch('batten_width_mm',70));depth=Float(p.fetch('batten_depth_mm',35))
    blanket=p.fetch('show_blanket',true) ? Float(p.fetch('blanket_installed_mm',10)) : 0
    if p['layer_stack']
      host_cos=Math.cos(Float(p.fetch('pitch_degrees')).degrees)
      blanket=Float(p.fetch('blanket_installed_mm',10))+RoofAddedLayers.offset(p,'covering',face:'end',normal_z:host_cos)-RoofAddedLayers.offset(p,'battens',face:'end',normal_z:host_cos)
    end
    offset=blanket+1+depth/2
    half=context[:width]/2;front=Float(p.fetch('fascia_thickness_mm',20))
    limit=half-front*context[:host_plane][context[:axis]]*context[:sign]/Math.tan(pitch)-width*Math.cos(pitch)/2-offset*Math.sin(pitch)
    grid={}
    [-1,1].each do |side|
      candidates=existing.map{|course|side*(course-context[:centre])}.select{|distance|distance>width*Math.cos(pitch)/2 && distance<=limit}.map{|distance|distance+offset*Math.sin(pitch)}.uniq.sort.reverse
      selected=[];previous=half
      while previous>maximum+1.0e-6
        choices=candidates.select{|distance|distance<previous-1.0e-6 && previous-distance<=maximum+1.0e-6}
        raise 'Insert batten grid has no existing host top within selected roof spacing' if choices.empty?
        chosen=choices.min;selected<<chosen;previous=chosen
      end
      if selected.empty?
        chosen=candidates.min
        raise 'Insert batten plane has no complete existing host receiver' unless chosen
        selected<<chosen
      end
      grid[side<0 ? 'min' : 'max']=selected.map{|distance|context[:apex_z]-distance*Math.tan(pitch)}.sort
    end
    grid
  end

  def build_insert_gables(solver,legacy,root,parameters,network,material)
    inserts=Array(parameters['resolved_insert_gables'])
    return nil if inserts.empty? || inserts.length!=Array(parameters['insert_gables']).length || inserts.any?{|insert|insert['termination']!='roof_insert'}
    host_network=insert_host_network(parameters,network);return nil unless host_network
    host=parameters.merge('insert_gables'=>[],'resolved_insert_gables'=>[])
    plan=plan(host,host_network)
    return nil if plan[:fields].empty? || plan[:error_mm]>0.1 || !layered_topology(plan[:fields])
    contexts=inserts.map{|insert|insert_plane_context(parameters,insert,plan[:fields])}
    return nil if contexts.any?(&:nil?)
    next_id=plan[:fields].map{|field|field[:id]}.max+1
    contexts=contexts.each_with_index.map{|context,index|context.merge(section_id:next_id+index)}
    topology=layered_topology(plan[:fields])
    contexts.each do |context|
      field=context[:host];side=topology[:sides].fetch(field[:id]);axis=field[:axis]
      local,net=rectangle_context(host,field);width=Float(local.fetch('member_width_mm',45))
      spacing=Float(parameters.fetch('outrigger_spacing_mm',parameters.fetch('frame_spacing_mm',600)))
      girder=field[side][axis]+(side==:min ? 1 : -1)*(width/2+2)
      if axis==context[:cross]
        last=section_end_girder(solver,local,field,side,girder)
        lo,hi=[girder,last].minmax
        existing=section_primary_stations(solver,lo,hi,Float(local.fetch('frame_spacing_mm',600)))
        key=:insert_primary_stations
      else
        outer=side==:min ? :max : :min
        raise 'Insert hip receiver needs its actual hip end' unless field[:gable_ends].empty?
        existing=Array(net['hip']).flat_map do |edge|
          eave,peak=edge.sort_by{|point|point[2]};next [] unless (eave[axis]-field[outer][axis]).abs<0.1
          perimeter=local['perimeter_mm'];corner=perimeter.each_index.min_by{|i|Math.hypot(perimeter[i][0]-eave[0],perimeter[i][1]-eave[1])}
          [perimeter[(corner-1)%perimeter.length],perimeter[(corner+1)%perimeter.length]].flat_map do |neighbour|
            dx=neighbour[0]-eave[0];dy=neighbour[1]-eave[1];length=Math.hypot(dx,dy);direction=[dx/length,dy/length]
            next [] unless direction[axis].abs<1.0e-6
            limit=[(peak[0]-eave[0])*direction[0]+(peak[1]-eave[1])*direction[1],length].min
            next [] unless limit>=Float(local.fetch('frame_spacing_mm',600))
            controlled_creeper_stations(solver,local,limit,eave,direction,axis).map{|distance|eave[context[:cross]]+direction[context[:cross]]*distance}
          end
        end.uniq.sort
        lo=field[:min][context[:cross]]+width/2;hi=field[:max][context[:cross]]-width/2
        key=:insert_creeper_courses
      end
      context[:batten_levels]=insert_host_batten_grid(parameters,context,existing)
      half=context[:width]/2;count=[(half/spacing).ceil,1].max
      distances=(1..count).map{|i|half*i/count.to_f}
      courses=(distances+distances[0...-1].map{|distance|context[:width]-distance}).sort.map{|distance|context[:centre]-half+distance}
      [0,courses.length-1].each do |index|
        wanted=courses[index]
        candidates=existing.sort_by{|course|(course-wanted).abs}.select do |course|
          trial=courses.dup;trial[index]=course
          trial.each_cons(2).all?{|a,b|b-a>width+2 && b-a<=spacing+1.0e-6} &&
            [trial.first-(context[:centre]-half),context[:centre]+half-trial.last].max<=spacing+1.0e-6 &&
            insert_outer_stock_core(parameters,context,course)>1.0e-6
        end
        if candidates.empty?
          raise 'Insert outer receiver course overlaps an existing host member' if existing.any?{|course|(course-wanted).abs<width+2}
          raise 'Insert outer receiver is outside the actual host producer' unless wanted.between?(lo,hi) && insert_outer_stock_core(parameters,context,wanted)>1.0e-6
          field[key]=(Array(field[key])+[wanted]).uniq
        else
          courses[index]=candidates.first
        end
      end
      context[:receiver_courses]=courses
    end
    root.set_attribute(solver::D,'insert_receiver_courses_json',contexts.map{|context|context.slice(:centre,:cross,:receiver_courses)}.to_json)
    root.set_attribute(solver::D,'insert_host_planes_json',contexts.map{|context|context[:host_plane]}.to_json)
    count=build(solver,legacy,root,host,host_network,material,plan)
    contexts.each_with_index do |context,index|
      block=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(solver::D,'section_id')==context[:host][:id]}
      context[:receiving_members]=solver.descendant_member_groups(block).map(&:last).select do |part|
        next false unless part.name.match?(/top chord/i)
        ends=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json'))
        (ends.last[context[:cross]]-ends.first[context[:cross]]).abs<0.1 && (ends.last[context[:axis]]-ends.first[context[:axis]]).abs>0.1
      end
      count+=build_insert_overlay(solver,root,parameters,context,index,material)
    end
    root.set_attribute(solver::D,'insert_frame_contexts_json',contexts.map{|context|context.reject{|key,_|[:host,:receiving_members].include?(key)}.merge(host_section_id:context[:host][:id])}.to_json)
    root.set_attribute(solver::D,'insert_support_sections_json',contexts.map{|context|context[:host][:id]}.to_json)
    CompoundRoofDetails.build_insert_battens(root.model,root.parent,parameters,level_grids:contexts.each_with_index.to_h{|context,index|[index,context[:batten_levels]]}) if parameters.fetch('show_battens',true)
    count
  end

  def build(solver,legacy,root,parameters,network,material,plan)
    raise "Block plan differs from sheets by #{plan[:error_mm]}mm" if plan[:error_mm]>0.1
    topology=layered_topology(plan[:fields])
    raise 'Roof section plan cannot form complete layered truss groups; framing was not generated' unless topology
    build_layered_sections(solver,legacy,root,parameters,network,material,plan,topology)
  end

  def recessed_gable_valley_station(p,field,parent,station,width,depth)
    axis=field[:axis];across=1-axis
    Array(p['gable_edges']).each do |index|
      next unless Float(p.fetch('gable_extra_setbacks_mm',{}).fetch(index.to_s,0.0))>0
      a,b=p['perimeter_mm'][index],p['perimeter_mm'][(index+1)%p['perimeter_mm'].length]
      next unless (a[axis]-b[axis]).abs<0.1
      next unless [field[:min][axis],field[:max][axis]].any?{|v|(v-a[axis]).abs<0.1}
      next unless [field[:max][across],[a[across],b[across]].max].min>[field[:min][across],[a[across],b[across]].min].max
      dx,dy=b[0]-a[0],b[1]-a[1]
      inward=axis==0 ? -dy/Math.hypot(dx,dy) : dx/Math.hypot(dx,dy)
      centre=(field[:virtual_min][across]+field[:virtual_max][across])/2.0
      point=[0,0];point[across]=centre;point[axis]=station
      slope=height_slope(parent,point,axis)*Math.tan(Float(p['pitch_degrees']).degrees)
      # The tilted bottom chord projects farther towards the finish than half
      # its width. Keep its entire section behind the 15mm cladding back face.
      half=[width/2,(width+depth*slope.abs)/(2*Math.sqrt(1+slope*slope))].max
      target=a[axis]+inward*(Float(p.fetch('gable_offsets_mm').fetch(index.to_s))+15+2+half)
      station=target if inward*(station-target)<0
    end
    station
  end

  def receiving_bounds(field,axis)
    return [field[:virtual_min][axis],field[:virtual_max][axis]] if field[:regional_role]
    axis==field[:axis] ? [field[:virtual_min][axis],field[:virtual_max][axis]] : [field[:min][axis],field[:max][axis]]
  end

  def receiving_section(field,fields,axis,side)
    across=1-axis
    fields.find do |other|
      other!=field && (other[side==:min ? :max : :min][axis]-field[side][axis]).abs<0.1 &&
        other[:min][across]<=field[:min][across]+0.1 && other[:max][across]>=field[:max][across]-0.1
    end
  end

  def valley_ranges(field,parent,fields,axis,station,minimum,bounds: nil,global_ownership: false)
    across=1-axis
    return [] unless station.between?(*receiving_bounds(parent,axis))
    first=[field[:virtual_min][across],receiving_bounds(parent,across).first].max
    last=[field[:virtual_max][across],receiving_bounds(parent,across).last].min
    first=[first,bounds.first].max if bounds
    last=[last,bounds.last].min if bounds
    return [] unless last>first
    xy=->(u){point=[0,0];point[axis]=station;point[across]=u;point}
    sections=([field,parent]+fields).uniq
    breaks=[first,last]
    sections.each do |section|
      lo=section[:virtual_min][across];hi=section[:virtual_max][across]
      breaks.concat([lo,hi,(lo+hi)/2.0])
      [station-section[:virtual_min][axis],section[:virtual_max][axis]-station].each do |cap|
        breaks.concat([lo+cap,hi-cap])
      end
    end
    sections.each do |section|
      next unless section[:regional_role]
      if (field[:regional_closed_return_ownership] || global_ownership)
        # A competing source supplies breaks only in its own finite reference.
        next unless station.between?(section[:virtual_min][axis],section[:virtual_max][axis])
        lo=[first,section[:virtual_min][across]].max;hi=[last,section[:virtual_max][across]].min
        next unless hi-lo>1.0e-6
        breaks.concat(bounded_profile_breaks(section,axis,station,[lo,hi]))
        Array(section[:height_regions]).each do |rect|
          next unless station.between?(rect[:min][axis]-0.1,rect[:max][axis]+0.1)
          breaks.concat([rect[:min][across],rect[:max][across]])
        end
      else
        breaks.concat(bounded_profile_breaks(section,axis,station,[first,last]))
      end
    end
    ranges=[]
    breaks.select{|u|u.between?(first,last)}.uniq.sort.each_cons(2) do |a,b|
      next if b-a<=1.0e-6
      middle=(a+b)/2.0
      next unless height(field,*xy.call(middle)) && height(parent,*xy.call(middle))
      lo=a;hi=b
      sections.reject{|other|other==field}.each do |other|
        next unless height(other,*xy.call(middle))
        if (field[:regional_closed_return_ownership] || global_ownership) && other!=parent
          own=height(field,*xy.call(middle));competing=height(other,*xy.call(middle))
          if (own-competing).abs<=1.0e-6 && (owns_shared_plane?(field,other,xy.call(middle)) || owns_shared_plane?(other,field,xy.call(middle)))
            next if owns_shared_plane?(field,other,xy.call(middle))
            hi=lo;break
          end
        end
        endpoints=[a,b].map{|u|[height(field,*xy.call(u)),height(other,*xy.call(u))]}
        raise 'Closed-return source interval crosses an unresolved height boundary' if (field[:regional_closed_return_ownership] || global_ownership) && endpoints.flatten.any?(&:nil?)
        start=endpoints.first[0]-endpoints.first[1]-minimum
        finish=endpoints.last[0]-endpoints.last[1]-minimum
        if start<0 && finish<0
          hi=lo;break
        elsif start<0
          lo=[lo,a+(b-a)*(-start)/(finish-start).to_f].max
        elsif finish<0
          hi=[hi,a+(b-a)*start/(start-finish).to_f].min
        end
      end
      next unless hi-lo>1.0e-6
      # Every height is affine between these roof-plane breaks; never bridge another owner.
      if !ranges.empty? && (ranges.last[1]-lo).abs<=1.0e-6
        ranges.last[1]=hi
      else
        ranges<<[lo,hi]
      end
    end
    ranges
  end

  def valley_cap_z(hips,axis,station,width,depth,original)
    ends=[[0.0,0.0,original],[0.0,0.0,original]]
    ends.each{|point|point[axis]=station};ends.last[1-axis]=1.0
    truncated_cap_z(hips,ends,width,depth,original)
  end

  def truncated_cap_z(hips,ends,width,depth,original)
    origin=ends.first;dx=ends.last[0]-origin[0];dy=ends.last[1]-origin[1];run=Math.hypot(dx,dy)
    normal=[-dy/run,dx/run]
    coordinate=->(point){point.first(2).zip(origin,normal).sum{|value,base,unit|(value-base)*unit}}
    soffits=hips.filter_map do |hip|
      a,b=JSON.parse(hip.get_attribute('solid_building_group_build','member_coordinates_json'))
      direction=b.zip(a).map{|v,w|v-w};length=Math.sqrt(direction.sum{|v|v*v})
      hip.entities.grep(Sketchup::Face).filter_map do |face|
        face_normal=face.normal.to_a
        next unless face_normal[2]<-1.0e-6 && face_normal.zip(direction).sum{|v,w|v*w}.abs/length<1.0e-6
        polygon=face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}
        # Fit the entire flat chord width below the real hip soffit, not just its axis.
        [[-width/2.0,1],[width/2.0,-1]].each do |limit,sign|
          output=[]
          polygon.each_with_index do |first,index|
            last=polygon[(index+1)%polygon.length]
            sa=sign*(coordinate.call(first)-limit);sb=sign*(coordinate.call(last)-limit)
            output<<first if sa>=0
            if sa*sb<0
              fraction=sa/(sa-sb)
              output<<first.zip(last).map{|x,y|x+(y-x)*fraction}
            end
          end
          polygon=output
        end
        polygon.map{|point|point[2]}.min unless polygon.empty?
      end.min
    end
    [original,*soffits.map{|z|z-depth/2.0-2}].min
  end

  def valley_lower_profile(axis,station,left,right,bearing,slope,width,depth)
    across=1-axis;cosine=1/Math.sqrt(1+slope*slope)
    downhill=slope>0 ? -1 : 1
    tangent=[0.0,0.0,-slope.abs*cosine];tangent[axis]=downhill*cosine
    normal=[0.0,0.0,cosine];normal[axis]=-slope*cosine
    contact_depth=[width/2.0,width*slope.abs*cosine].max
    contact=[0.0,0.0,0.0];contact[axis]=station+downhill*width/2.0
    contact[2]=bearing+slope*(contact[axis]-station)+2+contact_depth/cosine
    centre=3.times.map{|i|contact[i]+depth/2.0*tangent[i]+(width/2.0-contact_depth)*normal[i]}
    bottom=[left,right].map do |u|
      point=[0.0,0.0,contact[2]+depth/2.0];point[axis]=station;point[across]=u;point
    end
    board=[left,right].map{|u|point=centre.dup;point[across]=u;point}
    line=[left,right].map{|u|point=contact.dup;point[across]=u;point}
    {bottom:bottom,board:{coordinates:board,width:depth,depth:width,across:tangent,contact_line:line}}
  end

  def member_planes(part)
    faces=part.entities.grep(Sketchup::Face)
    return [] if faces.empty?
    vertices=faces.flat_map{|face|face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}}
    centre=vertices.transpose.map{|values|values.sum/values.length.to_f}
    faces.map do |face|
      plane=face.plane;plane=[*plane.first(3),plane[3].to_mm]
      plane.first(3).zip(centre).sum{|a,b|a*b}+plane[3]<=0 ? plane : plane.map{|value|-value}
    end
  end

  def member_contains_point?(part,point,strict: false)
    planes=member_planes(part)
    return false if planes.empty?
    planes.all? do |plane|
      distance=plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]
      strict ? distance < -1.0e-6 : distance<=1.0e-6
    end
  end

  def vertical_cripple_center_bounds(planes,axis,station,z,width,web,center_bounds: nil)
    across=1-axis;lo=-Float::INFINITY;hi=Float::INFINITY
    return if planes.empty?
    planes.each do |plane|
      offset=plane[axis]*station+plane[2]*z+plane[3]+plane[axis].abs*width/2+plane[across].abs*web/2
      if plane[across].abs<1.0e-9
        return if offset>1.0e-6
      elsif plane[across]>0
        hi=[hi,-offset/plane[across]].min
      else
        lo=[lo,-offset/plane[across]].max
      end
    end
    if center_bounds
      lo=[lo,center_bounds.first].max;hi=[hi,center_bounds.last].min
      return if hi<lo
    end
    return unless lo.finite? && hi.finite? && hi>=lo-1.0e-6
    [lo,hi]
  end

  def vertical_cripple_stations(solver,flat,axis,station,z,width,web,spacing,center_bounds: nil)
    bounds=vertical_cripple_center_bounds(member_planes(flat),axis,station,z,width,web,center_bounds:center_bounds)
    return [] unless bounds
    lo,hi=bounds
    return [(lo+hi)/2] if hi-lo<=spacing
    solver.station_distances(hi-lo,spacing,0).map{|distance|lo+distance}
  end

  def incoming_hip_end(part,hip,dictionary)
    ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    inside=ends.map{|point|member_contains_point?(hip,point,strict: true)}
    return unless inside.count(true)==1
    incoming=ends[inside[0] ? 0 : 1];outside=ends[inside[0] ? 1 : 0]
    return if member_contains_point?(hip,outside)
    return outside if member_contains_point?(part,incoming)
    direction=incoming.zip(outside).map{|a,b|a-b};length=Math.sqrt(direction.sum{|v|v*v})
    vertices=part.entities.grep(Sketchup::Face).flat_map{|face|face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}}
    # A heel cut can remove the axis endpoint while leaving a real terminal corner.
    terminal_hit=vertices.any? do |point|
      projection=point.zip(incoming,direction).sum{|v,a,d|(v-a)*d}/length
      projection.abs<=1.0e-6 && member_contains_point?(hip,point,strict: true)
    end
    outside if terminal_hit
  end

  def fit_incoming_hip_end(part,hips,own_hips,dictionary)
    hips.each do |hip|
      next if own_hips.include?(hip)
      outside=incoming_hip_end(part,hip,dictionary)
      next unless outside
      clip_member(part,RoofJunctionInfill.receiving_side_plane(hip,outside))
    end
  end

  def board_terminal_receiver(part,hip,dictionary)
    first,last=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    direction=last.zip(first).map{|b,a|b-a};length=Math.sqrt(direction.sum{|value|value*value})
    return nil if length<=1.0e-6
    direction.map!{|value|value/length}
    faces=part.entities.grep(Sketchup::Face);planes=member_planes(hip)
    return nil if faces.empty? || planes.empty?
    vertices=faces.flat_map{|face|face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}}.uniq
    projection=->(point){point.zip(first,direction).sum{|value,origin,unit|(value-origin)*unit}}
    lo,hi=vertices.map(&projection).minmax
    hits=faces.filter_map do |face|
      normal=face.plane.first(3)
      next unless (normal.zip(direction).sum{|a,b|a*b}.abs-1).abs<=1.0e-6
      polygon=face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}
      side=projection.call(polygon.first)<(lo+hi)/2 ? :min : :max
      planes.each do |plane|
        output=[]
        polygon.each_with_index do |a,index|
          b=polygon[(index+1)%polygon.length]
          sa=plane.first(3).zip(a).sum{|x,y|x*y}+plane[3];sb=plane.first(3).zip(b).sum{|x,y|x*y}+plane[3]
          output<<a if sa<=0
          if sa*sb<0
            fraction=sa/(sa-sb)
            output<<a.zip(b).map{|x,y|x+(y-x)*fraction}
          end
        end
        polygon=output.uniq
        break if polygon.empty?
      end
      next if polygon.length<3
      origin=polygon.first
      area=polygon.each_with_index.sum do |a,index|
        b=polygon[(index+1)%polygon.length]
        u=a.zip(origin).map{|x,y|x-y};v=b.zip(origin).map{|x,y|x-y}
        cross=[u[1]*v[2]-u[2]*v[1],u[2]*v[0]-u[0]*v[2],u[0]*v[1]-u[1]*v[0]]
        cross.zip(direction).sum{|x,y|x*y}
      end.abs/2.0
      next if area<=1.0e-6
      centre=polygon.transpose.map{|values|values.sum/values.length.to_f}
      side if member_contains_point?(hip,centre,strict:true)
    end.uniq
    return nil unless hits.length==1
    opposite=hits.first==:min ? hi : lo
    points=vertices.select{|point|(projection.call(point)-opposite).abs<=1.0e-6}
    outside=points.transpose.map{|values|values.sum/values.length.to_f}
    outside unless member_contains_point?(hip,outside)
  end

  def roof_planes(field,base,tangent)
    planes=[]
    2.times do |axis|
      [:min,:max].each do |side|
        next if axis==field[:axis]&&field[:gable_ends].include?(side)
        plane=[0,0,-1,base]
        sign=side==:min ? 1 : -1
        plane[axis]=sign*tangent
        boundary=side==:min ? field[:virtual_min][axis] : field[:virtual_max][axis]
        plane[3]-=sign*tangent*boundary
        planes<<plane
      end
    end
    planes
  end

  def insert_fitted_member(solver,parent,name,ends,width,depth,material,layer,planes,across_hint:nil,receivers:nil,additional_planes:[])
    direction=Geom::Vector3d.new(*ends.last.zip(ends.first).map{|a,b|a-b});length=direction.length.to_f
    raise 'Insert receiver planes leave no positive stock span' unless length>1.0e-6
    direction.normalize!
    across=across_hint ? Geom::Vector3d.new(*across_hint.to_a) : Geom::Vector3d.new(0,0,1).cross(direction)
    across.normalize!;normal=direction.cross(across);normal.reverse! if normal.z<0;normal.normalize!
    low=0.0;high=length;overruns=[]
    (planes+additional_planes).each_with_index do |plane,index|
      denominator=plane.first(3).zip(direction.to_a).sum{|a,b|a*b}
      radius=width/2.0*plane.first(3).zip(across.to_a).sum{|a,b|a*b}.abs+depth/2.0*plane.first(3).zip(normal.to_a).sum{|a,b|a*b}.abs
      signed=plane.first(3).zip(ends.first).sum{|a,b|a*b}+plane[3]
      if denominator.abs<1.0e-8
        raise 'Insert end cut is parallel to its timber axis' if index<2
        raise 'Insert roof envelope cannot retain its selected section' if signed<radius-1.0e-6
        next
      end
      limit=(radius-signed)/denominator
      denominator>0 ? low=[low,limit].max : high=[high,limit].min
      overruns<<radius/denominator.abs if index<2
    end
    raise 'Insert receiver cuts cannot retain a complete selected stock core' if high-low<=1.0e-6
    raw=[ends.first.zip(direction.to_a).map{|point,value|point-value*overruns.first},ends.last.zip(direction.to_a).map{|point,value|point+value*overruns.last}]
    part=solver.member(parent,name,raw,width,depth,material,layer,across_hint)
    raise 'Insert fitted stock could not be created' unless part
    (planes+additional_planes).each{|plane|clip_member(part,plane)}
    low,high=finish_insert_receiver_ends(part,ends,planes,receivers,[low,high],direction,across,normal,width,depth) if receivers
    raise 'Insert fitted stock is not closed' unless part.manifold?
    part.set_attribute(solver::D,'member_coordinates_json',ends.to_json)
    part.set_attribute(solver::D,'length_mm',length)
    part.set_attribute(solver::D,'receiver_stock_overruns_mm',overruns.to_json)
    part.set_attribute(solver::D,'nominal_stock_core_length_mm',high-low)
    part.set_attribute(solver::D,'end_cut','actual_receiver_planes')
    part
  end

  def insert_polygon_clip(polygon,plane)
    output=[]
    polygon.each_with_index do |a,index|
      b=polygon[(index+1)%polygon.length]
      sa=plane.first(3).zip(a).sum{|x,y|x*y}+plane[3];sb=plane.first(3).zip(b).sum{|x,y|x*y}+plane[3]
      output<<a if sa>=-1.0e-6
      if (sa>1.0e-6 && sb< -1.0e-6)||(sa< -1.0e-6 && sb>1.0e-6)
        fraction=sa/(sa-sb);output<<a.zip(b).map{|x,y|x+(y-x)*fraction}
      end
    end
    output.uniq
  end

  def finish_insert_receiver_ends(part,ends,planes,receivers,core,direction,across,normal,width,depth)
    faces=part.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}}
    caps=planes.each_with_index.map do |plane,index|
      polygon=faces.find{|face|face.all?{|point|(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-5}}
      raise 'Insert end has no actual receiving face' unless polygon && (!receivers[index] || member_contains_point?(receivers[index],ends[index]))
      member_planes(receivers[index]).each{|face|polygon=insert_polygon_clip(polygon,face.map{|value|-value})} if receivers[index]
      raise 'Insert end has no finite mating polygon' if polygon.length<3
      origin=polygon.first;area=polygon.drop(1).each_cons(2).sum do |a,b|
        Geom::Vector3d.new(*a.zip(origin).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(origin).map{|x,y|x-y})).length.to_f/2
      end
      raise 'Insert end mating polygon has no area' unless area>1.0e-6
      polygon
    end
    core=core.dup
    planes.each_with_index do |plane,index|
      next unless receivers[index]
      distance=core[index];centre=ends.first.zip(direction.to_a).map{|point,value|point+value*distance}
      section=[-1,1].product([-1,1]).map{|a,b|3.times.map{|i|centre[i]+a*across.to_a[i]*width/2+b*normal.to_a[i]*depth/2}}
      touching=section.any?{|point|(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-5 && !member_contains_point?(receivers[index],point)}
      next unless touching
      # Keep a full section beyond the actual missing cap-corner extent.
      original=faces.find{|face|face.all?{|point|(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-5}}
      retreat=member_planes(receivers[index]).flat_map{|face|original.map{|point|face.first(3).zip(point).sum{|a,b|a*b}+face[3]}}.max
      core[index]+=index.zero? ? retreat : -retreat
    end
    raise 'Insert finite end relief cannot retain a full selected stock core' unless core.last-core.first>1.0e-6
    stock=core.flat_map do |distance|
      centre=ends.first.zip(direction.to_a).map{|point,value|point+value*distance}
      [-1,1].product([-1,1]).map{|a,b|3.times.map{|i|centre[i]+a*across.to_a[i]*width/2+b*normal.to_a[i]*depth/2}}
    end
    points=(caps.flatten(1)+stock).uniq;hull=[]
    points.combination(3) do |a,b,c|
      n=Geom::Vector3d.new(*b.zip(a).map{|x,y|x-y}).cross(Geom::Vector3d.new(*c.zip(a).map{|x,y|x-y}))
      next if n.length.to_f<=1.0e-6
      n.normalize!;plane=n.to_a+[-n.to_a.zip(a).sum{|x,y|x*y}]
      values=points.map{|point|plane.first(3).zip(point).sum{|x,y|x*y}+plane[3]}
      next if values.min< -1.0e-6 && values.max>1.0e-6
      plane=plane.map{|value|-value} if values.max>1.0e-6
      next if hull.any?{|old|old.zip(plane).all?{|x,y|(x-y).abs<=1.0e-6}}
      hull<<plane
    end
    hull.each{|plane|clip_member(part,plane.map{|value|-value})}
    raise 'Insert compound ends lost their full stock core' unless stock.all?{|point|member_contains_point?(part,point)}
    planes.each_with_index do |plane,index|
      cap=part.entities.grep(Sketchup::Face).select{|face|face.outer_loop.vertices.all?{|vertex|point=vertex.position.to_a.map(&:to_mm);(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-5}}
      next unless receivers[index]
      raise 'Insert compound end is outside its finite receiver' if cap.empty? || cap.any?{|face|face.outer_loop.vertices.any?{|vertex|!member_contains_point?(receivers[index],vertex.position.to_a.map(&:to_mm))}}
    end
    raise 'Insert compound ends lost an accepted axis endpoint' unless ends.all?{|point|member_contains_point?(part,point)}
    part.set_attribute('solid_building_group_build','receiver_end_profile','finite_compound_end')
    core
  end

  def insert_batten_bearing?(part,receiver,normal)
    face=part.entities.grep(Sketchup::Face).find{|item|item.normal.to_a.zip(normal).sum{|a,b|a*b}< -0.999}
    return false unless face
    polygon=face.outer_loop.vertices.map{|vertex|point=vertex.position.to_a.map(&:to_mm);point[2]-=2;point}
    member_planes(receiver).each{|plane|polygon=insert_polygon_clip(polygon,plane.map{|value|-value})}
    polygon.length>=3 && polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(polygon.first).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(polygon.first).map{|x,y|x-y})).length.to_f/2}>1.0e-6
  end

  def finish_insert_battens(solver,roof,root,p,material=nil)
    return 0 unless p.fetch('show_battens',true)
    stored=root.get_attribute(solver::D,'insert_frame_contexts_json');return 0 unless stored
    contexts=JSON.parse(stored)
    contexts.each_with_index do |record,index|
      context=record.transform_keys(&:to_sym)
      fly=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(solver::D,'role')=='gable_verge_support' && group.get_attribute(solver::D,'insert_gable_index')==index}
      raise 'Insert battens need their derived existing-host course grid' unless context[:batten_levels]
    end
    root.set_attribute(solver::D,'insert_batten_course_levels_json',contexts.map{|record|record['batten_levels']}.to_json)
    roof.entities.grep(Sketchup::Group).select{|group|group.get_attribute(solver::D,'role')=='roof_battens'}.each do |battens|
      battens.entities.grep(Sketchup::Group).each do |part|
        index=part.get_attribute(solver::D,'insert_gable_index');next if index.nil?
        context=contexts[index]&.transform_keys(&:to_sym);next unless context
        normal=JSON.parse(part.get_attribute(solver::D,'batten_surface_normal_json'))
        raw=JSON.parse(part.get_attribute(solver::D,'member_coordinates_json')).sort_by{|point|(point[context[:axis]]-context[:front])*context[:sign]}
        direction=[0.0,0.0,0.0];direction[context[:axis]]=context[:sign]
        fly=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(solver::D,'role')=='gable_verge_support' && group.get_attribute(solver::D,'insert_gable_index')==index}
        raise 'Insert batten has no actual verge assembly' unless fly
        host=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(solver::D,'section_id')==context[:host_section_id]}
        candidates=solver.descendant_member_groups(host).map(&:last).filter_map do |receiver|
          next unless receiver.name.match?(/top chord/i)
          plane=member_planes(receiver).find{|face|face[2]>1.0e-6 && (face[0]/face[2]+context[:host_plane][0]).abs<1.0e-6 && (face[1]/face[2]+context[:host_plane][1]).abs<1.0e-6}
          next unless plane
          denominator=plane.first(3).zip(direction).sum{|a,b|a*b};next unless denominator< -1.0e-8
          distance=-(plane.first(3).zip(raw.first).sum{|a,b|a*b}+plane[3])/denominator
          next unless distance>0
          point=raw.first.zip(direction).map{|value,sign|value+sign*distance}
          run=(point[context[:axis]]-context[:front])*context[:sign]
          next unless run<=context[:run]+1.0e-6 && member_contains_point?(receiver,point)
          [distance,receiver,plane,point]
        end
        hit=candidates.min_by(&:first);raise 'Insert batten has no bounded actual host upper receiver' unless hit
        first_plane=[0.0,0.0,0.0,0.0];first_plane[context[:axis]]=context[:sign];first_plane[3]=-context[:sign]*raw.first[context[:axis]]
        width,depth=part.get_attribute(solver::D,'section_mm')
        selected=part.entities.grep(Sketchup::Face).filter_map{|face|face.material || face.back_material}.first
        across=Geom::Vector3d.new(*normal).cross(Geom::Vector3d.new(*direction)).normalize
        replacement=insert_fitted_member(solver,battens,part.name,[raw.first,hit[3]],width,depth,selected,battens.layer,[first_plane,hit[2]],across_hint:across,receivers:[nil,hit[1]])
        (part.attribute_dictionaries || []).each do |dictionary|
          dictionary.each_pair do |key,value|
            next if %w[member_coordinates_json length_mm section_mm end_cut receiver_stock_overruns_mm nominal_stock_core_length_mm].include?(key)
            replacement.set_attribute(dictionary.name,key,value)
          end
        end
        replacement.set_attribute(solver::D,'section_mm',[width,depth])
        # Any valley lap must remain beneath an actual generated roof face.
        cover=roof.entities.grep(Sketchup::Face).select{|face|face.normal.z>1.0e-6}
        covered=replacement.entities.grep(Sketchup::Face).flat_map{|face|face.outer_loop.vertices}.all? do |vertex|
          point=vertex.position
          cover.any? do |face|
            plane=face.plane;z=-(plane[0]*point.x+plane[1]*point.y+plane[3])/plane[2]
            next false if point.z>z+1.0e-6.mm
            projected=Geom::Point3d.new(point.x,point.y,z)
            [Sketchup::Face::PointInside,Sketchup::Face::PointOnEdge,Sketchup::Face::PointOnVertex].include?(face.classify_point(projected))
          end
        end
        raise 'Insert batten valley lap has no actual roof covering' unless covered
        replacement.set_attribute(solver::D,'end_cut','bounded_host_upper_valley_lap')
        replacement.set_attribute(solver::D,'supporting_member_pids_json',[hit[1].persistent_id].to_json)
        fronts=fly.entities.grep(Sketchup::Group).select{|member|member.name.start_with?('Carrier verge / fly rafter')}
        raise 'Insert batten lost its real front fly bearing' unless fronts.any?{|member|insert_batten_bearing?(replacement,member,normal)}
        finish_insert_rear_support(solver,roof,root,p,context,index,replacement,hit[1],hit[2],normal,material)
        battens.entities.erase_entities(part)
      end
      battens.set_attribute(solver::D,'member_count',battens.entities.grep(Sketchup::Group).length)
    end
    0
  end

  def finish_insert_rear_support(solver,roof,root,p,context,index,batten,host,host_plane,normal,material)
    d=solver::D;axis=context[:axis];sign=context[:sign]
    ends=JSON.parse(batten.get_attribute(d,'member_coordinates_json'))
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',90))
    batten_depth=Float(batten.get_attribute(d,'section_mm').last)
    direction=[0.0,0.0,0.0];direction[axis]=sign
    origin=ends.first.dup;origin[2]-=(batten_depth+depth)/(2*normal[2])+2
    denominator=host_plane.first(3).zip(direction).sum{|a,b|a*b}
    raise 'Insert rear support has no actual host upper intersection' unless denominator< -1.0e-8
    distance=-(host_plane.first(3).zip(origin).sum{|a,b|a*b}+host_plane[3])/denominator
    finish=origin.zip(direction).map{|value,step|value+step*distance}
    holder=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(d,'section_id')==context[:section_id]}
    candidates=solver.descendant_member_groups(holder).map(&:last).filter_map do |member|
      next unless member.name.match?(/top chord/i)
      face=RoofJunctionInfill.receiving_side_plane(member,finish)
      divisor=face.first(3).zip(direction).sum{|a,b|a*b};next unless divisor>1.0e-8
      at=-(face.first(3).zip(origin).sum{|a,b|a*b}+face[3])/divisor
      point=origin.zip(direction).map{|value,step|value+step*at}
      next unless at>0 && at<distance && member_contains_point?(member,point)
      [at,member,face,point]
    end
    backing=candidates.max_by(&:first)
    cap=batten.entities.grep(Sketchup::Face).find{|face|face.outer_loop.vertices.all?{|vertex|point=vertex.position.to_a.map(&:to_mm);(host_plane.first(3).zip(point).sum{|a,b|a*b}+host_plane[3]).abs<=1.0e-5}}
    raise 'Insert batten lost its actual host bearing face' unless cap
    last=cap.outer_loop.vertices.map{|vertex|(vertex.position.to_a[axis].to_mm-context[:front])*sign}.min
    spacing=Float(p.fetch('frame_spacing_mm',600))
    unless backing
      first=(ends.first[axis]-context[:front])*sign+Float(p.fetch('member_width_mm',45))
      raise 'Insert batten has an unsupported span beyond the selected support grid' if last-first>spacing+1.0e-6
      return
    end
    first=(backing.last[axis]-context[:front])*sign
    return if last-first<=spacing+1.0e-6
    raise 'Insert rear support misses its actual host top' unless member_contains_point?(host,finish)
    selected=material.respond_to?(:call) ? material.call(width,depth) : material
    selected ||= batten.entities.grep(Sketchup::Face).filter_map{|face|face.material || face.back_material}.first
    across=Geom::Vector3d.new(*normal).cross(Geom::Vector3d.new(*direction)).normalize
    jack=insert_fitted_member(solver,holder,"Insert gable #{index+1} rear jack",[backing.last,finish],width,depth,selected,holder.layer,[backing[2],host_plane],across_hint:across,receivers:[backing[1],host])
    solver.apply_timber_identity(jack,selected)
    jack.set_attribute(d,'insert_gable_index',index);jack.set_attribute(d,'member_role','insert_rear_jack')
    jack.set_attribute(d,'supporting_member_pids_json',[backing[1].persistent_id,host.persistent_id].to_json)
    jack.set_attribute(d,'supported_batten_pid',batten.persistent_id)
    fit_insert_jack_cover_end(solver,roof,jack,normal,front_plane:backing[2])
    [[backing[2],backing[1]],[host_plane,host]].each do |plane,receiver|
      caps=jack.entities.grep(Sketchup::Face).select{|face|face.outer_loop.vertices.all?{|vertex|point=vertex.position.to_a.map(&:to_mm);(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=1.0e-5}}
      raise 'Insert rear support lost its finite receiving cap' if caps.empty? || caps.any?{|face|face.area<=0 || face.outer_loop.vertices.any?{|vertex|!member_contains_point?(receiver,vertex.position.to_a.map(&:to_mm))}}
    end
    raise 'Insert rear support lost its actual batten bearing' unless insert_batten_bearing?(batten,jack,normal)
  end

  def fit_insert_jack_cover_end(solver,roof,part,normal,front_plane:)
    d=solver::D;ends=JSON.parse(part.get_attribute(d,'member_coordinates_json'))
    direction=Geom::Vector3d.new(*ends.last.zip(ends.first).map{|a,b|a-b});direction.normalize!
    alignment=front_plane.first(3).zip(direction.to_a).sum{|a,b|a*b}.abs/Math.sqrt(front_plane.first(3).sum{|value|value*value})
    raise 'Insert rear support needs its actual perpendicular backing side' unless (alignment-1).abs<=1.0e-6
    core=Float(part.get_attribute(d,'nominal_stock_core_length_mm'))
    depth=Float(part.get_attribute(d,'section_mm').first)
    top=ends.first.zip(normal).map{|value,n|value+n*depth/2}
    planes=[]
    roof.entities.grep(Sketchup::Group).select{|group|group.get_attribute(d,'role')=='insert_gable_valley_flashing'}.each do |group|
      group.entities.grep(Sketchup::Face).each do |face|
        polygon=face.outer_loop.vertices.map{|vertex|vertex.position.transform(group.transformation).to_a.map(&:to_mm)}
        member_planes(part).each{|plane|polygon=insert_polygon_clip(polygon,plane.map{|value|-value})}
        next if polygon.length<3
        first=polygon.first
        area=polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(first).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(first).map{|x,y|x-y})).length.to_f/2}
        next unless area>1.0e-6
        level=polygon.map{|point|normal.zip(point.zip(top).map{|a,b|a-b}).sum{|a,b|a*b}}.min
        next unless level< -1.0e-6
        face_normal=face.normal.transform(group.transformation).normalize.to_a
        raise 'Insert rear support meets an unsupported crossing roof cover plane' unless face_normal.zip(normal).sum{|a,b|a*b}.abs>0.999999
        at=polygon.map{|point|direction.to_a.zip(point.zip(ends.first).map{|a,b|a-b}).sum{|a,b|a*b}}.min
        raise 'Insert roof cover reaches the full stock core of its rear support' unless at>core+1.0e-6
        slope=-level/(at-core)
        n=normal.zip(direction.to_a).map{|a,b|a+slope*b}
        point=top.zip(direction.to_a).map{|value,step|value+step*core}
        plane=n+[-n.zip(point).sum{|a,b|a*b}]
        clip_member(part,plane.map{|value|-value});planes<<plane
      end
    end
    across=Geom::Vector3d.new(*normal).cross(direction).normalize.to_a
    width=Float(part.get_attribute(d,'section_mm').last)
    stock=[0.0,core].flat_map do |distance|
      centre=ends.first.zip(direction.to_a).map{|value,step|value+step*distance}
      [-1,1].product([-1,1]).map{|a,b|3.times.map{|i|centre[i]+a*across[i]*width/2+b*normal[i]*depth/2}}
    end
    raise 'Insert roof-cover end bevel changed the full selected stock core' unless stock.all?{|point|member_contains_point?(part,point)}
    raise 'Insert roof-cover end bevel changed its accepted axis ends' unless ends.all?{|point|member_contains_point?(part,point)}
    raise 'Insert rear support cover end is not closed' unless part.manifold?
    part.set_attribute(d,'cover_end_bevel_planes_json',planes.to_json) unless planes.empty?
  end

  def connect_insert_gable(solver,root,fly,p,inward,material,index)
    d=solver::D;width=Float(p.fetch('outrigger_width_mm',45));depth=Float(p.fetch('outrigger_depth_mm',90))
    carriers=fly.entities.grep(Sketchup::Group).select{|part|part.name.start_with?('Carrier verge / fly rafter')}
    context=JSON.parse(root.get_attribute(d,'insert_frame_contexts_json')).fetch(index).transform_keys(&:to_sym)
    host_block=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(d,'section_id')==context[:host_section_id]}
    backing=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(d,'insert_gable_index')==index && group.get_attribute(d,'section_id')==context[:section_id]}
    raise 'Insert outrigger needs its actual host section and own backing' unless host_block && backing
    host_receivers=solver.descendant_member_groups(host_block).map(&:last).select{|part|part.name.match?(/top chord/i)}
    receivers=(host_receivers+solver.descendant_member_groups(backing).map(&:last).select{|part|part.name.match?(/top chord/i)}).uniq
    fly.entities.grep(Sketchup::Group).select{|part|part.name.start_with?('Gable outrigger')}.each do |part|
      outside,_=JSON.parse(part.get_attribute(d,'member_coordinates_json'))
      hits=receivers.filter_map do |receiver|
        ends=JSON.parse(receiver.get_attribute(d,'member_coordinates_json'))
        next unless Math.hypot(ends.last[0]-ends.first[0],ends.last[1]-ends.first[1])>1.0e-6
        dx=ends.last[0]-ends.first[0];dy=ends.last[1]-ends.first[1]
        transverse=(inward[0]*dy-inward[1]*dx).abs>1.0e-6
        plane=if transverse
          RoofJunctionInfill.receiving_side_plane(receiver,outside)
        else
          member_planes(receiver).find do |face|
            face[2]>1.0e-6 && (face[0]/face[2]+context[:host_plane][0]).abs<1.0e-6 &&
              (face[1]/face[2]+context[:host_plane][1]).abs<1.0e-6
          end
        end
        next unless plane
        denominator=plane[0]*inward[0]+plane[1]*inward[1]
        next unless denominator< -1.0e-8
        distance=-(plane.first(3).zip(outside).sum{|a,b|a*b}+plane[3])/denominator
        next unless distance>0
        point=[outside[0]+inward[0]*distance,outside[1]+inward[1]*distance,outside[2]]
        run=(point[context[:axis]]-context[:front])*context[:sign]
        next unless run>=-1.0e-6 && run<=context[:run]+1.0e-6 && member_contains_point?(receiver,point)
        [distance,receiver,plane,point]
      end
      hit=hits.min_by(&:first)
      raise 'Insert outrigger has no actual host top receiver' unless hit
      _,receiver,plane,inside=hit
      outer=carriers.filter_map do |carrier|
        face=RoofJunctionInfill.receiving_side_plane(carrier,inside)
        denominator=face[0]*inward[0]+face[1]*inward[1];next if denominator.abs<1.0e-8
        distance=-(face.first(3).zip(outside).sum{|a,b|a*b}+face[3])/denominator
        point=[outside[0]+inward[0]*distance,outside[1]+inward[1]*distance,outside[2]]
        next unless distance<hit.first && member_contains_point?(carrier,point)
        [distance,face,point,carrier]
      end.max_by(&:first)
      raise 'Insert outrigger has no finite fly side' unless outer
      hint=part.get_attribute(d,'member_across_hint_json');hint=hint && JSON.parse(hint)
      replacement=insert_fitted_member(solver,fly,part.name.sub(' — connections unverified',''),[outer[2],inside],width,depth,material,fly.layer,[outer[1],plane],across_hint:hint && Geom::Vector3d.new(*hint),receivers:[outer[3],receiver])
      replacement.set_attribute(d,'receiving_member',receiver.persistent_id)
      replacement.set_attribute(d,'insert_gable_index',index)
      replacement.set_attribute(d,'member_across_hint_json',hint.to_json) if hint
      replacement.set_attribute(d,'gable_ridge_outrigger',true) if part.get_attribute(d,'gable_ridge_outrigger')
      fly.entities.erase_entities(part)
    end
    carriers.each do |carrier|
      ends=JSON.parse(carrier.get_attribute(d,'member_coordinates_json'))
      polygons=carrier.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}}
      host_receivers.each do |receiver|
        plane=member_planes(receiver).find do |face|
          face[2]>1.0e-6 && (face[0]/face[2]+context[:host_plane][0]).abs<1.0e-6 &&
            (face[1]/face[2]+context[:host_plane][1]).abs<1.0e-6
        end
        next unless plane
        signs=ends.map{|point|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]}
        next unless signs.min< -1.0e-6 && signs.max>1.0e-6
        intersection=polygons
        member_planes(receiver).each do |face|
          break unless intersection
          intersection=insert_panel_clip(intersection,face.map{|value|-value})
        end
        next unless intersection
        clip_member(carrier,plane)
        carrier.set_attribute(d,'insert_host_tail_fit',true)
        carrier.set_attribute(d,'tail_envelope_host_member',receiver.persistent_id)
        polygons=carrier.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}}
      end
    end
    fly.set_attribute(d,'connection_layout','insert_ordinary_side_or_host_top_and_fly_face_butts')
    # Batten ends bear directly on their existing host top courses.
  end

  def connect_full_gable(solver,root,fly,parameters,inward,material)
    d=solver::D
    outriggers=fly.entities.grep(Sketchup::Group).select{|g|g.name.start_with?('Gable outrigger')}
    return if outriggers.empty?
    width=Float(parameters.fetch('outrigger_width_mm',45))
    depth=Float(parameters.fetch('outrigger_depth_mm',90))
    receivers=[]
    collect=lambda do |entities,owner|
      entities.grep(Sketchup::Group).each do |group|
        next if group==fly
        owner_here=group.get_attribute(d,'layout') ? group : owner
        coords=group.get_attribute(d,'member_coordinates_json')
        if coords
          if group.name.match?(/top chord/i) && owner_here&.get_attribute(d,'layout')!='gable_truss'
            receivers<<[group,JSON.parse(coords)]
          end
        else
          collect.call(group.entities,owner_here)
        end
      end
    end
    collect.call(root.entities,nil)
    carriers=fly.entities.grep(Sketchup::Group).select{|part|part.name.start_with?('Carrier verge / fly rafter')}
    connections=outriggers.map do |outrigger|
      outside,finish=JSON.parse(outrigger.get_attribute(d,'member_coordinates_json'))
      hint=outrigger.get_attribute(d,'member_across_hint_json')
      hint=hint && JSON.parse(hint)
      half_depth=hint ? depth/(2*Math.hypot(hint[0],hint[1])) : depth/2
      hit_point=lambda do |plane|
        denominator=plane[0]*inward[0]+plane[1]*inward[1]
        next nil if denominator.abs<1.0e-8
        distance=-(plane.first(3).zip(outside).sum{|a,b|a*b}+plane[3])/denominator
        next nil unless distance>0
        [distance,[outside[0]+inward[0]*distance,outside[1]+inward[1]*distance,outside[2]]]
      end
      hits=receivers.filter_map do |part,(a,b)|
        dx,dy=b[0]-a[0],b[1]-a[1]
        determinant=inward[0]*dy-inward[1]*dx
        next if determinant.abs<1.0e-8
        ax,ay=a[0]-outside[0],a[1]-outside[1]
        fraction=(ax*inward[1]-ay*inward[0])/determinant
        next unless fraction.between?(0,1)
        run=Math.hypot(dx,dy);slope=(b[2]-a[2])/run
        section=part.get_attribute(d,'section_mm')
        top=a[2]+fraction*(b[2]-a[2])+Float(section[0])*Math.sqrt(1+slope*slope)/2.0
        next unless (top-(outside[2]+half_depth)).abs<0.5
        plane=RoofJunctionInfill.receiving_side_plane(part,outside)
        hit=hit_point.call(plane)
        next unless hit && member_contains_point?(part,hit.last)
        [hit.first,part,plane,hit.last]
      end
      hit=hits.min_by(&:first)
      raise "Full gable outrigger has no receiving truss: #{outrigger.name}" unless hit
      distance,receiver,inside_plane,inside=hit
      outer_hits=carriers.filter_map do |carrier|
        plane=RoofJunctionInfill.receiving_side_plane(carrier,inside)
        crossing=hit_point.call(plane)
        next unless crossing && crossing.first<distance && member_contains_point?(carrier,crossing.last)
        [crossing.first,plane,crossing.last]
      end
      outer=outer_hits.max_by(&:first)
      raise "Full gable outrigger has no finite fly side: #{outrigger.name}" unless outer
      replacement=solver.member(fly,outrigger.name.sub(' — connections unverified',''),[outer.last,inside],width,depth,material,fly.layer,hint && Geom::Vector3d.new(*hint))
      raise 'Full gable outrigger could not connect its two receiving faces' unless replacement
      clip_member(replacement,outer[1]);clip_member(replacement,inside_plane)
      replacement.set_attribute(d,'receiving_member',receiver.persistent_id) if receiver.respond_to?(:persistent_id)
      replacement.set_attribute(d,'member_across_hint_json',hint.to_json) if hint
      replacement.set_attribute(d,'gable_ridge_outrigger',true) if outrigger.get_attribute(d,'gable_ridge_outrigger')
      fly.entities.erase_entities(outrigger)
      receiver
    end
    fly.set_attribute(d,'full_gable_backing_member_count',0)
    fly.set_attribute(d,'full_gable_receiving_member_count',connections.uniq.length)
    fly.set_attribute(d,'connection_layout','ordinary_truss_and_fly_face_butts')

  end

  def profile_full_gable_ridge(solver,fly)
    d=solver::D
    ridges=fly.entities.grep(Sketchup::Group).select{|part|part.get_attribute(d,'gable_ridge_outrigger')}
    return if ridges.empty?
    planes=fly.entities.grep(Sketchup::Group).filter_map do |carrier|
      next unless carrier.name.start_with?('Carrier verge / fly rafter')
      a,b=JSON.parse(carrier.get_attribute(d,'member_coordinates_json'))
      direction=b.zip(a).map{|x,y|x-y};length=Math.sqrt(direction.sum{|value|value*value})
      member_planes(carrier).find{|plane|plane[2]>1.0e-6 && plane.first(3).zip(direction).sum{|x,y|x*y}.abs/length<1.0e-6}
    end.uniq
    raise 'Ridge outrigger needs both actual fly roof planes' if planes.length<2
    ridges.each do |part|
      ends=JSON.parse(part.get_attribute(d,'member_coordinates_json'))
      depth,width=part.get_attribute(d,'section_mm')
      dx=ends.last[0]-ends.first[0];dy=ends.last[1]-ends.first[1];run=Math.hypot(dx,dy)
      across=[-dy/run,dx/run]
      minimum=ends.flat_map do |point|
        [-width/2.0,width/2.0].map do |offset|
          x=point[0]+across[0]*offset;y=point[1]+across[1]*offset
          top=[point[2]+depth/2.0,*planes.map{|plane|-(plane[0]*x+plane[1]*y+plane[3])/plane[2]}].min
          top-(point[2]-depth/2.0)
        end
      end.min
      unless minimum>1.0e-6 && planes.all?{|plane|ends.all?{|point|plane.first(3).zip(point).sum{|x,y|x*y}+plane[3]<=1.0e-6}}
        raise 'Ridge profile cannot retain its stock width and axis beneath the roof planes'
      end
      planes.each{|plane|clip_member(part,plane.map{|value|-value})}
      part.set_attribute(d,'profile','ridge_upper_bevel')
      part.set_attribute(d,'stock_section_mm',[depth,width])
      part.set_attribute(d,'ridge_profile_minimum_depth_mm',minimum)
    end
  end

  def finish_full_gable_ridge_profiles(solver,root)
    root.entities.grep(Sketchup::Group).each do |fly|
      profile_full_gable_ridge(solver,fly) if fly.get_attribute(solver::D,'role')=='gable_verge_support'
    end
  end

  def insert_cladding_complete?(panel,dictionary)
    return true if panel.manifold?
    stored=panel.get_attribute(dictionary,'insert_gable_pristine_polygons_json')
    return false unless stored && panel.entities.grep(Sketchup::Face).empty?
    begin
      pristine=JSON.parse(stored)
    rescue JSON::ParserError,TypeError
      return false
    end
    return false unless pristine.is_a?(Array) && pristine.length>=4 && pristine.all?{|face|face.is_a?(Array) && face.length>=3 && face.all?{|point|point.is_a?(Array) && point.length==3 && point.all?{|value|value.is_a?(Numeric) && value.finite?}}}
    bounds=insert_panel_planes(pristine)
    pieces=panel.entities.grep(Sketchup::Group)
    return false if pieces.empty? || bounds.length<4
    pieces.all? do |piece|
      next false unless piece.manifold? && piece.volume>0 && piece.entities.grep(Sketchup::Group).empty?
      polygons=piece.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.transform(piece.transformation).to_a.map(&:to_mm)}}
      planes=insert_panel_planes(polygons);points=polygons.flatten(1)
      planes.length>=4 && points.all?{|point|(bounds+planes).all?{|plane|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]<=1.0e-6}}
    end
  end

  def finish_insert_gable_cladding(solver,roof,root,parameters)
    d=solver::D;stored_planes=root.get_attribute(d,'insert_host_planes_json');return unless stored_planes
    planes=JSON.parse(stored_planes)
    roof.entities.grep(Sketchup::Group).each do |panel|
      next unless panel.get_attribute(d,'role')=='insert_gable_cladding'
      index=panel.get_attribute(d,'insert_gable_index');host=planes[index];next unless host
      saved=panel.get_attribute(d,'insert_gable_pristine_polygons_json')
      pristine=saved ? JSON.parse(saved) : panel.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a.map(&:to_mm)}}
      raise 'Insert cladding needs its original finite panel prism' if pristine.empty?
      material=nil
      LayerSections.leaves([panel]){|leaf,_|material ||= leaf.entities.grep(Sketchup::Face).filter_map{|face|face.material || face.back_material}.first}
      transformed=4.times.map do |i|
        point=[0.0,0.0,0.0];point[i-1]=1 if i>0
        world=Geom::Point3d.new(point.map(&:mm)).transform(panel.transformation).to_a.map(&:to_mm)
        host.first(3).zip(world).sum{|a,b|a*b}+host[3]
      end
      local_plane=transformed.drop(1).map{|value|value-transformed.first}+[transformed.first]
      clipped=insert_panel_clip(pristine,local_plane.map{|value|-value})
      raise 'Insert cladding has no area above its actual host roof' unless clipped
      pieces=[clipped];tools=[]
      collect=lambda do |entities,transform,owned|
        entities.grep(Sketchup::Group).each do |group|
          own=group.get_attribute(d,'insert_gable_index');eligible=owned || own==index
          next_transform=transform*group.transformation
          if group.get_attribute(d,'member_coordinates_json')
            if eligible
              polygons=group.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.transform(next_transform).to_a.map(&:to_mm)}}
              tools<<insert_panel_planes(polygons)
            end
          else
            collect.call(group.entities,next_transform,eligible)
          end
        end
      end
      collect.call(root.entities,panel.transformation.inverse*root.transformation,false)
      roof.entities.grep(Sketchup::Group).select{|group|group.get_attribute(d,'role')=='roof_battens'}.each do |battens|
        collect.call(battens.entities,panel.transformation.inverse*battens.transformation,false)
      end
      tools.each{|tool|pieces=pieces.flat_map{|piece|insert_panel_difference(piece,tool)}}
      raise 'Insert framing leaves no finite cladding panel' if pieces.empty?
      panel.entities.clear!
      pieces.each_with_index do |polygons,i|
        piece=panel.entities.add_group;piece.name="Insert cladding finite piece #{i+1}";piece.layer=panel.layer
        points=polygons.flatten(1);centre=Geom::Point3d.new(3.times.map{|axis|(points.sum{|point|point[axis]}/points.length).mm})
        polygons.each do |polygon|
          face=piece.entities.add_face(polygon.map{|point|Geom::Point3d.new(point.map(&:mm))})
          raise 'Insert cladding finite face could not be rebuilt' unless face
          face.reverse! if face.normal.dot(centre-face.vertices.first.position)>0
          face.material=material;face.back_material=material
          face.edges.each{|edge|edge.hidden=true}
        end
        raise 'Insert cladding finite piece is not a closed solid' unless piece.manifold?
      end
      panel.set_attribute(d,'insert_gable_pristine_polygons_json',pristine.to_json)
      panel.set_attribute(d,'framing_opening_member_count',tools.length)
    end
  end

  def insert_panel_planes(polygons)
    points=polygons.flatten(1);centre=3.times.map{|i|points.sum{|point|point[i]}/points.length}
    polygons.filter_map do |polygon|
      a=polygon.first
      normal=polygon.drop(1).each_cons(2).filter_map do |b,c|
        u=b.zip(a).map{|x,y|x-y};v=c.zip(a).map{|x,y|x-y}
        n=[u[1]*v[2]-u[2]*v[1],u[2]*v[0]-u[0]*v[2],u[0]*v[1]-u[1]*v[0]]
        length=Math.sqrt(n.sum{|value|value*value});n.map{|value|value/length} if length>1.0e-6
      end.first
      next unless normal
      normal=normal.map{|value|-value} if normal.zip(centre.zip(a).map{|x,y|x-y}).sum{|x,y|x*y}>0
      normal+[-normal.zip(a).sum{|x,y|x*y}]
    end.uniq
  end

  def insert_panel_clip(polygons,plane)
    signed=->(point){plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]}
    values=polygons.flatten(1).map{|point|signed.call(point)}
    return polygons if values.min>=-1.0e-6
    return nil if values.max<=1.0e-6
    cuts=[]
    faces=polygons.filter_map do |polygon|
      clipped=[]
      polygon.each_with_index do |a,index|
        b=polygon[(index+1)%polygon.length];sa=signed.call(a);sb=signed.call(b)
        clipped<<a if sa>=-1.0e-6
        cuts<<a if sa.abs<=1.0e-6
        if (sa>1.0e-6 && sb< -1.0e-6)||(sa< -1.0e-6 && sb>1.0e-6)
          fraction=sa/(sa-sb);point=a.zip(b).map{|x,y|x+(y-x)*fraction}
          clipped<<point;cuts<<point
        end
      end
      clipped=clipped.uniq
      clipped if clipped.length>=3
    end
    unique=[]
    cuts.each{|point|unique<<point unless unique.any?{|old|old.zip(point).sum{|a,b|(a-b)**2}<1.0e-12}}
    return nil if unique.length<3
    centre=3.times.map{|i|unique.sum{|point|point[i]}/unique.length}
    normal=Geom::Vector3d.new(*plane.first(3));reference=normal.parallel?(Geom::Vector3d.new(0,0,1)) ? Geom::Vector3d.new(1,0,0) : Geom::Vector3d.new(0,0,1)
    u=normal.cross(reference).normalize;v=normal.cross(u).normalize
    faces<<unique.sort_by do |point|
      delta=point.zip(centre).map{|a,b|a-b};Math.atan2(delta.zip(v.to_a).sum{|a,b|a*b},delta.zip(u.to_a).sum{|a,b|a*b})
    end
    faces
  end

  def insert_panel_difference(polygons,planes)
    pieces=[];inside=polygons
    planes.each do |plane|
      break unless inside
      outside=insert_panel_clip(inside,plane);pieces<<outside if outside
      inside=insert_panel_clip(inside,plane.map{|value|-value})
    end
    pieces
  end

  def finish_full_gable_cladding(solver,roof,root,parameters)
    d=solver::D
    selected=Array(parameters['gable_edges']).map(&:to_i)
    roof.entities.grep(Sketchup::Group).each do |panel|
      next unless panel.get_attribute(d,'role')=='gable_cladding'
      index=panel.get_attribute(d,'perimeter_edge_index');next unless selected.include?(index)
      stored=panel.get_attribute(d,'full_gable_pristine_sections_json')
      fly=root.entities.grep(Sketchup::Group).find{|group|group.get_attribute(d,'role')=='gable_verge_support' && group.get_attribute(d,'perimeter_edge_index')==index}
      outriggers=fly ? fly.entities.grep(Sketchup::Group).select{|part|part.name.start_with?('Gable outrigger')} : []
      next if !stored && outriggers.empty?
      first,second=parameters['perimeter_mm'].values_at(index,(index+1)%parameters['perimeter_mm'].length)
      dx=second[0]-first[0];dy=second[1]-first[1];length=Math.hypot(dx,dy)
      normal=Geom::Vector3d.new(-dy/length,dx/length,0)
      basis=Geom::Transformation.axes(Geom::Point3d.new(second[0].mm,second[1].mm,0),Geom::Vector3d.new(-dx/length,-dy/length,0),Geom::Vector3d.new(0,0,1),normal)
      inverse=basis.inverse
      depths=[];material=nil
      LayerSections.leaves([panel],inverse) do |leaf,transform|
        leaf.entities.grep(Sketchup::Face).each do |face|
          material ||= face.material || face.back_material
          depths.concat(face.outer_loop.vertices.map{|vertex|vertex.position.transform(transform).z.to_mm})
        end
      end
      low,high=depths.minmax
      raise 'Full gable cladding has no finite panel thickness' unless low && high-low>0.001
      midpoint=(low+high)/2
      pristine=stored ? JSON.parse(stored) : LayerSections.at([panel],midpoint,inverse)
      transform=inverse*root.transformation*(fly ? fly.transformation : Geom::Transformation.new)
      sections=outriggers.flat_map do |part|
        ends=JSON.parse(part.get_attribute(d,'member_coordinates_json')).map{|point|Geom::Point3d.new(point.map(&:mm)).transform(transform*part.transformation).to_a.map(&:to_mm)}
        unless 2.times.all?{|axis|(ends.last[axis]-ends.first[axis]).abs<=1.0e-6} && ends.map(&:last).min<=low && ends.map(&:last).max>=high
          raise 'Full gable cladding opening needs its actual through-member sweep'
        end
        LayerSections.at([part],midpoint,transform)
      end
      clear=FloorOutline.subtract(pristine,sections)
      raise 'Full gable framing leaves no cladding panel' if clear.empty?
      replacement=FloorOutline.solid(roof,panel.name,panel.layer.name,clear,low,high,material)
      replacement.transformation=basis
      (panel.attribute_dictionaries || []).each do |dictionary|
        dictionary.each_pair{|key,value|replacement.set_attribute(dictionary.name,key,value)}
      end
      replacement.set_attribute(d,'full_gable_pristine_sections_json',pristine.to_json)
      replacement.set_attribute(d,'framing_opening_count',outriggers.length)
      roof.entities.erase_entities(panel)
    end
  end

  # Section boundary and valley heel cuts leave the approved general builders unchanged.
  def clip_member(part,plane,allow_empty: false)
    return unless part && part.valid?
    signed=->(p){plane[0]*p[0]+plane[1]*p[1]+plane[2]*p[2]+plane[3]}
    original=part.entities.grep(Sketchup::Face)
    polygons=original.map{|face|face.outer_loop.vertices.map{|v|v.position.to_a.map(&:to_mm)}}
    return true if polygons.flatten(1).all?{|p|signed.call(p)>=-1.0e-6}
    material=original.first&.material
    intersections=[]
    clipped=polygons.filter_map do |polygon|
      output=[]
      polygon.each_with_index do |a,index|
        b=polygon[(index+1)%polygon.length]
        sa,sb=signed.call(a),signed.call(b)
        intersections<<a if sa.abs<=1.0e-6
        output<<a if sa>=-1.0e-6
        if (sa>1.0e-6&&sb< -1.0e-6)||(sa< -1.0e-6&&sb>1.0e-6)
          fraction=sa/(sa-sb)
          point=a.zip(b).map{|x,y|x+(y-x)*fraction}
          output<<point;intersections<<point
        end
      end
      output if output.length>=3
    end
    native_plane=plane.first(3)+[plane[3].mm]
    empty=clipped.empty? || clipped.flatten(1).all? do |p|
      point=Geom::Point3d.new(p.map(&:mm))
      point==point.project_to_plane(native_plane)
    end
    return false if empty && allow_empty
    raise 'Valley chord lost its entire section during heel cut' if empty
    # Share native-coincident vertices across the cut faces and cap.
    vertices=[]
    canonical=->(p) do
      point=Geom::Point3d.new(p.map(&:mm))
      existing=vertices.find{|candidate|candidate[0]==point}
      existing ? existing[1] : (vertices<<[point,p];p)
    end
    clipped=clipped.filter_map do |polygon|
      polygon=polygon.map{|p|canonical.call(p)}.uniq
      polygon if polygon.length>=3
    end
    return false if clipped.empty? && allow_empty
    raise 'Valley chord lost its entire section during heel cut' if clipped.empty?
    cap=intersections.map{|p|canonical.call(p)}.uniq
    if cap.length>=3
      centre=3.times.map{|i|cap.sum{|p|p[i]}/cap.length}
      normal=Geom::Vector3d.new(*plane.first(3));normal.normalize!
      basis=normal.cross(normal.z.abs<0.9 ? Z_AXIS : X_AXIS);basis.normalize!
      other=normal.cross(basis)
      cap.sort_by! do |p|
        relative=Geom::Vector3d.new(*p.zip(centre).map{|x,y|x-y})
        Math.atan2(relative.dot(other),relative.dot(basis))
      end
      clipped<<cap.reverse
    end
    part.entities.clear!
    clipped.each do |polygon|
      face=part.entities.add_face(polygon.map{|p|Geom::Point3d.new(p.map(&:mm))})
      raise 'Valley heel cut could not close a face' unless face
      face.material=material;face.back_material=material
    end
    raise 'Valley heel cut is not a closed solid' unless part.manifold?
    coordinates=JSON.parse(part.get_attribute('solid_building_group_build','member_coordinates_json'))
    direction=coordinates[1].zip(coordinates[0]).map{|b,a|b-a}
    length=Math.sqrt(direction.sum{|v|v*v})
    direction.map!{|v|v/length}
    projections=clipped.flatten(1).map{|p|p.zip(coordinates[0],direction).sum{|v,a,u|(v-a)*u}}
    shortened=projections.minmax.map{|distance|coordinates[0].zip(direction).map{|a,u|a+u*distance}}
    part.set_attribute('solid_building_group_build','member_coordinates_json',shortened.to_json)
    part.set_attribute('solid_building_group_build','length_mm',projections.max-projections.min)
    part.set_attribute('solid_building_group_build','end_cut','mitred_to_receiving_roof')
    true
  end
end

end
