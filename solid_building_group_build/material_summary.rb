# frozen_string_literal: true
require 'json'
require 'time'
require_relative 'library_adapter' unless defined?(SolidBuildingGroupBuild::LibraryAdapter)

module SolidBuildingGroupBuild
  # Snapshot only: never stamps entities, switches scenes or invokes a generator.
  module MaterialSummary
    extend self
    D = 'solid_building_group_build'
    SPEC_KEYS = %w[wall_parameters_json window_spec_json door_spec_json slab_spec_json
                   timber_floor_spec ceiling_spec_json compound_parameters_json
                   gable_parameters_json zone_spec_json].freeze
    CONTEXT_KEYS = %w[tag role name source_path entity_kind entity_role material_id product_id product_name
                      unit_id level_id label door_product_id window_product_id hardware_product_id hardware_function depth_mm
                      opening_source_path component_definition thickness_mm width_mm height_mm wall_height_mm
                      stud_depth_mm stud_width_mm lining type door_type profile_name roof_colour_id fascia_colour_id
                      gutter_colour_id frame_finish colour finish costing_components internal_masonry_costing_components
                      frame_type top_profile top_profile_pitch_degrees top_profile_points_mm component_record
                      component_width_mm component_width_basis component_definition_guid room_name zone_name length_mm leg_mm bearing_mm
                      opening_mark opening_type assembly_name window_type hardware_role trim_length_mm trim_width_mm leaf_width_mm
                      glazing glass_type profile].freeze
    SKIP = /(?:LABEL|ANNOTATION|TRACE|COLLABORATION|SITE_TERRAIN|SITE_PROPOSED_TERRAIN|SITE_CUT_FILL|SITE_BOUNDARY|GUIDE|DIMENSION)/i

    def attributes(entity)
      dictionary = entity.attribute_dictionary(D, false)
      result = {}
      dictionary.each_pair { |key,value| result[key] = value } if dictionary
      result
    end

    def plan_area(points)
      origin=points.first
      local=points.map { |p| [p[0]-origin[0],p[1]-origin[1]] }
      local.each_index.sum { |i| a=local[i]; b=local[(i+1)%local.length]; a[0]*b[1]-b[0]*a[1] }.abs/2_000_000.0
    end

    def floor_plan_area(spec, transform)
      footprint=spec['footprint'] || spec['footprint_mm']
      raw=spec['outline_mm'] || (FloorOutline.rect(footprint) if footprint.is_a?(Array) && footprint.length==4)
      outline=FloorOutline.validate(raw)
      holes=Array(spec['stair_openings']).flat_map do |hole|
        cut=hole['outline_mm'] || (FloorOutline.rect(hole['rect']) if hole['rect'].is_a?(Array) && hole['rect'].length==4)
        FloorOutline.triangles(FloorOutline.validate(cut))
      end
      FloorOutline.subtract(FloorOutline.triangles(outline),holes).sum do |piece|
        plan_area(piece.map { |x,y| Geom::Point3d.new(x.mm,y.mm,0).transform(transform).to_a.map { |n| n*25.4 } })
      end
    end

    def ceiling_junction_runs(model, spec, transform, cache)
      raw=spec['raked_vertices_mm'] || spec.fetch('points_mm').map { |x,y| [x,y,spec.fetch('top_mm')] }
      points=raw.map { |p| Geom::Point3d.new(*p.map { |n| Float(n)/25.4 }).transform(transform).to_a.map { |n| n*25.4 } }
      cache['_junction_walls'] ||= model.entities.grep(Sketchup::Group).flat_map do |wall|
        next [] unless wall.get_attribute(D,'kind')=='wall' && Generators.wall_container_axes_valid?(wall)
        [:inner,:outer].flat_map do |side|
          SegmentWalls.path(wall,side).each_cons(2).with_index.map do |(p,q),index|
            setting=SegmentWalls.parameters(wall,index)
            [wall.get_attribute(D,'level_id'),wall.get_attribute(D,'unit_id'),p.to_a.map { |v| v*25.4 },q.to_a.map { |v| v*25.4 },p.z.to_mm+setting['floor_base_offset_mm'].to_f+setting['wall_height_mm'].to_f]
          end
        end
      end
      walls=cache['_junction_walls'].select { |level,unit,*_| level==spec['level_id'] && (unit.to_s.empty? || spec['unit_id'].to_s.empty? || unit==spec['unit_id']) }
      points.each_index.sum do |i|
        a=points[i];b=points[(i+1)%points.length];dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
        next 0.0 if length<0.01
        ux=dx/length;uy=dy/length;intervals=[]
        walls.each do |_level,_unit,p,q,top|
              next unless [p,q].all? { |v| ((v[0]-a[0])*uy-(v[1]-a[1])*ux).abs<1 }
              low,high=[p,q].map { |v| (v[0]-a[0])*ux+(v[1]-a[1])*uy }.minmax
              low=[low,0].max;high=[high,length].min
              next unless high>low+0.01
              next unless [low,high].all? { |v| (a[2]+(b[2]-a[2])*v/length-top).abs<1 }
              intervals << [low,high]
        end
        merged=[]
        intervals.sort.each { |low,high| if merged.empty? || low>merged[-1][1]+0.01;merged << [low,high];else;merged[-1][1]=[merged[-1][1],high].max;end }
        merged.sum { |low,high| (high-low)*Math.sqrt(1+((b[2]-a[2])/length)**2) }
      end
    end

    def rim_dimensions(faces, transform)
      return unless faces.length==6
      caps=faces.select { |f| f.normal.z.abs>0.999999 && f.outer_loop.vertices.length==4 && f.loops.length==1 }
      return unless caps.length==2
      polygon=caps.first.outer_loop.vertices.map { |v| v.position.transform(transform).to_a.map { |n| n*25.4 } }
      opposite=caps.last.outer_loop.vertices.map { |v| v.position.transform(transform).to_a.map { |n| n*25.4 } }
      return unless polygon.all? { |p| opposite.any? { |q| Math.hypot(p[0]-q[0],p[1]-q[1])<0.001 } }
      all=faces.flat_map { |f| f.vertices.map { |v| v.position.transform(transform).to_a.map { |n| n*25.4 } } }
      return unless caps.all? { |f| f.vertices.map { |v| v.position.transform(transform).z.to_mm }.minmax.then { |lo,hi| hi-lo<0.001 } }
      low,high=all.map(&:last).minmax
      return unless high>low && all.all? { |p| [p[2]-low,p[2]-high].map(&:abs).min<0.001 }
      edges=polygon.each_index.map { |i| a=polygon[i];b=polygon[(i+1)%4];[b[0]-a[0],b[1]-a[1]] }
      index=(0..3).max_by { |i| Math.hypot(*edges[i]) };a=edges[index];b=edges[(index+2)%4]
      la=Math.hypot(*a);lb=Math.hypot(*b)
      return unless la>0 && lb>0 && (a[0]*b[1]-a[1]*b[0]).abs/(la*lb)<0.000001
      projections=all.map { |p| ((p[0]-polygon[0][0])*a[0]+(p[1]-polygon[0][1])*a[1])/la }
      width=plan_area(polygon)*1_000_000/((la+lb)/2)
      return unless width>0 && width<la && high-low<la
      { 'length_mm'=>projections.max-projections.min,'width_mm'=>high-low,'thickness_mm'=>width }
    end

    def snapshot(model)
      raise 'Return to the model where Project Setup was opened.' unless Sketchup.active_model == model
      result = { 'schema_version'=>1, 'generated_at'=>Time.now.iso8601,
                 'model_name'=>model.title, 'parts'=>[], 'wall_runs'=>[], 'earthworks'=>[], 'warnings'=>[] }
      result['_zones'] = defined?(ZoneStage) ? ZoneStage.records(model,nil,all_units:true).filter_map do |group,spec|
        face=group.entities.grep(Sketchup::Face).first
        next unless face
        { 'name'=>spec['name'], 'level_id'=>spec['level_id'], 'unit_id'=>spec['unit_id'],
          'points'=>face.outer_loop.vertices.map { |v| v.position.transform(group.transformation).to_a.map { |n| n*25.4 } } }
      end : []
      begin
        result['materials'] = LibraryAdapter.texture_materials.reject { |r| r['deleted'] }
      rescue StandardError => error
        result['materials'] = []
        result['warnings'] << "Library prices unavailable: #{error.message}"
      end
      walk(model.entities, Geom::Transformation.new, {}, [], false, result)
      result.delete('_zones')
      result.delete('_junction_walls')
      result
    end

    def walk(entities, transform, inherited, path, owned, result)
      entities.each do |entity|
        next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        attrs = attributes(entity)
        tag = entity.layer.name
        if attrs['kind'] == 'cut_fill_plan'
          begin
            earth = JSON.parse(attrs.fetch('cut_fill_quantities_json'))
            result['earthworks'] << { 'totals_m3'=>earth['totals_m3'],
              'existing_pid'=>earth['existing_pid'], 'proposed_pid'=>earth['proposed_pid'],
              'context'=>{ 'source_path'=>(path + [entity.persistent_id.to_s]).join('/') } }
          rescue JSON::ParserError, KeyError
            result['warnings'] << 'A saved cut/fill report has no usable quantities.'
          end
          next
        end
        next if tag.match?(SKIP) || attrs['kind'].to_s.match?(/label|trace|zone|cut_fill_plan|terrain/) || entity.name.to_s.match?(/\b(?:plan|room) label\b/i)
        next if tag.match?(/\A(?:SB_WINDOW_DIRECTION|SB_DOOR_SWING|SB_STAIR_PLAN_GRAPHICS|SB_FIXTURE_PLAN_SYMBOLS|SB_ROOF_PLAN_SYMBOLIC_LINES|SB_ROOF_LOWER_PLAN_LINES|SB_ROOF_PLAN_WALL_BELOW)\z/)
        # Scene visibility is deliberately ignored: hidden construction still exists.
        next if attrs['enabled'] == false
        children = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
        owned_here = owned || !attrs['kind'].to_s.empty? || tag.start_with?('SB_')
        combined = transform * entity.transformation
        source = path + [entity.persistent_id.to_s]
        context = inherited.merge(attrs.reject { |key,_| SPEC_KEYS.include?(key) })
        recorded_layers = []
        SPEC_KEYS.each do |key|
          next unless attrs[key].is_a?(String)
          spec = JSON.parse(attrs[key])
          context = context.merge(spec) if spec.is_a?(Hash)
          if spec.is_a?(Hash)
            %w[assembly_layers roof_recorded_layers recorded_floor_layers].each do |field|
              recorded_layers.concat(Array(spec[field]).select { |r| r.is_a?(Hash) && r['representation']=='recorded' && r['enabled']!=false && !r['material_id'].to_s.empty? })
            end
          end
        rescue JSON::ParserError
          result['warnings'] << "#{entity.name}: invalid #{key}; stored specification not used."
        end
        context['tag'] = tag unless %w[Layer0 Untagged].include?(tag)
        context['name'] = entity.name.to_s
        context['name'] = entity.definition.name.to_s if context['name'].empty? && entity.is_a?(Sketchup::ComponentInstance)
        context['source_path'] = source.join('/')
        context['entity_kind'] = attrs['kind']
        context['entity_role'] = attrs['role']
        context['role'] = attrs['role']
        context['profile']=attrs['profile']
        if context['name'].start_with?('Square-set plaster reveals') && context['_opening_width_mm'].is_a?(Numeric) && context['_opening_height_mm'].is_a?(Numeric)
          length=context['_opening_width_mm']+2*context['_opening_height_mm']
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'opening_reveal','length_mm'=>length), 'triangles'=>[], 'run_length_mm'=>length }
          next
        end
        if attrs['kind']=='ceiling' && context['ceiling_junction']=='Square set'
          begin
          length=ceiling_junction_runs(entity.model,context,combined,result)
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'ceiling_junction','length_mm'=>length), 'triangles'=>[], 'run_length_mm'=>length }
          rescue StandardError
            result['warnings'] << "#{context['name']}: ceiling junction outline needs checking."
          end
        end
        if attrs['kind']=='stair'
          stair=JSON.parse(attrs.fetch('stair_spec_json','{}')) rescue {}
          stair={} unless stair.is_a?(Hash)
          dims={'width_mm'=>stair['width']}
          dims['height_mm']=stair['upper_ffl']-stair['lower_ffl'] if [stair['upper_ffl'],stair['lower_ffl']].all? { |v| v.is_a?(Numeric) && v.finite? }
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge(dims).merge('entity_kind'=>'stair_assembly'), 'triangles'=>[] }
        end
        if attrs['kind']=='balustrade_run'
          begin
          spec=JSON.parse(attrs.fetch('balustrade_spec_json'))
          points=spec.fetch('points_mm').map { |p| Geom::Point3d.new(*p.map { |n| Float(n)/25.4 }).transform(combined) }
          raise ArgumentError unless points.length>=2 && points.all? { |p| p.to_a.all?(&:finite?) }
          length=points.each_cons(2).sum { |a,b| a.distance(b).to_mm }
          raise ArgumentError unless length.finite? && length>0
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'balustrade_run','height_mm'=>spec['height_mm'],'thickness_mm'=>spec['glass_mm'],'finish'=>spec['colour_name'],'length_mm'=>length), 'triangles'=>[], 'run_length_mm'=>length }
          next # Complete balustrade run, not separate glass and rail quantities.
          rescue StandardError
            result['warnings'] << "#{context['name']}: balustrade path needs checking."
          end
        end
        if attrs['kind']=='driveway'
          begin
          spec=JSON.parse(attrs.fetch('driveway_spec_json'))
          top=children.grep(Sketchup::Face).select { |face| face.normal.z>0.5 }.max_by(&:area)
          if top
            area=top.area(combined)*25.4**2/1_000_000.0
            points=top.outer_loop.vertices.map { |v| v.position.transform(combined).to_a.map { |n| n*25.4 } }
            a=spec.fetch('garage_point_mm');b=spec.fetch('road_point_mm')
            origin=Geom::Point3d.new(a[0].mm,a[1].mm,0).transform(combined)
            endpoint=Geom::Point3d.new(b[0].mm,b[1].mm,0).transform(combined)
            axis=endpoint-origin;axis.z=0;axis.normalize!
            lateral=Geom::Vector3d.new(-axis.y,axis.x,0)
            projected=points.map { |p| v=Geom::Point3d.new(*p.map { |n| n/25.4 })-origin;[v.dot(axis)*25.4,v.dot(lateral)*25.4] }
            context['length_mm']=projected.map(&:first).minmax.then { |lo,hi| hi-lo }
            context['width_mm']=projected.map(&:last).minmax.then { |lo,hi| hi-lo }
            context['thickness_mm']=spec['thickness_mm']
            result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'driveway_area','name'=>spec['purpose']||'Driveway','finish'=>spec['finish'],'thickness_mm'=>spec['thickness_mm'],'coverage_area_m2'=>plan_area(points)), 'triangles'=>[], 'surface_area_m2'=>area }
          end
          rescue StandardError
            result['warnings'] << "#{context['name']}: driveway surface or specification needs checking."
          end
        end
        if attrs['kind']=='floor' && defined?(FloorOutline)
          begin
          area=floor_plan_area(context,combined)
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'floor_area'), 'triangles'=>[], 'floor_area_m2'=>area }
          rescue StandardError
            result['warnings'] << "#{context['name']}: stored floor outline or stair opening needs checking."
            result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'floor_area'), 'triangles'=>[], 'floor_area_m2'=>nil }
          end
        end
        if attrs['kind']=='garden_bed'
          begin
          spec=JSON.parse(attrs.fetch('garden_bed_spec_json'))
          polygon=FloorOutline.validate(spec.fetch('outline_mm')).map { |p| Geom::Point3d.new(p[0].mm,p[1].mm,0).transform(combined).to_a.map { |n| n*25.4 } }
          perimeter=polygon.each_index.sum { |i| a=polygon[i];b=polygon[(i+1)%polygon.length];Math.hypot(b[0]-a[0],b[1]-a[1]) }
          context['assembly_name']=context['name']
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'garden_bed'), 'triangles'=>[],
            'garden_bed'=>{ 'area_m2'=>plan_area(polygon),'perimeter_mm'=>perimeter,'fill'=>spec['fill'],'fill_depth_mm'=>spec['fill_depth_mm'],'height_mm'=>spec['height_mm'],'thickness_mm'=>spec['thickness_mm'],'edging'=>spec['edging'] } }
          rescue StandardError
            result['warnings'] << "#{context['name']}: garden-bed outline needs checking."
            result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS), 'triangles'=>[], 'garden_bed'=>{} }
          end
          next
        end
        if attrs['component_category']=='Landscaping'
          context['assembly_name']=context['name']
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS).merge('entity_kind'=>'landscape_item'), 'triangles'=>[] }
          next # Plant instances are counted once, not once per foliage face.
        end
        if attrs['path_mm'].is_a?(String) && tag=='SB_ROOF_GUTTERS'
          run=JSON.parse(attrs['path_mm']).map { |p| Geom::Point3d.new(*p.map { |n| Float(n)/25.4 }).transform(combined) }
          length=run.each_cons(2).sum { |a,b| a.distance(b).to_mm }
          stops=children.count { |child| child.respond_to?(:get_attribute) && child.get_attribute(D,'role')=='gutter_stop_end' }
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS), 'triangles'=>[], 'gutter_length_mm'=>length,'gutter_profile'=>attrs['profile'],'stop_end_count'=>stops }
          next # The shell, slots and stop ends belong to this measured run.
        end
        if %w[door window].include?(attrs['kind'])
          context['opening_mark']=context['label']
          context['opening_type']=attrs['kind']
          context['assembly_name']=context['name']
          context['_opening_width_mm']=context['width_mm']
          context['_opening_height_mm']=context['height_mm']
        end
        context['_report_lining_a']=true if entity.name.to_s.match?(/Internal lining A|lining_a/i)
        context['_report_lining_a']=false if entity.name.to_s.match?(/Internal Lining\z/i)
        if attrs['role']=='brick_window_sill'
          width=context['width_mm']
          context['length_mm']=width if width.is_a?(Numeric) && width.finite? && width>0
          context.delete('frame_finish')
          context['height_mm']=attrs['thickness_mm']
          context['width_mm']=attrs['depth_mm']
        end
        if attrs['role']=='masonry_lintel'
          context.delete('thickness_mm')
          context.delete('frame_finish')
          context.delete('door_type')
          width=context['width_mm']; bearing=attrs['bearing_mm']
          context.delete('length_mm')
          if width.is_a?(Numeric) && width.finite? && width>0 && bearing.is_a?(Numeric) && bearing.finite? && bearing>=0
            context['length_mm'] = width+2*bearing
          end
          context['width_mm'] = attrs['leg_mm']
          lengths = children.grep(Sketchup::Edge).map { |edge| edge.start.position.transform(combined).distance(edge.end.position.transform(combined)).to_mm }.select { |n| n>0.01 }
          context['thickness_mm'] = lengths.min
        end
        # A material on a parent assembly is not the product of every child.
        context.delete('material_id') unless attrs.key?('material_id')
        context.delete('report_material_id')
        if attrs['fence_run_spec_json'].is_a?(String)
          spec = JSON.parse(attrs['fence_run_spec_json'])
          points = spec.fetch('points').map { |p| Geom::Point3d.new(*p.map { |n| Float(n)/25.4 }).transform(combined) }
          context['length_mm'] = points.each_cons(2).sum { |a,b| Math.hypot(b.x.to_mm-a.x.to_mm,b.y.to_mm-a.y.to_mm) }
          context['height_mm'] = spec['height']
          context['width_mm'] = spec['width']
          context['finish'] = spec['finish']
          context['dimension_basis'] = 'Recorded fence panel height/width; run length measured from transformed path'
          context['entity_role'] = 'fence_run'
        end
        if attrs['kind'] == 'wall'
          begin
            local_points = JSON.parse(attrs.fetch('centreline_mm'))
            points = local_points.map { |p| Geom::Point3d.new(*p.map { |n| Float(n) / 25.4 }).transform(combined).to_a.map { |n| n * 25.4 } }
            overrides = JSON.parse(attrs.fetch('segment_parameters_json', '{}'))
            axes = [combined.xaxis,combined.yaxis,combined.zaxis]
            rigid = axes.all? { |a| (a.length.to_f-1).abs<0.000001 } && axes.combination(2).all? { |a,b| a.dot(b).abs<0.000001 }
            context['_report_wall_normals'] = local_points.each_cons(2).map do |a,b|
              tangent = Geom::Vector3d.new(b.zip(a).map { |x,y| x-y })
              normal = Geom::Vector3d.new(0,0,1).cross(tangent).transform(combined).normalize
              normal.reverse! unless attrs['external_side']=='Left'
              normal.to_a
            end if rigid
            if rigid && defined?(SegmentWalls)
              context['_report_skin_planes'] = [:outer,:inner,:frame_outer].to_h do |side|
                skin_path=SegmentWalls.path_local(entity,side).map { |p| p.transform(combined).to_a.map { |n| n*25.4 } }
                [side.to_s,skin_path.each_cons(2).with_index.map { |(a,b),index| n=context['_report_wall_normals'][index]; { 'normal'=>n,'distance'=>a.zip(n).sum { |x,y| x*y } } }]
              end
            end
            points.each_cons(2).with_index do |pair,index|
              spec = context.merge(overrides.fetch(index.to_s, {}))
              next if spec['frame_type'].to_s.empty? || spec['frame_type']=='none' || spec['construction_type']=='masonry'
              result['wall_runs'] << { 'context'=>spec.slice(*CONTEXT_KEYS).merge('source_path'=>source.join('/')+"/segment-#{index}"),
                'endpoints_mm'=>pair, 'height_mm'=>rigid ? spec['wall_height_mm'] : nil, 'frame_depth_mm'=>rigid ? spec['stud_depth_mm'] : nil,
                'recorded_wall_height_mm'=>spec['wall_height_mm'], 'recorded_frame_depth_mm'=>spec['stud_depth_mm'],
                'dimension_status'=>rigid ? 'model_record' : 'transformed_review_required',
                'frame_type'=>spec['frame_type'], 'top_profile'=>spec['top_profile'],
                'top_profile_points_mm'=>spec['top_profile_points_mm'], 'top_profile_pitch_degrees'=>spec['top_profile_pitch_degrees'] }
            end
          rescue JSON::ParserError, KeyError, ArgumentError, TypeError
            result['warnings'] << "#{entity.name}: wall-run geometry or height needs review."
          end
        end
        field = { 'SB_WALL_SARKING'=>'sarking_or_membrane_material_id',
                  'SB_WALL_INSULATION'=>'insulation_material_id',
                  'SB_WALL_INTERNAL_LINING'=>'internal_lining_material_id',
                  'SB_WALL_EXTERNAL_FINISH'=>'external_finish_material_id',
                  'SB_ROOF_BLANKET_INSULATION'=>'roof_insulation_material_id' }[context['tag']]
        context['report_material_id'] = context[field] if field
        context['opening_source_path'] = source.join('/') if %w[door window].include?(attrs['kind'])
        if %w[library_component door window].include?(attrs['kind'])
          centre=entity.bounds.center.transform(transform)
          samples=[centre.to_a.map { |n| n*25.4 }]
          if %w[door window].include?(attrs['kind']) && defined?(SegmentWalls)
            begin
            wall=Generators.host_wall_for(entity.model,entity,repair:false)
            if wall
              index=Integer(context['segment_index'] || attrs['host_segment_index'])
              outer=SegmentWalls.path(wall,:outer)
              raise ArgumentError,'Unknown host segment' if index<0 || index+1>=outer.length
              parameters=SegmentWalls.parameters(wall,index)
              local=Generators.wall_points_local(wall)
              normal=Geom::Vector3d.new(0,0,1).cross(local[index+1]-local[index]).transform(wall.transformation).normalize
              normal.reverse! unless wall.get_attribute(D,'external_side')=='Left'
              direction=(outer[index+1]-outer[index]).normalize
              opening_width=Float(context.fetch('width_mm')); opening_offset=Float(context.fetch('offset_mm'))
              raise ArgumentError,'Invalid opening dimensions' unless opening_width.finite? && opening_width>0 && opening_offset.finite?
              midpoint=outer[index].offset(direction,(opening_offset+opening_width/2).mm)
              samples=[midpoint.offset(normal,5.mm),midpoint.offset(normal,-(parameters.fetch('overall_thickness_mm').to_f+5).mm)].map { |p| p.to_a.map { |n| n*25.4 } }
            end
            rescue StandardError
              result['warnings'] << "#{context['opening_mark'] || context['name']}: room connection to host wall is unavailable."
            end
          end
          matches=result['_zones'].select do |zone|
            points=zone['points']
            same_level=context['level_id'].to_s.empty? ? (centre.z.to_mm-points.first[2]).between?(-100,2200) : context['level_id']==zone['level_id']
            same_unit=context['unit_id'].to_s.empty? || context['unit_id']=='all' || context['unit_id']==zone['unit_id']
            same_level && same_unit && samples.any? { |sample| Geom.point_in_polygon_2D(Geom::Point3d.new(sample[0],sample[1],0),points.map { |p| Geom::Point3d.new(p[0],p[1],0) },true) }
          end
          if matches.length==1 || (attrs['kind']!='library_component' && !matches.empty? && matches.map { |z| z['level_id'] }.uniq.length==1 && matches.map { |z| z['unit_id'] }.uniq.length==1)
            context['room_name']=matches.map { |z| z['name'] }.uniq.join(' / ')
            context['level_id']=matches.first['level_id']
            context['unit_id']=matches.first['unit_id'] if context['unit_id'].to_s.empty?
          end
        end
        if attrs['kind'] == 'library_component'
          definition = entity.definition if entity.is_a?(Sketchup::ComponentInstance)
          fixture = {}
          begin
            fixture = JSON.parse(definition.get_attribute(D, 'fixture_spec_json', '{}')) if definition
          rescue JSON::ParserError
            result['warnings'] << "#{context['name']}: component specification needs review."
          end
          fixture = {} unless fixture.is_a?(Hash)
          asset = definition&.path.to_s.tr('\\','/')
          root = defined?(ComponentBrowser::ROOT) ? ComponentBrowser::ROOT.tr('\\','/').sub(%r{/+$}, '')+'/' : ''
          relative = !root.empty? && asset.downcase.start_with?(root.downcase) ? asset[root.length..] : nil
          identity = relative ? 'sbg.component:'+relative : definition ? 'sbg.component.definition:'+definition.guid : "sbg.component.instance:#{entity.model.guid}/#{entity.persistent_id}"
          name = fixture['name'] || (relative && File.basename(relative,'.skp')) || context['name']
          category = fixture['category'] || (relative && relative.include?('/') && relative.split('/').first) || 'Fixtures & library components'
          context = context.merge(fixture.slice('width_mm','height_mm','depth_mm'))
          context['component_definition'] = name
          context['component_definition_guid'] = definition&.guid
          context['component_record'] = fixture.slice('cost','currency','uom').merge('id'=>identity,'name'=>name,'category'=>category,
            'component_source'=>relative, 'sbg_targets'=>['component.placed'], 'dimension_basis'=>'Stored component specification')
          axes = [combined.xaxis,combined.yaxis,combined.zaxis]
          orthogonal = axes.combination(2).all? { |a,b| a.length.to_f>0 && b.length.to_f>0 && a.dot(b).abs/(a.length.to_f*b.length.to_f)<0.000001 }
          if fixture['width_mm'].is_a?(Numeric) && fixture['width_mm'].positive? && orthogonal
            context['component_width_mm'] = fixture['width_mm']*combined.xaxis.length.to_f
            context['width_mm']=context['component_width_mm']
            context['height_mm']=fixture['height_mm']*combined.zaxis.length.to_f if fixture['height_mm'].is_a?(Numeric)
            context['depth_mm']=fixture['depth_mm']*combined.yaxis.length.to_f if fixture['depth_mm'].is_a?(Numeric)
            context['component_width_basis'] = 'Stored component width times instance X scale; not an independently measured cabinet carcass run'
          elsif relative && definition && orthogonal
            bounds=definition.bounds
            context['width_mm']=bounds.width.to_mm*combined.xaxis.length.to_f
            context['height_mm']=bounds.depth.to_mm*combined.zaxis.length.to_f
            context['depth_mm']=bounds.height.to_mm*combined.yaxis.length.to_f
            context['component_width_mm']=context['width_mm']
            context['component_width_basis']='Measured library component overall X extent; includes any modelled overhang, not an independently measured carcass run'
          end
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS), 'triangles'=>[] }
          next # Count the placed product once, not its decorative subparts.
        end
        if %w[external_architrave internal_door_architraves internal_window_architraves].include?(attrs['role'])
          width=context['_opening_width_mm']; height=context['_opening_height_mm']
          side=attrs['role']=='external_architrave' ? 'external' : 'internal'
          trim=attrs['width_mm'] || context["#{side}_architrave_width_mm"]
          thickness=attrs['thickness_mm'] || context["#{side}_architrave_thickness_mm"]
          axes=[combined.xaxis,combined.yaxis,combined.zaxis]
          rigid=axes.all? { |a| (a.length.to_f-1).abs<0.000001 } && axes.combination(2).all? { |a,b| a.dot(b).abs<0.000001 }
          drawn=children.any? { |child| child.is_a?(Sketchup::Face) || (child.is_a?(Sketchup::Group) && !child.entities.grep(Sketchup::Face).empty?) }
          if rigid && drawn && [width,height,trim].all? { |v| v.is_a?(Numeric) && v.finite? && v>0 }
            door=context['opening_type']=='door'
            members=[['Left jamb',height+(door ? trim : 2*trim)],['Right jamb',height+(door ? trim : 2*trim)],['Head',width+2*trim]]
            members << ['Bottom',width+2*trim] unless door
            face=children.grep(Sketchup::Face).first
            material=face&.material
            context['product_name']=attrs['product_name'] || material&.display_name || context["#{side}_architrave_material"] || context['name']
            context['product_id']=attrs['product_id'] || material&.get_attribute(D,'library_material_id')
            result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS),'triangles'=>[],
              'trim_members'=>members.map { |name,length| { 'name'=>name,'length_mm'=>length,'width_mm'=>trim,'thickness_mm'=>thickness } } }
            next
          end
        end
        if %w[door_hardware hardware_component].include?(attrs['role'])
          context['product_name']=attrs['hardware_product_name']||attrs['hardware_set']||context['name']
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS), 'triangles'=>[] }
          # Accessory products have their own owners; visit those before their
          # display instances, then let the report deduplicate paired sides.
          next if attrs['role']=='hardware_component' || !children.any? { |child| child.respond_to?(:get_attribute) && child.get_attribute(D,'role')=='hardware_component' }
        end
        if owned_here
          faces = children.grep(Sketchup::Face)
          triangles = faces.flat_map do |face|
            material = face.material || face.back_material || entity.material
            mesh = face.mesh(0)
            mesh.polygons.flat_map do |indices|
              points = indices.map { |index| mesh.point_at(index.abs).transform(combined).to_a.map { |n| n * 25.4 } }
              (1...points.length-1).map do |i|
                { 'points'=>[points[0], points[i], points[i+1]],
                  'material_id'=>material&.get_attribute(D, 'library_material_id') || attrs['material_id'] || context['report_material_id'],
                  'material_name'=>material&.display_name }
              end
            end
          end
          edges = children.grep(Sketchup::Edge)
          closed = !faces.empty? && !edges.empty? && entity.manifold? && edges.all? { |e| e.faces.length == 2 }
          rim=closed && context['name'].to_s.match?(/\ALVL perimeter part /) ? rim_dimensions(faces,combined) : nil
          if rim
            context.merge!(rim)
            context['entity_role']='measured_rim'
          end
          # Wall skins have mitred edges and sometimes inconsistent face winding.
          # Measure the actual main face planes, excluding reveals and edge faces.
          wall_skin = context['tag'].to_s.match?(/\ASB_WALL_(EXTERNAL_FINISH|INTERNAL_LINING|SARKING|INSULATION)\z/)
          surface_area = nil
          membrane = context['tag'].to_s.match?(/SB_WALL_(SARKING|INSULATION)/) && !closed
          segment = attrs['wall_segment_index']
          normal_axis = segment && context['_report_wall_normals']&.[](segment.to_i)
          side=context['tag']=='SB_WALL_INTERNAL_LINING' && !context['_report_lining_a'] ? 'inner' : 'outer'
          side='frame_outer' if context['tag']=='SB_WALL_SARKING'
          expected=context.dig('_report_skin_planes',side)
          expected=[expected[segment.to_i]] if expected && segment
          if wall_skin && !faces.empty? && (membrane || expected)
            planes = Hash.new(0.0)
            triangles.each do |triangle|
              a,b,c = triangle['points'].map { |p| Geom::Point3d.new(*p) }
              normal = (b-a).cross(c-a)
              area = normal.length.to_f/2.0
              next if area<=0
              normal.normalize!
              unless membrane
                matched=expected.any? do |plane|
                  n=plane['normal']
                  normal.to_a.zip(n).sum { |x,y| x*y }.abs>0.999999 && (a.to_a.zip(n).sum { |x,y| x*y }-plane['distance']).abs<0.1
                end
                next unless matched
              end
              normal.reverse! if normal.to_a.find { |n| n.abs>0.000001 }.to_f<0
              distance = a.to_a.zip(normal.to_a).sum { |x,y| x*y }
              key = normal.to_a.map { |n| (n*1_000_000).round } + [(distance*1000).round]
              planes[key] += area/1_000_000.0
            end
            surface_area = planes.values.sum unless planes.empty?
            if surface_area.nil? && normal_axis && segment
              # Shaped infills retain their segment identity but can sit at a
              # different layer offset. Select that segment's actual outside
              # face, never a largest face across an entire multi-segment wall.
              caps=Hash.new(0.0)
              triangles.each do |triangle|
                a,b,c=triangle['points'].map { |p| Geom::Point3d.new(*p) }
                n=(b-a).cross(c-a); size=n.length.to_f
                next if size<=0
                n.normalize!
                next if n.to_a.zip(normal_axis).sum { |x,y| x*y }.abs<0.999999
                distance=a.to_a.zip(normal_axis).sum { |x,y| x*y }
                caps[(distance*1000).round]+=size/2_000_000.0
              end
              unless caps.empty?
                key=side=='inner' ? caps.keys.min : caps.keys.max
                surface_area=caps[key]
              end
            end
            if normal_axis
              all_points=triangles.flat_map { |t| t['points'] }
              depths=all_points.map { |p| p.zip(normal_axis).sum { |x,y| x*y } }
              tangent=[-normal_axis[1],normal_axis[0],0]
              widths=all_points.map { |p| p.zip(tangent).sum { |x,y| x*y } }
              heights=all_points.map { |p| p[2] }
              product_depth=case context['tag']
              when 'SB_WALL_EXTERNAL_FINISH' then context['external_finish_mm']
              when 'SB_WALL_INTERNAL_LINING' then context['_report_lining_a'] ? context['external_finish_mm'] : context['internal_lining_mm']
              when 'SB_WALL_SARKING' then context['membrane_depth_mm']
              end
              context['thickness_mm']=product_depth.is_a?(Numeric) && product_depth>0 ? product_depth : nil
              context['width_mm']=widths.max-widths.min
              context['height_mm']=heights.max-heights.min
            else
              context.delete('thickness_mm') if membrane
            end
          end
          axes = [combined.xaxis, combined.yaxis, combined.zaxis]
          result['parts'] << { 'context'=>context.slice(*CONTEXT_KEYS), 'triangles'=>triangles,
                              'recorded_layers'=>recorded_layers,
                              'closed'=>closed, 'recorded'=>attrs.slice('length_mm'),
                              'surface_area_m2'=>surface_area,
                              'surface_area_side'=>surface_area && side,
                              'rim_dimensions'=>rim,
                              'unit_scale'=>axes.all? { |a| (a.length.to_f-1).abs < 0.000001 } && axes.combination(2).all? { |a,b| a.dot(b).abs < 0.000001 } }
        end
        walk(children, combined, context, source, owned_here, result)
      end
    end

    def attach(dialog, model)
      dialog.add_action_callback('requestMaterialSummary') do |_context|
        # Let the status paint before reading a large assembly tree.
        UI.start_timer(0.05, false) do
          begin
            next unless dialog.visible?
            data = JSON.generate(snapshot(model)).gsub('<', '\\u003c')
            dialog.execute_script("window.MaterialSummaryUI.receive(#{data})")
          rescue StandardError => error
            dialog.execute_script("window.MaterialSummaryUI.fail(#{error.message.to_json})") if dialog.visible?
          end
        end
      end
    end
  end
end
