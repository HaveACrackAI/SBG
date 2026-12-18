# frozen_string_literal: true
require 'json'
require 'digest'

module SolidBuildingGroupBuild
  # Continuous radial support evidence only; never replaces the normal coverage
  # validator, finite bearing, connections or engineering review.
  module RoofUpperSupport
    extend self
    class Unsupported < ArgumentError; end
    EPS=1.0e-6
    DEFAULT_LIMITS={cells:200_000,segment_tests:20_000_000,seconds:20.0,min_cell_mm:0.01}.freeze
    PREDICATE='CompoundRoofFraming.plan_coverage_report:radial_plan_distance'.freeze
    D='solid_building_group_build'.freeze

    def finite_point?(point,size)
      point.is_a?(Array) && point.length==size && point.all?{|value|value.is_a?(Numeric) && value.finite?}
    end
    def forms(field)
      lo,hi=field.values_at(:virtual_min,:virtual_max)
      [[1.0,0.0,-lo[0]],[-1.0,0.0,hi[0]],[0.0,1.0,-lo[1]],[0.0,-1.0,hi[1]]]
    end
    def member_signature(parts)
      rows=parts.map do |part|
        [part.persistent_id,part.transformation.to_a,(part.attribute_dictionaries||[]).map{|dict|[dict.name,dict.to_a]},
         part.entities.grep(Sketchup::Face).map{|face|face.outer_loop.vertices.map{|vertex|vertex.position.to_a}}]
      end
      Digest::SHA256.hexdigest(JSON.generate(rows))
    end
    def top_member?(part)
      ['Hip top chord','Creeper top chord'].include?(part.name) || part.name.match?(/\A(?:Primary|Valley) top chord(?: \d+)?\z/)
    end
    def local_frame(part,expected_root:nil)
      identity=[1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1]
      current=part
      20.times do
        return current if expected_root ? current==expected_root : current.get_attribute(D,'role')=='roof_framing'
        raise Unsupported,'Support stock has an unsupported nested transform' unless current.transformation.to_a.zip(identity).all?{|a,b|(a-b).abs<=1.0e-9}
        parent=current.parent
        raise Unsupported,'Support stock has no unambiguous framing ancestry' unless parent.respond_to?(:instances) && parent.instances.one?
        current=parent.instances.first
      end
      raise Unsupported,'Support stock framing ancestry exceeds supported depth'
    end
    def clip_axis(coordinates,planes)
      raise Unsupported,'Finite actual member axis required' unless coordinates.is_a?(Array) && coordinates.length==2 && coordinates.all?{|p|finite_point?(p,3)}
      raise Unsupported,'Actual finite member planes required' unless planes.is_a?(Array) && !planes.empty? && planes.all?{|p|finite_point?(p,4) && p.first(3).sum{|x|x*x}>1.0e-12}
      a,b=coordinates;vector=b.zip(a).map{|x,y|x-y};lo=0.0;hi=1.0
      planes.each do |plane|
        value=plane.first(3).zip(a).sum{|n,x|n*x}+plane[3]
        slope=plane.first(3).zip(vector).sum{|n,x|n*x}
        if slope.abs<1.0e-12
          return nil if value>EPS
        elsif slope>0
          hi=[hi,-value/slope.to_f].min
        else
          lo=[lo,-value/slope.to_f].max
        end
      end
      return nil if hi-lo<=1.0e-10
      [lo,hi].map{|t|a.zip(vector).map{|x,v|x+t*v}}
    end
    def inside?(point,polygon)
      x,y=point;crossings=0
      polygon.each_with_index do |a,index|
        b=polygon[(index+1)%polygon.length];dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
        t=den>0 ? [[((x-a[0])*dx+(y-a[1])*dy)/den.to_f,0.0].max,1.0].min : 0.0
        return true if Math.hypot(x-a[0]-t*dx,y-a[1]-t*dy)<=EPS
        crossings+=1 if (a[1]>y)!=(b[1]>y) && x<a[0]+dx*(y-a[1])/dy.to_f
      end
      crossings.odd?
    end
    def surface_axis_segments(coordinates:,planes:,fields:,perimeter:,height_at:,base:,tangent:,drop:,pid:)
      clipped=clip_axis(coordinates,planes);return [] unless clipped
      a,b=clipped;vector=b.zip(a).map{|x,y|x-y};return [] if Math.hypot(vector[0],vector[1])<=EPS
      terms=fields.flat_map{|field|forms(field)};breaks=[0.0,1.0]
      fields.each do |field|
        (field.fetch(:height_regions)+[{min:field[:virtual_min],max:field[:virtual_max]}]).each do |rect|
          2.times do |axis|
            next if vector[axis].abs<1.0e-12
            [:min,:max].each{|side|t=(rect[side][axis]-a[axis])/vector[axis].to_f;breaks<<t if t>0 && t<1}
          end
        end
      end
      terms.combination(2).each do |p,q|
        denominator=(p[0]-q[0])*vector[0]+(p[1]-q[1])*vector[1];next if denominator.abs<1.0e-12
        t=-((p[0]-q[0])*a[0]+(p[1]-q[1])*a[1]+p[2]-q[2])/denominator.to_f;breaks<<t if t>0 && t<1
      end
      perimeter.each_with_index do |c,index|
        d=perimeter[(index+1)%perimeter.length];ex=d[0]-c[0];ey=d[1]-c[1];den=vector[0]*ey-vector[1]*ex
        next if den.abs<1.0e-12
        t=((c[0]-a[0])*ey-(c[1]-a[1])*ex)/den.to_f;u=((c[0]-a[0])*vector[1]-(c[1]-a[1])*vector[0])/den.to_f
        breaks<<t if t>0 && t<1 && u.between?(-EPS,1+EPS)
      end
      breaks.uniq.sort.each_cons(2).filter_map do |lo,hi|
        next if hi-lo<1.0e-10
        # Analytic source-envelope partition supplies all affine changes.
        # Insets avoid assigning an adjacent region only through its boundary.
        probes=[lo+(hi-lo)*1.0e-7,(lo+hi)/2.0,hi-(hi-lo)*1.0e-7]
        valid=probes.all? do |t|
          point=a.zip(vector).map{|x,v|x+t*v};next false unless inside?(point.first(2),perimeter)
          run=height_at.call(point[0],point[1])
          run.is_a?(Numeric) && run.finite? && (point[2]-(base+run*tangent-drop)).abs<=0.1
        end
        next unless valid
        {pid:pid,a:2.times.map{|i|a[i]+vector[i]*lo},b:2.times.map{|i|a[i]+vector[i]*hi}}
      end
    end
    def footprint_rectangles(plan,parameters)
      rectangles=plan.fetch(:fields).flat_map{|field|Array(field[:body_regions])}+
        Array(plan[:unframed_surface_patches]).map{|patch|patch.fetch(:rect)}
      validate_rectangles!(rectangles)
      polygon=FloorOutline.validate(parameters.fetch('perimeter_mm').map{|point|point.first(2)})
      physical=FloorOutline.triangles(polygon);pieces=rectangles.map{|rect|FloorOutline.rect([*rect[:min],*rect[:max]])}
      missing=FloorOutline.subtract(physical,pieces).sum{|p|FloorOutline.area(p).abs}
      outside=pieces.sum{|p|FloorOutline.subtract(FloorOutline.triangles(p),physical).sum{|part|FloorOutline.area(part).abs}}
      area=rectangles.sum{|r|(r[:max][0]-r[:min][0])*(r[:max][1]-r[:min][1])}
      raise Unsupported,'Body and retained surface-patch union differs from actual footprint' unless missing<=0.01 && outside<=0.01 && (area-FloorOutline.area(polygon).abs).abs<=0.01
      rectangles
    end
    def validate_rectangles!(rectangles)
      raise Unsupported,'Nonempty physical footprint rectangles required' unless rectangles.is_a?(Array) && !rectangles.empty?
      raise Unsupported,'Finite positive footprint rectangle required' unless rectangles.all?{|r|r.is_a?(Hash) && [:min,:max].all?{|key|finite_point?(r[key],2)} && 2.times.all?{|i|r[:max][i]>r[:min][i]}}
      rectangles.combination(2).each do |a,b|
        raise Unsupported,'Footprint rectangles overlap' if 2.times.all?{|i|[a[:max][i],b[:max][i]].min-[a[:min][i],b[:min][i]].max>EPS}
      end
      true
    end
    def point_distance(point,segments,budget)
      best=Float::INFINITY
      segments.each do |segment|
        budget.call(:segment_tests,1)
        a,b=segment.values_at(:a,:b);dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
        t=den>0 ? [[((point[0]-a[0])*dx+(point[1]-a[1])*dy)/den.to_f,0.0].max,1.0].min : 0.0
        best=[best,Math.hypot(point[0]-a[0]-t*dx,point[1]-a[1]-t*dy)].min
      end
      best
    end
    def certify_rectangles(rectangles,segments,threshold:,limits:{})
      validate_rectangles!(rectangles)
      raise Unsupported,'Actual nonempty finite surface-support axes required' unless segments.is_a?(Array) && !segments.empty? && segments.all?{|s|[:a,:b].all?{|key|finite_point?(s[key],2)}}
      raise Unsupported,'Unchanged positive finite radial threshold required' unless threshold.is_a?(Numeric) && threshold.finite? && threshold>0
      caps=DEFAULT_LIMITS.merge(limits)
      raise Unsupported,'Positive finite certificate budgets required' unless %i[cells segment_tests seconds min_cell_mm].all?{|key|caps[key].is_a?(Numeric) && caps[key].finite? && caps[key]>0}
      started=Process.clock_gettime(Process::CLOCK_MONOTONIC);counts=Hash.new(0)
      budget=lambda do |name,increment|
        counts[name]+=increment;raise Unsupported,"Surface support #{name} budget exceeded" if counts[name]>caps.fetch(name)
        raise Unsupported,'Surface support wall-clock budget exceeded' if Process.clock_gettime(Process::CLOCK_MONOTONIC)-started>caps[:seconds]
      end
      queue=rectangles.map{|r|[r[:min].dup,r[:max].dup]};certified=0;area=0.0;worst=0.0;failures=[];unresolved=[]
      until queue.empty?
        budget.call(:cells,1);lo,hi=queue.pop;centre=lo.zip(hi).map{|a,b|(a+b)/2.0};radius=Math.hypot(hi[0]-lo[0],hi[1]-lo[1])/2.0
        measured=point_distance(centre,segments,budget);bound=measured+radius
        if bound<=threshold
          certified+=1;area+=(hi[0]-lo[0])*(hi[1]-lo[1]);worst=[worst,bound].max
        elsif measured>threshold
          failures<<{point:centre,distance_mm:measured,cell:[lo,hi]}
        elsif radius<=caps[:min_cell_mm]
          unresolved<<{cell:[lo,hi],upper_bound_mm:bound}
        else
          axis=hi[0]-lo[0]>=hi[1]-lo[1] ? 0 : 1
          left_hi=hi.dup;left_hi[axis]=centre[axis];right_lo=lo.dup;right_lo[axis]=centre[axis]
          queue<<[lo,left_hi]<<[right_lo,hi]
        end
      end
      expected=rectangles.sum{|r|(r[:max][0]-r[:min][0])*(r[:max][1]-r[:min][1])};complete=failures.empty? && unresolved.empty?
      raise Unsupported,'Certified area differs from unique footprint' if complete && (area-expected).abs>0.01
      {pass:complete,checked_cells:counts[:cells],certified_cells:certified,certified_area_mm2:area,unique_input_area_mm2:expected,
       maximum_certified_upper_bound_mm:worst,segment_tests:counts[:segment_tests],failures:failures.first(20),unresolved:unresolved.first(20)}
    end
    def certify(plan:,parameters:,primary_parts:,selected_families:,primary_stock_signature:,selected_stock_signature:,footprint_hash:,framing_root:nil,limits:{})
      selected_parts=selected_families.flat_map{|family|family.fetch(:parts)};parts=primary_parts+selected_parts
      if framing_root
        raise Unsupported,'Explicit framing owner is invalid' unless framing_root.is_a?(Sketchup::Group) && framing_root.valid? && parts.all?{|part|part.model==framing_root.model}
      end
      raise Unsupported,'Support stock identity is duplicated' unless parts.map(&:persistent_id).uniq.length==parts.length
      raise Unsupported,'Actual support stock changed before certification' unless member_signature(primary_parts)==primary_stock_signature && member_signature(selected_parts)==selected_stock_signature
      actual_footprint_hash=Digest::SHA256.hexdigest(JSON.generate(parameters.fetch('perimeter_mm')))
      raise Unsupported,'Support footprint identity changed' unless actual_footprint_hash==footprint_hash
      proof=plan[:source_envelope_proof]
      raise Unsupported,'Trusted analytic source-envelope proof required' unless proof.is_a?(Hash) && proof[:affine_domain_coverage]==true && proof[:accepted_cells].is_a?(Integer) && proof[:accepted_cells]>0
      roof=CompoundRoof;planner=RoofTrussBlocks;solver=CompoundRoofFraming
      points=roof.parameter_points(parameters,include_finished_sections:false)
      raise Unsupported,'Weighted/stepped support representation unsupported' if %i[@roof_distance_offsets_mm @stepped_abutment_points @stepped_split_controls @abutment_ridge_height].any?{|key|points.instance_variable_get(key)}
      frames=parts.map{|part|local_frame(part,expected_root:framing_root)}.map(&:persistent_id).uniq
      raise Unsupported,'Support stock belongs to different framing assemblies' unless frames.one?
      raise Unsupported,'Support stock does not belong to its supplied framing owner' if framing_root && frames.first!=framing_root.persistent_id
      fields=plan.fetch(:fields);base=Float(parameters.fetch('perimeter_mm').first[2]);pitch=Float(parameters.fetch('pitch_degrees'))*Math::PI/180
      depth=Float(parameters.fetch('truss_chord_depth_mm',140));drop=depth/(2*Math.cos(pitch))+solver.roof_frame_seating_mm(parameters)
      tangent=Math.tan(pitch);spacing=Float(parameters.fetch('frame_spacing_mm',600));threshold=spacing*1.25
      raise Unsupported,'Finite positive native stock/pitch/spacing required' unless [depth,drop,tangent,spacing].all?{|value|value.finite? && value>0}
      cache={};inactive=Array(parameters['gable_edges'])+Array(parameters['abutment_edges'])
      height_at=lambda{|x,y|cache[[x,y]] ||= roof.roof_height_mm(x,y,points,inactive)}
      rectangles=footprint_rectangles(plan,parameters);axes=[];excluded=0
      parts.select{|part|top_member?(part)}.each do |part|
        raise Unsupported,'Surface support member is not closed actual stock' unless part.valid? && part.manifold?
        section=part.get_attribute(D,'section_mm');raise Unsupported,'Surface top depth differs from native profile stock' unless section.is_a?(Array) && (Float(section.first)-depth).abs<=EPS
        coordinates=JSON.parse(part.get_attribute(D,'member_coordinates_json') || 'null')
        segments=surface_axis_segments(coordinates:coordinates,planes:planner.member_planes(part),fields:fields,perimeter:parameters['perimeter_mm'],
          height_at:height_at,base:base,tangent:tangent,drop:drop,pid:part.persistent_id)
        excluded+=1 if segments.empty?;axes.concat(segments)
      end
      result=certify_rectangles(rectangles,axes,threshold:threshold,limits:limits)
      raise Unsupported,'Actual support stock changed during certification' unless member_signature(primary_parts)==primary_stock_signature && member_signature(selected_parts)==selected_stock_signature
      {whole_footprint_continuously_certified:result[:pass],maximum_support_distance_mm:result[:pass] ? result[:maximum_certified_upper_bound_mm] : nil,
       validator_predicate:PREDICATE,radial_threshold_mm:threshold,primary_stock_signature:primary_stock_signature,selected_stock_signature:selected_stock_signature,
       footprint_hash:actual_footprint_hash,continuous_partition_cells:result[:certified_cells],surface_axes_signature:Digest::SHA256.hexdigest(JSON.generate(axes)),
       valid_surface_axis_pieces:axes.length,excluded_non_surface_top_members:excluded,retained_surface_patch_count:Array(plan[:unframed_surface_patches]).length,
       certificate_detail:result,scope:'Continuous radial XY proximity to actual solid-clipped roof-height top axes only; finite bearing, contacts, capacity and unchanged normal coverage remain separate gates'}
    end
  end
end
