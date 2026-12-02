module SolidBuildingGroupBuild
  # Internal hip infill fitted to the existing receiving frames.
  module RoofJunctionInfill
    extend self
    D = Generators::DICTIONARY

  def solver
    SolidBuildingGroupBuild::CompoundRoofFraming
  end

  def parts(group)
    solver.descendant_member_groups(group).map(&:last)
  end

  def coords(part)
    JSON.parse(part.get_attribute(D, 'member_coordinates_json'))
  end

  def line_plane(edge, inside, half_width)
    a, b = edge
    dx, dy = b[0] - a[0], b[1] - a[1]
    length = Math.hypot(dx, dy)
    normal = [-dy / length, dx / length, 0.0]
    normal.map! { |v| -v } if normal[0] * (inside[0] - a[0]) + normal[1] * (inside[1] - a[1]) < 0
    normal + [-normal[0] * a[0] - normal[1] * a[1] - half_width]
  end

  def cut(group, plane)
    parts(group).each do |part|
      part.make_unique
      next if SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(part, plane, allow_empty: true)
      part.erase!
    end
    parts(group).length
  end

  def soffit_plane(part)
    a, b = coords(part)
    dx, dy = b[0] - a[0], b[1] - a[1]
    length = Math.hypot(dx, dy)
    slope = (b[2] - a[2]) / length
    depth = part.get_attribute(D, 'section_mm').first
    half = depth * Math.sqrt(1 + slope * slope) / 2
    [slope * dx / length, slope * dy / length, -1.0,
      a[2] - slope * (dx * a[0] + dy * a[1]) / length - half]
  end

  def unit(vector)
    length = Math.sqrt(vector.sum { |v| v * v })
    vector.map { |v| v / length } if length > 1.0e-8
  end

  def intersect(a, b, c, e)
    dx, dy = b[0] - a[0], b[1] - a[1]
    ex, ey = e[0] - c[0], e[1] - c[1]
    cross = dx * ey - dy * ex
    return if cross.abs < 1.0e-8
    ax, ay = c[0] - a[0], c[1] - a[1]
    [(ax * ey - ay * ex) / cross, (ax * dy - ay * dx) / cross]
  end

  def segment_distance(q, a, b)
    delta = b.zip(a).map { |v, w| v - w }
    length2 = delta.sum { |v| v * v }
    return SolidBuildingGroupBuild::CompoundRoofFraming.distance_3d(q, a) if length2 < 1.0e-8
    t = q.zip(a, delta).sum { |v, w, d| (v - w) * d } / length2
    t = [[t, 0].max, 1].min
    Math.sqrt(q.zip(a, delta).sum { |v, w, d| (v - w - t * d)**2 })
  end

  def classify(rows, primary, p)
    f = SolidBuildingGroupBuild::CompoundRoofFraming
    drop = Float(p.fetch('truss_chord_depth_mm', 90)) / (2 * Math.cos(p['pitch_degrees'].degrees)) + f.roof_frame_seating_mm(p)
    rows.map do |row|
      a, b = [row[:first], row[:last]].map { |x, y, z| [x, y, z - drop] }
      covered = primary.select do |member|
        [a, b].all? { |q| segment_distance(q, *member[:axis]) < 0.1 }
      end
      underneath = primary.filter_map do |member|
        hit = intersect(a, b, *member[:axis])
        next unless hit && hit[0].between?(0, 1) && hit[1].between?(0, 1)
        q, lower = f.interpolate(a, b, hit[0]), f.interpolate(*member[:axis], hit[1])
        difference = q[2] - lower[2]
        next unless difference > 0.1
        first, last = member[:axis]
        dx, dy = last[0] - first[0], last[1] - first[1]
        run = Math.hypot(dx, dy)
        next unless run > 1
        gx, gy = (last[2] - first[2]) * dx / run**2, (last[2] - first[2]) * dy / run**2
        plane = [gx, gy, first[2] - gx * first[0] - gy * first[1]]
        {member: member[:name], truss: member[:truss], at: q.first(2),
          axis_separation_mm: difference.round(3), proposed_underlay_axis_plane: plane}
      end
      row.merge(state: covered.empty? ? (underneath.empty? ? 'unresolved_receiver' : 'overlying_primary_frame') : 'already_framed',
        covered_by: covered.map { |m| [m[:truss], m[:name]] }, underlying_intersections: underneath)
    end
  end

  def plan_rows(p, net)
    f = SolidBuildingGroupBuild::CompoundRoofFraming
    cr = SolidBuildingGroupBuild::CompoundRoof
    perimeter = f.perimeter_points(p)
    polygon = perimeter.map { |v| v.to_a.map(&:to_mm) }
    base = polygon.first[2]
    inactive = Array(p['abutment_edges']) + Array(p['gable_edges'])
    tangent = Math.tan(p['pitch_degrees'].degrees)
    spacing = Float(p.fetch('frame_spacing_mm', 600.0))
    half_width = Float(p.fetch('member_width_mm', 45.0)) / 2
    rows = []
    net.fetch('hip').each_with_index do |edge, index|
      eave, peak = edge.sort_by { |q| q[2] }
      next unless (eave[2] - base).abs < 5
      corner = polygon.each_index.min_by { |i| f.distance_3d(polygon[i], eave) }
      next unless f.distance_3d(polygon[corner], eave) < 5
      [polygon[(corner - 1) % polygon.length], polygon[(corner + 1) % polygon.length]].each_with_index do |neighbour, side|
        dx, dy = neighbour[0] - eave[0], neighbour[1] - eave[1]
        length = Math.hypot(dx, dy)
        next if length < 1
        direction = [dx / length, dy / length]
        projection = (peak[0] - eave[0]) * direction[0] + (peak[1] - eave[1]) * direction[1]
        next unless projection > spacing
        stations = f.station_distances(projection, spacing, spacing / 2)
        stations.each do |distance|
          start = f.interpolate(eave, peak, distance / projection)
          virtual = [eave[0] + direction[0] * distance, eave[1] + direction[1] * distance]
          vx, vy = virtual[0] - start[0], virtual[1] - start[1]
          run = Math.hypot(vx, vy)
          next if run < 1
          hit = f.section_boundary(start, [vx / run, vy / run], net, 1.0)
          next unless hit
          finish = hit[:point]
          next unless [0.0, 0.25, 0.5, 0.75, 1.0].all? do |t|
            q = f.interpolate(start, finish, t)
            (base + cr.roof_height_mm(q[0], q[1], perimeter, inactive) * tangent - q[2]).abs < 0.1
          end
          receiver = net.fetch(hit[:role]).find do |segment|
            f.point_segment_distance_2d(finish, *segment) < 0.1
          end
          rows << {hip: edge, receiver: receiver, receiver_role: hit[:role], first: start, last: finish, field: [index, side]} if receiver
        end
      end
    end
    rows
  end

  def receiving_side_plane(part,source)
      f=solver
      a,b=coords(part)
      dx,dy=b[0]-a[0],b[1]-a[1]; run=Math.hypot(dx,dy)
      perp=[-dy/run,dx/run]; middle=f.interpolate(a,b,0.5)
      sign=source.zip(middle).first(2).zip(perp).sum { |(v,w),u|(v-w)*u }<0 ? -1 : 1
      toward=perp.map { |v|v*sign }
      along=Geom::Vector3d.new(*b.zip(a).map { |v,w|v-w }); along.normalize!
      face=part.entities.grep(Sketchup::Face).select do |item|
        item.normal.dot(along).abs<0.001 && (item.normal.x*toward[0]+item.normal.y*toward[1]).abs>0.7
      end.max_by do |item|
        q=item.outer_loop.vertices.map { |v|v.position.to_a.map(&:to_mm) }.transpose.map { |v|v.sum/v.length }
        (q[0]-middle[0])*toward[0]+(q[1]-middle[1])*toward[1]
      end
      raise 'No real receiving side face' unless face
      plane=face.plane; plane=[*plane.first(3),plane[3].to_mm]
      reference=[source[0],source[1],middle[2]]
      signed=plane.first(3).zip(reference).sum { |v,w|v*w }+plane[3]
      signed<0 ? plane.map { |v|-v } : plane
  end

  def finish_incoming_transitions(frame,p,material)
    f=SolidBuildingGroupBuild::CompoundRoofFraming
    width=Float(p.fetch('member_width_mm',45)); depth=Float(p.fetch('truss_chord_depth_mm',90)); web=Float(p.fetch('web_depth_mm',90))
    receivers=frame.entities.grep(Sketchup::Group).select { |g|g.get_attribute(D,'layout')=='internal_cutoff_creeper' }.map do |g|
      parts=parts(g)
      {group:g,top:parts.find { |part|part.name=='Saddle top chord' },bottom:parts.find { |part|part.name=='Saddle bottom chord' }}
    end

    report=[]
    frame.entities.grep(Sketchup::Group).select { |g|g.get_attribute(D,'layout')=='high_hip_transition_truss' }.each do |g|
      parts=parts(g)
      left=parts.find { |part|part.name=='Top chord left' }; right=parts.find { |part|part.name=='Top chord right' }; bottom=parts.find { |part|part.name=='Bottom chord' }
      next unless left && right && bottom
      lt,peak=coords(left); _peak,rt=coords(right)
      lb,rb=coords(bottom)
      original_webs=parts.select { |part|part.name.start_with?('Web ') }.map { |part|[part.name,coords(part)] }
      bottom_nodes=original_webs.flat_map(&:last).select { |q|(q[2]-lb[2]).abs<0.1 }.uniq
      cuts=[lt,rt].map do |outer|
        receivers.filter_map do |receiver|
          a,b=coords(receiver[:top]); hit=intersect(peak,outer,a,b)
          next unless hit && hit[0]>0.001 && hit[0]<=1.001 && hit[1].between?(-0.001,1.001)
          incoming=f.interpolate(peak,outer,hit[0]); receiving=f.interpolate(a,b,hit[1])
          next unless (incoming[2]-receiving[2]).abs<0.1
          receiver.merge(t:hit[0],u:hit[1])
        end.min_by { |v|v[:t] }
      end
      next unless cuts.any?
      top_points=[lt,rt]; bottom_points=[lb,rb]
      planes=cuts.each_with_index.map do |receiver,i|
        next unless receiver
        outer=top_points[i]; delta=outer.zip(peak).map { |v,w|v-w }
        top_plane=receiving_side_plane(receiver[:top],peak)
        denom=top_plane.first(3).zip(delta).sum { |v,w|v*w }
        t=-(top_plane.first(3).zip(peak).sum { |v,w|v*w }+top_plane[3])/denom
        top_points[i]=f.interpolate(peak,outer,t)
        a,b=coords(receiver[:bottom]); q=f.interpolate(a,b,receiver[:u])
        lower_plane=receiving_side_plane(receiver[:bottom],peak)
        t=-(lower_plane[0]*peak[0]+lower_plane[1]*peak[1]+lower_plane[2]*q[2]+lower_plane[3])/(lower_plane[0]*delta[0]+lower_plane[1]*delta[1])
        bottom_points[i]=[peak[0]+delta[0]*t,peak[1]+delta[1]*t,q[2]]
        {top:top_plane,bottom:lower_plane,receiver:receiver[:group].name}
      end
      g.entities.erase_entities(parts)
      emit=->(name,coords,size,kind) do
        coords=Marshal.load(Marshal.dump(coords))
        planes.each_with_index do |cut,i|
          next unless cut
          endpoint=(name=='Top chord left' ? (i==0 ? 0 : nil) : name=='Top chord right' ? (i==1 ? 1 : nil) : name=='Bottom chord' ? i : nil)
          next unless endpoint
          other=coords[1-endpoint]; direction=unit(coords[endpoint].zip(other).map { |v,w|v-w })
          coords[endpoint]=coords[endpoint].zip(direction).map { |v,w|v+w*depth*2 }
        end
        part=f.member(g,name,coords,width,size,material,g.layer)
        planes.compact.each { |cut|SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(part,cut.fetch(kind)) }
        part
      end
      emit.call('Top chord left',[top_points[0],peak],depth,:top)
      emit.call('Top chord right',[peak,top_points[1]],depth,:top)
      axis=rb.zip(lb).map { |v,w|v-w }; run2=axis.first(2).sum { |v|v*v }
      station=->(q){q.zip(lb,axis).first(2).sum { |v,w,u|(v-w)*u }/run2}
      anchors=planes.each_with_index.map do |cut,i|
        next unless cut
        ending=station.call(bottom_points[i])
        candidates=bottom_nodes.select do |q|
          pos=station.call(q)
          i==0 ? pos>ending && f.distance_3d(q,bottom_points[i])>depth : pos<ending && f.distance_3d(q,bottom_points[i])>depth
        end
        raise 'Cut-off end has no retained panel node' if candidates.empty?
        i==0 ? candidates.min_by { |q|station.call(q) } : candidates.max_by { |q|station.call(q) }
      end
      line=[bottom_points[0],anchors[0],anchors[1],bottom_points[1]].compact
      line=line.uniq.sort_by { |q|station.call(q) }
      line.each_cons(2).with_index do |(first,last),i|
        name=(first[2]-last[2]).abs<0.1 ? 'Bottom chord' : "Cut-off bottom chord #{i+1}"
        coords=[first,last].map(&:dup)
        first_end=first==bottom_points[0] ? planes[0] : nil; last_end=last==bottom_points[1] ? planes[1] : nil
        [[0,first_end],[1,last_end]].each do |endpoint,cut|
          next unless cut
          direction=unit(coords[endpoint].zip(coords[1-endpoint]).map { |v,w|v-w })
          coords[endpoint]=coords[endpoint].zip(direction).map { |v,w|v+w*depth*2 }
        end
        part=f.member(g,name,coords,width,depth,material,g.layer)
        [first_end,last_end].compact.each { |cut|SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(part,cut[:bottom]) }
      end
      original_webs.each do |name,points|
        part=f.member(g,name,points,width,web,material,g.layer)
        planes.compact.each do |cut|
          next if SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(part,cut[:top],allow_empty:true)
          part.erase!; break
        end
      end
      planes.each_with_index do |cut,i|
        next unless cut
        post=emit.call("Cut-off end web #{i+1}",[bottom_points[i],top_points[i]],web,:top)
        hips=parts(frame).select do |part|
          part.name=='Hip top chord' && f.point_segment_distance_2d(top_points[i],*coords(part))<=width
        end
        hips.each do |hip|
          SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(post,soffit_plane(hip))
          chord=parts(g).find { |part|part.name==(i==0 ? 'Top chord left' : 'Top chord right') }
          SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(chord,receiving_side_plane(hip,peak))
        end
        direction=unit([peak[0]-top_points[i][0],peak[1]-top_points[i][1],0])
        shift=[cut[:top],cut[:bottom]].map do |plane|
          denominator=plane.first(3).zip(direction).sum { |v,w|v*w }
          raise 'Receiving post has no inward clearance direction' if denominator<=0
          minimum=post.entities.grep(Sketchup::Face).flat_map(&:vertices).map do |vertex|
            plane.first(3).zip(vertex.position.to_a.map(&:to_mm)).sum { |v,w|v*w }+plane[3]
          end.min
          [-minimum/denominator,0].max
        end.max
        if shift>0.000001
          delta=direction.map { |v|v*shift }
          post.entities.transform_entities(Geom::Transformation.translation(delta.map(&:mm)),post.entities.to_a)
          points=coords(post).map { |q|q.zip(delta).map { |v,w|v+w } }
          post.set_attribute(D,'member_coordinates_json',points.to_json)
        end
      end
      report<<{incoming:g.name,ends:planes.map { |v|v && v[:receiver] },members_closed:parts(g).all?(&:manifold?)}
    end
    report
  end



  def shape(part)
    vertices = part.entities.grep(Sketchup::Face).flat_map(&:vertices).uniq.map { |v| v.position.to_a.map(&:to_mm) }
    normals = part.entities.grep(Sketchup::Face).map { |face| face.normal.to_a }
    directions = part.entities.grep(Sketchup::Edge).filter_map do |edge|
      unit(edge.end.position.to_a.zip(edge.start.position.to_a).map { |b, a| b - a })
    end.uniq do |v|
      sign = v.find { |x| x.abs > 1.0e-8 }.negative? ? -1 : 1
      v.map { |x| (x * sign).round(6) }
    end
    {vertices: vertices, normals: normals, directions: directions,
      min: 3.times.map { |i| vertices.map { |v| v[i] }.min },
      max: 3.times.map { |i| vertices.map { |v| v[i] }.max }}
  end

  def penetration(first, second)
    return if 3.times.any? { |i| [first[:max][i], second[:max][i]].min - [first[:min][i], second[:min][i]].max <= 0.1 }
    axes = first[:normals] + second[:normals]
    first[:directions].each do |a|
      second[:directions].each do |b|
        axis = unit([a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]])
        axes << axis if axis
      end
    end
    minimum = Float::INFINITY
    axes.each do |axis|
      ranges = [first, second].map do |record|
        record[:vertices].map { |q| q.zip(axis).sum { |x, n| x * n } }.minmax
      end
      overlap = [ranges[0][1], ranges[1][1]].min - [ranges[0][0], ranges[1][0]].max
      return if overlap <= 0.1
      minimum = overlap if overlap < minimum
    end
    minimum
  end

  def plane_contact(part, support, plane)
    normal = Geom::Vector3d.new(*plane.first(3)); normal.normalize!
    u = normal.cross(normal.z.abs < 0.9 ? Z_AXIS : X_AXIS); u.normalize!
    v = normal.cross(u)
    faces = ->(member) do
      member.entities.grep(Sketchup::Face).filter_map do |face|
        points = face.outer_loop.vertices.map { |vertex| vertex.position.to_a.map(&:to_mm) }
        next unless points.all? { |q| (plane.first(3).zip(q).sum { |a,b|a*b } + plane[3]).abs < 0.001 }
        polygon=points.map { |q| [q.zip(u.to_a).sum { |a,b|a*b }, q.zip(v.to_a).sum { |a,b|a*b }] }
        area=SolidBuildingGroupBuild::FloorOutline.area(polygon)
        next if area.abs<0.001
        area<0 ? polygon.reverse : polygon
      end
    end
    faces.call(part).sum do |a|
      faces.call(support).sum do |b|
        SolidBuildingGroupBuild::FloorOutline.clip([a], SolidBuildingGroupBuild::FloorOutline.triangles(b)).sum do |polygon|
          polygon.each_index.sum { |i| x,y=polygon[i]; z,w=polygon[(i+1)%polygon.length]; x*w-y*z }.abs / 2
        end
      end
    end
  end

  def fit_receiver_webs(frame,p)
    f=SolidBuildingGroupBuild::CompoundRoofFraming
    records=f.descendant_member_groups(frame).map { |owner,part|{owner:owner,part:part,shape:shape(part)} }
    report=[]
    frame.entities.grep(Sketchup::Group).select { |g|g.get_attribute(D,'layout')=='internal_cutoff_creeper' }.each do |g|
      top=parts(g).find { |part|part.name=='Saddle top chord' }
      lower=parts(g).find { |part|part.name=='Saddle bottom chord' }
      a,b=coords(top); direction=unit([b[0]-a[0],b[1]-a[1],0])
      run=Math.hypot(b[0]-a[0],b[1]-a[1]); soffit=soffit_plane(top)
      bottom_axis=Geom::Vector3d.new(*coords(lower)[1].zip(coords(lower)[0]).map { |v,w|v-w }); bottom_axis.normalize!
      lower_face=lower.entities.grep(Sketchup::Face).select { |face|face.normal.dot(bottom_axis).abs<0.001 }.max_by { |face|face.normal.z }
      plane=lower_face.plane; lower_plane=[*plane.first(3),plane[3].to_mm]
      raise 'Receiving bottom chord has no upward support face' unless lower_plane[2]>0.1
      others=records.reject { |record|record[:owner]==g }.map { |record|record[:shape] }
      g.entities.grep(Sketchup::Group).select { |part|part.name=='Saddle vertical web' }.each do |post|
        next unless others.any? { |shape|penetration(shape(post),shape) }
        first,_last=coords(post); material=post.entities.grep(Sketchup::Face).first.material
        original_station=(first[0]-a[0])*direction[0]+(first[1]-a[1])*direction[1]
        candidate=->(offset) do
          station=original_station+offset
          next unless station>Float(p.fetch('web_depth_mm',90))/2 && station<run-Float(p.fetch('web_depth_mm',90))/2
          x=first[0]+direction[0]*offset; y=first[1]+direction[1]*offset
          z=-(lower_plane[0]*x+lower_plane[1]*y+lower_plane[3])/lower_plane[2]
          upper=soffit[0]*x+soffit[1]*y+soffit[3]
          next unless upper-z>2
          piece=f.member(g,'Saddle vertical web',[[x,y,z-Float(p.fetch('web_depth_mm',90))],[x,y,upper+Float(p.fetch('web_depth_mm',90))]],Float(p.fetch('member_width_mm',45)),Float(p.fetch('web_depth_mm',90)),material,g.layer)
          [lower_plane,soffit].each { |cut|SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(piece,cut) }
          shape=shape(piece)
          clean=others.none? { |other|penetration(shape,other) } && plane_contact(piece,lower,lower_plane)>1 && plane_contact(piece,top,soffit)>1
          piece.erase!
          clean ? [x,y,z,upper] : nil
        end
        choices=[-1,1].filter_map do |sign|
          step=Float(p.fetch('member_width_mm',45))/4; previous=0.0
          while step<=Float(p.fetch('frame_spacing_mm',600))/2
            if candidate.call(sign*step)
              lo=previous; hi=step
              12.times { mid=(lo+hi)/2; candidate.call(sign*mid) ? hi=mid : lo=mid }
              break [sign*hi,candidate.call(sign*hi)]
            end
            previous=step; step+=Float(p.fetch('member_width_mm',45))/4
          end
        end
        choice=choices.min_by { |offset,_coords|offset.abs }
        raise 'No clear internal web position within its framing bay' unless choice
        offset,(x,y,z,upper)=choice
        post.erase!
        replacement=f.member(g,'Saddle vertical web',[[x,y,z-Float(p.fetch('web_depth_mm',90))],[x,y,upper+Float(p.fetch('web_depth_mm',90))]],Float(p.fetch('member_width_mm',45)),Float(p.fetch('web_depth_mm',90)),material,g.layer)
        [lower_plane,soffit].each { |cut|SolidBuildingGroupBuild::RoofTrussBlocks.clip_member(replacement,cut) }
        report<<{receiver:g.name,internal_web_shift_mm:offset.round(3),closed:replacement.manifold?,lower_contact_mm2:plane_contact(replacement,lower,lower_plane).round(3),upper_contact_mm2:plane_contact(replacement,top,soffit).round(3)}
      end
    end
    report
  end

  def build(frame,p,net,material)
    f=solver
    primary=frame.entities.grep(Sketchup::Group).select { |g| %w[truncated_truss truncated_girder_truss].include?(g.get_attribute(D,'layout')) }.flat_map do |g|
      f.descendant_member_groups(g).filter_map do |_owner,part|
        {truss:g.name,name:part.name,axis:coords(part),part:part} if part.name.match?(/top chord/i)
      end
    end
    rows=plan_rows(p,net).select { |row|row[:receiver_role]=='valley' }
    owned=classify(rows,primary,p)
    depth=Float(p.fetch('truss_chord_depth_mm',90)); width=Float(p.fetch('member_width_mm',45))
    drop=depth/(2*Math.cos(p['pitch_degrees'].degrees))+f.roof_frame_seating_mm(p)
    added=owned.select { |row|row[:state]=='overlying_primary_frame' }.each_with_index.map do |row,index|
      planes=row[:underlying_intersections].map { |hit|hit[:proposed_underlay_axis_plane] }
      raise 'Receiving roof planes disagree at internal hip infill' unless planes.all? { |q|q.zip(planes.first).all? { |a,b|(a-b).abs<0.001 } }
      gx,gy,c=planes.first; nz=1/Math.sqrt(1+gx*gx+gy*gy)
      support_c=c+depth/(2*nz)
      a,b=[row[:first],row[:last]].map { |x,y,z|[x,y,z-drop] }
      gap=->(q){q[2]-(gx*q[0]+gy*q[1]+support_c+depth/(2*nz))}
      da,db=gap.call(a),gap.call(b)
      raise 'Internal hip infill cannot meet its receiving frame' unless da>0 && db<0
      b=f.interpolate(a,b,da/(da-db))
      bottom=[a,b].map { |x,y,_z|[x,y,gx*x+gy*y+support_c+depth/(2*nz)] }
      group=frame.entities.add_group; group.name="Internal hip cut-off creeper #{index+1}"
      group.layer=Sketchup.active_model.layers['SB_ROOF_TRUSSES'] || Sketchup.active_model.layers.add('SB_ROOF_TRUSSES')
      top=f.member(group,'Saddle top chord',[a,b],width,depth,material,group.layer)
      axis=Geom::Vector3d.new(*bottom[1].zip(bottom[0]).map { |v,w|v-w })
      normal=Geom::Vector3d.new(-gx,-gy,1)
      lower=f.member(group,'Saddle bottom chord',bottom,width,depth,material,group.layer,normal.cross(axis))
      incoming=unit(b.zip(a).map { |v,w|v-w }); outgoing=unit(bottom[1].zip(bottom[0]).map { |v,w|v-w })
      n=incoming.zip(outgoing).map { |v,w|v-w }; plane=n+[-n.zip(b).sum { |v,w|v*w }]
      [[top,a],[lower,bottom.first]].each do |part,inside|
        signed=plane.first(3).zip(inside).sum { |v,w|v*w }+plane[3]
        RoofTrussBlocks.clip_member(part,signed<0 ? plane.map { |v|-v } : plane)
      end
      [0.1,0.35,0.6,0.85].each do |t|
        q=f.interpolate(a,b,t); z=gx*q[0]+gy*q[1]+support_c+depth/nz
        soffit=soffit_plane(top); upper=soffit[0]*q[0]+soffit[1]*q[1]+soffit[3]
        next if upper-z<2
        post=f.member(group,'Saddle vertical web',[[q[0],q[1],z-depth],[q[0],q[1],upper+depth]],width,Float(p.fetch('web_depth_mm',90)),material,group.layer)
        [[-gx,-gy,1,-support_c-depth/nz],soffit].each { |boundary|RoofTrussBlocks.clip_member(post,boundary) }
      end
      cut(group,line_plane(row[:hip],f.interpolate(a,b,0.5),width/2))
      group.set_attribute(D,'role','roof_truss')
      group.set_attribute(D,'layout','internal_cutoff_creeper')
      group.set_attribute(D,'requires_engineering_review',true)
      group.set_attribute(D,'receiving_trusses_json',row[:underlying_intersections].map { |hit|hit[:truss] }.uniq.to_json)
      group
    end
    cutoffs=finish_incoming_transitions(frame,p,material)
    web_setout=fit_receiver_webs(frame,p)
    fitted_names=cutoffs.map { |record|record[:incoming] }
    fitted=added+frame.entities.grep(Sketchup::Group).select { |group|fitted_names.include?(group.name) }
    fitted.each do |group|
      parts(group).each { |part|part.set_attribute(D,'end_cut','junction_receiver_fit') if part.get_attribute(D,'end_cut') }
    end
    frame.set_attribute(D,'junction_infill_count',added.length)
    frame.set_attribute(D,'junction_internal_web_setout_json',web_setout.to_json)
    frame.set_attribute(D,'junction_cutoff_ends_json',cutoffs.to_json)
    added.length
  end
  end
end
