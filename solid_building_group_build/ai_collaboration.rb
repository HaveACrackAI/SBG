# frozen_string_literal: true
require 'json'
require 'securerandom'
require_relative 'floor_outline' unless defined?(SolidBuildingGroupBuild::FloorOutline)

module SolidBuildingGroupBuild
  # Explicit AI concept workspace. Nothing here creates construction assemblies.
  module AICollaboration
    extend self
    D = 'solid_building_group_build'
    KIND = 'ai_concept_room'
    PAGE_KEY = 'ai_collaboration_scene'
    ITEM_TYPES = ['Room', 'Area', 'Circulation', 'Alfresco', 'Patio', 'Balcony', 'Porch', 'External area', 'Door', 'Cavity slider', 'Window', 'Note', 'Other'].freeze
    ROOM_FILL = [193, 229, 238].freeze
    CIRCULATION_FILL = [255, 235, 59].freeze
    LABEL_SIZE = 6

    def page(model)
      model.pages.find { |item| item.get_attribute(D, PAGE_KEY) == true }
    end

    def context(model, level_id, unit_id)
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      level = Array(setup['levels']).find { |item| item['id'].to_s == level_id.to_s }
      raise ArgumentError, 'Choose a project floor for the collaboration layout.' unless level
      choices = TraceViewModes.unit_choices(model)
      unless choices.empty? || choices.any? { |item| item[1].to_s == unit_id.to_s }
        raise ArgumentError, 'Choose one project dwelling, not All, for the collaboration layout.'
      end
      unit_id = nil if choices.empty?
      BuildingContext.level(model, level, unit_id).merge('unit_id' => unit_id)
    end

    def transaction(model, title)
      model.start_operation(title, true)
      result = yield
      model.commit_operation
      result
    rescue StandardError
      model.abort_operation
      raise
    end

    def tag(model, level)
      key = [level['unit_id'], level['id']].map { |v| v.to_s.unpack1('H*') }.join('_')
      # Existing finished-scene rules hide intent tags; no shared scene rule changes.
      name = "SBG_ZONES_AI_COLLABORATION_#{key}"
      layer = model.layers[name]
      folder = model.layers.folders.find { |item| item.name == 'Collaboration' } || model.layers.add_folder('Collaboration')
      if layer
        layer.folder = folder unless layer.folder == folder
        return layer
      end
      layer = model.layers.add(name)
      layer.folder = folder
      layer.page_behavior = LAYER_HIDDEN_BY_DEFAULT | LAYER_IS_HIDDEN_ON_NEW_PAGES
      model.pages.each { |item| item.set_visibility(layer, false) }
      layer
    end

    def open(model = Sketchup.active_model, level_id:, unit_id: nil, existing_workspace: false)
      AIWorkflowController.guard!(model, 'ai_collaboration') if defined?(AIWorkflowController) &&
        !(existing_workspace && model.pages.selected_page == page(model) && page(model))
      raise ArgumentError, 'Exit group editing before opening AI collaboration.' if model.active_path
      level = context(model, level_id, unit_id)
      transaction(model, 'Open SBG AI collaboration') do
        upgrade_trial_records(model)
        layer = tag(model, level)
        target = page(model)
        if !target && model.pages.any? { |item| item.name == 'AI Collaboration' }
          raise ArgumentError, 'An unrelated scene is already named AI Collaboration; rename it before continuing.'
        end
        target ||= model.pages.add('AI Collaboration')
        target.set_attribute(D, PAGE_KEY, true)
        target.set_attribute(D, 'ai_level_id', level['id'])
        target.set_attribute(D, 'ai_unit_id', level['unit_id'].to_s)
        target.use_camera = true
        target.use_hidden_layers = true
        apply_visibility(model, target, level, layer)
        target.use_section_planes = true
        z = level['rl_mm'].to_f.mm
        model.pages.selected_page = target
        model.entities.active_section_plane = nil
        model.active_view.camera = Sketchup::Camera.new([0, 0, z + 100.m], [0, 0, z], [0, 1, 0], false)
        layer.visible = true
        rows = visible_rooms(model)
        model.active_view.zoom(rows.map(&:first)) unless rows.empty?
        target.update(PAGE_USE_CAMERA | PAGE_USE_SECTION_PLANES)
      end
      model.select_tool(LayoutTool.new)
      level
    end

    def cycle_floor(model)
      level = active_context(model)
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      levels = setup.fetch('levels').select { |item| item['confirmed'] == true }
      index = levels.index { |item| item['id'] == level['id'] }
      return level unless index && levels.length > 1
      open(model, level_id: levels[(index + 1) % levels.length]['id'], unit_id: level['unit_id'], existing_workspace: true)
    end

    def apply_visibility(model, target, level, layer)
      groups = rooms(model, all: true).filter_map do |group, spec|
        group if spec['level_id'] == level['id'] && spec['unit_id'] == level['unit_id']
      end
      tags = groups.map(&:layer) | [layer, model.layers[0]]
      target.use_hidden_layers = true
      target.use_hidden_objects = true
      target.set_visibility(layer.folder, true) if layer.folder
      model.layers.each do |item|
        visible = tags.include?(item)
        target.set_visibility(item, visible)
        item.visible = visible if model.pages.selected_page == target && item != model.layers[0] && item.visible? != visible
      end
      visible_groups = groups.to_h { |group| [group, true] }
      model.entities.grep(Sketchup::Drawingelement).each do |entity|
        target.set_drawingelement_visibility(entity, visible_groups.key?(entity))
      end
    end

    def refresh_scene(model, target)
      return unless model.pages.selected_page == target && target == page(model)
      level = begin
        active_context(model)
      rescue ArgumentError
        Sketchup.status_text = 'Reopen AI Collaboration and select a valid floor and dwelling.'
        return
      end
      apply_visibility(model, target, level, tag(model, level))
      model.active_view.invalidate
    end

    def active_context(model)
      target = model.pages.selected_page
      raise ArgumentError, 'Open AI Collaboration before editing concept rooms.' unless target&.get_attribute(D, PAGE_KEY) == true
      context(model, target.get_attribute(D, 'ai_level_id'), target.get_attribute(D, 'ai_unit_id'))
    end

    def rooms(model, all: false)
      level = active_context(model) unless all
      model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.get_attribute(D, 'ai_concept_kind') == KIND
        next if group.get_attribute(D, 'ai_concept_retired', false)
        spec = JSON.parse(group.get_attribute(D, 'ai_concept_json'))
        next unless all || (spec['level_id'] == level['id'] && spec['unit_id'] == level['unit_id'])
        outline = spec['outline_mm'].map do |x, y|
          p = Geom::Point3d.new(x.mm, y.mm, 0).transform(group.transformation)
          [p.x.to_mm, p.y.to_mm]
        end
        [group, spec.merge('outline_mm' => outline)]
      end
    end

    def visible_rooms(model)
      rooms(model)
    end

    def put_room(model, name:, outline_mm:, existing: nil, item_type: 'Room')
      level = active_context(model)
      raise ArgumentError, 'Choose a supported concept item type.' unless ITEM_TYPES.include?(item_type)
      name = name.to_s.strip
      raise ArgumentError, 'Give the concept room a short name.' if name.empty? || name.length > 120
      outline = FloorOutline.validate(outline_mm)
      if existing
        row = visible_rooms(model).find { |group, _| group == existing }
        raise ArgumentError, 'That concept room belongs to another floor or workspace.' unless row
        raise ArgumentError, 'Edit this SBG door with the collaboration door action.' if row.last['door_spec'] && !block_given?
        level = context(model, row.last['level_id'], row.last['unit_id'])
      end
      scope = if existing && row.last['item_type'] == item_type
        zone_scope(row.last)
      elsif EXTERNAL_TYPES.include?(item_type)
        'external'
      else
        %w[Room Area Circulation].include?(item_type) ? 'internal' : 'annotation'
      end
      transaction(model, 'Edit SBG AI concept room') do
        build_room(model, level, name, outline, item_type, scope, existing) do |group, spec|
          yield group, spec if block_given?
          if !existing && rooms(model).length == 1
            model.active_view.zoom(group)
            page(model).update(PAGE_USE_CAMERA)
          end
        end
      end
    end

    def build_room(model, level, name, outline, item_type, scope, existing)
      group = existing || model.entities.add_group
      id = existing ? JSON.parse(group.get_attribute(D, 'ai_concept_json'))['id'] : SecureRandom.uuid
      group.entities.clear! if existing
      group.transformation = Geom::Transformation.translation([0, 0, (level['rl_mm'].to_f + 8).mm])
      face = group.entities.add_face(outline.map { |x, y| [x.mm, y.mm, 0] })
      raise ArgumentError, 'The concept room needs a simple closed boundary.' unless face
      face.reverse! if face.normal.z.negative?
      face.material = face.back_material = item_colour(item_type)
      label_triangle = FloorOutline.triangles(outline).max_by { |triangle| FloorOutline.area(triangle).abs }
      cx = label_triangle.sum(&:first) / 3.0
      cy = label_triangle.sum(&:last) / 3.0
      spec = {'id' => id, 'name' => name, 'item_type' => item_type, 'zone_scope' => scope, 'level_id' => level['id'], 'unit_id' => level['unit_id'], 'outline_mm' => outline}
      label = group.entities.add_text(caption(spec, outline), [cx.mm, cy.mm, 1.mm])
      style_label(label)
      group.name = "AI Concept — #{name}"
      group.layer = tag(model, level)
      if model.pages.selected_page == page(model) && active_context(model).values_at('id', 'unit_id') == level.values_at('id', 'unit_id')
        page(model).set_visibility(group.layer, true)
        page(model).set_drawingelement_visibility(group, true)
        group.layer.visible = true
      end
      group.set_attribute(D, 'ai_concept_kind', KIND)
      group.set_attribute(D, 'plan_graphics_source', 'ai_collaboration')
      group.set_attribute(D, 'ai_concept_json', spec.to_json)
      yield group, spec if block_given?
      group
    end

    def sync_room_zone(model, previous, spec)
      return unless page(model) && spec['id'] && spec['level_id']
      choices = TraceViewModes.unit_choices(model)
      return unless choices.empty? || choices.any? { |_, id| id.to_s == spec['unit_id'].to_s }
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      return unless Array(setup['levels']).any? { |item| item['id'].to_s == spec['level_id'].to_s }
      level = context(model, spec['level_id'], spec['unit_id'])
      candidates = rooms(model, all: true).select do |_, room|
        room['level_id'] == level['id'] && room['unit_id'] == level['unit_id'] &&
          zone_scope(room) == 'internal'
      end
      linked = candidates.find { |group, _| group.get_attribute(D, 'collaboration_zone_id') == spec['id'] }
      if !linked
        wanted = (previous || spec)['name'].to_s
        same_name = candidates.select do |group, room|
          group.get_attribute(D, 'collaboration_zone_id').to_s.empty? && room['name'].to_s.casecmp?(wanted)
        end
        return unless same_name.length == 1
        linked = same_name.first
      end
      group, room = linked
      source = previous || spec
      baseline = group.get_attribute(D, 'collaboration_zone_baseline') || [source['name'], source['outline_mm']].to_json
      outline = FloorOutline.validate(spec.fetch('outline_mm'))
      current = zone_geometry(room['name'], room['outline_mm'])
      incoming = zone_geometry(spec['name'], outline)
      if current != incoming
        return unless current == zone_geometry(*JSON.parse(baseline))
        build_room(model, level, spec['name'], outline, room['item_type'], 'internal', group)
      end
      group.set_attribute(D, 'collaboration_zone_id', spec['id'])
      group.set_attribute(D, 'collaboration_zone_baseline', [spec['name'], outline].to_json)
    end

    def zone_geometry(name, outline)
      [name, outline.map { |x, y| [x.round(3), y.round(3)] }]
    end

    alias put_item put_room

    def start
      model = Sketchup.active_model
      setup = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}'))
      levels = Array(setup['levels'])
      raise ArgumentError, 'Set up the project floors first.' if levels.empty?
      units = TraceViewModes.unit_choices(model)
      floor_choices = levels.map { |v| "#{v['name']} [#{v['id']}]" }
      unit_choices = units.empty? ? ['Single dwelling'] : units.map { |title, id| "#{title} [#{id}]" }
      input = UI.inputbox(['Floor', 'Dwelling'], [floor_choices.first, unit_choices.first], [floor_choices.join('|'), unit_choices.join('|')], 'Start AI Collaboration')
      return unless input
      level = levels.fetch(floor_choices.index(input[0]))
      unit = units.empty? ? nil : units.fetch(unit_choices.index(input[1]))[1]
      open(model, level_id: level['id'], unit_id: unit)
    rescue ArgumentError, JSON::ParserError => error
      UI.messagebox(error.message)
    end

    class LayoutTool
      def workspace?(view)
        return true if view.model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true
        @row = @from = @to = nil
        view.model.select_tool(nil)
        false
      end

      def activate
        Sketchup.status_text = 'AI Collaboration: drag an item to move it. Double-click to rename/resize. Right-click to add a room, door/window marker or note. Esc exits.'
      end

      def point(view, x, y)
        level = AICollaboration.active_context(view.model)
        Geom.intersect_line_plane(view.pickray(x, y), [[0, 0, (level['rl_mm'].to_f + 8).mm], Z_AXIS])
      end

      def pick(view, x, y)
        p = point(view, x, y)
        p && AICollaboration.visible_rooms(view.model).sort_by { |_, s| s['item_type'] == 'Envelope' ? 0 : 1 }.reverse.find { |_, s| FloorOutline.contains?(s['outline_mm'], [p.x.to_mm, p.y.to_mm]) }
      end

      def onLButtonDown(_flags, x, y, view)
        return unless workspace?(view)
        @row = pick(view, x, y)
        @from = point(view, x, y) if @row
      end

      def onMouseMove(_flags, x, y, view)
        return unless workspace?(view)
        @hover_row = pick(view, x, y)
        return unless @row && @from
        @to = point(view, x, y)
        view.invalidate
      end

      def draw(view)
        return unless view.model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true
        return unless @row && @from && @to
        delta = @to - @from
        level = AICollaboration.active_context(view.model)
        points = @row.last['outline_mm'].map { |x, y| Geom::Point3d.new(x.mm, y.mm, (level['rl_mm'].to_f + 10).mm) + delta }
        view.drawing_color = 'Blue'
        view.draw(GL_LINE_LOOP, points)
      end

      def onLButtonUp(_flags, x, y, view)
        current = AICollaboration.visible_rooms(view.model).any? { |group, _| @row && group == @row.first }
        if current && @row && @from
          finish = point(view, x, y)
          if finish
            AICollaboration.transaction(view.model, 'Move AI concept room') { @row.first.transform!(Geom::Transformation.translation(finish - @from)) }
          end
        end
        @row = @from = @to = nil
        view.invalidate
      rescue ArgumentError
        @row = @from = @to = nil
        view.invalidate
      end

      def edit(view, row = nil)
        model = view.model
        AICollaboration.active_context(model)
        spec = row && row.last
        outline = spec && spec['outline_mm']
        placed = AICollaboration.rooms(model).flat_map { |_, room| room['outline_mm'] }
        left = outline ? outline.map(&:first).min : (placed.empty? ? 0 : placed.map(&:first).max + 500)
        bottom = outline ? outline.map(&:last).min : (placed.empty? ? 0 : placed.map(&:last).min)
        width = outline ? outline.map(&:first).max - left : 3000
        depth = outline ? outline.map(&:last).max - bottom : 4000
        values = MeasurementUnits.inputbox(['Label', 'Width (mm)', 'Depth (mm)', 'Concept type'], [spec ? spec['name'] : 'Living', width, depth, spec ? spec.fetch('item_type', 'Room') : 'Room'], ['', '', '', ITEM_TYPES.join('|')], 'AI collaboration item', lengths: [1, 2])
        return unless values
        w, h = Float(values[1]), Float(values[2])
        raise ArgumentError, 'Room dimensions must be positive.' unless w.finite? && h.finite? && w > 0 && h > 0
        shape = if outline
          outline.map { |x, y| [left + (x - left) * w / width, bottom + (y - bottom) * h / depth] }
        else
          [[left, bottom], [left+w, bottom], [left+w, bottom+h], [left, bottom+h]]
        end
        AICollaboration.put_item(model, name: values[0], outline_mm: shape, existing: row&.first, item_type: values[3])
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end

      def onLButtonDoubleClick(_flags, x, y, view)
        return unless workspace?(view)
        row = pick(view, x, y)
        @row = @from = @to = nil
        if row
          edit(view, row) unless row.last['door_spec']
          edit_door(view, row) if row.last['door_spec']
        end
      end

      def rename(view, row)
        current = AICollaboration.visible_rooms(view.model).find { |group, _| group == row.first }
        return unless current
        input = UI.inputbox(['Zone name'], [current.last['name']], 'Rename collaboration zone')
        return unless input
        AICollaboration.rename_item(view.model, row.first, input.first)
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end

      def getMenu(menu, *args)
        return unless Sketchup.active_model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true
        @hover_row = pick(args[3], args[1], args[2]) if args.length >= 4
        menu.add_item('Add collaboration item') { edit(Sketchup.active_model.active_view) }
        menu.add_item('Add SBG hinged door / cavity slider') { edit_door(Sketchup.active_model.active_view) }
        if @hover_row
          row = @hover_row
          menu.add_item('Rename zone') { rename(Sketchup.active_model.active_view, row) }
          menu.add_item('Reshape boundary') { Sketchup.active_model.select_tool(BoundaryTool.new(Sketchup.active_model, row)) } unless row.last['door_spec']
          menu.add_item('Edit item details') { row.last['door_spec'] ? edit_door(Sketchup.active_model.active_view, row) : edit(Sketchup.active_model.active_view, row) }
          menu.add_item('Remove collaboration item') do
            model = Sketchup.active_model
            if AICollaboration.visible_rooms(model).any? { |group, _| group == row.first }
              AICollaboration.transaction(model, 'Remove collaboration item') { model.entities.erase_entities(row.first) }
            end
          end
        end
        menu.add_item('Add whole-house example to empty layout') do
          begin
            AICollaboration.example_layout(Sketchup.active_model)
          rescue ArgumentError => error
            UI.messagebox(error.message)
          end
        end
      end

      def edit_door(view, row = nil)
        spec = row ? row.last.fetch('door_spec') : {'family'=>'internal_hinged','width_mm'=>900,'height_mm'=>2100,'swing_position'=>'inside_left'}
        values = MeasurementUnits.inputbox(['Label', 'Door', 'Opening width (mm)', 'Height (mm)', 'Handing'],
          [row ? row.last['name'] : 'D1', DOOR_FAMILIES.key(spec['family']), spec['width_mm'], spec['height_mm'], spec['swing_position']],
          ['', DOOR_FAMILIES.keys.join('|'), '', '', 'inside_left|inside_right|outside_left|outside_right'], 'Collaboration SBG door', lengths: [2,3])
        return unless values
        AICollaboration.put_door(view.model, name: values[0], family: DOOR_FAMILIES.fetch(values[1]),
          width_mm: values[2], height_mm: values[3], swing_position: values[4], existing: row&.first)
      rescue ArgumentError => error
        UI.messagebox(error.message)
      end

      def onCancel(_reason, view)
        @row = @from = @to = nil
        view.model.select_tool(nil)
        view.invalidate
      end
    end

    class EditPicker < LayoutTool
      def activate
        Sketchup.status_text = 'Collaboration Pencil: click a zone for corner, edge and centre handles. Right-click to rename; click an SBG door to edit it.'
      end

      def onLButtonDown(flags, x, y, view)
        return unless workspace?(view)
        row = pick(view, x, y)
        return unless row
        row.last['door_spec'] ? edit_door(view, row) : view.model.select_tool(BoundaryTool.new(view.model, row))
      end

      def onLButtonUp(*); end
    end

    module PencilRouting
      def edit
        model = Sketchup.active_model
        if model.pages.selected_page&.get_attribute(D, PAGE_KEY) == true
          model.select_tool(EditPicker.new)
        else
          super
        end
      end
    end
  end
end
require_relative 'ai_collaboration_boundary'
require_relative 'ai_collaboration_doors'
require_relative 'ai_collaboration_example'
require_relative 'ai_collaboration_outline'
SolidBuildingGroupBuild::ToolPalette.singleton_class.prepend(SolidBuildingGroupBuild::AICollaboration::PencilRouting) unless
  SolidBuildingGroupBuild::ToolPalette.singleton_class.ancestors.include?(SolidBuildingGroupBuild::AICollaboration::PencilRouting)
