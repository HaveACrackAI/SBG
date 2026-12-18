# frozen_string_literal: true
require 'json'
require_relative 'roof_upper_domains'
require_relative 'roof_terminal_receiver_handoff'

# Geometry-derived section preparation only. No entity, timber, file or UI writes.
# Existing successful planner routes must run before this optional fallback.
module SolidBuildingGroupBuild
  module MeasuredRoofSections
    extend self
    class Unsupported < ArgumentError; end

    module Source
      extend self
      EPS=1.0e-6
    
      def forms(field)
        lo,hi=field.values_at(:virtual_min,:virtual_max)
        [[1.0,0.0,-lo[0]],[-1.0,0.0,hi[0]],[0.0,1.0,-lo[1]],[0.0,-1.0,hi[1]]]
      end
      def value(plane,point)
        plane[0]*point[0]+plane[1]*point[1]+plane[2]
      end
      def clip(polygon,line)
        result=[]
        polygon.each_with_index do |a,index|
          b=polygon[(index+1)%polygon.length];av=value(line,a);bv=value(line,b)
          result<<a if av>=-EPS
          if (av < -EPS && bv > EPS) || (av > EPS && bv < -EPS)
            t=av/(av-bv);result<<[a[0]+t*(b[0]-a[0]),a[1]+t*(b[1]-a[1])]
          end
        end
        result.uniq
      end
      def region_lines(rect)
        a,b=rect.values_at(:min,:max)
        [[1,0,-a[0]],[-1,0,b[0]],[0,1,-a[1]],[0,-1,b[1]]]
      end
      def restricted(polygon,lines)
        lines.reduce(polygon){|poly,line|poly.empty? ? [] : clip(poly,line)}
      end
      def affine(cell,height_at)
        a=cell.first
        triple=cell.drop(1).combination(2).find do |b,c|
          ((b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0])).abs>EPS
        end
        raise Unsupported,'Accepted partition has a degenerate cell' unless triple
        b,c=triple;ha,hb,hc=[a,b,c].map{|point|height_at.call(*point)}
        determinant=(b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0])
        x=((hb-ha)*(c[1]-a[1])-(hc-ha)*(b[1]-a[1]))/determinant
        y=((b[0]-a[0])*(hc-ha)-(c[0]-a[0])*(hb-ha))/determinant
        plane=[x,y,ha-x*a[0]-y*a[1]]
        probes=cell+cell.each_with_index.map{|u,i|v=cell[(i+1)%cell.length];[(u[0]+v[0])/2,(u[1]+v[1])/2]}+
          [[cell.sum(&:first)/cell.length,cell.sum(&:last)/cell.length]]
        raise Unsupported,'Accepted partition cell is not one affine roof plane' unless probes.all?{|p|(value(plane,p)-height_at.call(*p)).abs<=0.001}
        plane
      end
      def active_pieces(field,cell,rect)
        terms=forms(field);bounded=restricted(cell,region_lines(rect)+region_lines(min:field[:virtual_min],max:field[:virtual_max]))
        terms.filter_map do |plane|
          polygon=restricted(bounded,terms.map{|other|other.zip(plane).map{|a,b|a-b}})
          [plane,polygon] if polygon.length>=3
        end
      end
    
      def extract(parameters:,network:,cells:,height_at:,planner:,geometry:)
        raise Unsupported,'Exact accepted roof cells and height oracle are required' unless cells.is_a?(Array) && !cells.empty? && height_at.respond_to?(:call)
        raise Unsupported,'Combined gable/insert/stepped sources are unsupported' unless %w[gable_edges insert_gables].all?{|key|Array(parameters[key]).empty?} && !parameters['stepped_abutment_layout']
        polygon=parameters.fetch('perimeter_mm');walls=Array(parameters['abutment_edges'])
        raise Unsupported,'Nonorthogonal physical boundary' unless polygon.each_with_index.all?{|a,i|b=polygon[(i+1)%polygon.length];(a[0]-b[0]).abs<EPS || (a[1]-b[1]).abs<EPS}
        tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180);base=polygon.first[2]
        raise Unsupported,'Positive roof pitch required' unless tangent>0
        vertices=cells.flatten(1).uniq
        controls=Array(network['ridge']).map do |a,b|
          raise Unsupported,'Measured ridge must be horizontal and orthogonal' unless (a[2]-b[2]).abs<0.001 && ((a[0]-b[0]).abs<0.001 || (a[1]-b[1]).abs<0.001)
          {a:a.first(2),b:b.first(2),height:(a[2]-base)/tangent,source: :ridge}
        end
        walls.each do |index|
          a,b=polygon.values_at(index,(index+1)%polygon.length);axis=(a[0]-b[0]).abs>(a[1]-b[1]).abs ? 0 : 1
          points=vertices.select{|q|geometry.on_segment?(a.first(2),b.first(2),q)}.sort_by{|q|q[axis]}
          runs=[]
          points.each_cons(2) do |u,v|
            uh,vh=[u,v].map{|q|height_at.call(*q)}
            next unless uh>0.1 && (uh-vh).abs<0.001 && v[axis]-u[axis]>0.001
            if runs.last && (runs.last[:b][axis]-u[axis]).abs<0.001 && (runs.last[:height]-uh).abs<0.001
              runs.last[:b]=v
            else
              runs<<{a:u,b:v,height:uh,source: :wall,wall_edge:index}
            end
          end
          controls.concat(runs)
          points.each_cons(3) do |u,v,w|
            h=height_at.call(*v)
            controls<<{a:v,b:v,height:h,source: :wall_peak,wall_edge:index} if h>0.1 && h>height_at.call(*u)+0.001 && h>height_at.call(*w)+0.001
          end
        end
        fields=controls.each_with_index.map do |control,id|
          a,b=control.values_at(:a,:b);h=control[:height]
          {id:id,axis:(a[0]-b[0]).abs>(a[1]-b[1]).abs ? 0 : 1,
           virtual_min:2.times.map{|i|[a[i],b[i]].min-h},virtual_max:2.times.map{|i|[a[i],b[i]].max+h},control:control}
        end
        accepted=cells.map{|cell|[cell,affine(cell,height_at)]};rectangles=planner.rectangles(polygon,0)
        fields.each do |field|
          field[:height_regions]=rectangles.select do |rect|
            accepted.all? do |cell,actual|
              active_pieces(field,cell,rect).all? do |plane,piece|
                geometry.area(piece).abs<=EPS || piece.all?{|point|value(plane,point)<=value(actual,point)+0.001}
              end
            end
          end
        end
        equality=fields.to_h do |field|
          patches=accepted.map do |cell,actual|
            field[:height_regions].flat_map do |rect|
              active_pieces(field,cell,rect).filter_map do |plane,piece|
                piece if geometry.area(piece).abs>EPS && piece.all?{|p|(value(plane,p)-value(actual,p)).abs<=0.001}
              end
            end
          end
          [field[:id],patches]
        end
        covers=lambda do |selection|
          accepted.each_with_index.all? do |(cell,_),index|
            remaining=geometry.subtract(geometry.triangles(cell),selection.flat_map{|f|equality.fetch(f[:id])[index]})
            remaining.sum{|poly|geometry.area(poly).abs}<=0.001
          end
        end
        raise Unsupported,'Measured source envelope does not exactly cover accepted roof cells' unless covers.call(fields)
        selected=fields.dup
        fields.sort_by{|f|[f[:control][:height],f[:control][:source]==:wall_peak ? 0 : 1,f[:virtual_min],f[:virtual_max]]}.each do |field|
          rest=selected-[field];selected=rest if covers.call(rest)
        end
        {fields:selected,parameters:parameters,network:network,proof:{accepted_cells:cells.length,
          raw_controls:fields.length,retained_controls:selected.length,affine_domain_coverage:true,
          assumption:'Supplied cells are the complete trusted analytic precise_partition_cells arrangement',
          scope:'Exact polygon union conditional on accepted analytic cells; no timber/contact/native-body claim'}}
      end
    end

    module Ownership
      extend self
      EPS=1.0e-5
      def duplicate(value);Marshal.load(Marshal.dump(value));end
      def contains?(rect,point);2.times.all?{|i|point[i].between?(rect[:min][i]-EPS,rect[:max][i]+EPS)};end
      def area(rects);rects.sum{|r|(r[:max][0]-r[:min][0])*(r[:max][1]-r[:min][1])};end
      def distance(a,b);Math.sqrt(a.zip(b).sum{|x,y|(x-y)**2});end
      def same_edge?(a,b)
        [a.zip(b).map{|x,y|distance(x,y)}.max,a.zip(b.reverse).map{|x,y|distance(x,y)}.max].min<=1.0e-6
      end
      def on_edge?(point,edge)
        a,b=edge;vector=b.zip(a).map{|x,y|x-y};den=vector.sum{|v|v*v}
        return distance(point,a)<=EPS if den<EPS**2
        t=point.zip(a,vector).sum{|p,x,v|(p-x)*v}/den
        t.between?(-EPS,1+EPS) && distance(point,a.zip(vector).map{|x,v|x+t*v})<=EPS
      end
      def intersection(a,b)
        lo=2.times.map{|i|[a[:min][i],b[:min][i]].max};hi=2.times.map{|i|[a[:max][i],b[:max][i]].min}
        {min:lo,max:hi} if 2.times.all?{|i|hi[i]-lo[i]>EPS}
      end
      def subtract(a,b)
        z=intersection(a,b);return [duplicate(a)] unless z
        lo,hi=a.values_at(:min,:max);u,v=z.values_at(:min,:max)
        [[lo,[u[0],hi[1]]],[[v[0],lo[1]],hi],[[u[0],lo[1]],[v[0],u[1]]],[[u[0],v[1]],[v[0],hi[1]]]].filter_map do |x,y|
          {min:x.dup,max:y.dup} if 2.times.all?{|i|y[i]-x[i]>EPS}
        end
      end
      def merge(rects)
        result=duplicate(rects)
        loop do
          pair=result.each_index.to_a.combination(2).find do |i,j|
            a,b=result.values_at(i,j)
            2.times.any? do |axis|
              cross=1-axis
              (a[:min][cross]-b[:min][cross]).abs<EPS && (a[:max][cross]-b[:max][cross]).abs<EPS &&
                [(a[:max][axis]-b[:min][axis]).abs,(b[:max][axis]-a[:min][axis]).abs].min<EPS
            end
          end
          break unless pair
          a,b=result.values_at(*pair);joined={min:2.times.map{|i|[a[:min][i],b[:min][i]].min},max:2.times.map{|i|[a[:max][i],b[:max][i]].max}}
          pair.sort.reverse.each{|i|result.delete_at(i)};result<<joined
        end
        result
      end
      def refresh(fields)
        fields.each do |field|
          rects=field[:body_regions];axis=1-field.fetch(:construction_axis,field[:axis]);cross=1-axis
          stations=rects.flat_map{|r|[:min,:max].map{|key|r[key][axis].round(6)}}.uniq.sort;active={};finished=[]
          stations.each_cons(2) do |lo,hi|
            mid=(lo+hi)/2;spans=rects.select{|r|r[:min][axis]<mid && r[:max][axis]>mid}.map{|r|[r[:min][cross],r[:max][cross]]}.sort
            joined=[];spans.each{|a,b|!joined.empty? && a<=joined.last[1]+EPS ? joined.last[1]=[joined.last[1],b].max : joined<<[a,b]}
            next_active={}
            joined.each do |a,b|
              key=[a.round(6),b.round(6)];rect=active.delete(key)
              unless rect
                rect={min:[0.0,0.0],max:[0.0,0.0]};rect[:min][axis]=lo;rect[:min][cross]=a;rect[:max][cross]=b
              end
              rect[:max][axis]=hi;next_active[key]=rect
            end
            finished.concat(active.values);active=next_active
          end
          field[:body_regions]=finished+active.values;next if field[:body_regions].empty?
          field[:min]=2.times.map{|i|field[:body_regions].map{|r|r[:min][i]}.min};field[:max]=2.times.map{|i|field[:body_regions].map{|r|r[:max][i]}.max}
        end
        fields.select{|field|field[:body_regions].empty?}.each{|field|field[:min]=field[:virtual_min].dup;field[:max]=field[:virtual_max].dup}
      end
      def transfer(fields,recipient,bounds)
        moved=[]
        fields.reject{|f|f.equal?(recipient)}.each do |field|
          field[:body_regions]=field[:body_regions].flat_map do |rect|
            common=intersection(rect,bounds);moved<<common if common;subtract(rect,bounds)
          end
        end
        recipient[:body_regions].concat(moved);refresh(fields);area(moved)
      end
      def separate_micro_surface_patches(plan,parameters,network)
        result=duplicate(plan)
        raise Unsupported,'Exact source proof required for micro-patch classification' unless result.dig(:source_envelope_proof,:affine_domain_coverage)
        patches=(result[:unframed_surface_patches] ||= []);threshold=Float(parameters.fetch('frame_spacing_mm',600))/2
        result[:fields].each do |field|
          ridge=ridge_for(field,parameters,network);next unless ridge && !field[:body_regions].empty?
          next if ridge.any?{|q|field[:body_regions].any?{|r|contains?(r,q)}}
          bounds={min:2.times.map{|i|field[:body_regions].map{|r|r[:min][i]}.min},max:2.times.map{|i|field[:body_regions].map{|r|r[:max][i]}.max}}
          next unless 2.times.all?{|i|bounds[:max][i]-bounds[:min][i]<threshold-EPS}
          field[:body_regions].each do |rect|
            patches<<{source:field[:id],rect:duplicate(rect),reason:'Small surface patch; full stock family not presumed',
                      required_gate:'Continuous actual surface-top support and native bearing/contact certificate',support_certificate:nil}
          end
          field[:body_regions]=[]
        end
        refresh(result[:fields]);result[:ready_for_native]=false;result
      end
      def surface_patch_certificate(patches,valid_surface_segments,spacing)
        raise Unsupported,'Unchanged positive support spacing required' unless spacing>0
        patches.map do |patch|
          rect=patch.fetch(:rect)
          corners=[rect[:min],rect[:max],[rect[:min][0],rect[:max][1]],[rect[:max][0],rect[:min][1]]]
          choices=valid_surface_segments.map do |segment|
            a,b=segment.values_at(:a,:b);vector=b.zip(a).map{|x,y|x-y};denominator=vector.sum{|v|v*v}
            bound=corners.map do |q|
              t=denominator>EPS**2 ? [[q.zip(a,vector).sum{|v,x,delta|(v-x)*delta}/denominator,0.0].max,1.0].min : 0.0
              distance(q,a.zip(vector).map{|x,delta|x+t*delta})
            end.max
            [bound,segment]
          end
          best=choices.min_by(&:first)
          raise Unsupported,'No continuous actual top-support bound for whole patch' unless best && best.first<=spacing+EPS
          {source:patch[:source],rect:duplicate(rect),support_member_pid:best.last[:pid],entire_rectangle_distance_bound_mm:best.first,
           unchanged_threshold_mm:spacing,basis:'Convex distance to one actual height-valid solid-clipped top segment',
           input_contract:'Caller must bind independently validated axes to the same roof parameters and actual export hashes',native_bearing_and_contact:'Separate required gate'}
        end
      end
      def ridge_for(field,parameters,network)
        control=field[:control];return unless control[:source].to_s=='ridge'
        z=parameters['perimeter_mm'].first[2]+control[:height]*Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180)
        source=[:a,:b].map{|key|[*control[key],z]};matches=network.fetch('ridge').select{|edge|same_edge?(source,edge)}
        raise Unsupported,'Measured ridge has no unique actual identity' unless matches.one?
        matches.first
      end
      def seed(packet,planner)
        fields=duplicate(packet.fetch(:fields));parameters=packet.fetch(:parameters);network=packet.fetch(:network)
        real=fields.filter_map{|f|edge=ridge_for(f,parameters,network);[f,edge] if edge}
        raise Unsupported,'Connected measured ridge sources required' if real.length<2
        size=->(f){(f[:virtual_max][0]-f[:virtual_min][0])*(f[:virtual_max][1]-f[:virtual_min][1])}
        maximum=real.map{|f,_|size.call(f)}.max;main=real.select{|f,_|(size.call(f)-maximum).abs<0.01}
        raise Unsupported,'Largest real ridge source is ambiguous' unless main.one?
        primary,primary_ridge=main.first
        raise Unsupported,'Largest ridge is not highest' if real.any?{|f,_|f[:control][:height]>primary[:control][:height]+EPS}
        links=real.reject{|f,_|f.equal?(primary)}.flat_map do |other,ridge|
          network.fetch('hip').filter_map do |hip|
            [distance(*hip),other,hip] if [hip,hip.reverse].any?{|a,b|on_edge?(a,primary_ridge) && on_edge?(b,ridge)}
          end
        end.sort_by(&:first)
        raise Unsupported,'No finite real ridge junction' if links.empty?
        nearest=links.first
        raise Unsupported,'Nearest real ridge companion is ambiguous' unless links.select{|item|(item.first-nearest.first).abs<EPS}.map{|item|item[1][:id]}.uniq.one?
        secondary=nearest[1];rest=fields.reject{|f|f.equal?(secondary)}
        raise Unsupported,'Initial source priority is ambiguous' if rest.combination(2).any?{|a,b|(a[:control][:height]-b[:control][:height]).abs<EPS}
        order=[secondary]+rest.sort_by{|f|-f[:control][:height]};polygon=parameters.fetch('perimeter_mm')
        xs=(polygon.map(&:first)+fields.flat_map{|f|[f[:virtual_min][0],f[:virtual_max][0]]}).uniq.sort
        ys=(polygon.map{|p|p[1]}+fields.flat_map{|f|[f[:virtual_min][1],f[:virtual_max][1]]}).uniq.sort
        fields.each{|f|f[:body_regions]=[];f[:construction_axis]=f[:axis]}
        xs.each_cons(2) do |x0,x1|
          ys.each_cons(2) do |y0,y1|
            next if [x1-x0,y1-y0].min<=EPS
            point=[(x0+x1)/2,(y0+y1)/2];next unless planner.inside?(*point,polygon)
            owner=order.find{|f|contains?({min:f[:virtual_min],max:f[:virtual_max]},point) && f[:height_regions].any?{|r|contains?(r,point)}}
            raise Unsupported,'Measured sources leave physical body uncovered' unless owner
            owner[:body_regions]<<{min:[x0,y0],max:[x1,y1]}
          end
        end
        refresh(fields)
        [{fields:fields,complete_primary_section:primary[:id],secondary_ridge_source:secondary[:id],source_envelope_proof:packet[:proof]}, {primary:primary[:id],secondary:secondary[:id],actual_junction:nearest[2]}]
      end
      def internal_joint_ordinate(parameters,joint,axis)
        value=Float(joint);raw=parameters['wall_footprint_mm']
        raise Unsupported,'Finite internal joint and orthogonal axis required' unless value.finite? && [0,1].include?(axis)
        return value unless raw.is_a?(Array) && !raw.empty?
        anchors=raw.map{|point|Float(point.fetch(axis))}.uniq
        raise Unsupported,'Finite raw wall footprint required' if anchors.any?{|v|!v.finite?}
        distances=anchors.map{|anchor|[anchor,(value-anchor).abs]}
        nearest=distances.map(&:last).min
        choices=distances.select{|_,distance|(distance-nearest).abs<=EPS}
        return value unless choices.one?
        anchor=choices.first.first;relative=value-anchor
        rounded=relative.round(1) # Existing planner precision, relative to original input.
        return value unless (relative-rounded).abs<=EPS
        candidate=anchor+rounded
        (candidate-value).abs<=EPS ? candidate : value
      end
      def entry_clearance(planner,parameters,field,bounds,axis,side,joint)
        trial=field.merge(min:bounds[:min].dup,max:bounds[:max].dup,body_regions:[bounds])
        width=Float(parameters.fetch('member_width_mm',45));spacing=Float(parameters.fetch('frame_spacing_mm',600))
        stations=planner.regional_primary_stations([],trial,{'_abutment_physical_parameters'=>parameters},axis,spacing)
        station=side==:min ? stations.select{|s|s>joint}.min : stations.select{|s|s<joint}.max
        raise Unsupported,'Existing stock setout has no entry course' unless station
        clearance=(station-joint).abs-width/2
        raise Unsupported,'Existing entry clearance is invalid' unless clearance.finite? && clearance>=0
        clearance
      end
      def touching_ridge_entries(fields,parameters,network,planner)
        manual=parameters.fetch(RoofEaveLengths::MANUAL_BOUNDARIES,{})
        return [] if manual.empty?
        raise Unsupported,'Invalid manual boundary entry provenance' unless RoofEaveLengths.valid_manual_boundaries?(parameters)
        protected=fields.map{|f|f.slice(:id,:axis,:construction_axis,:control,:virtual_min,:virtual_max,:height_regions)}
        controls=fields.flat_map{|f|[:a,:b].filter_map{|key|point=f[:control][key];[f,point] if f[:body_regions].any?{|r|contains?(r,point)}}}
        before=area(fields.flat_map{|f|f[:body_regions]});proposals=[]
        fields.each do |field|
          ridge=ridge_for(field,parameters,network);next unless ridge && !field[:body_regions].empty?
          axis=field[:axis];next unless field[:construction_axis]==axis
          ridge.each do |point|
            [:min,:max].each do |side|
              next unless (point[axis]-field[side][axis]).abs<=EPS && field[:body_regions].any?{|r|contains?(r,point)}
              incoming=network.fetch('hip').filter_map do |hip|
                terminal=hip.find{|q|3.times.all?{|i|(q[i]-point[i]).abs<=EPS}}
                next unless terminal
                other=hip.find{|q|3.times.any?{|i|(q[i]-point[i]).abs>EPS}}
                next unless other && other[2]>point[2]+EPS && (side==:max ? other[axis]>point[axis]+EPS : other[axis]<point[axis]-EPS)
                sources=fields.reject{|f|f.equal?(field)}.select do |f|
                  real=ridge_for(f,parameters,network)
                  real && on_edge?(other,real) && f[:control][:height]>field[:control][:height]+EPS
                end
                raise Unsupported,'Incoming ridge source is ambiguous' unless sources.one?
                [hip,sources.first]
              end
              next if incoming.empty?
              raise Unsupported,'Incoming receiver endpoint is ambiguous' unless incoming.one?
              bounds={min:field[:min].dup,max:field[:max].dup};joint=internal_joint_ordinate(parameters,point[axis],axis)
              clearance=entry_clearance(planner,parameters,field,bounds,axis,side,joint)
              raise Unsupported,'Touching ridge entry has no finite clearance' unless clearance.finite? && clearance>EPS
              strip=duplicate(bounds);strip[side==:max ? :min : :max][axis]=joint;strip[side][axis]=joint+(side==:max ? clearance : -clearance)
              virtual={min:field[:virtual_min],max:field[:virtual_max]}
              raise Unsupported,'Touching ridge entry leaves actual virtual source' unless [:min,:max].all?{|key|contains?(virtual,strip[key])}
              donors=fields.reject{|f|f.equal?(field)}.select{|f|f[:body_regions].any?{|r|intersection(r,strip)}}
              raise Unsupported,'Touching ridge entry requires its unique incoming donor' unless donors.one? && donors.first.equal?(incoming.first.last)
              donor_ridge=ridge_for(donors.first,parameters,network)
              if donor_ridge
                direction=2.times.select{|i|(donor_ridge[1][i]-donor_ridge[0][i]).abs>EPS}
                raise Unsupported,'Touching ridge donor control is not orthogonal' unless direction.one?
                run=direction.first;cross=1-run;lo,hi=donor_ridge.map{|q|q[run]}.minmax
                through=donor_ridge.first[cross]>strip[:min][cross]+EPS && donor_ridge.first[cross]<strip[:max][cross]-EPS
                overlap=[hi,strip[:max][run]].min-[lo,strip[:min][run]].max
                raise Unsupported,'Touching entry steals donor actual ridge segment' if through && overlap>EPS
              end
              covered=area(donors.first[:body_regions].filter_map{|r|intersection(r,strip)})
              raise Unsupported,'Touching ridge donor does not cover complete entry strip' unless (covered-area([strip])).abs<=0.01
              proposals<<[field,strip,{kind: :touching_actual_ridge,source:field[:id],donor:donors.first[:id],axis:axis,entry_side:side,receiving_plane:joint,internal_body_plane:strip[side][axis],existing_clearance_mm:clearance}]
            end
          end
        end
        raise Unsupported,'Touching ridge entries compete' if proposals.combination(2).any?{|a,b|a.first.equal?(b.first) || intersection(a[1],b[1])}
        proposals.each do |field,strip,event|
          event[:transferred_area_mm2]=transfer(fields,field,strip)
          raise Unsupported,'Touching ridge strip area changed' unless (event[:transferred_area_mm2]-area([strip])).abs<=0.01
        end
        raise Unsupported,'Touching entry changed protected source geometry' unless protected==fields.map{|f|f.slice(:id,:axis,:construction_axis,:control,:virtual_min,:virtual_max,:height_regions)}
        raise Unsupported,'Touching entry stole a real control' unless controls.all?{|f,q|f[:body_regions].any?{|r|contains?(r,q)}}
        raise Unsupported,'Touching entry bodies overlap' if fields.flat_map{|f|f[:body_regions]}.combination(2).any?{|a,b|intersection(a,b)}
        raise Unsupported,'Touching entry changed physical area' unless (before-area(fields.flat_map{|f|f[:body_regions]})).abs<=0.01
        proposals.map(&:last)
      end
      def ridge_intervals(ridge,bodies,eps)
        a,b=ridge;vector=b.zip(a).map{|x,y|x-y};length=Math.hypot(*vector.first(2))
        raise Unsupported,'Finite actual ridge required' unless length>eps
        t_eps=eps/length;intervals=bodies.filter_map do |rect|
          lo=0.0;hi=1.0
          2.times do |axis|
            if vector[axis].abs<=eps
              hi=-1.0 unless a[axis].between?(rect[:min][axis]-eps,rect[:max][axis]+eps)
            else
              first,last=[:min,:max].map{|key|(rect[key][axis]-a[axis])/vector[axis]}.minmax
              lo=[lo,first].max;hi=[hi,last].min
            end
          end
          [lo,hi] if hi>=lo
        end.sort
        intervals.each_with_object([]) do |item,result|
          if !result.empty? && item.first<=result.last.last+t_eps
            result.last[1]=[result.last.last,item.last].max
          else
            result<<item.dup
          end
        end
      end
      def preserve_ridge_intervals!(ridge,covered,bodies,eps)
        retained=ridge_intervals(ridge,bodies,eps)
        t_eps=eps/Math.hypot(ridge.last[0]-ridge.first[0],ridge.last[1]-ridge.first[1])
        raise Unsupported,'Previously covered real ridge interval stolen' unless covered.all?{|lo,hi|retained.any?{|a,b|a<=lo+t_eps && b>=hi-t_eps}}
      end
      def shared_wall_control_body_entries(plan,parameters,network)
        domains=RoofUpperDomains;eave=RoofEaveLengths
        return [] if parameters.fetch(eave::MANUAL_BOUNDARIES,{}).empty?
        raise Unsupported,'Exact affine source-envelope proof required' unless plan.dig(:source_envelope_proof,:affine_domain_coverage)==true
        raise Unsupported,'Validated manual route required' if parameters.fetch(eave::MANUAL_BOUNDARIES,{}).empty? || !eave.valid_manual_boundaries?(parameters)
        fields=plan.fetch(:fields);eps=EPS
        protected=Marshal.dump(fields.map{|f|f.slice(:id,:axis,:construction_axis,:control,:virtual_min,:virtual_max,:height_regions,:height_controls,:height_network)})
        ridges=fields.filter_map do |f|
          ridge=ridge_for(f,parameters,network)
          [f,ridge,ridge_intervals(ridge,f[:body_regions],eps)] if ridge
        end
        before=area(fields.flat_map{|f|f[:body_regions]});proposals=[]
        fields.each do |recipient|
          c=recipient[:control];next unless c[:source].to_s=='wall' && recipient[:body_regions].empty? && recipient[:axis]==recipient[:construction_axis]
          edge=Integer(c.fetch(:wall_edge));next unless Array(parameters['abutment_edges']).include?(edge)
          owners=parameters.fetch('abutment_wall_pids',{});pids=Array(owners[edge.to_s] || owners[edge])
          next if pids.empty?;raise Unsupported,'Actual wall PID required' unless pids.all?{|pid|pid.is_a?(Integer) && pid>0}
          axis=recipient[:axis];cross=1-axis;a,b=c.values_at(:a,:b);lo,hi=[a[axis],b[axis]].minmax
          raise Unsupported,'Wall control not finite along existing construction axis' unless hi-lo>eps && (a[cross]-b[cross]).abs<=eps
          wall_a=parameters.fetch('perimeter_mm').fetch(edge);wall_b=parameters.fetch('perimeter_mm').fetch((edge+1)%parameters['perimeter_mm'].length)
          raise Unsupported,'Real wall edge differs from control' unless same_edge?([a,b],[wall_a.first(2),wall_b.first(2)])
          matches=fields.reject{|f|f.equal?(recipient)}.flat_map do |donor|
            donor[:body_regions].filter_map do |rect|
              next unless (rect[:min][axis]-lo).abs<=eps && (rect[:max][axis]-hi).abs<=eps
              side=[:min,:max].find{|key|(rect[key][cross]-a[cross]).abs<=eps};next unless side
              next unless [:min,:max].all?{|key|contains?({min:recipient[:virtual_min],max:recipient[:virtual_max]},rect[key])}
              valid_area=area(recipient[:height_regions].filter_map{|r|intersection(r,rect)})
              next unless (valid_area-area([rect])).abs<=0.01
              own=domains.forms(recipient);lower=domains.forms(donor)
              shared=own.product(lower).any?{|x,y|x.zip(y).all?{|u,v|(u-v).abs<=eps}}
              next unless shared
              # Partition donor's minimum affine envelope; every recipient plane must
              # stay at/above it over every vertex, proving full-rectangle dominance.
              dominates=lower.all? do |plane|
                poly=domains.intersect(domains.rect_poly(rect),lower.map{|term|domains.diff(term,plane)})
                poly.all?{|q|own.all?{|term|((term[0]-plane[0])*q[0]+(term[1]-plane[1])*q[1]+term[2]-plane[2])>=-eps}}
              end
              next unless dominates
              [recipient,donor,rect,{recipient:recipient[:id],donor:donor[:id],actual_wall_edge:edge,actual_wall_pids:pids,rect:Marshal.load(Marshal.dump(rect)),shared_affine_plane:true,whole_rectangle_recipient_height_not_lower:true}]
            end
          end
          raise Unsupported,'Shared wall-body ownership is ambiguous' if matches.length>1
          proposals.concat(matches)
        end
        raise Unsupported,'Shared wall transfers compete' if proposals.combination(2).any?{|a,b|intersection(a[2],b[2])}
        proposals.each do |recipient,donor,rect,event|
          event[:transferred_area_mm2]=transfer(fields,recipient,rect)
          raise Unsupported,'Whole original wall-body rectangle not retained' unless (event[:transferred_area_mm2]-area([rect])).abs<=0.01
        end
        raise Unsupported,'Protected geometry changed' unless protected==Marshal.dump(fields.map{|f|f.slice(:id,:axis,:construction_axis,:control,:virtual_min,:virtual_max,:height_regions,:height_controls,:height_network)})
        raise Unsupported,'Physical area changed' unless (before-area(fields.flat_map{|f|f[:body_regions]})).abs<=0.01
        raise Unsupported,'Bodies overlap' if fields.flat_map{|f|f[:body_regions]}.combination(2).any?{|a,b|intersection(a,b)}
        ridges.each do |f,ridge,covered|
          preserve_ridge_intervals!(ridge,covered,f[:body_regions],eps)
        end
        proposals.map(&:last)
      end
      def bodies(plan,parameters,network,planner)
        result=duplicate(plan);fields=result.fetch(:fields);events=[];before=area(fields.flat_map{|f|f[:body_regions]})
        raise Unsupported,'Starting bodies overlap' if fields.flat_map{|f|f[:body_regions]}.combination(2).any?{|a,b|intersection(a,b)}
        primary=fields.find{|f|f[:id]==result.fetch(:complete_primary_section)};ridge=ridge_for(primary,parameters,network)
        axis=primary[:axis];cross=1-axis;point=2.times.map{|i|(ridge.first[i]+ridge.last[i])/2}
        unless primary[:body_regions].any?{|r|contains?(r,point)}
          intervals=primary[:body_regions].select{|r|point[axis]>r[:min][axis] && point[axis]<r[:max][axis]}.map{|r|[r[:min][cross],r[:max][cross]]}
          signs=intervals.map{|a,b|a>point[cross] ? 1 : b<point[cross] ? -1 : 0}.uniq
          raise Unsupported,'Primary receiving side is ambiguous' unless signs.one? && signs.first!=0
          direction=signs.first
          choices=fields.reject{|f|f.equal?(primary)}.flat_map do |other|
            companion=ridge_for(other,parameters,network);next [] unless companion
            network.fetch('hip').flat_map do |hip|
              [hip,hip.reverse].filter_map do |a,b|
                distance=(point[cross]-b[cross])*direction
                [distance,other,b[cross]] if distance>EPS && on_edge?(a,ridge) && on_edge?(b,companion)
              end
            end
          end.sort_by(&:first)
          raise Unsupported,'No real ridge seam' if choices.empty?
          nearest=choices.first
          raise Unsupported,'Competing real ridge seams' unless choices.select{|item|(item.first-nearest.first).abs<EPS}.map{|item|[item[1][:id],item[2].round(6)]}.uniq.one?
          donor=nearest[1];seam=nearest[2];moved=[]
          donor[:body_regions].each do |rect|
            cut=duplicate(rect);cut[direction>0 ? :min : :max][cross]=seam;part=intersection(rect,cut);moved<<part if part
          end
          raise Unsupported,'Real seam does not meet donor' if moved.empty?
          moved.each{|cut|donor[:body_regions]=donor[:body_regions].flat_map{|r|subtract(r,cut)}}
          primary[:body_regions].concat(moved);refresh(fields);events<<{kind: :primary_real_junction,source:primary[:id],donor:donor[:id],axis:cross,datum:seam}
        end
        fields.each do |field|
          control=field[:control];next unless control[:source].to_s=='wall' && !field[:body_regions].empty?
          axis=field[:axis];first,last=[:a,:b].map{|key|control[key][axis]}.minmax
          lo=field[:body_regions].map{|r|r[:min][axis]}.min;hi=field[:body_regions].map{|r|r[:max][axis]}.max
          side=hi<first-EPS ? :max : lo>last+EPS ? :min : nil;next unless side
          bounds={min:field[:min].dup,max:field[:max].dup};joint=side==:max ? first : last;bounds[side][axis]=joint
          clearance=entry_clearance(planner,parameters,field,bounds,axis,side,joint)
          bounds[side][axis]=joint+(side==:max ? clearance : -clearance)
          moved=transfer(fields,field,bounds);events<<{kind: :measured_wall_flat_entry,source:field[:id],axis:axis,receiving_plane:joint,internal_body_plane:bounds[side][axis],transferred_area_mm2:moved}
        end
        proposals=[]
        fields.each do |field|
          ridge=ridge_for(field,parameters,network);next unless ridge
          if field[:body_regions].empty?
            raise Unsupported,'Bodyless ridge requires exact source-envelope proof' unless result.dig(:source_envelope_proof,:affine_domain_coverage)
            events<<{kind: :bodyless_measured_upper_source,source:field[:id],actual_ridge_preserved:ridge};next
          end
          next if ridge.all?{|q|field[:body_regions].any?{|r|contains?(r,q)}}
          axis=field[:axis];cross=1-axis
          raise Unsupported,'Ridge has no physical entry body' if field[:body_regions].empty?
          raise Unsupported,'Ridge extension changes construction direction' unless field[:construction_axis]==axis
          raise Unsupported,'Unsupported crosswise ridge extension' unless ridge.all?{|q|field[:body_regions].any?{|r|q[cross].between?(r[:min][cross]-EPS,r[:max][cross]+EPS)}}
          first,last=ridge.map{|q|q[axis]}.minmax;lo=field[:min][axis];hi=field[:max][axis]
          side=lo>first+EPS && hi>=last-EPS ? :min : hi<last-EPS && lo<=first+EPS ? :max : nil
          raise Unsupported,'Ridge entry side ambiguous' unless side
          bounds={min:field[:virtual_min].dup,max:field[:virtual_max].dup};joint=internal_joint_ordinate(parameters,side==:min ? first : last,axis);bounds[side][axis]=joint
          clearance=entry_clearance(planner,parameters,field,bounds,axis,side,joint);bounds[side][axis]=joint+(side==:min ? -clearance : clearance)
          raise Unsupported,'Ridge expansion would discard existing body' unless field[:body_regions].all?{|r|[:min,:max].all?{|key|contains?(bounds,r[key])}}
          raise Unsupported,'Ridge expansions compete' if proposals.any?{|_,other,_|intersection(bounds,other)}
          proposals<<[field,bounds,{kind: :first_actual_ridge,source:field[:id],axis:axis,entry_side:side,receiving_plane:joint,internal_body_plane:bounds[side][axis],existing_clearance_mm:clearance}]
        end
        proposals.each{|field,bounds,event|event[:transferred_area_mm2]=transfer(fields,field,bounds);events<<event}
        events.concat(touching_ridge_entries(fields,parameters,network,planner))
        events.concat(shared_wall_control_body_entries(result,parameters,network).map{|event|event.merge(kind: :shared_actual_wall_control_body)})
        fields.each do |field|
          ridge=ridge_for(field,parameters,network);next unless ridge
          next if field[:body_regions].empty?
          raise Unsupported,'Body transfer stole real ridge' unless ridge.all?{|q|field[:body_regions].any?{|r|contains?(r,q)}}
        end
        raise Unsupported,'Physical area changed' if (before-area(fields.flat_map{|f|f[:body_regions]})).abs>0.01
        [result,events]
      end
      def connections(plan)
        result=duplicate(plan);fields=result.fetch(:fields);primary=result.fetch(:complete_primary_section)
        secondary=fields.select{|f|f[:id]==result[:secondary_ridge_source] && f[:control][:source].to_s=='ridge'}
        raise Unsupported,'Unique cross-direction ridge companion required' unless secondary.one?
        roots=[primary,secondary.first[:id]]+fields.filter_map do |f|
          c=f[:control];f[:id] if c[:source].to_s=='wall' && [:a,:b].all?{|key|f[:body_regions].any?{|r|contains?(r,c[key])}}
        end
        candidates=fields.to_h do |child|
          rows=fields.reject{|f|f.equal?(child)}.flat_map do |parent|
            child[:body_regions].product(parent[:body_regions]).flat_map do |a,b|
              2.times.flat_map do |axis|
                cross=1-axis
                [[:min,:max],[:max,:min]].filter_map do |side,opposite|
                  next unless (a[opposite][axis]-b[side][axis]).abs<=EPS
                  lo=[a[:min][cross],b[:min][cross]].max;hi=[a[:max][cross],b[:max][cross]].min
                  rect=intersection({min:child[:virtual_min],max:child[:virtual_max]},b);next unless hi-lo>0.1 && rect
                  rect[:min][cross]=[rect[:min][cross],lo].max;rect[:max][cross]=[rect[:max][cross],hi].min
                  {parent_id:parent[:id],rect:rect,axis:axis,course_axis:child[:axis],side:side,
                   physical_face_datum:b[side][axis],fits_existing_toe_contract:(b[side][axis]-parent["virtual_#{side}".to_sym][axis]).abs<=EPS}
                end
              end
            end
          end
          [child[:id],rows.uniq]
        end
        connected=roots.uniq;chosen={};body_ids=fields.reject{|f|f[:body_regions].empty?}.map{|f|f[:id]}
        until (body_ids-connected).empty?
          progress=false
          fields.each do |child|
            next if connected.include?(child[:id]) || child[:body_regions].empty?
            rows=candidates.fetch(child[:id]).select{|r|connected.include?(r[:parent_id]) && r[:axis]==child[:construction_axis]}
            next if rows.empty?
            chosen[child[:id]]=rows;connected<<child[:id];progress=true
          end
          raise Unsupported,'Body source lacks an acyclic aligned finite receiver' unless progress
        end
        reaches=lambda do |source,destination,seen|
          source==destination || (!seen.include?(source) && Array(chosen[source]).any?{|r|reaches.call(r[:parent_id],destination,seen+[source])})
        end
        rejected=[]
        fields.each do |child|
          next if roots.include?(child[:id]) || child[:body_regions].empty?
          candidates.fetch(child[:id]).each do |row|
            next unless row[:axis]==child[:construction_axis]
            next if chosen.fetch(child[:id]).include?(row)
            if reaches.call(row[:parent_id],child[:id],[])
              rejected<<{child:child[:id],parent:row[:parent_id],reason:'body dependency cycle'}
            else
              chosen.fetch(child[:id])<<row
            end
          end
        end
        fields.each do |f|
          f[:regional_root]=roots.include?(f[:id]);f[:complete_primary]=f[:id]==primary
          f[:regional_role]=f[:regional_root] ? :regional_main : (f[:body_regions].empty? ? :overbuild : :wing)
          f[:body_receiver_section_ids]=Array(chosen[f[:id]]).map{|r|r[:parent_id]}.uniq.sort
          f[:regional_parent_regions]=Array(chosen[f[:id]]).select{|r|r[:fits_existing_toe_contract]}.map{|r|r.reject{|key,_|[:physical_face_datum,:fits_existing_toe_contract].include?(key)}}
          f[:overbuild_regions]=[];f[:gable_ends]=[]
          next unless f[:body_regions].empty?
          raise Unsupported,'Bodyless source has no exact source proof' unless result.dig(:source_envelope_proof,:affine_domain_coverage)
          fields.each do |parent|
            parent[:body_regions].product(f[:height_regions]).each do |body,region|
              rect=intersection(body,region);rect=intersection(rect,{min:f[:virtual_min],max:f[:virtual_max]}) if rect
              f[:overbuild_regions]<<{parent_id:parent[:id],rect:rect,axis:f[:axis]} if rect
            end
          end
          f[:overbuild_regions].uniq!
          raise Unsupported,'Bodyless source has no finite body receiver union' if f[:overbuild_regions].empty?
        end
        [result,{roots:roots.uniq.sort,rejected:rejected,upper_course_domains:'Separate exact upper-domain proof required'}]
      end
      def actual_edge_source_owners(fields,parameters,edge)
        source=Source;a,b=edge;vector=b.zip(a).map{|x,y|x-y};breaks=[0.0,1.0]
        fields.each do |f|
          (f[:height_regions]+[{min:f[:virtual_min],max:f[:virtual_max]}]).each do |rect|
            2.times do |axis|
              next if vector[axis].abs<=EPS
              [:min,:max].each{|key|t=(rect[key][axis]-a[axis])/vector[axis];breaks<<t if t>0 && t<1}
            end
          end
          source.forms(f).combination(2).each do |p,q|
            denominator=(p[0]-q[0])*vector[0]+(p[1]-q[1])*vector[1];next if denominator.abs<=EPS
            t=-((p[0]-q[0])*a[0]+(p[1]-q[1])*a[1]+p[2]-q[2])/denominator;breaks<<t if t>0 && t<1
          end
        end
        breaks=breaks.uniq.sort;probes=breaks+breaks.each_cons(2).map{|x,y|(x+y)/2}
        base=parameters.fetch('perimeter_mm').first[2];tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180)
        fields.select do |f|
          probes.all? do |t|
            point=2.times.map{|i|a[i]+vector[i]*t}
            next false unless f[:height_regions].any?{|rect|contains?(rect,point)}
            height=source.forms(f).map{|plane|source.value(plane,point)}.min
            height>=-EPS && (base+height*tangent-a[2]-vector[2]*t).abs<=0.001
          end
        end
      end
      def actual_hip_admission(plan,parameters,network)
        result=duplicate(plan);fields=result.fetch(:fields)
        raise Unsupported,'Exact source proof required for actual hip admission' unless result.dig(:source_envelope_proof,:affine_domain_coverage)
        polygon=parameters.fetch('perimeter_mm');base=polygon.first[2];walls=Array(parameters['abutment_edges']);kept=[];admissions=[]
        tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180)
        network.fetch('hip').each do |edge|
          low,high=edge.sort_by(&:last)
          boundary=polygon.each_index.select{|i|on_edge?(low.first(2),[polygon[i].first(2),polygon[(i+1)%polygon.length].first(2)])}
          eaves=boundary-walls
          unless (low[2]-base).abs<=0.1 && !eaves.empty?
            kept<<duplicate(edge);next
          end
          owners=actual_edge_source_owners(fields,parameters,edge)
          if owners.any?{|f|f[:body_regions].any?{|r|contains?(r,low)}}
            kept<<duplicate(edge);next
          end
          anchors=owners.select do |f|
            next false unless f[:body_regions].empty?
            control=f[:control];line=[:a,:b].map{|key|[*control[key],base+control[:height]*tangent]};on_edge?(high,line)
          end
          raise Unsupported,'Bodyless eave hip lacks unique exact source/high endpoint' unless anchors.one?
          source=anchors.first
          feet=fields.select{|f|f[:body_regions].any?{|r|contains?(r,low)}}.map{|f|f[:id]}
          patches=Array(result[:unframed_surface_patches]).select{|patch|contains?(patch[:rect],low)}.map{|patch|patch[:source]}
          raise Unsupported,'Actual eave endpoint has no preserved physical owner' if feet.empty? && patches.empty?
          source[:upper_hip_courses]=Array(source[:upper_hip_courses])+[duplicate(edge)]
          admissions<<{actual_edge:duplicate(edge),source:source[:id],real_eave_edges:eaves,eave_body_owners:feet,eave_surface_patch_owners:patches,
                       high_endpoint_control:duplicate(source[:control]),proof:'Whole edge matches measured source on every affine interval',native_stock_and_finite_contacts:'Unverified'}
        end
        [result,network.merge('hip'=>kept),{upper_hip_admissions:admissions,actual_network_unchanged:true}]
      end
      def residual_polygon_area(polygon,rectangles)
        geometry=SolidBuildingGroupBuild::FloorOutline
        polygon=polygon.reverse if geometry.area(polygon)<0
        cutters=rectangles.map{|r|geometry.rect([*r[:min],*r[:max]])}
        geometry.subtract(geometry.triangles(polygon),cutters).sum{|poly|geometry.area(poly).abs}
      end
      def layered_primary_plane_mismatch?(fields,parameters,course,lo,hi,diamond)
        source=Source;geometry=SolidBuildingGroupBuild::FloorOutline
        base=parameters.fetch('perimeter_mm').first[2];tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180)
        a,b=course
        endpoints=[lo,hi].map{|t|[2.times.map{|i|a[i]+(b[i]-a[i])*t},a[2]+(b[2]-a[2])*t]}
        active=[]
        fields.each do |owner|
          terms=source.forms(owner)
          owner[:body_regions].each do |rect|
            body=source.restricted(diamond,source.region_lines(rect))
            terms.each do |plane|
              piece=source.restricted(body,terms.map{|term|term.zip(plane).map{|x,y|x-y}})
              active<<plane if piece.length>=3 && geometry.area(piece).abs>1e-6
            end
          end
        end
        return true if active.any?{|plane|endpoints.any?{|point,z|(base+source.value(plane,point)*tangent-z).abs>0.001}}
        reference=active.first
        reference && active.any?{|plane|diamond.any?{|point|(source.value(plane,point)-source.value(reference,point)).abs>0.001}}
      end
      def coplanar_layered_surface_certificate(fields,parameters,course,lo,hi,diamond)
        measured=SolidBuildingGroupBuild::MeasuredRoofSections;source=measured::Source;ownership=measured::Ownership
        geometry=SolidBuildingGroupBuild::FloorOutline;upper=SolidBuildingGroupBuild::RoofUpperDomains
        area=->(polygon){geometry.area(polygon).abs};eps=0.001
        raise Unsupported,'Positive two-sided neighbourhood required' unless diamond.length>=3 && area.call(diamond)>eps
        physical=geometry.validate(parameters.fetch('perimeter_mm').map{|point|point.first(2)})
        raise Unsupported,'Layered patch leaves the real physical roof' if upper.residual([diamond],geometry.triangles(physical))>eps
        a,b=course
        raise Unsupported,'Finite coplanar course/neighbourhood required' unless (course+diamond).all?{|point|point.is_a?(Array) && point.first(2).all?{|value|value.is_a?(Numeric) && value.finite?}}
        dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
        raise Unsupported,'Positive coplanar course length required' unless length>1e-6
        signed=diamond.map{|point|(dx*(point[1]-a[1])-dy*(point[0]-a[0]))/length}
        turns=diamond.each_index.map{|i|u=diamond[i];v=diamond[(i+1)%diamond.length];w=diamond[(i+2)%diamond.length];(v[0]-u[0])*(w[1]-v[1])-(v[1]-u[1])*(w[0]-v[0])}.reject{|turn|turn.abs<=1e-9}
        raise Unsupported,'Positive convex both-sided course neighbourhood required' unless signed.min< -1e-6 && signed.max>1e-6 && !turns.empty? && (turns.all?(&:positive?) || turns.all?(&:negative?))
        tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180);base=parameters.fetch('perimeter_mm').first[2]
        endpoints=[lo,hi].map{|t|[2.times.map{|i|a[i]+(b[i]-a[i])*t},a[2]+(b[2]-a[2])*t]}
        candidates=fields.flat_map{|field|source.forms(field)}.uniq{|plane|upper.key(plane)}.select{|plane|endpoints.all?{|point,z|(base+source.value(plane,point)*tangent-z).abs<=eps}}
        certificates=candidates.filter_map do |plane|
          accepted=[];higher=false
          fields.each do |field|
            terms=source.forms(field)
            field[:height_regions].each do |region|
              bounded=source.restricted(diamond,source.region_lines(region)+source.region_lines(min:field[:virtual_min],max:field[:virtual_max]))
              terms.each do |active|
                piece=source.restricted(bounded,terms.map{|term|term.zip(active).map{|x,y|x-y}})
                next if piece.length<3 || area.call(piece)<=1e-6
                higher=true if piece.any?{|point|source.value(active,point)>source.value(plane,point)+eps}
                accepted<<piece if piece.all?{|point|(source.value(active,point)-source.value(plane,point)).abs<=eps}
              end
            end
          end
          next if higher || upper.residual([diamond],accepted)>eps
          body_pieces=[]
          fields.each do |owner|
            owner[:body_regions].each do |region|
              piece=source.restricted(diamond,source.region_lines(region));next if piece.length<3 || area.call(piece)<=1e-6
              raise Unsupported,'Layered patch primary body lacks valid height domain' if ownership.residual_polygon_area(piece,owner[:height_regions])>eps
              virtual=source.restricted(piece,source.region_lines(min:owner[:virtual_min],max:owner[:virtual_max]))
              raise Unsupported,'Layered patch primary body lies outside its virtual profile' if area.call(piece)-area.call(virtual)>eps
              terms=source.forms(owner)
              terms.each do |active|
                patch=source.restricted(piece,terms.map{|term|term.zip(active).map{|x,y|x-y}})
                next if patch.length<3 || area.call(patch)<=1e-6
                raise Unsupported,'Primary active plane is negative within owned body' if patch.any?{|q|source.value(active,q)< -eps}
                raise Unsupported,'Primary body rises above accepted coplanar sheet' if patch.any?{|q|source.value(active,q)>source.value(plane,q)+eps}
                body_pieces<<{owner:owner[:id],plane:active,polygon:patch}
              end
            end
          end
          raise Unsupported,'Layered patch has physical primary gap' if upper.residual([diamond],body_pieces.map{|r|r[:polygon]})>eps
          body_pieces.combination(2).each do |x,y|
            overlap=upper.intersect(x[:polygon],upper.polygon_lines(y[:polygon]))
            raise Unsupported,'Layered patch has multiple positive body owners' if upper.area(overlap).abs>eps
          end
          minimum=2/tangent;records=upper.records({fields:fields},minimum);required_area=0.0;near_band_area=0.0
          body_pieces.each do |body|
            demand=source.restricted(body[:polygon],[plane.zip(body[:plane]).map{|x,y|x-y}.each_with_index.map{|v,i|i==2 ? v-minimum : v}])
            next if demand.length<3 || area.call(demand)<=1e-6
            matching=records.select{|row|row[:parent]==body[:owner] && row[:source_plane].zip(plane).all?{|x,y|(x-y).abs<=1e-6} && row[:parent_plane].zip(body[:plane]).all?{|x,y|(x-y).abs<=1e-6}}
            raise Unsupported,'Layered coplanar demand lacks exact global upper-domain union' if upper.residual([demand],matching.map{|r|r[:polygon]})>eps
            required_area+=area.call(demand)
          end
          near_band_area=area.call(diamond)-required_area
          {kind: :coplanar_layered_surface,affine_plane:plane,interval:[lo,hi],finite_both_sided_patch:diamond,
            body_owners:body_pieces.map{|r|r[:owner]}.uniq.sort,global_sheet_patch_area_mm2:area.call(diamond),upper_domain_demand_area_mm2:required_area,
            zero_to_existing_clearance_band_area_mm2:near_band_area,purpose:'Crease classification only; layered global sheet and exact upper-domain topology',
            native_actual_stock_proximity_and_bearing:'Unverified; mandatory unchanged full-stock/contact/support gates before acceptance'}
        end
        raise Unsupported,'No unique exact layered coplanar physical sheet' unless certificates.length==1
        certificates.first
      end

      def coplanar_primary_certificate(fields,parameters,course,lo,hi)
        source=Source;geometry=SolidBuildingGroupBuild::FloorOutline
        a,b=course;first=2.times.map{|i|a[i]+(b[i]-a[i])*lo};last=2.times.map{|i|a[i]+(b[i]-a[i])*hi};length=distance(first,last)
        raise Unsupported,'No finite coplanar interval' if length<=EPS
        middle=first.zip(last).map{|x,y|(x+y)/2};normal=[-(last[1]-first[1])/length,(last[0]-first[0])/length]
        radius=Float(parameters.fetch('member_width_mm',45))/2
        # A topological neighbourhood is not a stock envelope. Bound it from the
        # exact arrangement cell so it tapers at a nearby real crease endpoint.
        lines=[];terms=fields.flat_map{|f|source.forms(f)}
        fields.each do |f|
          (f[:height_regions]+f[:body_regions]+[{min:f[:virtual_min],max:f[:virtual_max]}]).each{|rect|lines.concat(source.region_lines(rect))}
        end
        terms.combination(2).each{|p,q|lines<<p.zip(q).map{|x,y|x-y}}
        polygon=parameters.fetch('perimeter_mm')
        polygon.each_with_index do |p,index|
          q=polygon[(index+1)%polygon.length]
          lines<<[-(q[1]-p[1]),q[0]-p[0],(q[1]-p[1])*p[0]-(q[0]-p[0])*p[1]]
        end
        limiting_line=nil
        lines.each do |line|
          norm=Math.hypot(line[0],line[1]);next if norm<1.0e-12
          values=[first,last,middle].map{|point|source.value(line,point)/norm}
          next if values.first(2).map(&:abs).max<=EPS # coincident line; exact patch proof still checks both sides
          next if values[0]*values[1]<-EPS**2 # internal crossing; exact same-plane owner union still must pass
          denominator=(line[0]*normal[0]+line[1]*normal[1])/norm;next if denominator.abs<1.0e-12
          bound=(values.last/denominator).abs
          if bound<radius
            radius=bound;limiting_line=line.map{|v|v/norm}
          end
        end
        raise Unsupported,'No resolvable positive analytic coplanar neighbourhood' if radius<=EPS
        diamond=[first,2.times.map{|i|middle[i]+radius*normal[i]},last,2.times.map{|i|middle[i]-radius*normal[i]}]
        if layered_primary_plane_mismatch?(fields,parameters,course,lo,hi,diamond)
          return coplanar_layered_surface_certificate(fields,parameters,course,lo,hi,diamond)
        end
        bodies=fields.flat_map{|f|f[:body_regions]}
        raise Unsupported,'Coplanar patch has a physical body gap' if residual_polygon_area(diamond,bodies)>0.001
        bodies.combination(2).each do |x,y|
          common=intersection(x,y)
          raise Unsupported,'Coplanar patch has overlapping body owners' if common && geometry.area(source.restricted(diamond,source.region_lines(common))).abs>0.001
        end
        actual=nil;owners=[]
        fields.each do |owner|
          owner[:body_regions].each do |rect|
            piece=source.restricted(diamond,source.region_lines(rect));next if piece.length<3 || geometry.area(piece).abs<=1.0e-6
            centre=2.times.map{|i|piece.sum{|q|q[i]}/piece.length};plane=source.forms(owner).min_by{|p|source.value(p,centre)};actual ||= plane
            raise Unsupported,'Adjacent primary owners have different roof planes' unless diamond.all?{|q|(source.value(plane,q)-source.value(actual,q)).abs<=0.001}
            owned=source.restricted(piece,source.region_lines(min:owner[:virtual_min],max:owner[:virtual_max]))
            owned=source.restricted(owned,source.forms(owner).map{|q|q.zip(plane).map{|x,y|x-y}})
            rejected_area=geometry.area(piece).abs-geometry.area(owned).abs
            height_region_residual=residual_polygon_area(piece,owner[:height_regions])
            if rejected_area>0.001 || height_region_residual>0.001
              details={course:course,interval:[lo,hi],owner:owner[:id],owner_control:owner[:control],owner_body_rect:rect,
                       owner_virtual_min:owner[:virtual_min],owner_virtual_max:owner[:virtual_max],owner_height_regions:owner[:height_regions],
                       common_plane:actual,owner_plane:plane,diamond:diamond,piece:piece,owned:owned,
                       rejected_active_plane_area_mm2:rejected_area,height_region_residual_mm2:height_region_residual}
              raise Unsupported,"Primary owner lacks common two-sided plane: #{JSON.generate(details)}"
            end
            owners<<owner[:id]
          end
        end
        raise Unsupported,'No finite primary support patch' unless actual
        tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180);base=parameters.fetch('perimeter_mm').first[2]
        raise Unsupported,'Virtual course is not on primary support plane' unless [[first,lo],[last,hi]].all?{|q,t|(base+source.value(actual,q)*tangent-a[2]-(b[2]-a[2])*t).abs<=0.001}
        fields.each do |other|
          terms=source.forms(other)
          other[:height_regions].each do |region|
            bounded=source.restricted(diamond,source.region_lines(region)+source.region_lines(min:other[:virtual_min],max:other[:virtual_max]))
            terms.each do |plane|
              piece=source.restricted(bounded,terms.map{|q|q.zip(plane).map{|x,y|x-y}})
              next if piece.length<3 || geometry.area(piece).abs<=1.0e-6
              raise Unsupported,'Competing plane crosses coplanar patch' if piece.any?{|q|source.value(plane,q)>source.value(actual,q)+0.001}
            end
          end
        end
        {kind: :coplanar_primary_surface,body_owners:owners.uniq.sort,affine_plane:actual,finite_both_sided_patch:diamond,interval:[lo,hi],
         classification_radius_mm:radius,limiting_arrangement_line:limiting_line,purpose:'Crease classification only; not a stock-envelope or bearing certificate',
         native_actual_stock_proximity_and_bearing:'Unverified; required before acceptance'}
      end
      def visible_hip_proof(fields,parameters,course,actual_edges)
        a,b=course;vector=b.zip(a).map{|x,y|x-y};length=distance(a,b);tolerance=EPS/[length,1.0].max
        terms=fields.flat_map{|f|Source.forms(f)};breaks=[0.0,1.0]
        fields.each do |f|
          (f[:height_regions]+f[:body_regions]+[{min:f[:virtual_min],max:f[:virtual_max]}]).each do |rect|
            2.times do |axis|
              next if vector[axis].abs<=EPS
              [:min,:max].each{|side|t=(rect[side][axis]-a[axis])/vector[axis];breaks<<t if t>0 && t<1}
            end
          end
        end
        terms.combination(2).each do |p,q|
          denominator=(p[0]-q[0])*vector[0]+(p[1]-q[1])*vector[1];next if denominator.abs<=EPS
          t=-((p[0]-q[0])*a[0]+(p[1]-q[1])*a[1]+p[2]-q[2])/denominator;breaks<<t if t>0 && t<1
        end
        polygon=parameters.fetch('perimeter_mm')
        polygon.each_with_index do |c,index|
          d=polygon[(index+1)%polygon.length];ex=d[0]-c[0];ey=d[1]-c[1];denominator=vector[0]*ey-vector[1]*ex
          next if denominator.abs<=EPS
          t=((c[0]-a[0])*ey-(c[1]-a[1])*ex)/denominator;u=((c[0]-a[0])*vector[1]-(c[1]-a[1])*vector[0])/denominator
          breaks<<t if t>0 && t<1 && u.between?(-EPS,1+EPS)
        end
        breaks=breaks.uniq.sort
        run=lambda do |f,t|
          point=2.times.map{|i|a[i]+vector[i]*t};next nil unless f[:height_regions].any?{|r|contains?(r,point)}
          height=Source.forms(f).map{|p|Source.value(p,point)}.min
          height if height>=-EPS
        end
        base=polygon.first[2];tangent=Math.tan(Float(parameters.fetch('pitch_degrees'))*Math::PI/180)
        parameter=->(q){q.zip(a,vector).sum{|v,x,delta|(v-x)*delta}/vector.sum{|v|v*v}}
        admitted=actual_edges.map do |edge|
          lo,hi=edge.map(&parameter).minmax;checks=([lo,hi]+breaks.select{|t|t>lo && t<hi}).sort
          probes=checks+checks.each_cons(2).map{|x,y|(x+y)/2}
          owners=fields.select{|f|probes.all?{|t|h=run.call(f,t);h && (base+h*tangent-a[2]-vector[2]*t).abs<=0.001}}.map{|f|f[:id]}
          raise Unsupported,'Replacement actual hip has no complete measured source owner' if owners.empty?
          breaks.concat([[lo,0.0].max,[hi,1.0].min])
          {interval:[lo,hi],actual_edge:edge,source_owners:owners}
        end
        breaks=breaks.uniq.sort;visible=[];buried=[];coplanar=[]
        breaks.each_cons(2) do |lo,hi|
          next if hi-lo<=tolerance
          probes=[lo+(hi-lo)*1.0e-7,(lo+hi)/2,hi-(hi-lo)*1.0e-7]
          deltas=probes.map do |t|
            heights=fields.filter_map{|f|run.call(f,t)}
            raise Unsupported,'Hip leaves accepted source domain' if heights.empty?
            a[2]+vector[2]*t-base-heights.max*tangent
          end
          raise Unsupported,'Virtual hip rises above accepted roof' if deltas.max>0.001
          if deltas.map(&:abs).max<=0.001
            cursor=lo
            admitted.sort_by{|item|item[:interval]}.each do |item|
              first,last=item[:interval];next if last<cursor-tolerance;break if first>cursor+tolerance
              cursor=[cursor,last].max
            end
            coplanar<<coplanar_primary_certificate(fields,parameters,course,cursor,hi) if cursor<hi-tolerance
            visible<<[lo,hi]
          else
            buried<<[lo,hi]
          end
        end
        {visible_intervals:visible,strictly_buried_intervals:buried,actual_replacements:admitted,coplanar_primary_certificates:coplanar}
      end
      def hips(plan,network,parameters)
        result=duplicate(plan);fields=result.fetch(:fields);events=[]
        raise Unsupported,'Exact analytic source proof required for hip omission' unless result.dig(:source_envelope_proof,:affine_domain_coverage)
        fields.each do |field|
          Array(field[:hip_courses]).dup.each do |control,course|
            low,high=course.sort_by(&:last);length=distance(low,high)
            raise Unsupported,'Zero-length hip' if length<EPS
            t=[1.0e-4,0.01/length].min;point=2.times.map{|i|low[i]+(high[i]-low[i])*t}
            owners=fields.select{|other|other[:body_regions].any?{|r|contains?(r,point)}}
            raise Unsupported,'Hip toe body owner ambiguous' unless owners.one?
            if owners.first[:id]!=field[:id]
              real=network.fetch('hip').select{|edge|edge.all?{|q|on_edge?(q,course)}}
              proof=visible_hip_proof(fields,parameters,course,real)
              field[:hip_courses].delete([control,course])
              [:hip_wall_terminals,:hip_internal_terminals].each{|key|field[key]=Array(field[key]).reject{|r|same_edge?(r.fetch(:control_edge),control)}}
              events<<{kind: :foreign_toe,source:field[:id],owner:owners.first[:id],control:control,real_courses_preserved:real,visibility_proof:proof};next
            end
            matches=network.fetch('hip').select{|edge|same_edge?(control,edge) && same_edge?(course,edge)}
            raise Unsupported,'Actual hip identity ambiguous' if matches.length>1
            next if matches.empty? || (control==matches.first && course==matches.first)
            actual=matches.first;index=field[:hip_courses].index([control,course]);field[:hip_courses][index]=duplicate([actual,actual])
            [:hip_wall_terminals,:hip_internal_terminals].each do |key|
              Array(field[key]).each do |terminal|
                next unless same_edge?(terminal[:control_edge],control)
                terminal[:control_edge]=duplicate(actual);terminal[:actual_edge]=duplicate(actual) if same_edge?(terminal[:actual_edge],actual)
              end
            end
            events<<{kind: :actual_identity,source:field[:id],actual:actual}
          end
        end
        [result,events]
      end
      def prepare(packet:,planner:)
        parameters=packet.fetch(:parameters);network=packet.fetch(:network)
        plan,seed_report=seed(packet,planner)
        plan=separate_micro_surface_patches(plan,parameters,network)
        plan,body_report=bodies(plan,parameters,network,planner);plan,connection_report=connections(plan)
        plan[:fields].each do |field|
          virtual,net=planner.rectangle_context(parameters,field)
          field[:height_controls]=virtual.slice('perimeter_mm','pitch_degrees','gable_edges','abutment_edges');field[:height_network]=net
        end
        points=SolidBuildingGroupBuild::CompoundRoof.parameter_points(parameters)
        plan,draft_network,admission_report=actual_hip_admission(plan,parameters,network)
        planner.regional_hip_courses(plan[:fields],parameters,draft_network,points)
        plan,hip_report=hips(plan,network,parameters)
        plan[:regional_wall_run]={edges:Array(parameters['abutment_edges']),source:'measured finite-abutment partition'}
        plan[:error_mm]=nil;plan[:error_assessment]='Final baseline height() verification required after complete upper handoff'
        # Invalid until the next pure producer supplies every proved upper domain;
        # the optional consumer must not silently run the legacy combined rows.
        plan[:fields].each{|field|field[:upper_course_relations]=nil}
        primary=plan[:fields].find{|field|field[:id]==plan[:complete_primary_section]}
        calculation=planner.rectangle_context(parameters,primary).first
        {plan:plan,parameters:calculation,height_parameters:parameters,network:network,report:{seed:seed_report,bodies:body_report,connections:connection_report,hips:hip_report,actual_hip_admission:admission_report,
          ready_for_native:false,remaining:'Exact upper domains, global source ownership mode, full-family setout and native contact/coverage remain required'}}
      end
    end

    # Invoke only after existing supported planners decline. This producer does
    # not alter their branch conditions or silently reinterpret unsupported data.
    def supported_input?(parameters,network)
      validate_input!(parameters,network)
      true
    rescue KeyError,TypeError,ArgumentError
      false
    end

    def validate_input!(parameters,network)
      raise Unsupported,'Measured sections require parameter and network hashes' unless parameters.is_a?(Hash) && network.is_a?(Hash)
      polygon=parameters.fetch('perimeter_mm')
      valid_point=->(point){point.is_a?(Array) && point.length==3 && point.all?{|v|v.is_a?(Numeric) && v.finite?}}
      raise Unsupported,'Finite 3D perimeter points required' unless polygon.is_a?(Array) && polygon.length>=4 && polygon.all?(&valid_point)
      begin
        FloorOutline.validate(polygon.map{|point|point.first(2)})
      rescue ArgumentError => error
        raise Unsupported,"Invalid physical source outline: #{error.message}"
      end
      base=polygon.first[2]
      raise Unsupported,'Unequal base heights are unsupported' unless polygon.all?{|point|(point[2]-base).abs<=FloorOutline::EPS}
      raise Unsupported,'Nonorthogonal measured sections are unsupported' unless polygon.each_with_index.all? do |a,index|
        b=polygon[(index+1)%polygon.length]
        ((a[0]-b[0]).abs<=Source::EPS) != ((a[1]-b[1]).abs<=Source::EPS)
      end
      pitch=Float(parameters.fetch('pitch_degrees'))
      raise Unsupported,'Pitch must retain the supported compound-roof range' unless pitch.finite? && pitch.between?(5.0,60.0)
      raise Unsupported,'Measured source construction is trussed only' unless parameters['construction']=='Trussed'
      raise Unsupported,'Combined gable or insert sources are unsupported' unless %w[gable_edges insert_gables resolved_insert_gables].all?{|key|Array(parameters[key]).empty?}
      raise Unsupported,'Stepped source representations are unsupported' if parameters['stepped_abutment_layout'] || parameters['abutment_ridge_extension_mm']
      walls=parameters.fetch('abutment_edges')
      raise Unsupported,'Multiple finite abutments are required' unless walls.is_a?(Array) && walls.length>=2 && walls.uniq==walls && walls.all?{|i|i.is_a?(Integer) && i.between?(0,polygon.length-1)}
      if defined?(RoofEaveLengths) && parameters.key?(RoofEaveLengths::MANUAL_BOUNDARIES)
        raise Unsupported,'Invalid manual inactive-boundary provenance' unless RoofEaveLengths.valid_manual_boundaries?(parameters)
      end
      owners=parameters.fetch('abutment_wall_pids')
      raise Unsupported,'Every finite abutment needs actual wall or validated manual-boundary provenance' unless owners.is_a?(Hash) && walls.all? do |index|
        actual=Array(owners[index.to_s] || owners[index])
        if actual.empty?
          defined?(RoofEaveLengths) && RoofEaveLengths.valid_manual_boundary?(parameters,index,parameters.fetch(RoofEaveLengths::MANUAL_BOUNDARIES,{})[index.to_s])
        else
          actual.all?{|id|id.is_a?(Integer) && id>0}
        end
      end
      raise Unsupported,'No pitched perimeter remains' if walls.length>=polygon.length
      raise Unsupported,'Measured ridge and hip network required' unless network['ridge'].is_a?(Array) && network['ridge'].length>=2 && network['hip'].is_a?(Array)
      network.each_value do |edges|
        raise Unsupported,'Invalid accepted network edge collection' unless edges.is_a?(Array)
        raise Unsupported,'Invalid accepted network edge' unless edges.all?{|edge|edge.is_a?(Array) && edge.length==2 && edge.all?(&valid_point)}
      end
      true
    end

    def validate_representation!(points)
      # Inspect the representation actually returned by CompoundRoof rather
      # than guessing whether a saved parameter happens to activate weights.
      unsupported=%i[@roof_distance_offsets_mm @stepped_abutment_points @stepped_split_controls @abutment_ridge_height]
      raise Unsupported,'Weighted or stepped height representation is unsupported' if unsupported.any?{|key|points.instance_variable_get(key)}
      true
    end

    def prepare(parameters,network)
      validate_input!(parameters,network)
      actual=Ownership.duplicate(parameters);accepted_network=Ownership.duplicate(network)
      roof=CompoundRoof;planner=RoofTrussBlocks;geometry=FloorOutline
      points=roof.parameter_points(actual,include_finished_sections:false)
      validate_representation!(points)
      inactive=Array(actual['abutment_edges'])
      cells=roof.precise_partition_cells(points,inactive)
      cache={}
      height_at=lambda{|x,y|cache[[x,y]] ||= roof.roof_height_mm(x,y,points,inactive)}
      packet=Source.extract(parameters:actual,network:accepted_network,cells:cells,height_at:height_at,planner:planner,geometry:geometry)
      result=Ownership.prepare(packet:packet,planner:planner)
      secondary=result[:plan].fetch(:secondary_ridge_source)
      result[:plan][:fields].sort_by!{|field|[field[:id]==secondary ? 0 : 1,-field[:control][:height]]}
      upper=RoofUpperDomains.prepare(result.fetch(:plan),parameters:actual,accepted_cells:cells)
      result[:plan]=upper.fetch(:plan)
      probes=cells.flat_map{|cell|cell+[[cell.sum(&:first)/cell.length,cell.sum(&:last)/cell.length]]}.uniq
      errors=probes.map do |point|
        predicted=result[:plan][:fields].filter_map{|field|planner.height(field,*point)}.max || 0.0
        (predicted-height_at.call(*point)).abs
      end
      maximum=errors.max || Float::INFINITY
      raise Unsupported,'Measured section handoff failed unchanged exact roof-height validation' unless maximum.finite? && maximum<=CompoundRoofFraming::TOLERANCE_FOR_BLOCK_PLAN_MM
      result[:plan][:error_mm]=maximum
      result[:plan][:samples]=probes.length
      result[:plan][:error_assessment]='Existing height() checked at every accepted cell vertex and centre'
      result[:plan][:measured_upper_handoff]=true
      result[:parameters][RoofTerminalReceiverHandoff::KEY]=RoofTerminalReceiverHandoff.build_contract(plan:result[:plan],parameters:actual,network:accepted_network,source_proof:result[:plan].fetch(:source_envelope_proof))
      result[:report][:upper_domains]=upper.fetch(:proof)
      result[:report][:source_envelope]=packet.fetch(:proof)
      result[:report][:consumer_gate]='Actual-stock setout and unchanged final height/support/contact checks remain required'
      result
    end

    def try_prepare(parameters,network)
      return nil unless supported_input?(parameters,network)
      prepare(parameters,network)
    end

  end
end
