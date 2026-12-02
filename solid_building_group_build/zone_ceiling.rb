# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  module ZoneCeiling
    extend self
    D = 'solid_building_group_build'

    def contains?(outline, inner)
      inner.each_with_index.all? do |a,i|
        b=inner[(i+1)%inner.length]
        intervals=SkillionWallInfills.intervals(a,b,outline)
        intervals.sum { |lo,hi| hi-lo } > 0.999999
      end
    end

    def overlap?(a,b)
      FloorOutline.clip(FloorOutline.triangles(FloorOutline.validate(a)),FloorOutline.triangles(FloorOutline.validate(b))).sum { |p|FloorOutline.area(p).abs }>1.0
    end

    def roof_candidates(model,spec)
      outline=spec.fetch('outline_mm')
      model.entities.grep(Sketchup::Group).filter_map do |roof|
        next unless roof.get_attribute(D,'kind')=='skillion_roof'
        next if spec['unit_id'] && BuildingContext.inherited(model,roof)['unit_id'] != spec['unit_id']
        begin
          p=SkillionWallInfills.roof_data(roof)
          local=outline.map { |x,y| pt=Geom::Point3d.new(x.mm,y.mm,spec['level_rl_mm'].to_f.mm).transform(roof.transformation.inverse);[pt.x.to_mm,pt.y.to_mm] }
          next unless contains?(p['traced_wall_outline_mm'] || p.fetch('roof_outline_mm'),local)
          vertices=outline.map { |x,y| SkillionWallInfills.underside(roof,p,Geom::Point3d.new(x.mm,y.mm,spec['level_rl_mm'].to_f.mm)) }
          next unless vertices.all? { |pt|pt.z.to_mm>spec['level_rl_mm'].to_f+100 }
          plane=Geom.fit_plane_to_points(vertices)
          next unless vertices.all? { |pt|pt.distance_to_plane(plane).abs.to_mm<0.01 }
          [roof,vertices]
        rescue KeyError,ArgumentError,RuntimeError
          next
        end
      end
    end

    def prepare(model,spec)
      return spec unless spec['ceiling_shape']=='Raked'
      candidates=roof_candidates(model,spec)
      raise ArgumentError,'No single supported cut-on-site skillion covers this zone. Trussed and multi-plane roofs need a separate ceiling detail.' if candidates.empty?
      chosen=candidates.find { |roof,_|roof.persistent_id==spec['ceiling_roof_pid'] }
      if !chosen && candidates.length>1
        labels=candidates.each_with_index.map { |(roof,_),i|"#{i+1}: #{roof.name}" }
        answer=UI.inputbox(['Roof above this zone'],[labels.first],[labels.join('|')],'SBG Raked ceiling roof')
        return nil unless answer
        chosen=candidates[labels.index(answer.first)]
      end
      chosen ||= candidates.first
      spec.merge('ceiling_roof_pid'=>chosen.first.persistent_id)
    end

    def replace(model,old,spec)
      raise ArgumentError,'Reset moved or scaled ceiling containers before changing their zones.' unless old.transformation.identity?
      fresh=CeilingTool.build(model,spec)
      BuildingContext.stamp(fresh,BuildingContext.inherited(model,old))
      fresh.layer=old.layer
      fresh.hidden=old.hidden?
      model.pages.each { |page|page.set_drawingelement_visibility(fresh,page.get_drawingelement_visibility(old)) }
      model.entities.erase_entities(old)
      fresh
    end

    def edit_from_zone(model, zone, x = nil, y = nil, view = model.active_view)
      spec = JSON.parse(zone.get_attribute(D, 'zone_spec_json'))
      key = area_key(spec)
      records = JSON.parse(model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
      root = records.fetch(key, {})
      parts = Array(root['areas'])
      index = area_index(parts, spec, x, y, view)
      return if !parts.empty? && index.nil?
      current = ConstructionDefaults.specification('ceiling', model).to_h.merge(spec).merge(index ? parts.fetch(index) : root)
      actions = 'Edit ceiling construction|Split ceiling area|Generate ceiling'
      actions += '|Delete ceiling split' unless parts.empty?
      action = UI.inputbox(['Action'], ['Edit ceiling construction'], [actions], 'SBG Pencil - ceiling area')
      return unless action
      if action.first == 'Generate ceiling'
        SolidBuildingGroupBuild.with_operation('Generate ceiling from zone') { seed(model, spec) }
        view.invalidate
        return
      end
      if action.first == 'Split ceiling area'
        check_layout_edit!(model, spec)
        model.select_tool(FootprintSplitTool.new(model, key, current, index))
        return
      end
      if action.first == 'Delete ceiling split'
        check_layout_edit!(model, spec)
        model.select_tool(FootprintMergeTool.new(model, key, spec, index))
        return
      end
      choices = ZoneStage.ceiling_insulation_choices
      saved = current['ceiling_insulation_material_id']
      selected = choices.find { |_, row| row['id'] == saved }&.first
      if !selected && !saved.to_s.empty?
        selected = 'Keep saved insulation (library item unavailable)'
        choices[selected] = {'id'=>saved}
      end
      require_relative 'ceiling_construction_panel'
      CeilingConstructionPanel.show(current, choices, optional_lining: true) do |settings|
        latest = JSON.parse(model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
        if index
          latest.fetch(key).fetch('areas')[index].merge!(settings)
        else
          latest[key] = settings
        end
        SolidBuildingGroupBuild.with_operation('Edit ceiling area') do
          model.set_attribute(D, 'ceiling_area_settings_json', latest.to_json)
        end
      end
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    def area_key(spec)
      [spec['unit_id'], spec['level_id'], spec.fetch('id')].join(':')
    end

    def check_layout_edit!(model, spec)
      generated = model.entities.grep(Sketchup::Group).any? do |group|
        raw = group.get_attribute(D, 'ceiling_spec_json')
        next false unless raw
        old = JSON.parse(raw)
        old['zone_id'] == spec['id'] && old['level_id'] == spec['level_id'] &&
          old['unit_id'].to_s == spec['unit_id'].to_s
      end
      raise 'Remove the generated ceiling for this room before changing its split layout.' if generated
    end

    class BatchEditTool
      def initialize(model)
        @model = model
        @selected = {}
        @picks = {}
      end

      def activate
        Sketchup.status_text = 'Click ceiling areas to add or remove them. Press Enter to edit the selection.'
      end

      def onSetCursor
        @cursor ||= UI.create_cursor(File.join(__dir__, 'icons', 'pencil_cursor.svg'), 3, 21)
        UI.set_cursor(@cursor)
      end

      def onLButtonDown(_flags, x, y, view)
        zone = ZoneStage.pick(x, y, view)
        return unless zone
        spec = JSON.parse(zone.get_attribute(D, 'zone_spec_json'))
        key = ZoneCeiling.area_key(spec)
        records = JSON.parse(@model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
        parts = Array(records.dig(key, 'areas'))
        index = ZoneCeiling.area_index(parts, spec, x, y, view)
        return if !parts.empty? && index.nil?
        target = [key, index]
        if @selected.key?(target)
          @selected.delete(target)
          @picks.delete(target)
        else
          @picks[target] = [zone, x, y]
          @selected[target] = ConstructionDefaults.specification('ceiling', @model).to_h.merge(spec)
            .merge(index ? parts.fetch(index) : records.fetch(key, {}))
        end
        view.invalidate
      end

      def draw(view)
        @selected.each_value do |spec|
          z = (spec['level_rl_mm'].to_f + 4).mm
          outline = spec.fetch('outline_mm')
          project = ->((x, y)) { view.screen_coords(Geom::Point3d.new(x.mm, y.mm, z)) }
          view.drawing_color = Sketchup::Color.new(0, 190, 220, 115)
          view.draw2d(GL_TRIANGLES, FloorOutline.triangles(outline).flatten(1).map(&project))
          view.drawing_color = Sketchup::Color.new(0, 190, 220)
          view.line_width = 4
          points = outline.map(&project)
          view.draw2d(GL_LINE_LOOP, points)
        end
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && !@selected.empty?
        @model.select_tool(nil)
        if @selected.one?
          zone, x, y = @picks.values.first
          ZoneCeiling.edit_from_zone(@model, zone, x, y, view)
          return true
        end
        CeilingConstructionPanel.show(@selected.values.first, ZoneStage.ceiling_insulation_choices, optional_lining: true) do |settings|
          raise 'Return to the original model before applying.' unless Sketchup.active_model == @model
          records = JSON.parse(@model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
          @selected.each do |(area_key, index), spec|
            root = records.fetch(area_key, {})
            if index
              part = root.fetch('areas').fetch(index)
              raise 'A selected ceiling area changed. Select it again.' unless part['outline_mm'] == spec['outline_mm']
              part.merge!(settings)
            else
              raise 'A selected ceiling area was split. Select it again.' if root['areas']
              records[area_key] = root.merge(settings)
            end
          end
          SolidBuildingGroupBuild.with_operation('Edit multiple ceiling areas') do
            @model.set_attribute(D, 'ceiling_area_settings_json', records.to_json)
          end
        end
        true
      rescue StandardError => error
        UI.messagebox(error.message)
        true
      end

      def onCancel(_reason, view)
        @model.select_tool(nil)
        view.invalidate
      end
    end

    class FootprintMergeTool
      def initialize(model, key, spec, index)
        @model, @key, @spec, @index = model, key, spec, index
      end

      def activate
        Sketchup.status_text = 'Click the adjoining area to remove the split. The first area’s settings are kept.'
      end

      def onLButtonDown(_flags, x, y, view)
        ZoneCeiling.check_layout_edit!(@model, @spec)
        records = JSON.parse(@model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
        areas = records.fetch(@key).fetch('areas')
        other = ZoneCeiling.area_index(areas, @spec, x, y, view)
        return unless other && other != @index
        selected = areas.fetch(@index)
        outlines = [selected, areas.fetch(other)].map { |area| FloorOutline.validate(area.fetch('outline_mm')) }
        joined = FloorOutline.union_loops(outlines)
        raise 'Choose an area that shares a split edge.' unless joined.one?
        outline = FloorOutline.validate(joined.first)
        remaining = areas.each_with_index.reject { |_, index| [@index, other].include?(index) }.map(&:first)
        settings = selected.reject { |name, _| name == 'outline_mm' }
        if remaining.empty?
          records[@key] = settings
        else
          remaining << settings.merge('outline_mm'=>outline)
          records[@key] = {'areas'=>remaining}
        end
        SolidBuildingGroupBuild.with_operation('Delete ceiling split') do
          @model.set_attribute(D, 'ceiling_area_settings_json', records.to_json)
        end
        @model.select_tool(nil)
        view.invalidate
      rescue ArgumentError => error
        Sketchup.status_text = error.message
      end
    end

    def area_index(parts, spec, x, y, view)
      return unless x && y
      parts.index do |part|
        polygon = part.fetch('outline_mm').map do |px, py|
          pt = view.screen_coords(Geom::Point3d.new(px.mm, py.mm, (spec['level_rl_mm'].to_f + 4).mm))
          [pt.x.to_f, pt.y.to_f]
        end
        SlabStage.screen_contains?(polygon, [x.to_f, y.to_f])
      end
    end

    def hover_outline(view, x, y)
      zone = ZoneStage.pick(x, y, view)
      return unless zone
      spec = JSON.parse(zone.get_attribute(D, 'zone_spec_json'))
      records = JSON.parse(view.model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
      parts = Array(records.dig(area_key(spec), 'areas'))
      return spec['outline_mm'] if parts.empty?
      index = area_index(parts, spec, x, y, view)
      parts[index]['outline_mm'] if index
    end

    class FootprintSplitTool
      def initialize(model, key, spec, index = nil)
        @model, @key, @spec, @index = model, key, spec, index
      end

      def activate
        Sketchup.status_text = 'Pick two points along the ceiling split line.'
      end

      def screen_point(view, xy)
        view.screen_coords(Geom::Point3d.new(xy[0].mm, xy[1].mm, @spec['level_rl_mm'].to_f.mm))
      end

      def split_point(view, x, y)
        plane = [Geom::Point3d.new(0, 0, @spec['level_rl_mm'].to_f.mm), Z_AXIS]
        at = Geom.intersect_line_plane(view.pickray(x, y), plane)
        return unless at
        xy = [at.x.to_mm, at.y.to_mm]
        return xy unless @first
        cursor = screen_point(view, xy)
        aligned = [[xy[0], @first[1]], [@first[0], xy[1]]]
        nearest = aligned.min_by { |point| cursor.distance(screen_point(view, point)) }
        cursor.distance(screen_point(view, nearest)) <= 8 ? nearest : xy
      end

      def onMouseMove(_flags, x, y, view)
        return unless @first && !@parts
        @cursor = split_point(view, x, y)
        view.invalidate
      end

      def onLButtonDown(_flags, x, y, view)
        xy = split_point(view, x, y)
        return unless xy
        unless @first
          @first = xy
          Sketchup.status_text = 'Pick the second point along the split.'
          return
        end
        require_relative 'ceiling_area_split'
        @parts = CeilingAreaSplit.split(@spec.fetch('outline_mm'), @first, xy)
        Sketchup.status_text = 'Press Enter to save the split, or Escape to cancel.'
        view.invalidate
      rescue ArgumentError => error
        @parts = nil
        @cursor = xy
        Sketchup.status_text = error.message
        view.invalidate
      end

      def draw(view)
        if @first && @cursor && !@parts
          view.drawing_color = if @first[1] == @cursor[1]
            Sketchup::Color.new(210, 40, 40)
          elsif @first[0] == @cursor[0]
            Sketchup::Color.new(25, 155, 60)
          else
            Sketchup::Color.new(235, 155, 35)
          end
          view.line_width = 3
          view.draw2d(GL_LINES, [screen_point(view, @first), screen_point(view, @cursor)])
        end
        return unless @parts
        view.drawing_color = Sketchup::Color.new(0,168,198)
        view.line_width = 3
        @parts.each do |part|
          pts = part.map { |point| screen_point(view, point) }
          view.draw2d(GL_LINE_LOOP,pts)
        end
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && @parts
        records = JSON.parse(@model.get_attribute(D,'ceiling_area_settings_json','{}'))
        ZoneCeiling.check_layout_edit!(@model, @spec)
        settings = @spec.select { |name,_| name.start_with?('ceiling_') }
        areas = Array(records.dig(@key, 'areas'))
        replacements = @parts.map { |outline| settings.merge('outline_mm'=>outline) }
        if @index
          areas[@index, 1] = replacements
        else
          areas = replacements
        end
        records[@key] = {'areas'=>areas}
        SolidBuildingGroupBuild.with_operation('Split ceiling footprint') do
          @model.set_attribute(D,'ceiling_area_settings_json',records.to_json)
        end
        @model.select_tool(nil)
        view.invalidate
        true
      rescue StandardError => error
        Sketchup.status_text = error.message
        true
      end

      def onCancel(_reason, view)
        @model.select_tool(nil)
        view.invalidate
      end
    end

    LEVEL_GENERATION = 'Generate ceilings from zones'.freeze

    def level_generation_zones(model, walls)
      contexts = walls.map do |wall|
        context = BuildingContext.inherited(model, wall)
        [context['unit_id'].to_s, TraceViewModes.presentation_entity_level(model, wall).to_s]
      end.uniq
      raise 'Select walls from one unit and one level.' unless contexts.one? && !contexts.first.last.empty?
      unit, level = contexts.first
      zones = ZoneStage.records(model, level, all_units: true).map(&:last)
        .select { |spec| spec['unit_id'].to_s == unit }
      raise 'No saved zones match the selected walls.' if zones.empty?
      [unit, level, zones]
    end

    def generate_level(model, walls)
      unit, level, zones = level_generation_zones(model, walls)
      levels = ZoneStage.trace_levels(model).sort_by { |entry| entry['rl_mm'].to_f }
      index = levels.index { |entry| entry['id'].to_s == level }
      raise 'The selected level is not registered.' unless index
      above = levels[index + 1]
      openings = above ? overhead_stair_openings(model, unit, above.fetch('id')) : []
      skipped, ready = zones.partition do |zone|
        openings.any? { |opening| overlap?(zone.fetch('outline_mm'), opening) }
      end
      unless ready.empty?
        SolidBuildingGroupBuild.with_operation('Generate ceilings from zones') do
          ready.each { |zone| seed(model, zone) }
        end
      end
      message = "Generated ceilings for #{ready.size} of #{zones.size} zones on this level."
      unless skipped.empty?
        names = skipped.map { |zone| zone['name'] || zone.fetch('id') }
        message += "\nSkipped zones under stair openings: #{names.join(', ')}."
      end
      UI.messagebox(message)
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    def overhead_stair_openings(model, unit, level)
      model.entities.grep(Sketchup::Group).flat_map do |floor|
        next [] unless floor.get_attribute(D, 'timber_floor_spec')
        context = BuildingContext.inherited(model, floor)
        next [] unless context['unit_id'].to_s == unit && context['level_id'].to_s == level.to_s
        data = StairTool.floor_data(floor)
        if data['stair_void_plan_mm']
          [StairTraceWorkflow.world_outline(floor, data['stair_void_plan_mm'])]
        else
          Array(data['stair_openings']).map do |record|
            polygon = record['outline_mm'] || FloorOutline.rect(record.fetch('rect'))
            StairTraceWorkflow.world_outline(floor, polygon)
          end
        end
      end
    end

    def seed(model, zone)
      key = area_key(zone)
      records = JSON.parse(model.get_attribute(D, 'ceiling_area_settings_json', '{}'))
      overrides = records.fetch(key, {})
      areas = overrides['areas'] || [overrides]
      spec = ConstructionDefaults.specification('ceiling', model).to_h.merge(zone)
      existing = {}
      model.entities.grep(Sketchup::Group).each do |group|
        raw = group.get_attribute(D, 'ceiling_spec_json')
        next unless raw
        old = JSON.parse(raw)
        next unless old['level_id'] == zone['level_id'] && old['unit_id'].to_s == zone['unit_id'].to_s
        if old['zone_id'] == zone['id']
          index = old.fetch('ceiling_area_index', 0)
          raise 'Duplicate saved ceiling area. Review the existing ceilings before generating.' if existing[index]
          existing[index] = group
        elsif overlap?(old.fetch('points_mm'), zone.fetch('outline_mm'))
          raise 'An existing ceiling overlaps this zone. Review that ceiling before generating.'
        end
      end
      unless existing.keys.all? { |index| index.is_a?(Integer) && index.between?(0, areas.length - 1) }
        raise 'Saved ceiling areas differ from this layout. Review the existing split before generating.'
      end
      if areas.length > 1
        source = FloorOutline.validate(zone.fetch('outline_mm'))
        outlines = areas.map { |area| FloorOutline.validate(area.fetch('outline_mm')) }
        area_delta = (outlines.sum { |outline| FloorOutline.area(outline).abs } - FloorOutline.area(source).abs).abs
        unless area_delta <= 0.01 && outlines.all? { |outline| contains?(source, outline) } &&
               outlines.combination(2).none? { |left,right| overlap?(left,right) }
          raise 'The room outline has changed. Review its ceiling split before generating.'
        end
      end
      areas.each_with_index do |area, index|
        settings = spec.merge(area)
        outline = settings.fetch('outline_mm')
        lining = Array(settings['ceiling_layers']).first || {}
        if lining['enabled'] == false
          existing[index]&.erase!
          next
        end
        junction = settings.fetch('ceiling_junction','Square set')
        junction = '90mm coved cornice' if junction == 'Coved'
        if areas.length > 1 && junction != 'Square set'
          raise 'Split ceiling areas currently require square-set junctions.'
        end
        built = settings.slice('unit_id','level_id','ceiling_insulation_material_id','ceiling_layers').merge(
          'zone_id'=>zone.fetch('id'), 'ceiling_area_index'=>index, 'points_mm'=>outline,
          'top_mm'=>Float(settings.fetch('level_rl_mm')) + Float(settings.fetch('ceiling_height_mm')),
          'thickness_mm'=>lining.fetch('thickness_mm',10), 'lining'=>lining.fetch('material','Gyprock 10mm Standard'),
          'material_id'=>lining['material_id'], 'ceiling_junction'=>junction,
          'ceiling_molding_id'=>settings['ceiling_cornice_profile'])
        if settings['ceiling_shape'] == 'Raked'
          raise 'Raked ceilings currently require a square-set junction.' unless junction == 'Square set'
          prepared = prepare(model, settings)
          raise 'Ceiling generation cancelled.' unless prepared
          roof, vertices = roof_candidates(model, settings).find { |candidate,_|candidate.persistent_id == prepared['ceiling_roof_pid'] }
          raise 'The roof no longer covers the ceiling area.' unless roof
          built.merge!('ceiling_roof_pid'=>roof.persistent_id, 'raked_vertices_mm'=>vertices.map { |p|p.to_a.map(&:to_mm) },
                       'top_mm'=>vertices.map { |p|p.z.to_mm }.max)
        end
        old = existing[index]
        old ? replace(model, old, built) : CeilingTool.build(model, built)
      end
    end

    def apply(model,spec)
      id=spec.fetch('id')
      ceilings=model.entities.grep(Sketchup::Group).select { |g|g.get_attribute(D,'kind')=='ceiling' && (!spec['unit_id'] || BuildingContext.inherited(model,g)['unit_id']==spec['unit_id']) }
      existing=ceilings.select { |g|JSON.parse(g.get_attribute(D,'ceiling_spec_json','{}'))['zone_id']==id }
      if existing.any? { |g| JSON.parse(g.get_attribute(D,'ceiling_spec_json','{}'))['ceiling_area_split'] }
        return
      end
      flat=ceilings.reject { |g|existing.include?(g) }.select do |g|
        s=JSON.parse(g.get_attribute(D,'ceiling_spec_json','{}'))
        s['level_id']==spec['level_id'] && !s['raked_vertices_mm'] && (overlap?(s.fetch('points_mm'),spec.fetch('outline_mm')) || Array(s['zone_openings']).any? { |h|h['zone_id']==id })
      end
      if spec['ceiling_shape']=='Raked'
        selected=roof_candidates(model,spec).find { |roof,_|roof.persistent_id==spec['ceiling_roof_pid'] }
        raise ArgumentError,'The chosen roof no longer covers the complete zone.' unless selected
        oldspec=flat.empty? ? {'lining'=>'Gyprock 10mm Standard','thickness_mm'=>10,'top_mm'=>selected.last.first.z.to_mm,'ceiling_junction'=>'Square set','level_id'=>spec['level_id']} : JSON.parse(flat.first.get_attribute(D,'ceiling_spec_json'))
        raise ArgumentError,'Raked zones currently require square-set ceiling junctions.' unless oldspec.fetch('ceiling_junction','Square set')=='Square set'
        raked=oldspec.merge(spec.slice('ceiling_insulation_material_id')).reject { |key,_|%w[host_wall_pid zone_openings stair_openings].include?(key) }.merge(spec.slice('unit_id','level_id')).merge('points_mm'=>spec['outline_mm'],'raked_vertices_mm'=>selected.last.map { |p|p.to_a.map(&:to_mm) },'zone_id'=>id,'ceiling_roof_pid'=>selected.first.persistent_id)
        CeilingTool.build(model,raked)
      end
      flat.each do |old|
        s=JSON.parse(old.get_attribute(D,'ceiling_spec_json'))
        holes=Array(s['zone_openings']).reject { |h|h['zone_id']==id }
        holes<<{'zone_id'=>id,'points_mm'=>spec['outline_mm']} if spec['ceiling_shape']=='Raked'
        replace(model,old,s.merge('zone_openings'=>holes))
      end
      model.entities.erase_entities(existing) unless existing.empty?
    end
  end
end
