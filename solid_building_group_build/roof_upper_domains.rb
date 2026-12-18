# Exact affine upper-domain preparation. Standard Ruby only; no model,
# fixture paths, jobs, saved tables, timber construction, or validator changes.
require 'json'
require 'digest'
module SolidBuildingGroupBuild
module RoofUpperDomains
  extend self
  EPS=1e-7
  RECT_EPS=1e-6
  AREA_EPS=0.01
  CAPABILITY='finite_affine_receiver_union'
  def clone_data(value);Marshal.load(Marshal.dump(value));end
  def area(poly)
    return 0.0 if poly.length<3
    origin=poly.first
    poly.each_with_index.sum{|a,i|b=poly[(i+1)%poly.length];(a[0]-origin[0])*(b[1]-origin[1])-(b[0]-origin[0])*(a[1]-origin[1])}/2.0
  end
  def clean(poly)
    out=[];poly.each{|p|out<<p unless !out.empty? && (p[0]-out.last[0]).abs+(p[1]-out.last[1]).abs<=EPS}
    out.pop if out.length>1 && (out.first[0]-out.last[0]).abs+(out.first[1]-out.last[1]).abs<EPS
    out.length>=3 && area(out).abs>EPS ? out : []
  end
  def clip(poly,line)
    out=[]
    poly.each_with_index do |a,i|
      b=poly[(i+1)%poly.length];av=line[0]*a[0]+line[1]*a[1]+line[2];bv=line[0]*b[0]+line[1]*b[1]+line[2]
      out<<a if av>=-EPS
      if (av< -EPS && bv>EPS)||(av>EPS && bv< -EPS)
        t=av/(av-bv);out<<[a[0]+t*(b[0]-a[0]),a[1]+t*(b[1]-a[1])]
      end
    end
    clean(out)
  end
  def intersect(poly,lines)
    lines.each{|line|break if poly.empty?;poly=clip(poly,line)};poly
  end
  def subtract(poly,lines)
    pieces=[];inside=poly
    lines.each do |line|
      break if inside.empty?
      if line[0].abs+line[1].abs<EPS
        next if line[2]>=-EPS
        return pieces+[inside]
      end
      outside=clip(inside,line.map{|v|-v});pieces<<outside unless outside.empty?
      inside=clip(inside,line)
    end
    pieces
  end
  def rect_poly(rect);a,b=rect.values_at(:min,:max);[[a[0],a[1]],[b[0],a[1]],[b[0],b[1]],[a[0],b[1]]];end
  def rect_lines(rect);a,b=rect.values_at(:min,:max);[[1,0,-a[0]],[-1,0,b[0]],[0,1,-a[1]],[0,-1,b[1]]];end
  def polygon_lines(poly)
    sign=area(poly)>0 ? 1 : -1
    poly.each_with_index.map{|u,i|v=poly[(i+1)%poly.length];[-sign*(v[1]-u[1]),sign*(v[0]-u[0]),sign*((v[1]-u[1])*u[0]-(v[0]-u[0])*u[1])]}
  end
  def overlap(a,b)
    lo=2.times.map{|i|[a[:min][i],b[:min][i]].max};hi=2.times.map{|i|[a[:max][i],b[:max][i]].min}
    2.times.all?{|i|hi[i]-lo[i]>RECT_EPS} ? {min:lo,max:hi} : nil
  end
  def diff(a,b,shift=0);3.times.map{|i|a[i]-b[i]-(i==2 ? shift : 0)};end
  def forms(field);lo,hi=field.values_at(:virtual_min,:virtual_max);[[1.0,0.0,-lo[0]],[-1.0,0.0,hi[0]],[0.0,1.0,-lo[1]],[0.0,-1.0,hi[1]]];end
  def valid_regions(field);field.fetch(:height_regions).filter_map{|r|overlap(r,{min:field[:virtual_min],max:field[:virtual_max]})};end
  def rank(field);[-(field[:max][0]-field[:min][0])*(field[:max][1]-field[:min][1]),field[:id]];end
  def key(plane);plane.map{|v|v.round(6)};end
  def residual(subjects,cutters)
    pieces=subjects
    cutters.each{|c|pieces=pieces.flat_map{|p|subtract(p,polygon_lines(c))};break if pieces.empty?}
    pieces.sum{|p|area(p).abs}
  end
  def records(plan,minimum,emission:nil,budget:->(_n){})
    fields=plan.fetch(:fields);out=[];count=0
    fields.each do |field|
      own=forms(field)
      fields.each do |parent|
        next if parent.equal?(field)
        lower=forms(parent)
        bodies=emission ? Array(emission[field[:id]]).select{|row|row[:parent_id]==parent[:id]}.map{|row|row[:rect]} : parent.fetch(:body_regions)
        valid_regions(field).each do |source_rect|
          bodies.each do |body|
            region=overlap(source_rect,body);next unless region
            valid_regions(parent).each do |parent_rect|
              region2=overlap(region,parent_rect);next unless region2
              lower.each do |parent_plane|
                axis=parent_plane[0].abs>0 ? 0 : 1
                next if emission && !Array(emission[field[:id]]).any?{|r|r[:parent_id]==parent[:id] && r[:course_axis]==axis && r[:rect]==body}
                own.each do |source_plane|
                  lines=lower.map{|p|diff(p,parent_plane)}+own.map{|p|diff(p,source_plane)}+[diff(source_plane,parent_plane,minimum)]
                  seed=intersect(rect_poly(region2),lines);next if seed.empty?
                  pieces=[seed]
                  fields.each do |other|
                    next if other.equal?(field)
                    terms=forms(other);same=terms.any?{|term|term.zip(source_plane).all?{|a,b|(a-b).abs<EPS}}
                    next if same && (rank(field)<=>rank(other))==-1
                    valid_regions(other).each do |valid|
                      cutter=rect_lines(valid)+terms.map{|term|diff(term,source_plane)}
                      pieces=pieces.flat_map{|poly|subtract(poly,cutter)};break if pieces.empty?
                    end
                    break if pieces.empty?
                  end
                  pieces.each{|poly|out<<{field:field[:id],parent:parent[:id],course_axis:axis,parent_plane:parent_plane,source_plane:source_plane,polygon:poly,area_mm2:area(poly).abs}}
                  count+=1;budget.call(count)
                end
              end
            end
          end
        end
      end
    end
    out
  end
  def adjacent?(a,b)
    a.each_with_index.any? do |u,i|
      v=a[(i+1)%a.length];dx=v[0]-u[0];dy=v[1]-u[1];length=Math.hypot(dx,dy)
      next false if length<1e-6
      b.each_with_index.any? do |p,j|
        q=b[(j+1)%b.length]
        next false if [p,q].any?{|r|(dx*(r[1]-u[1])-dy*(r[0]-u[0])).abs/length>1e-5}
        first,last=[p,q].map{|r|(r[0]-u[0])*dx/length+(r[1]-u[1])*dy/length}.minmax
        [length,last].min-[0.0,first].max>1e-5
      end
    end
  end
  def components(rows)
    remaining=rows.dup;groups=[]
    until remaining.empty?
      group=[remaining.pop];changed=true
      while changed
        changed=false
        remaining.dup.each{|row|next unless group.any?{|old|adjacent?(row[:polygon],old[:polygon])};group<<row;remaining.delete(row);changed=true}
      end
      groups<<group
    end
    groups
  end
  def footprint_rectangles(polygon)
    raise 'Upper-domain proof requires a validated orthogonal physical footprint' unless polygon.each_with_index.all?{|a,i|b=polygon[(i+1)%polygon.length];(a[0]-b[0]).abs<=RECT_EPS||(a[1]-b[1]).abs<=RECT_EPS}
    polygon.map{|p|p[0]}.uniq.sort.each_cons(2).flat_map do |lo,hi|
      next [] if hi-lo<=RECT_EPS
      x=(lo+hi)/2
      ys=polygon.each_with_index.filter_map{|a,i|b=polygon[(i+1)%polygon.length];a[0]==b[0] || !x.between?(*[a[0],b[0]].minmax) ? nil : a[1]+(b[1]-a[1])*(x-a[0])/(b[0]-a[0])}.sort
      raise 'Physical footprint has unpaired crossings' if ys.length.odd?
      ys.each_slice(2).map{|a,b|{min:[lo,a],max:[hi,b]}}
    end
  end
  def input_signature(plan,parameters)
    fields=plan.fetch(:fields).map{|f|%i[id axis construction_axis virtual_min virtual_max min max control height_regions body_regions].to_h{|k|[k,f[k]]}}
    Digest::SHA256.hexdigest(JSON.generate([fields,parameters.fetch('perimeter_mm'),parameters.fetch('pitch_degrees'),plan[:unframed_surface_patches],plan[:source_envelope_proof]]))
  end
  def rows_signature(fields)
    rows=fields.map{|f|[f[:id],Array(f[:upper_course_relations]).map{|r|%i[parent_id receiver_section_ids receiver_plane rect axis course_axis].to_h{|k|[k,r[k]]}}]}
    Digest::SHA256.hexdigest(JSON.generate(rows))
  end
  def prepare(plan,parameters:,accepted_cells:nil,limits:{})
    upstream=plan[:source_envelope_proof]
    raise 'Exact accepted-cell source-envelope proof is required before upper handoff' unless upstream.is_a?(Hash) && upstream[:affine_domain_coverage]==true && upstream[:accepted_cells].is_a?(Integer) && upstream[:accepted_cells]>0
    raise 'Accepted-cell provenance count changed' if accepted_cells && accepted_cells.length!=upstream[:accepted_cells]
    fields=plan.fetch(:fields);raise 'Unique integer source identities required' unless fields.map{|f|f[:id]}.all?{|id|id.is_a?(Integer)} && fields.map{|f|f[:id]}.uniq.length==fields.length
    caps={equations:100_000,pieces:20_000,seconds:90.0}.merge(limits);started=Process.clock_gettime(Process::CLOCK_MONOTONIC)
    budget=->(n){raise 'Exact upper-domain equation budget exceeded' if n>caps[:equations];raise 'Exact upper-domain time budget exceeded' if Process.clock_gettime(Process::CLOCK_MONOTONIC)-started>caps[:seconds]}
    pitch=Float(parameters.fetch('pitch_degrees'));raise 'Finite pitched roof required' unless pitch.finite? && pitch>0 && pitch<90
    minimum=2/Math.tan(pitch*Math::PI/180)
    physical=footprint_rectangles(parameters.fetch('perimeter_mm')).map{|r|rect_poly(r)}
    bodies=fields.flat_map{|f|f.fetch(:body_regions)};patches=Array(plan[:unframed_surface_patches]).map{|r|r.fetch(:rect)}
    represented=(bodies+patches).map{|r|rect_poly(r)}
    body_missing=residual(physical,represented);body_extra=residual(represented,physical)
    collision=represented.each_with_index.sum{|p,i|represented.drop(i+1).sum{|q|area(intersect(p,polygon_lines(q))).abs}}
    raise 'Primary bodies and retained surface patches do not partition the real footprint' if body_missing>AREA_EPS||body_extra>AREA_EPS||collision>AREA_EPS
    required=records(plan,minimum,budget:budget);raise 'Exact upper-domain piece budget exceeded' if required.length>caps[:pieces]
    overlap_area=required.each_with_index.sum do |a,i|
      required.drop(i+1).select{|b|a[:parent]==b[:parent]}.sum{|b|area(intersect(a[:polygon],polygon_lines(b[:polygon]))).abs}
    end
    raise 'Upper plane ownership has positive-area multiplicity' if overlap_area>AREA_EPS
    raw=required.group_by{|r|[r[:field],r[:course_axis],key(r[:parent_plane])]};groups=raw.flat_map{|group,rows|components(rows).each_with_index.map{|part,index|[group+[index],part]}}
    by_id=fields.to_h{|f|[f[:id],f]};relations=Hash.new{|h,k|h[k]=[]};proof=[]
    groups.each do |(field_id,axis,plane,component),wanted_rows|
      receivers=wanted_rows.map{|r|r[:parent]}.uniq.sort;parent_bodies=receivers.flat_map{|id|by_id[id][:body_regions]};wanted=wanted_rows.map{|r|r[:polygon]}
      bounds={min:2.times.map{|i|[parent_bodies.map{|r|r[:min][i]}.min,wanted.flatten(1).map{|p|p[i]}.min].max},max:2.times.map{|i|[parent_bodies.map{|r|r[:max][i]}.max,wanted.flatten(1).map{|p|p[i]}.max].min}}
      accepted=nil;attempts=[]
      receivers.each do |anchor_id|
        anchor=by_id[anchor_id];next unless forms(anchor).any?{|p|key(p)==plane}
        rect=clone_data(bounds);lo,hi=anchor.values_at(:virtual_min,:virtual_max);cross=1-axis;half=(hi[cross]-lo[cross])/2.0
        if plane[axis]>0
          rect[:min][axis]=[rect[:min][axis],lo[axis]].max;rect[:max][axis]=[rect[:max][axis],(lo[axis]+hi[axis])/2,lo[axis]+half].min
        else
          rect[:min][axis]=[rect[:min][axis],(lo[axis]+hi[axis])/2,hi[axis]-half].max;rect[:max][axis]=[rect[:max][axis],hi[axis]].min
        end
        next unless 2.times.all?{|i|rect[:max][i]-rect[:min][i]>RECT_EPS}
        row={parent_id:anchor_id,receiver_section_ids:receivers,receiver_plane:plane,rect:rect,axis:axis,course_axis:axis}
        emission={field_id=>[row]};actual=records(plan,minimum,emission:emission,budget:budget).select{|r|r[:field]==field_id}
        polys=actual.select{|r|key(r[:parent_plane])==plane}.map{|r|r[:polygon]}
        missing=residual(wanted,polys);extra=residual(polys,wanted)+actual.reject{|r|key(r[:parent_plane])==plane}.sum{|r|r[:area_mm2]}
        attempts<<{anchor:anchor_id,missing_mm2:missing,extra_mm2:extra}
        if missing<=AREA_EPS && extra<=AREA_EPS
          accepted=row;break
        end
      end
      raise "No unchanged finite-profile reference covers source #{field_id} plane #{plane}" unless accepted
      relations[field_id]<<accepted;proof<<{source:field_id,axis:axis,plane:plane,component:component,receivers:receivers,attempts:attempts,missing_mm2:0.0,extra_mm2:0.0}
    end
    output=clone_data(plan)
    output[:fields].each{|field|field[:upper_course_relations]=relations[field[:id]]}
    capability={kind:CAPABILITY,version:1,input_sha256:input_signature(output,parameters),rows_sha256:rows_signature(output[:fields])}
    output[:fields].each{|field|field[:global_upper_source_ownership]=clone_data(capability)}
    protected_ok=fields.zip(output[:fields]).all?{|a,b|a.reject{|k,_|[:upper_course_relations,:global_upper_source_ownership].include?(k)}==b.reject{|k,_|[:upper_course_relations,:global_upper_source_ownership].include?(k)}}
    raise 'Upper-domain producer changed protected source or primary data' unless protected_ok
    {plan:output,proof:{domain_pieces:required.length,domain_area_mm2:required.sum{|r|r[:area_mm2]},overlap_mm2:overlap_area,receiver_groups:proof,
      body_and_patch_partition:{missing_mm2:body_missing,extra_mm2:body_extra,overlap_mm2:collision},accepted_cell_count:accepted_cells&.length,
      source_envelope_proof_retained:plan[:source_envelope_proof],unframed_surface_patches_retained:plan[:unframed_surface_patches],
      scope:'Exact affine upper-source and real-primary receiver domains; no timber/support/contact claim',protected_primary_data_unchanged:protected_ok,legacy_closed_flag_added:false},domains:required}
  end
  def validate_rows!(plan)
    fields=plan.fetch(:fields);by_id=fields.to_h{|field|[field.fetch(:id),field]}
    raise 'Measured upper handoff cannot enter a legacy tail-infill consumer' if fields.any?{|field|field[:tail_infill]}
    fields.each do |field|
      rows=field.fetch(:upper_course_relations);raise 'Measured upper relations must be an array' unless rows.is_a?(Array)
      seen=[]
      rows.each do |row|
        parent=by_id[row.fetch(:parent_id)];ids=row.fetch(:receiver_section_ids);plane=row.fetch(:receiver_plane);axis=row.fetch(:course_axis);rect=row.fetch(:rect)
        raise 'Measured upper receiver union is invalid' unless parent&&ids.is_a?(Array)&&!ids.empty?&&ids.uniq==ids&&ids.include?(parent[:id])&&ids.all?{|id|by_id[id]&&!by_id[id][:body_regions].empty?}
        raise 'Measured upper reference plane is invalid' unless [0,1].include?(axis)&&plane.is_a?(Array)&&plane.length==3&&plane.all?{|v|v.is_a?(Numeric)&&v.finite?}&&plane[1-axis].abs<=1e-9&&(plane[axis].abs-1).abs<=1e-9&&forms(parent).any?{|p|p.zip(plane).all?{|a,b|(a-b).abs<=1e-6}}
        raise 'Measured upper reference rectangle is invalid' unless rect.is_a?(Hash)&&[:min,:max].all?{|k|rect[k].is_a?(Array)&&rect[k].length==2&&rect[k].all?{|v|v.is_a?(Numeric)&&v.finite?}}&&2.times.all?{|i|rect[:max][i]>rect[:min][i]}
        signature=[row[:parent_id],ids.sort,plane,axis,rect]
        raise 'Measured upper domain is duplicated' if seen.include?(signature)
        seen<<signature
      end
    end
    true
  end
  def validate_capability!(plan,parameters)
    validate_rows!(plan)
    fields=plan.fetch(:fields);caps=fields.map{|f|f[:global_upper_source_ownership]}
    raise 'Mixed or missing global upper ownership capability' unless caps.all?{|c|c.is_a?(Hash)&&c==caps.first}
    cap=caps.first
    raise 'Global upper ownership capability changed' unless cap[:kind]==CAPABILITY&&cap[:version]==1&&cap[:input_sha256]==input_signature(plan,parameters)&&cap[:rows_sha256]==rows_signature(fields)
    true
  end
end

end
