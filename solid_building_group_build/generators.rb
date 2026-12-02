require_relative 'wall_assembly'
require_relative 'wall_representation'
require_relative 'wall_skirting'
require_relative 'cladding_colour'
# frozen_string_literal: true
require_relative 'opening_trims'
require_relative 'opening_colours'
require_relative 'door_hardware'
require_relative 'measurement_units'

require_relative 'window_sashes'
require_relative 'garage_hardware'
require_relative 'door_lights'
require_relative 'interaction_upgrade'
require_relative 'multiple_openings'
require_relative 'segment_walls'
require_relative 'structural_tool'
require_relative 'patio_canopy'
require_relative 'tag_standard'

module SolidBuildingGroupBuild
  module Generators
    extend self

    DICTIONARY = 'solid_building_group_build'.freeze

    def connected_path(edges)
      raise ArgumentError, 'Select one or more connected edges.' if edges.empty?
      remaining = edges.dup
      first = remaining.shift
      points = [first.start.position, first.end.position]
      until remaining.empty?
        last = points.last
        index = remaining.index { |edge| edge.start.position.distance(last) < 0.1 || edge.end.position.distance(last) < 0.1 }
        raise ArgumentError, 'Selected edges must form one continuous, non-branching path.' unless index
        edge = remaining.delete_at(index)
        points << (edge.start.position.distance(last) < 0.1 ? edge.end.position : edge.start.position)
      end
      points
    end

    # Returns mitered offset points for a continuous path. This is the source
    # of truth for both sides of every Solid Building Group wall; it avoids independent,
    # overlapping segment ends.
    def offset_path(points, offset)
      closed = points.length > 3 && points.first.distance(points.last) < 0.1
      path = closed ? points[0...-1] : points
      offset_points = path.each_with_index.map do |point, index|
        if !closed && index.zero?
          direction = path[1] - point
          normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
          point.offset(normal, offset)
        elsif !closed && index == path.length - 1
          direction = point - path[index - 1]
          normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
          point.offset(normal, offset)
        else
          previous = point - path[(index - 1) % path.length]
          following = path[(index + 1) % path.length] - point
          n1 = Geom::Vector3d.new(-previous.y, previous.x, 0).normalize
          n2 = Geom::Vector3d.new(-following.y, following.x, 0).normalize
          bisector = (n1 + n2)
          raise ArgumentError, 'Path reverses through itself; split it at this junction.' if bisector.length < 0.001
          bisector.normalize!
          scale = offset / bisector.dot(n1)
          point.offset(bisector, scale)
        end
      end
      closed ? offset_points + [offset_points.first] : offset_points
    end

    def selected_face(model)
      face = model.selection.find { |entity| entity.is_a?(Sketchup::Face) }
      raise ArgumentError, 'Select one horizontal face first.' unless face
      face
    end

    def create_wall(model, profile_name, height_mm, exterior_side, points: nil, parameters: nil)
      profile = Catalogue.walls.fetch(profile_name)
      # The drawing tool already owns an ordered path. Reconstructing it
      # from SketchUp edges can reverse the first edge and reject a valid
      # open run, or reorder its external/internal direction.
      world_points = points ? points.map(&:clone) : connected_path(model.selection.grep(Sketchup::Edge))
      raise ArgumentError, 'Draw at least one wall segment.' if world_points.length < 2
      raise ArgumentError, 'A wall segment has zero length.' if world_points.each_cons(2).any?{|a,b|a.distance(b)<0.1.mm}
      transform=wall_transform_from_world_points(world_points)
      local_points=world_points.map{|point|point.transform(transform.inverse)}
      group = model.entities.add_group
      group.name = "SB Wall - #{profile_name}"
      group.layer = model.layers['Layer0']
      group.transformation=transform
      group.set_attribute(DICTIONARY, 'kind', 'wall')
      group.set_attribute(DICTIONARY, 'profile', profile_name)
      group.set_attribute(DICTIONARY, 'height_mm', height_mm)
      group.set_attribute(DICTIONARY, 'thickness_mm', profile[:thickness].to_mm)
      group.set_attribute(DICTIONARY, 'external_side', exterior_side)
      group.set_attribute(DICTIONARY, 'centreline_mm', local_points.map { |p| [p.x.to_mm, p.y.to_mm, p.z.to_mm] }.to_json)
      group.set_attribute(DICTIONARY, 'coordinate_space', 'building_local_v1')
      group.set_attribute(DICTIONARY, 'container_transform_json', transform.to_a.to_json)
      group.set_attribute(DICTIONARY, 'openings_json', '[]')
      group.set_attribute(DICTIONARY, 'assembly_layers', %w[external_finish cavity sarking framing insulation internal_lining].to_json)
      initial = default_wall_parameters(profile_name, height_mm, exterior_side)
      initial.merge!(parameters.reject{|key,_|%w[stable_sbg_id revision opening_schedule].include?(key)}) if parameters
      group.set_attribute(DICTIONARY, 'wall_parameters_json', initial.to_json)
      rebuild_wall(model, group)
      group
    end

    # This record is the SBG parent object. Geometry is regenerated from it,
    # allowing AI or a future dialog to change a wall without hand-editing
    # faces. Values are mm unless otherwise named.
    def default_wall_parameters(profile_name, height_mm, exterior_side)
      if Catalogue.walls.fetch(profile_name)[:masonry_leaves_mm]
        profile=Catalogue.walls.fetch(profile_name)
        return default_wall_parameters('Brick veneer - NSW',height_mm,exterior_side).merge(
          'profile_name'=>profile_name, 'assembly_id'=>"sbg.wall.masonry.#{profile[:thickness].to_mm.round}",
          'construction_type'=>'masonry', 'overall_thickness_mm'=>profile[:thickness].to_mm,
          'external_finish_mm'=>30, 'external_cavity_mm'=>0, 'masonry_cavity_mm'=>profile[:cavity_mm],
          'frame_type'=>'none', 'stud_depth_mm'=>0, 'internal_lining_mm'=>0,
          'sarking_enabled'=>false, 'insulation_enabled'=>false,
          'header_strategy'=>'masonry_lintel_engineering_review')
      end
      system = Catalogue.wall_system(profile_name)
      opening_rules = Catalogue.opening_rules
      # A controlled SBG masonry texture is the default visual for a brick
      # veneer wall.  It remains an editable catalogue ID, not a supplier
      # runtime object or a hard-coded third-party material.
      default_finish_id = system[:assembly_id].include?('brick_veneer') ? '9489e5e7-40ed-4c17-8b88-b4c803a9e7cd' : 'sbg.material.external.finish.default'
      default_finish_name = system[:assembly_id].include?('brick_veneer') ? 'Austral Bowral 50 Gertrudis Brown' : ''
      if profile_name=='Bagged brick veneer - NSW'
        default_finish_id=BaggedBrick::DEFAULT_ID
        default_finish_name='Common brick + bagging'
      end
      {
        'schema' => 'sbg.parent.wall/1.0.0', 'stable_sbg_id' => "wall-#{Time.now.to_f}",
        'revision' => 1, 'profile_name' => profile_name, 'assembly_id' => system[:assembly_id],
        'classification' => system[:classification], 'external_side' => exterior_side,
        'ceiling_junction'=>'Square set', 'cornice_sides'=>system[:classification]=='internal' ? 'Both' : 'Inside',
        'wall_height_mm' => height_mm.to_f, 'top_profile' => 'standard', 'top_profile_pitch_degrees' => 5.0, 'top_profile_points_mm' => [],
        'construction_type' => (system[:assembly_id].include?('brick_veneer') ? 'brick_veneer' : (system[:assembly_id].include?('cladding') ? 'cladding' : 'internal_timber')), 'overall_thickness_mm' => system[:overall_thickness_mm],
        'external_finish_mm' => system[:external_finish_mm], 'external_cavity_mm' => system[:cavity_mm],
        'frame_type' => system[:classification] == 'internal' ? 'timber' : 'timber',
        'stud_material_id' => 'sbg.material.timber.framing.default', 'stud_depth_mm' => system[:frame_depth_mm],
        'stud_width_mm' => system[:stud_width_mm], 'stud_spacing_mm' => system[:stud_spacing_mm],
        'top_plate_count' => system[:top_plates], 'bottom_plate_count' => system[:bottom_plates],
        'nogs_enabled' => system[:nogs_enabled], 'nog_spacing_mm' => system[:nog_spacing_mm],
        'sarking_enabled' => system[:sarking], 'insulation_enabled' => true,
        'internal_lining_mm' => system[:lining_mm],
        'external_finish_material_id' => default_finish_id,
        'external_finish_material_name' => default_finish_name,
        'sarking_or_membrane_material_id' => 'sbg.material.sarking.default',
        'insulation_material_id' => 'sbg.material.insulation.default',
        'internal_lining_material_id' => 'sbg.material.plasterboard.standard',
        'brick_sill_rule' => system[:brick_sill], 'brick_sill_projection_mm' => system[:sill_projection_mm],
        'external_architrave_rule_mm' => system[:external_architrave_mm],
        'header_strategy' => 'timber_header_engineering_review',
        # These are modelling defaults, not a structural design.  They make
        # the opening framing explicit and leave the member selection visible
        # for the project engineer to confirm.
        'opening_rule_set' => opening_rules[:rule_set],
        'jamb_layout' => opening_rules[:jamb_layout],
        'include_cripple_studs_below_sill' => opening_rules[:include_cripple_studs_below_sill],
        'include_cripple_studs_above_header' => opening_rules[:include_cripple_studs_above_header],
        'header_depth_mm' => opening_rules[:header_depth_mm], 'header_thickness_mm' => opening_rules[:header_thickness_mm],
        'opening_bearing_mm' => opening_rules[:header_bearing_mm], 'masonry_lintel_height_mm' => opening_rules[:masonry_lintel_height_mm],
        'masonry_lintel_leg_mm' => opening_rules[:masonry_lintel_leg_mm],
        'masonry_lintel_recess_mm' => opening_rules[:masonry_lintel_recess_mm],
        'brick_sill_thickness_mm' => opening_rules[:brick_sill_thickness_mm],
        'brick_sill_depth_mm' => opening_rules[:brick_sill_depth_mm],
        # External face extensions are independent of the structural wall.
        # They cover slab step-downs or exposed bearer/joist zones without
        # moving the frame or internal lining.
        'external_finish_down_mm' => 0, 'external_finish_up_mm' => 0,
        'footing_enabled' => false, 'pier_schedule' => [], 'engineering_review_required' => true,
        'tag_set' => %w[SB_WALL_EXTERNAL_FINISH SB_WALL_CAVITY SB_WALL_SARKING SB_WALL_FRAMING SB_WALL_INSULATION SB_WALL_INTERNAL_LINING],
        'opening_schedule' => []
      }
    end

    def wall_parameters(group, profile_name = nil)
      raw = group.get_attribute(DICTIONARY, 'wall_parameters_json', '')
      parameters = raw.empty? ? {} : JSON.parse(raw)
      defaults = default_wall_parameters(profile_name || group.get_attribute(DICTIONARY, 'profile'), group.get_attribute(DICTIONARY, 'height_mm'), group.get_attribute(DICTIONARY, 'external_side'))
      # Schema migration is additive: an existing project keeps its nominated
      # values, while new global construction rules arrive automatically.
      normalize_wall_thickness(defaults.merge(parameters))
    rescue JSON::ParserError
      default_wall_parameters(profile_name || group.get_attribute(DICTIONARY, 'profile'), group.get_attribute(DICTIONARY, 'height_mm'), group.get_attribute(DICTIONARY, 'external_side'))
    end

    def normalize_wall_thickness(parameters)
      p = defined?(BaggedBrick) ? BaggedBrick.normalize(parameters) : parameters.dup
      if p['layer_stack']
        p['overall_thickness_mm']=WallAssembly.stack(p)['thickness_mm']
      elsif p['classification']=='internal' && p['construction_type']!='masonry'
        p['overall_thickness_mm']=%w[external_finish_mm external_cavity_mm stud_depth_mm internal_lining_mm].sum{|key|p[key].to_f}
      end
      p
    end

    def store_wall_parameters(group, parameters)
      parameters=normalize_wall_thickness(parameters)
      group.set_attribute(DICTIONARY,'thickness_mm',parameters['overall_thickness_mm'])
      parameters['revision'] = parameters.fetch('revision', 0).to_i + 1
      parameters['opening_schedule'] = wall_openings(group)
      group.set_attribute(DICTIONARY, 'wall_parameters_json', parameters.to_json)
    end

    def wall_points_local(group)
      JSON.parse(group.get_attribute(DICTIONARY, 'centreline_mm')).map do |x, y, z|
        Geom::Point3d.new(x.mm, y.mm, z.mm)
      end
    end

    def wall_points(group)
      wall_points_local(group).map{|point|point.transform(group.transformation)}
    end

    def wall_transform_from_world_points(points)
      origin=points.first
      xaxis=points[1]-points.first
      xaxis=Geom::Vector3d.new(xaxis.x,xaxis.y,0)
      raise ArgumentError,'A wall segment has zero plan length.' if xaxis.length<0.1.mm
      xaxis.normalize!
      zaxis=Z_AXIS.clone
      yaxis=zaxis.cross(xaxis);yaxis.normalize!
      Geom::Transformation.axes(origin,xaxis,yaxis,zaxis)
    end

    def wall_container_axes_valid?(group)
      raw=group.get_attribute(DICTIONARY,'container_transform_json','')
      return false if raw.empty?
      expected=JSON.parse(raw)
      actual=group.transformation.to_a
      actual.zip(expected).all?{|a,b|(a-b).abs<1.0e-7}
    rescue StandardError
      false
    end

    def assembly_body(group)
      group
    end

    def link_opening_to_wall(object,wall)
      object.set_attribute(DICTIONARY,'host_wall_id',wall.entityID) unless object.get_attribute(DICTIONARY,'host_wall_id')==wall.entityID
      object.set_attribute(DICTIONARY,'host_wall_pid',wall.persistent_id) unless object.get_attribute(DICTIONARY,'host_wall_pid')==wall.persistent_id
      object
    end

    def host_wall_for(model,object, repair: true)
      pid=object.get_attribute(DICTIONARY,'host_wall_pid')
      wall=model.entities.grep(Sketchup::Group).find{|g|g.get_attribute(DICTIONARY,'kind')=='wall' && pid && g.persistent_id==pid.to_i}
      legacy=object.get_attribute(DICTIONARY,'host_wall_id')
      wall ||= model.entities.grep(Sketchup::Group).find{|g|g.get_attribute(DICTIONARY,'kind')=='wall' && g.entityID==legacy.to_i}
      unless wall
        kind=object.get_attribute(DICTIONARY,'kind')
        raw=object.get_attribute(DICTIONARY,"#{kind}_spec_json",'{}')
        opening_id=JSON.parse(raw)['id'] rescue nil
        wall=model.entities.grep(Sketchup::Group).find{|g|g.get_attribute(DICTIONARY,'kind')=='wall' && opening_id && wall_openings(g).any?{|opening|opening['id']==opening_id}}
      end
      link_opening_to_wall(object,wall) if wall && repair
      wall
    end

    def localise_opening_container(group,wall,segment_index)
      offset=defined?(SegmentWalls) ? SegmentWalls.parameters(wall,segment_index).fetch('floor_base_offset_mm',0).to_f : 0.0
      group.transformation=wall.transformation*Geom::Transformation.translation([0,0,offset.mm])
      # Openings belong to the same storey package as their host wall. Keeping
      # the outer container Untagged lets Ground doors leak into Level 1 Trace.
      group.layer=wall.layer if wall.respond_to?(:layer) && wall.layer
      level_id=wall.get_attribute(DICTIONARY,'external_envelope_level_id').to_s
      group.set_attribute(DICTIONARY,'level_id',level_id) unless level_id.empty?
      group.set_attribute(DICTIONARY,'coordinate_space','building_local_v1')
      group.set_attribute(DICTIONARY,'local_opening_axes',true)
      group.set_attribute(DICTIONARY,'host_segment_index',segment_index)
      group
    end

    def wall_openings(group)
      JSON.parse(group.get_attribute(DICTIONARY, 'openings_json', '[]'))
    rescue JSON::ParserError
      []
    end

    def point_between(a, b, ratio)
      a + vector_scale(b - a, ratio)
    end

    def vector_scale(vector, scalar)
      factor = scalar.to_f
      Geom::Vector3d.new(vector.x * factor, vector.y * factor, vector.z * factor)
    end

    def face_with_material(entities, vertices, material)
      face = entities.add_face(vertices)
      if face
        # A continuous wall can legitimately reverse face winding at a miter.
        # Paint both directions so the nominated external material never falls
        # back to SketchUp's grey reverse-face display.
        face.material = material
        face.back_material = material
      end
      face
    end

    def add_opening_skin(entities, start_point, end_point, opening, height, material)
      length = start_point.distance(end_point)
      width = opening['width_mm'].to_f.mm
      sill = opening['sill_mm'].to_f.mm
      opening_top = sill + opening['height_mm'].to_f.mm
      offset = opening['offset_mm'].to_f.mm
      p0 = point_between(start_point, end_point, offset / length)
      p1 = point_between(start_point, end_point, (offset + width) / length)
      face_with_material(entities, [start_point, end_point, end_point.offset(Z_AXIS, sill), start_point.offset(Z_AXIS, sill)], material) if sill > 0
      face_with_material(entities, [start_point.offset(Z_AXIS, opening_top), end_point.offset(Z_AXIS, opening_top), end_point.offset(Z_AXIS, height), start_point.offset(Z_AXIS, height)], material) if opening_top < height
      face_with_material(entities, [start_point.offset(Z_AXIS, sill), p0.offset(Z_AXIS, sill), p0.offset(Z_AXIS, opening_top), start_point.offset(Z_AXIS, opening_top)], material)
      face_with_material(entities, [p1.offset(Z_AXIS, sill), end_point.offset(Z_AXIS, sill), end_point.offset(Z_AXIS, opening_top), p1.offset(Z_AXIS, opening_top)], material)
    end

    # Rebuilds a wall from its stored centreline and opening records. Geometry
    # is deliberately regenerated rather than patched, so a wall remains one
    # editable source of truth after windows, doors or dimensions change.
    def rebuild_wall(model, group)
      return SkillionWallInfills.build(model, group) if group.get_attribute(DICTIONARY, 'roof_infill_json')
      raise ArgumentError, 'Select an SBG wall.' unless group.get_attribute(DICTIONARY, 'kind') == 'wall'
      unless SegmentWalls.records(group).empty?
        return SegmentWalls.rebuild(model,group)
      end

      profile_name = group.get_attribute(DICTIONARY, 'profile')
      profile = Catalogue.walls.fetch(profile_name)
      parameters = wall_parameters(group, profile_name)
      profile=WallAssembly.profile(parameters,profile)
      if profile[:masonry_leaves_mm]
        return rebuild_masonry_wall(model,group,profile,parameters)
      end
      %w[stud_spacing_mm nog_spacing_mm stud_width_mm stud_depth_mm wall_height_mm].each do |key|
        value = Float(parameters.fetch(key))
        raise ArgumentError, "#{key} must be a positive finite dimension." unless value.finite? && value > 0
      end
      points = wall_points_local(group)
      thickness = profile[:thickness]
      height = group.get_attribute(DICTIONARY, 'height_mm').to_f.mm
      sign = group.get_attribute(DICTIONARY, 'external_side') == 'Left' ? 1.0 : -1.0
      exterior = SegmentWalls.path_local(group,:outer)
      interior = SegmentWalls.path_local(group,:inner)
      openings = wall_openings(group)
      pocket_continuations = JSON.parse(group.get_attribute(DICTIONARY, 'cavity_pocket_continuations_json', '[]'))
      parameters['opening_schedule'] = openings
      store_wall_parameters(group, parameters)
      group.set_attribute(DICTIONARY, 'assembly_layers', %w[external_finish cavity sarking framing insulation internal_lining].to_json)
      group.entities.erase_entities(group.entities.to_a)
      # Rebuilding changes the wall's children, not the wall's storey. Keep
      # the parent on its existing level tag so trace scenes remain isolated.
      internal_wall=parameters['classification']=='internal'
      external_layer = wall_layer_group(model, group, internal_wall ? 'SB Wall Layer - Internal lining A' : 'SB Wall Layer - External Finish', internal_wall ? 'SB_WALL_INTERNAL_LINING' : 'SB_WALL_EXTERNAL_FINISH')
      lining_layer = wall_layer_group(model, group, 'SB Wall Layer - Internal Lining', 'SB_WALL_INTERNAL_LINING')
      build_solid_finish_layers(model, group, points, height, openings, parameters, external_layer, lining_layer)
      # A cavity slider may continue into a separately generated but collinear
      # wall run.  Keep that continuation out of both finished wall faces; it
      # is only a framing/insulation pocket behind the lining.
      build_wall_systems(model, group, points, exterior, interior, height, openings + pocket_continuations, parameters)
      WallRepresentation.apply(group,parameters)
      WallSkirting.build(model,group,parameters)
      group
    end

    def rebuild_masonry_wall(model,wall,profile,parameters)
      profile=WallAssembly.profile(parameters,profile)
      height=Float(parameters['wall_height_mm']).mm
      raise ArgumentError,'Wall height must be positive.' unless height.to_f.finite? && height>0
      raise ArgumentError,'Masonry walls currently support standard tops only.' unless parameters.fetch('top_profile','standard')=='standard'
      points=wall_points_local(wall); total=profile[:thickness]
      sign=wall.get_attribute(DICTIONARY,'external_side')=='Left' ? 1 : -1
      exterior=parameters.key?('_segment_index') ? SegmentWalls.path_local(wall,:outer) : offset_path(points,sign*total/2)
      openings=wall_openings(wall)
      openings.select{|o|!parameters.key?('_segment_index') || o['segment_index'].to_i==parameters['_segment_index']}.each{|o|validate_opening!(wall,o,exterior[o['segment_index']].distance(exterior[o['segment_index']+1]).to_mm)}
      wall.entities.erase_entities(wall.entities.to_a) unless parameters.key?('_segment_index')
      representation_start = wall.entities.to_a
      material=Catalogue.library_material(model,parameters['external_finish_material_id'],parameters['external_finish_material_name'],[156,98,76])
      depth=0.mm
      profile[:masonry_leaves_mm].each_with_index do |size,leaf|
        if leaf>0 && parameters['internal_masonry_material_id']
          material=Catalogue.library_material(model,parameters['internal_masonry_material_id'],parameters['internal_masonry_material_name'],[156,98,76])
        end
        outer=offset_path(points,sign*(total/2-depth))
        inner=offset_path(points,sign*(total/2-depth-size.mm))
        if parameters.key?('_segment_index')
          outer=SegmentWalls.path_local(wall,leaf==0 ? :outer : :frame_outer)
          inner=SegmentWalls.path_local(wall,leaf==0 && profile[:masonry_leaves_mm].length>1 ? :finish : :inner)
        end
        if parameters['layer_stack']
          outer=SegmentWalls.path_local(wall,["masonry_#{leaf}",:start])
          inner=SegmentWalls.path_local(wall,["masonry_#{leaf}",:end])
        end
        layer=wall_layer_group(model,wall,"SB Masonry leaf #{leaf+1}",leaf==0 ? 'SB_WALL_EXTERNAL_FINISH' : 'SB_WALL_INTERNAL_MASONRY')
        layer.set_attribute(DICTIONARY,'role','masonry_leaf')
        layer.set_attribute(DICTIONARY,'thickness_mm',size)
        points.each_cons(2).with_index do |_,i|
          next if parameters.key?('_segment_index') && parameters['_segment_index']!=i
          segment=layer.entities.add_group
          segment.name="SB Masonry segment #{i+1}"
          selected_openings=openings.select{|o|o['segment_index'].to_i==i}
          if selected_openings.length>1
            cuts=selected_openings.map do |o|
              if leaf==0 && o['kind']=='window' && o.fetch('include_sill',true)
                bottom=[o['sill_mm'].to_f-o.fetch('sill_thickness_mm',110).to_f,0].max
                o.merge('sill_mm'=>bottom,'height_mm'=>o['sill_mm'].to_f+o['height_mm'].to_f-bottom)
              else
                o
              end
            end
            add_multi_opening_solid(segment.entities,outer[i],outer[i+1],inner[i],inner[i+1],cuts,height,material,exterior[i],exterior[i+1])
            next
          end
          opening=selected_openings.first
          if opening
            cut=opening
            if leaf==0 && opening['kind']=='window' && opening.fetch('include_sill',true)
              bottom=[opening['sill_mm'].to_f-opening.fetch('sill_thickness_mm',110).to_f,0].max
              cut=opening.merge('sill_mm'=>bottom,'height_mm'=>opening['sill_mm'].to_f+opening['height_mm'].to_f-bottom)
            end
            add_masonry_opening_solid(segment.entities,outer[i],outer[i+1],inner[i],inner[i+1],cut,height,material,exterior[i],exterior[i+1])
          else
            add_layer_prism(segment.entities,outer[i],outer[i+1],inner[i],inner[i+1],0,height,material)
          end
        end
        soften_coplanar_edges(layer.entities)
        depth+=size.mm+profile[:cavity_mm].mm
      end
      wall.set_attribute(DICTIONARY,'assembly_layers',profile[:masonry_leaves_mm].length==2 ? %w[outer_masonry cavity inner_masonry].to_json : ['solid_masonry'].to_json)
      wall.set_attribute(DICTIONARY,'masonry_cavity_mm',profile[:cavity_mm])
      wall.set_attribute(DICTIONARY,'engineering_review_required',true)
      store_wall_parameters(wall,parameters) unless parameters.key?('_segment_index')
      WallRepresentation.apply(wall,parameters,groups:wall.entities.to_a-representation_start)
      WallSkirting.build(model,wall,parameters,segment_index:parameters['_segment_index'])
      wall
    end

    def add_masonry_opening_solid(entities,a,b,c,d,opening,height,material,anchor_a,anchor_b)
      direction=(anchor_b-anchor_a).normalize
      normal=Geom::Vector3d.new(-direction.y,direction.x,0)
      normal.reverse! if normal.dot(c-a)<0
      start=anchor_a.offset(direction,opening['offset_mm'].to_f.mm)
      finish=start.offset(direction,opening['width_mm'].to_f.mm)
      oa=start.offset(normal,(a-anchor_a).dot(normal));ob=finish.offset(normal,(a-anchor_a).dot(normal))
      ia=start.offset(normal,(c-anchor_a).dot(normal));ib=finish.offset(normal,(c-anchor_a).dot(normal))
      sill=opening['sill_mm'].to_f.mm;top=sill+opening['height_mm'].to_f.mm
      add_cut_finish_face(entities,a,b,oa,ob,0,height,sill,top,material)
      add_cut_finish_face(entities,c,d,ia,ib,0,height,sill,top,material)
      [[a,c,c.offset(Z_AXIS,height),a.offset(Z_AXIS,height)],
       [b,d,d.offset(Z_AXIS,height),b.offset(Z_AXIS,height)],
       [a.offset(Z_AXIS,height),b.offset(Z_AXIS,height),d.offset(Z_AXIS,height),c.offset(Z_AXIS,height)],
       [oa.offset(Z_AXIS,sill),ia.offset(Z_AXIS,sill),ia.offset(Z_AXIS,top),oa.offset(Z_AXIS,top)],
       [ob.offset(Z_AXIS,sill),ib.offset(Z_AXIS,sill),ib.offset(Z_AXIS,top),ob.offset(Z_AXIS,top)],
       [oa.offset(Z_AXIS,top),ob.offset(Z_AXIS,top),ib.offset(Z_AXIS,top),ia.offset(Z_AXIS,top)]].each{|v|face_with_material(entities,v,material)}
      if sill>0
        face_with_material(entities,[a,b,d,c],material)
        face_with_material(entities,[oa.offset(Z_AXIS,sill),ob.offset(Z_AXIS,sill),ib.offset(Z_AXIS,sill),ia.offset(Z_AXIS,sill)],material)
      else
        face_with_material(entities,[a,oa,ia,c],material)
        face_with_material(entities,[ob,b,d,ib],material)
      end
    end

    def wall_layer_group(model, wall, name, tag_name)
      group = wall.entities.add_group
      group.name = name
      group.layer = model.layers[tag_name] || model.layers.add(tag_name)
      group.set_attribute(DICTIONARY, 'kind', 'wall_layer')
      group.set_attribute(DICTIONARY, 'host_wall_id', wall.entityID)
      group
    end

    def set_wall_display(model, mode)
      modes = {
        finishes: {
          'SB_WALL_EXTERNAL_FINISH' => true, 'SB_WALL_INTERNAL_LINING' => true,
          'SB_WALL_CORE' => true, 'SB_WALL_FRAMING' => false,
          'SB_WALL_SARKING' => false, 'SB_WALL_INSULATION' => false,
          'SB_WALL_CAVITY' => false, 'SB_WINDOWS' => true
        },
        framing: {
          'SB_WALL_EXTERNAL_FINISH' => false, 'SB_WALL_INTERNAL_LINING' => false,
          'SB_WALL_CORE' => false, 'SB_WALL_FRAMING' => true,
          'SB_WALL_SARKING' => true, 'SB_WALL_INSULATION' => true,
          'SB_WALL_CAVITY' => false, 'SB_WINDOWS' => true
        }
      }
      raise ArgumentError, "Unknown SBG wall display: #{mode}" unless modes.key?(mode)
      modes.fetch(mode).each { |name, visible| model.layers[name].visible = visible if model.layers[name] }
      model.set_attribute(DICTIONARY, 'wall_display_mode', mode.to_s)
    end

    # Generates the construction information that makes an SBG wall useful in
    # a building model: a visible external finish and lining on the host shell,
    # then separately controllable sarking, insulation, plates and studs.
    # Structural member sizes are placeholders until an approved SBG schedule
    # is selected; every frame group is marked for engineering review.
    def build_wall_systems(model, wall, points, exterior, interior, height, openings, parameters)
      thickness = parameters.fetch('overall_thickness_mm',wall.get_attribute(DICTIONARY, 'thickness_mm')).to_f.mm
      frame_depth = parameters.fetch('stud_depth_mm', 90).to_f.mm
      lining_depth = parameters.fetch('internal_lining_mm', 10).to_f.mm
      finish_depth = parameters.fetch('external_finish_mm', 15).to_f.mm
      cavity_depth = parameters.fetch('external_cavity_mm', 0).to_f.mm
      frame_start_depth = parameters['layer_stack'] ? WallAssembly.depth(parameters,:frame_outer).mm : finish_depth + cavity_depth
      # Do not exceed the selected wall thickness if a profile is changed.
      frame_start_depth = [frame_start_depth, thickness - frame_depth - lining_depth].min
      record=LibraryAdapter.framing_record(parameters)
      frame_material = Catalogue.library_material(model, record ? record['id'] : parameters['framing_material_id'], 'SB Timber framing', [181, 142, 92])
      membrane_material = Catalogue.material(model, 'SB Wall sarking', [68, 86, 92])
      insulation_material = Catalogue.material(model, 'SB Wall insulation', [239, 212, 107])
      framing = wall_layer_group(model, wall, 'SB Wall Layer - Framing', 'SB_WALL_FRAMING')
      headers = wall_layer_group(model, wall, 'SB Wall Layer - Headers', 'SB_WALL_HEADERS')
      sarking = wall_layer_group(model, wall, 'SB Wall Layer - Sarking', 'SB_WALL_SARKING')
      insulation = wall_layer_group(model, wall, 'SB Wall Layer - Insulation', 'SB_WALL_INSULATION')
      cavity = wall_layer_group(model, wall, 'SB Wall Layer - Cavity', 'SB_WALL_CAVITY')
      cavity.set_attribute(DICTIONARY, 'depth_mm', cavity_depth.to_mm)
      cavity.set_attribute(DICTIONARY, 'role', 'drainage_cavity')
      framing.set_attribute(DICTIONARY, 'requires_engineering_review', parameters.fetch('engineering_review_required', true))
      framing.set_attribute(DICTIONARY, 'stud_spacing_mm', parameters.fetch('stud_spacing_mm', 600))
      framing.set_attribute(DICTIONARY, 'stud_size_mm', "#{parameters.fetch('stud_depth_mm', 90)}x#{parameters.fetch('stud_width_mm', 45)}")
      headers.set_attribute(DICTIONARY, 'role', 'window_headers_and_head_trimmers')
      headers.set_attribute(DICTIONARY, 'requires_engineering_review', parameters.fetch('engineering_review_required', true))
      sarking.set_attribute(DICTIONARY, 'enabled', parameters.fetch('sarking_enabled', true))
      insulation.set_attribute(DICTIONARY, 'enabled', parameters.fetch('insulation_enabled', true))

      # These two paths are the framing layer's actual outer and inner faces.
      # Like the wall skins, they are calculated once across the whole path,
      # meaning a turn has a shared mitre point for both adjoining wall runs.
      # A disconnected run simply has square start/end points from offset_path.
      sign = wall.get_attribute(DICTIONARY, 'external_side') == 'Left' ? 1.0 : -1.0
      closed_path = points.length > 3 && points.first.distance(points.last) < 0.1
      frame_outer_path = offset_path(points, sign * (thickness / 2.0 - frame_start_depth))
      frame_inner_path = offset_path(points, sign * (thickness / 2.0 - frame_start_depth - frame_depth))
      if parameters['layer_stack'] || parameters.key?('_segment_index') || wall.get_attribute(DICTIONARY,'junction_role_overrides_json','{}')!='{}'
        frame_outer_path=SegmentWalls.path_local(wall,:frame_outer)
        frame_inner_path=SegmentWalls.path_local(wall,:frame_inner)
      end

      (0...points.length - 1).each do |index|
        e0, e1 = exterior[index], exterior[index + 1]
        i0 = interior[index]
        next if parameters.key?('_segment_index') && parameters['_segment_index']!=index
        direction = (e1 - e0).normalize
        local_left = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
        depth_direction = vector_scale(local_left, -sign)
        segment_length = e0.distance(e1)
        # Use the same mitred path as the plates, skins and linings.  A
        # segment-local offset creates little square end blocks at corners.
        frame_start = frame_outer_path[index]
        frame_end = frame_outer_path[index + 1]
        depth_vector = vector_scale(depth_direction, frame_depth)
        segment_openings = openings.select { |item| item['segment_index'].to_i == index }.sort_by{|o|o['offset_mm'].to_f}
        # Stored openings are measured from the external mitre. Framing
        # starts at a different mitre: project the same opening into this
        # layer's coordinate system rather than reusing its numerical offset.
        segment_length = frame_start.distance(frame_end)
        segment_openings=segment_openings.map{|opening|opening.merge('offset_mm' => (opening['offset_mm'].to_f.mm + (e0 - frame_start).dot(direction)).to_mm)}
        # A face on the external side of the frame represents sarking. It is
        # kept separately so documentation scenes can reveal it independently.
        multi_opening_membrane(sarking.entities,frame_start,frame_end,segment_openings,height,membrane_material) if parameters.fetch('sarking_enabled',true) && parameters.fetch('membrane_depth_mm',0).to_f<=0
        insulation_start = frame_start.offset(depth_direction, frame_depth * 0.5)
        insulation_end = frame_end.offset(depth_direction, frame_depth * 0.5)
        segment_openings=segment_openings.map do |o|
          next o if o['kind']=='cavity_pocket_continuation'
          next o unless o['door_type']=='cavity'
          pocket=o['width_mm'].to_f-2*o.fetch('frame_width_mm',50).to_f
          left=o.fetch('opening_direction','left')=='left'
          start_mm=o['offset_mm'].to_f-(left ? pocket : 0)
          finish_mm=o['offset_mm'].to_f+o['width_mm'].to_f+(left ? 0 : pocket)
          # Split a pocket at a collinear wall join instead of projecting the
          # host wall framing beyond its own end. The adjoining wall receives
          # the balance through cavity_pocket_continuations_json.
          clipped_start=[[start_mm,0.0].max,segment_length.to_mm].min
          clipped_finish=[[finish_mm,0.0].max,segment_length.to_mm].min
          o.merge('offset_mm'=>clipped_start,'width_mm'=>clipped_finish-clipped_start)
        end
        multi_opening_membrane(insulation.entities,insulation_start,insulation_end,segment_openings,height,insulation_material) if parameters.fetch('insulation_enabled',true) && parameters.fetch('insulation_depth_mm',0).to_f<=0
        plate_depth = parameters.fetch('stud_width_mm', 45).to_f.mm
        bottom_plate_count = parameters.fetch('bottom_plate_count', 1).to_i
        top_plate_count = parameters.fetch('top_plate_count', 2).to_i
        wall_shape=parameters.fetch('top_profile','standard')
        sloping_top=%w[skillion_left skillion_right].include?(wall_shape)
        slope=Math.tan(parameters.fetch('top_profile_pitch_degrees',5).to_f.degrees)
        top_rise=lambda{|point|pos=(point-frame_start).dot(direction);sloping_top ? (wall_shape=='skillion_left' ? segment_length-pos : pos)*slope : 0.0}
        if (plane = parameters.dig('ceiling_fit', 'frame'))
          top_rise = ->(point) { ceiling_fit_height(plane, point) - height }
        end
        # Plates are layer prisms, not independent rectangular sticks.  This is
        # what makes both faces of a connected wall mitre together at a turn.
        bottom_plate_count.times do |plate|
          cuts=segment_openings.select{|o|o['sill_mm'].to_f<=0.1}.map{|o|[o['offset_mm'].to_f.mm,(o['offset_mm'].to_f+o['width_mm'].to_f).mm]}
          remaining_spans(segment_length,cuts).each do |left,right|
            a=frame_start.offset(direction,left);b=frame_start.offset(direction,right)
            ia=left<=0.001.mm ? frame_inner_path[index] : a+depth_vector
            ib=right>=segment_length-0.001.mm ? frame_inner_path[index+1] : b+depth_vector
            add_layer_prism(framing.entities,a,b,ia,ib,plate*plate_depth,(plate+1)*plate_depth,frame_material)
          end
        end
        top_plate_count.times do |plate|
          cap=framing.entities.add_group;cap.name="Wall #{index+1} top plate #{plate+1}";cap.layer=framing.layer
          cap.set_attribute(DICTIONARY,'role','wall_top_plate');cap.set_attribute(DICTIONARY,'wall_segment_index',index)
          add_variable_top_prism(cap.entities,[frame_outer_path[index],frame_outer_path[index+1],frame_inner_path[index+1],frame_inner_path[index]],
            lambda{|pt|height-(plate+1)*plate_depth+top_rise.call(pt)},lambda{|pt|height-plate*plate_depth+top_rise.call(pt)},frame_material)
          raise 'Invalid wall top plate' unless cap.manifold?
        end
        # Continuous runs receive their corner structure from the mitred wall
        # assembly. Do not add square terminal studs that protrude through a
        # mitred brick/frame/lining corner.
        # A rectangular stud must fit between BOTH ends of the mitred frame.
        # Centring it on the outer endpoint leaves half its width outside a
        # square end, and its full depth can cross an angled junction.
        half_terminal = parameters.fetch('stud_width_mm', 45).to_f.mm / 2.0
        safe_start = [0.0, (frame_inner_path[index] - frame_start).dot(direction)].max + half_terminal
        safe_end = [segment_length, (frame_inner_path[index + 1] - frame_start).dot(direction)].min - half_terminal
        stud_positions = !closed_path && safe_end >= safe_start ? [safe_start, safe_end] : []
        position = parameters.fetch('stud_spacing_mm', 600).to_f.mm
        terminal_clearance = closed_path ? 2 * parameters.fetch('stud_width_mm', 45).to_f.mm : 0.1.mm
        while position < segment_length - terminal_clearance
          stud_positions << position if position >= safe_start && position <= safe_end
          position += parameters.fetch('stud_spacing_mm', 600).to_f.mm
        end
        segment_openings.each do |opening|
          left = opening['offset_mm'].to_f.mm
          right = left + opening['width_mm'].to_f.mm
          half_stud = parameters.fetch('stud_width_mm', 45).to_f.mm / 2.0
          # Remove regular studs from the entire rough opening zone.  The
          # opening receives deliberate king and jack studs below instead.
          bearing = opening.fetch('header_bearing_mm', parameters.fetch('opening_bearing_mm', plate_depth.to_mm)).to_f.mm
          head_trimmer = Catalogue.opening_rules.fetch(:head_trimmer_mm, plate_depth.to_mm).to_f.mm
          header_depth = opening.fetch('header_depth_mm', parameters.fetch('header_depth_mm', 140)).to_f.mm
          header_thickness = opening.fetch('header_thickness_mm', parameters.fetch('header_thickness_mm', 35)).to_f.mm
          # A window has two deliberate stud pairs: full-height king studs
          # outside, then jack/trimmer studs at the rough opening. Regular
          # studs and nogs must never pass through the opening.
          suppressed_positions = stud_positions.select { |value| value > left - 2 * plate_depth && value < right + 2 * plate_depth }
          stud_positions.reject! { |value| value > left - 2 * plate_depth && value < right + 2 * plate_depth }
          stud_positions.concat([left - plate_depth - half_stud, right + plate_depth + half_stud])
          header_start = frame_start.offset(direction, left - bearing)
          header_end = frame_start.offset(direction, right + bearing)
          header_bottom = (opening['sill_mm'].to_f + opening['height_mm'].to_f).mm
          # The head trimmer closes the rough opening; the 140x35 header is
          # set immediately above it, on the inside face of the frame, just as
          # in the native reference window.
          add_rect_prism(headers.entities, frame_start.offset(direction, left), frame_start.offset(direction, right), depth_vector, header_bottom, header_bottom + head_trimmer, frame_material)
          header_origin = header_start.offset(depth_direction, frame_depth - header_thickness)
          header_depth_vector = vector_scale(depth_direction, header_thickness)
          header_top = [header_bottom + head_trimmer + header_depth, height - top_plate_count * plate_depth].min
          header_material = frame_material
          unless parameters.fetch('frame_type', 'timber') == 'steel'
            section = [header_top - header_bottom - head_trimmer, header_thickness].map(&:to_mm).sort.reverse
            family = record && record['name'].to_s.match?(/\bLVL\b/i) ? 'LVL' : 'timber'
            header_record = LibraryAdapter.framing_section(*section, family: family)
            header_name = "SB #{family} header — #{section.map { |value| value.round(1) }.join('x')} provisional"
            header_material = Catalogue.library_material(model, header_record && header_record['id'], header_name, [181, 142, 92])
          end
          add_rect_prism(headers.entities, header_origin, header_end.offset(depth_direction, frame_depth - header_thickness), header_depth_vector, header_bottom + head_trimmer, header_top, header_material)
          # Jack studs support the header and stop at its underside; king
          # studs are the full-height pair supplied through stud_positions.
          jack_bottom = bottom_plate_count * plate_depth
          [[left - plate_depth, left], [right, right + plate_depth]].each do |a, b|
            add_rect_prism(framing.entities, frame_start.offset(direction, a), frame_start.offset(direction, b), depth_vector, jack_bottom, header_bottom, frame_material)
          end
          sill_trimmer_bottom = [opening['sill_mm'].to_f.mm - plate_depth, jack_bottom].max
          if opening['kind'] == 'window' && opening['sill_mm'].to_f.mm > jack_bottom
            add_rect_prism(framing.entities, frame_start.offset(direction, left), frame_start.offset(direction, right), depth_vector, sill_trimmer_bottom, opening['sill_mm'].to_f.mm, frame_material)
          end
          # Cripple studs keep the framing continuous beneath the sill and
          # from above the header into the top plates.  Keep the normal stud
          # rhythm where possible, and add a centre support if that rhythm
          # contains no stud within the opening width.
          cripple_positions = suppressed_positions.select { |value| value > left && value < right }
          centre = left + (right - left) / 2.0
          cripple_positions << centre unless cripple_positions.any? { |value| (value - centre).abs < plate_depth }
          cripple_positions.uniq.each do |position_mm|
            a = position_mm - half_stud
            b = position_mm + half_stud
            add_rect_prism(framing.entities, frame_start.offset(direction, a), frame_start.offset(direction, b), depth_vector, jack_bottom, sill_trimmer_bottom, frame_material) if parameters.fetch('include_cripple_studs_below_sill', true) && sill_trimmer_bottom > jack_bottom
            if parameters.fetch('include_cripple_studs_above_header', true) && header_top < height - top_plate_count * plate_depth
              pa=frame_start.offset(direction,a);pb=frame_start.offset(direction,b)
              add_variable_top_prism(framing.entities,[pa,pb,pb+depth_vector,pa+depth_vector],lambda{|_|header_top},lambda{|pt|height-top_plate_count*plate_depth+top_rise.call(pt)},frame_material)
            end
          end
        end
        stud_positions.uniq.sort.each do |position_mm|
          start = frame_start.offset(direction, position_mm)
          half_stud = parameters.fetch('stud_width_mm', 45).to_f.mm / 2.0
          pa=start.offset(direction,-half_stud);pb=start.offset(direction,half_stud)
          add_variable_top_prism(framing.entities,[pa,pb,pb+depth_vector,pa+depth_vector],lambda{|_|bottom_plate_count*plate_depth},lambda{|pt|height-top_plate_count*plate_depth+top_rise.call(pt)},frame_material)
        end
        # Supplement mitred ends without moving the existing studs or plates.
        occupied=stud_positions.dup
        [[safe_start,1,frame_inner_path[index]-frame_start,'start'],
         [safe_end,-1,frame_inner_path[index+1]-frame_end,'end']].each do |position,step,cut,end_name|
          next unless cut.dot(direction).abs.to_mm>0.1
          width=parameters.fetch('stud_width_mm',45).to_f.mm
          # At a square outer corner this wall runs through; the next butts to it.
          through_end=end_name=='end' && cut.dot(direction).to_mm<0 && (cut.dot(direction).abs.to_mm-frame_depth.to_mm).abs<0.1
          position=segment_length-width/2 if through_end
          3.times do
            break unless occupied.any?{|existing|(existing-position).abs.to_mm<width.to_mm-0.1}
            position+=step*width
          end
          next unless position>=safe_start && position<=(through_end ? segment_length-width/2 : safe_end)
          next if occupied.any?{|existing|(existing-position).abs.to_mm<width.to_mm-0.1}
          next if segment_openings.any?{|opening|position.to_mm+width.to_mm/2>opening['offset_mm'].to_f && position.to_mm-width.to_mm/2<opening['offset_mm'].to_f+opening['width_mm'].to_f}
          start=frame_start.offset(direction,position)
          pa=start.offset(direction,-width/2);pb=start.offset(direction,width/2)
          extra=framing.entities.add_group;extra.name="Wall #{index+1} #{end_name} mitre end stud";extra.layer=framing.layer
          extra.set_attribute(DICTIONARY,'role','wall_mitre_end_stud')
          extra.set_attribute(DICTIONARY,'wall_segment_index',index)
          extra.set_attribute(DICTIONARY,'wall_end',end_name)
          add_variable_top_prism(extra.entities,[pa,pb,pb+depth_vector,pa+depth_vector],lambda{|_|bottom_plate_count*plate_depth},lambda{|pt|height-top_plate_count*plate_depth+top_rise.call(pt)},frame_material)
          raise 'Invalid mitre end stud' unless extra.manifold?
          occupied<<position
        end
        if parameters.fetch('nogs_enabled', true)
          nog = parameters.fetch('nog_spacing_mm', 1350).to_f.mm
          level = bottom_plate_count * plate_depth + nog
          while level < height - top_plate_count * plate_depth - plate_depth
            cuts=segment_openings.select{|o|level<(o['sill_mm'].to_f+o['height_mm'].to_f).mm && level+plate_depth>o['sill_mm'].to_f.mm}.map{|o|[o['offset_mm'].to_f.mm-plate_depth,(o['offset_mm'].to_f+o['width_mm'].to_f).mm+plate_depth]}
            remaining_spans(segment_length,cuts).each do |a,b|
              start=frame_start.offset(direction,a);finish=frame_start.offset(direction,b)
              inside_start=a<=0.001.mm ? frame_inner_path[index] : start+depth_vector
              inside_finish=b>=segment_length-0.001.mm ? frame_inner_path[index+1] : finish+depth_vector
              add_layer_prism(framing.entities,start,finish,inside_start,inside_finish,level,level+plate_depth,frame_material)
            end
            level += nog
          end
        end
        # Raking/ gable cripple studs complete the frame above the normal
        # eave/top-plate line. The profile is driven by the same wall-shape
        # setting used by the outer face and lining.
        shape = parameters.fetch('top_profile', 'standard')
        if shape=='gable'
          rise_factor = Math.tan(parameters.fetch('top_profile_pitch_degrees', 5).to_f.degrees)
          profile_positions = [0.0, segment_length]
          spacing = parameters.fetch('stud_spacing_mm', 600).to_f.mm
          position = spacing
          while position < segment_length - 0.1.mm
            profile_positions << position
            position += spacing
          end
          profile_positions.uniq.each do |position_mm|
            rise = case shape
                   when 'skillion_left' then (segment_length - position_mm) * rise_factor
                   when 'skillion_right' then position_mm * rise_factor
                   when 'gable' then [position_mm, segment_length - position_mm].min * rise_factor
                   end
            next unless rise && rise > 0.1.mm
            half = parameters.fetch('stud_width_mm', 45).to_f.mm / 2.0
            add_rect_prism(framing.entities, frame_start.offset(direction, position_mm - half), frame_start.offset(direction, position_mm + half), depth_vector, height, height + rise, frame_material)
          end
        end
      end
    end

    # Height above the member base, evaluated in wall-local millimetres.
    def ceiling_fit_height(plane, point)
      x_gradient, y_gradient, intercept = plane
      (x_gradient * point.x.to_mm + y_gradient * point.y.to_mm + intercept - point.z.to_mm).mm
    end

    def add_variable_top_prism(entities,points,bottom,top,material)
      low=points.map{|pt|pt.offset(Z_AXIS,bottom.call(pt))}
      high=points.map{|pt|pt.offset(Z_AXIS,top.call(pt))}
      raise 'Wall member has non-positive height' unless points.all?{|pt|top.call(pt)>bottom.call(pt)}
      face_with_material(entities,low.reverse,material);face_with_material(entities,high,material)
      points.length.times{|i|j=(i+1)%points.length;face_with_material(entities,[low[i],low[j],high[j],high[i]],material)}
    end

    def add_rect_prism(entities, start_point, end_point, depth_vector, bottom, top, material)
      a0 = start_point.offset(Z_AXIS, bottom)
      b0 = end_point.offset(Z_AXIS, bottom)
      a1 = start_point.offset(Z_AXIS, top)
      b1 = end_point.offset(Z_AXIS, top)
      c0, d0 = a0 + depth_vector, b0 + depth_vector
      c1, d1 = a1 + depth_vector, b1 + depth_vector
      [[a0, b0, b1, a1], [c0, c1, d1, d0], [a0, a1, c1, c0], [b1, b0, d0, d1], [a1, b1, d1, c1], [a0, c0, d0, b0]].each do |vertices|
        face_with_material(entities, vertices, material)
      end
    end

    # Extrudes a closed 2D profile whose coordinates are [distance along the
    # wall, distance above the window sill].  Window frame pieces use this to
    # make true 45-degree mitred corners instead of butt-ended rectangles.
    def add_profile_prism(entities, origin, direction, depth_vector, sill, coordinates, material)
      front = coordinates.map { |u, z| origin.offset(direction, u).offset(Z_AXIS, sill + z) }
      back = front.map { |point| point + depth_vector }
      face_with_material(entities, front, material)
      face_with_material(entities, back.reverse, material)
      front.length.times do |index|
        following = (index + 1) % front.length
        face_with_material(entities, [front[index], front[following], back[following], back[index]], material)
      end
    end

    # A masonry sill is a small sloped solid: high at the frame, lower at the
    # outside drip edge.  Its two sides remain parallel so it does not taper
    # or wander sideways through the wall assembly.
    def add_sloped_sill_prism(entities, outer_a, outer_b, inner_a, inner_b, outer_bottom, outer_top, inner_bottom, inner_top, material)
      oa0 = outer_a.offset(Z_AXIS, outer_bottom); ob0 = outer_b.offset(Z_AXIS, outer_bottom)
      ia0 = inner_a.offset(Z_AXIS, inner_bottom); ib0 = inner_b.offset(Z_AXIS, inner_bottom)
      oa1 = outer_a.offset(Z_AXIS, outer_top); ob1 = outer_b.offset(Z_AXIS, outer_top)
      ia1 = inner_a.offset(Z_AXIS, inner_top); ib1 = inner_b.offset(Z_AXIS, inner_top)
      [[oa0, ob0, ob1, oa1], [ib0, ia0, ia1, ib1], [oa0, oa1, ia1, ia0], [ob1, ob0, ib0, ib1], [oa1, ob1, ib1, ia1], [ob0, oa0, ia0, ib0]].each do |vertices|
        face_with_material(entities, vertices, material)
      end
    end

    def add_window_vertical_divider(entities, origin, direction, depth, sill, centre, width, height, material)
      half = width / 2.0
      add_rect_prism(entities, origin.offset(direction, centre - half), origin.offset(direction, centre + half), depth, sill + width, sill + height - width, material)
    end

    def add_window_horizontal_divider(entities, origin, direction, depth, sill, length, centre, width, material)
      add_rect_prism(entities, origin.offset(direction, width), origin.offset(direction, length - width), depth, sill + centre - width / 2.0, sill + centre + width / 2.0, material)
    end

    # The selected family changes visible model geometry. These are clear
    # parametric representations of the window families; supplier-specific
    # sash/profiles can subsequently replace the same family contract.
    def add_window_family_details(entities, window_type, origin, direction, depth, sill, length, height, frame_width, material)
      case window_type
      when 'sliding', 'casement', 'french', 'tilt_turn', 'hopper'
        add_window_vertical_divider(entities, origin, direction, depth, sill, length / 2.0, frame_width, height, material)
      when 'sliding_double', 'stacker', 'stacker_sliding'
        [length / 3.0, length * 2.0 / 3.0].each { |centre| add_window_vertical_divider(entities, origin, direction, depth, sill, centre, frame_width, height, material) }
      when 'stacker_double', 'curtain'
        [length / 4.0, length / 2.0, length * 3.0 / 4.0].each { |centre| add_window_vertical_divider(entities, origin, direction, depth, sill, centre, frame_width, height, material) }
      when 'awning'
        # Top-hinged sash: a rail in the upper third distinguishes it from a fixed lite.
        add_window_horizontal_divider(entities, origin, direction, depth, sill, length, height * 0.67, frame_width, material)
      when 'single_hung', 'double_hung'
        add_window_horizontal_divider(entities, origin, direction, depth, sill, length, height / 2.0, frame_width, material)
      when 'louvre', 'louvre_glass', 'louvre_metal'
        1.upto(5) { |index| add_window_horizontal_divider(entities, origin, direction, depth, sill, length, height * index / 6.0, [frame_width * 0.45, 18.mm].max, material) }
      when 'bifold', 'bifold_double'
        [length / 4.0, length / 2.0, length * 3.0 / 4.0].each { |centre| add_window_vertical_divider(entities, origin, direction, depth, sill, centre, frame_width, height, material) }
      end
    end

    # A direction marker belongs to the window parent, not the wall.  It is a
    # simple, visible plan/elevation cue that an SBG editor can later turn into
    # an interactive opening animation without changing the opening contract.
    def add_window_direction_marker(entities, opening, origin, direction, depth, sill, length, height, material)
      return unless %w[sliding sliding_double stacker stacker_double stacker_sliding casement french awning bifold bifold_double hopper tilt_turn].include?(opening['window_type'])
      marker = entities.add_group
      marker.name = 'SB Window opening direction'
      marker.layer = Sketchup.active_model.layers['SB_WINDOW_DIRECTION'] || Sketchup.active_model.layers.add('SB_WINDOW_DIRECTION')
      marker.set_attribute(DICTIONARY, 'role', 'opening_direction')
      marker.set_attribute(DICTIONARY, 'direction', opening.fetch('opening_direction', 'left'))
      # A direction cue belongs inside the moving sash. It is deliberately
      # small and thin, never a graphic spanning the whole window assembly.
      marker_material = Catalogue.material(Sketchup.active_model, 'SB Window opening direction marker', [100, 104, 108])
      y_depth = vector_scale(depth.normalize, 2.mm)
      z = sill + height * 0.53
      arrow_length = [length * 0.30, 260.mm].min
      arrow_head = [arrow_length * 0.20, 42.mm].min
      stroke = 3.mm
      if opening.fetch('opening_direction', 'left') == 'right'
        centre = length * 0.25
        tip, tail = centre + arrow_length / 2.0, centre - arrow_length / 2.0
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tail, 0, tip, 0, stroke, marker_material)
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tip, 0, tip - arrow_head, arrow_head * 0.62, stroke, marker_material)
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tip, 0, tip - arrow_head, -arrow_head * 0.62, stroke, marker_material)
      else
        centre = length * 0.75
        tip, tail = centre - arrow_length / 2.0, centre + arrow_length / 2.0
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tail, 0, tip, 0, stroke, marker_material)
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tip, 0, tip + arrow_head, arrow_head * 0.62, stroke, marker_material)
        add_arrow_stroke(marker.entities, origin, direction, y_depth, z, tip, 0, tip + arrow_head, -arrow_head * 0.62, stroke, marker_material)
      end
      marker
    end

    # Builds one thin line segment in the window's local X/Z plane. Three of
    # these produce a clean open-chevron arrowhead, rather than a filled point.
    def add_arrow_stroke(entities, origin, direction, depth, elevation, x0, z0, x1, z1, thickness, material)
      dx, dz = x1 - x0, z1 - z0
      run = Math.sqrt(dx * dx + dz * dz)
      return if run.zero?
      px, pz = -dz / run * thickness / 2.0, dx / run * thickness / 2.0
      profile = [[x0 + px, z0 + pz], [x1 + px, z1 + pz], [x1 - px, z1 - pz], [x0 - px, z0 - pz]]
      add_profile_prism(entities, origin, direction, depth, elevation, profile, material)
    end

    def add_internal_architrave(entities, opening, lining_face_a, direction, depth, sill, length, height)
      return unless %w[internal both].include?(opening.fetch('architrave_sides', 'internal'))
      return if OpeningTrims.build(entities,opening,'internal',lining_face_a,direction,depth,sill,length,height)
      architraves = entities.add_group
      architraves.name = 'SB Window architraves'
      architraves.layer = Sketchup.active_model.layers['SB_WINDOW_ARCHITRAVES'] || Sketchup.active_model.layers.add('SB_WINDOW_ARCHITRAVES')
      architraves.set_attribute(DICTIONARY, 'role', 'internal_window_architraves')
      width = opening.fetch('internal_architrave_width_mm', 70).to_f.mm
      thickness = opening.fetch('internal_architrave_thickness_mm', 18).to_f.mm
      material = Catalogue.material(Sketchup.active_model, 'SB Internal window architrave', [242, 242, 238])
      projection = vector_scale(depth.normalize, thickness)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, -width), lining_face_a, projection, sill - width, sill + height + width, material)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, length), lining_face_a.offset(direction, length + width), projection, sill - width, sill + height + width, material)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, -width), lining_face_a.offset(direction, length + width), projection, sill + height, sill + height + width, material)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, -width), lining_face_a.offset(direction, length + width), projection, sill - width, sill, material)
    end

    # Brick veneer lintel: a simple angle representation spanning the brick
    # opening and bearing beyond each side. Member dimensions are an explicit
    # project setting and are marked for engineering review, not calculated.
    def add_masonry_lintel(window, model, opening, e0, e1, finish_normal, direction, opening_top, material)
      return unless opening.fetch('has_lintel', true)
      bearing = opening.fetch('lintel_bearing_mm', 150).to_f.mm
      height = opening.fetch('lintel_height_mm', 100).to_f.mm
      leg = opening.fetch('lintel_leg_mm', 75).to_f.mm
      thickness = opening.fetch('lintel_thickness_mm', 6).to_f.mm
      lintel = window.entities.add_group
      lintel.name = 'SB Brickwork lintel — engineering review'
      lintel.layer = model.layers['SB_MASONRY_LINTELS'] || model.layers.add('SB_MASONRY_LINTELS')
      lintel.set_attribute(DICTIONARY, 'role', 'masonry_lintel')
      lintel.set_attribute(DICTIONARY, 'bearing_mm', bearing.to_mm)
      lintel.set_attribute(DICTIONARY, 'height_mm', height.to_mm)
      lintel.set_attribute(DICTIONARY, 'leg_mm', leg.to_mm)
      lintel.set_attribute(DICTIONARY, 'requires_engineering_review', true)
      # The opening edge is the external finished face.  On brick veneer the
      # lintel must sit behind that veneer, not occupy the visible brick face.
      # Door/window callers can pass the full face setback; legacy openings
      # retain the earlier recess-only value.
      recess = opening.fetch('lintel_face_setback_mm', opening.fetch('lintel_recess_mm', 20)).to_f.mm
      inward = finish_normal.reverse
      a = e0.offset(direction, -bearing).offset(inward, recess)
      b = e1.offset(direction, bearing).offset(inward, recess)
      # Vertical leg against the veneer plus the horizontal supporting leg.
      add_rect_prism(lintel.entities, a, b, vector_scale(inward, thickness), opening_top, opening_top + height, material)
      add_rect_prism(lintel.entities, a, b, vector_scale(inward, leg), opening_top, opening_top + thickness, material)
      lintel
    end

    # A true wall layer prism. The two path boundaries are independently
    # mitered, so each layer meets cleanly through a continuous L or zig-zag
    # wall path rather than leaving butted or overlapping veneer corners.
    def add_layer_prism(entities, outer_a, outer_b, inner_a, inner_b, bottom, top, material)
      oa0 = outer_a.offset(Z_AXIS, bottom); ob0 = outer_b.offset(Z_AXIS, bottom)
      ia0 = inner_a.offset(Z_AXIS, bottom); ib0 = inner_b.offset(Z_AXIS, bottom)
      oa1 = outer_a.offset(Z_AXIS, top);    ob1 = outer_b.offset(Z_AXIS, top)
      ia1 = inner_a.offset(Z_AXIS, top);    ib1 = inner_b.offset(Z_AXIS, top)
      [[oa0, ob0, ob1, oa1], [ib0, ia0, ia1, ib1], [oa0, oa1, ia1, ia0], [ob1, ob0, ib0, ib1], [oa1, ob1, ib1, ia1], [ob0, oa0, ia0, ib0]].each do |vertices|
        # A mitred layer can taper to a point where an opening begins exactly
        # at the projected corner. That end is a valid triangle, not a
        # duplicate-point quad. Keep the automatic cut instead of forcing the
        # opening away from its dimensioned plan location.
        unique=vertices.each_with_object([]){|v,list|list<<v unless list.any?{|q|q.distance(v).to_mm<0.001}}
        face_with_material(entities, unique, material) if unique.length>=3
      end
    end

    # Solid between a common lower edge and two independently elevated upper
    # edges. Used for skillion and gable wall faces above the nominal eave.
    def add_layer_wedge(entities, outer_a, outer_b, inner_a, inner_b, base, top_a, top_b, material)
      return if top_a <= base && top_b <= base
      oa0 = outer_a.offset(Z_AXIS, base); ob0 = outer_b.offset(Z_AXIS, base)
      ia0 = inner_a.offset(Z_AXIS, base); ib0 = inner_b.offset(Z_AXIS, base)
      oa1 = outer_a.offset(Z_AXIS, top_a); ob1 = outer_b.offset(Z_AXIS, top_b)
      # Mitred inner corners are offset along the run. Evaluate one common roof plane.
      run_vector=outer_b-outer_a
      gradient=(top_b-top_a).to_f/run_vector.length.to_f
      unit=run_vector.normalize
      ia1 = inner_a.offset(Z_AXIS, top_a+(inner_a-outer_a).dot(unit)*gradient)
      ib1 = inner_b.offset(Z_AXIS, top_a+(inner_b-outer_a).dot(unit)*gradient)
      [[oa0, ob0, ob1, oa1], [ib0, ia0, ia1, ib1], [oa0, oa1, ia1, ia0], [ob1, ob0, ib0, ib1], [oa1, ob1, ib1, ia1]].each do |vertices|
        # A skillion wedge has a zero-height end: triangles there, not duplicate-point quads.
        unique=vertices.each_with_object([]){|v,list|list<<v unless list.any?{|q|q.distance(v).to_mm<0.001}}
        face_with_material(entities, unique, material) if unique.length>=3
      end
    end

    def add_wall_top_profile(entities, outer_path, inner_path, base_height, shape, pitch_degrees, material)
      return if shape.nil? || %w[standard flat].include?(shape)
      rise_factor = Math.tan(pitch_degrees.to_f.degrees)
      (0...outer_path.length - 1).each do |index|
        outer_a, outer_b = outer_path[index], outer_path[index + 1]
        inner_a, inner_b = inner_path[index], inner_path[index + 1]
        run = outer_a.distance(outer_b)
        case shape
        when 'skillion_left'
          add_layer_wedge(entities, outer_a, outer_b, inner_a, inner_b, base_height, base_height + run * rise_factor, base_height, material)
        when 'skillion_right'
          add_layer_wedge(entities, outer_a, outer_b, inner_a, inner_b, base_height, base_height, base_height + run * rise_factor, material)
        when 'gable'
          outer_mid = point_between(outer_a, outer_b, 0.5)
          inner_mid = point_between(inner_a, inner_b, 0.5)
          ridge = base_height + run * 0.5 * rise_factor
          add_layer_wedge(entities, outer_a, outer_mid, inner_a, inner_mid, base_height, base_height, ridge, material)
          add_layer_wedge(entities, outer_mid, outer_b, inner_mid, inner_b, base_height, ridge, base_height, material)
        end
      end
    end

    def add_opening_layer_prisms(entities, outer_a, outer_b, inner_a, inner_b, opening, height, material, bottom = 0)
      length = outer_a.distance(outer_b)
      width = opening['width_mm'].to_f.mm
      sill = opening['sill_mm'].to_f.mm
      top = sill + opening['height_mm'].to_f.mm
      offset = opening['offset_mm'].to_f.mm
      raise ArgumentError, 'Opening does not fit within the wall segment.' if offset < 0 || offset + width > length || sill < 0 || top > height
      ratio_a = offset / length
      ratio_b = (offset + width) / length
      oa, ob = point_between(outer_a, outer_b, ratio_a), point_between(outer_a, outer_b, ratio_b)
      # The wall itself remains mitered at corners, but an opening reveal is
      # always square to its host run. Parallel mitered paths can differ in
      # length, so matching them by ratio would create a diagonal reveal.
      direction = (outer_b - outer_a).normalize
      normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      normal.reverse! if normal.dot(inner_a - outer_a) < 0
      depth = ((inner_a - outer_a).dot(normal) + (inner_b - outer_b).dot(normal)) / 2.0
      ia, ib = oa.offset(normal, depth), ob.offset(normal, depth)
      add_layer_prism(entities, outer_a, outer_b, inner_a, inner_b, bottom, sill, material) if sill > bottom
      add_layer_prism(entities, outer_a, outer_b, inner_a, inner_b, top, height, material) if top < height
      add_layer_prism(entities, outer_a, oa, inner_a, ia, sill, top, material) if offset > 0
      add_layer_prism(entities, ob, outer_b, ib, inner_b, sill, top, material) if offset + width < length
    end

    # Builds one continuous layer mesh with a true opening in it.  This is
    # deliberately not four boxed wall fragments around a door/window.  Each
    # construction layer keeps its own continuous outer face, inner face and
    # opening returns, just like a wall that has been cut in place.
    def add_opening_layer_shell(entities, outer_a, outer_b, inner_a, inner_b, opening, height, material, bottom = 0, finish_side: :outer, anchor_a: nil, anchor_b: nil)
      sill = opening['sill_mm'].to_f.mm
      top = sill + opening['height_mm'].to_f.mm
      # All layers must take their opening position from the same host-wall
      # run. At an L-corner the mitered brick, frame and lining paths start at
      # different points; measuring each one independently shifts the cut.
      anchor_a ||= outer_a
      anchor_b ||= outer_b
      length = anchor_a.distance(anchor_b)
      width = opening['width_mm'].to_f.mm
      offset = opening['offset_mm'].to_f.mm
      raise ArgumentError, 'Opening does not fit within its wall layer.' if offset < 0 || offset + width > length || sill < bottom || top > height

      anchor_oa = point_between(anchor_a, anchor_b, offset / length)
      anchor_ob = point_between(anchor_a, anchor_b, (offset + width) / length)
      direction = (anchor_b - anchor_a).normalize
      normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      normal.reverse! if normal.dot(inner_a - outer_a) < 0
      outer_shift = normal.dot(outer_a - anchor_a)
      oa = anchor_oa.offset(normal, outer_shift)
      ob = anchor_ob.offset(normal, outer_shift)
      depth = ((inner_a - outer_a).dot(normal) + (inner_b - outer_b).dot(normal)) / 2.0
      ia = oa.offset(normal, depth)
      ib = ob.offset(normal, depth)

      # One finished wall face with an actual SketchUp inner loop. Brick
      # exposes its outer face; plaster exposes its inner room-side face.
      # This is a hole cut into one face, not four adjacent rectangles.
      face_a, face_b, cut_a, cut_b = finish_side == :inner ? [inner_a, inner_b, ia, ib] : [outer_a, outer_b, oa, ob]
      add_cut_finish_face(entities, face_a, face_b, cut_a, cut_b, bottom, height, sill, top, material)

      # Wall perimeter keeps the layer solid.
      face_with_material(entities, [outer_a.offset(Z_AXIS, bottom), inner_a.offset(Z_AXIS, bottom), inner_a.offset(Z_AXIS, height), outer_a.offset(Z_AXIS, height)], material)
      face_with_material(entities, [outer_b.offset(Z_AXIS, bottom), inner_b.offset(Z_AXIS, bottom), inner_b.offset(Z_AXIS, height), outer_b.offset(Z_AXIS, height)], material)
      face_with_material(entities, [outer_a.offset(Z_AXIS, bottom), outer_b.offset(Z_AXIS, bottom), inner_b.offset(Z_AXIS, bottom), inner_a.offset(Z_AXIS, bottom)], material)
      face_with_material(entities, [outer_a.offset(Z_AXIS, height), inner_a.offset(Z_AXIS, height), inner_b.offset(Z_AXIS, height), outer_b.offset(Z_AXIS, height)], material)

      # The four cut faces make the actual jamb/reveal, preserving the layer's
      # thickness at the opening rather than covering a missing wall edge.
      face_with_material(entities, [oa.offset(Z_AXIS, sill), ia.offset(Z_AXIS, sill), ia.offset(Z_AXIS, top), oa.offset(Z_AXIS, top)], material)
      face_with_material(entities, [ob.offset(Z_AXIS, sill), ib.offset(Z_AXIS, sill), ib.offset(Z_AXIS, top), ob.offset(Z_AXIS, top)], material)
      face_with_material(entities, [oa.offset(Z_AXIS, top), ob.offset(Z_AXIS, top), ib.offset(Z_AXIS, top), ia.offset(Z_AXIS, top)], material)
      face_with_material(entities, [oa.offset(Z_AXIS, sill), ia.offset(Z_AXIS, sill), ib.offset(Z_AXIS, sill), ob.offset(Z_AXIS, sill)], material) if sill > bottom
    end

    # Adds a single planar face and cuts a rectangular inner loop into it.
    # SketchUp retains the original face as one surface with a hole after the
    # centre face is erased; this prevents lining/brick panel seams.
    def add_cut_finish_face(entities, face_a, face_b, cut_a, cut_b, bottom, height, sill, top, material)
      # Any floor-level opening—door, full-height window, glazed panel or
      # slider—meets the wall's bottom edge. It is a notch in the one finished
      # face. Only an opening above the floor can use a closed inner loop.
      if sill <= bottom + 0.001.mm
        return face_with_material(entities, [
          face_a.offset(Z_AXIS, bottom), cut_a.offset(Z_AXIS, bottom),
          cut_a.offset(Z_AXIS, top), cut_b.offset(Z_AXIS, top),
          cut_b.offset(Z_AXIS, bottom), face_b.offset(Z_AXIS, bottom),
          face_b.offset(Z_AXIS, height), face_a.offset(Z_AXIS, height)
        ], material)
      end
      outer = face_with_material(entities, [face_a.offset(Z_AXIS, bottom), face_b.offset(Z_AXIS, bottom), face_b.offset(Z_AXIS, height), face_a.offset(Z_AXIS, height)], material)
      return unless outer
      loop_points = [cut_a.offset(Z_AXIS, sill), cut_b.offset(Z_AXIS, sill), cut_b.offset(Z_AXIS, top), cut_a.offset(Z_AXIS, top)]
      loop_edges = []
      4.times { |index| loop_edges << entities.add_line(loop_points[index], loop_points[(index + 1) % 4]) }
      loop_edges.each(&:find_faces)
      # The original outer face is replaced by a new entity when SketchUp
      # forms an inner loop, so identity/centre comparisons can select the
      # whole wall. The small face bounded by this loop has the exact opening
      # area; deleting it leaves the parent face with a real hole.
      opening_area = cut_a.distance(cut_b) * (top - sill)
      hole_face = loop_edges.flat_map(&:faces).uniq.min_by { |face| (face.area - opening_area).abs }
      entities.erase_entities(hole_face) if hole_face && (hole_face.area - opening_area).abs < 0.01
    end

    def build_solid_finish_layers(model, wall, points, height, openings, parameters, external_layer, lining_layer)
      sign = wall.get_attribute(DICTIONARY, 'external_side') == 'Left' ? 1.0 : -1.0
      total = parameters.fetch('overall_thickness_mm', wall.get_attribute(DICTIONARY, 'thickness_mm')).to_f.mm
      finish = parameters.fetch('external_finish_mm', 0).to_f.mm
      cavity = parameters.fetch('external_cavity_mm', 0).to_f.mm
      frame = parameters.fetch('stud_depth_mm', 0).to_f.mm
      lining = parameters.fetch('internal_lining_mm', 0).to_f.mm
      # Reconcile catalogue records conservatively if their layer sum differs
      # from the overall profile. The inside face remains the source of truth.
      lining = [lining, total - finish - cavity - frame].min if finish + cavity + frame + lining > total
      exterior = offset_path(points, sign * total / 2.0)
      after_finish = offset_path(points, sign * (total / 2.0 - finish))
      after_cavity = offset_path(points, sign * (total / 2.0 - finish - cavity))
      after_frame = offset_path(points, sign * (total / 2.0 - finish - cavity - frame))
      interior = offset_path(points, -sign * total / 2.0)
      if parameters['layer_stack'] || parameters.key?('_segment_index') || wall.get_attribute(DICTIONARY,'junction_role_overrides_json','{}')!='{}'
        exterior=SegmentWalls.path_local(wall,:outer);after_finish=SegmentWalls.path_local(wall,:finish)
        after_frame=SegmentWalls.path_local(wall,:frame_inner);interior=SegmentWalls.path_local(wall,:inner)
      end
      if parameters['layer_stack']
        exterior=SegmentWalls.path_local(wall,:finish_outer)
        after_finish=SegmentWalls.path_local(wall,:finish)
        after_cavity=SegmentWalls.path_local(wall,:frame_outer)
        after_frame=SegmentWalls.path_local(wall,:lining_outer)
        interior=SegmentWalls.path_local(wall,:lining_inner)
      end
      brick_veneer = parameters.fetch('brick_sill_rule', false)
      external_bottom = -parameters.fetch('external_finish_down_mm', 0).to_f.mm
      external_top = height + parameters.fetch('external_finish_up_mm', 0).to_f.mm
      shape = parameters.fetch('top_profile', 'standard')
      pitch = parameters.fetch('top_profile_pitch_degrees', 5).to_f
      selected_finish_name = parameters['external_finish_material_name'].to_s.strip
      internal_wall = parameters['classification'] == 'internal'
      finish_material = if brick_veneer
                          # This is the SBG NSW face-brick selection record.
                          # A project can later nominate a specific approved
                          # brick product/texture without changing wall logic.
                          Catalogue.library_material(model, parameters['external_finish_material_id'], selected_finish_name.empty? ? 'SBG Face brick - NSW approved selection' : selected_finish_name, [156, 98, 76])
                        else
                          Catalogue.library_material(model, parameters['external_finish_material_id'], selected_finish_name.empty? ? "SB #{Catalogue.walls.fetch(parameters.fetch('profile_name',wall.get_attribute(DICTIONARY, 'profile')))[:external_finish]}" : selected_finish_name, internal_wall ? [236, 236, 232] : [190, 144, 112])
                        end
      finish_material=CladdingColour.material(model,parameters,finish_material)
      if parameters['profile_name']=='Cladding - NSW'
        external_layer.set_attribute(DICTIONARY,'cladding_finish',parameters['cladding_colour_hex'].to_s.empty? ? 'Original' : 'Painted')
        external_layer.set_attribute(DICTIONARY,'cladding_colour_hex',parameters['cladding_colour_hex'].to_s)
      end
      external_layer.set_attribute(DICTIONARY, 'material_id', brick_veneer ? 'sbg.material.brick.nsw.default' : parameters.fetch('external_finish_material_id', 'sbg.material.external.finish.default'))
      BaggedBrick.annotate(external_layer,parameters) if defined?(BaggedBrick)
      selected_lining_name = parameters['internal_lining_material_name'].to_s.strip
      lining_material = Catalogue.library_material(model, parameters['internal_lining_material_id'], selected_lining_name.empty? ? "SB #{Catalogue.walls.fetch(parameters.fetch('profile_name',wall.get_attribute(DICTIONARY, 'profile')))[:lining]}" : selected_lining_name, [236, 236, 232])
      (0...points.length - 1).each do |index|
        segment_openings = openings.select { |opening| opening['segment_index'].to_i == index }
        next if parameters.key?('_segment_index') && parameters['_segment_index']!=index
        fit = parameters['ceiling_fit']
        if %w[skillion_left skillion_right].include?(shape) || (fit && !segment_openings.empty?)
          # One cut solid per finish, with a sloping top, not a separate finish wedge.
          frame_path=parameters.key?('_segment_index') ? SegmentWalls.path_local(wall,:frame_outer) : after_cavity
          a,b=frame_path[index,2];axis=(b-a).normalize;run=a.distance(b)
          rise=lambda{|point|distance=(point-a).dot(axis);(shape=='skillion_left' ? run-distance : distance)*Math.tan(pitch.degrees)}
          cuts=segment_openings.map do |item|
            if brick_veneer && item['kind']=='window' && item.fetch('include_sill',true)
              sill=[item['sill_mm'].to_f-item.fetch('sill_thickness_mm',110).to_f,0].max
              item.merge('sill_mm'=>sill,'height_mm'=>item['sill_mm'].to_f+item['height_mm'].to_f-sill)
            else
              item
            end
          end
          [[external_layer,exterior,after_finish,cuts,external_top,external_bottom,finish_material],
           [lining_layer,after_frame,interior,segment_openings,height,0,lining_material]].each_with_index do |(parent,outside,inside,openings_for_layer,top,bottom,material), face|
            skin=parent.entities.add_group;skin.name="Continuous sloping wall finish #{index+1}";skin.layer=parent.layer
            add_multi_opening_solid(skin.entities,outside[index],outside[index+1],inside[index],inside[index+1],openings_for_layer,top,material,exterior[index],exterior[index+1],bottom)
            vertices=skin.entities.grep(Sketchup::Edge).flat_map(&:vertices).uniq.select{|v|(v.position.z-outside[index].z-top).abs<0.001.mm}
            plane = fit && fit.fetch(face.zero? ? 'outer' : 'inner')
            skin.entities.transform_by_vectors(vertices,vertices.map do |vertex|
              delta = if plane
                base = Geom::Point3d.new(vertex.position.x, vertex.position.y, outside[index].z)
                ceiling_fit_height(plane, base) - top
              else
                rise.call(vertex.position)
              end
              Geom::Vector3d.new(0,0,delta)
            end)
            raise 'Sloping wall finish is not a closed solid' unless skin.manifold?
            skin.set_attribute(DICTIONARY,'role','continuous_sloping_finish')
          end
          next
        end
        if segment_openings.length>1
          cuts=segment_openings.map do |item|
            if brick_veneer && item['kind']=='window' && item.fetch('include_sill',true)
              bottom=[item['sill_mm'].to_f-item.fetch('sill_thickness_mm',110).to_f,0].max
              item.merge('sill_mm'=>bottom,'height_mm'=>item['sill_mm'].to_f+item['height_mm'].to_f-bottom)
            else
              item
            end
          end
          add_multi_opening_solid(external_layer.entities,exterior[index],exterior[index+1],after_finish[index],after_finish[index+1],cuts,external_top,finish_material,exterior[index],exterior[index+1],external_bottom)
          add_multi_opening_solid(lining_layer.entities,after_frame[index],after_frame[index+1],interior[index],interior[index+1],segment_openings,height,lining_material,exterior[index],exterior[index+1])
          next
        end
        opening = segment_openings.first
        if opening
          # The brick course below a sill ends at the underside of the sill,
          # not at the window base. This creates a physical seat for the
          # rectangular sill and prevents veneer/sill intersections.
          external_opening = if brick_veneer && opening['kind'] == 'window' && opening.fetch('include_sill', true)
                               sill_thickness = opening.fetch('sill_thickness_mm', parameters.fetch('brick_sill_thickness_mm', 110)).to_f
                               opening.merge('sill_mm' => [opening['sill_mm'].to_f - sill_thickness, 0].max, 'height_mm' => opening['height_mm'].to_f + sill_thickness)
                             else
                               opening
                             end
          # Every finish, including brick veneer around a door, is a real
          # layer with its own thickness. A face-only door opening made the
          # brick disappear in section and left the jamb with nothing sound
          # to return against. The jamb starts immediately behind this layer.
          add_opening_layer_shell(external_layer.entities, exterior[index], exterior[index + 1], after_finish[index], after_finish[index + 1], external_opening, external_top, finish_material, external_bottom, finish_side: :outer, anchor_a: exterior[index], anchor_b: exterior[index + 1])
          add_opening_layer_shell(lining_layer.entities, after_frame[index], after_frame[index + 1], interior[index], interior[index + 1], opening, height, lining_material, 0, finish_side: :inner, anchor_a: exterior[index], anchor_b: exterior[index + 1])
        elsif (fit = parameters['ceiling_fit'])
          [[external_layer, exterior, after_finish, external_bottom, finish_material, 'outer'],
           [lining_layer, after_frame, interior, 0, lining_material, 'inner']].each do |layer, outer, inner, bottom, material, side|
            plane = fit.fetch(side)
            corners = [outer[index], outer[index + 1], inner[index + 1], inner[index]]
            next if corners[0].distance(corners[3]).to_mm < 0.001 && corners[1].distance(corners[2]).to_mm < 0.001
            add_variable_top_prism(layer.entities, corners, ->(_) { bottom },
              ->(point) { ceiling_fit_height(plane, point) }, material)
          end
        else
          add_layer_prism(external_layer.entities, exterior[index], exterior[index + 1], after_finish[index], after_finish[index + 1], external_bottom, external_top, finish_material)
          add_layer_prism(lining_layer.entities, after_frame[index], after_frame[index + 1], interior[index], interior[index + 1], 0, height, lining_material)
        end
      end
      # Roof-shaped extensions apply independently to both wall faces, while
      # the external face can also be deliberately extended above its frame.
      if parameters.key?('_segment_index')
        i=parameters['_segment_index'];exterior=exterior[i,2];after_finish=after_finish[i,2];after_frame=after_frame[i,2];interior=interior[i,2]
      end
      unless %w[skillion_left skillion_right].include?(shape)
        add_wall_top_profile(external_layer.entities, exterior, after_finish, external_top, shape, pitch, finish_material)
        add_wall_top_profile(lining_layer.entities, after_frame, interior, height, shape, pitch, lining_material)
      end
      soften_coplanar_edges(external_layer.entities)
      soften_coplanar_edges(lining_layer.entities)
    end

    # Hide only face seams which are genuinely coplanar.  Reveals and wall
    # edges stay hard so the wall still reads as a real cut solid.
    def soften_coplanar_edges(entities)
      entities.grep(Sketchup::Edge).each do |edge|
        faces = edge.faces
        coplanar = faces.length == 2 && faces[0].normal.dot(faces[1].normal).abs > 0.9999
        edge.soft = coplanar
        edge.smooth = false
      end
    end

    # Validate before touching host geometry. Floor-level windows are valid.
    def validate_opening!(wall, spec, segment_length_mm)
      values = %w[width_mm height_mm sill_mm offset_mm frame_width_mm].to_h { |key| [key, Float(spec.fetch(key))] }
      raise ArgumentError, 'Opening dimensions must be finite numbers.' unless values.values.all?(&:finite?)
      width, height, sill, offset, frame = values.values_at('width_mm', 'height_mm', 'sill_mm', 'offset_mm', 'frame_width_mm')
      raise ArgumentError, 'Opening must have positive width and height, and a non-negative sill and offset.' unless width > 0 && height > 0 && sill >= 0 && offset >= 0
      raise ArgumentError, 'Opening extends beyond its wall segment.' if offset + width > segment_length_mm
      raise ArgumentError, 'Frame is too large for the opening.' unless frame > 0 && 2 * frame < [width, height].min
      parameters = SegmentWalls.parameters(wall,spec['segment_index'].to_i)
      clearance=SegmentWalls.profile(wall,spec['segment_index'].to_i)[:masonry_leaves_mm] ? 0 : 4*parameters.fetch('stud_width_mm',45).to_f
      wall_openings(wall).each do |other|
        next if other['id']==spec['id'] || other['segment_index'].to_i!=spec['segment_index'].to_i
        left=other['offset_mm'].to_f;right=left+other['width_mm'].to_f
        if offset < right+clearance-0.001 && offset+width > left-clearance+0.001
          raise ArgumentError,"Openings overlap or leave insufficient framing space. Leave at least #{clearance.round} mm between opening edges."
        end
      end
      if parameters.fetch('top_profile', 'standard') == 'standard' && sill + height > parameters.fetch('wall_height_mm').to_f
        raise ArgumentError, 'Opening extends above the wall.'
      end
      true
    end

    def opening_lintel_default(parameters, fallback)
      parameters.fetch('assembly_components', {}).fetch('lintels', fallback)
    end

    def insert_window(model, wall, width_mm, height_mm, sill_mm, segment_index: 0, offset_mm: nil, options: {})
      raise ArgumentError, 'Select one SBG wall first.' unless wall && wall.get_attribute(DICTIONARY, 'kind') == 'wall'
      skip_wall_rebuild = options[:skip_wall_rebuild] || options['skip_wall_rebuild']
      options = options.reject { |key, _value| key.to_s == 'skip_wall_rebuild' }
      points = wall_points_local(wall)
      raise ArgumentError, 'Invalid wall segment.' unless segment_index.between?(0, points.length - 2)
      parameters = SegmentWalls.parameters(wall,segment_index)
      profile_name = parameters['profile_name']
      profile = WallAssembly.profile(parameters,Catalogue.walls.fetch(profile_name))
      opening_rules = Catalogue.opening_rules
      sign = wall.get_attribute(DICTIONARY, 'external_side') == 'Left' ? 1.0 : -1.0
      thickness = profile[:thickness]
      exterior_path = SegmentWalls.path_local(wall,:outer)
      interior_path = SegmentWalls.path_local(wall,:inner)
      # Opening offsets and widths are defined on the external finished face,
      # which is also what rebuild_wall cuts. A centreline run differs at an
      # L-wall miter and would leave unequal gaps beside a window.
      length = exterior_path[segment_index].distance(exterior_path[segment_index + 1]).to_mm
      offset_mm ||= (length - width_mm.to_f) / 2.0
      defaults = {
        'id' => "window-#{Time.now.to_f}", 'kind' => 'window', 'label' => 'W1', 'segment_index' => segment_index,
        'offset_mm' => offset_mm, 'width_mm' => width_mm, 'height_mm' => height_mm, 'sill_mm' => sill_mm,
        'header_height_mm' => sill_mm.to_f + height_mm.to_f, 'header_depth_mm' => parameters.fetch('header_depth_mm', 140), 'header_thickness_mm' => parameters.fetch('header_thickness_mm', 35), 'header_bearing_mm' => parameters.fetch('opening_bearing_mm', 45), 'frame_type' => 'aluminium', 'frame_finish' => 'Ultra Silver Gloss',
        'shape' => 'square', 'glazing' => 'single', 'glass_type' => 'Clear Float', 'frame_width_mm' => 45,
        'frame_depth_mm' => parameters.fetch('stud_depth_mm', 90), 'recess_mm' => 0,
        'opening_rule_set' => opening_rules[:rule_set], 'jamb_layout' => opening_rules[:jamb_layout],
        'has_lintel' => opening_lintel_default(parameters, opening_rules[:masonry_lintel_enabled]), 'lintel_bearing_mm' => opening_rules[:masonry_lintel_bearing_mm],
        'lintel_height_mm' => parameters.fetch('masonry_lintel_height_mm', opening_rules[:masonry_lintel_height_mm]),
        'lintel_leg_mm' => parameters.fetch('masonry_lintel_leg_mm', opening_rules[:masonry_lintel_leg_mm]),
        'lintel_thickness_mm' => opening_rules[:masonry_lintel_thickness_mm],
        'lintel_recess_mm' => parameters.fetch('masonry_lintel_recess_mm', opening_rules[:masonry_lintel_recess_mm]),
        'sill_thickness_mm' => parameters.fetch('brick_sill_thickness_mm', opening_rules[:brick_sill_thickness_mm]),
        'sill_depth_mm' => parameters.fetch('brick_sill_depth_mm', opening_rules[:brick_sill_depth_mm]), 'sill_pitch_degrees' => opening_rules[:brick_sill_pitch_degrees],
        'architrave_sides' => parameters.fetch('brick_sill_rule', false) ? 'internal' : 'both', 'internal_architrave_width_mm' => 70, 'internal_architrave_thickness_mm' => 18,
        'external_architrave_product' => 'James Hardie Scyon Axent Trim 405257 — 70x19mm',
        'external_architrave_width_mm' => 70, 'external_architrave_thickness_mm' => 19, 'external_architrave_material' => 'James Hardie Scyon Axent Trim 405257',
        'external_architrave_mm' => parameters.fetch('external_architrave_rule_mm', 0),
        'anchor' => 'external_finish_face', 'window_type' => 'fixed',
        'range' => 'residential', 'include_sill' => parameters.fetch('brick_sill_rule', false),
        'opening_direction' => opening_rules[:default_opening_direction], 'opening_interaction' => 'metadata_ready'
      }
      supplied_options = options.transform_keys(&:to_s)
      opening = defaults.merge(supplied_options)
      opening['label'] = defaults['label'] if opening['label'].to_s.strip.empty?
      opening.merge!('kind' => 'window', 'segment_index' => segment_index, 'offset_mm' => offset_mm,
        'width_mm' => width_mm, 'height_mm' => height_mm, 'sill_mm' => sill_mm,
        'header_height_mm' => sill_mm.to_f + height_mm.to_f)
      validate_opening!(wall, opening, length)
      window_family = Catalogue::WINDOW_FAMILIES.fetch(opening['window_type'])
      opening['operation'] = window_family[:operation]
      opening['pane_count'] = window_family[:panes]
      unless skip_wall_rebuild
        openings = wall_openings(wall)
        openings << opening
        wall.set_attribute(DICTIONARY, 'openings_json', openings.to_json)
        rebuild_wall(model, wall)
      end

      ratio0 = offset_mm.to_f / length
      ratio1 = (offset_mm.to_f + width_mm.to_f) / length
      e0, e1 = point_between(exterior_path[segment_index], exterior_path[segment_index + 1], ratio0), point_between(exterior_path[segment_index], exterior_path[segment_index + 1], ratio1)
      i0, i1 = point_between(interior_path[segment_index], interior_path[segment_index + 1], ratio0), point_between(interior_path[segment_index], interior_path[segment_index + 1], ratio1)
      window = model.entities.add_group
      window.transformation=wall.transformation
      window_type = opening.fetch('window_type', 'fixed')
      window.name = "SB Window - #{window_type.tr('_', ' ').split.map(&:capitalize).join(' ')}"
      TagStandard.container(window)
      frame_group = window.entities.add_group
      frame_group.name = 'SB Window frame — aluminium'
      frame_group.layer = model.layers['SB_WINDOW_FRAMES'] || model.layers.add('SB_WINDOW_FRAMES')
      frame_group.set_attribute(DICTIONARY, 'role', 'window_frame')
      glass_group = window.entities.add_group
      glass_group.name = 'SB Window glass'
      glass_group.layer = model.layers['SB_WINDOW_GLASS'] || model.layers.add('SB_WINDOW_GLASS')
      glass_group.set_attribute(DICTIONARY, 'role', 'window_glass')
      frame = OpeningColours.frame(model,opening)
      glass = Catalogue.window_glass_material(model, opening.fetch('glass_type', 'Clear Float'))
      frame_width = opening['frame_width_mm'].to_f.mm
      # Openings must use the straight local normal of their host segment.
      # Do not derive it from the two mitered wall paths: at an L-corner those
      # endpoints are intentionally offset along the run and would skew a
      # square window reveal or brick sill.
      direction = (e1 - e0).normalize
      left_normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      outward = vector_scale(left_normal, sign)
      inward = outward.reverse
      frame_outer_a = e0.offset(inward, ((WallAssembly.depth(parameters,:frame_outer) || parameters.fetch('external_finish_mm', 0).to_f + parameters.fetch('external_cavity_mm', 0).to_f) + opening['recess_mm'].to_f).mm)
      frame_outer_b = e1.offset(inward, ((WallAssembly.depth(parameters,:frame_outer) || parameters.fetch('external_finish_mm', 0).to_f + parameters.fetch('external_cavity_mm', 0).to_f) + opening['recess_mm'].to_f).mm)
      # The aluminium frame itself carries through to the internal lining
      # plane.  Do not add a separate reveal or a white packing piece behind
      # it: the visible frame stays aluminium from the exterior back to the
      # plaster face.
      lining_face_a = e0.offset(inward, profile[:thickness])
      frame_inner_a = parameters['layer_stack'] && parameters['construction_type']!='masonry' ? e0.offset(inward,WallAssembly.depth(parameters,:lining_inner).mm) : lining_face_a
      depth = vector_scale(inward, (frame_inner_a - frame_outer_a).dot(inward))
      opening_length = e0.distance(e1)
      opening_height = height_mm.to_f.mm
      raise ArgumentError, 'Window frame width is too large for this opening.' if frame_width * 2 >= opening_length || frame_width * 2 >= opening_height
      glass_bottom = sill_mm.mm + frame_width
      glass_top = sill_mm.mm + opening_height - frame_width
      unless window_type == 'square_set'
        # Four pieces meet on diagonal shared boundaries: both adjacent members
        # are mitred, not one bevelled against a square-ended neighbour.
        add_profile_prism(frame_group.entities, frame_outer_a, direction, depth, sill_mm.mm, [[0, 0], [frame_width, frame_width], [frame_width, opening_height - frame_width], [0, opening_height]], frame)
        add_profile_prism(frame_group.entities, frame_outer_a, direction, depth, sill_mm.mm, [[opening_length, 0], [opening_length - frame_width, frame_width], [opening_length - frame_width, opening_height - frame_width], [opening_length, opening_height]], frame)
        add_profile_prism(frame_group.entities, frame_outer_a, direction, depth, sill_mm.mm, [[0, 0], [frame_width, frame_width], [opening_length - frame_width, frame_width], [opening_length, 0]], frame)
        add_profile_prism(frame_group.entities, frame_outer_a, direction, depth, sill_mm.mm, [[0, opening_height], [frame_width, opening_height - frame_width], [opening_length - frame_width, opening_height - frame_width], [opening_length, opening_height]], frame)
        if WindowSashes::SUPPORTED.include?(window_type)
          WindowSashes.build(window, opening, frame_outer_a, direction, depth, sill_mm.mm,
            opening_length, opening_height, frame_width, frame, glass)
        else
        glass_a = frame_outer_a.offset(direction, frame_width) + vector_scale(depth, 0.5)
        glass_b = frame_outer_b.offset(direction.reverse, frame_width) + vector_scale(depth, 0.5)
        # The pane is located inside the mitred frame, from its lower rail to
        # its upper rail.  Both values are model elevations, not local offsets.
        face_with_material(glass_group.entities, [glass_a.offset(Z_AXIS, glass_bottom), glass_b.offset(Z_AXIS, glass_bottom), glass_b.offset(Z_AXIS, glass_top), glass_a.offset(Z_AXIS, glass_top)], glass)
        add_window_family_details(frame_group.entities, window_type, frame_outer_a, direction, depth, sill_mm.mm, opening_length, opening_height, frame_width, frame)
        end
      end
      finish_normal = outward
      marker_parent = window.entities
      if opening['operation'] == 'sliding'
        moving_sashes = window.entities.grep(Sketchup::Group).select { |g| g.get_attribute(DICTIONARY, 'open_transform') }
        moving_sash = opening.fetch('opening_direction', 'left') == 'right' ? moving_sashes.first : moving_sashes.last
        marker_parent = moving_sash.entities if moving_sash
      end
      # Custom sliding layouts draw one direction cue inside every moving sash.
      # Keep the legacy single cue only for older windows without panel modes.
      custom_sliding_markers = opening['operation'] == 'sliding' && !opening['panel_modes'].to_s.strip.empty?
      add_window_direction_marker(marker_parent, opening, frame_outer_a, direction, depth, sill_mm.mm, opening_length, opening_height, frame) unless %w[square_set awning].include?(window_type) || custom_sliding_markers
      # The architrave sits on the plaster face, around the aluminium frame.
      # There is deliberately no separate reveal geometry here.
      add_internal_architrave(window.entities, opening, lining_face_a, direction, inward, sill_mm.mm, opening_length, opening_height) unless window_type == 'square_set'
      if parameters.fetch('brick_sill_rule', false) && opening.fetch('include_sill', true) && window_type != 'square_set'
        sill_depth = opening.fetch('sill_depth_mm', parameters.fetch('brick_sill_depth_mm', 230)).to_f.mm
        # One brick sill is exactly the opening width. It projects only in
        # depth; its ends are square and never flare beyond the jambs.
        sill_inner_a = frame_outer_a
        sill_inner_b = frame_outer_b
        sill_outer_a = sill_inner_a.offset(finish_normal, sill_depth)
        sill_outer_b = sill_inner_b.offset(finish_normal, sill_depth)
        sill_pitch = opening.fetch('sill_pitch_degrees', Catalogue.opening_rules.fetch(:brick_sill_pitch_degrees, 15)).to_f
        sill_thickness = opening.fetch('sill_thickness_mm', parameters.fetch('brick_sill_thickness_mm', 110)).to_f.mm
        sill_drop = Math.tan(sill_pitch.degrees) * sill_outer_a.distance(sill_inner_a)
        sill = window.entities.add_group
        sill.name = 'SB Brick window sill'
        sill.layer = model.layers['SB_BRICKWORK'] || model.layers.add('SB_BRICKWORK')
        sill.set_attribute(DICTIONARY, 'role', 'brick_window_sill')
        sill.set_attribute(DICTIONARY, 'pitch_degrees', sill_pitch)
        sill.set_attribute(DICTIONARY, 'thickness_mm', sill_thickness.to_mm)
        sill.set_attribute(DICTIONARY, 'depth_mm', sill_depth.to_mm)
        brick_material = Catalogue.library_material(model, parameters['external_finish_material_id'], parameters['external_finish_material_name'].to_s.empty? ? 'SBG Face brick - NSW approved selection' : parameters['external_finish_material_name'], [156, 98, 76])
        # A brick sill is one constant-thickness unit set to a fall. Both its
        # top and underside slope together; it is not a wedge cut from a sill.
        add_sloped_sill_prism(sill.entities, sill_outer_a, sill_outer_b, sill_inner_a, sill_inner_b, sill_mm.mm - sill_drop - sill_thickness, sill_mm.mm - sill_drop, sill_mm.mm - sill_thickness, sill_mm.mm, brick_material)
      elsif opening.fetch('architrave_sides', 'both') == 'both' && parameters.fetch('external_architrave_rule_mm', 0).to_f > 0
        add_external_trim(window,opening,e0,direction,finish_normal,sill_mm.mm,opening_length,opening_height)
      end
      if (parameters.fetch('brick_sill_rule', false) || parameters['construction_type'] == 'masonry') && window_type != 'square_set'
        add_masonry_lintel(window, model, opening, e0, e1, finish_normal, direction, (sill_mm + height_mm).mm, Catalogue.material(model, 'SB Galvanised masonry lintel', [148, 153, 156]))
      end
      window.set_attribute(DICTIONARY, 'kind', 'window')
      link_opening_to_wall(window,wall)
      window.set_attribute(DICTIONARY, 'width_mm', width_mm)
      window.set_attribute(DICTIONARY, 'height_mm', height_mm)
      window.set_attribute(DICTIONARY, 'sill_mm', sill_mm)
      window.set_attribute(DICTIONARY, 'wall_profile', profile_name)
      window.set_attribute(DICTIONARY, 'opening_anchor', 'external_finish_face')
      window.set_attribute(DICTIONARY, 'external_trim_mm', parameters.fetch('external_architrave_rule_mm', 0))
      window.set_attribute(DICTIONARY, 'glass_bottom_mm', glass_bottom.to_mm)
      window.set_attribute(DICTIONARY, 'glass_top_mm', glass_top.to_mm)
      window.set_attribute(DICTIONARY, 'brick_sill_fall_mm', parameters.fetch('brick_sill_rule', false) ? 15 : 0)
      window.set_attribute(DICTIONARY, 'window_spec_json', opening.to_json)
      localise_opening_container(window,wall,segment_index)
      OpeningPlanLabels.sync_source(window, opening, model) if defined?(OpeningPlanLabels)
      window
    end

    # First SBG door family: a parametric external hinged entry door.  It uses
    # the same host-wall opening contract as a window, so the wall cut,
    # jack/king studs, head trimmer and header regenerate together.
    def insert_door(model, wall, width_mm, height_mm, sill_mm = 0, segment_index: 0, offset_mm: nil, options: {})
      raise ArgumentError, 'Select one SBG wall first.' unless wall && wall.get_attribute(DICTIONARY, 'kind') == 'wall'
      skip_wall_rebuild = options[:skip_wall_rebuild] || options['skip_wall_rebuild']
      options = options.reject { |key, _value| key.to_s == 'skip_wall_rebuild' }
      points = wall_points_local(wall)
      raise ArgumentError, 'Invalid wall segment.' unless segment_index.between?(0, points.length - 2)
      parameters = SegmentWalls.parameters(wall,segment_index)
      profile_name = parameters['profile_name']
      profile = WallAssembly.profile(parameters,Catalogue.walls.fetch(profile_name))
      rules = Catalogue.opening_rules
      sign = wall.get_attribute(DICTIONARY, 'external_side') == 'Left' ? 1.0 : -1.0
      exterior_path = SegmentWalls.path_local(wall,:outer)
      length = exterior_path[segment_index].distance(exterior_path[segment_index + 1]).to_mm
      offset_mm ||= (length - width_mm.to_f) / 2.0
      if offset_mm.to_f < 0 || offset_mm.to_f + width_mm.to_f > length
        # Existing doors may grow when their family changes (for example an
        # external leaf becoming an internal framed opening). Keep new door
        # placement strict, but move an edited door only as far as required to
        # retain the larger opening inside its current host segment.
        editing_existing = options.keys.any? { |key| key.to_s == 'id' }
        spare=length-width_mm.to_f
        if editing_existing && spare>0.2
          clearance=[parameters.fetch('opening_bearing_mm',45).to_f,spare/2.0].min
          offset_mm = [[offset_mm.to_f, clearance].max, spare-clearance].min
        else
          raise ArgumentError, 'Door opening does not fit this wall segment.'
        end
      end
      defaults = {
        'id' => "door-#{Time.now.to_f}", 'kind' => 'door', 'segment_index' => segment_index,
        'offset_mm' => offset_mm, 'width_mm' => width_mm, 'height_mm' => height_mm, 'sill_mm' => sill_mm,
        'door_class' => 'external', 'door_type' => 'external_hinged', 'label' => 'D1', 'range' => 'residential',
        'frame_type' => 'timber_jamb', 'jamb_material' => 'Primed timber jamb', 'frame_finish' => 'Ultra Silver Gloss', 'frame_width_mm' => 50,
        'leaf_thickness_mm' => 40, 'leaf_finish' => 'SB External entry door panel', 'opening_direction' => 'left',
        'swing_position' => 'inside_left',
        'hardware_set' => 'External entry set — lever + deadlock', 'include_door_stop' => true,
        'header_height_mm' => sill_mm.to_f + height_mm.to_f, 'header_depth_mm' => parameters.fetch('header_depth_mm', 140),
        'header_thickness_mm' => parameters.fetch('header_thickness_mm', 35), 'header_bearing_mm' => parameters.fetch('opening_bearing_mm', 45),
        'has_lintel' => opening_lintel_default(parameters, parameters.fetch('brick_sill_rule', false)), 'lintel_bearing_mm' => rules[:masonry_lintel_bearing_mm],
        'lintel_height_mm' => parameters.fetch('masonry_lintel_height_mm', rules[:masonry_lintel_height_mm]),
        'lintel_leg_mm' => parameters.fetch('masonry_lintel_leg_mm', rules[:masonry_lintel_leg_mm]),
        'lintel_thickness_mm' => rules[:masonry_lintel_thickness_mm], 'lintel_recess_mm' => parameters.fetch('masonry_lintel_recess_mm', rules[:masonry_lintel_recess_mm]),
        'lintel_face_setback_mm' => parameters.fetch('external_finish_mm', 0).to_f + parameters.fetch('masonry_lintel_recess_mm', rules[:masonry_lintel_recess_mm]).to_f,
        'architrave_sides' => parameters.fetch('external_architrave_rule_mm', 0).to_f > 0 ? 'both' : 'internal', 'internal_architrave_width_mm' => 70, 'internal_architrave_thickness_mm' => 18,
        'anchor' => 'external_finish_face', 'opening_rule_set' => rules[:rule_set], 'jamb_layout' => rules[:jamb_layout]
      }
      opening = defaults.merge(options.transform_keys(&:to_s))
      opening.merge!('kind' => 'door', 'segment_index' => segment_index, 'offset_mm' => offset_mm,
        'width_mm' => width_mm, 'height_mm' => height_mm, 'sill_mm' => sill_mm,
        'header_height_mm' => sill_mm.to_f + height_mm.to_f)
      validate_opening!(wall, opening, length)
      door_family = Catalogue::DOOR_FAMILY_LIBRARY.fetch(opening['door_type'])
      opening['door_class'] = door_family[:class]
      opening['hardware_set'] = door_family[:hardware] if !options.transform_keys(&:to_s).key?('hardware_set') && door_family[:hardware]
      opening['operation'] = door_family[:operation]
      opening['leaf_count'] = door_family[:leaves]
      if door_family[:class]=='Internal Doors' && door_family[:operation]!='none'
        opening['architrave_sides']='both'
        opening['leaf_width_mm']=width_mm.to_f-2*opening['frame_width_mm'].to_f if %w[internal_hinged cavity].include?(opening['door_type'])
      end
      if opening['door_type']=='cavity'
        travel=width_mm.to_f-2*opening['frame_width_mm'].to_f
        left=opening.fetch('opening_direction','left')=='left'
        unless opening['continuous_pocket_fit']
          raise 'Not enough wall length for the cavity pocket' if left ? offset_mm.to_f<travel+90 : offset_mm.to_f+width_mm.to_f+travel+90>length
        end
      end
      if door_family[:operation]=='sliding'
        opening['leaf_count']=Integer(opening.fetch('panel_count',door_family[:leaves]))
        raise ArgumentError,'Choose 2 to 6 panels for an external sliding door.' if door_family[:class]=='External Doors' && !opening['leaf_count'].between?(2,6)
      end
      DoorLights.dimensions(opening,width_mm.to_f.mm,height_mm.to_f.mm,opening['frame_width_mm'].to_f.mm)
      unless skip_wall_rebuild
        openings = wall_openings(wall)
        openings << opening
        wall.set_attribute(DICTIONARY, 'openings_json', openings.to_json)
        rebuild_wall(model, wall)
      end

      ratio0 = offset_mm.to_f / length
      ratio1 = (offset_mm.to_f + width_mm.to_f) / length
      e0 = point_between(exterior_path[segment_index], exterior_path[segment_index + 1], ratio0)
      e1 = point_between(exterior_path[segment_index], exterior_path[segment_index + 1], ratio1)
      direction = (e1 - e0).normalize
      left_normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      outward = vector_scale(left_normal, sign)
      inward = outward.reverse
      # A timber jamb begins at the inside face of the exterior finish (behind
      # brick veneer), then runs back to the internal lining. This keeps the
      # leaf recessed from the brick face and preserves a solid brick reveal.
      exterior_finish = (WallAssembly.depth(parameters,:finish) || parameters.fetch('external_finish_mm', 0).to_f).mm
      frame_outer_a = e0.offset(inward, exterior_finish + opening.fetch('recess_mm', 0).to_f.mm)
      lining_face_a = e0.offset(inward, profile[:thickness])
      frame_inner_a = parameters['layer_stack'] && parameters['construction_type']!='masonry' ? e0.offset(inward,WallAssembly.depth(parameters,:lining_inner).mm) : lining_face_a
      frame_depth = vector_scale(inward, (frame_inner_a - frame_outer_a).dot(inward))
      frame_width = opening['frame_width_mm'].to_f.mm
      opening_length = e0.distance(e1)
      opening_height = height_mm.to_f.mm
      raise ArgumentError, 'Door frame width is too large for this opening.' if frame_width * 2 >= opening_length || frame_width * 2 >= opening_height

      door = model.entities.add_group
      door.transformation=wall.transformation
      door.name = "SB Door - #{opening['door_type'].tr('_', ' ').split.map(&:capitalize).join(' ')}"
      TagStandard.container(door)
      if door_family[:operation]=='none'
        plaster=Catalogue.material(model,'SB Square-set plaster reveal',[236,236,232])
        reveal=door.entities.add_group;reveal.name='Square-set plaster reveals — no timber jamb';reveal.layer=model.layers['SB_WALL_INTERNAL_LINING'] || model.layers.add('SB_WALL_INTERNAL_LINING')
        depth=vector_scale(inward,profile[:thickness]);thin=10.mm
        [[0,thin,0,opening_height],[opening_length-thin,opening_length,0,opening_height],[thin,opening_length-thin,opening_height-thin,opening_height]].each{|a,b,z0,z1|add_rect_prism(reveal.entities,e0.offset(direction,a),e0.offset(direction,b),depth,sill_mm.mm+z0,sill_mm.mm+z1,plaster)}
        opening['architrave_sides']='none';opening['frame_type']='plaster_reveal'
        door.set_attribute(DICTIONARY,'kind','door');link_opening_to_wall(door,wall);door.set_attribute(DICTIONARY,'door_spec_json',opening.to_json)
        localise_opening_container(door,wall,segment_index)
        OpeningPlanLabels.sync_source(door, opening, model) if defined?(OpeningPlanLabels)
        return door
      end
      jamb_material = opening.fetch('frame_type', 'timber_jamb') == 'aluminium_frame' ? Catalogue.door_jamb_material(model, 'Aluminium door frame') : Catalogue.door_jamb_material(model, opening.fetch('jamb_material', 'Primed timber jamb'))
      jamb_material = OpeningColours.material(model,opening,opening.fetch('frame_type','timber_jamb')=='aluminium_frame' ? 'frame' : 'jamb',jamb_material)
      frames = door.entities.add_group
      frames.name = opening.fetch('frame_type', 'timber_jamb') == 'aluminium_frame' ? 'SB Door frame — aluminium' : 'SB Door jamb — timber'
      frames.layer = model.layers['SB_DOOR_JAMBS'] || model.layers.add('SB_DOOR_JAMBS')
      frames.set_attribute(DICTIONARY, 'role', 'door_jamb')
      frames.set_attribute(DICTIONARY, 'jamb_material', opening.fetch('jamb_material', 'Primed timber jamb'))
      [[0, 0, frame_width, opening_height], [opening_length - frame_width, 0, opening_length, opening_height], [0, opening_height - frame_width, opening_length, opening_height]].each do |x0, z0, x1, z1|
        pocket_side=opening['door_type']=='cavity' && z0==0 && (opening.fetch('opening_direction','left')=='left' ? x0==0 : x1==opening_length)
        if pocket_side
          [frame_outer_a,frame_inner_a.offset(outward,27.mm)].each{|a|add_rect_prism(frames.entities,a.offset(direction,x0),a.offset(direction,x1),vector_scale(inward,27.mm),sill_mm.mm+z0,sill_mm.mm+z1,jamb_material)}
          next
        end
        add_rect_prism(frames.entities, frame_outer_a.offset(direction, x0), frame_outer_a.offset(direction, x1), frame_depth, sill_mm.mm + z0, sill_mm.mm + z1, jamb_material)
      end
      jamb_stop = frames.entities.add_group
      light_left,light_right,light_top=DoorLights.build(door,model,opening,frame_outer_a,direction,frame_depth,sill_mm.mm,opening_length,opening_height,frame_width,jamb_material)
      leaf_length=opening_length-light_left-light_right
      leaf_height=opening_height-light_top
      jamb_stop.name = 'SB Door jamb stop'
      jamb_stop.set_attribute(DICTIONARY, 'role', 'jamb_stop')
      stop_depth = vector_scale(outward, 18.mm)
      # The leaf, stop and hardware move as one handed assembly. An inward
      # opening closes against the inside jamb stop; an outward opening flips
      # to the exterior jamb stop instead of merely moving a plan arc.
      swings_inside = opening.fetch('swing_position', 'inside_left').start_with?('inside')
      stop_origin = swings_inside ? frame_inner_a.offset(outward, 5.mm) : frame_outer_a.offset(inward, 5.mm)
      stop_origin=stop_origin.offset(direction,light_left)
      add_rect_prism(jamb_stop.entities, stop_origin, stop_origin.offset(direction, 18.mm), stop_depth, sill_mm.mm + frame_width, sill_mm.mm + leaf_height - frame_width, jamb_material)
      add_rect_prism(jamb_stop.entities, stop_origin.offset(direction, leaf_length - 18.mm), stop_origin.offset(direction, leaf_length), stop_depth, sill_mm.mm + frame_width, sill_mm.mm + leaf_height - frame_width, jamb_material)
      add_rect_prism(jamb_stop.entities, stop_origin.offset(direction, frame_width), stop_origin.offset(direction, leaf_length - frame_width), stop_depth, sill_mm.mm + leaf_height - 18.mm, sill_mm.mm + leaf_height, jamb_material)

      # Place the closed leaf against the selected jamb stop. This makes a
      # hand change move the physical leaf and its hardware, not just a symbol.
      leaf_inner_a = swings_inside ? stop_origin : frame_outer_a.offset(inward, 5.mm).offset(direction,light_left)
      if opening['door_type']=='cavity'
        frames.entities.erase_entities(jamb_stop)
        leaf_centre=parameters['layer_stack'] ? (WallAssembly.depth(parameters,:frame_outer)+parameters['stud_depth_mm'].to_f/2).mm : profile[:thickness]/2
        leaf_inner_a=e0.offset(inward,leaf_centre+opening['leaf_thickness_mm'].to_f.mm/2)
      end
      leaf_depth = vector_scale(outward, opening.fetch('leaf_thickness_mm', 40).to_f.mm)
      leaf_material = if door_family[:operation].start_with?('garage_')
                        Catalogue.material(model, opening.fetch('garage_finish', 'SB Garage silver finish'), [180,185,190])
                      else
                        Catalogue.material(model, opening.fetch('leaf_finish', 'SB External entry door panel'), [102,84,68])
                      end
      leaf_material=OpeningColours.material(model,opening,door_family[:operation].start_with?('garage_') ? 'garage' : 'leaf',leaf_material)
      add_door_leaf_assembly(door, model, opening, leaf_inner_a, direction, outward, leaf_depth, sill_mm.mm, leaf_length, leaf_height, frame_width, leaf_material)

      add_door_hardware(door, model, opening, leaf_inner_a, direction, inward, sill_mm.mm, leaf_length, leaf_height, frame_width) unless door_family[:operation] == 'none'
      add_door_swing_indicator(door, model, opening, leaf_inner_a, direction, inward, sill_mm.mm, leaf_length, frame_width) if %w[hinged pivot].include?(door_family[:operation])

      add_door_architrave(door.entities, opening, lining_face_a, direction, inward, sill_mm.mm, opening_length, opening_height) unless door_family[:operation] == 'none' || door_family[:operation].start_with?('garage_')
      if door_family[:class]=='Internal Doors' && opening['architrave_sides']=='both'
        unless OpeningTrims.build(door.entities,opening,'external',e0,direction,outward,sill_mm.mm,opening_length,opening_height,door:true)
          add_door_architrave(door.entities,opening,e0,direction,outward,sill_mm.mm,opening_length,opening_height)
        end
      elsif parameters.fetch('external_architrave_rule_mm',0).to_f>0 && opening.fetch('architrave_sides','internal')=='both' && door_family[:operation]!='none'
        add_external_trim(door,opening,e0,direction,outward,sill_mm.mm,opening_length,opening_height,door:true)
      end
      add_masonry_lintel(door, model, opening, e0, e1, outward, direction, (sill_mm + height_mm).mm, Catalogue.material(model, 'SB Galvanised masonry lintel', [148, 153, 156])) if opening.fetch('has_lintel', false)
      door.set_attribute(DICTIONARY, 'kind', 'door')
      link_opening_to_wall(door,wall)
      door.set_attribute(DICTIONARY, 'door_spec_json', opening.to_json)
      InteractionUpgrade.prepare(model,door)
      localise_opening_container(door,wall,segment_index)
      OpeningPlanLabels.sync_source(door, opening, model) if defined?(OpeningPlanLabels)
      door
    end

    # SBG-owned parametric leaf generator. It gives every door family a
    # distinct, editable panel arrangement while sharing one wall-opening
    # contract. Supplier-specific profiles can be added later without
    # changing the door's stored family data.
    def add_door_leaf_assembly(door, model, opening, origin, direction, outward, leaf_depth, sill, length, height, frame_width, material)
      operation = opening.fetch('operation', 'hinged')
      leaves = opening.fetch('leaf_count', 1).to_i
      return if operation == 'none' || leaves <= 0
      leaf = door.entities.add_group
      leaf.name = "SB Door leaf — #{opening['door_type'].tr('_', ' ')}"
      leaf.layer = model.layers['SB_DOOR_LEAVES'] || model.layers.add('SB_DOOR_LEAVES')
      leaf.set_attribute(DICTIONARY, 'role', 'door_leaf')
      leaf.set_attribute(DICTIONARY, 'operation', operation)
      clear_width = length - 2 * frame_width
      clear_height = height - 2 * frame_width
      panel_width = clear_width / leaves
      leaves.times do |index|
        panel = leaf.entities.add_group
        panel.name = "SB Door panel #{index + 1}"
        panel.set_attribute(DICTIONARY, 'role', 'door_panel')
        if operation=='sliding'
          fixed=opening.fetch('opening_direction','left')=='right' ? leaves-1 : 0
          if index!=fixed
            motion=vector_scale(direction,(fixed-index)*panel_width)
            panel.set_attribute(DICTIONARY,'door_open_transform',Geom::Transformation.translation(motion).to_a)
          end
        end
        stagger = case operation
                  when 'sliding' then vector_scale(outward, index * 12.mm)
                  when 'bifold' then vector_scale(outward, (index.odd? ? 8.mm : 0.mm))
                  else Geom::Vector3d.new(0, 0, 0)
                  end
        a = origin.offset(direction, frame_width + index * panel_width).offset(stagger)
        b = origin.offset(direction, frame_width + (index + 1) * panel_width).offset(stagger)
        glazed_family = %w[external_glass_hinged french sliding stacker_sliding bifold].include?(opening['door_type'].to_s)
        if glazed_family
          # Exterior glazed doors are aluminium-and-glass assemblies, not
          # opaque leaf substitutes. Each panel has its own visible perimeter
          # and clear infill; sliding/stacker panels retain their track offset.
          frame_material = OpeningColours.frame(model,opening)
          glass_material = Catalogue.window_glass_material(model, opening.fetch('glass_type', 'Clear Float'))
          stile = 45.mm
          rail = 45.mm
          shallow = vector_scale(outward, 8.mm)
          add_rect_prism(panel.entities, a.offset(direction, stile), b.offset(direction, -stile), shallow, sill + frame_width + rail, sill + frame_width + clear_height - rail, glass_material)
          add_rect_prism(panel.entities, a, a.offset(direction, stile), leaf_depth, sill + frame_width, sill + frame_width + clear_height, frame_material)
          add_rect_prism(panel.entities, b.offset(direction, -stile), b, leaf_depth, sill + frame_width, sill + frame_width + clear_height, frame_material)
          add_rect_prism(panel.entities, a.offset(direction, stile), b.offset(direction, -stile), leaf_depth, sill + frame_width, sill + frame_width + rail, frame_material)
          add_rect_prism(panel.entities, a.offset(direction, stile), b.offset(direction, -stile), leaf_depth, sill + frame_width + clear_height - rail, sill + frame_width + clear_height, frame_material)
        else
          add_rect_prism(panel.entities, a, b, leaf_depth, sill + frame_width, sill + frame_width + clear_height, material)
        end
        if %w[garage_panel garage_roller].include?(operation)
          rail_count = operation == 'garage_roller' ? 12 : 5
          1.upto(rail_count - 1) do |rail|
            z = sill + frame_width + clear_height * rail / rail_count.to_f
            # Panel joints and roller corrugations belong on the exterior
            # face. The interior remains a clean garage-side panel.
            exterior_a = a.offset(leaf_depth)
            exterior_b = b.offset(leaf_depth)
            add_rect_prism(panel.entities, exterior_a, exterior_b, vector_scale(outward, 2.mm), z - 2.mm, z + 2.mm, Catalogue.material(model, 'SB Garage door panel joint', [74, 77, 79]))
          end
        elsif operation == 'garage_tilt'
          add_window_vertical_divider(panel.entities, a, direction, vector_scale(outward, 2.mm), sill + frame_width, panel_width / 2.0, 8.mm, clear_height, Catalogue.material(model, 'SB Garage door brace', [74, 77, 79]))
        end
      end
      leaf
    end

    def add_door_architrave(entities, opening, lining_face_a, direction, depth, sill, length, height)
      return unless %w[internal both].include?(opening.fetch('architrave_sides', 'internal'))
      return if OpeningTrims.build(entities,opening,'internal',lining_face_a,direction,depth,sill,length,height,door:true)
      architraves = entities.add_group
      architraves.name = 'SB Door architraves'
      architraves.layer = Sketchup.active_model.layers['SB_DOOR_ARCHITRAVES'] || Sketchup.active_model.layers.add('SB_DOOR_ARCHITRAVES')
      architraves.set_attribute(DICTIONARY, 'role', 'internal_door_architraves')
      width = opening.fetch('internal_architrave_width_mm', 70).to_f.mm
      thickness = opening.fetch('internal_architrave_thickness_mm', 18).to_f.mm
      material = Catalogue.material(Sketchup.active_model, 'SB Internal door architrave', [242, 242, 238])
      projection = vector_scale(depth.normalize, thickness)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, -width), lining_face_a, projection, sill, sill + height + width, material)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, length), lining_face_a.offset(direction, length + width), projection, sill, sill + height + width, material)
      add_rect_prism(architraves.entities, lining_face_a.offset(direction, -width), lining_face_a.offset(direction, length + width), projection, sill + height, sill + height + width, material)
    end

    def add_door_hardware(door, model, opening, origin, direction, room_direction, sill, length, height, frame_width)
      return if DoorHardware.build(door,model,opening,origin,direction,room_direction,sill,length,height,frame_width)
      set_name = opening.fetch('hardware_set', 'External entry set — lever + deadlock')
      contract = Catalogue.door_hardware_set(set_name)
      hardware = door.entities.add_group
      hardware.name = "SB Door hardware — #{set_name}"
      hardware.layer = model.layers['SB_DOOR_HARDWARE'] || model.layers.add('SB_DOOR_HARDWARE')
      hardware.set_attribute(DICTIONARY, 'role', 'door_hardware')
      hardware.set_attribute(DICTIONARY, 'hardware_set', set_name)
      material = Catalogue.material(model, 'SB Door hardware', [78, 82, 84])
      if opening.fetch('operation', '').start_with?('garage_')
        # Keep the panel-lift's drive contract as data until the SBG motor and
        # track assembly is built properly. A guessed box-and-track model is
        # worse than no visible mechanism in a construction model.
        GarageHardware.build(hardware, model, opening, origin, direction, room_direction, sill, length, height)
        hardware.set_attribute(DICTIONARY, 'garage_drive_required', false)
        hardware.set_attribute(DICTIONARY, 'supplier_detail_review_required', true)
        return hardware
      end
      handle_x = opening.fetch('opening_direction', 'left') == 'left' ? length - frame_width - 65.mm : frame_width + 65.mm
      handle = hardware.entities.add_group
      handle.name = contract[:handle] == 'pull' ? 'SB Pull handle' : 'SB Lever handle'
      handle.set_attribute(DICTIONARY, 'role', contract[:handle])
      handle_start = origin.offset(direction, handle_x).offset(room_direction, 3.mm)
      handle_height = contract[:handle] == 'pull' ? 350.mm : 160.mm
      add_rect_prism(handle.entities, handle_start.offset(direction, -8.mm), handle_start.offset(direction, 8.mm), vector_scale(room_direction, 25.mm), sill + 1000.mm, sill + 1000.mm + handle_height, material)
      if contract[:deadlock]
        deadlock = hardware.entities.add_group
        deadlock.name = 'SB Deadlock'
        deadlock.set_attribute(DICTIONARY, 'role', 'deadlock')
        lock_start = origin.offset(direction, handle_x).offset(room_direction, 3.mm)
        add_rect_prism(deadlock.entities, lock_start.offset(direction, -18.mm), lock_start.offset(direction, 18.mm), vector_scale(room_direction, 12.mm), sill + 1500.mm, sill + 1536.mm, material)
      end
      # External entry doors need a visible exterior lever and deadlock as
      # well as their internal hardware. Hinges remain on the room side.
      if opening['door_class'] == 'External Doors' && %w[hinged pivot].include?(opening.fetch('operation', ''))
        exterior = room_direction.reverse
        exterior_hardware = hardware.entities.add_group
        exterior_hardware.name = 'SB External lever and deadlock'
        exterior_hardware.set_attribute(DICTIONARY, 'role', 'external_door_hardware')
        # origin is the interior leaf plane. Step past the leaf thickness
        # before adding exterior hardware; otherwise it is buried in the leaf.
        exterior_start = origin.offset(direction, handle_x).offset(exterior, opening.fetch('leaf_thickness_mm', 40).to_f.mm + 3.mm)
        exterior_handle_height = set_name == 'Modern entry pull and deadlock' ? 350.mm : 160.mm
        add_rect_prism(exterior_hardware.entities, exterior_start.offset(direction, -8.mm), exterior_start.offset(direction, 8.mm), vector_scale(exterior, 25.mm), sill + 1000.mm, sill + 1000.mm + exterior_handle_height, material)
        if contract[:deadlock]
          add_rect_prism(exterior_hardware.entities, exterior_start.offset(direction, -18.mm), exterior_start.offset(direction, 18.mm), vector_scale(exterior, 12.mm), sill + 1500.mm, sill + 1536.mm, material)
        end
      end
      hinge_x = opening.fetch('opening_direction', 'left') == 'left' ? frame_width + 12.mm : length - frame_width - 12.mm
      contract[:hinges].to_i.times do |index|
        hinge = hardware.entities.add_group
        hinge.name = "SB Hinge #{index + 1}"
        hinge.set_attribute(DICTIONARY, 'role', 'hinge')
        z = sill + 320.mm + index * ((height - 640.mm) / [contract[:hinges].to_i - 1, 1].max)
        hinge_start = origin.offset(direction, hinge_x)
        add_rect_prism(hinge.entities, hinge_start.offset(direction, -14.mm), hinge_start.offset(direction, 14.mm), vector_scale(room_direction, 12.mm), z, z + 90.mm, material)
      end
      if contract[:weather_seal]
        seal = hardware.entities.add_group
        seal.name = 'SB Door weather seal'
        seal.set_attribute(DICTIONARY, 'role', 'weather_seal')
        add_rect_prism(seal.entities, origin.offset(direction, frame_width), origin.offset(direction, length - frame_width), vector_scale(room_direction, 8.mm), sill + 3.mm, sill + 11.mm, Catalogue.material(model, 'SB Door weather seal', [55, 60, 62]))
      end
      return unless opening.fetch('include_door_stop', contract[:door_stop])
      stopper = door.entities.add_group
      stopper.name = 'SB Door stop'
      stopper.layer = model.layers['SB_DOOR_STOPS'] || model.layers.add('SB_DOOR_STOPS')
      stopper.set_attribute(DICTIONARY, 'role', 'door_stop')
      stop_x = opening.fetch('opening_direction', 'left') == 'left' ? length - 180.mm : 180.mm
      stop_start = origin.offset(direction, stop_x).offset(room_direction, 20.mm)
      add_rect_prism(stopper.entities, stop_start.offset(direction, -20.mm), stop_start.offset(direction, 20.mm), vector_scale(room_direction, 20.mm), sill, sill + 28.mm, material)
    end

    # Plan-view swing cue. This is the same four-state contract used by the
    # future interaction tool: in/out x left/right. The arc is deliberately a
    # thin floor line, never door hardware or a surface floating in the wall.
    def add_door_swing_indicator(door, model, opening, origin, direction, room_direction, sill, length, frame_width)
      state = opening.fetch('swing_position', "inside_#{opening.fetch('opening_direction', 'left')}")
      return unless %w[inside_left inside_right outside_left outside_right].include?(state)
      swing = door.entities.add_group
      swing.name = 'SB Door swing — click cycle ready'
      swing.layer = model.layers['SB_DOOR_SWING'] || model.layers.add('SB_DOOR_SWING')
      swing.set_attribute(DICTIONARY, 'role', 'door_swing_indicator')
      swing.set_attribute(DICTIONARY, 'swing_position', state)
      swing.set_attribute(DICTIONARY, 'swing_cycle', %w[inside_left inside_right outside_left outside_right].to_json)
      left_hinge = state.end_with?('left')
      inside = state.start_with?('inside')
      hinge = left_hinge ? origin.offset(direction, frame_width) : origin.offset(direction, length - frame_width)
      xaxis = left_hinge ? direction : direction.reverse
      # xaxis × normal determines the arc's opening side. Select the normal
      # so it swings into the room for inside states and away for outside.
      desired = inside ? room_direction : room_direction.reverse
      normal = xaxis.cross(desired).normalize
      radius = length - 2 * frame_width
      centre = hinge.offset(Z_AXIS, sill + 2.mm)
      edges = swing.entities.add_arc(centre, xaxis, normal, radius, 0, 90.degrees, 12)
      edges.each { |edge| edge.material = Catalogue.material(model, 'SB Door swing line', [40, 43, 45]); edge.soft = false; edge.smooth = false }
      # Complete the conventional plan swing symbol: the arc returns to the
      # hinge/door line rather than floating as an isolated curve.
      return_point = edges.last.end
      return_edge = swing.entities.add_line(centre, return_point)
      return_edge.material = Catalogue.material(model, 'SB Door swing line', [40, 43, 45]) if return_edge
    end

    def create_face_skin(model, kind, profiles, tag_name, downwards: true)
      face = selected_face(model)
      choices = profiles.keys
      selected = UI.inputbox(['Profile'], [choices.first], [choices.join('|')], "Solid Building Group #{kind}")
      return unless selected
      profile = profiles.fetch(selected.first)
      group = model.entities.add_group
      group.name = "SB #{kind} - #{selected.first}"
      group.layer = model.layers[tag_name] || model.layers.add(tag_name)
      copied = face.vertices.map(&:position)
      top = group.entities.add_face(copied)
      top.pushpull(downwards ? -profile[:thickness] : profile[:thickness])
      top.material = Catalogue.material(model, "SB #{kind}", profile[:material])
      group.set_attribute(DICTIONARY, 'kind', kind.downcase)
      group.set_attribute(DICTIONARY, 'profile', selected.first)
      group.set_attribute(DICTIONARY, 'thickness_mm', profile[:thickness].to_mm)
      group
    end

    # SBG-owned bearer/joist floor assembly. It uses the selected plan face
    # as the finished-floor boundary, with individual floor sheet, joist and
    # bearer groups so framing scenes and takeoff can address them separately.
    def create_bearer_joist_floor(model)
      face = selected_face(model)
      choices = Catalogue.floor_families.select { |_id, item| item[:build] == 'bearer_joist' }
      input = MeasurementUnits.inputbox(['Floor family', 'Joist direction', 'Joist spacing (mm)', 'Bearer spacing (mm)'], [choices.keys.first, 'X', 450, 1800], [choices.keys.join('|'), 'X|Y', '', ''], 'Solid Building Group bearer and joist floor', lengths: [2,3])
      return unless input
      family = choices.fetch(input[0])
      raise ArgumentError, 'Joist and bearer spacing must be positive finite dimensions.' unless input[2..3].all? { |v| Float(v).finite? && Float(v) > 0 }
      box = face.bounds
      raise ArgumentError, 'Bearer/joist floor currently requires a rectangular plan face.' unless face.vertices.length == 4
      raise ArgumentError, 'This floor prototype requires a horizontal rectangle aligned with the model axes.' unless face.normal.parallel?(Z_AXIS) && face.edges.all? { |edge| edge.line[1].parallel?(X_AXIS) || edge.line[1].parallel?(Y_AXIS) }
      group = model.entities.add_group
      group.name = "SB Floor - #{family[:label]}"
      TagStandard.container(group)
      group.set_attribute(DICTIONARY, 'kind', 'floor')
      group.set_attribute(DICTIONARY, 'family_id', input[0])
      group.set_attribute(DICTIONARY, 'joist_direction', input[1])
      group.set_attribute(DICTIONARY, 'joist_spacing_mm', input[2].to_f)
      group.set_attribute(DICTIONARY, 'bearer_spacing_mm', input[3].to_f)
      group.set_attribute(DICTIONARY, 'requires_engineering_review', true)
      sheet = group.entities.add_group
      sheet.name = 'SB Floor sheeting'
      sheet.layer = model.layers['SB_FLOOR_SHEETING'] || model.layers.add('SB_FLOOR_SHEETING')
      top = sheet.entities.add_face(face.vertices.map(&:position))
      top.pushpull(-19.mm)
      top.material = Catalogue.material(model, 'SB Structural flooring', [194, 174, 132])
      joists = group.entities.add_group
      joists.name = 'SB Floor joists'
      joists.layer = model.layers['SB_FLOOR_JOISTS'] || model.layers.add('SB_FLOOR_JOISTS')
      bearers = group.entities.add_group
      bearers.name = 'SB Floor bearers'
      bearers.layer = model.layers['SB_FLOOR_BEARERS'] || model.layers.add('SB_FLOOR_BEARERS')
      timber = Catalogue.material(model, 'SB Timber floor framing', [181, 142, 92])
      x0, x1, y0, y1, z = box.min.x, box.max.x, box.min.y, box.max.y, box.min.z
      joist_x = input[1] == 'X'
      span = joist_x ? (y1 - y0) : (x1 - x0)
      joist_spacing = input[2].to_f.mm
      bearer_spacing = input[3].to_f.mm
      position = 0.0
      while position <= span + 0.1.mm
        if joist_x
          a = Geom::Point3d.new(x0, y0 + position, z)
          b = Geom::Point3d.new(x1, y0 + position, z)
          add_rect_prism(joists.entities, a, b, Geom::Vector3d.new(0, 45.mm, 0), -240.mm, 0, timber)
        else
          a = Geom::Point3d.new(x0 + position, y0, z)
          b = Geom::Point3d.new(x0 + position, y1, z)
          add_rect_prism(joists.entities, a, b, Geom::Vector3d.new(45.mm, 0, 0), -240.mm, 0, timber)
        end
        position += joist_spacing
      end
      cross_span = joist_x ? (x1 - x0) : (y1 - y0)
      position = 0.0
      while position <= cross_span + 0.1.mm
        if joist_x
          a = Geom::Point3d.new(x0 + position, y0, z - 240.mm)
          b = Geom::Point3d.new(x0 + position, y1, z - 240.mm)
          add_rect_prism(bearers.entities, a, b, Geom::Vector3d.new(90.mm, 0, 0), -140.mm, 0, timber)
        else
          a = Geom::Point3d.new(x0, y0 + position, z - 240.mm)
          b = Geom::Point3d.new(x1, y0 + position, z - 240.mm)
          add_rect_prism(bearers.entities, a, b, Geom::Vector3d.new(0, 90.mm, 0), -140.mm, 0, timber)
        end
        position += bearer_spacing
      end
      group
    end

    def create_skillion(model)
      face = selected_face(model)
      choices = Catalogue.roofs.keys
      input = UI.inputbox(['Roof profile', 'Fall direction'], [choices.first, 'Positive Y'], [choices.join('|'), 'Positive X|Negative X|Positive Y|Negative Y'], 'Solid Building Group Skillion Roof')
      return unless input
      profile = Catalogue.roofs.fetch(input[0])
      direction = { 'Positive X' => [1, 0], 'Negative X' => [-1, 0], 'Positive Y' => [0, 1], 'Negative Y' => [0, -1] }.fetch(input[1])
      vertices = face.vertices.map(&:position)
      origin = vertices.first
      rise = Math.tan(profile[:pitch].degrees)
      top_points = vertices.map do |point|
        run = (point.x - origin.x) * direction[0] + (point.y - origin.y) * direction[1]
        Geom::Point3d.new(point.x, point.y, point.z + run * rise)
      end
      group = model.entities.add_group
      group.name = "SB Roof - #{input[0]}"
      TagStandard.container(group)
      roof = group.entities.add_face(top_points)
      roof.pushpull(-35.mm)
      roof.material = Catalogue.material(model, 'SB Colorbond Monument', profile[:material])
      group.set_attribute(DICTIONARY, 'kind', 'skillion_roof')
      group.set_attribute(DICTIONARY, 'profile', input[0])
      group.set_attribute(DICTIONARY, 'pitch_degrees', profile[:pitch])
      group.set_attribute(DICTIONARY, 'fall_direction', input[1])
      group
    end

    # SBG-owned gable roof: two separately tagged roof planes beneath one
    # editable parent. This is deliberately independent of any third-party
    # roof component and provides the same pitch/direction data to AI,
    # documentation scenes and takeoff.
    def create_gable_roof(model)
      face = selected_face(model)
      raise ArgumentError, 'Gable roof currently requires a rectangular plan face.' unless face.vertices.length == 4
      input = UI.inputbox(['Roof pitch (degrees)', 'Ridge direction'], [22.5, 'X axis'], ['', 'X axis|Y axis'], 'Solid Building Group gable roof')
      return unless input
      pitch = input[0].to_f
      box = face.bounds
      x0, x1, y0, y1, z = box.min.x, box.max.x, box.min.y, box.max.y, box.min.z
      ridge_x = (x0 + x1) / 2.0
      ridge_y = (y0 + y1) / 2.0
      run = input[1] == 'X axis' ? (y1 - y0) / 2.0 : (x1 - x0) / 2.0
      rise = run * Math.tan(pitch.degrees)
      group = model.entities.add_group
      group.name = "SB Roof - Gable #{pitch}deg"
      TagStandard.container(group)
      group.set_attribute(DICTIONARY, 'kind', 'gable_roof')
      group.set_attribute(DICTIONARY, 'family_id', 'gable')
      group.set_attribute(DICTIONARY, 'pitch_degrees', pitch)
      group.set_attribute(DICTIONARY, 'ridge_direction', input[1])
      group.set_attribute(DICTIONARY, 'requires_engineering_review', true)
      material = Catalogue.material(model, 'SB Colorbond Monument', [54, 57, 59])
      planes = if input[1] == 'X axis'
                 [
                   [Geom::Point3d.new(x0,y0,z), Geom::Point3d.new(x1,y0,z), Geom::Point3d.new(x1,ridge_y,z+rise), Geom::Point3d.new(x0,ridge_y,z+rise)],
                   [Geom::Point3d.new(x0,ridge_y,z+rise), Geom::Point3d.new(x1,ridge_y,z+rise), Geom::Point3d.new(x1,y1,z), Geom::Point3d.new(x0,y1,z)]
                 ]
               else
                 [
                   [Geom::Point3d.new(x0,y0,z), Geom::Point3d.new(ridge_x,y0,z+rise), Geom::Point3d.new(ridge_x,y1,z+rise), Geom::Point3d.new(x0,y1,z)],
                   [Geom::Point3d.new(ridge_x,y0,z+rise), Geom::Point3d.new(x1,y0,z), Geom::Point3d.new(x1,y1,z), Geom::Point3d.new(ridge_x,y1,z+rise)]
                 ]
               end
      planes.each_with_index do |points, index|
        plane = group.entities.add_group
        plane.name = "SB Gable roof plane #{index + 1}"
        plane.layer = model.layers['SB_ROOF_PLANES'] || model.layers.add('SB_ROOF_PLANES')
        skin = plane.entities.add_face(points)
        skin.pushpull(-35.mm)
        plane.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
      end
      group
    end

    # Creates an SBG-owned timber, LVL, steel or lintel member from one plan
    # edge. The member is an editable parent, not anonymous raw geometry.
    def create_structural_member(model)
      return StructuralTool.start(:beam)
      edge = model.selection.grep(Sketchup::Edge).first
      raise ArgumentError, 'Select one horizontal member edge first.' unless edge
      raise ArgumentError, 'Structural member edge must be horizontal.' unless (edge.end.position.z - edge.start.position.z).abs < 0.1.mm
      member_families = Catalogue.structural_families.reject { |id, _item| id.end_with?('_post') }
      input = MeasurementUnits.inputbox(['Member family', 'Width (mm)', 'Depth (mm)', 'Base elevation (mm)'], ['timber_beam', 45, 190, 2100], [member_families.keys.join('|'), '', '', ''], 'Solid Building Group structural member', lengths: [1,2,3])
      return unless input
      family = member_families.fetch(input[0])
      width = input[1].to_f.mm
      depth = input[2].to_f.mm
      direction = (edge.end.position - edge.start.position).normalize
      normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      group = model.entities.add_group
      group.name = "SB Structure - #{family[:label]}"
      group.layer = model.layers['SB_STRUCTURE'] || model.layers.add('SB_STRUCTURE')
      group.set_attribute(DICTIONARY, 'kind', 'structural_member')
      group.set_attribute(DICTIONARY, 'family_id', input[0])
      group.set_attribute(DICTIONARY, 'width_mm', input[1].to_f)
      group.set_attribute(DICTIONARY, 'depth_mm', input[2].to_f)
      group.set_attribute(DICTIONARY, 'requires_engineering_review', true)
      material = Catalogue.material(model, "SB Structure — #{family[:label]}", input[0].include?('steel') || input[0] == 'lintel' ? [90, 95, 98] : [181, 142, 92])
      start = edge.start.position.offset(normal, -width / 2.0)
      finish = edge.end.position.offset(normal, -width / 2.0)
      add_rect_prism(group.entities, start, finish, vector_scale(normal, width), input[3].to_f.mm, input[3].to_f.mm + depth, material)
      group
    end

    # Creates a vertical SBG timber or steel post at a selected vertex (or
    # the start of a selected edge). It remains a separate editable support
    # member for structural scenes and quantities.
    def create_structural_post(model)
      return StructuralTool.start(:column)
      vertex = model.selection.grep(Sketchup::Vertex).first
      edge = model.selection.grep(Sketchup::Edge).first
      point = vertex&.position || edge&.start&.position
      raise ArgumentError, 'Select one post location vertex or edge first.' unless point
      post_families = Catalogue.structural_families.select { |id, _item| id.end_with?('_post') }
      input = MeasurementUnits.inputbox(['Post family', 'Size (mm)', 'Height (mm)', 'Base elevation (mm)'], ['timber_post', 90, 2700, 0], [post_families.keys.join('|'), '', '', ''], 'Solid Building Group structural post', lengths: [1,2,3])
      return unless input
      family = post_families.fetch(input[0])
      size = input[1].to_f.mm
      base = input[3].to_f.mm
      group = model.entities.add_group
      group.name = "SB Structure - #{family[:label]}"
      group.layer = model.layers['SB_STRUCTURE'] || model.layers.add('SB_STRUCTURE')
      group.set_attribute(DICTIONARY, 'kind', 'structural_post')
      group.set_attribute(DICTIONARY, 'family_id', input[0])
      group.set_attribute(DICTIONARY, 'size_mm', input[1].to_f)
      group.set_attribute(DICTIONARY, 'height_mm', input[2].to_f)
      group.set_attribute(DICTIONARY, 'requires_engineering_review', true)
      material = Catalogue.material(model, "SB Structure — #{family[:label]}", input[0] == 'steel_post' ? [90, 95, 98] : [181, 142, 92])
      a = Geom::Point3d.new(point.x - size / 2.0, point.y - size / 2.0, point.z)
      b = Geom::Point3d.new(point.x + size / 2.0, point.y - size / 2.0, point.z)
      add_rect_prism(group.entities, a, b, Geom::Vector3d.new(0, size, 0), base, base + input[2].to_f.mm, material)
      group
    end

    # Straight SBG stair assembly from a selected horizontal run edge. Treads
    # and handrail remain separately tagged children for documentation and
    # quantity workflows.
    def create_straight_stair(model)
      return StairTool.start if defined?(StairTool)
      edge = model.selection.grep(Sketchup::Edge).first
      raise ArgumentError, 'Select one stair run edge first.' unless edge
      raise ArgumentError, 'Stair run edge must be horizontal.' unless (edge.end.position.z - edge.start.position.z).abs < 0.1.mm
      input = MeasurementUnits.inputbox(['Stair family', 'Width (mm)', 'Number of risers', 'Riser (mm)', 'Tread (mm)'], ['timber_stair', 1000, 16, 175, 250], [Catalogue.stair_handrail_families.keys.join('|'), '', '', '', ''], 'Solid Building Group straight stair', lengths: [1,3,4])
      return unless input
      family = Catalogue.stair_handrail_families.fetch(input[0])
      direction = (edge.end.position - edge.start.position).normalize
      normal = Geom::Vector3d.new(-direction.y, direction.x, 0).normalize
      width = input[1].to_f.mm
      risers = input[2].to_i
      rise = input[3].to_f.mm
      tread = input[4].to_f.mm
      raise ArgumentError, 'Stair dimensions must be positive.' unless width > 0 && risers > 0 && rise > 0 && tread > 0
      group = model.entities.add_group
      group.name = "SB Stair - #{family[:label]}"
      TagStandard.container(group)
      group.set_attribute(DICTIONARY, 'kind', 'stair')
      group.set_attribute(DICTIONARY, 'family_id', input[0])
      group.set_attribute(DICTIONARY, 'width_mm', input[1].to_f)
      group.set_attribute(DICTIONARY, 'riser_count', risers)
      group.set_attribute(DICTIONARY, 'riser_mm', input[3].to_f)
      group.set_attribute(DICTIONARY, 'tread_mm', input[4].to_f)
      treads = group.entities.add_group
      treads.name = 'SB Stair treads and risers'
      treads.layer = model.layers['SB_STAIR_TREADS'] || model.layers.add('SB_STAIR_TREADS')
      material = Catalogue.material(model, 'SB Timber stair', [181, 142, 92])
      start = edge.start.position.offset(normal, -width / 2.0)
      risers.times do |index|
        a = start.offset(direction, index * tread)
        b = a.offset(normal, width)
        add_rect_prism(treads.entities, a, b, vector_scale(direction, tread), index * rise, (index + 1) * rise, material)
      end
      rail = group.entities.add_group
      rail.name = 'SB Stair handrail'
      rail.layer = model.layers['SB_HANDRAILS'] || model.layers.add('SB_HANDRAILS')
      rail.set_attribute(DICTIONARY, 'role', 'stair_handrail')
      rail_start = start.offset(normal, width).offset(Z_AXIS, rise)
      rail_end = rail_start.offset(direction, risers * tread).offset(Z_AXIS, risers * rise)
      add_rect_prism(rail.entities, rail_start, rail_end, vector_scale(normal, 45.mm), 900.mm, 945.mm, Catalogue.material(model, 'SB Timber handrail', [151, 103, 70]))
      group
    end
  end
end
