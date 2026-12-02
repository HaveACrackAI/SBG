# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  module BuildingContext
    extend self
    D = 'solid_building_group_build'

    def current(model, require_unit: true)
      return nil unless defined?(TraceViewModes) && TraceViewModes.trace_scene?(model.pages.selected_page)
      level_id = model.pages.selected_page.get_attribute(D, 'trace_level_id').to_s
      return nil if level_id.empty?
      unit_id = TraceViewModes.active_unit(model)
      multi = !TraceViewModes.unit_choices(model).empty?
      raise ArgumentError, 'Select an active unit before creating an assembly.' if require_unit && multi && unit_id == 'all'
      {'level_id' => level_id, 'unit_id' => multi && unit_id != 'all' ? unit_id : nil}
    end

    def level(model, record, unit_id = nil)
      unit_id ||= current(model)&.fetch('unit_id', nil)
      height = record.fetch('unit_rl_mm', {})[unit_id.to_s]
      record.merge('rl_mm' => height || record['rl_mm'], 'unit_id' => unit_id)
    end

    def stamp(entity, context)
      return unless context && entity.respond_to?(:set_attribute)
      return if entity.get_attribute(D, 'site_role')
      return unless entity.get_attribute(D, 'kind')
      context.each do |key, value|
        entity.set_attribute(D, key, value) if value && entity.get_attribute(D, key).to_s.empty?
      end
    end

    def matches?(model, entity, spec = {})
      context = current(model, require_unit: false)
      return true unless context && context['unit_id']
      unit = inherited(model, entity)['unit_id'] || spec['unit_id']
      unit == context['unit_id']
    end

    def plan_area_evidence(model, packet, level_id, unit_id = nil)
      areas = Array(packet['plan_areas'])
      return nil if areas.empty?
      unit_id ||= current(model,require_unit:false)&.fetch('unit_id',nil)
      area = areas.find { |item| item['unit_id']==unit_id && item['level_id']==level_id }
      return {} unless area
      image = model.entities.grep(Sketchup::Image).find { |item| item.get_attribute(D,'plan_area_id')==area['id'] }
      return {} unless image && area.dig('plan_evidence','coordinate_system')=='unit_underlay_local_mm'
      frame = Geom::Transformation.axes(image.transformation.origin,image.transformation.xaxis,image.transformation.yaxis,image.transformation.zaxis)
      evidence = JSON.parse(JSON.generate(area['plan_evidence']))
      %w[rooms door_callouts opening_callouts].each do |key|
        Array(evidence[key]).each do |item|
          field = key=='rooms' ? 'centre_mm' : 'anchor_mm'
          point = item[field]
          next unless point.is_a?(Array) && point.length>=2
          mapped = Geom::Point3d.new(point[0].mm,point[1].mm,0).transform(frame)
          item[field] = [mapped.x.to_mm,mapped.y.to_mm]
        end
      end
      evidence
    end

    def inherited(model, entity)
      unit = entity.get_attribute(D, 'unit_id') || entity.get_attribute(D, 'external_envelope_unit_id')
      level = entity.get_attribute(D, 'level_id') || entity.get_attribute(D, 'external_envelope_level_id')
      hosts = [entity.get_attribute(D, 'host_wall_pid'), entity.get_attribute(D, 'host_floor_pid')].compact
      %w[gable_parameters_json compound_parameters_json stair_spec_json ceiling_spec_json slab_spec_json timber_floor_spec zone_spec_json].each do |key|
        raw = entity.get_attribute(D, key)
        next unless raw
        spec = JSON.parse(raw)
        unit ||= spec['unit_id']
        level ||= spec['level_id']
        hosts.concat([spec['host_wall_pid'], spec['host_floor_pid'], *Array(spec['support_wall_pids'])].compact)
      end
      owners = model.entities.select { |item| hosts.include?(item.persistent_id) }.map do |host|
        [host.get_attribute(D, 'unit_id') || host.get_attribute(D, 'external_envelope_unit_id'),
         host.get_attribute(D, 'level_id') || host.get_attribute(D, 'external_envelope_level_id')]
      end
      units = owners.map(&:first).compact.uniq
      levels = owners.map(&:last).compact.uniq
      unit ||= units.first if units.length == 1
      level ||= levels.first if levels.length == 1
      {'unit_id' => unit, 'level_id' => level}
    end
  end
end
