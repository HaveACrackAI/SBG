# frozen_string_literal: true
require 'json'
module SolidBuildingGroupBuild
  # Optional document evidence never substitutes for verified survey geometry.
  module ManualTracePolicy
    extend self

    def finite?(value)
      !value.nil? && value != '' && Kernel.Float(value).finite?
    rescue ArgumentError, TypeError
      false
    end

    def pending_conversion?(data)
      arch = data.dig('drawing_packets','architectural') || {}
      survey = data.dig('drawing_packets','survey') || {}
      site = arch['site_registration'] || {}
      return false unless data.dig('project','dwelling_mode') == 'single' && !arch['plan_area_registration_required'] && arch.dig('import_engine','id') == 'imperial' && survey.dig('import_engine','id') == 'imperial'
      return false unless site['status'] == 'packet_locked' && survey.dig('terrain_evidence','status') == 'packet_locked' && site['method'] == 'survey_title_polygon_shared_site_frame' && arch.dig('approved_trace_handoff','version').to_i < 2
      terrain = survey['terrain_evidence']
      return false unless terrain['coordinate_system'] == 'survey_sheet_bottom_left_metres' && finite?(site['area_residual_m2']) && finite?(terrain.dig('registration_checks','area_residual_m2'))
      return false unless [['lot_boundary_m',%w[x y]],['terrain_points',%w[x y rl]]].all? do |key, fields|
        points = Array(terrain[key])
        points.length >= 3 && points.all? { |point| point.is_a?(Hash) && fields.all? { |field| finite?(point[field]) } }
      end
      matrix = site['site_to_model_affine']
      return false unless matrix.is_a?(Array) && matrix.length == 6 && matrix.all? { |v| finite?(v) }
      a,b,c,d = matrix.first(4).map(&:to_f)
      return false unless (a*d-b*c-1).abs < 0.000001 && (Math.hypot(a,b)-1).abs < 0.000001 && (Math.hypot(c,d)-1).abs < 0.000001
      levels, areas = Array(arch['levels']), Array(arch['plan_areas'])
      !levels.empty? && areas.length == levels.length && levels.all? do |level|
        matches = areas.select { |area| area['level_id'] == level['id'] }
        next false unless matches.length == 1 && matches[0]['alignment_state'] == 'confirmed'
        alignment = matches[0]['site_alignment'] || {}
        alignment['site_page'] == site['registered_site_page'] && %w[origin_x_mm origin_y_mm rotation_degrees].all? { |k| finite?(alignment[k]) }
      end
    end

    def site_ready?(data)
      packets = data['drawing_packets'] || {}
      arch, survey = packets['architectural'] || {}, packets['survey'] || {}
      return false unless (arch.dig('import_engine','id') || 'metric') == (survey.dig('import_engine','id') || 'metric')
      site = arch['site_registration'] || {}
      return false unless survey.dig('terrain_evidence','status') == 'packet_locked' && site['status'] == 'packet_locked'
      return true if pending_conversion?(data)
      if arch['plan_area_registration_required']
        matrix = site['site_to_model_affine']
        return matrix.is_a?(Array) && matrix.length == 6 && matrix.all? { |v| finite?(v) }
      end
      return true unless Array(arch['plan_areas']).any? { |a| a['site_alignment'].is_a?(Hash) }
      centre = site['rotation_centre_mm']
      centre.is_a?(Array) && centre.length == 2 && centre.all? { |v| finite?(v) } && finite?(site['rotation_degrees']) &&
        %w[origin_x_mm origin_y_mm].all? { |k| finite?(site.dig('site_plan',k)) }
    end

    def plan_only?(data)
      !site_ready?(data)
    end

    def positioned_area(level, area)
      positioned = level.merge(area.slice('underlay_path','model_width_mm','origin_x_mm','origin_y_mm','unit_id')).merge('plan_area_id'=>area['id'])
      alignment = area['site_alignment']
      if alignment.is_a?(Hash)
        x, y = alignment.values_at('origin_x_mm','origin_y_mm').map(&:to_f)
        positioned.merge!('origin_x_mm'=>x,'origin_y_mm'=>y,'rotation_degrees'=>alignment['rotation_degrees'].to_f,'rotation_centre_mm'=>[x,y])
      end
      positioned
    end

    def reviewed_schedule(data, kind)
      role = "#{kind}_schedule"
      pages = Array(data['drawings']).select do |drawing|
        detections = Array(drawing['detections']) + [drawing['kind']]
        drawing['confirmed'] == true && (detections.include?(role) || (kind == 'door' && detections.include?('window_schedule')))
      end
      return [] if pages.empty?
      reviewed = pages.map { |drawing| drawing['page'].to_i }
      Array(data.dig('drawing_packets','architectural',role)).select do |row|
        sources = Array(row['source_pages']).map(&:to_i)
        sources.empty? || (sources - reviewed).empty?
      end
    end

    def preserve_traced_frame!(model, data, levels)
      entities = model.entities.to_a
      saved = JSON.parse(model.get_attribute('solid_building_group_build','unit_trace_perimeters_json','[]'))
      traced = entities.select do |entity|
        entity.respond_to?(:get_attribute) && (entity.get_attribute('solid_building_group_build','kind') == 'unit_trace_perimeter' ||
          !entity.get_attribute('solid_building_group_build','external_envelope_level_id').to_s.empty?)
      end
      drafts = defined?(ExternalEnvelopeTool) && ExternalEnvelopeTool.respond_to?(:drafts) && ExternalEnvelopeTool.drafts.values.any? { |points| Array(points).length >= 3 }
      has_underlays = entities.any? { |entity| entity.respond_to?(:get_attribute) && entity.get_attribute('solid_building_group_build','managed_trace_underlay') }
      return if saved.empty? && traced.empty? && !(drafts && has_underlays)
      arch = data.dig('drawing_packets','architectural') || {}
      multi = arch['plan_area_registration_required'] || data.dig('project','dwelling_mode') == 'multi'
      areas = multi ? Array(arch['plan_areas']) : []
      targets = areas.empty? ? levels : areas.map { |area| positioned_area(levels.find { |l| l['id'] == area['level_id'] },area) }
      valid_ids = areas.map { |area| area['id'] }
      unchanged = saved.all? { |row| valid_ids.include?(row['plan_area_id']) }
      if multi
        identities = areas.map { |area| [area['unit_id'],area['level_id']] }
        unchanged &&= traced.all? do |entity|
          unit = entity.get_attribute('solid_building_group_build','external_envelope_unit_id') || entity.get_attribute('solid_building_group_build','unit_id')
          floor = entity.get_attribute('solid_building_group_build','external_envelope_level_id') || entity.get_attribute('solid_building_group_build','level_id')
          unit.to_s.empty? || identities.include?([unit,floor])
        end
      end
      targets.each do |target|
        image = entities.find do |entity|
          next false unless entity.respond_to?(:get_attribute) && entity.get_attribute('solid_building_group_build','managed_trace_underlay')
          target['plan_area_id'] ? entity.get_attribute('solid_building_group_build','plan_area_id') == target['plan_area_id'] : entity.get_attribute('solid_building_group_build','trace_level_id') == target['id']
        end
        unless image
          unchanged = false
          next
        end
        origin = image.transformation.origin
        angle = Math.atan2(image.transformation.xaxis.y,image.transformation.xaxis.x) * 180 / Math::PI
        angle_delta = ((angle-target['rotation_degrees'].to_f+180) % 360)-180
        unchanged &&= [origin.x.to_mm-target['origin_x_mm'].to_f,origin.y.to_mm-target['origin_y_mm'].to_f,origin.z.to_mm-target['rl_mm'].to_f,image.width.to_mm-target['model_width_mm'].to_f].all? { |delta| delta.abs < 0.01 } && angle_delta.abs < 0.000001
      end
      raise 'Existing traced work uses a different drawing frame. Its drawings and geometry were preserved; restore the verified placement before updating these views.' unless unchanged
    end

    def status(data)
      arch = data.dig('drawing_packets','architectural') || {}
      missing, warnings = [], []
      missing << 'architectural drawing package' if arch.empty?
      missing << 'drawing import type selected' unless %w[single multi].include?(data.dig('project','dwelling_mode'))
      levels = Array(data['levels'])
      missing << 'at least one confirmed level' if levels.empty?
      missing << 'all floor levels reviewed with valid heights' if levels.any? { |l| l['confirmed'] != true || !finite?(l['rl_mm']) }
      floors = Array(data['drawings']).select { |d| d['kind'] == 'floor_plan' }
      missing << 'reviewed floor plan' if floors.empty? || floors.any? { |d| d['confirmed'] != true }
      areas = Array(arch['plan_areas'])
      multi = arch['plan_area_registration_required'] || data.dig('project','dwelling_mode') == 'multi'
      missing << 'mapped unit plan regions' if multi && areas.empty?
      if multi
        missing << 'valid mapped unit and level identities' if areas.any? { |a| a['unit_id'].to_s.empty? || !levels.any? { |l| l['id'] == a['level_id'] } }
        identities = areas.map { |a| [a['unit_id'],a['level_id']] }
        missing << 'unique unit and level mappings' if identities.uniq.length != identities.length
      end
      Array(arch['levels']).each do |source|
        next unless source.key?('rotation_degrees')
        angle = source['rotation_degrees']
        missing << 'plan orientation preserving approved X/Y snapping' unless finite?(angle) && (angle.to_f / 90 - (angle.to_f / 90).round).abs < 0.000001
      end
      levels.each do |level|
        mapped = (!multi && plan_only?(data)) ? [] : areas.select { |a| a['level_id'] == level['id'] }
        mapped = mapped.select { |a| a['alignment_state'] == 'confirmed' } unless multi
        sources = mapped.empty? ? [level] : mapped
        sources.each do |source|
          missing << 'scaled floor plan images' unless File.file?(source['underlay_path'].to_s) && finite?(source['model_width_mm']) && source['model_width_mm'].to_f > 0
          if multi || source.key?('site_alignment')
            alignment = source['site_alignment'] || {}
            missing << 'unit plan regions aligned and reviewed' unless source['alignment_state'] == 'confirmed' && (!multi || %w[vector_wall_corner_pair printed_dimensions_with_raster_outline_review].include?(alignment['method'])) && %w[origin_x_mm origin_y_mm rotation_degrees].all? { |k| finite?(alignment[k]) }
          end
          missing << 'valid mapped plan origin' if mapped.include?(source) && !%w[origin_x_mm origin_y_mm].all? { |k| finite?(source[k]) }
        end
      end
      missing.concat(Array(arch['required_review']).map(&:to_s).reject(&:empty?))
      if arch.dig('site_registration','building_alignment_required')
        missing << 'align the building to the site plan'
      end
      warnings << 'No window records found; enter windows manually.' if Array(arch['window_schedule']).empty?
      warnings << 'No door records found; enter doors manually.' if Array(arch['door_schedule']).empty?
      warnings << 'Unreviewed opening schedules will not be placed automatically; review them or enter openings manually.' if %w[window door].any? { |kind| reviewed_schedule(data,kind).length < Array(arch["#{kind}_schedule"]).length }
      elevations = Array(data['drawings']).select { |drawing| drawing['kind'] == 'elevation' || Array(drawing['detections']).include?('elevations') }
      warnings << 'Elevations can be added later.' if elevations.empty?
      warnings << 'Imported elevations can be reviewed later.' if elevations.any? { |drawing| drawing['confirmed'] != true }
      if plan_only?(data)
        survey=data.dig('drawing_packets','survey') || {}
        if survey.empty?
          warnings << 'No survey imported; trace the plans and add terrain later.'
        elsif survey.dig('terrain_evidence','status') != 'packet_locked'
          warnings << 'Survey reading needs review before terrain can be created. Plan tracing is still available.'
        elsif arch.dig('site_registration','building_alignment_required')
          warnings << 'Survey imported. Align the building in Levels & Trace.'
        else
          reason=arch.dig('site_registration','reason').to_s
          detail=reason[/^\s*(?:ValueError|RuntimeError):\s*(.+)$/,1]
          detail='Automatic placement could not identify overall floor dimensions; accept the calculated building overlay to retry.' if reason.include?('identifiable overall floor dimensions')
          warnings << "Survey verified; matching it to the site plan is incomplete. #{detail || 'Review the building overlay; plan tracing is still available.'}"
        end
      end
      {'ready'=>missing.empty?,'missing'=>missing.uniq,'warnings'=>warnings,'mode'=>plan_only?(data) ? 'plan_only' : 'registered_site'}
    end
  end
end
