require_relative 'roof_upper_domains'
require_relative 'roof_finite_terminal_handoff'
require_relative 'roof_terminal_receiver_handoff'
# Actual-stock upper-course setout preparation. No product source edits, operation management,
# saved fixtures, job coordinates, persistent IDs, or changes to timber builders.
require 'json'
require 'digest'
module SolidBuildingGroupBuild
module RoofUpperSetout
  extend self
  D='solid_building_group_build'
  DEFAULT_LIMITS={candidates:256,parts_per_family:32,sat_tests:250_000,broadphase_tests:2_000_000,search_nodes:200_000,paths_per_plane:2000,seconds:120.0}.freeze
  def plane_key(row)
    plane=row.fetch(:receiver_plane);axis=row.fetch(:course_axis)
    raise 'Real orthogonal receiving plane required' unless [0,1].include?(axis) && plane.length==3 && plane.all?{|x|x.is_a?(Numeric)&&x.finite?} && plane[1-axis].abs<=1e-9 && (plane[axis].abs-1).abs<=1e-9
    [axis,plane.map{|v|v.round(6)}]
  end
  TERMINAL_FIT_REJECTIONS=['Hip leaves no full-stock upright clearance','Hip leaves no complete finite upright interval'].freeze
  def profiles_at(planner,solver,parameters,fields,field,row,station,actual_hips:[])
    parent=fields.find{|f|f[:id]==row[:parent_id]} || raise('Actual receiver field missing')
    axis=row.fetch(:course_axis);cross=1-axis;rect=row.fetch(:rect)
    run=[station-parent[:virtual_min][axis],parent[:virtual_max][axis]-station,(parent[:virtual_max][cross]-parent[:virtual_min][cross])/2.0].min
    finite=[[rect[:min][cross],parent[:virtual_min][cross]+run].max,[rect[:max][cross],parent[:virtual_max][cross]-run].min]
    return [] if finite.last-finite.first<=0.1
    minimum=2/Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
    planner.valley_ranges(field,parent,fields,axis,station,minimum,bounds:finite,global_ownership:true).flat_map do |left,right|
      next [] if right-left<=0.1
      # True mathematical hip endpoints invoke the existing finite own-hip cut.
      profile=planner.full_valley_profile(solver,parameters,field,parent,axis,station,left,right)
      profile=RoofFiniteTerminalHandoff.decorate(profile,parameters,field,axis,station,left,right,seating:solver.roof_frame_seating_mm(parameters),relation:row) if profile
      rows=profile ? planner.regional_profile_rows(profile,parameters,[rect],reject_corner:true) : []
      rows.map{|fitted|RoofFiniteTerminalHandoff.prepare(fitted,parameters,actual_hips)}
    end
  rescue RuntimeError=>error
    raise unless TERMINAL_FIT_REJECTIONS.include?(error.message)
    []
  end
  def candidate_queries(fields,width,spacing,limit)
    queries=[]
    fields.each do |field|
      field.fetch(:upper_course_relations).each_with_index do |row,index|
        axis,plane=plane_key(row);rect=row.fetch(:rect)
        lo=rect[:min][axis]+width/2+2;hi=rect[:max][axis]-width/2-2
        next if hi<lo
        step=spacing/6.0;origin=-plane[2]/plane[axis]+plane[axis]*spacing/2
        stations=[lo,hi]+(1..((hi-lo)/step).floor).map{|i|lo+i*step}
        first=((lo-origin)/spacing).ceil;last=((hi-origin)/spacing).floor
        stations.concat((first..last).map{|k|origin+k*spacing}) if last>=first
        stations.uniq{|station|station.round(6)}.sort.each do |station|
          queries<<{source_section_id:field.fetch(:id),relation:index,plane_key:[axis,plane],station:station}
          raise 'Shared-plane candidate budget exceeded' if queries.length>limit
        end
      end
    end
    queries
  end
  # Exact finite parent-bearing geometry from the unchanged recorder, without
  # attributing a guessed support or permitting generated upper receivers.
  def finite_board_contacts(planner,board,receivers)
    receivers.filter_map do |receiver|
      planes=planner.member_planes(receiver)
      patches=board.entities.grep(Sketchup::Face).filter_map do |face|
        next unless face.normal.to_a[2]< -1e-6
        polygon=face.outer_loop.vertices.map{|v|point=v.position.to_a.map(&:to_mm);point[2]-=2;point}
        planes.each{|plane|polygon=planner.insert_polygon_clip(polygon,plane.map{|value|-value})}
        next if polygon.length<3
        top=planes.find{|plane|plane[2]>1e-6 && polygon.all?{|point|(plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]).abs<=0.1}}
        next unless top
        origin=polygon.first
        area=polygon.drop(1).each_cons(2).sum{|a,b|Geom::Vector3d.new(*a.zip(origin).map{|x,y|x-y}).cross(Geom::Vector3d.new(*b.zip(origin).map{|x,y|x-y})).length.to_f/2}
        area if area>1e-6
      end
      {receiver_pid:receiver.persistent_id,gap_mm:2.0,area_mm2:patches.sum} unless patches.empty?
    end
  end
  def receiver_station_queries(planner,solver,local,fields,queries,blocks,solver_parts,width,limit,actual_hips:)
    additions=[]
    fields.each do |field|
      field.fetch(:upper_course_relations).each_with_index do |row,index|
        axis=row.fetch(:course_axis);lo=row[:rect][:min][axis]+width/2+2;hi=row[:rect][:max][axis]-width/2-2
        first=queries.select{|q|q[:source_section_id]==field[:id]&&q[:relation]==index}.filter_map do |query|
          profiles=profiles_at(planner,solver,local,fields,field,row,query[:station],actual_hips:actual_hips)
          board=profiles.find{|profile|profile[:board]}&.fetch(:board)
          [query[:station],board] if board
        end.first
        next unless first
        station,board=first;offset=board.fetch(:coordinates).first[axis]-station
        Array(row.fetch(:receiver_section_ids)).each do |id|
          solver_parts.fetch(id,[]).select{|part|part.name.match?(/top chord/i)}.each do |part|
            ends=JSON.parse(part.get_attribute(D,'member_coordinates_json'))
            next unless (ends.first[axis]-ends.last[axis]).abs<=0.1
            proposed=(ends.first[axis]+ends.last[axis])/2.0-offset
            next unless proposed.between?(lo,hi)
            additions<<{source_section_id:field[:id],relation:index,plane_key:plane_key(row),station:proposed,derivation:'actual finite primary receiver station minus generated board offset'}
          end
        end
      end
    end
    combined=(queries+additions).uniq{|q|[q[:source_section_id],q[:relation],q[:station].round(6)]}
    raise 'Shared-plane candidate budget exceeded' if combined.length>limit
    combined
  end
  def member_signature(parts)
    rows=parts.map do |part|
      [part.persistent_id,part.transformation.to_a,(part.attribute_dictionaries||[]).map{|d|[d.name,d.to_a]},
       part.entities.grep(Sketchup::Face).map{|f|f.outer_loop.vertices.map{|v|v.position.to_a}}]
    end
    Digest::SHA256.hexdigest(JSON.generate(rows))
  end
  def broadphase?(a,b)
    aa=a.bounds;bb=b.bounds
    3.times.all?{|i|[aa.max.to_a[i],bb.max.to_a[i]].min-[aa.min.to_a[i],bb.min.to_a[i]].max>1e-6.mm}
  end
  def select_paths(fields,families,conflicts,spacing:,width:,budget:,path_limit:)
    grouped={};families.each do |family|
      key=family.fetch(:plane_key);station=family[:station].round(6)
      node=((grouped[key]||={})[station]||={station:station,families:[],blocked:false})
      node[:families]<<family;node[:blocked]||=!family[:primary_clear]
    end
    compatible=->(a,b){a[:families].all?{|x|b[:families].all?{|y|!conflicts[[x[:id],y[:id]].sort]}}}
    groups=[];evidence=[];search_nodes=0
    grouped.sort_by{|key,_|key.flatten}.each do |key,raw|
      valid=raw.values.reject{|node|node[:blocked]}.sort_by{|node|node[:station]}
      bounds={}
      valid.each{|n|n[:families].each{|f|r=[f[:source_section_id],f[:relation]];a,b=bounds.fetch(r,[Float::INFINITY,-Float::INFINITY]);bounds[r]=[[a,n[:station]].min,[b,n[:station]].max]}}
      next if valid.empty?
      covers=->(path){bounds.all? do |relation,(lo,hi)|
        values=path.select{|node|node[:families].any?{|f|[f[:source_section_id],f[:relation]]==relation}}.map{|node|node[:station]}
        !values.empty? && values.first-lo<=spacing/2+1e-6 && hi-values.last<=spacing/2+1e-6 && values.each_cons(2).all?{|a,b|b-a<=spacing+1e-6}
      end}
      paths=[];best=valid.length+1
      walk=nil;walk=->(path,start) do
        search_nodes+=1;budget.call(:search_nodes,search_nodes)
        if covers.call(path)
          best=[best,path.length].min;paths<<path;next
        end
        next if path.length>=best
        (start...valid.length).each do |index|
          node=valid[index];gap=path.empty? ? nil : node[:station]-path.last[:station]
          break if gap && gap>spacing+1e-6
          next if gap && gap<width+2-1e-6
          next unless path.all?{|old|compatible.call(node,old)}
          walk.call(path+[node],index+1)
        end
      end
      first=bounds.values.map(&:first).min
      valid.each_with_index{|node,index|break if node[:station]-first>spacing/2+1e-6;walk.call([node],index+1)}
      axis,plane=key;origin=-plane[2]/plane[axis]+plane[axis]*spacing/2
      cost=->(path){[path.length,path.sum{|node|v=(node[:station]-origin)/spacing;(v-v.round).abs}]}
      paths=paths.sort_by(&cost).first(path_limit)
      raise 'No complete stock-feasible shared-plane interval path' if paths.empty?
      groups<<paths;evidence<<{plane:key,nominal_origin:origin,feasible_bounds:bounds.map{|k,v|{relation:k,interval:v}},paths:paths.length}
    end
    combine=nil;combine=->(index,chosen) do
      search_nodes+=1;budget.call(:search_nodes,search_nodes)
      next chosen if index==groups.length
      found=nil
      groups[index].each do |path|
        next unless path.all?{|node|chosen.all?{|old|compatible.call(node,old)}}
        found=combine.call(index+1,chosen+path);break if found
      end
      found
    end
    chosen=combine.call(0,[]);raise 'No mutually compatible complete shared-plane layout' unless chosen
    selected=chosen.flat_map{|node|node[:families]}
    unresolved=fields.flat_map{|f|f[:upper_course_relations].each_index.map{|i|[f[:id],i]}}-selected.map{|f|[f[:source_section_id],f[:relation]]}.uniq
    {selected:selected,unresolved:unresolved,planes:evidence,search_nodes:search_nodes}
  end
  # Caller MUST already own one operation, and abort it on error. This helper
  # never starts, commits, aborts, or undoes any operation and never saves.
  def solve(plan:,parameters:,network:,primary_root:,outer_operation_owned:,limits:{},support_certifier:nil,progress:nil)
    raise 'One caller-owned outer operation is required' unless outer_operation_owned==true
    model=Sketchup.active_model
    raise 'Actual primary root is not in the active document' unless primary_root&.valid? && primary_root.model==model
    raise 'Exit edit context before planning' if model.active_path
    planner=SolidBuildingGroupBuild::RoofTrussBlocks;solver=SolidBuildingGroupBuild::CompoundRoofFraming
    RoofUpperDomains.validate_capability!(plan,parameters.fetch('_abutment_physical_parameters',parameters))
    fields=plan.fetch(:fields);raise 'Unique physical section identities required' unless fields.map{|f|f[:id]}.uniq.length==fields.length
    raise 'Explicit geometry-derived upper relations required' unless fields.all?{|f|f[:upper_course_relations].is_a?(Array)}
    width=Float(parameters.fetch('member_width_mm',45));spacing=Float(parameters.fetch('frame_spacing_mm',600))
    raise 'Positive finite actual stock and spacing required' unless width.finite? && spacing.finite? && width>0 && spacing>=width+2
    caps=DEFAULT_LIMITS.merge(limits);started=Process.clock_gettime(Process::CLOCK_MONOTONIC)
    budget=->(name,value){raise "Shared-plane #{name} budget exceeded" if value>caps.fetch(name);raise 'Shared-plane wall-clock budget exceeded' if Process.clock_gettime(Process::CLOCK_MONOTONIC)-started>caps[:seconds]}
    old_upper=primary_root.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'layout')=='valley_overbuild_truss'}
    excluded=old_upper.flat_map{|g|solver.descendant_member_groups(g).map{|_,p|p.persistent_id}}
    primary_parts=solver.descendant_member_groups(primary_root).map(&:last).reject{|p|excluded.include?(p.persistent_id)}
    before=member_signature(primary_parts)
    blocks=primary_root.entities.grep(Sketchup::Group).select{|g|!g.get_attribute(D,'section_id').nil? && g.get_attribute(D,'regional_role')}.to_h{|g|[g.get_attribute(D,'section_id'),g]}
    raise 'Every primary body must have its real existing block' unless fields.select{|f|!Array(f[:body_regions]).empty?}.all?{|f|blocks.key?(f[:id])}
    body_parts=fields.to_h{|f|[f[:id],blocks[f[:id]] ? solver.descendant_member_groups(blocks[f[:id]]).map(&:last) : []]}
    upper=primary_parts.select{|p|p.get_attribute(D,'member_role')=='abutment_high_hip'}
    roof_courses=primary_parts.select{|p|%w[abutment_upper_course main_upper_course].include?(p.get_attribute(D,'member_role'))}
    hips=body_parts.transform_values{|parts|parts.select{|p|p.name=='Hip top chord'}}
    tops=body_parts.to_h{|id,parts|[id,parts.select{|p|['Hip top chord','Creeper top chord'].include?(p.name)}+upper.select{|p|p.get_attribute(D,'supporting_section')==id}]}
    all_hips=(hips.values.flatten+upper).uniq
    physical=parameters.fetch('_abutment_physical_parameters',parameters)
    local=parameters.merge('_regional_wall_run'=>true,'_regional_primary_restoration'=>!!plan[:regional_primary_restoration],
      '_abutment_physical_network'=>network,'_abutment_physical_parameters'=>physical,'_abutment_height_parameters'=>physical,
      '_abutment_section_fields'=>fields,'_abutment_upper_receivers'=>upper+roof_courses,
      '_abutment_bearing_courses'=>primary_parts.select{|p|p.get_attribute(D,'member_role')=='abutment_bearing_course'},'_regional_profile_unclipped'=>true)
    queries=candidate_queries(fields,width,spacing,caps[:candidates]);queries=receiver_station_queries(planner,solver,local,fields,queries,blocks,body_parts,width,caps[:candidates],actual_hips:all_hips);owned=nil;families=[];failed=[];sat=0;broadphase_tests=0
    material=->(w,d){solver.roof_timber_material(model,w,d)}
    intersects=->(a,b){broadphase_tests+=1;budget.call(:broadphase_tests,broadphase_tests);next false unless broadphase?(a,b);sat+=1;budget.call(:sat_tests,sat);planner.manual_profile_overlap?(a,b)}
    begin
      owned=primary_root.entities.add_group;owned.name='Temporary complete-family layout candidates';owned.layer=primary_root.layer
      queries.each_with_index do |query,index|
        budget.call(:candidates,index+1)
        field=fields.find{|f|f[:id]==query[:source_section_id]};row=field[:upper_course_relations].fetch(query[:relation])
        profiles=profiles_at(planner,solver,local,fields,field,row,query[:station],actual_hips:all_hips)
        if profiles.empty?
          failed<<query.merge(status:'no_complete_profile');next
        end
        family=owned.entities.add_group;family.layer=primary_root.layer;parts=[]
        begin
          profiles.each do |profile|
            p=local.merge('_abutment_bearing_courses'=>local['_abutment_bearing_courses'].dup,'_abutment_upper_receivers'=>local['_abutment_upper_receivers'].dup)
            built=planner.build_full_profile(solver,family,p,Marshal.load(Marshal.dump(profile)),material,'valley_overbuild_truss','Temporary complete layout family',
              receivers:tops.fetch(field[:id]),hips:hips.fetch(field[:id]),all_hips:all_hips,require_web:false)
            raise 'Existing full family returned no stock' unless built&.valid?
            parts.concat(solver.descendant_member_groups(built).map(&:last))
          end
          parts=solver.descendant_member_groups(family).map(&:last)
          raise 'Existing full family generated no members' if parts.empty?
          raise 'Existing full family is not closed stock' unless parts.all?(&:manifold?)
          parts.select{|part|part.get_attribute(D,'member_role')=='wall_terminal_web'}.each do |post|
            top=model.find_entity_by_persistent_id(post.get_attribute(D,'receiving_member_pid'));bottom=model.find_entity_by_persistent_id(post.get_attribute(D,'bearing_member_pid'))
            raise 'Existing closing web lacks finite original top/bottom contact' unless top&.valid? && bottom&.valid? && planner.manual_profile_contact_area(post,top)>1e-6 && planner.manual_profile_contact_area(post,bottom)>1e-6
            expected=material.call(Float(parameters.fetch('member_width_mm',45)),Float(parameters.fetch('web_depth_mm',90)))
            library_id=expected&.get_attribute(D,'library_material_id')
            raise 'Measured closing web lacks its actual library timber identity' unless library_id.is_a?(String)&&!library_id.empty?&&!expected.display_name.downcase.include?('provisional')&&post.get_attribute(D,'material_id')==library_id
          end
          budget.call(:parts_per_family,parts.length)
        rescue RuntimeError=>error
          # Rejected complete families are never counted as courses. Budget or
          # preservation failures must abort the outer operation, not be masked.
          raise if error.message.start_with?('Shared-plane ')
          failed<<query.merge(status:'existing_full_family_rejected',error:error.message)
          family.erase! if family.valid?;next
        end
        clear=parts.all?{|part|primary_parts.none?{|other|intersects.call(part,other)}}
        receivers=Array(row.fetch(:receiver_section_ids)).flat_map{|id|body_parts.fetch(id)}.select{|part|part.name.match?(/top chord/i)}
        receivers+=roof_courses.select{|part|row[:receiver_section_ids].include?(part.get_attribute(D,'supporting_section'))}
        boards=parts.select{|part|part.name=='Inclined valley side board'}
        contacts=boards.map{|board|{board_pid:board.persistent_id,contacts:finite_board_contacts(planner,board,receivers)}}
        bearing=!boards.empty? && contacts.all?{|entry|!entry[:contacts].empty?}
        families<<query.merge(id:families.length,group:family,parts:parts,profiles:profiles,primary_clear:clear&&bearing,intrusion_clear:clear,finite_bearing:bearing,bearing_contacts:contacts)
        progress&.call(stage: :stock_candidates,completed:index+1,total:queries.length)
      end
      conflicts={}
      families.combination(2) do |a,b|
        next unless a[:primary_clear] && b[:primary_clear]
        conflicts[[a[:id],b[:id]].sort]=true if a[:parts].any?{|x|b[:parts].any?{|y|intersects.call(x,y)}}
      end
      selection=select_paths(fields,families,conflicts,spacing:spacing,width:width,budget:budget,path_limit:caps[:paths_per_plane])
      selected=selection[:selected]
      selected_signature=member_signature(selected.flat_map{|family|family[:parts]})
      footprint_hash=Digest::SHA256.hexdigest(JSON.generate(physical.fetch('perimeter_mm')))
      certificate=support_certifier&.call(plan:plan,parameters:physical,primary_parts:primary_parts,selected_families:selected,
        primary_stock_signature:before,selected_stock_signature:selected_signature,footprint_hash:footprint_hash,framing_root:primary_root)
      baseline_radial_threshold=spacing*1.25 # Exact unchanged CompoundRoofFraming.plan_coverage_report predicate.
      certified=certificate.is_a?(Hash) && certificate[:whole_footprint_continuously_certified]==true &&
        certificate[:maximum_support_distance_mm].is_a?(Numeric) && certificate[:maximum_support_distance_mm].finite? && certificate[:maximum_support_distance_mm]<=baseline_radial_threshold &&
        certificate[:validator_predicate]=='CompoundRoofFraming.plan_coverage_report:radial_plan_distance' && certificate[:radial_threshold_mm]==baseline_radial_threshold &&
        certificate[:primary_stock_signature]==before && certificate[:selected_stock_signature]==selected_signature && certificate[:footprint_hash]==footprint_hash &&
        certificate[:continuous_partition_cells].is_a?(Integer) && certificate[:continuous_partition_cells]>0
      result_plan=Marshal.load(Marshal.dump(plan))
      result_plan[:fields].each do |field|
        field[:upper_course_relations].each_with_index do |row,index|
          rows=selected.select{|s|s[:source_section_id]==field[:id]&&s[:relation]==index}
          row[:selected_upper_stations]=rows.map{|s|s[:station]}.uniq.sort
          row[:selected_upper_setout_status]=rows.empty? ? (certified ? 'continuous_actual_stock_support_certified_without_extra_course' : 'unresolved_no_accepted_complete_family') : 'native_whole_family_oracle_accepted'
        end
      end
      {plan:result_plan,selected_requests:selected.map{|f|f.reject{|k,_|[:group,:parts].include?(k)}},unresolved_relations:selection[:unresolved],
       support_certificate:certificate,complete_layout_certified:certified,fit_rejections:failed,planes:selection[:planes],
       candidates:queries.length,complete_families:families.length,finite_bearing_families:families.count{|family|family[:finite_bearing]},sat_tests:sat,broadphase_tests:broadphase_tests,search_nodes:selection[:search_nodes],
       caller_must_run_unchanged_complete_generation_and_contacts:true,legacy_source_changed:false}
    ensure
      owned.erase! if owned&.valid?
      raise 'Actual primary stock changed during layout oracle' unless member_signature(primary_parts)==before
    end
  end
  # The existing member()/soffit cutter's full-prism predicate, used only to
  # prepare a failed measured-course station; no stock or family is changed.
  def web_prism_survives?(first,last,width,web,bottom,plane)
    unit=->(v){length=Math.sqrt(v.sum{|x|x*x});length>1e-12 ? v.map{|x|x/length} : nil}
    cross=->(a,b){[a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]]}
    direction=last.zip(first).map{|a,b|a-b};return true if Math.sqrt(direction.sum{|v|v*v})<=1.0
    axis=unit.call(direction);across=cross.call([0,0,1],axis)
    across=cross.call([0,0,1],bottom.last.zip(bottom.first).map{|a,b|a-b}) if Math.sqrt(across.sum{|v|v*v})<1e-6
    across=[0,1,0] if across.sum(&:abs)<1e-6
    across=unit.call(across);up=cross.call(axis,across);up=up.map{|v|-v} if up[2]<0;up=unit.call(up)
    vertices=[first,last].flat_map{|point|[-1,1].product([-1,1]).map{|a,b|3.times.map{|i|point[i]+a*width/2*across[i]+b*web/2*up[i]}}}
    vertices.any?{|point|plane.first(3).zip(point).sum{|a,b|a*b}+plane[3]>1e-6}
  end
  def creeper_state(solver,p,distance,eave,peak,direction,axis,girder,drop,lower,hip)
    width=Float(p.fetch('member_width_mm',45));depth=Float(p.fetch('truss_chord_depth_mm',140));web=Float(p.fetch('web_depth_mm',90))
    inward=girder>eave[axis] ? 1 : -1;body_limit=(girder-eave[axis])*inward-width/2
    start=[eave[0]+direction[0]*distance,eave[1]+direction[1]*distance,eave[2]-drop]
    return :not_built if (start[axis]-eave[axis])*inward>body_limit+0.1
    projected=(peak[0]-eave[0])*direction[0]+(peak[1]-eave[1])*direction[1]
    return :not_built unless projected>0
    finish=solver.interpolate(eave,peak,Float(distance)/projected);finish[2]-=drop
    if (physical=p['_abutment_physical_parameters'])
      polygon=physical.fetch('perimeter_mm')
      active=polygon.each_with_index.any?{|a,i|!Array(physical['abutment_edges']).include?(i) && solver.point_segment_distance_2d(start,a,polygon[(i+1)%polygon.length])<=0.1}
      return :not_built unless p['_buried_parent_course'] || active
      ends=JSON.parse(hip.get_attribute(D,'member_coordinates_json'))
      return :not_built unless solver.point_segment_distance_2d(finish,*ends)<=0.1
      course_axis=2.times.max_by{|i|(finish[i]-start[i]).abs};fixed=1-course_axis
      if p['_regional_primary_restoration'] && p['_buried_parent_course']
        fitted=SolidBuildingGroupBuild::RoofTrussBlocks.physical_creeper_course(start,finish,physical,width)
        return :not_built unless fitted
        return :preserve_unsupported if fitted[:terminal]
        start=fitted[:start]
      else
        return :not_built unless [start[fixed]-width/2,start[fixed],start[fixed]+width/2].all?{|station|SolidBuildingGroupBuild::RoofTrussBlocks.physical_row_intervals(polygon,fixed,station).any?{|lo,hi|[start[course_axis],finish[course_axis]].min>=lo-0.1 && [start[course_axis],finish[course_axis]].max<=hi+0.1}}
      end
    end
    body=finish.dup
    if (body[axis]-eave[axis])*inward>body_limit
      fraction=(eave[axis]+inward*body_limit-start[axis])/(body[axis]-start[axis]);body=solver.interpolate(start,finish,fraction)
    end
    return :without_webs unless body[2]-lower>depth+web+4
    dx=finish[0]-start[0];dy=finish[1]-start[1];length=Math.hypot(dx,dy);return :preserve_unsupported if length<=1e-9
    slope=(finish[2]-start[2])/length;half=depth*Math.sqrt(1+slope*slope)/2
    plane=[slope*dx/length,slope*dy/length,-1.0,start[2]-slope*(dx*start[0]+dy*start[1])/length-half]
    bottom=[[start[0],start[1],lower],[body[0],body[1],lower]]
    fits=[bottom.last,solver.interpolate(*bottom,0.5)].all? do |point|
      first=point.dup;first[2]+=depth/2+2;web_prism_survives?(first,body,width,web,bottom,plane)
    end
    fits ? :with_webs : :lost_web
  end
  def creeper_stations(solver,p,stations,eave,peak,direction,axis,girder,drop,lower,hip,limit)
    return stations unless p['_measured_section_handoff'] && RoofTerminalReceiverHandoff.admitted?(p)
    result=stations.dup;width=Float(p.fetch('member_width_mm',45));spacing=Float(p.fetch('frame_spacing_mm',600));inset=width/2+2
    result.each_index do |index|
      old=result[index];next unless creeper_state(solver,p,old,eave,peak,direction,axis,girder,drop,lower,hip)==:lost_web
      lo=index.zero? ? 0.0 : result[index-1]+width+2;hi=index==result.length-1 ? limit-width/2 : result[index+1]-width-2
      replacement=nil
      (1..128).each do |step|
        [-1,1].each do |sign|
          candidate=old+sign*step*inset;next unless candidate.between?(lo,hi)
          trial=result.dup;trial[index]=candidate;next unless ([0.0]+trial+[limit]).each_cons(2).all?{|a,b|b-a<=spacing+1e-6}
          # Never make a failed full-web family disappear into a natural heel.
          next unless creeper_state(solver,p,candidate,eave,peak,direction,axis,girder,drop,lower,hip)==:with_webs
          replacement=candidate;break
        end
        break if replacement
      end
      raise 'Measured creeper cannot retain its original full-stock web family' unless replacement
      result[index]=replacement
    end
    result
  end

end

end
