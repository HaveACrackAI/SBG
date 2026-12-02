# frozen_string_literal: true
require_relative 'building_context'

module SolidBuildingGroupBuild
  module StoreyShift
    extend self
    D = BuildingContext::D
    SPECS = %w[zone_spec_json slab_spec_json slab_footprint_spec_json timber_floor_spec ceiling_spec_json].freeze
    HEIGHTS = %w[level_rl_mm top_mm bearing_level sill_level floor_top_mm floor_bottom_mm finished_surface_mm].freeze
    ROOFS = %w[compound_roof gable_roof skillion_roof hipped_roof flat_roof].freeze

    def shifted_roof_spec(spec, delta)
      result = JSON.parse(JSON.generate(spec))
      %w[bearing_level roof_reference_z_mm front_insert_ceiling_level_mm].each do |key|
        result[key] = Float(result[key]) + delta if result.key?(key)
      end
      %w[perimeter_mm wall_footprint_mm].each do |key|
        next unless result[key]
        result[key] = result[key].map { |point| point.length == 3 ? [point[0], point[1], Float(point[2]) + delta] : point }
      end
      if result['origin_mm']
        result['origin_mm'][2] = Float(result['origin_mm'][2]) + delta
      end
      Array(result['front_insert_ceiling_polygons_mm']).each do |polygon|
        polygon['points_mm'] = polygon.fetch('points_mm').map { |x,y,z| z ? [x,y,Float(z)+delta] : [x,y] }
      end
      result
    end

    def floor_depth(spec)
      depth = Float(spec.fetch('joist_depth')) + Float(spec.fetch('sheet'))
      depth += Float(spec.fetch('bearer_depth')) unless spec['type'] == TimberFloor::TYPES.first
      raise ArgumentError, 'Floor depth must be positive and finite.' unless depth.finite? && depth.positive?
      depth
    end

    def floor_owner(model, floor, spec, level_id)
      polygon = spec['outline_mm']
      return nil unless polygon && floor.transformation.identity?
      owners = model.entities.grep(Sketchup::Group).filter_map do |wall|
        next unless wall.get_attribute(D,'kind') == 'wall' && wall.get_attribute(D,'external_envelope_level_id') == level_id
        path = SegmentWalls.path(wall,:frame_outer)
        next unless path.length > 3 && path.first.distance(path.last).to_mm < 0.1
        outline = FloorOutline.validate(path[0...-1].map { |point| [point.x.to_mm,point.y.to_mm] })
        area = FloorOutline.area(polygon).abs
        overlap = FloorOutline.clip(FloorOutline.triangles(polygon),FloorOutline.triangles(outline)).sum { |part| FloorOutline.area(part).abs }
        # Saved outlines round coordinates; allow one part per million of area.
        next unless area > 1 && (area-overlap).abs <= [1.0,area*1.0e-6].max
        BuildingContext.inherited(model,wall)['unit_id']
      end.uniq
      owners.length == 1 ? owners.first : nil
    end

    def prepare(model, floor, previous, proposed)
      delta = floor_depth(proposed) - floor_depth(previous)
      return nil if delta.abs < 0.001 || previous['type'] == TimberFloor::TYPES.last
      context = BuildingContext.inherited(model, floor)
      context['level_id'] ||= previous['level_id']
      context['unit_id'] ||= previous['unit_id']
      units = TraceViewModes.unit_choices(model)
      if !units.empty? && context['unit_id'].to_s.empty?
        context['unit_id'] = floor_owner(model,floor,previous,context['level_id'])
        raise ArgumentError, 'This existing floor has no unambiguous unit link; no geometry was moved.' unless context['unit_id']
      end
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      levels = Array(setup['levels'])
      index = levels.index { |row| row['id'] == context['level_id'] }
      return {'delta'=>delta,'context'=>context,'levels'=>[],'entities'=>[]} if !index && context['level_id'].to_s.empty? && units.empty?
      raise ArgumentError, 'This floor has no linked project level.' unless index
      top = floor.get_attribute(D, 'floor_top_mm').to_f
      stairs = model.entities.grep(Sketchup::Group).select do |entity|
        raw = entity.get_attribute(D, 'stair_spec_json')
        raw && JSON.parse(raw)['host_floor_pid'] == floor.persistent_id
      end
      stairs.each do |stair|
        spec = JSON.parse(stair.get_attribute(D, 'stair_spec_json'))
        required = case spec['workflow']
        when 'trace' then %w[upper_level_id origin_mm up_vector]
        when 'outline' then %w[upper_level_id drawn_outline]
        when nil then %w[direction lower_ffl upper_ffl risers going width]
        else raise ArgumentError, 'This linked stair needs a separate height review; no geometry was moved.'
        end
        if required.any? { |key| !spec.key?(key) }
          raise ArgumentError, 'This linked stair needs a separate height review; no geometry was moved.'
        end
      end
      base = BuildingContext.level(model, levels[index], context['unit_id'])['rl_mm'].to_f
      raise ArgumentError, 'Floor surface is offset from its storey. Review the link before changing depth.' if (top-base).abs > 0.1
      affected = levels.drop(index).map { |row| row['id'] }
      entities = model.entities.select do |entity|
        next false if entity == floor || stairs.include?(entity) || !entity.respond_to?(:transformation)
        assigned = BuildingContext.inherited(model, entity)
        SPECS.each do |key|
          raw = entity.get_attribute(D, key)
          next unless raw
          spec = JSON.parse(raw)
          assigned['level_id'] ||= spec['level_id']
          assigned['unit_id'] ||= spec['unit_id']
        end
        assigned['level_id'] ||= entity.get_attribute(D, 'trace_level_id')
        kind = entity.get_attribute(D, 'kind')
        if kind == 'floor' && assigned['unit_id'].to_s.empty?
          raw = entity.get_attribute(D,'timber_floor_spec')
          assigned['unit_id'] = floor_owner(model,entity,JSON.parse(raw),assigned['level_id']) if raw
        end
        if ROOFS.include?(kind) && assigned['level_id'].to_s.empty? && (!assigned['unit_id'] || assigned['unit_id'] == context['unit_id'])
          raise ArgumentError, 'This roof has no storey link; no geometry was moved.'
        end
        next false unless affected.include?(assigned['level_id'])
        if !units.empty? && assigned['unit_id'].to_s.empty?
          label = entity.respond_to?(:name) ? entity.name : 'Drawing'
          raise ArgumentError, "#{label} has no unit link; no geometry was moved."
        end
        next false if context['unit_id'] && assigned['unit_id'] != context['unit_id']
        if ROOFS.include?(kind) && %w[compound_parameters_json gable_parameters_json parameters_json].none? { |key| entity.get_attribute(D,key) }
          raise ArgumentError, 'This roof has no saved rebuild parameters; no geometry was moved.'
        end
        unless entity.is_a?(Sketchup::Image) || ROOFS.include?(kind) || %w[wall door window zone slab slab_footprint floor ceiling library_component unit_trace_perimeter roof_trace_guides flashing beam column structural_member structural_post].include?(kind)
          label = entity.respond_to?(:name) ? entity.name : 'Assembly'
          raise ArgumentError, "Height adjustment for #{label} is not verified yet; no geometry was moved."
        end
        true
      end
      {'delta' => delta, 'context' => context, 'levels' => affected, 'entities' => entities, 'stairs' => stairs}
    end

    def refit_stairs(model, plan, floor)
      return unless plan
      Array(plan['stairs']).each do |old|
        saved = JSON.parse(old.get_attribute(D, 'stair_spec_json'))
        values = saved.merge(plan['context']).merge('upper_ffl' => floor.get_attribute(D, 'floor_top_mm'),
          'overall_rise' => nil, 'sizing_method' => saved['target_riser_height'] ? 'Target riser height' : 'Riser count')
        replacement = case saved['workflow']
        when 'trace'
          p = StairTraceWorkflow.specification(model, floor, values, saved.fetch('origin_mm'), saved.fetch('up_vector'))
          StairTraceWorkflow.build(model, floor, p, replacing: old)
        when 'outline'
          p = StairTraceWorkflow.fit_outline(model, floor, values, saved.fetch('drawn_outline'))
          StairTraceWorkflow.build(model, floor, p, replacing: old)
        else
          StairTool.insert(model, floor, values, replacing: old)
        end
        replacement.layer = old.layer
        replacement.hidden = old.hidden?
        model.pages.each { |page| page.set_drawingelement_visibility(replacement, page.get_drawingelement_visibility(old)) }
        BuildingContext.stamp(replacement, plan['context'])
        model.entities.erase_entities(old)
      end
    end

    def apply(model, plan)
      return unless plan
      delta = plan.fetch('delta')
      move = Geom::Transformation.translation([0, 0, delta.mm])
      plan.fetch('entities').each do |entity|
        kind = entity.get_attribute(D, 'kind')
        if ROOFS.include?(kind)
          # Roof builders retain local coordinates; update their saved datums as well as geometry.
          t = entity.transformation
          unless (t.zaxis - Geom::Vector3d.new(0,0,1)).length.to_f < 1.0e-6 && (t.xaxis.length.to_f-1.0).abs < 1.0e-6 && (t.yaxis.length.to_f-1.0).abs < 1.0e-6 && t.xaxis.dot(t.yaxis).abs < 1.0e-6
            raise ArgumentError, 'Remove roof scaling or tilt before changing floor depth.'
          end
          entity.entities.transform_entities(t.inverse * move * t, entity.entities.to_a)
          %w[compound_parameters_json gable_parameters_json parameters_json].each do |key|
            raw = entity.get_attribute(D, key)
            entity.set_attribute(D, key, shifted_roof_spec(JSON.parse(raw), delta).to_json) if raw
          end
          raw = entity.get_attribute(D, 'roof_network_json')
          if raw
            network = JSON.parse(raw).transform_values { |segments| segments.map { |points| points.map { |x,y,z| [x,y,Float(z)+delta] } } }
            entity.set_attribute(D, 'roof_network_json', network.to_json)
          end
          value = entity.get_attribute(D, 'ridge_level_mm')
          entity.set_attribute(D, 'ridge_level_mm', Float(value)+delta) if value
        elsif entity.is_a?(Sketchup::Group) && !%w[wall door window library_component flashing beam column structural_member structural_post].include?(kind)
          raise ArgumentError, 'Remove assembly scaling before changing floor depth.' unless entity.transformation.identity?
          entity.entities.transform_entities(move, entity.entities.to_a)
          SPECS.each do |key|
            raw = entity.get_attribute(D, key)
            next unless raw
            spec = JSON.parse(raw)
            HEIGHTS.each { |field| spec[field] = spec[field].to_f + delta if spec.key?(field) }
            if spec['points_mm']
              spec['points_mm'] = spec['points_mm'].map { |point| point.length == 3 ? [point[0], point[1], point[2].to_f + delta] : point }
            end
            if spec['raked_vertices_mm']
              spec['raked_vertices_mm'] = spec['raked_vertices_mm'].map { |x,y,z| [x,y,Float(z)+delta] }
            end
            entity.set_attribute(D, key, JSON.generate(spec))
          end
          HEIGHTS.each do |field|
            value = entity.get_attribute(D, field)
            entity.set_attribute(D, field, value.to_f + delta) unless value.nil?
          end
          raw = entity.get_attribute(D, 'outline_json')
          if raw
            record = JSON.parse(raw)
            if record.is_a?(Hash)
              record['rl_mm'] = record['rl_mm'].to_f + delta
            else
              record = record.map { |x,y,z| [x,y,z.to_f+delta] }
            end
            entity.set_attribute(D, 'outline_json', JSON.generate(record))
          end
        else
          locked = entity.respond_to?(:locked?) && entity.locked?
          entity.locked = false if locked
          entity.transform!(move)
          entity.locked = true if locked
          entity.set_attribute(D, 'container_transform_json', entity.transformation.to_a.to_json) if kind == 'wall'
          %w[start_mm end_mm].each do |key|
            raw = entity.get_attribute(D, key)
            next unless raw.is_a?(String)
            x,y,z = JSON.parse(raw)
            entity.set_attribute(D, key, [x,y,Float(z)+delta].to_json)
          end
        end
      end
      %w[trace_setup_json job_info_json].each do |key|
        raw = model.get_attribute(D, key)
        next unless raw
        data = JSON.parse(raw)
        Array(data['levels']).each do |level|
          next unless plan['levels'].include?(level['id'])
          unit = plan.dig('context', 'unit_id')
          if unit
            level['unit_rl_mm'] ||= {}
            level['unit_rl_mm'][unit] = (level['unit_rl_mm'].fetch(unit, level['rl_mm']).to_f + delta).round(3)
          else
            level['rl_mm'] = (level['rl_mm'].to_f + delta).round(3).to_s
            level['model_height_override'] = true
          end
        end
        model.set_attribute(D, key, JSON.generate(data))
      end
      raw = model.get_attribute(D, 'unit_trace_perimeters_json')
      if raw
        rows = JSON.parse(raw)
        rows.each do |row|
          next unless plan['levels'].include?(row['level_id']) && row['unit_id'] == plan.dig('context','unit_id')
          row['rl_mm'] = row['rl_mm'].to_f + delta
        end
        model.set_attribute(D, 'unit_trace_perimeters_json', JSON.generate(rows))
      end
    end
  end
end
