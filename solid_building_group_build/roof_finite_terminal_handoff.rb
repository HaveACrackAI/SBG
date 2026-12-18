# frozen_string_literal: true
# Pure handoff only. Call with an already validated optional upper-course row.
# Does not change source section geometry, timber construction, or validation.
module SolidBuildingGroupBuild
  module RoofFiniteTerminalHandoff
    extend self
    EPS=1e-6

    def decorate(profile,p,field,axis,station,left,right,seating:,relation:nil)
      return profile unless profile && relation
      rows=field.fetch(:upper_course_relations)
      raise 'Finite terminal handoff is not an actual optional course relation' unless rows.is_a?(Array) && rows.include?(relation)
      ids=relation.fetch(:receiver_section_ids)
      raise 'Finite terminal handoff lacks its declared receiving section' unless ids.is_a?(Array) && !ids.empty? && ids.uniq==ids && ids.include?(relation.fetch(:parent_id))
      raise 'Finite terminal handoff axis differs from its source relation' unless relation.fetch(:course_axis)==axis && profile.fetch(:axis)==axis
      raise 'Finite terminal profile station changed' unless (profile.fetch(:top)+profile.fetch(:bottom)).all?{|point|(point[axis]-station).abs<=EPS}
      cross=1-axis;depth=Float(p.fetch('truss_chord_depth_mm',140));width=Float(p.fetch('member_width_mm',45))
      pitch=Float(p.fetch('pitch_degrees'))*Math::PI/180;bottom=profile.fetch(:bottom).first.fetch(2)
      drop=depth/(2*Math.cos(pitch))+seating;base=Float(p.fetch('perimeter_mm').first.fetch(2))
      toe=(bottom+depth/2+2-base+drop+depth/(2*Math.cos(pitch)))/Math.tan(pitch)
      natural=[field.fetch(:virtual_min)[cross]+toe,field.fetch(:virtual_max)[cross]-toe]
      bounds=[Float(left),Float(right)];actual=profile[:bottom].map{|point|point[cross]}.minmax
      raise 'Finite terminal bounds are invalid' unless bounds.all?(&:finite?) && bounds.last>bounds.first
      existing=Array(profile[:wall_terminals]);terminals=Array(profile[:finite_closing_terminals]).map(&:dup);provenance=[]
      2.times do |index|
        wins=index.zero? ? bounds[index]>natural[index]+EPS : bounds[index]<natural[index]-EPS
        resolved=index.zero? ? [bounds[index],natural[index]].max : [bounds[index],natural[index]].min
        next unless wins && (actual[index]-resolved).abs<=EPS
        side=index.zero? ? :min : :max;coordinate=actual[index]
        next if (existing+terminals).any?{|t|t[:side].to_s==side.to_s && (Float(t[:coordinate])-coordinate).abs<=EPS}
        edge=wall_edge(p['_abutment_physical_parameters'],axis,station,coordinate,width)
        terminal={side:side,coordinate:coordinate,role:edge.nil? ? :attachment : :wall}
        terminal[:edge]=edge unless edge.nil?
        # An attachment is own-frame closure, not a claim of an external wall.
        point=profile[:top].find{|q|(q[cross]-coordinate).abs<=EPS}&.dup
        point[2]+=drop if point
        hips=point ? Array(p.dig('_abutment_physical_network','hip')).select{|course|on_segment?(point,course)} : []
        boundary=hips.empty? ? {kind: :finite_profile_domain_boundary} : {kind: :actual_roof_hip,edges:hips}
        boundary={kind: :actual_wall,edge:edge} unless edge.nil?
        terminals<<terminal
        provenance<<{side:side,coordinate:coordinate,finite_bound:bounds[index],natural_heel:natural[index],boundary:boundary}
      end
      return profile if provenance.empty?
      profile.merge(finite_closing_terminals:terminals,finite_end_terminal_provenance:Array(profile[:finite_end_terminal_provenance])+provenance)
    end

    def wall_edge(physical,axis,station,coordinate,width)
      return nil unless physical
      polygon=physical.fetch('perimeter_mm');cross=1-axis;owners=physical['abutment_wall_pids'] || {}
      matches=(Array(physical['abutment_edges'])-Array(physical['exposed_abutment_edges'])).select do |edge|
        a=polygon.fetch(edge);b=polygon.fetch((edge+1)%polygon.length);lo,hi=[a[axis],b[axis]].minmax
        Array(owners[edge.to_s] || owners[edge]).any?{|id|id.is_a?(Integer)&&id>0} &&
          (a[cross]-coordinate).abs<=0.1 && (b[cross]-coordinate).abs<=0.1 && station-width/2>=lo-EPS && station+width/2<=hi+EPS
      end
      raise 'Finite terminal wall provenance is ambiguous' if matches.length>1
      matches.first
    end

    def on_segment?(point,course)
      return false unless course.is_a?(Array) && course.length==2 && course.all?{|q|q.is_a?(Array)&&q.length==3&&q.all?{|x|x.is_a?(Numeric)&&x.finite?}}
      a,b=course;v=b.zip(a).map{|x,y|x-y};s=v.sum{|x|x*x};return false if s<=1e-12
      t=point.zip(a,v).sum{|x,y,d|(x-y)*d}/s
      t.between?(-1e-8,1+1e-8) && Math.sqrt(point.zip(a,v).sum{|x,y,d|(x-y-t*d)**2})<=0.1
    end

    # witness must be freshly extracted by the consumer from the actual hip:
    # {pid:,role:,surface_course:,side_plane:}. No persisted optional center is
    # accepted on trust. Re-derive it every build from this live geometry.
    def hip_web_center(profile,terminal,p,witness:)
      origin=Array(profile[:finite_end_terminal_provenance]).find{|row|row[:side].to_s==terminal[:side].to_s && (row[:coordinate]-terminal[:coordinate]).abs<=EPS}
      raise 'Hip upright needs truthful finite-course provenance' unless terminal[:role].to_s=='attachment' && origin && origin.dig(:boundary,:kind).to_s=='actual_roof_hip'
      course=witness.fetch(:surface_course)
      valid_course=course.is_a?(Array)&&course.length==2&&course.all?{|q|q.is_a?(Array)&&q.length==3&&q.all?{|x|x.is_a?(Numeric)&&x.finite?}}
      match=valid_course && Array(origin.dig(:boundary,:edges)).any?{|edge|[edge,edge.reverse].any?{|pair|pair.length==2 && course.zip(pair).all?{|a,b|Math.sqrt(a.zip(b).sum{|x,y|(x-y)**2})<=EPS}}}
      raise 'Hip upright has no actual matching finite hip' unless match && witness[:role]=='abutment_high_hip' && witness[:pid].is_a?(Integer) && witness[:pid]>0
      plane=witness.fetch(:side_plane);raise 'Hip side plane is invalid' unless plane.is_a?(Array)&&plane.length==4&&plane.all?{|x|x.is_a?(Numeric)&&x.finite?}
      size=Math.sqrt(plane.first(3).sum{|x|x*x});raise 'Hip side plane is not vertical' unless size>EPS && plane[2].abs/size<=1e-9
      plane=plane.map{|x|x/size};axis=profile.fetch(:axis);cross=1-axis;station=profile.fetch(:bottom).first[axis]
      width=Float(p.fetch('member_width_mm',45));web=Float(p.fetch('web_depth_mm',90));ends=profile[:bottom].map{|q|q[cross]}.minmax
      lo=ends.first+web/2+2;hi=ends.last-web/2-2
      # Source-facing plane must point into this unchanged finite profile.
      mid=profile[:bottom].first.zip(profile[:bottom].last).map{|a,b|(a+b)/2.0}
      raise 'Hip face does not face the existing profile' unless plane.first(3).zip(mid).sum{|a,b|a*b}+plane[3]>0
      a=plane[cross];b=plane[axis]*station+plane[3]-plane[axis].abs*width/2-plane[cross].abs*web/2-2
      if a.abs<1e-12
        raise 'Hip leaves no full-stock upright clearance' if b<0
      elsif a>0
        lo=[lo,-b/a].max
      else
        hi=[hi,-b/a].min
      end
      raise 'Hip leaves no complete finite upright interval' unless lo.finite?&&hi.finite?&&hi>=lo
      default=terminal[:coordinate]+(terminal[:side].to_s=='min' ? 1 : -1)*(web/2+2)
      {center_mm:[[default,lo].max,hi].min,bounds_mm:[lo,hi],hip_pid:witness[:pid]}
    end
    # Geometry binding stays at the consumer, using actual finite live hips.
    # Pure helper never resolves a persisted PID or accepts a stored center.
    def witness(hip,profile)
      raise 'Hip terminal receiver is not an actual live member' unless hip.valid? && hip.get_attribute('solid_building_group_build','member_role')=='abutment_high_hip'
      midpoint=profile[:bottom].first.zip(profile[:bottom].last).map{|a,b|(a+b)/2.0}
      {pid:hip.persistent_id,role:'abutment_high_hip',
        surface_course:JSON.parse(hip.get_attribute('solid_building_group_build','surface_course_json') || 'null'),
        side_plane:SolidBuildingGroupBuild::RoofJunctionInfill.receiving_side_plane(hip,midpoint)}
    end

    def actual_hip(profile,terminal,hips)
      origin=Array(profile[:finite_end_terminal_provenance]).find{|row|row[:side].to_s==terminal[:side].to_s && (row[:coordinate]-terminal[:coordinate]).abs<=1e-6}
      return nil unless origin && origin.dig(:boundary,:kind).to_s=='actual_roof_hip'
      edges=origin.fetch(:boundary).fetch(:edges)
      matches=hips.select do |hip|
        next false unless hip.valid? && hip.get_attribute('solid_building_group_build','member_role')=='abutment_high_hip'
        saved=JSON.parse(hip.get_attribute('solid_building_group_build','surface_course_json') || 'null')
        valid=saved.is_a?(Array)&&saved.length==2&&saved.all?{|q|q.is_a?(Array)&&q.length==3&&q.all?{|x|x.is_a?(Numeric)&&x.finite?}}
        valid && edges.any?{|edge|[edge,edge.reverse].any?{|pair|pair.length==2 && saved.zip(pair).all?{|a,b|Math.sqrt(a.zip(b).sum{|x,y|(x-y)**2})<=1e-6}}}
      end
      raise 'Terminal requires exactly one actual finite hip' unless matches.one?
      matches.first
    end

    def prepare(profile,p,hips)
      terminals=Array(profile[:finite_closing_terminals]).map do |terminal|
        hip=actual_hip(profile,terminal,hips)
        next terminal unless hip
        result=hip_web_center(profile,terminal,p,witness:witness(hip,profile))
        terminal.merge(web_center_mm:result[:center_mm],web_center_hip_pid:result[:hip_pid])
      end
      profile.merge(finite_closing_terminals:terminals)
    end

    def verified_center(profile,terminal,p,hips)
      hip=actual_hip(profile,terminal,hips)
      raise 'Optional terminal center lost its actual hip' unless hip && hip.persistent_id==terminal.fetch(:web_center_hip_pid)
      derived=hip_web_center(profile,terminal,p,witness:witness(hip,profile))
      stored=Float(terminal.fetch(:web_center_mm))
      raise 'Optional terminal center differs from actual geometry' unless stored.finite? && (derived[:center_mm]-stored).abs<=1e-6
      derived[:center_mm]
    end
  end
end
