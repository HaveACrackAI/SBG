# frozen_string_literal: true

require 'digest'

module SolidBuildingGroupBuild
  # Eave editing retains round-trip settings; framing uses the current roof.
  module RoofEaveLengths
    extend self

    REFERENCE = 'eave_layout_reference'
    LENGTHS = 'eave_edge_lengths_mm'
    SAVED_LENGTHS = 'eave_saved_edge_lengths_mm'
    SAVED_CONTROLS = 'eave_saved_height_controls'
    WEIGHTS = 'eave_virtual_distance_offsets_mm'
    GEOMETRY = %w[perimeter_mm perimeter_source_edges wall_footprint_mm finished_wall_footprint_mm
      finished_wall_offsets_mm gable_edges gable_offsets_mm gable_extra_setbacks_mm
      abutment_edges stepped_abutment_layout abutment_ridge_extension_mm generated_return_wall_roles].freeze
    DEFINITION = ((GEOMETRY-['generated_return_wall_roles'])+%w[pitch_degrees construction eave_overhang_mm insert_gables projecting_gables square_exposed_balcony_end]).freeze
    REFERENCE_KEYS = [REFERENCE, LENGTHS, 'eave_reference_network',
      'eave_edge_distance_offsets_mm', 'eave_virtual_distance_offsets_mm'].freeze

    def source_parameters(roof, parameters=nil)
      parameters ||= JSON.parse(roof.get_attribute(CompoundRoof::D,'compound_parameters_json'))
      layout=parameters['stepped_abutment_layout']
      return parameters unless layout && !layout['wall_run'] && !parameters['abutment_ridge_extension_mm']
      network=JSON.parse(roof.get_attribute(CompoundRoof::D,'roof_network_json'))
      ridges=Array(network['ridge']).select do |edge|
        edge.is_a?(Array) && edge.length==2 && edge.all? { |point| point.is_a?(Array) && point.length==3 && point.all? { |n| n.is_a?(Numeric) && n.finite? } } &&
          (edge.first[2]-edge.last[2]).abs<=0.1 &&
          [0,1].count { |axis| (edge.first[axis]-edge.last[axis]).abs<=0.1 }==1
      end
      return parameters if ridges.empty?
      maximum=ridges.map { |edge| edge.first[2] }.max
      highest=ridges.select { |edge| (edge.first[2]-maximum).abs<=0.1 }
      return parameters unless highest.one?
      recovered=parameters.merge('abutment_ridge_extension_mm'=>highest.first.map(&:dup))
      surface=CompoundRoof.layer_surface_parameters(recovered)
      points=CompoundRoof.parameter_points(surface)
      tangent=Math.tan(Float(surface.fetch('pitch_degrees')).degrees)
      inactive=Array(surface['abutment_edges'])+Array(surface['gable_edges'])
      vertices=roof.entities.grep(Sketchup::Face).flat_map(&:vertices).uniq
      return parameters if vertices.empty?
      matches=vertices.all? do |vertex|
        point=vertex.position
        height=points.first.z.to_mm+CompoundRoof.roof_height_mm(point.x.to_mm,point.y.to_mm,points,inactive)*tangent
        (point.z.to_mm-height).abs<=0.1
      end
      matches ? recovered : parameters
    rescue JSON::ParserError, ArgumentError, KeyError, RuntimeError
      raise unless parameters
      parameters
    end

    # Retain an existing drainage condition only when its complete wall junction is identical.
    def wall_drainage_signature(roof, parameters)
      boundary=parameters.fetch('perimeter_mm')
      walls=Array(parameters['abutment_edges'])
      return nil if walls.empty?
      walls.to_h do |index|
        first,last=boundary.fetch(index),boundary.fetch((index+1)%boundary.length)
        a,b=[first,last].map { |point| Geom::Point3d.new(*point.map(&:mm)) }
        axis=(last[0]-first[0]).abs>=(last[1]-first[1]).abs ? 0 : 1
        strips=Hash.new { |hash,key| hash[key]=[] };valleys=[]
        roof.entities.grep(Sketchup::Edge).each do |edge|
          points=edge.vertices.map(&:position)
          if edge.faces.one? && points.all? { |point| CompoundRoof.point_on_segment_mm?(point,a,b) }
            plane=edge.faces.first.plane
            return nil if plane[2].abs<1e-9
            profile=[plane[0]/plane[2],plane[1]/plane[2],plane[3].to_mm/plane[2]].map { |number| number.round(5) }
            strips[profile]<<points.map { |point| point[axis].to_mm.round(2) }.minmax
          elsif edge.faces.length==2 && CompoundRoof.roof_edge_role(edge)=='valley' &&
                points.any? { |point| CompoundRoof.point_on_segment_mm?(point,a,b) }
            valleys<<points.map { |point| point.to_a.map { |n| n.to_mm.round(2) } }.sort
          end
        end
        return nil if strips.empty?
        merged=strips.map do |profile,intervals|
          spans=[]
          intervals.sort.each do |from,to|
            if !spans.empty? && from<=spans.last[1]+0.01
              spans.last[1]=[spans.last[1],to].max
            else
              spans<<[from,to]
            end
          end
          [profile,spans]
        end.sort
        [index,[first.map { |n| n.round(2) },last.map { |n| n.round(2) },merged,valleys.uniq.sort]]
      end
    end

    def canonical_eave_index(parameters, index)
      recipe=parameters['square_exposed_balcony_end']
      recipe && Array(recipe['finish_edges']).include?(index) ? recipe.fetch('finish_edges').last : index
    end

    def eave_update(parameters, index, requested, network)
      index=canonical_eave_index(parameters,index)
      requested=Float(requested)
      raise 'Eave overhang must be a finite, non-negative measurement' unless requested.finite? && requested>=0
      exposed=Array(parameters['abutment_edges']).include?(index) && Array(parameters['exposed_abutment_edges']).include?(index)
      raise 'Clear the wall abutment before adjusting its eave' if Array(parameters['abutment_edges']).include?(index) && !exposed
      if exposed
        recipe=parameters['square_exposed_balcony_end']
        if parameters[REFERENCE] && parameters['stepped_abutment_layout']
          return paired_exposed_eave_update(parameters,index,requested)
        end
        return square_exposed_eave_update(parameters,index,requested) if recipe && Array(recipe['finish_edges']).include?(index)
        original=parameters[REFERENCE]
        other=parameters.fetch(LENGTHS,{}).any? { |key,_| Integer(key)!=index }
        if parameters[WEIGHTS] || other || (original && suspended_eave_memory?(parameters,original))
          raise 'This exposed-end edit needs its other eave references rebased first; no roof was changed'
        end
      end
      raise 'Use the gable tool for this roof end' if Array(parameters['gable_edges']).include?(index)
      delta=requested-CompoundRoof.selected_eave_projection(parameters,index)
      raise 'Eave adjustment must be between -2000 and 2000mm' unless delta.between?(-2000,2000)
      points=CompoundRoof.parameter_points(parameters)
      CompoundRoof.offset_perimeter_edge!(points,index,delta)
      CompoundRoof.validate_points!(points)
      update=CompoundRoof.envelope_update(parameters).merge('perimeter_mm'=>points.map { |point| point.to_a.map(&:to_mm) })
      synchronize_control!(parameters,update,index,delta,keep_surface: true)
      if exposed
        if update.fetch(SAVED_LENGTHS,{}).key?(index.to_s)
          update[SAVED_LENGTHS]=update[SAVED_LENGTHS].merge(index.to_s=>requested)
        end
        return update.reject { |key,_| REFERENCE_KEYS.include?(key) }
      end
      prior_roles=Array(update['abutment_edges'])
      returns=[(index-1)%points.length,(index+1)%points.length]
      update=CompoundRoof.finished_generated_return_roles(update,indices:requested.zero? ? returns : [])
      weighted_extension!(parameters,update,index,requested) if parameters['stepped_abutment_layout']
      result=parameters.fetch('construction','Trussed')=='Trussed' ? capture_framing_reference(parameters,update,index,requested,network) : update
      if result[REFERENCE] && (prior_roles!=Array(result['abutment_edges']) || !result.fetch('generated_return_wall_roles',{}).empty?)
        source=CompoundRoof.finished_generated_return_roles(result[REFERENCE],indices:requested.zero? ? returns : [])
        unless Array(source['abutment_edges'])==Array(result['abutment_edges'])
          raise 'This flush return needs its original wall coverage rebased before changing the eave; no roof was changed'
        end
        result=result.merge(REFERENCE=>source,'eave_reference_network'=>nil)
      end
      result
    end

    def square_exposed_eave_update(parameters, index, requested)
      recipe=Marshal.load(Marshal.dump(parameters.fetch('square_exposed_balcony_end')))
      scope=square_role_scope(parameters.merge('square_exposed_balcony_end'=>nil),parameters,index)
      raise 'The square end has no valid finish recipe; no roof was changed' unless scope
      first,middle,short=recipe.fetch('finish_edges');final=(short+1)%parameters.fetch('perimeter_mm').length
      chain=[first,middle,short,final];perimeter=parameters.fetch('perimeter_mm')
      a,b=perimeter.values_at(short,final);dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy)
      raise 'The square end has no usable eave datum' unless run>0.1
      normal=[dy/run,-dx/run]
      old=normal.zip(a).sum { |x,y| x*y }
      unless chain.all? { |i| (normal.zip(perimeter[i]).sum { |x,y| x*y }-old).abs<=0.001 }
        raise 'The square finish segments are not collinear; no roof was changed'
      end
      delta=Float(requested)-CompoundRoof.selected_eave_projection(parameters,short)
      raise 'Eave adjustment must be between -2000 and 2000mm' unless delta.between?(-2000,2000)
      changed=perimeter.map(&:dup)
      chain.each { |i| 2.times { |axis| changed[i][axis]+=normal[axis]*delta } }
      CompoundRoof.validate_points!(changed.map { |point| Geom::Point3d.new(point.map(&:mm)) })
      [first,middle].each { |i| recipe['prior_points'][i.to_s] ||= perimeter[i].dup }
      update=CompoundRoof.envelope_update(parameters).merge('perimeter_mm'=>changed,'square_exposed_balcony_end'=>recipe)
      synchronize_control!(parameters,update,short,delta,keep_surface:true)
      update.reject { |key,_| REFERENCE_KEYS.include?(key) }
    end

    def paired_exposed_eave_update(parameters, index, requested)
      original=parameters.fetch(REFERENCE)
      raise 'The eave source definition changed; no roof was changed' unless reference_matches_definition?(parameters,original)
      plain=lambda { |values| values.reject { |key,_| REFERENCE_KEYS.include?(key) } }
      current=plain.call(parameters)
      source=plain.call(original).merge('exposed_abutment_edges'=>parameters.fetch('exposed_abutment_edges'))
      update=eave_update(current,index,requested,nil)
      source=eave_update(source,index,requested,nil)
      result=rebase_eave_state(update,source)
      raise 'The exposed eave would change an existing weighted roof plane; no roof was changed' unless extension_surface_unchanged?(parameters,result)
      result
    end

    # Move the calculation boundary, not its established roof planes.
    def extension_controls(original, lengths, perimeter)
      layout=Marshal.load(Marshal.dump(original.fetch('stepped_abutment_layout')))
      offsets=Array.new(layout.fetch('outline').length,0.0)
      lengths.each do |key,value|
        index=Integer(key);extra=Float(value)-CompoundRoof.selected_eave_projection(original,index)
        next unless extra>0.1
        matches=layout.fetch('edge_map').each_index.select { |i| Array(layout['edge_map'][i])==[index] }
        raise 'Extended eave needs one independent calculation edge' unless matches.one?
        control=matches.first;a,b=original.fetch('perimeter_mm').values_at(index,(index+1)%perimeter.length)
        axis=(a[0]-b[0]).abs<0.001 ? 0 : 1
        coordinate=perimeter.fetch(index).fetch(axis)
        dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy)
        outward=axis.zero? ? dy/run : -dx/run
        displacement=(coordinate-layout['outline'][control][axis])*outward
        next unless displacement>0.1
        [control,(control+1)%layout['outline'].length].each { |i| layout['outline'][i][axis]=coordinate }
        offsets[control]=-displacement
      end
      [layout,offsets]
    end

    def validated_surface_offsets(parameters)
      return nil unless parameters.key?(WEIGHTS)
      original=parameters.fetch(REFERENCE);lengths=parameters.fetch(LENGTHS)
      valid=reference_matches_definition?(parameters,original) && parameters.fetch('construction','Trussed')=='Trussed' &&
        %w[gable_edges insert_gables].all? { |key| Array(parameters[key]).empty? } && lengths.is_a?(Hash) && !lengths.empty?
      valid &&= lengths.all? do |key,value|
        length=Float(value)
        physical=parameters.reject { |name,_| name==WEIGHTS }
        length.finite? && length>=0 && (length-CompoundRoof.selected_eave_projection(physical,Integer(key))).abs<=0.1
      end
      layout,offsets=extension_controls(original,lengths,parameters.fetch('perimeter_mm')) if valid
      unless valid && layout==parameters['stepped_abutment_layout'] && offsets==parameters[WEIGHTS] && offsets.any? { |n| n<0 }
        raise ArgumentError,'Eave surface offsets do not match their recorded edge edit'
      end
      offsets.dup
    rescue KeyError,TypeError,IndexError
      raise ArgumentError,'Eave surface offsets have no valid source reference'
    end

    def weighted_extension!(parameters, update, index, requested)
      original=reference(parameters)
      lengths=parameters.fetch(LENGTHS,{}).merge(index.to_s=>requested)
      apply_extension_controls!(original,update,lengths,was_weighted: !!parameters[WEIGHTS])
    end

    def apply_extension_controls!(original, update, lengths, was_weighted: false)
      layout,offsets=extension_controls(original,lengths,update.fetch('perimeter_mm'))
      return update if offsets.all?(&:zero?) && !was_weighted
      unless update['stepped_abutment_layout'] && update.fetch('construction','Trussed')=='Trussed' &&
          %w[gable_edges insert_gables].all? { |key| Array(update[key]).empty? }
        raise 'Plane-preserving stepped extensions currently require a trussed roof without gables'
      end
      update['stepped_abutment_layout']=layout
      update.delete(WEIGHTS)
      update[WEIGHTS]=offsets unless offsets.all?(&:zero?)
      unless extension_surface_unchanged?(original,update)
        raise 'This eave extension changes an existing roof plane at a corner; no roof was changed'
      end
      boundary=SteppedAbutmentSurface.boundary(layout.fetch('outline'),layout.fetch('cuts'))
      target=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(update['perimeter_mm'].map { |point| point.take(2) })))
      covered=FloorOutline.clip(target,FloorOutline.triangles(boundary)).sum { |part| FloorOutline.area(part) }
      raise 'Extended eave crosses a stepped cut; no roof was changed' if (target.sum { |part| FloorOutline.area(part) }-covered).abs>1.0
      update
    end

    # Both fields are piecewise affine. Their combined partition includes finite
    # edge endpoint branches, so equality at every cell vertex proves equality
    # over the original physical roof, rather than just at selected samples.
    def extension_surface_unchanged?(original, update)
      old=original.fetch('stepped_abutment_layout');changed=update.fetch('stepped_abutment_layout')
      return false unless old.reject { |key,_| key=='outline' }==changed.reject { |key,_| key=='outline' }
      return true if old==changed && original[WEIGHTS]==update[WEIGHTS]
      key=JSON.generate([original.select { |name,_| DEFINITION.include?(name) },
        update.select { |name,_| DEFINITION.include?(name) },original[WEIGHTS],update[WEIGHTS]])
      return @surface_proof.last if @surface_proof && @surface_proof.first==key
      make_points=lambda { |layout| layout.fetch('outline').map { |x,y| Geom::Point3d.new(x.mm,y.mm,0) } }
      before=make_points.call(old);after=make_points.call(changed)
      before.instance_variable_set(:@roof_distance_offsets_mm,original[WEIGHTS]) if original[WEIGHTS]
      after.instance_variable_set(:@roof_distance_offsets_mm,update[WEIGHTS]) if update[WEIGHTS]
      cells=clip_overlapping_cells(CompoundRoof.precise_partition_cells(before),CompoundRoof.precise_partition_cells(after))
      domain=FloorOutline.triangles(original.fetch('perimeter_mm').map { |point| point.take(2) })
      cells=clip_overlapping_cells(cells,domain)
      return false if cells.empty?
      return false if (cells.sum { |cell| FloorOutline.area(cell) }-domain.sum { |cell| FloorOutline.area(cell) }).abs>1.0
      inactive=[old.fetch('inactive')]
      if old['wall_run']
        physical=CompoundRoof.parameter_points(original)
        controls=CompoundRoof.stepped_split_controls(physical,old)
        return false unless controls
        inactive<<controls[3]
      end
      valid=inactive.all? do |excluded|
        cells.all? do |cell|
          cell.all? do |x,y|
            a=CompoundRoof.roof_height_candidates(x,y,before,excluded,require_visible:false).map(&:last).min
            b=CompoundRoof.roof_height_candidates(x,y,after,excluded,require_visible:false).map(&:last).min
            a && b && (a-b).abs<=0.001
          end
        end
      end
      @surface_proof=[key.freeze,valid].freeze
      valid
    rescue ArgumentError,KeyError,IndexError,TypeError
      false
    end

    # Avoid exact polygon clipping for pairs whose bounding boxes cannot meet.
    def clip_overlapping_cells(parts, cutters)
      indexed=cutters.map { |cell| [cell,FloorOutline.bounds(cell)] }
      tolerance=FloorOutline::EPS
      return [] if indexed.empty? || parts.empty?
      bins=nil
      if indexed.length>64
        min_x=indexed.map { |_,box| box[0] }.min;min_y=indexed.map { |_,box| box[1] }.min
        max_x=indexed.map { |_,box| box[2] }.max;max_y=indexed.map { |_,box| box[3] }.max
        width=max_x-min_x;height=max_y-min_y
        tile=[Math.sqrt(width*height/indexed.length),[width,height].max/512.0,tolerance*4].max
        bins=Hash.new { |hash,key| hash[key]=[] };overflow=[]
        indexed.each_with_index do |(_,box),index|
          x0=((box[0]-min_x-tolerance)/tile).floor;x1=((box[2]-min_x+tolerance)/tile).floor
          y0=((box[1]-min_y-tolerance)/tile).floor;y1=((box[3]-min_y+tolerance)/tile).floor
          if (x1-x0+1)*(y1-y0+1)>256
            overflow<<index
          else
            (x0..x1).each { |x| (y0..y1).each { |y| bins[[x,y]]<<index } }
          end
        end
      end
      parts.flat_map do |part|
        box=FloorOutline.bounds(part)
        candidates=if bins
          next [] if box[2]<min_x-tolerance || max_x<box[0]-tolerance || box[3]<min_y-tolerance || max_y<box[1]-tolerance
          x0=(([box[0],min_x].max-min_x-tolerance)/tile).floor
          x1=(([box[2],max_x].min-min_x+tolerance)/tile).floor
          y0=(([box[1],min_y].max-min_y-tolerance)/tile).floor
          y1=(([box[3],max_y].min-min_y+tolerance)/tile).floor
          found=overflow.dup
          (x0..x1).each { |x| (y0..y1).each { |y| found.concat(bins.fetch([x,y],[])) } }
          found.uniq.sort.map { |index| indexed[index] }
        else
          indexed
        end
        candidates.filter_map do |cell,bounds|
          next if box[2]<bounds[0]-tolerance || bounds[2]<box[0]-tolerance ||
            box[3]<bounds[1]-tolerance || bounds[3]<box[1]-tolerance
          clipped=FloorOutline.intersection(part,cell)
          clipped unless clipped.empty?
        end
      end
    end

    MANUAL_BOUNDARIES = 'manual_abutment_boundaries'.freeze

    def manual_boundary_geometry(parameters)
      Digest::SHA256.hexdigest(JSON.generate(parameters.values_at('perimeter_mm','wall_footprint_mm','perimeter_source_edges')))
    end

    def manual_boundary_record(parameters,index,prior)
      polygon=parameters.fetch('perimeter_mm');trace=parameters.fetch('wall_footprint_mm');sources=parameters.fetch('perimeter_source_edges')
      raise 'Manual abutment has no unique traced source edge' unless index.is_a?(Integer) && index.between?(0,polygon.length-1) && sources.length==polygon.length && sources[index].is_a?(Integer) && sources[index].between?(0,trace.length-1)
      source=sources[index];edge=[polygon[index],polygon[(index+1)%polygon.length]];datum=[trace[source],trace[(source+1)%trace.length]]
      raise 'Manual abutment requires finite traced geometry' unless (edge+datum).all?{|point|point.is_a?(Array) && point.length==3 && point.all?{|value|value.is_a?(Numeric) && value.finite?}}
      dx=datum.last[0]-datum.first[0];dy=datum.last[1]-datum.first[1];length=Math.hypot(dx,dy)
      raise 'Manual abutment has no complete traced datum' unless length>0.1 && edge.all?{|point|((point[0]-datum.first[0])*dy-(point[1]-datum.first[1])*dx).abs/length<=0.1 && (point[2]-datum.first[2]).abs<=0.1}
      spans=edge.map{|point|((point[0]-datum.first[0])*dx+(point[1]-datum.first[1])*dy)/length}.minmax
      raise 'Manual abutment does not overlap its traced source' unless [spans.last,length].min-[spans.first,0.0].max>0.1
      value=Float(prior);raise 'Manual abutment has invalid saved eave evidence' unless value.finite? && value.between?(0.0,2000.0)
      {'kind'=>'manual_inactive_boundary','version'=>1,'tool'=>'wall_abutment','source_edge'=>source,'edge_mm'=>edge.map(&:dup),
        'trace_edge_mm'=>datum.map(&:dup),'prior_eave_mm'=>value,'geometry_sha256'=>manual_boundary_geometry(parameters)}
    end

    def valid_manual_boundary?(parameters,index,record)
      return false unless record.is_a?(Hash) && record['kind']=='manual_inactive_boundary' && record['version']==1 && record['tool']=='wall_abutment' && Array(parameters['abutment_edges']).include?(index)
      return false unless Array(parameters.fetch('abutment_wall_pids',{})[index.to_s] || parameters.fetch('abutment_wall_pids',{})[index]).empty?
      return false if parameters[REFERENCE] || parameters['stepped_abutment_layout'] || parameters['square_exposed_balcony_end'] || parameters[WEIGHTS]
      manual_boundary_record(parameters,index,record.fetch('prior_eave_mm'))==record
    rescue ArgumentError,KeyError,IndexError,TypeError,NoMethodError,RuntimeError
      false
    end

    def valid_manual_boundaries?(parameters)
      return true unless parameters.key?(MANUAL_BOUNDARIES)
      records=parameters[MANUAL_BOUNDARIES]
      records.is_a?(Hash) && records.all?{|key,record|key.is_a?(String) && key==Integer(key).to_s && valid_manual_boundary?(parameters,Integer(key),record)}
    rescue ArgumentError,TypeError
      false
    end

    def remapped_manual_boundaries(parameters,update)
      records=parameters[MANUAL_BOUNDARIES] || {};raise 'Invalid manual abutment provenance collection' unless records.is_a?(Hash)
      raise 'Stale manual abutment provenance; no roof was changed' unless valid_manual_boundaries?(parameters)
      return {} if update[REFERENCE] || update['stepped_abutment_layout'] || update['square_exposed_balcony_end'] || update[WEIGHTS]
      result={}
      records.each do |key,record|
        index=Integer(key);raise 'Stale manual abutment provenance; no roof was changed' unless valid_manual_boundary?(parameters,index,record)
        candidates=Array(update['perimeter_source_edges']).each_index.select{|i|update['perimeter_source_edges'][i]==record['source_edge'] && Array(update['abutment_edges']).include?(i)}
        next unless candidates.one?
        target=candidates.first
        trace=update.fetch('wall_footprint_mm');source=record.fetch('source_edge')
        next unless [trace[source],trace[(source+1)%trace.length]]==record.fetch('trace_edge_mm')
        next unless Array(update.fetch('abutment_wall_pids',{})[target.to_s] || update.fetch('abutment_wall_pids',{})[target]).empty?
        begin;result[target.to_s]=manual_boundary_record(update,target,record.fetch('prior_eave_mm'));rescue ArgumentError,KeyError,IndexError,TypeError,RuntimeError;end
      end
      result
    end

    def manual_boundary_update(parameters,update,index)
      return update unless parameters.key?(MANUAL_BOUNDARIES) ||
        (Array(update['abutment_edges']).include?(index) && Array(update.fetch('abutment_wall_pids',{})[index.to_s] || update.fetch('abutment_wall_pids',{})[index]).empty?)
      records=remapped_manual_boundaries(parameters,update)
      if Array(update['abutment_edges']).include?(index) && Array(update.fetch('abutment_wall_pids',{})[index.to_s] || update.fetch('abutment_wall_pids',{})[index]).empty? &&
        !update['stepped_abutment_layout'] && !update['square_exposed_balcony_end'] && !update[WEIGHTS]
        prior=update.fetch(SAVED_LENGTHS,{}).fetch(index.to_s){parameters.fetch(SAVED_LENGTHS,{}).fetch(index.to_s){CompoundRoof.selected_eave_projection(parameters,index)}}
        records[index.to_s]=manual_boundary_record(update,index,prior)
      end
      records.empty? ? update.reject{|key,_|key==MANUAL_BOUNDARIES} : update.merge(MANUAL_BOUNDARIES=>records)
    end

    # The existing tool's inverse and forward operations witness legacy intent;
    # absence of a physical owner is never itself admission evidence.
    def manual_boundary_framing_parameters(parameters)
      records=parameters[MANUAL_BOUNDARIES] || {};raise 'Invalid manual abutment provenance collection' unless records.is_a?(Hash)
      raise 'Stale manual abutment provenance; framing was not changed' unless valid_manual_boundaries?(parameters)
      result=records.dup
      unless parameters[REFERENCE] || parameters['stepped_abutment_layout'] || parameters['square_exposed_balcony_end'] || parameters[WEIGHTS]
        Array(parameters['abutment_edges']).each do |index|
          next unless Array(parameters.fetch('abutment_wall_pids',{})[index.to_s] || parameters.fetch('abutment_wall_pids',{})[index]).empty? && !records.key?(index.to_s)
          prior=parameters.fetch(SAVED_LENGTHS,{})[index.to_s]
          next unless prior.is_a?(Numeric) && prior.finite? && prior>0.1 && prior<=2000 && !Array(parameters['exposed_abutment_edges']).include?(index)
          eave,_=wall_abutment_geometry_update(parameters,index)
          restored,_=wall_abutment_geometry_update(eave,index)
          a=parameters.fetch('perimeter_mm');b=restored.fetch('perimeter_mm')
          exact=a.length==b.length && a.zip(b).all?{|first,last|first.zip(last).all?{|x,y|(x-y).abs<=1e-6}} &&
            %w[perimeter_source_edges wall_footprint_mm abutment_edges exposed_abutment_edges abutment_wall_pids].all?{|key|parameters[key]==restored[key]}
          next unless exact
          result[index.to_s]=manual_boundary_record(parameters,index,prior)
        end
      end
      result.empty? ? parameters : parameters.merge(MANUAL_BOUNDARIES=>result)
    end

    def wall_abutment_update(parameters, index)
      update,state=wall_abutment_geometry_update(parameters,index)
      [manual_boundary_update(parameters,update,canonical_eave_index(parameters,index)),state]
    end

    def wall_abutment_geometry_update(parameters, index)
      index=canonical_eave_index(parameters,index)
      if parameters[REFERENCE] && parameters['stepped_abutment_layout']
        return paired_role_update(parameters,index,:wall)
      end
      if (recipe=parameters['square_exposed_balcony_end']) && Array(recipe['finish_edges']).include?(index)
        if (Array(recipe['finish_edges']) & Array(parameters['exposed_abutment_edges'])).empty?
          update,state=CompoundRoof.square_exposed_balcony_end_update(parameters,index)
          return [restore_square_wall_memory(update,recipe),state]
        end
        return square_wall_update(parameters,index)
      end
      if Array(parameters['abutment_edges']).include?(index) && Array(parameters['exposed_abutment_edges']).include?(index)
        points=CompoundRoof.parameter_points(parameters)
        overhang=CompoundRoof.selected_eave_projection(parameters,index)
        remembered=parameters.fetch(SAVED_LENGTHS,{}).dup
        remembered[index.to_s]=overhang if overhang.abs>0.1 || !remembered.key?(index.to_s)
        CompoundRoof.set_abutment_to_traced_edge!(points,index,parameters) if overhang.abs>0.1
        CompoundRoof.validate_points!(points)
        perimeter=overhang.abs<=0.1 ? parameters.fetch('perimeter_mm') : points.map { |point| point.to_a.map(&:to_mm) }
        update=CompoundRoof.envelope_update(parameters).merge('perimeter_mm'=>perimeter,
          'exposed_abutment_edges'=>Array(parameters['exposed_abutment_edges'])-[index],SAVED_LENGTHS=>remembered)
        synchronize_control!(parameters,update,index,-overhang,keep_surface:true)
        return [update,'wall abutment']
      end
      raise 'Change the gable back before making it a wall abutment' if Array(parameters['gable_edges']).include?(index)
      points=CompoundRoof.parameter_points(parameters)
      abutments=Array(parameters['abutment_edges']).map(&:to_i)
      exposed=Array(parameters['exposed_abutment_edges']).map(&:to_i)
      remembered=parameters.fetch(SAVED_LENGTHS,{}).dup
      controls=parameters.fetch(SAVED_CONTROLS,{}).dup
      restoring=Array(parameters['abutment_edges']).include?(index)
      layout=parameters['stepped_abutment_layout']
      if !restoring && layout
        control=layout.fetch('edge_map').each_index.find { |i| Array(layout['edge_map'][i])==[index] }
        if control
          a,b=layout['outline'].values_at(control,(control+1)%layout['outline'].length)
          normal=(a[0]-b[0]).abs<0.001 ? 0 : 1
          controls[index.to_s]={'control'=>control,'axis'=>normal,'coordinate'=>a[normal]}
        end
      end
      current=CompoundRoof.selected_eave_projection(parameters,index)
      if abutments.delete(index)
        requested=remembered.delete(index.to_s) || CompoundRoof.roof_edge_eave_projection(parameters)
        CompoundRoof.offset_perimeter_edge!(points,index,Float(requested)-current)
        exposed.delete(index)
        state='external eave'
      else
        remembered[index.to_s]=current
        CompoundRoof.set_abutment_to_traced_edge!(points,index,parameters)
        abutments << index
        state='wall abutment'
      end
      CompoundRoof.validate_points!(points)
      update=CompoundRoof.envelope_update(parameters).merge(
        'perimeter_mm'=>points.map { |point| point.to_a.map(&:to_mm) },
        'abutment_edges'=>abutments.sort,'exposed_abutment_edges'=>exposed.sort)
      update[SAVED_LENGTHS]=remembered
      update.delete(SAVED_LENGTHS) if remembered.empty?
      delta=CompoundRoof.selected_eave_projection(update,index)-current
      synchronize_control!(parameters,update,index,delta)
      construction_source=nil
      if restoring && (saved=controls.delete(index.to_s))
        outline=update.fetch('stepped_abutment_layout').fetch('outline')
        [saved.fetch('control'),(saved.fetch('control')+1)%outline.length].each do |i|
          outline[i][saved.fetch('axis')]=saved.fetch('coordinate')
        end
        boundary=SteppedAbutmentSurface.boundary(outline,update['stepped_abutment_layout'].fetch('cuts'))
        target=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(update['perimeter_mm'].map { |point| point.take(2) })))
        cells=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(boundary)))
        covered=FloorOutline.clip(target,cells).sum { |part| FloorOutline.area(part) }
        if (target.sum { |part| FloorOutline.area(part) }-covered).abs>1.0
          construction_source=Marshal.load(Marshal.dump(update.reject { |key,_| REFERENCE_KEYS.include?(key) }))
          [index,(index+1)%construction_source['perimeter_mm'].length].each do |i|
            construction_source['perimeter_mm'][i][saved.fetch('axis')]=saved.fetch('coordinate')
          end
          CompoundRoof.validate_points!(CompoundRoof.parameter_points(construction_source))
          source_mask=FloorOutline.triangles(construction_source['perimeter_mm'].map { |point| point.take(2) })
          source_coverage=FloorOutline.clip(source_mask,cells).sum { |part| FloorOutline.area(part) }
          if (source_mask.sum { |part| FloorOutline.area(part) }-source_coverage).abs>1.0
            raise 'The recorded eave control cannot recover its construction surface; no roof was changed'
          end
        end
      end
      update[SAVED_CONTROLS]=controls
      update.delete(SAVED_CONTROLS) if controls.empty?
      if construction_source
        construction_source[SAVED_CONTROLS]=controls
        construction_source.delete(SAVED_CONTROLS) if controls.empty?
        weighted_extension!(construction_source,update,index,Float(requested))
        update=capture_framing_reference(construction_source,update,index,Float(requested),nil)
      end
      [update,state]
    end

    def square_wall_update(parameters, index)
      recipe=parameters.fetch('square_exposed_balcony_end');short=recipe.fetch('finish_edges').last
      overhang=CompoundRoof.selected_eave_projection(parameters,short)
      update=square_exposed_eave_update(parameters,short,0)
      saved=parameters.fetch(SAVED_LENGTHS,{})
      update['square_exposed_balcony_end']['wall_prior_saved_eave']||={'present'=>saved.key?(short.to_s),'value'=>saved[short.to_s]}
      update[SAVED_LENGTHS]=saved.merge(short.to_s=>overhang)
      update['exposed_abutment_edges']=Array(update['exposed_abutment_edges'])-recipe.fetch('finish_edges')
      [update,'wall abutment']
    end

    def restore_square_wall_memory(update, recipe)
      return update unless (prior=recipe['wall_prior_saved_eave'])
      key=recipe.fetch('finish_edges').last.to_s
      saved=update.fetch(SAVED_LENGTHS,{}).dup
      prior.fetch('present') ? saved[key]=prior['value'] : saved.delete(key)
      saved.empty? ? update.delete(SAVED_LENGTHS) : update[SAVED_LENGTHS]=saved
      update
    end

    def square_wall_to_exposed_update(parameters, index)
      if parameters[REFERENCE] && parameters['stepped_abutment_layout']
        return paired_role_update(parameters,index,:exposed)
      end
      recipe=parameters.fetch('square_exposed_balcony_end');short=recipe.fetch('finish_edges').last
      requested=parameters.fetch(SAVED_LENGTHS,{}).fetch(short.to_s,0)
      exposed=parameters.merge('exposed_abutment_edges'=>(Array(parameters['exposed_abutment_edges'])|recipe.fetch('finish_edges')).sort)
      update=square_exposed_eave_update(exposed,short,requested)
      restore_square_wall_memory(update,recipe)
      update['square_exposed_balcony_end'].delete('wall_prior_saved_eave')
      [update,'exposed abutment with fascia']
    end

    # The edited edge and the unextended construction source have separate eave
    # memories. Apply the existing role operation to each, then rederive weights.
    def paired_role_update(parameters, index, operation=:wall)
      original=parameters.fetch(REFERENCE)
      raise 'Paired eave roles require an existing stepped roof' unless parameters['stepped_abutment_layout'] && original['stepped_abutment_layout']
      raise 'The eave source definition changed; no roof was changed' unless reference_matches_definition?(parameters,original)
      plain=lambda { |values| values.reject { |key,_| REFERENCE_KEYS.include?(key) } }
      change=lambda do |values|
        input=plain.call(values)
        finish_ids=parameters['square_exposed_balcony_end']&.fetch('finish_edges')
        role_ids=finish_ids && finish_ids.include?(index) ? finish_ids : [index]
        input=input.merge('exposed_abutment_edges'=>((Array(input['exposed_abutment_edges'])-role_ids)|(Array(parameters['exposed_abutment_edges'])&role_ids)).sort)
        case operation
        when :wall then wall_abutment_update(input,index)
        when :exposed then CompoundRoof.exposed_abutment_update(input,index)
        else raise ArgumentError,'Unknown paired edge role operation'
        end
      end
      update,state=change.call(parameters)
      source,_=change.call(original)
      [[parameters,update],[original,source]].each do |before,after|
        same=before.fetch('perimeter_mm').length==after.fetch('perimeter_mm').length &&
          before['perimeter_source_edges']==after['perimeter_source_edges']
        changed=before.fetch('perimeter_mm').each_index.select do |i|
          before['perimeter_mm'][i].zip(after['perimeter_mm'][i]).any? { |a,b| (a-b).abs>0.001 }
        end
        square=square_role_scope(before,after,index)
        if !!before['square_exposed_balcony_end']!=!!after['square_exposed_balcony_end'] && !square
          same=false
        end
        allowed_vertices=square ? square.fetch(:vertices) : [index,(index+1)%before['perimeter_mm'].length]
        allowed_roles=square ? square.fetch(:roles) : [index]
        same &&= (changed-allowed_vertices).empty?
        %w[abutment_edges exposed_abutment_edges].each do |key|
          same &&= ((Array(before[key])-Array(after[key])) | (Array(after[key])-Array(before[key]))).all? { |i| allowed_roles.include?(i) }
        end
        old=before.fetch('stepped_abutment_layout');new_layout=after.fetch('stepped_abutment_layout')
        same &&= old['outline'].length==new_layout['outline'].length && old['cuts']==new_layout['cuts'] && old['wall_run']==new_layout['wall_run']
        if square
          same &&= old.reject { |key,_| key=='inactive' }==new_layout.reject { |key,_| key=='inactive' }
          inactive_delta=(Array(old['inactive'])-Array(new_layout['inactive'])) | (Array(new_layout['inactive'])-Array(old['inactive']))
          same &&= square[:mode_transition] ? inactive_delta.empty? : inactive_delta==[square.fetch(:control)]
        end
        raise 'This exposed-end topology cannot retain its eave references; no roof was changed' unless same
      end
      [rebase_eave_state(update,source),state]
    end

    def rebase_eave_state(update, source)
      unless update['perimeter_source_edges']==source['perimeter_source_edges'] && update['perimeter_mm'].length==source['perimeter_mm'].length
        raise 'The edited eave no longer shares its source edge identities; no roof was changed'
      end
      unless square_recipe_identity(update)==square_recipe_identity(source)
        raise 'The square end no longer shares its source recipe; no roof was changed'
      end
      lengths={}
      update.fetch('perimeter_mm').each_index do |i|
        next if (Array(update['abutment_edges'])+Array(update['gable_edges'])).include?(i)
        next if Array(source['perimeter_source_edges'])[i].nil?
        current=CompoundRoof.selected_eave_projection(update,i)
        prior=CompoundRoof.selected_eave_projection(source,i)
        lengths[i.to_s]=current if (current-prior).abs>0.1
      end
      update['stepped_abutment_layout']=Marshal.load(Marshal.dump(source.fetch('stepped_abutment_layout')))
      update.delete(WEIGHTS)
      apply_extension_controls!(source,update,lengths)
      suspended=suspended_eave_memory?(update,source)
      if lengths.empty? && !suspended
        return update
      end
      update[REFERENCE]=source
      update[LENGTHS]=lengths
      # The wrapper refreshes this from the rebased source in the same operation.
      update['eave_reference_network']=nil
      update
    end

    def square_recipe_identity(parameters)
      recipe=parameters['square_exposed_balcony_end']
      recipe && recipe.select { |key,_| %w[control pick_edges finish_edges].include?(key) }
    end

    def suspended_eave_memory?(parameters, original)
      [SAVED_LENGTHS,SAVED_CONTROLS].any? { |key| parameters[key]!=original[key] } ||
        parameters['square_exposed_balcony_end']!=original['square_exposed_balcony_end']
    end

    # The legacy square tool retains IDs: three consecutive finish edges and
    # exactly their last two endpoint records form its complete edit recipe.
    def square_role_scope(before, after, index)
      previous=before['square_exposed_balcony_end'];following=after['square_exposed_balcony_end']
      mode_transition=false
      if previous && following
        return nil unless square_recipe_identity(before)==square_recipe_identity(after)
        ids=previous.fetch('finish_edges')
        modes=[before,after].map { |values| (Array(values['exposed_abutment_edges'])&ids).sort }
        return nil unless modes==[ids.sort,[]] || modes==[[],ids.sort]
        mode_transition=true
      else
        return nil unless !!previous!=!!following
      end
      recipe=previous || following;count=before.fetch('perimeter_mm').length
      finish=recipe.fetch('finish_edges');short=finish.last
      expected=[(short-2)%count,(short-1)%count,short]
      picks=[(short-3)%count,*expected]
      control=recipe.fetch('control')
      snapshots=recipe.fetch('prior_points').keys.map { |key| Integer(key) }.sort
      vertices=[short,(short+1)%count].sort
      whole=[*finish,(short+1)%count].sort
      return nil unless finish==expected && recipe.fetch('pick_edges')==picks && picks.include?(index) &&
        control.is_a?(Integer) && control.between?(0,before.fetch('stepped_abutment_layout').fetch('outline').length-1) &&
        [vertices,whole].include?(snapshots)
      {vertices:mode_transition ? whole : snapshots,roles:finish,control:control,mode_transition:mode_transition}
    rescue KeyError,ArgumentError,TypeError,NoMethodError
      nil
    end

    # Keep a one-edge edit and its existing calculation control in agreement.
    def exposed_end_controls(parameters, index)
      layout=parameters.fetch('stepped_abutment_layout');outline=layout.fetch('outline')
      a,b=parameters.fetch('perimeter_mm').values_at(index,(index+1)%parameters['perimeter_mm'].length)
      dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy)
      return [] unless run>0.1
      inactive=Array(layout.fetch('inactive'))
      mapped=inactive.select { |i| Array(layout.fetch('edge_map')[i]).include?(index) }
      (mapped.empty? ? inactive : mapped).select do |i|
        u,v=outline.values_at(i,(i+1)%outline.length)
        ux=v[0]-u[0];uy=v[1]-u[1];length=Math.hypot(ux,uy)
        next false unless length>0.1 && (dx*ux+dy*uy)/(run*length)>0.999999
        next false if ((u[0]-a[0])*uy-(u[1]-a[1])*ux)/length < -0.001
        [a,b].all? do |point|
          distance=((point[0]-u[0])*ux+(point[1]-u[1])*uy)/length
          distance.between?(-0.001,length+0.001)
        end
      end
    end

    def synchronize_control!(parameters, update, index, delta, keep_surface: false)
      layout=parameters['stepped_abutment_layout']
      return update unless layout
      perimeter=parameters.fetch('perimeter_mm')
      a,b=perimeter.values_at(index,(index+1)%perimeter.length)
      controls=layout.fetch('outline')
      if keep_surface && Array(parameters['abutment_edges']).include?(index) && Array(parameters['exposed_abutment_edges']).include?(index)
        target=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(update.fetch('perimeter_mm').map { |point| point.take(2) })))
        area=target.sum { |part| FloorOutline.area(part) }
        contains=lambda { |outline| (area-FloorOutline.clip(target,FloorOutline.triangles(outline)).sum { |part| FloorOutline.area(part) }).abs<=1.0 }
        retained=Marshal.load(Marshal.dump(layout))
        unless contains.call(controls)
          saved=parameters.fetch(SAVED_CONTROLS,{})[index.to_s]
          candidates=exposed_end_controls(parameters,index)
          control=saved && candidates.include?(saved['control']) ? saved['control'] : (candidates.one? ? candidates.first : nil)
          raise 'The exposed end has no single inactive calculation boundary; no roof was changed' unless control
          u,v=controls.values_at(control,(control+1)%controls.length)
          axis=(u[0]-v[0]).abs<0.001 ? 0 : 1
          coordinates=[]
          coordinates<<Float(saved['coordinate']) if saved && saved['control']==control && saved['axis']==axis
          coordinates<<update.fetch('perimeter_mm').fetch(index).fetch(axis)
          accepted=coordinates.uniq.any? do |coordinate|
            trial=Marshal.load(Marshal.dump(layout))
            [control,(control+1)%controls.length].each { |i| trial['outline'][i][axis]=coordinate }
            next false unless contains.call(trial['outline']) && extension_surface_unchanged?(parameters,parameters.merge('stepped_abutment_layout'=>trial))
            retained=trial
            true
          end
          raise 'This exposed eave would change an established roof plane; no roof was changed' unless accepted
        end
        update['stepped_abutment_layout']=retained
        return update
      end
      control=layout.fetch('edge_map').each_index.select { |i| Array(layout['edge_map'][i]).include?(index) }
      if control.empty?
        control=controls.each_index.select do |i|
          u,v=controls.values_at(i,(i+1)%controls.length)
          [a,b].all? { |point| FloorOutline.on_segment?(u,v,point.take(2)) }
        end
      end
      if control.empty? && (saved=parameters.fetch(SAVED_CONTROLS,{})[index.to_s]) &&
          Array(layout.fetch('inactive')).include?(saved['control']) && Array(layout.fetch('edge_map')[saved['control']]).empty?
        control=[saved['control']]
      end
      raise 'This edge has no single stepped-roof control; no roof was changed' unless control.one?
      control=control.first
      others=Array(layout.fetch('edge_map')[control])-[index]
      raise 'This stepped-roof control also serves another eave; no roof was changed' unless others.empty?
      changed=Marshal.load(Marshal.dump(layout))
      if keep_surface
        target=FloorOutline.validate(FloorOutline.clean(update.fetch('perimeter_mm').map { |point| point.take(2) }))
        source=SteppedAbutmentSurface.boundary(controls,layout.fetch('cuts'))
        cells=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(source)))
        covered=FloorOutline.clip(FloorOutline.triangles(target),cells).sum { |part| FloorOutline.area(part) }
        if (FloorOutline.area(target)-covered).abs<=1.0
          update['stepped_abutment_layout']=changed
          return update
        end
      end
      dx,dy=b[0]-a[0],b[1]-a[1]
      length=Math.hypot(dx,dy)
      target=update.fetch('perimeter_mm').fetch(index)
      shift=dx.abs<dy.abs ? [target[0]-controls[control][0],0.0] : [0.0,target[1]-controls[control][1]]
      [control,(control+1)%controls.length].each do |i|
        changed['outline'][i][0]+=shift[0]
        changed['outline'][i][1]+=shift[1]
      end
      if Array(parameters['abutment_edges']).include?(index)!=Array(update['abutment_edges']).include?(index)
        inactive=Array(changed.fetch('inactive'))-[control]
        if Array(update['abutment_edges']).include?(index)
          inactive << control
          changed['edge_map'][control]=[]
        else
          changed['edge_map'][control]=[index]
        end
        changed['inactive']=inactive.sort
      end
      boundary=SteppedAbutmentSurface.boundary(changed.fetch('outline'),changed.fetch('cuts'))
      expected=FloorOutline.validate(FloorOutline.clean(update.fetch('perimeter_mm').map { |point| point.take(2) }))
      actual=FloorOutline.triangles(FloorOutline.validate(FloorOutline.clean(boundary)))
      covered=FloorOutline.clip(FloorOutline.triangles(expected),actual).sum { |part| FloorOutline.area(part) }
      # Accepted physical trims can be smaller than the calculation outline.
      if (FloorOutline.area(expected)-covered).abs>1.0
        raise 'This edge edit crosses a stepped-roof cut or leaves its calculation outline; no roof was changed'
      end
      update['stepped_abutment_layout']=changed
      update
    end

    def reconcile_update(parameters, update, operation)
      if parameters.key?(MANUAL_BOUNDARIES) && update.key?(MANUAL_BOUNDARIES)
        if update[MANUAL_BOUNDARIES]==parameters[MANUAL_BOUNDARIES] && manual_boundary_geometry(parameters)!=manual_boundary_geometry(update)
          update=update.merge(MANUAL_BOUNDARIES=>remapped_manual_boundaries(parameters,update))
        else
          raise 'Stale manual abutment provenance; no roof was changed' unless valid_manual_boundaries?(update)
        end
      end
      return update if operation=='SBG change compound roof eave'
      edge_role_change=['SBG change compound roof wall abutment','SBG change compound roof exposed abutment'].include?(operation)
      paired=edge_role_change && update[REFERENCE] && update.key?('eave_reference_network') && update['eave_reference_network'].nil?
      if parameters[WEIGHTS] && operation=='SBG change compound roof exposed abutment' &&
          GEOMETRY.any? { |key| parameters[key]!=update[key] } && !paired
        raise 'This exposed-end geometry edit needs its extended-eave reference updated first; no roof was changed'
      end
      return update if paired
      return update unless DEFINITION.any? { |key| parameters[key]!=update[key] }
      result=update.reject { |key,_| REFERENCE_KEYS.include?(key) }
      result.delete(SAVED_CONTROLS) if !edge_role_change && GEOMETRY.any? { |key| parameters[key]!=update[key] }
      if parameters['perimeter_source_edges']!=update['perimeter_source_edges'] ||
        parameters.fetch('perimeter_mm').length!=update.fetch('perimeter_mm').length
        result.delete(SAVED_LENGTHS)
        result.delete(SAVED_CONTROLS)
      end
      result
    end

    def scoped_edge_update?(parameters, update, operation, network)
      before=parameters.fetch('perimeter_mm')
      after=update.fetch('perimeter_mm')
      return false unless before.length==after.length
      changed=before.each_index.select { |i| before[i].zip(after[i]).any? { |a,b| (a-b).abs>0.001 } }
      index=parameters.fetch('perimeter_mm').each_index.find { |i| changed.sort==[i,(i+1)%parameters['perimeter_mm'].length].sort }
      if !index && operation=='SBG change compound roof eave' && (recipe=parameters['square_exposed_balcony_end'])
        short=recipe.fetch('finish_edges').last
        chain=[*recipe.fetch('finish_edges'),(short+1)%before.length]
        index=short if changed.sort==chain.sort
      end
      if !index && operation=='SBG change compound roof exposed abutment' && (recipe=parameters['square_exposed_balcony_end'])
        snapshots=recipe.fetch('prior_points').keys.map { |key| Integer(key) }
        index=recipe.fetch('finish_edges').last if (changed-snapshots).empty?
      end
      if !index && operation=='SBG change compound roof wall abutment' && (recipe=parameters['square_exposed_balcony_end'])
        short=recipe.fetch('finish_edges').last
        index=short if (changed-[*recipe.fetch('finish_edges'),(short+1)%before.length]).empty?
      end
      return false unless index
      expected=case operation
      when 'SBG change compound roof eave'
        requested=update.fetch(LENGTHS,{})[index.to_s] || CompoundRoof.selected_eave_projection(update,index).round(9)
        eave_update(parameters,index,requested,network)
      when 'SBG change compound roof wall abutment'
        wall_abutment_update(parameters,index).first
      when 'SBG change compound roof exposed abutment'
        CompoundRoof.exposed_abutment_update(parameters,index).first
      else
        return false
      end
      reconcile_update(parameters,expected,operation)==update
    rescue ArgumentError, RuntimeError, KeyError, IndexError
      false
    end

    def reference(parameters)
      parameters[REFERENCE] || parameters.reject { |key, _| [REFERENCE,LENGTHS].include?(key) }
    end

    def reference_matches_definition?(parameters, original)
      keys=DEFINITION-%w[perimeter_mm stepped_abutment_layout square_exposed_balcony_end]
      layout=->(p) { (p['stepped_abutment_layout'] || {}).reject { |key,_| key=='outline' } }
      keys.all? { |key| original[key]==parameters[key] } && layout.call(original)==layout.call(parameters) &&
        square_recipe_identity(original)==square_recipe_identity(parameters)
    end

    # Keep only framing provenance; the original roof editor owns its update.
    def capture_framing_reference(parameters, update, index, requested, network)
      requested=Float(requested)
      raise 'Eave overhang must be a finite, non-negative measurement' unless requested.finite? && requested>=0
      original=reference(parameters)
      lengths=parameters.fetch(LENGTHS,{}).merge(Integer(index).to_s=>requested)
      clean=update.reject { |key,_| key=='eave_edge_distance_offsets_mm' }
      suspended=suspended_eave_memory?(update,original)
      if !suspended && lengths.all? { |key,value| (value-CompoundRoof.selected_eave_projection(original,Integer(key))).abs<=0.1 }
        if reference_matches_definition?(parameters,original)
          clean=clean.merge('perimeter_mm'=>original.fetch('perimeter_mm'))
          clean['stepped_abutment_layout']=original['stepped_abutment_layout'] if original['stepped_abutment_layout']
        end
        return clean.reject { |key,_| [REFERENCE,LENGTHS,'eave_reference_network',WEIGHTS].include?(key) }
      end
      clean.merge(REFERENCE=>original,LENGTHS=>lengths,
        'eave_reference_network'=>parameters.fetch('eave_reference_network',network))
    end

    def framing_inputs(parameters)
      parameters=manual_boundary_framing_parameters(parameters)
      result=parameters.reject { |key,_| ((REFERENCE_KEYS-[WEIGHTS])+[SAVED_LENGTHS,SAVED_CONTROLS]).include?(key) }
      if parameters[WEIGHTS]
        validated_surface_offsets(parameters)
        # parameter_points validates the weighted surface at every consumer.
        # Keep its small provenance contract until the weights are removed.
        result=result.merge(parameters.select { |key,_| [REFERENCE,LENGTHS].include?(key) })
      end
      original=parameters[REFERENCE]
      if original && reference_matches_definition?(parameters,original) && parameters.fetch('construction','Trussed')=='Trussed' &&
        %w[gable_edges abutment_edges insert_gables].all? { |key| Array(parameters[key]).empty? } &&
        parameters.fetch(LENGTHS,{}).any? { |key,value| Float(value)<CompoundRoof.selected_eave_projection(original,Integer(key))-0.1 }
        result=result.merge('_shortened_eave_end_profile'=>true)
      end
      result
    end

    def retained_surface_frame?(parameters, network)
      original=parameters[REFERENCE];lengths=parameters[LENGTHS];source_network=parameters['eave_reference_network']
      return false unless original && lengths.is_a?(Hash) && !lengths.empty? && source_network.is_a?(Hash) && network.is_a?(Hash) &&
        source_network['ridge'].is_a?(Array) && !source_network['ridge'].empty?
      return false unless parameters['stepped_abutment_layout'] &&
        reference_matches_definition?(parameters,original) && parameters.fetch('construction','Trussed')=='Trussed' &&
        %w[gable_edges insert_gables].all? { |key| Array(parameters[key]).empty? }
      return false unless lengths.all? do |key,value|
        length=Float(value)
        physical=parameters.reject { |name,_| name==WEIGHTS }
        length.finite? && length>=0 &&
          (length-CompoundRoof.selected_eave_projection(physical,Integer(key))).abs<=0.1
      end
      derived,offsets=extension_controls(original,lengths,parameters.fetch('perimeter_mm'))
      return false unless parameters['stepped_abutment_layout']==derived &&
        (parameters[WEIGHTS] || Array.new(offsets.length,0.0))==offsets
      return false unless offsets.all?(&:zero?) || extension_surface_unchanged?(original,parameters)
      ridges=lambda do |data|
        Array(data['ridge']).map do |edge|
          raise ArgumentError unless edge.is_a?(Array) && edge.length==2 && edge.all? { |point| point.is_a?(Array) && point.length==3 }
          edge.map { |point| point.map { |value| number=Float(value);raise ArgumentError unless number.finite?;number.round(3) } }.sort
        end.sort
      end
      ridges.call(network)==ridges.call(source_network)
    rescue ArgumentError,KeyError,TypeError,IndexError
      false
    end

    def framing_handoff(model, roof, parameters, network)
      current=framing_inputs(parameters)
      unless retained_surface_frame?(parameters,network)
        raise 'Extended eave no longer matches its recorded roof surface; no framing was changed' if parameters[WEIGHTS]
        return CompoundRoofFraming.build(model,roof,current,network)
      end
      original=parameters.fetch(REFERENCE)
      source=current.reject { |key,_| [WEIGHTS,REFERENCE,LENGTHS].include?(key) }.merge(original.select { |key,_| GEOMETRY.include?(key) })
      source['square_exposed_balcony_end']=original['square_exposed_balcony_end']
      frame=CompoundRoofFraming.build(model,roof,source,parameters.fetch('eave_reference_network'))
      finish_tails(frame,parameters)
      coverage=CompoundRoofFraming.plan_coverage_report(frame,current)
      frame.set_attribute(CompoundRoof::D,'coverage_max_gap_mm',coverage[:max_gap_mm])
      frame.set_attribute(CompoundRoof::D,'coverage_sample_count',coverage[:sample_count])
      frame.set_attribute(CompoundRoof::D,'coverage_worst_point_json',coverage[:worst_point].to_json)
      frame.set_attribute(CompoundRoof::D,'coverage_threshold_mm',coverage[:threshold_mm])
      frame.set_attribute(CompoundRoof::D,'coverage_passed',coverage[:passed])
      if (saved=frame.get_attribute(CompoundRoof::D,'truss_block_plan_json'))
        plan=JSON.parse(saved).merge('physical_perimeter_mm'=>current.fetch('perimeter_mm'),
          'eave_reference_perimeter_mm'=>original.fetch('perimeter_mm'))
        frame.set_attribute(CompoundRoof::D,'truss_block_plan_json',plan.to_json)
      end
      frame
    end

    def finish_tails(frame, parameters)
      return 0 unless parameters[REFERENCE]
      original = reference(parameters)
      polygon = original.fetch('perimeter_mm')
      changed = 0
      parameters.fetch(LENGTHS).each do |key, length|
        index = Integer(key)
        a, b = polygon[index], polygon[(index + 1) % polygon.length]
        dx, dy = b[0]-a[0], b[1]-a[1]
        run = Math.hypot(dx, dy)
        normal = Geom::Vector3d.new(dy/run, -dx/run, 0)
        tangent = Geom::Vector3d.new(dx/run, dy/run, 0)
        old_limit = normal.x*a[0]+normal.y*a[1]
        overhang = CompoundRoof.selected_eave_projection(original,index)
        delta = Float(length)-overhang
        next if delta.abs <= 0.1
        wall = old_limit-overhang
        interval = [a,b].map { |point| tangent.x*point[0]+tangent.y*point[1] }.minmax
        each_member(frame) do |part, transform|
          vertices = part.entities.grep(Sketchup::Face).flat_map(&:vertices).uniq.map { |v| v.position.transform(transform) }
          next if vertices.empty?
          projection = vertices.map { |v| normal.x*v.x.to_mm+normal.y*v.y.to_mm }
          next if projection.max <= wall+0.1 || projection.max > old_limit+100.0
          tail = vertices.zip(projection).select { |_, value| value > wall+0.1 }.map(&:first)
          next unless tail.any? { |point| (tangent.x*point.x.to_mm+tangent.y*point.y.to_mm).between?(interval.first-0.1,interval.last+0.1) }
          next if projection.max <= old_limit+delta+0.1 && delta < 0
          if delta > 0
            next unless part.name.match?(/top chord|rafter/i)
            coordinates=JSON.parse(part.get_attribute(CompoundRoof::D,'member_coordinates_json'))
            ends=coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)).transform(transform) }
            next if (ends.last.z-ends.first.z).abs<=0.1.mm
            next if ((ends.last-ends.first).dot(normal)).abs <= 0.1.mm
            next if projection.max < old_limit-50.0
          end
          if tail.any? { |point| !(tangent.x*point.x.to_mm+tangent.y*point.y.to_mm).between?(interval.first-100.0,interval.last+100.0) }
            raise 'The selected eave tail crosses another roof edge; no framing was changed'
          end
          clearance = delta > 0 ? [old_limit-projection.max,0.0].max : 0.0
          plane = [normal.x,normal.y,0,-(old_limit+delta-clearance).mm]
          changed += 1 if fit_tail(part,transform,normal,wall,plane,delta)
        end
      end
      frame.set_attribute(CompoundRoof::D,'eave_tail_adjustment_count',changed)
      changed
    end

    def each_member(parent, transform = Geom::Transformation.new, &block)
      parent.entities.grep(Sketchup::Group).each do |part|
        position = transform*part.transformation
        if part.get_attribute(CompoundRoof::D,'member_coordinates_json')
          block.call(part,position)
        else
          each_member(part,position,&block)
        end
      end
    end

    # Move the terminal cut and stock end, retaining the section and inner joints.
    def fit_tail(part, transform, normal, wall, target, delta)
      faces = part.entities.grep(Sketchup::Face)
      points = faces.flat_map(&:vertices).uniq.map { |v| v.position.transform(transform) }
      centre = Geom::Point3d.new(3.times.map { |i| points.sum { |point| point[i] }/points.length })
      planes = faces.map do |face|
        vertices = face.outer_loop.vertices.map { |v| v.position.transform(transform) }
        plane = Geom.fit_plane_to_points(vertices)
        plane = plane.map { |value| -value } if plane.first(3).zip(centre.to_a).sum { |a,b| a*b }+plane[3] > 0
        [plane,face.material,face.back_material,face.layer]
      end.uniq { |plane, *_| plane.map { |value| value.round(9) } }
      outward = planes.index { |plane, *_| plane[0]*normal.x+plane[1]*normal.y > 0.999999 && plane[2].abs < 1.0e-6 }
      if delta > 0
        return false unless outward
        coordinates=JSON.parse(part.get_attribute(CompoundRoof::D,'member_coordinates_json'))
        axis_points=coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)).transform(transform) }
        end_index=axis_points.each_index.max_by { |i| normal.x*axis_points[i].x+normal.y*axis_points[i].y }
        direction=(axis_points[end_index]-axis_points[1-end_index]).normalize
        first=Geom.intersect_line_plane(axis_points,planes[outward].first)
        last=Geom.intersect_line_plane(axis_points,target)
        raise 'The eave extension has no terminal axis' unless first && last
        movement=last-first
        planes.each_with_index do |(plane,*finish),index|
          next if index==outward || plane.first(3).zip(direction.to_a).sum { |a,b| a*b }<0.999999
          cap=points.select { |point| (plane.first(3).zip(point.to_a).sum { |a,b| a*b }+plane[3]).abs<=0.01.mm }
          next if cap.empty? || !cap.all? { |point| normal.x*point.x.to_mm+normal.y*point.y.to_mm>wall+0.1 }
          moved=plane.dup;moved[3]-=plane.first(3).zip(movement.to_a).sum { |a,b| a*b }
          planes[index]=[moved,*finish]
        end
        planes[outward] = [target,*planes[outward].drop(1)]
      else
        planes << [target,*planes.first.drop(1)]
      end
      vertices = planes.combination(3).filter_map do |triplet|
        line = Geom.intersect_plane_plane(triplet[0][0],triplet[1][0])
        point = line && Geom.intersect_line_plane(line,triplet[2][0])
        point if point && planes.all? { |plane, *_| plane.first(3).zip(point.to_a).sum { |a,b| a*b }+plane[3] <= 0.001.mm }
      end.uniq { |point| point.to_a.map { |value| value.to_mm.round(3) } }
      if vertices.length < 4
        if points.all? { |point| normal.x*point.x.to_mm+normal.y*point.y.to_mm > wall+0.1 }
          part.erase!
          return true
        end
        raise "The eave cut would remove wall-side timber: #{part.name}"
      end
      points.each do |point|
        next if normal.x*point.x.to_mm+normal.y*point.y.to_mm > wall+0.1
        raise 'Eave fitting would move wall-side framing' unless vertices.any? { |v| v.distance(point) <= 0.01.mm }
      end
      inverse = transform.inverse
      polygons = planes.filter_map do |plane, material, back, layer|
        ring = vertices.select { |v| (plane.first(3).zip(v.to_a).sum { |a,b| a*b }+plane[3]).abs <= 0.01.mm }
        next if ring.length < 3
        origin = Geom::Point3d.new(3.times.map { |i| ring.sum { |v| v[i] }/ring.length })
        axis = Geom::Vector3d.new(*plane.first(3))
        u = axis.cross(axis.z.abs < 0.9 ? Z_AXIS : X_AXIS).normalize
        v = axis.cross(u)
        ring.sort_by! { |point| vector=point-origin;Math.atan2(vector.dot(v),vector.dot(u)) }
        [ring.map { |point| point.transform(inverse) },material,back,layer,axis]
      end
      part.entities.clear!
      polygons.each do |ring,material,back,layer,axis|
        face = part.entities.add_face(ring)
        raise 'The eave end cut could not form a complete timber face' unless face
        face.reverse! if face.normal.transform(transform).dot(axis) < 0
        face.material=material;face.back_material=back;face.layer=layer
      end
      raise 'The eave end cut did not produce a closed timber member' unless part.manifold?
      coordinates = JSON.parse(part.get_attribute(CompoundRoof::D,'member_coordinates_json'))
      endpoints = coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)).transform(transform) }
      outside = endpoints.each_index.max_by { |i| normal.x*endpoints[i].x+normal.y*endpoints[i].y }
      hit = Geom.intersect_line_plane(endpoints,target)
      if delta>0
        origin=endpoints[1-outside];direction=(endpoints[outside]-origin).normalize
        limits=planes.filter_map do |plane,*_|
          along=plane.first(3).zip(direction.to_a).sum { |a,b| a*b }
          next if along<=1.0e-6
          -(plane.first(3).zip(origin.to_a).sum { |a,b| a*b }+plane[3])/along
        end
        limit=limits.min
        raise 'The extended stock has no finite terminal axis' unless limit && limit.finite? && limit>=0
        hit=origin.offset(direction,[limit,origin.distance(endpoints[outside]).to_f].max)
      end
      signed = target.first(3).zip(endpoints[outside].to_a).sum { |a,b| a*b }+target[3]
      coordinates[outside] = hit.transform(inverse).to_a.map(&:to_mm) if hit && (delta>0 || signed>0)
      part.set_attribute(CompoundRoof::D,'member_coordinates_json',coordinates.to_json)
      ends = coordinates.map { |point| Geom::Point3d.new(point.map(&:mm)) }
      part.set_attribute(CompoundRoof::D,'length_mm',ends.first.distance(ends.last).to_mm)
      true
    end
  end
end
