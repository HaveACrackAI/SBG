# frozen_string_literal: true
require_relative 'manual_trace_policy'
require_relative 'measurement_units'
require_relative 'rectangle_placement'
require_relative 'construction_defaults'
require_relative 'wall_library'

module SolidBuildingGroupBuild
  class ExternalEnvelopeTool
    SNAP_PIXELS = 14.0
    DELETE_KEYS = [46, 127].freeze
    D = 'solid_building_group_build'

    class << self
      def drafts
        @drafts ||= {}
      end

      def store_draft(level_id, points)
        drafts[level_id.to_s] = points.map(&:clone)
      end

      def draft_for(level_id)
        drafts[level_id.to_s]
      end

      def clear_drafts
        @drafts = {}
        @active_data = nil
      end

      def active_workflow?
        @active_data.is_a?(Hash)
      end

      def activate_for_page(model, page)
        return unless active_workflow? && page
        level_id = page.get_attribute(D, 'trace_level_id').to_s
        levels = TraceSetup.positioned_levels(@active_data)
        index = levels.index { |level| level['id'].to_s == level_id }
        start(model, @active_data, index) if index
      end
    end

    def self.start(model, data, level_index = 0)
      if data.dig('drawing_packets', 'architectural', 'plan_area_registration_required')
        require_relative 'unit_perimeter_workflow'
        UnitPerimeterWorkflow.start(model, data)
        return
      end
      @active_data = data
      levels = TraceSetup.positioned_levels(data)
      return if levels.empty? || level_index >= levels.length

      level = levels[level_index]
      packet = Array(data.dig('drawing_packets', 'architectural', 'levels')).find { |row| row['id'].to_s == level['id'].to_s } || {}
      page = TraceSetup.find_page(model) { |candidate| candidate.get_attribute(D, 'trace_level_id').to_s == level['id'].to_s }
      model.pages.selected_page = page if page && model.pages.selected_page != page
      TraceSetup.apply_trace_scene(model, page) if page
      model.select_tool(new(model, data, level.merge(packet), level_index, levels.length))
    end

    def initialize(model, data, level, level_index, level_count)
      @model, @data, @level = model, data, level
      @level_index, @level_count = level_index, level_count
      @z = level['rl_mm'].to_f.mm
      draft = self.class.draft_for(level['id'])
      @points = draft && draft.length >= 3 ? draft.map(&:clone) : []
      proposal = level['external_footprint_proposal'] || {}
      @snap_x = Array(proposal['snap_x_mm']).map(&:to_f)
      @snap_y = Array(proposal['snap_y_mm']).map(&:to_f)
      @input = Sketchup::InputPoint.new
    end

    def activate
      @hover = @selected = @cursor = @active_anchor = nil
      @snap_line = nil
      @alignment_lines = []
      @last_measurement_commit = nil
      references = ZoneStage.records(@model, @level['id']).flat_map do |_group, spec|
        Array(spec['outline_mm']).map { |x,y| Geom::Point3d.new(x.mm,y.mm,@z) }
      end
      @zone_alignment = RectanglePlacement.new(@z, reference_points: references) {}
      Sketchup.status_text = "SBG external perimeter — #{@level['name']}: click a cyan corner, aim it, then click or type an exact edge length; double-click adds; Delete removes; Enter confirms."
      Sketchup.vcb_label = "Edge length (#{MeasurementUnits.length_unit_label})"
      Sketchup.vcb_value = ''
      if @points.empty?
        @rectangle = RectanglePlacement.new(@z, reference_points: references, snap: rectangle_snap) do |points|
          @points = points
          @rectangle = nil
          Sketchup.status_text = 'Perimeter placed. Adjust corners or type edge lengths; Enter confirms.'
        end
      end
    end

    def rectangle_snap
      proc do |view, x=nil, y=nil|
        if view == :locked_axes
          @rectangle_locked_axes || []
        else
          @snap_label = nil
          raw = point_on_plane(view.pickray(x,y))
          point = raw && snap_to_axes(view,raw,x,y)
          @rectangle_locked_axes = []
          if point
            @rectangle_locked_axes = %i[x y].select { |axis| (point.public_send(axis)-raw.public_send(axis)).abs > 0.001.mm }
          else
            @input.pick(view,x,y)
            if @input.valid?
              point = Geom::Point3d.new(@input.position.x,@input.position.y,@z)
              @rectangle_locked_axes = %i[x y] if @input.degrees_of_freedom < 2
            end
          end
          point || raw
        end
      end
    end

    def onLButtonUp(flags,x,y,view)
      @rectangle&.onLButtonUp(flags,x,y,view)
    end

    def enableVCB?; true; end

    def deactivate(view)
      self.class.store_draft(@level['id'], @points) if @points && @points.length >= 3
      view.invalidate
    end

    def onMouseMove(_flags, x, y, view)
      return @rectangle.onMouseMove(_flags,x,y,view) if @rectangle
      if @selected
        @cursor = snapped_point(view, x, y)
        @alignment_lines = alignment_lines(@selected, @cursor)
        if @cursor
          previous = (@selected - 1) % @points.length
          following = (@selected + 1) % @points.length
          original = @points[@selected]
          neighbours = [previous, following]
          aligned = neighbours.select { |index| orthogonal?(@cursor, @points[index]) }
          @active_anchor = measurement_anchor(@points, @selected, @cursor, aligned.empty? ? neighbours : aligned)
          Sketchup.vcb_value = MeasurementUnits.format_length_mm(@cursor.distance(@points[@active_anchor]).to_mm)
        end
        view.tooltip = @snap_label || (@input.tooltip if @input.valid?)
      else
        @hover = nearest_vertex(view, x, y)
        @alignment_lines = []
      end
      view.invalidate
    end

    def measurement_anchor(points, selected, cursor, candidates)
      original = points[selected]
      movement = cursor - original
      if candidates.length == 2 && movement.length > 0.01.mm
        first, second = candidates.map { |index| points[index] - original }
        # A double-click inserts a corner between two collinear endpoints.
        # Both edge lengths then change equally, so the old max-change rule
        # picked whichever neighbour happened to come first in the polygon.
        # Extend from the endpoint behind the direction the user is drawing.
        if first.valid? && second.valid? && first.parallel?(second) && first.dot(second) < 0
          return candidates.max_by { |index| (original - points[index]).dot(movement) }
        end
      end
      candidates.max_by { |index| (original.distance(points[index]) - cursor.distance(points[index])).abs }
    end

    def onLButtonDown(flags, x, y, view)
      return @rectangle.onLButtonDown(flags,x,y,view) if @rectangle
      onMouseMove(flags, x, y, view)
      unless @selected
        unless @hover
          edge = nearest_edge(view, x, y)
          return unless edge
          length = @points[edge].distance(@points[(edge + 1) % @points.length]).to_mm.round(1)
          Sketchup.vcb_label = "Line length (#{MeasurementUnits.length_unit_label})"
          Sketchup.vcb_value = MeasurementUnits.format_length_mm(length)
          Sketchup.status_text = "Selected line: #{MeasurementUnits.format_length_mm(length)}. Click another line to measure, or a corner to move."
          view.invalidate
          return
        end
        return unless @hover
        Sketchup.vcb_label = "Edge length (#{MeasurementUnits.length_unit_label})"
        @selected = @hover
        @cursor = @points[@selected].clone
        Sketchup.status_text = 'Move the selected corner to the cyan plan snap, then click. Enter confirms this level.'
        return
      end
      return UI.beep unless @cursor
      @points[@selected] = @cursor.clone
      @selected = @hover = @cursor = @active_anchor = nil
      @snap_line = nil
      @alignment_lines = []
      Sketchup.vcb_value = ''
      Sketchup.status_text = 'Corner moved. Select another corner, or press Enter when this perimeter is correct.'
      view.invalidate
    end

    def onLButtonDoubleClick(_flags, x, y, view)
      return true if @rectangle
      return true if @selected
      index = nearest_edge(view, x, y)
      point = point_on_plane(view.pickray(x, y))
      return true unless index && point
      a, b = @points[index], @points[(index + 1) % @points.length]
      vector = b - a
      ratio = vector.dot(vector).zero? ? 0.5 : ((point - a).dot(vector) / vector.dot(vector))
      ratio = [[ratio, 0.02].max, 0.98].min
      @points.insert(index + 1, Geom.linear_combination(1.0 - ratio, a, ratio, b))
      @hover = index + 1
      Sketchup.status_text = 'Corner added. Move it if needed, or press Enter when this perimeter is correct.'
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
      return UI.beep if @rectangle
      raise ArgumentError, 'Select a cyan corner and aim the drag first.' unless @selected && @cursor && @active_anchor
      target = parse_length_expression(text)
      raise ArgumentError, 'Enter a positive edge length.' unless target.finite? && target > 0
      anchor = @points[@active_anchor]
      cursor = @cursor.clone
      unless orthogonal?(anchor, cursor)
        dx = cursor.x - anchor.x
        dy = cursor.y - anchor.y
        cursor = dx.abs >= dy.abs ? Geom::Point3d.new(cursor.x, anchor.y, @z) : Geom::Point3d.new(anchor.x, cursor.y, @z)
      end
      vector = cursor - anchor
      raise ArgumentError, 'Move the corner in the required direction before typing its length.' if vector.length < 0.01.mm
      vector.length = target.mm
      @points[@selected] = anchor.offset(vector)
      @selected = @hover = @cursor = @active_anchor = nil
      @snap_line = @snap_label = nil
      @alignment_lines = []
      @last_measurement_commit = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Sketchup.vcb_value = ''
      Sketchup.status_text = "Perimeter edge set to #{MeasurementUnits.format_length_mm(target)}. Adjust another corner or press Enter to confirm."
      view.invalidate
    rescue ArgumentError => error
      UI.messagebox(error.message)
    end

    def onKeyDown(key, _repeat, _flags, view)
      return false if @rectangle
      if DELETE_KEYS.include?(key) && @hover && @points.length > 3
        @points.delete_at(@hover)
        @hover = nil
        Sketchup.status_text = 'Corner removed. Press Enter when this perimeter is correct.'
        view.invalidate
        return true
      end
      return false unless key == 13
      return false if @selected || measurement_enter?
      apply(view)
      true
    end

    def onReturn(view)
      return if @rectangle
      return if @selected || measurement_enter?
      apply(view)
    end

    def measurement_enter?
      @last_measurement_commit &&
        (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_measurement_commit) < 0.35
    end

    def onCancel(_reason, view)
      return @rectangle.reset if @rectangle&.started?
      view.invalidate
      @model.select_tool(nil)
    end

    def draw(view)
      return unless current_trace_level_id == @level['id'].to_s
      return @rectangle.draw(view) if @rectangle
      final_level = @level_index + 1 >= @level_count
      action = final_level ? 'Enter generates both accepted levels' : 'Enter stores Ground and opens Level 1'
      view.draw_text([22, 22], "#{@level['name']} perimeter", color: '#007f98')
      view.draw_text([22, 44], "Click corner • Double-click edge • Delete removes • #{action}", color: '#263238')
      display = @points.dup
      @zone_alignment&.draw_alignment(view, @cursor) if @selected
      display[@selected] = @cursor if @selected && @cursor
      view.drawing_color = '#00a8c6'
      view.line_width = 2
      view.draw(GL_LINE_LOOP, display)
      display.each { |point| draw_square_marker(view, point, 9, '#00a8c6') }
      draw_square_marker(view, display[@hover], 13, '#ffffff') if @hover
      draw_square_marker(view, @cursor, 14, '#00a8c6') if @cursor
      if @snap_line
        view.drawing_color = '#00a8c6'
        view.line_width = 4
        view.draw(GL_LINES, @snap_line)
      end
      if @alignment_lines && !@alignment_lines.empty?
        view.drawing_color = '#35c96f'
        view.line_width = 4
        @alignment_lines.each { |line| view.draw(GL_LINES, line) }
        view.draw_text([22, 72], '90° / parallel alignment locked', color: '#16873f')
      end
      off_square = 0
      display.each_with_index do |a, index|
        b = display[(index + 1) % display.length]
        square = orthogonal?(a, b)
        off_square += 1 unless square
        view.drawing_color = square ? '#35c96f' : '#e24444'
        view.line_width = 4
        view.draw(GL_LINES, [a, b])
      end
      view.draw_text([22, 94], "#{off_square} out-of-square edge#{off_square == 1 ? '' : 's'} shown red", color: '#b51f1f') if off_square.positive?
    end

    private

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

    def current_trace_level_id
      @model.pages.selected_page&.get_attribute(D, 'trace_level_id').to_s
    end

    def initial_points(level)
      draft = self.class.draft_for(level['id'])
      return draft.map(&:clone) if draft && draft.length >= 3
      path = Array(level.dig('external_footprint_proposal', 'path_mm')).map { |xy| Geom::Point3d.new(xy[0].to_f.mm, xy[1].to_f.mm, @z) }
      path.pop if path.length > 3 && path.first.distance(path.last) < 0.1.mm
      return path if path.length >= 3

      evidence = level['plan_evidence'] || {}
      anchors = Array(evidence['rooms']).map { |row| row['centre_mm'] } +
                Array(evidence['opening_callouts']).map { |row| row['anchor_mm'] } +
                Array(evidence['door_callouts']).map { |row| row['anchor_mm'] }
      anchors = anchors.select { |xy| Array(xy).length == 2 }
      raise "No editable footprint evidence was recovered for #{level['name']}." if anchors.empty?
      xs, ys = anchors.map { |xy| xy[0].to_f }, anchors.map { |xy| xy[1].to_f }
      x0, x1 = (xs.min - 1500.0).round(-2), (xs.max + 1500.0).round(-2)
      y0, y1 = (ys.min - 1500.0).round(-2), (ys.max + 1500.0).round(-2)
      [[x0, y0], [x1, y0], [x1, y1], [x0, y1]].map { |x, y| Geom::Point3d.new(x.mm, y.mm, @z) }
    end

    def nearest_vertex(view, x, y)
      best = @points.each_with_index.min_by { |point, _index| screen_distance(view, point, x, y) }
      best && screen_distance(view, best[0], x, y) <= SNAP_PIXELS ? best[1] : nil
    end

    def nearest_edge(view, x, y)
      best = @points.each_with_index.map do |a, index|
        b = @points[(index + 1) % @points.length]
        sa, sb = view.screen_coords(a), view.screen_coords(b)
        dx, dy = sb.x - sa.x, sb.y - sa.y
        denominator = dx * dx + dy * dy
        next if denominator <= 0.01
        ratio = [[((x - sa.x) * dx + (y - sa.y) * dy) / denominator.to_f, 0.0].max, 1.0].min
        [Math.hypot(sa.x + ratio * dx - x, sa.y + ratio * dy - y), index]
      end.compact.min_by(&:first)
      best && best[0] <= SNAP_PIXELS ? best[1] : nil
    end

    def screen_distance(view, point, x, y)
      screen = view.screen_coords(point)
      Math.hypot(screen.x - x, screen.y - y)
    end

    def snapped_point(view, x, y)
      @snap_line = @snap_label = nil
      raw = point_on_plane(view.pickray(x, y))
      return nil unless raw
      point = snap_to_axes(view, raw, x, y)
      locked = point ? %i[x y].select { |axis| (point.public_send(axis)-raw.public_send(axis)).abs.to_f > 0.001.mm.to_f } : []
      unless point
        @input.pick(view, x, y)
        if @input.valid?
          point = Geom::Point3d.new(@input.position.x, @input.position.y, @z)
          locked = %i[x y] if @input.degrees_of_freedom < 2
        end
      end
      point ||= raw
      square = snap_to_square(view, point, x, y)
      candidate = square || point
      if square
        neighbours = [@points[(@selected-1)%@points.length], @points[(@selected+1)%@points.length]]
        locked |= %i[x y].select { |axis| neighbours.any? { |p| (p.public_send(axis)-square.public_send(axis)).abs < 0.001.mm } }
      end
      @zone_alignment ? @zone_alignment.aligned_point(candidate,view,lock_axes:locked) : candidate
    end

    def snap_to_axes(view, raw, mouse_x, mouse_y)
      point = raw.clone
      snapped = false
      x_match = @snap_x.map { |value| [(view.screen_coords(Geom::Point3d.new(value.mm, raw.y, @z)).x - mouse_x).abs, value] }.min
      y_match = @snap_y.map { |value| [(view.screen_coords(Geom::Point3d.new(raw.x, value.mm, @z)).y - mouse_y).abs, value] }.min
      if x_match && x_match[0] <= SNAP_PIXELS
        point.x = x_match[1].mm
        snapped = true
      end
      if y_match && y_match[0] <= SNAP_PIXELS
        point.y = y_match[1].mm
        snapped = true
      end
      @snap_label = 'Plan wall line' if snapped
      snapped ? point : nil
    end

    def snap_to_square(view, point, mouse_x, mouse_y)
      return nil unless @selected
      previous = @points[(@selected - 1) % @points.length]
      following = @points[(@selected + 1) % @points.length]
      choices = [
        [Geom::Point3d.new(previous.x, point.y, @z), 1],
        [Geom::Point3d.new(following.x, point.y, @z), 1],
        [Geom::Point3d.new(point.x, previous.y, @z), 1],
        [Geom::Point3d.new(point.x, following.y, @z), 1],
        [Geom::Point3d.new(previous.x, following.y, @z), 2],
        [Geom::Point3d.new(following.x, previous.y, @z), 2]
      ].reject { |candidate, _count| candidate.distance(previous) < 25.mm || candidate.distance(following) < 25.mm }
      ranked = choices.map do |candidate, count|
        distance = screen_distance(view, candidate, mouse_x, mouse_y)
        [distance - (count == 2 ? 2.0 : 0.0), distance, candidate]
      end.min_by(&:first)
      return nil unless ranked && ranked[1] <= SNAP_PIXELS
      result = ranked[2]
      @snap_label = '90° square lock'
      @snap_line = alignment_lines(@selected, result).flatten(1)
      result
    end

    def point_on_plane(ray)
      Geom.intersect_line_plane(ray, [Geom::Point3d.new(0, 0, @z), Z_AXIS])
    end

    def orthogonal?(a, b)
      (a.x - b.x).abs <= 1.mm || (a.y - b.y).abs <= 1.mm
    end

    def alignment_lines(index, cursor)
      return [] unless cursor && @points.length >= 3
      previous = @points[(index - 1) % @points.length]
      following = @points[(index + 1) % @points.length]
      [[previous, cursor], [cursor, following]].select { |a, b| orthogonal?(a, b) }
    end

    def signed_area(points)
      points.each_with_index.sum { |point, index| point.x.to_f * points[(index + 1) % points.length].y.to_f - points[(index + 1) % points.length].x.to_f * point.y.to_f } / 2.0
    end

    def existing_wall_profile
      existing = @model.entities.grep(Sketchup::Group).select do |group|
        group.get_attribute(Generators::DICTIONARY, 'kind') == 'wall' &&
          Generators.wall_parameters(group).fetch('classification', 'external') == 'external'
      end
      existing.map { |group| group.get_attribute(Generators::DICTIONARY, 'profile') }.compact.tally.max_by(&:last)&.first
    end

    def perimeter_default
      choices = ConstructionDefaults.project(@model)
      slot = ConstructionDefaults.wall_slot(existing_wall_profile)
      choices.dig(slot, 'specification') || choices.dig('brick_wall', 'specification') || choices.dig('clad_wall', 'specification')
    end

    def wall_profile
      specification = perimeter_default
      return SolidBuildingGroupBuild::WALL_TYPE_TO_PROFILE.fetch(specification.fetch('fields').fetch('wall_type')) if specification
      existing_wall_profile || 'Brick veneer - NSW'
    end

    def perimeter_parameters(profile, height, side)
      specification = perimeter_default
      return nil unless specification
      fields = specification.fetch('fields')
      parameters = Generators.default_wall_parameters(profile, height, side)
      %w[header_height_mm external_cavity_mm top_profile_pitch_degrees stud_spacing_mm nog_spacing_mm external_finish_down_mm external_finish_up_mm].each do |key|
        next unless fields.key?(key)
        number = Float(fields[key])
        raise ArgumentError, 'Default wall dimensions must be finite.' unless number.finite?
        parameters[key] = number
      end
      %w[load_bearing top_profile frame_type ceiling_junction cornice_sides].each { |key| parameters[key] = fields[key] if fields.key?(key) }
      parameters['top_plate_count'] = Integer(fields['top_plate_count']) if fields.key?('top_plate_count')
      parameters['construction_type'] = fields.fetch('wall_type').downcase.tr(' ', '_') unless Catalogue.walls.fetch(profile)[:masonry_leaves_mm]
      {'external_material'=>'external_finish', 'internal_lining'=>'internal_lining', 'framing_material'=>'framing', 'internal_masonry'=>'internal_masonry'}.each do |field, prefix|
        next unless fields.key?(field)
        record = LibraryAdapter.texture_record(fields[field])
        parameters[prefix+'_material_name'] = fields[field]
        parameters[prefix+'_material_id'] = record && record['id']
        if field == 'framing_material' && record
          dimensions = LibraryAdapter.section_dimensions(record)
          parameters['stud_depth_mm'], parameters['stud_width_mm'] = dimensions if dimensions
        end
      end
      parameters = WallLibrary.apply(parameters, JSON.generate(specification['assembly'])) if specification['assembly']
      if profile == 'Bagged brick veneer - NSW' || Catalogue.walls.fetch(profile)[:masonry_leaves_mm]
        parameters = BaggedBrick.apply_finish(parameters, parameters['external_finish_material_id'], fields.fetch('masonry_finish', 'None'), fields['masonry_finish_colour_hex'], fields['masonry_finish_texture_id'])
      end
      parameters
    end

    def centreline(profile, parameters = nil)
      area = signed_area(@points)
      raise 'The perimeter has no area.' if area.abs < 1.mm * 1.mm
      closed = @points + [@points.first]
      thickness = parameters && parameters['overall_thickness_mm']
      half = thickness ? thickness.to_f.mm / 2.0 : Catalogue.walls.fetch(profile)[:thickness] / 2.0
      [Generators.offset_path(closed, area.positive? ? half : -half), area.positive? ? 'Right' : 'Left']
    end

    def nearest_segment(path, point)
      path.each_cons(2).each_with_index.map do |(a, b), index|
        vector = b - a
        length2 = vector.dot(vector)
        ratio = length2.zero? ? 0.0 : [[(point - a).dot(vector) / length2, 0.0].max, 1.0].min
        closest = Geom.linear_combination(1.0 - ratio, a, ratio, b)
        [point.distance(closest).to_mm, index, a.distance(closest).to_mm]
      end.min_by(&:first)
    end

    def normalized(value)
      value.to_s.upcase.gsub(/[^A-Z0-9]/, '')
    end

    def insert_opening_atomically(wall)
      before_specs = Generators.wall_openings(wall)
      before_entities = @model.entities.to_a.map(&:entityID)
      yield
    rescue StandardError
      added = @model.entities.to_a.select { |entity| !before_entities.include?(entity.entityID) }
      @model.entities.erase_entities(added) unless added.empty?
      wall.set_attribute(Generators::DICTIONARY, 'openings_json', before_specs.to_json)
      Generators.rebuild_wall(@model, wall)
      raise
    end

    def scheduled_window_type(schedule)
      model_code=schedule['model'].to_s.upcase.gsub(/[^A-Z0-9.]/,'')
      return 'double_hung' if model_code.start_with?('ADH')
      return 'sliding' if model_code.start_with?('ASW')
      return 'fixed' if model_code.start_with?('FW')
      'fixed'
    end

    def insert_openings(wall, level_tag)
      evidence = @level['plan_evidence'] || {}
      outer = SegmentWalls.path(wall, :outer)
      windows = ManualTracePolicy.reviewed_schedule(@data, 'window').to_h { |row| [normalized(row['name']), row] }
      doors = ManualTracePolicy.reviewed_schedule(@data, 'door').to_h { |row| [row['mark'].to_s, row] }
      inserted = skipped = 0
      Array(evidence['opening_callouts']).each do |callout|
        schedule = windows[normalized(callout['schedule_code'])]
        anchor = callout['anchor_mm']
        next unless schedule && Array(anchor).length == 2
        width, height = schedule['opening_width_mm'].to_f, schedule['opening_height_mm'].to_f
        nearest = nearest_segment(outer, Geom::Point3d.new(anchor[0].to_f.mm, anchor[1].to_f.mm, @z))
        next unless nearest && nearest[0] <= 1600.0
        segment_length = outer[nearest[1]].distance(outer[nearest[1] + 1]).to_mm
        offset = [[nearest[2] - width / 2.0, 0.0].max, segment_length - width].min
        sill = [2100.0 - height, 0.0].max
        type = scheduled_window_type(schedule)
        opening = insert_opening_atomically(wall) do
          Generators.insert_window(@model, wall, width, height, sill, segment_index: nearest[1], offset_mm: offset,
            options: {'label' => schedule['name'], 'window_type' => type})
        end
        opening.layer = level_tag
        inserted += 1
      rescue StandardError
        skipped += 1
      end
      Array(evidence['door_callouts']).each do |callout|
        schedule = doors[callout['schedule_mark'].to_s]
        anchor = callout['anchor_mm']
        next unless schedule && Array(anchor).length == 2
        width, height = schedule['opening_width_mm'].to_f, schedule['opening_height_mm'].to_f
        description = schedule['description'].to_s
        # Square-set openings and cavity sliders are internal construction,
        # even when their printed callout happens to sit near an outside wall.
        next if description.match?(/SQ\s*SET|\bCSD\b/i)
        nearest = nearest_segment(outer, Geom::Point3d.new(anchor[0].to_f.mm, anchor[1].to_f.mm, @z))
        wide_external = description.match?(/PANEL|GARAGE|STACK|SLID/i)
        tolerance = wide_external ? [[width / 2.0, 600.0].max, 1800.0].min : 600.0
        next unless nearest && nearest[0] <= tolerance
        segment_length = outer[nearest[1]].distance(outer[nearest[1] + 1]).to_mm
        clearance = [90.0, [segment_length - width, 0.0].max / 2.0].min
        offset = [[nearest[2] - width / 2.0, clearance].max, segment_length - width - clearance].min
        type = if description.match?(/PANEL|GARAGE/i) then 'panel_lift'
               elsif description.match?(/STACK/i) then 'stacker_sliding'
               elsif description.match?(/SLID/i) then 'sliding'
               else 'external_hinged' end
        opening = insert_opening_atomically(wall) do
          Generators.insert_door(@model, wall, width, height, 0, segment_index: nearest[1], offset_mm: offset,
            options: {'label' => schedule['mark'], 'door_type' => type})
        end
        opening.layer = level_tag
        inserted += 1
      rescue StandardError
        skipped += 1
      end
      [inserted, skipped]
    end

    def build_level(level, points)
      @level = level
      @z = level['rl_mm'].to_f.mm
      @points = points.map(&:clone)
      profile = wall_profile
      height = @level.fetch('default_wall_height_mm', @level['floor_to_floor_mm']).to_f
      side = signed_area(@points).positive? ? 'Right' : 'Left'
      parameters = perimeter_parameters(profile, height, side)
      path, side = centreline(profile, parameters)
      level_tag_name = TraceSetup.model_level_tag_name(@level['id'])
      level_tag = @model.layers[level_tag_name] || @model.layers.add(level_tag_name)
      wall = Generators.create_wall(@model, profile, height, side, points: path, parameters: parameters)
      wall.name = "SB External Envelope — #{@level['name']}"
      wall.layer = level_tag
      wall.set_attribute(D, 'external_envelope_level_id', @level['id'])
      wall.set_attribute(D, 'source', 'reviewed_trace_perimeter')
      inserted, skipped = insert_openings(wall, level_tag)
      # Opening insertion rebuilds the host wall. Reassert the level tag after
      # the final rebuild so trace scenes never show both storeys together.
      wall.layer = level_tag
      [wall, inserted, skipped]
    end

    def apply(view)
      raise 'Keep at least three perimeter corners.' if @points.length < 3
      raise 'The perimeter crosses itself or reverses.' if @points.each_cons(2).any? { |a, b| a.distance(b) < 25.mm }
      self.class.store_draft(@level['id'], @points)
      if @level_index + 1 < @level_count
        Sketchup.status_text = "#{@level['name']} perimeter stored. Complete the next trace; no walls have been built yet."
        self.class.start(@model, @data, @level_index + 1)
        return
      end

      levels = TraceSetup.positioned_levels(@data)
      packets = Array(@data.dig('drawing_packets', 'architectural', 'levels')).to_h { |row| [row['id'].to_s, row] }
      missing = levels.reject { |level| self.class.draft_for(level['id']) }
      raise "Complete every level perimeter before generating." unless missing.empty?

      @model.start_operation('SBG external envelopes — all levels', true)
      results = levels.map do |level|
        combined = level.merge(packets[level['id'].to_s] || {})
        build_level(combined, self.class.draft_for(level['id']))
      end
      TraceSetup.refresh_adjacent_outlines(@model)
      @model.commit_operation
      @model.selection.clear
      results.each { |wall, _inserted, _skipped| @model.selection.add(wall) }
      @model.select_tool(nil)
      inserted = results.sum { |_wall, count, _skipped| count }
      skipped = results.sum { |_wall, _count, count| count }
      self.class.clear_drafts
      Sketchup.status_text = "All SBG external envelopes built together with #{inserted} exterior openings#{skipped.positive? ? "; #{skipped} callouts need review" : ''}."
      view.invalidate
    rescue StandardError => error
      @model.abort_operation if @model
      UI.messagebox("SBG external perimeter: #{error.message}")
    end
  end
end
