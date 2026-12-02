# frozen_string_literal: true
require_relative 'measurement_units'

require 'json'
require_relative 'generators'
require_relative 'floor_outline'
require_relative 'annotation_standard'
require_relative 'zone_ceiling'
require_relative 'rectangle_placement'

module SolidBuildingGroupBuild
  # Review-first room zones. Zones are trace-only intent records; internal
  # walls are previewed before the existing SBG wall generator is called.
  module ZoneStage
    extend self

    D = Generators::DICTIONARY
    KIND = 'zone'
    ROOM_TYPES = [
      'Living', 'Lounge', 'Dining', 'Family', 'Kitchen', 'Bedroom', 'Ensuite',
      'Bathroom', 'Laundry', 'WC', 'Powder', 'Study', 'WIR', 'Robe', 'Pantry',
      'Hall', 'Entry', 'Stairs', 'Garage', 'Store', 'Balcony', 'Alfresco', 'Patio', 'Void', 'Other'
    ].freeze
    FLOOR_FINISHES = ['Timber / floating floor', 'Carpet', 'Tiles', 'Exposed concrete', 'Vinyl', 'Unassigned'].freeze
    WET_TYPES = %w[ensuite bathroom laundry wc powder].freeze

    def active_level(model = Sketchup.active_model, require_unit: true)
      SlabStage.active_level(model,require_unit:require_unit)
    end

    def tag_name(level_id)
      TraceViewModes.zone_tag_name(level_id)
    end

    def records(model, level_id = nil, all_units: false)
      model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.valid? && group.get_attribute(D, 'kind') == KIND
        spec = JSON.parse(group.get_attribute(D, 'zone_spec_json', '{}')) rescue nil
        next unless spec && (!level_id || spec['level_id'].to_s == level_id.to_s)
        next if !all_units && defined?(BuildingContext) && !BuildingContext.matches?(model,group,spec)
        [group, spec]
      end
    end

    def start
      model = Sketchup.active_model
      raise ArgumentError, 'Exit group editing before drawing room zones.' if model.active_path
      raise ArgumentError, 'Room zones can only be drawn in an SBG Trace scene.' unless TraceViewModes.trace_scene?
      level = active_level(model)
      model.set_attribute(D, TraceViewModes::ATTRIBUTE, 'zones')
      TraceViewModes.apply(model)
      model.select_tool(PlacementTool.new(level))
    rescue ArgumentError => error
      UI.messagebox(error.message)
    end

    def packet_rooms(model, level_id)
      data = JSON.parse(model.get_attribute(D, 'job_info_json', '{}')) rescue {}
      evidence = BuildingContext.plan_area_evidence(model,data.dig('drawing_packets','architectural') || {},level_id)
      return Array(evidence['rooms']) if evidence
      level = Array(data.dig('drawing_packets', 'architectural', 'levels')).find { |row| row['id'].to_s == level_id.to_s }
      rooms = Array(level && level.dig('plan_evidence', 'rooms'))
      # Registered packets already store plan evidence in model coordinates.
      # Applying the image transform again moves labels away from their rooms.
      registration_locked = level && (
        level['coordinates_registration_status'].to_s == 'locked' ||
        level.dig('registration', 'review_state').to_s == 'locked'
      )
      return rooms if registration_locked
      trace_tag = "SBG_TRACE_#{level_id.to_s.upcase.gsub(/[^A-Z0-9]+/, '_')}"
      underlay = model.entities.grep(Sketchup::Image).find { |image| image.layer.name.to_s == trace_tag }
      return rooms unless underlay
      transform = underlay.transformation
      rooms.map do |room|
        point = room_point(room)
        next room unless point
        x_offset = transform.xaxis.clone
        y_offset = transform.yaxis.clone
        x_offset.length = point[0].mm
        y_offset.length = point[1].mm
        mapped = transform.origin.offset(x_offset).offset(y_offset)
        room.merge('centre_mm' => [mapped.x.to_mm, mapped.y.to_mm],
                   'source_centre_mm' => point, 'trace_registration' => 'underlay_transform')
      end
    end

    def model_level_bounds(model, level_id)
      name = TraceSetup.model_level_tag_name(level_id)
      entities = model.entities.select do |entity|
        entity.respond_to?(:layer) && entity.layer.name.to_s == name &&
          (entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance))
      end
      return nil if entities.empty?
      bounds = Geom::BoundingBox.new
      entities.each { |entity| bounds.add(entity.bounds) }
      bounds
    end

    def room_point(room)
      value = room['centre_mm'] || room['center_mm'] || room['centre'] || room['center'] || room['position_mm']
      return nil unless value.is_a?(Array) && value.length >= 2
      [value[0].to_f, value[1].to_f]
    end

    def point_inside?(polygon, point)
      FloorOutline.contains?(polygon, point)
    rescue StandardError
      inside = false
      j = polygon.length - 1
      polygon.each_with_index do |a, i|
        b = polygon[j]
        inside = !inside if (a[1] > point[1]) != (b[1] > point[1]) && point[0] < (b[0] - a[0]) * (point[1] - a[1]) / (b[1] - a[1]) + a[0]
        j = i
      end
      inside
    end

    def packet_room_for(model, level_id, polygon)
      rooms = packet_rooms(model, level_id)
      rooms.find do |room|
        point = room_point(room)
        point && point_inside?(polygon, point)
      end
    end

    def room_name(room)
      (room && (room['name'] || room['label'] || room['room_name'] || room['text'])).to_s.strip
    end

    def normalized(value)
      value.to_s.downcase.gsub(/[^a-z0-9]+/, '')
    end

    def inferred_type(name)
      key = normalized(name)
      return 'Balcony' if key.include?('balcony')
      return 'Alfresco' if key.include?('alfresco')
      return 'Patio' if key.include?('patio')
      return 'Ensuite' if key.include?('ensuite') || key.start_with?('ens')
      return 'Bathroom' if key.include?('bath')
      return 'Laundry' if key.include?('laundry') || key.include?('ldry')
      return 'Powder' if key.include?('powder')
      return 'WC' if key.start_with?('wc') || key.include?('toilet')
      return 'Garage' if key.include?('garage')
      return 'Bedroom' if key.include?('bed')
      return 'WIR' if key.include?('wir') || key.include?('walkinrobe')
      return 'Robe' if key.include?('robe')
      return 'Kitchen' if key.include?('kitchen')
      return 'Dining' if key.include?('dining')
      return 'Lounge' if key.include?('lounge')
      return 'Living' if key.include?('living') || key.include?('family')
      return 'Study' if key.include?('study') || key.include?('office')
      return 'Entry' if key.include?('entry') || key.include?('foyer')
      return 'Hall' if key.include?('hall') || key.include?('passage')
      return 'Pantry' if key.include?('pantry')
      return 'Stairs' if key.include?('stair')
      return 'Void' if key.include?('void')
      'Other'
    end

    def default_finish(room_type)
      key = normalized(room_type)
      return 'Tiles' if WET_TYPES.include?(key)
      return 'Tiles' if %w[balcony alfresco patio].include?(key)
      return 'Carpet' if %w[bedroom wir robe].include?(key)
      return 'Exposed concrete' if key == 'garage'
      return 'Unassigned' if %w[void other].include?(key)
      'Timber / floating floor'
    end

    def ceiling_insulation_choices
      if LibraryAdapter.us_residential?
        return LibraryAdapter.texture_choices(target: 'ceiling.insulation')
          .sort_by { |label, record| [record['r_value_us'].to_f, label] }.to_h
      end

      insulation = LibraryAdapter.texture_choices(target: 'wall.insulation').select do |label, record|
        (record['name'] || label).match?(/ceiling/i)
      end
      insulation = insulation.sort_by { |label, record| [record['r_value'].to_f, label] }.to_h do |label, record|
        rating = record['r_value'].to_f
        [rating.positive? ? "R#{format('%.1f', rating)} - #{label}" : label, record]
      end
      insulation
    end

    def properties(defaults, title = 'SBG room zone')
      values = UI.inputbox(
        ['Room name', 'Room type', 'Floor finish'],
        [defaults['name'], defaults['room_type'], defaults['floor_finish']],
        ['', ROOM_TYPES.join('|'), FLOOR_FINISHES.join('|')], title
      )
      return nil unless values
      name = values[0].to_s.strip
      raise ArgumentError, 'Enter a room name.' if name.empty?
      type = values[1].to_s
      {'name'=>name, 'room_type'=>type, 'floor_finish'=>values[2].to_s,
       'wet_area'=>WET_TYPES.include?(normalized(type))}
    end

    def create_from_outline(model, level, outline, metadata = nil)
      polygon = FloorOutline.validate(outline)
      # Match NatHERS: the final edited boundary decides the room identity.
      # Never retain an earlier hover guess after the corners have moved.
      packet_room = packet_room_for(model, level['id'], polygon)
      name = room_name(packet_room)
      name = "Room #{records(model, level['id']).length + 1}" if name.empty?
      type = inferred_type(name)
      values = properties({'name' => name, 'room_type' => type, 'floor_finish' => default_finish(type)})
      return unless values
      spec = values.merge(
        'schema' => 1, 'id' => unique_id(model, values['name']), 'level_id' => level['id'],
        'level_name' => level['name'], 'level_rl_mm' => level['rl_mm'].to_f, 'unit_id' => level['unit_id'],
        'ceiling_height_mm' => (level['default_wall_height_mm'] || 2700).to_f,
        'outline_mm' => polygon, 'source' => packet_room ? 'drawing_packet' : 'manual',
        'status' => 'review'
      )
      build_group(model, spec)
    rescue ArgumentError => error
      UI.messagebox(error.message)
    end

    def unique_id(model, name)
      base = normalized(name)
      base = 'room' if base.empty?
      used = records(model).map { |_group, spec| spec['id'].to_s }
      id = base
      number = 2
      while used.include?(id)
        id = "#{base}_#{number}"
        number += 1
      end
      id
    end

    def material(model)
      item = model.materials['SBG Room Zone Cyan'] || model.materials.add('SBG Room Zone Cyan')
      item.color = Sketchup::Color.new(0, 190, 220)
      item.alpha = 0.28
      item
    end

    def build_group(model, spec, existing = nil)
      polygon = FloorOutline.validate(spec['outline_mm'])
      SolidBuildingGroupBuild.with_operation(existing ? 'SBG edit room zone' : 'SBG add room zone') do |m|
        group = existing || m.entities.add_group
        previous = JSON.parse(group.get_attribute(D, 'zone_spec_json')) if existing && group.get_attribute(D, 'zone_spec_json')
        group.entities.clear! if existing
        group.name = "SBG Room Zone — #{spec['name']}"
        group.layer = m.layers[tag_name(spec['level_id'])] || m.layers.add(tag_name(spec['level_id']))
        z = spec['level_rl_mm'].to_f + 4.0
        face = group.entities.add_face(polygon.map { |x, y| Geom::Point3d.new(x.mm, y.mm, z.mm) })
        raise ArgumentError, 'The room zone could not form a closed area.' unless face
        face.reverse! if face.normal.z.negative?
        face.material = material(m)
        face.back_material = material(m)
        group.set_attribute(D, 'kind', KIND)
        saved_spec = spec.merge('outline_mm' => polygon)
        group.set_attribute(D, 'zone_spec_json', saved_spec.to_json)
        BuildingContext.stamp(group,spec.slice('unit_id','level_id')) if defined?(BuildingContext)
        group.hidden = false
        AICollaboration.sync_room_zone(m, previous, saved_spec) if defined?(AICollaboration)
        m.selection.clear
      end
      model.active_view.invalidate
    end

    def pick(x, y, view)
      return nil if TraceViewModes.mode(view.model) == 'ceilings' &&
        !TraceViewModes.trace_scene?(view.model.pages.selected_page)
      level = active_level(view.model,require_unit:false) rescue nil
      return nil unless level && %w[zones ceilings].include?(TraceViewModes.mode(view.model))
      records(view.model, level['id']).reverse.find do |_group, spec|
        polygon = spec['outline_mm'].map do |px, py|
          point = view.screen_coords(Geom::Point3d.new(px.mm, py.mm, (spec['level_rl_mm'].to_f + 4).mm))
          [point.x.to_f, point.y.to_f]
        end
        SlabStage.screen_contains?(polygon, [x.to_f, y.to_f])
      end&.first
    end

    def draw_review_zones(view, level_id, except_group = nil)
      ceiling_view = TraceViewModes.mode(view.model) == 'ceilings'
      settings = ceiling_view ? JSON.parse(view.model.get_attribute(D,'ceiling_area_settings_json','{}')) : {}
      records(view.model, level_id).each do |group, spec|
        next if group == except_group || group.hidden?
        z = spec['level_rl_mm'].to_f + 6.0
        areas = Array(settings.dig(ZoneCeiling.area_key(spec),'areas')) if ceiling_view
        outlines = areas && !areas.empty? ? areas.map { |part| part.fetch('outline_mm') } : [spec.fetch('outline_mm')]
        outlines.each do |polygon|
        triangles = FloorOutline.triangles(polygon).flatten(1).map do |px, py|
          Geom::Point3d.new(px.mm, py.mm, z.mm)
        end
        outline = polygon.map { |px, py| Geom::Point3d.new(px.mm, py.mm, z.mm) }
        view.drawing_color = ceiling_view ? Sketchup::Color.new(235, 155, 35, 75) : Sketchup::Color.new(0, 190, 220, 55)
        if ceiling_view
          view.draw2d(GL_TRIANGLES, triangles.map { |point| view.screen_coords(point) })
        else
          view.draw(GL_TRIANGLES, triangles)
        end
        view.drawing_color = ceiling_view ? Sketchup::Color.new(235, 155, 35) : Sketchup::Color.new(0, 190, 220)
        view.line_width = 3
        if ceiling_view
          view.draw2d(GL_LINE_LOOP, outline.map { |point| view.screen_coords(point) })
        else
          view.draw(GL_LINE_LOOP, outline)
        end
        end
      end
    end

    def trace_levels(model)
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')) rescue {}
      Array(setup['levels'])
    end

    def level_index(model, level_id)
      index = trace_levels(model).sort_by { |level| level['rl_mm'].to_f }.index { |level| level['id'].to_s == level_id.to_s }
      index || (level_id.to_s.downcase.include?('ground') ? 0 : 1)
    end

    def room_label_tag(index)
      index.zero? ? 'Room Labels - Ground Floor' : 'Room Labels - First Floor'
    end

    def wet_area_tag(index)
      index.zero? ? 'SB_GF_PLAN_WET_AREAS' : 'SB_L1_PLAN_WET_AREAS'
    end

    def plan_tag(model, name)
      defined?(TagStandard) ? TagStandard.ensure_tag(model, name) : (model.layers[name] || model.layers.add(name))
    end

    def polygon_centroid(polygon)
      twice_area = 0.0
      x_sum = 0.0
      y_sum = 0.0
      polygon.each_index do |index|
        first = polygon[index]
        second = polygon[(index + 1) % polygon.length]
        cross = (first[0].to_f * second[1].to_f) - (second[0].to_f * first[1].to_f)
        twice_area += cross
        x_sum += (first[0].to_f + second[0].to_f) * cross
        y_sum += (first[1].to_f + second[1].to_f) * cross
      end
      return [polygon.sum { |point| point[0].to_f } / polygon.length,
              polygon.sum { |point| point[1].to_f } / polygon.length] if twice_area.abs < 1.0e-6
      [x_sum / (3.0 * twice_area), y_sum / (3.0 * twice_area)]
    end

    def plan_material(model, name, rgb)
      material = model.materials[name] || model.materials.add(name)
      material.color = Sketchup::Color.new(*rgb)
      material.alpha = 1.0
      material
    end

    def stamp_plan_graphic(group, source, zone_id, index, unit_id = nil)
      group.set_attribute(D, 'unit_id', unit_id) if unit_id
      group.set_attribute(D, 'plan_graphics_source', source)
      group.set_attribute(D, 'zone_id', zone_id) if zone_id
      group.set_attribute(D, 'level_index', index)
      if defined?(TagStandard)
        TagStandard.stamp_level(group, index)
        TagStandard.mark_tag_controlled(group)
      else
        group.hidden = false
      end
      group
    end

    def build_room_label(model, spec)
      index = level_index(model, spec['level_id'])
      centre = polygon_centroid(spec['outline_mm'])
      z = spec['level_rl_mm'].to_f + 8.0
      group = model.entities.add_group
      group.name = "SBG Room Label - #{spec['name']}"
      group.layer = plan_tag(model, room_label_tag(index))
      group.entities.add_3d_text(
        spec['name'].to_s, TextAlignCenter, AnnotationStandard::LABEL_FONT,
        AnnotationStandard::LABEL_BOLD, AnnotationStandard::LABEL_ITALIC,
        AnnotationStandard::ROOM_LABEL_HEIGHT_MM.mm, 0.1.mm, 0, true, 0
      )
      bounds = group.definition.bounds
      group.entities.transform_entities(
        Geom::Transformation.translation([-bounds.center.x, -bounds.center.y, -bounds.min.z]),
        group.entities.to_a
      )
      ink = plan_material(model, 'SBG Room Label Black', AnnotationStandard::ROOM_RGB)
      group.entities.grep(Sketchup::Face).each { |face| face.material = ink; face.back_material = ink }
      group.entities.grep(Sketchup::Edge).each { |edge| edge.hidden = false; edge.material = ink }
      group.transform!(Geom::Transformation.translation([centre[0].mm, centre[1].mm, z.mm]))
      group.set_attribute('SBG_Room_Reference', 'kind', 'room_label')
      group.set_attribute('SBG_Room_Reference', 'level', index.zero? ? 'Ground Floor' : 'First Floor')
      group.set_attribute('SBG_Room_Reference', 'reference_type', 'location_marker_not_boundary')
      group.set_attribute('SBG_Room_Reference', 'room_id', spec['id'])
      group.set_attribute('SBG_Room_Reference', 'room_name', spec['name'])
      group.set_attribute('SBG_Room_Reference', 'source_sheet', 'SBG room zone')
      group.set_attribute('SBG_Plan_Lettering', 'style', AnnotationStandard::VERSION)
      group.set_attribute('SBG_Plan_Lettering', 'size_revision', AnnotationStandard::LABEL_SIZE_REVISION)
      stamp_plan_graphic(group, 'zone_stage_room_label', spec['id'], index, spec['unit_id'])
    end

    def clipped_grid_segments(polygon, spacing = 300.0)
      xs = polygon.map { |point| point[0].to_f }
      ys = polygon.map { |point| point[1].to_f }
      edges = polygon.each_index.map { |index| [polygon[index], polygon[(index + 1) % polygon.length]] }
      output = []
      x = (xs.min / spacing).ceil * spacing
      while x < xs.max - 0.1
        crossings = edges.filter_map do |first, second|
          x1 = first[0].to_f
          x2 = second[0].to_f
          next if (x2 - x1).abs < 1.0e-9 || x < [x1, x2].min || x >= [x1, x2].max
          ratio = (x - x1) / (x2 - x1)
          first[1].to_f + ratio * (second[1].to_f - first[1].to_f)
        end.sort
        crossings.each_slice(2) { |pair| output << [[x, pair[0]], [x, pair[1]]] if pair.length == 2 && pair[1] - pair[0] > 0.1 }
        x += spacing
      end
      y = (ys.min / spacing).ceil * spacing
      while y < ys.max - 0.1
        crossings = edges.filter_map do |first, second|
          y1 = first[1].to_f
          y2 = second[1].to_f
          next if (y2 - y1).abs < 1.0e-9 || y < [y1, y2].min || y >= [y1, y2].max
          ratio = (y - y1) / (y2 - y1)
          first[0].to_f + ratio * (second[0].to_f - first[0].to_f)
        end.sort
        crossings.each_slice(2) { |pair| output << [[pair[0], y], [pair[1], y]] if pair.length == 2 && pair[1] - pair[0] > 0.1 }
        y += spacing
      end
      output
    end

    def build_wet_area_grid(model, spec)
      # Tile graphics also apply to outdoor and other tiled zones. Keep the
      # wet_area flag separate because it controls internal wall linings.
      return unless spec['wet_area'] || spec['floor_finish'].to_s == 'Tiles'
      index = level_index(model, spec['level_id'])
      z = spec['level_rl_mm'].to_f + 1.0
      group = model.entities.add_group
      group.name = "SBG #{index.zero? ? 'Ground' : 'Level 1'} #{spec['name']} Wet Area Grid"
      group.layer = plan_tag(model, wet_area_tag(index))
      polygon = spec['outline_mm'].map { |point| point.map(&:to_f) }
      pairs = polygon.each_index.map { |i| [polygon[i], polygon[(i + 1) % polygon.length]] }
      pairs.concat(clipped_grid_segments(polygon, 300.0))
      plan_blue = plan_material(model, 'SBG Wet Area Plan Blue', [40, 95, 180])
      pairs.each do |first, second|
        next if Math.hypot(second[0] - first[0], second[1] - first[1]) < 0.1
        edge = group.entities.add_line(
          Geom::Point3d.new(first[0].mm, first[1].mm, z.mm),
          Geom::Point3d.new(second[0].mm, second[1].mm, z.mm)
        )
        edge.material = plan_blue
        edge.hidden = false
      end
      group.set_attribute(D, 'kind', 'plan_wet_area_grid')
      group.set_attribute(D, 'spacing_mm', 300.0)
      group.set_attribute(D, 'source_sheet', 'SBG room zone')
      group.set_attribute(D, 'footprint', spec['outline_mm'].to_json)
      stamp_plan_graphic(group, 'zone_stage_wet_area', spec['id'], index, spec['unit_id'])
    end

    def project_zero_rl(model)
      data = JSON.parse(model.get_attribute(D, 'project_datum_json', '{}')) rescue {}
      Float(data.fetch('model_z_zero_rl_m'))
    rescue KeyError, TypeError, ArgumentError
      nil
    end

    def floor_level_records(model)
      levels = trace_levels(model)
      model.entities.grep(Sketchup::Group).filter_map do |group|
        kind = group.get_attribute(D, 'kind').to_s
        next unless %w[slab floor].include?(kind)
        if kind == 'slab'
          spec = JSON.parse(group.get_attribute(D, 'slab_spec_json', '{}')) rescue nil
          next unless spec && spec['top_mm'] && Array(spec['outline_mm']).length >= 3
          top = spec['top_mm'].to_f
          outline = spec['outline_mm']
          explicit_level = spec['level_id']
        else
          spec = JSON.parse(group.get_attribute(D, 'timber_floor_spec', '{}')) rescue nil
          next unless spec && Array(spec['outline_mm']).length >= 3
          saved_top = group.get_attribute(D, 'floor_top_mm')
          if spec['sill_level'] && spec['sheet_drop']
            top = spec['sill_level'].to_f - spec['sheet_drop'].to_f + spec['tile'].to_f + spec['adhesive'].to_f
          else
            next unless saved_top
            top = saved_top.to_f
          end
          outline = spec['outline_mm']
          explicit_level = group.get_attribute(D, 'level_id') || spec['level_id']
        end
        level = explicit_level ? levels.find { |item| item['id'].to_s == explicit_level.to_s } : levels.min_by { |item| (item['rl_mm'].to_f - top).abs }
        next unless level
        {top_mm: top, outline_mm: outline, level_id: level['id'], name: group.name, unit_id: group.get_attribute(D,'unit_id') || spec['unit_id']}
      end
    end

    def build_rl_marker(model, record, datum)
      index = level_index(model, record[:level_id])
      centre = polygon_centroid(record[:outline_mm])
      centre[1] -= 450.0 if record[:zone_id]
      z = record[:top_mm] + 10.0
      rl = datum + record[:top_mm] / 1000.0
      text = format('RL %.3f', rl)
      group = model.entities.add_group
      group.name = "SBG #{index.zero? ? 'Ground' : 'Level 1'} Plan Level - #{text}"
      group.layer = plan_tag(model, room_label_tag(index))
      ink = plan_material(model, 'SBG Room Label Black', AnnotationStandard::ROOM_RGB)
      marker = 95.0
      [[[-marker, 0], [marker, 0]], [[0, -marker], [0, marker]]].each do |first, second|
        edge = group.entities.add_line(
          Geom::Point3d.new((centre[0] + first[0]).mm, (centre[1] + first[1]).mm, z.mm),
          Geom::Point3d.new((centre[0] + second[0]).mm, (centre[1] + second[1]).mm, z.mm)
        )
        edge.material = ink
      end
      text_group = group.entities.add_group
      text_group.entities.add_3d_text(text, TextAlignLeft, AnnotationStandard::LABEL_FONT, false, false, 220.0.mm, 0.1.mm, 0, true, 0)
      text_group.entities.transform_entities(
        Geom::Transformation.translation([(centre[0] + 180.0).mm, (centre[1] + 110.0).mm, z.mm]),
        text_group.entities.to_a
      )
      text_group.entities.grep(Sketchup::Face).each { |face| face.material = ink; face.back_material = ink }
      text_group.entities.grep(Sketchup::Edge).each { |edge| edge.material = ink; edge.hidden = false }
      group.set_attribute(D, 'kind', 'plan_level_marker')
      group.set_attribute(D, 'label', record[:name])
      group.set_attribute(D, 'rl_m', rl)
      group.set_attribute(D, 'rl_text', text)
      group.set_attribute(D, 'source', 'Verified slab finished level')
      group.set_attribute(D, 'approved_plan_marker_height_mm', 220.0)
      stamp_plan_graphic(group, 'zone_stage_rl_marker', record[:zone_id], index, record[:unit_id])
    end

    def sync_plan_graphics(model = Sketchup.active_model)
      generated = model.entities.grep(Sketchup::Group).select do |group|
        group.get_attribute(D, 'plan_graphics_source').to_s.start_with?('zone_stage_')
      end
      generated.each { |group| group.erase! if group.valid? }
      zone_records = records(model, all_units: true)
      level_records = floor_level_records(model)
      zone_records.each do |_group, spec|
        point = polygon_centroid(spec['outline_mm'])
        floor = level_records.select do |row|
          row[:level_id].to_s == spec['level_id'].to_s &&
            row[:unit_id].to_s == spec['unit_id'].to_s &&
            point_inside?(row[:outline_mm], point)
        end.min_by { |row| FloorOutline.area(row[:outline_mm]).abs }
        graphic_spec = floor ? spec.merge('level_rl_mm' => floor[:top_mm]) : spec
        build_room_label(model, graphic_spec)
        build_wet_area_grid(model, graphic_spec)
      end
      datum = project_zero_rl(model)
      outdoor_records = zone_records.filter_map do |_group, spec|
        next unless %w[patio alfresco balcony].include?(normalized(spec['room_type']))
        point = polygon_centroid(spec['outline_mm'])
        floor = level_records.select { |row| row[:level_id].to_s == spec['level_id'].to_s && row[:unit_id].to_s == spec['unit_id'].to_s && point_inside?(row[:outline_mm], point) }
          .min_by { |row| FloorOutline.area(row[:outline_mm]).abs }
        floor && [spec, floor]
      end
      # A zone-specific outdoor RL replaces its floor marker, while other
      # floors at the same elevation retain their own normal marker.
      remaining_floors = level_records.reject { |record| outdoor_records.any? { |_spec, floor| floor.equal?(record) } }
      markers = remaining_floors.group_by { |record| [record[:unit_id],record[:level_id].to_s, record[:top_mm].round(1)] }
      markers.each_value { |matches| build_rl_marker(model, matches.first, datum) } if datum
      if datum
        outdoor_records.each do |spec, floor|
          build_rl_marker(model, floor.merge(outline_mm: spec['outline_mm'], name: spec['name'], zone_id: spec['id']), datum)
        end
      end
      {room_labels: zone_records.length,
       wet_areas: zone_records.count { |_group, spec| spec['wet_area'] || spec['floor_finish'].to_s == 'Tiles' },
       rl_markers: datum ? markers.length : 0}
    end

    def edit(group)
      spec = JSON.parse(group.get_attribute(D, 'zone_spec_json', '{}'))
      choices = 'Edit zone details|Redraw zone boundary|Preview internal walls'
      action = UI.inputbox(['Action'], ['Edit zone details'], [choices], 'SBG Pencil — room zone')
      return unless action
      case action.first
      when 'Edit zone details'
        values = properties(spec, 'SBG room zone details')
        build_group(Sketchup.active_model, spec.merge(values), group) if values
      when 'Redraw zone boundary'
        level = active_level(Sketchup.active_model)
        Sketchup.active_model.select_tool(BoundaryEditTool.new(level, spec['outline_mm'], spec, group))
      when 'Preview internal walls'
        preview_internal_walls(active_level(Sketchup.active_model))
      end
    rescue ArgumentError, JSON::ParserError => error
      UI.messagebox(error.message)
    end

    def edge_length(edge)
      Math.hypot(edge[:b][0] - edge[:a][0], edge[:b][1] - edge[:a][1])
    end

    def zone_candidate(level, polygon, metadata = {})
      points = FloorOutline.validate(polygon)
      {
        outline_mm: points,
        metadata: metadata,
        z_mm: level['rl_mm'].to_f + 4.0,
        area: FloorOutline.area(points).abs
      }
    end

    # Initial NatHERS-style proposals are only handles for quick adjustment;
    # they must not cover a whole floor or obscure zones already confirmed.
    def compact_zone_bounds(model, level_id, bounds, focus, max_span = 4000.0)
      left, bottom, right, top = bounds.map(&:to_f)
      cx, cy = focus.map(&:to_f)
      half = max_span / 2.0
      left = [left, cx - half].max
      right = [right, cx + half].min
      bottom = [bottom, cy - half].max
      top = [top, cy + half].min
      [left, bottom, right, top]
    end

    def available_zone_candidate(model, level, bounds, focus, metadata = {})
      left, bottom, right, top = bounds
      return nil if right - left < 600 || top - bottom < 600
      polygon = FloorOutline.validate([[left,bottom],[right,bottom],[right,top],[left,top]])
      cutters = records(model, level['id']).flat_map do |_group, spec|
        return nil if point_inside?(spec['outline_mm'], focus)
        FloorOutline.triangles(FloorOutline.validate(spec['outline_mm']))
      end
      parts = FloorOutline.subtract(FloorOutline.triangles(polygon), cutters)
      loops = FloorOutline.union_loops(parts)
      outline = loops.select { |loop| FloorOutline.area(loop) > 0 && point_inside?(loop, focus) }.min_by { |loop| FloorOutline.area(loop) }
      return nil unless outline
      # A zone stores one boundary, so never fill an excluded island inside it.
      if loops.any? { |loop| FloorOutline.area(loop) < 0 && point_inside?(outline, loop.first) }
        outline = parts.select { |part| point_inside?(part, focus) }.max_by { |part| FloorOutline.area(part).abs }
      end
      outline && zone_candidate(level, outline, metadata)
    end

    def room_candidates(model, level)
      rooms = packet_rooms(model, level['id'])
      floors = SlabStage.display_records(model, level['id']).map(&:last)
      bounds = model_level_bounds(model, level['id'])
      rooms.filter_map do |room|
        centre = room_point(room)
        next unless centre
        next if records(model, level['id']).any? { |_group, spec| point_inside?(spec['outline_mm'], centre) }
        floor = floors.select { |spec| point_inside?(spec['outline_mm'], centre) }.min_by { |spec| FloorOutline.area(spec['outline_mm']).abs }
        outline = floor && floor['outline_mm']
        xs = outline ? outline.map { |point| point[0].to_f } : [bounds&.min&.x&.to_mm, bounds&.max&.x&.to_mm].compact
        ys = outline ? outline.map { |point| point[1].to_f } : [bounds&.min&.y&.to_mm, bounds&.max&.y&.to_mm].compact
        next if xs.length < 2 || ys.length < 2
        cx, cy = centre
        others = rooms.filter_map do |other|
          point = room_point(other)
          point unless other.equal?(room)
        end
        left_room = others.select { |x, y| x < cx && (y - cy).abs <= 3500 }.max_by(&:first)
        right_room = others.select { |x, y| x > cx && (y - cy).abs <= 3500 }.min_by(&:first)
        bottom_room = others.select { |x, y| y < cy && (x - cx).abs <= 3500 }.max_by(&:last)
        top_room = others.select { |x, y| y > cy && (x - cx).abs <= 3500 }.min_by(&:last)
        targets = {
          left: left_room ? (cx + left_room[0]) / 2.0 : xs.min,
          right: right_room ? (cx + right_room[0]) / 2.0 : xs.max,
          bottom: bottom_room ? (cy + bottom_room[1]) / 2.0 : ys.min,
          top: top_room ? (cy + top_room[1]) / 2.0 : ys.max
        }
        if outline
          left = xs.select { |value| value < cx - 250 }.min_by { |value| (value - targets[:left]).abs } || targets[:left]
          right = xs.select { |value| value > cx + 250 }.min_by { |value| (value - targets[:right]).abs } || targets[:right]
          bottom = ys.select { |value| value < cy - 250 }.min_by { |value| (value - targets[:bottom]).abs } || targets[:bottom]
          top = ys.select { |value| value > cy + 250 }.min_by { |value| (value - targets[:top]).abs } || targets[:top]
        else
          left, right, bottom, top = targets.values_at(:left, :right, :bottom, :top)
        end
        left, bottom, right, top = compact_zone_bounds(model, level['id'], [left, bottom, right, top], centre)
        next unless right - left >= 600 && top - bottom >= 600
        available_zone_candidate(model, level, [left, bottom, right, top], centre, room)
      end
    end

    def fallback_candidate(model, level, point)
      floor = SlabStage.display_records(model, level['id']).map(&:last).select do |spec|
        point_inside?(spec['outline_mm'], point)
      end.min_by { |spec| FloorOutline.area(spec['outline_mm']).abs }
      return nil unless floor
      xs = floor['outline_mm'].map { |p| p[0].to_f }.uniq.sort
      ys = floor['outline_mm'].map { |p| p[1].to_f }.uniq.sort
      left = xs.select { |value| value < point[0] - 1 }.max
      right = xs.select { |value| value > point[0] + 1 }.min
      bottom = ys.select { |value| value < point[1] - 1 }.max
      top = ys.select { |value| value > point[1] + 1 }.min
      if !left || !right || !bottom || !top || right - left < 600 || top - bottom < 600
        left = point[0] - 1500
        right = point[0] + 1500
        bottom = point[1] - 1500
        top = point[1] + 1500
      end
      left, bottom, right, top = compact_zone_bounds(model, level['id'], [left, bottom, right, top], point, 3000.0)
      return nil if right - left < 600 || top - bottom < 600
      available_zone_candidate(model, level, [left, bottom, right, top], point)
    end

    class PlacementTool
      def initialize(level)
        @level = level
      end
      def activate
        references = ZoneStage.records(Sketchup.active_model, @level['id']).flat_map do |_group, spec|
          Array(spec['outline_mm']).map { |x,y| Geom::Point3d.new(x.mm,y.mm,@level['rl_mm'].to_f.mm) }
        end
        input = Sketchup::InputPoint.new
        locked = []
        snap = proc do |view,x=nil,y=nil|
          if view == :locked_axes
            locked
          else
            input.pick(view,x,y)
            locked = input.valid? && input.degrees_of_freedom < 2 ? %i[x y] : []
            raw = input.valid? ? input.position : Geom.intersect_line_plane(view.pickray(x,y),[Geom::Point3d.new(0,0,@level['rl_mm'].to_f.mm),Z_AXIS])
            raw && Geom::Point3d.new(raw.x,raw.y,@level['rl_mm'].to_f.mm)
          end
        end
        @rectangle = RectanglePlacement.new(@level['rl_mm'].to_f.mm, reference_points: references, snap: snap) do |points|
          outline = points.map { |point| [point.x.to_mm,point.y.to_mm] }
          Sketchup.active_model.select_tool(BoundaryEditTool.new(@level, outline))
        end
        Sketchup.status_text = 'Room Zone: drag opposite rectangle corners, then adjust the boundary. Click an existing zone to edit.'
      end
      def onMouseMove(flags,x,y,view)
        return unless TraceViewModes.mode(view.model)=='zones'
        active = ZoneStage.active_level(view.model)
        if active && (active['id'] != @level['id'] || active['unit_id'] != @level['unit_id'])
          @level = active
          activate
        end
        @rectangle.onMouseMove(flags,x,y,view)
      end
      def onLButtonDown(flags,x,y,view)
        return unless TraceViewModes.mode(view.model)=='zones'
        onMouseMove(flags,x,y,view)
        unless @rectangle.started?
          point = @rectangle.point(view,x,y)
          existing = point && ZoneStage.records(view.model,@level['id']).find { |_group,spec| ZoneStage.point_inside?(spec['outline_mm'],[point.x.to_mm,point.y.to_mm]) }
          if existing
            group,spec = existing
            return view.model.select_tool(BoundaryEditTool.new(@level,spec['outline_mm'],spec,group))
          end
        end
        @rectangle.onLButtonDown(flags,x,y,view)
      end
      def onLButtonUp(flags,x,y,view)
        @rectangle.onLButtonUp(flags,x,y,view) if TraceViewModes.mode(view.model)=='zones'
      end
      def draw(view)
        return unless TraceViewModes.trace_scene?(view.model.pages.selected_page) && TraceViewModes.mode(view.model)=='zones'
        ZoneStage.draw_review_zones(view,@level['id'])
        @rectangle.draw(view)
      end
      def onCancel(_reason,view)
        if @rectangle.started?
          @rectangle.reset
        else
          view.model.select_tool(nil)
        end
        view.invalidate
      end
    end

    class BoundaryEditTool
      SNAP_PIXELS = 16.0
      DELETE_KEYS = [46, 127].freeze
      def initialize(level, outline, spec = nil, group = nil, metadata = nil)
        @level, @spec, @group, @metadata = level, spec, group, metadata
        @z = level['rl_mm'].to_f + 4.0
        @points = FloorOutline.validate(outline).map { |x, y| Geom::Point3d.new(x.mm, y.mm, @z.mm) }
      end
      def activate
        @hover_index = @selected_index = @cursor = @active_anchor_index = nil
        @last_measurement_commit = nil
        @snap_line = @snap_label = nil
        @alignment_lines = []
        Sketchup.status_text = 'Adjust Room Zone: click a cyan corner, move it and click, or type the exact changing edge length. Press Enter to confirm.'
        Sketchup.vcb_label = "Edge length (#{MeasurementUnits.length_unit_label})"
        Sketchup.vcb_value = ''
      end
      def enableVCB?; true; end
      def nearest_vertex(view, x, y)
        pair = @points.each_with_index.min_by do |point, _index|
          screen = view.screen_coords(point)
          Math.hypot(screen.x - x, screen.y - y)
        end
        return nil unless pair
        screen = view.screen_coords(pair[0])
        Math.hypot(screen.x - x, screen.y - y) <= SNAP_PIXELS ? pair[1] : nil
      end
      def nearest_edge(view, x, y)
        best = nil
        @points.each_with_index do |start_point, index|
          finish_point = @points[(index + 1) % @points.length]
          a = view.screen_coords(start_point)
          b = view.screen_coords(finish_point)
          dx = b.x - a.x
          dy = b.y - a.y
          denominator = dx * dx + dy * dy
          next if denominator <= 0.01
          ratio = [[((x - a.x) * dx + (y - a.y) * dy) / denominator.to_f, 0.0].max, 1.0].min
          distance = Math.hypot(a.x + ratio * dx - x, a.y + ratio * dy - y)
          best = [distance, index] if best.nil? || distance < best[0]
        end
        best && best[0] <= SNAP_PIXELS ? best[1] : nil
      end
      def snapped_point(view, x, y)
        @snap_line = @snap_label = nil
        input = Sketchup::InputPoint.new
        input.pick(view, x, y)
        raw = input.valid? ? input.position : Geom.intersect_line_plane(view.pickray(x, y), [Geom::Point3d.new(0, 0, @z.mm), Z_AXIS])
        return nil unless raw
        point = Geom::Point3d.new(raw.x, raw.y, @z.mm)
        square = snap_to_square(view, point, x, y)
        candidate = square || point
        @zone_alignment ||= RectanglePlacement.new(@z.mm, reference_points: ZoneStage.records(view.model,@level['id']).flat_map do |group,spec|
          group == @group ? [] : Array(spec['outline_mm']).map { |px,py| Geom::Point3d.new(px.mm,py.mm,@z.mm) }
        end) {}
        # Guides can use a free axis without displacing an existing lock.
        locked = input.valid? && input.degrees_of_freedom < 2 ? %i[x y] : []
        if square
          neighbours = [@points[(@selected_index-1)%@points.length], @points[(@selected_index+1)%@points.length]]
          locked |= %i[x y].select { |axis| neighbours.any? { |p| (p.public_send(axis)-square.public_send(axis)).abs < 0.001.mm } }
        end
        @zone_alignment.aligned_point(candidate,view,lock_axes: locked)
      end
      def snap_to_square(view, point, mouse_x, mouse_y)
        return nil unless @selected_index
        previous = @points[(@selected_index - 1) % @points.length]
        following = @points[(@selected_index + 1) % @points.length]
        choices = [
          [Geom::Point3d.new(previous.x, point.y, @z.mm), 1],
          [Geom::Point3d.new(following.x, point.y, @z.mm), 1],
          [Geom::Point3d.new(point.x, previous.y, @z.mm), 1],
          [Geom::Point3d.new(point.x, following.y, @z.mm), 1],
          [Geom::Point3d.new(previous.x, following.y, @z.mm), 2],
          [Geom::Point3d.new(following.x, previous.y, @z.mm), 2]
        ].reject { |candidate, _count| candidate.distance(previous) < 25.mm || candidate.distance(following) < 25.mm }
        ranked = choices.map do |candidate, count|
          screen = view.screen_coords(candidate)
          distance = Math.hypot(screen.x - mouse_x, screen.y - mouse_y)
          [distance - (count == 2 ? 2.0 : 0.0), distance, candidate]
        end.min_by(&:first)
        return nil unless ranked && ranked[1] <= SNAP_PIXELS
        result = ranked[2]
        @snap_label = '90-degree square lock'
        @snap_line = alignment_lines(@selected_index, result).flatten(1)
        result
      end
      def orthogonal_line?(start_point, finish_point)
        tolerance = 1.mm
        (start_point.x - finish_point.x).abs <= tolerance ||
          (start_point.y - finish_point.y).abs <= tolerance
      end
      def alignment_lines(index, cursor)
        return [] unless cursor
        previous = @points[(index - 1) % @points.length]
        following = @points[(index + 1) % @points.length]
        [[previous, cursor], [cursor, following]].select { |a, b| orthogonal_line?(a, b) }
      end
      def onMouseMove(_flags, x, y, view)
        if @selected_index
          @cursor = snapped_point(view, x, y)
          if @cursor
            @alignment_lines = alignment_lines(@selected_index, @cursor)
            previous_index = (@selected_index - 1) % @points.length
            following_index = (@selected_index + 1) % @points.length
            original = @points[@selected_index]
            changes = [previous_index, following_index].map do |index|
              [(original.distance(@points[index]) - @cursor.distance(@points[index])).abs, index]
            end
            @active_anchor_index = changes.max_by(&:first).last
            Sketchup.vcb_value = MeasurementUnits.format_length_mm(@cursor.distance(@points[@active_anchor_index]).to_mm)
          end
        else
          @hover_index = nearest_vertex(view, x, y)
          @alignment_lines = []
        end
        view.invalidate
      end
      def onLButtonDown(flags, x, y, view)
        return unless TraceViewModes.mode(view.model)=='zones'
        onMouseMove(flags, x, y, view)
        unless @selected_index
          return true if !@hover_index && nearest_edge(view, x, y)
          return UI.beep unless @hover_index
          @selected_index = @hover_index
          @cursor = @points[@selected_index].clone
          return
        end
        return UI.beep unless @cursor
        @points[@selected_index] = @cursor
        @selected_index = @hover_index = @cursor = @active_anchor_index = nil
        @snap_line = @snap_label = nil
        @alignment_lines = []
        Sketchup.vcb_value = ''
        Sketchup.status_text = 'Corner moved. Adjust another corner or press Enter to confirm.'
        view.invalidate
      end
      def onLButtonDoubleClick(_flags, x, y, view)
        return true if @selected_index
        edge_index = nearest_edge(view, x, y)
        raw = Geom.intersect_line_plane(view.pickray(x, y), [Geom::Point3d.new(0, 0, @z.mm), Z_AXIS])
        return true unless raw && edge_index
        start_point = @points[edge_index]
        finish_point = @points[(edge_index + 1) % @points.length]
        vector = finish_point - start_point
        denominator = vector.dot(vector)
        ratio = denominator.zero? ? 0.5 : ((raw - start_point).dot(vector) / denominator)
        ratio = [[ratio, 0.02].max, 0.98].min
        @points.insert(edge_index + 1, Geom.linear_combination(1.0 - ratio, start_point, ratio, finish_point))
        @hover_index = edge_index + 1
        Sketchup.status_text = 'Zone corner added. Move it if needed, or press Enter to confirm.'
        view.invalidate
        true
      end
      def parse_length_expression(text)
        terms = text.to_s.split('+').map(&:strip)
        raise ArgumentError, 'Enter lengths separated only by plus signs.' if terms.empty? || terms.any?(&:empty?)
        terms.sum do |term|
          MeasurementUnits.parse_length_mm(term)
        end
      end
      def onUserText(text, view)
        raise ArgumentError, 'Select a cyan corner and aim the drag first.' unless @selected_index && @cursor && @active_anchor_index
        target = parse_length_expression(text)
        raise ArgumentError, 'Enter a positive edge length.' unless target.finite? && target > 0
        anchor = @points[@active_anchor_index]
        vector = @cursor - anchor
        raise ArgumentError, 'Move the corner in the required direction before typing its length.' if vector.length < 0.01.mm
        vector.length = target.mm
        @points[@selected_index] = anchor.offset(vector)
        @selected_index = @hover_index = @cursor = @active_anchor_index = nil
        @last_measurement_commit = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Sketchup.vcb_value = ''
        Sketchup.status_text = "Zone edge set to #{MeasurementUnits.format_length_mm(target)}. Adjust another corner or press Enter to confirm the zone."
        view.invalidate
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end
      def onReturn(view)
        return if @selected_index || measurement_enter?
        apply(view)
      end
      def onKeyDown(key, _repeat, _flags, view)
        if DELETE_KEYS.include?(key) && @hover_index && @points.length > 3
          @points.delete_at(@hover_index)
          @selected_index = @hover_index = @cursor = @active_anchor_index = nil
          @snap_line = @snap_label = nil
          @alignment_lines = []
          Sketchup.vcb_value = ''
          Sketchup.status_text = 'Zone corner removed. Adjust another corner or press Enter to confirm.'
          view.invalidate
          return true
        end
        return false unless key == 13
        return false if @selected_index || measurement_enter?
        apply(view)
        true
      end
      def measurement_enter?
        @last_measurement_commit &&
          (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_measurement_commit) < 0.35
      end
      def draw_square_marker(view, point, size, colour)
        screen = view.screen_coords(point)
        half = size / 2.0
        square = [[-half, -half], [half, -half], [half, half], [-half, half]].map do |dx, dy|
          Geom::Point3d.new(screen.x + dx, screen.y + dy, 0)
        end
        view.line_width = 4
        view.drawing_color = 'white'
        view.draw2d(GL_LINE_LOOP, square)
        view.line_width = 2
        view.drawing_color = colour
        view.draw2d(GL_LINE_LOOP, square)
      end
      def apply(view)
        outline = @points.map { |point| [point.x.to_mm, point.y.to_mm] }
        if @group
          ZoneStage.build_group(view.model, @spec.merge('outline_mm' => outline), @group)
        else
          ZoneStage.create_from_outline(view.model, @level, outline, @metadata)
        end
        view.model.select_tool(PlacementTool.new(@level))
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end
      def draw(view)
        return unless TraceViewModes.trace_scene?(view.model.pages.selected_page) && TraceViewModes.mode(view.model)=='zones'
        ZoneStage.draw_review_zones(view, @level['id'], @group)
        @zone_alignment&.draw_alignment(view, @cursor) if @selected_index
        points = @points.dup
        points[@selected_index] = @cursor if @selected_index && @cursor
        points.each_with_index do |start_point, index|
          finish_point = points[(index + 1) % points.length]
          view.drawing_color = orthogonal_line?(start_point, finish_point) ? '#35c96f' : '#e24444'
          view.line_width = 4
          view.draw(GL_LINES, start_point, finish_point)
        end
        points.each { |point| draw_square_marker(view, point, 9, '#00a8c6') }
        draw_square_marker(view, points[@hover_index], 13, '#ffffff') if @hover_index
        if @snap_line && !@snap_line.empty?
          view.drawing_color = '#00a8c6'
          view.line_width = 4
          view.draw(GL_LINES, @snap_line)
        end
        if @alignment_lines && !@alignment_lines.empty?
          view.drawing_color = '#35c96f'
          view.line_width = 4
          @alignment_lines.each { |line| view.draw(GL_LINES, line) }
        end
        view.draw_text([22, 72], @snap_label, color: '#16873f') if @snap_label
      end
      def onCancel(_reason, view)
        view.model.select_tool(PlacementTool.new(@level))
        view.invalidate
      end
    end

    def centroid(polygon)
      [polygon.sum { |p| p[0] } / polygon.length.to_f, polygon.sum { |p| p[1] } / polygon.length.to_f]
    end

    def opposing_overlap(first, second)
      ax = first[:b][0] - first[:a][0]
      ay = first[:b][1] - first[:a][1]
      length = Math.hypot(ax, ay)
      return nil if length < 100
      ux = ax / length
      uy = ay / length
      cross = ((second[:b][0] - second[:a][0]) * uy - (second[:b][1] - second[:a][1]) * ux).abs
      return nil if cross > 0.03 * edge_length(second)
      normal_distance = ((second[:a][0] - first[:a][0]) * -uy + (second[:a][1] - first[:a][1]) * ux).abs
      return nil if normal_distance < 5 || normal_distance > 300
      projections = [second[:a], second[:b]].map { |point| (point[0] - first[:a][0]) * ux + (point[1] - first[:a][1]) * uy }
      from = [0.0, projections.min].max
      to = [length, projections.max].min
      return nil if to - from < 100
      a = [first[:a][0] + ux * from, first[:a][1] + uy * from]
      b = [first[:a][0] + ux * to, first[:a][1] + uy * to]
      nx = -uy
      ny = ux
      sign = ((second[:a][0] - first[:a][0]) * nx + (second[:a][1] - first[:a][1]) * ny) <=> 0
      shift = sign * normal_distance / 2.0
      {start_mm: [a[0] + nx * shift, a[1] + ny * shift], end_mm: [b[0] + nx * shift, b[1] + ny * shift], gap_mm: normal_distance}
    end

    def internal_wall_candidates(model, level)
      zones = records(model, level['id']).map do |_group, spec|
        polygon = spec['outline_mm']
        {spec: spec, centre: centroid(polygon), edges: polygon.each_index.map { |i| {a: polygon[i], b: polygon[(i + 1) % polygon.length]} }}
      end
      candidates = []
      zones.combination(2) do |first, second|
        first[:edges].product(second[:edges]).each do |a, b|
          overlap = opposing_overlap(a, b)
          next unless overlap
          vector = [overlap[:end_mm][0] - overlap[:start_mm][0], overlap[:end_mm][1] - overlap[:start_mm][1]]
          side = ->(centre) { vector[0] * (centre[1] - overlap[:start_mm][1]) - vector[1] * (centre[0] - overlap[:start_mm][0]) }
          left = side.call(first[:centre]) >= 0 ? first[:spec] : second[:spec]
          right = left.equal?(first[:spec]) ? second[:spec] : first[:spec]
          candidates << overlap.merge(left: left, right: right, ambiguous: !overlap[:gap_mm].between?(65.0, 180.0))
        end
      end
      unique = candidates.uniq do |candidate|
        candidate[:start_mm].map { |v| v.round }.sort + candidate[:end_mm].map { |v| v.round }.sort
      end
      unique.each do |candidate|
        midpoint = [(candidate[:start_mm][0] + candidate[:end_mm][0]) / 2.0,
                    (candidate[:start_mm][1] + candidate[:end_mm][1]) / 2.0]
        candidate[:base_mm] = slab_top_for(model, level, midpoint)
      end
      resolve_internal_wall_junctions(
        merge_collinear_internal_wall_candidates(
          align_collinear_internal_wall_candidates(
            resolve_internal_wall_junctions(unique)
          )
        )
      )
    end

    # Match the proven NatHERS generation rule: opposing zone edges first
    # resolve to their true centre-line intersections. SBG's wall junction
    # resolver can then mitre L corners and butt T branches because the wall
    # axes meet exactly instead of stopping at slightly different zone-box
    # corners.
    def resolve_internal_wall_junctions(candidates)
      resolved = candidates.map(&:dup)
      resolved.each_with_index do |candidate, index|
        ((index + 1)...resolved.length).each do |other_index|
          other = resolved[other_index]
          intersection = internal_line_intersection(candidate, other)
          next unless intersection
          next unless internal_point_near_segment?(intersection, candidate, 180.0)
          next unless internal_point_near_segment?(intersection, other, 180.0)

          %i[start_mm end_mm].each do |key|
            candidate[key] = intersection.dup if internal_point_distance(candidate[key], intersection) <= 180.0
            other[key] = intersection.dup if internal_point_distance(other[key], intersection) <= 180.0
          end
        end
      end
      resolved
    end

    def internal_line_intersection(first, second)
      point = first[:start_mm]
      vector = [first[:end_mm][0] - point[0], first[:end_mm][1] - point[1]]
      other_point = second[:start_mm]
      other_vector = [second[:end_mm][0] - other_point[0], second[:end_mm][1] - other_point[1]]
      cross = (vector[0] * other_vector[1]) - (vector[1] * other_vector[0])
      return nil if cross.abs < 1.0e-6

      delta = [other_point[0] - point[0], other_point[1] - point[1]]
      distance = ((delta[0] * other_vector[1]) - (delta[1] * other_vector[0])) / cross
      [point[0] + (distance * vector[0]), point[1] + (distance * vector[1])]
    end

    def internal_point_near_segment?(point, candidate, margin)
      a = candidate[:start_mm]
      b = candidate[:end_mm]
      length = Math.hypot(b[0] - a[0], b[1] - a[1])
      return false if length < 1.0

      ux = (b[0] - a[0]) / length
      uy = (b[1] - a[1]) / length
      along = ((point[0] - a[0]) * ux) + ((point[1] - a[1]) * uy)
      perpendicular = ((point[0] - a[0]) * -uy) + ((point[1] - a[1]) * ux)
      along.between?(-margin, length + margin) && perpendicular.abs <= 20.0
    end

    def internal_point_distance(first, second)
      Math.hypot(first[0] - second[0], first[1] - second[1])
    end

    def internal_candidate_length(candidate)
      internal_point_distance(candidate[:start_mm], candidate[:end_mm])
    end

    def internal_candidate_same_line?(first, second)
      first_length = internal_candidate_length(first)
      second_length = internal_candidate_length(second)
      return false if first_length < 1.0 || second_length < 1.0

      ux = (first[:end_mm][0] - first[:start_mm][0]) / first_length
      uy = (first[:end_mm][1] - first[:start_mm][1]) / first_length
      vx = (second[:end_mm][0] - second[:start_mm][0]) / second_length
      vy = (second[:end_mm][1] - second[:start_mm][1]) / second_length
      return false if (ux * vy - uy * vx).abs > Math.sin(2.degrees)

      distance = ((second[:start_mm][0] - first[:start_mm][0]) * -uy) +
                 ((second[:start_mm][1] - first[:start_mm][1]) * ux)
      distance.abs <= 15.0
    end

    def same_internal_wall_finish?(first, second)
      first[:base_mm].to_f == second[:base_mm].to_f &&
        [first[:left]['wet_area'], first[:right]['wet_area']] ==
          [second[:left]['wet_area'], second[:right]['wet_area']]
    end

    def align_collinear_internal_wall_candidates(candidates)
      aligned = candidates.map(&:dup)
      aligned.each_with_index do |candidate, index|
        ((index + 1)...aligned.length).each do |other_index|
          other = aligned[other_index]
          next unless candidate[:base_mm].to_f == other[:base_mm].to_f
          next unless internal_candidate_same_line?(candidate, other)

          length = internal_candidate_length(candidate)
          ux = (candidate[:end_mm][0] - candidate[:start_mm][0]) / length
          uy = (candidate[:end_mm][1] - candidate[:start_mm][1]) / length
          projections = [other[:start_mm], other[:end_mm]].map do |point|
            ((point[0] - candidate[:start_mm][0]) * ux) + ((point[1] - candidate[:start_mm][1]) * uy)
          end
          next if projections.min > length + 180.0 || projections.max < -180.0

          other[:start_mm] = [candidate[:start_mm][0] + (ux * projections[0]),
                              candidate[:start_mm][1] + (uy * projections[0])]
          other[:end_mm] = [candidate[:start_mm][0] + (ux * projections[1]),
                            candidate[:start_mm][1] + (uy * projections[1])]
        end
      end
      aligned
    end

    def merge_collinear_internal_wall_candidates(candidates)
      merged = candidates.map(&:dup)
      changed = true
      while changed
        changed = false
        merged.each_with_index do |candidate, index|
          next unless candidate

          ((index + 1)...merged.length).each do |other_index|
            other = merged[other_index]
            next unless other && same_internal_wall_finish?(candidate, other)
            next unless internal_candidate_same_line?(candidate, other)

            length = internal_candidate_length(candidate)
            ux = (candidate[:end_mm][0] - candidate[:start_mm][0]) / length
            uy = (candidate[:end_mm][1] - candidate[:start_mm][1]) / length
            projections = [other[:start_mm], other[:end_mm]].map do |point|
              ((point[0] - candidate[:start_mm][0]) * ux) + ((point[1] - candidate[:start_mm][1]) * uy)
            end.sort
            next if projections[0] > length + 180.0 || projections[1] < -180.0

            low = [0.0, projections[0]].min
            high = [length, projections[1]].max
            origin = candidate[:start_mm].dup
            candidate[:start_mm] = [origin[0] + (ux * low), origin[1] + (uy * low)]
            candidate[:end_mm] = [origin[0] + (ux * high), origin[1] + (uy * high)]
            merged[other_index] = nil
            changed = true
            break
          end
          break if changed
        end
        merged.compact!
      end
      merged
    end

    def preview_internal_walls(level)
      candidates = internal_wall_candidates(Sketchup.active_model, level)
      raise ArgumentError, 'No opposing room-zone edges were found across an internal wall gap.' if candidates.empty?
      Sketchup.active_model.select_tool(InternalWallPreviewTool.new(level, candidates))
    rescue ArgumentError => error
      UI.messagebox(error.message)
    end

    def slab_top_for(model, level, point)
      match = SlabStage.display_records(model, level['id']).find do |_group, spec|
        point_inside?(spec['outline_mm'], point)
      end
      match ? match.last['top_mm'].to_f : level['rl_mm'].to_f
    end

    def create_internal_walls(model, level, candidates)
      previous = model.entities.grep(Sketchup::Group).select do |group|
        next false if defined?(BuildingContext) && !BuildingContext.matches?(model,group)
        group.get_attribute(D, 'kind') == 'wall' && group.get_attribute(D, 'source') == 'zone_generated' &&
          group.get_attribute(D, 'external_envelope_level_id').to_s == level['id'].to_s
      end
      if previous.any? { |wall| Generators.wall_openings(wall).any? }
        raise ArgumentError, 'Zone-generated walls contain openings. Move or remove those openings before regenerating.'
      end
      created = []
      SolidBuildingGroupBuild.with_operation('SBG generate internal walls from room zones') do |m|
        previous.each { |wall| wall.erase! if wall.valid? }
        candidates.each do |candidate|
          midpoint = [(candidate[:start_mm][0] + candidate[:end_mm][0]) / 2.0, (candidate[:start_mm][1] + candidate[:end_mm][1]) / 2.0]
          base = slab_top_for(m, level, midpoint)
          points = [candidate[:start_mm], candidate[:end_mm]].map { |x, y| Geom::Point3d.new(x.mm, y.mm, base.mm) }
          left_wet = candidate[:left]['wet_area']
          right_wet = candidate[:right]['wet_area']
          exterior_side = left_wet && !right_wet ? 'Left' : 'Right'
          wall = Generators.create_wall(m, 'Internal timber frame - NSW', (level['default_wall_height_mm'] || 2700).to_f, exterior_side, points: points)
          parameters = Generators.wall_parameters(wall)
          side_a_wet = exterior_side == 'Left' ? left_wet : right_wet
          side_b_wet = exterior_side == 'Left' ? right_wet : left_wet
          parameters['external_finish_material_id'] = side_a_wet ? 'sbg.material.internal.villaboard.wet_area' : 'sbg.material.external.finish.default'
          parameters['external_finish_material_name'] = side_a_wet ? 'Villaboard Wet Area' : ''
          parameters['internal_lining_material_id'] = side_b_wet ? 'sbg.material.internal.villaboard.wet_area' : 'sbg.material.plasterboard.standard'
          parameters['internal_lining_material_name'] = side_b_wet ? 'Villaboard Wet Area' : ''
          Generators.store_wall_parameters(wall, parameters)
          Generators.rebuild_wall(m, wall)
          wall.name = "SB Internal Wall — #{candidate[:left]['name']} / #{candidate[:right]['name']}"
          wall.layer = m.layers["SBG_MODEL_#{level['id'].to_s.upcase.tr('-', '_')}"] || m.layers.add("SBG_MODEL_#{level['id'].to_s.upcase.tr('-', '_')}")
          wall.set_attribute(D, 'source', 'zone_generated')
          wall.set_attribute(D, 'external_envelope_level_id', level['id'])
          wall.set_attribute(D, 'zone_ids_json', [candidate[:left]['id'], candidate[:right]['id']].to_json)
          created << wall
        end
        WallJunctions.resolve(m) if defined?(WallJunctions)
        m.selection.clear
        created.each { |wall| m.selection.add(wall) }
      end
      created
    end

    class InternalWallPreviewTool
      def initialize(level, candidates)
        @level = level
        @candidates = candidates
        @busy = false
      end
      def activate
        red = @candidates.count { |candidate| candidate[:ambiguous] }
        Sketchup.status_text = "Internal wall preview: #{@candidates.length} pink run(s), #{red} red review run(s). Enter generates; Esc cancels."
      end
      def draw(view)
        @candidates.each do |candidate|
          view.drawing_color = candidate[:ambiguous] ? Sketchup::Color.new(230, 70, 60) : Sketchup::Color.new(236, 86, 164)
          view.line_width = 4
          z = @level['rl_mm'].to_f + 35
          points = [candidate[:start_mm], candidate[:end_mm]].map { |x, y| Geom::Point3d.new(x.mm, y.mm, z.mm) }
          view.draw(GL_LINES, points)
        end
      end
      def onKeyDown(key, _repeat, _flags, view)
        return unless [10, 13].include?(key) && !@busy
        @busy = true
        created = ZoneStage.create_internal_walls(Sketchup.active_model, @level, @candidates)
        UI.messagebox("Generated #{created.length} SBG internal wall run(s).")
        Sketchup.active_model.select_tool(nil)
        view.invalidate
      rescue StandardError => error
        @busy = false
        UI.messagebox("Internal wall generation failed: #{error.message}")
      end
      def onCancel(_reason, view)
        Sketchup.active_model.select_tool(nil)
        view.invalidate
      end
    end
  end

  if defined?(Sketchup::Overlay)
    class ZoneReviewOverlay < Sketchup::Overlay
      ID = 'solidbuildinggroup.sbg.zone_review'
      def initialize
        super(ID, 'SBG Room Zones', description: 'Keeps reviewed room zones visible in Zone View.')
      end
      def draw(view)
        model = view.model
        return unless TraceViewModes.trace_scene? && %w[zones ceilings].include?(TraceViewModes.mode(model))
        level = ZoneStage.active_level(model,require_unit:false) rescue nil
        return unless level
        ZoneStage.draw_review_zones(view, level['id'])
      end
      def getExtents
        Sketchup.active_model.bounds
      end
    end

    module ZoneReviewOverlayInstaller
      extend self
      def install(model = Sketchup.active_model)
        return unless model.respond_to?(:overlays)
        overlay = model.overlays.find { |item| item.overlay_id == ZoneReviewOverlay::ID }
        overlay ||= ZoneReviewOverlay.new
        model.overlays.add(overlay) unless model.overlays.find { |item| item.overlay_id == ZoneReviewOverlay::ID }
        overlay.enabled = true
        model.active_view.invalidate
        overlay
      end
    end
  end
end

SolidBuildingGroupBuild::ZoneReviewOverlayInstaller.install if defined?(SolidBuildingGroupBuild::ZoneReviewOverlayInstaller)
