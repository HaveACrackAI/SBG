# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'roof_details'
require_relative 'library_adapter'
require_relative 'compound_roof_details'
require_relative 'compound_roof_framing'
require_relative 'roof_plan_lines'
require_relative 'boxed_patio_roof'
require_relative 'gable_finish'
require_relative 'skillion_roof_actions'
require_relative 'floor_outline'
require_relative 'stepped_abutment_surface'
require_relative 'roof_eave_lengths'

module SolidBuildingGroupBuild
  # Equal-pitch roof surface for a traced, simple orthogonal perimeter.
  #
  # This first milestone deliberately builds the shared geometric envelope only.
  # Gable-end changes and framing will consume the stored roof definition rather
  # than altering unrelated roof planes.
  module CompoundRoof
    extend self

    D = Generators::DICTIONARY
    TOLERANCE_MM = 0.1
    MAX_PERIMETER_EDGES = 40
    MAX_PARTITION_FACES = 12_000
    BULK_PARTITION_FACES = 2_000
    WALL_MATCH_TOLERANCE_MM = 350.0
    MIN_WALL_EDGE_OVERLAP_MM = 300.0
    WALL_LEVEL_TOLERANCE_MM = 75.0
    ABUTMENT_BASE_OFFSET_MM = 100.0
    GABLE_MATERIAL_CATEGORIES = ['Cladding', 'Masonry', 'Metal Sheeting', 'Rendering', 'Solid Wall'].freeze

    ROOF_WORKFLOWS = [
      'Compound / lower roof — use selected footprint face',
      'Compound / lower roof — draw footprint',
      'Simple gable or skillion — use enclosing wall run',
      'Rectangular hip, gable, skillion or flat — enter dimensions'
    ].freeze
    ROOF_TYPES = ['Normal roof', 'Skillion roof', 'Boxed patio roof'].freeze

    # Creation always begins with one traced perimeter. The finished outline
    # then branches to either the accepted compound-roof editor or the accepted
    # shaped-skillion builder. Selecting an existing roof still opens its
    # original editor.
    def launch
      model = Sketchup.active_model
      AIWorkflowController.guard!(model, 'compound_roof') if defined?(AIWorkflowController)
      raise 'Exit group editing before creating or editing a roof' if model.active_path
      selected_roof = model.selection.grep(Sketchup::Group).find do |group|
        group.get_attribute(D, 'compound_roof_version') ||
          group.get_attribute(D, 'gable_assembly_version') ||
          group.get_attribute(D, 'kind').to_s.end_with?('_roof')
      end
      if selected_roof
        return BoxedPatioRoof.edit(selected_roof) if selected_roof.get_attribute(D, 'kind') == 'boxed_patio_roof'
        return edit(selected_roof) if selected_roof.get_attribute(D, 'kind') == 'compound_roof'
        return edit_shaped_skillion(selected_roof) if selected_roof.get_attribute(D, 'kind') == 'skillion_roof'
        return HipRoof.edit_dialog(selected_roof)
      end

      selected_faces = model.selection.grep(Sketchup::Face)
      return choose_footprint_roof(selected_faces.first) if selected_faces.length == 1

      if defined?(TraceViewModes) && TraceViewModes.trace_scene?(model.pages.selected_page)
        model.set_attribute(TraceViewModes::D,TraceViewModes::ATTRIBUTE,'roofs')
        TraceSetup.apply_trace_scene(model,model.pages.selected_page)
      end
      model.selection.clear
      model.select_tool(FootprintTool.new)
    rescue StandardError => error
      UI.messagebox("SBG roof setup: #{error.message}")
    end

    def choose_footprint_roof(face)
      raise 'Select one closed horizontal roof footprint' unless face&.valid?
      input = UI.inputbox(['Roof type'], [ROOF_TYPES.first], [ROOF_TYPES.join('|')], 'SBG roof from traced perimeter')
      return unless input
      model = Sketchup.active_model
      model.selection.clear
      model.selection.add(face)
      if ['Skillion roof', 'Boxed patio roof'].include?(input.first)
        model.select_tool(SkillionLowEdgeTool.new(face, input.first == 'Boxed patio roof'))
      else
        start
      end
    end

    class FootprintTool
      def initialize
        @points = []
        @input = Sketchup::InputPoint.new
        @picked = nil
        @raw = nil
        @current = nil
        @closing_locked = false
        @snap_reference = nil
        @snap_label = nil
      end

      def activate
        Sketchup.status_text = 'SBG roof: trace square red/green-axis segments. Esc removes the last corner; Esc on an empty outline exits. Close on the green 90-degree lock.'
        Sketchup.vcb_label = "Roof segment length (#{MeasurementUnits.length_unit_label})"
      end

      def enableVCB?
        true
      end

      def deactivate(view)
        view.invalidate if view
      end

      def onMouseMove(_flags, x, y, view)
        @input.pick(view, x, y)
        @picked = @input.valid? ? @input.position : nil
        @raw = if @points.empty?
          @picked
        else
          point_on_trace_plane(view, x, y) || (@picked && Geom::Point3d.new(@picked.x, @picked.y, @points.first.z))
        end
        @current = constrained_point(@raw)
        @snap_reference = @snap_label = nil
        unless @points.empty? || @current.nil?
          references = @points[0...-1].map(&:clone)
          if @input.valid? && @input.vertex && @picked
            references << Geom::Point3d.new(@picked.x, @picked.y, @points.first.z)
          end
          @current = snapped_point(@current, references, view)
        end
        @closing_locked = @points.length >= 3 && @current && @current.distance(@points.first) < 0.1.mm
        @snap_label = 'Close outline' if @closing_locked
        Sketchup.vcb_value = if @current && !@points.empty?
          "#{MeasurementUnits.format_length_mm(@points.last.distance(@current).to_mm)}"
        else
          ''
        end
        view.tooltip = if @snap_label
          @snap_label
        elsif @input.valid?
          @input.tooltip
        else
          'Trace roof outline'
        end
        view.invalidate
      end

      def onLButtonDown(flags, x, y, view)
        onMouseMove(flags, x, y, view)
        return unless @current
        if @closing_locked || (@points.length >= 3 && @current.distance(@points.first) < 0.1.mm)
          finish
          return
        end
        return if !@points.empty? && @points.last.distance(@current) < 0.1.mm
        @points << @current.clone
        view.invalidate
      end

      def onLButtonDoubleClick(_flags, _x, _y, _view)
        finish if @points.length >= 3
      end

      def onKeyDown(key, _repeat, _flags, view)
        if key == 13
          finish if @points.length >= 3
        elsif key == 8 && !@points.empty?
          @points.pop
          reset_preview
          view.invalidate if view
        end
      end

      def onCancel(_reason, view)
        if @points.empty?
          Sketchup.active_model.select_tool(nil)
        else
          @points.pop
          reset_preview
          Sketchup.status_text = 'SBG roof: last corner removed. Continue tracing, or press Esc again after all corners are removed to exit.'
        end
        view.invalidate if view
      end

      def draw(view)
        @input.draw(view) if @input.valid?
        points = @points.dup
        points << @current if @current
        return if points.empty?
        if points.length >= 2
          view.line_stipple = ''
          view.line_width = 7
          view.drawing_color = 'white'
          screen_overlay(view, GL_LINE_STRIP, points)
          view.line_width = 3
          view.drawing_color = Sketchup::Color.new(220, 35, 35)
          screen_overlay(view, GL_LINE_STRIP, points)
          view.drawing_color = (points[-1].y - points[-2].y).abs < 0.001.mm ? 'firebrick' : 'forestgreen'
          view.line_width = 4
          screen_overlay(view, GL_LINES, points.last(2))
        end
        screen_markers(view, @points, 7, 'firebrick') unless @points.empty?
        cursor_colour = @closing_locked ? 'green' : (@snap_reference ? 'purple' : 'firebrick')
        screen_markers(view, [points.last], 11, cursor_colour)
        if @snap_reference && @current
          view.line_stipple = '-'
          view.line_width = 2
          view.drawing_color = 'purple'
          screen_overlay(view, GL_LINES, [@snap_reference, @current]) if @snap_reference.distance(@current) > 0.01.mm
          view.line_stipple = ''
          screen_markers(view, [@snap_reference, @current], 11, 'purple')
          label = view.screen_coords(trace_display_point(@current))
          view.draw_text(Geom::Point3d.new(label.x + 12, label.y - 16, 0), @snap_label, color: 'purple')
        end
        if @points.length >= 3
          close_line = [@points.last, @points.first]
          if @closing_locked
            view.line_stipple = ''
            view.line_width = 7
            view.drawing_color = 'white'
            screen_overlay(view, GL_LINES, close_line)
            view.line_width = 4
            view.drawing_color = 'green'
            screen_overlay(view, GL_LINES, close_line)
            label = view.screen_coords(trace_display_point(@points.first))
            view.draw_text(Geom::Point3d.new(label.x + 14, label.y - 18, 0), '90\u00B0 CLOSE', color: 'green')
          else
            view.line_stipple = '.'
            view.line_width = 2
            view.drawing_color = Sketchup::Color.new(220, 35, 35)
            screen_overlay(view, GL_LINES, close_line)
          end
          screen_markers(view, [points.first], 11, 'green')
        end
      end

      private

      def trace_display_point(point)
        point
      end

      def screen_overlay(view, mode, points)
        screen_points = points.map do |point|
          screen = view.screen_coords(trace_display_point(point))
          Geom::Point3d.new(screen.x, screen.y, 0)
        end
        view.draw2d(mode, screen_points)
      end

      def screen_markers(view, points, size, color)
        view.line_stipple = ''
        points.each do |point|
          screen = view.screen_coords(trace_display_point(point))
          half = size / 2.0
          square = [[-half, -half], [half, -half], [half, half], [-half, half]].map do |dx, dy|
            Geom::Point3d.new(screen.x + dx, screen.y + dy, 0)
          end
          view.line_width = 4
          view.drawing_color = 'white'
          view.draw2d(GL_LINE_LOOP, square)
          view.line_width = 2
          view.drawing_color = color
          view.draw2d(GL_LINE_LOOP, square)
        end
      end

      def constrained_point(point)
        return nil unless point
        return point if @points.empty?
        point = Geom::Point3d.new(point.x, point.y, @points.first.z)
        origin = @points.last
        dx = point.x - origin.x
        dy = point.y - origin.y
        candidate = if dx.abs >= dy.abs
          Geom::Point3d.new(point.x, origin.y, origin.z)
        else
          Geom::Point3d.new(origin.x, point.y, origin.z)
        end
        return candidate unless backtracks_previous_segment?(candidate)
        if (candidate.y - origin.y).abs < 0.001.mm
          Geom::Point3d.new(origin.x, point.y, origin.z)
        else
          Geom::Point3d.new(point.x, origin.y, origin.z)
        end
      end

      def backtracks_previous_segment?(candidate)
        return false if @points.length < 2
        previous = @points[-2]
        origin = @points[-1]
        incoming = origin - previous
        outgoing = candidate - origin
        return false if outgoing.length < 0.01.mm
        parallel = incoming.cross(outgoing).length < 0.001
        parallel && incoming.dot(outgoing).negative?
      end

      def point_on_trace_plane(view, x, y)
        Geom.intersect_line_plane(view.pickray(x, y), [@points.first, Z_AXIS])
      end

      def snapped_point(point, references, view)
        return point if @points.empty?
        origin = @points.last
        return point if point.distance(origin) < 0.001.mm
        horizontal = (point.y - origin.y).abs < 0.001.mm
        candidates = references.filter_map do |reference|
          target = horizontal ?
            Geom::Point3d.new(reference.x, origin.y, origin.z) :
            Geom::Point3d.new(origin.x, reference.y, origin.z)
          next if target.distance(origin) < 0.01.mm
          cursor_vector = point - origin
          target_vector = target - origin
          next unless cursor_vector.dot(target_vector).positive?
          screen_distance = view.screen_coords(trace_display_point(target)).distance(view.screen_coords(trace_display_point(point)))
          model_tolerance = view.pixels_to_model(12, trace_display_point(point))
          next if screen_distance > 10 || target.distance(point) > model_tolerance
          exact = target.distance(reference) < 0.001.mm
          [screen_distance, exact ? 0 : 1, target, reference]
        end
        selected = candidates.min_by { |candidate| candidate.first(2) }
        return point unless selected
        _, exact, target, @snap_reference = selected
        @snap_label = exact.zero? ? 'Endpoint' : 'Aligned with corner'
        @snap_label = 'Close outline' if @points.length >= 3 && target.distance(@points.first) < 0.001.mm
        target
      end

      def axis_aligned?(from, to)
        (from.x - to.x).abs < 0.001.mm || (from.y - to.y).abs < 0.001.mm
      end

      def reset_preview
        @picked = @raw = @current = nil
        @closing_locked = false
        @snap_reference = @snap_label = nil
        Sketchup.vcb_value = ''
      end

      def finish
        cleaned = []
        @points.each do |point|
          cleaned << point.clone if cleaned.empty? || cleaned.last.distance(point) >= 0.1.mm
        end
        cleaned.pop while cleaned.length > 1 && cleaned.last.distance(cleaned.first) < 0.1.mm
        @points = cleaned
        raise 'A roof footprint needs at least three corners' if @points.length < 3
        model = Sketchup.active_model
        CompoundRoof.validate_points!(@points)
        face = nil
        model.start_operation('Draw SBG roof footprint', true)
        begin
          guide = model.entities.add_group
          guide.name = 'SBG roof tracing guide — retained for editing'
          guide.layer = TagStandard.ensure_tag(model, 'SB_ROOF_TRACE_GUIDES')
          guide.set_attribute(D, 'kind', 'roof_trace_guides')
          level = SlabStage.active_level(model) rescue nil
          guide.set_attribute(D, 'level_id', level['id']) if level
          BuildingContext.stamp(guide, BuildingContext.current(model)) if defined?(BuildingContext)
          # The picker needs the new guide during this creation interaction.
          # Scene controllers hide the guide tag on returning to review views.
          guide.layer.visible = true
          face = guide.entities.add_face(@points)
          raise 'The clicked points did not form one closed horizontal roof footprint' unless face
          model.commit_operation
        rescue StandardError
          model.abort_operation
          raise
        end
        model.selection.clear
        model.selection.add(face)
        model.select_tool(nil)
        UI.start_timer(0.1, false) { CompoundRoof.choose_footprint_roof(face) if face.valid? }
      rescue StandardError => error
        UI.messagebox("SBG roof footprint: #{error.message}")
      end
    end

    class CoveredCeilingDraw < FootprintTool
      def initialize(roof, raw, shape)
        super()
        @roof, @roof_snapshot = roof, raw
        @shape = shape
        @roof_parameters = JSON.parse(raw)
        if @shape == 'Raked' && !@roof_parameters['perimeter_mm']
          local_points = [[0, 0], [1000, 0], [0, 1000]].map { |x, y| Geom::Point3d.new(x.mm, y.mm, 0) }
          @trace_plane = Geom.fit_plane_to_points(local_points.map { |point| trace_display_point(@roof.transformation * point) })
        end
      end

      def point_on_trace_plane(view, x, y)
        if @shape == 'Raked' && @roof_parameters['perimeter_mm'] && @points.empty?
          ray = view.pickray(x, y)
          inverse = @roof.transformation.inverse
          local_ray = [inverse * ray[0], ray[1].transform(inverse)]
          hits = @roof.entities.grep(Sketchup::Face).filter_map do |face|
            next unless face.layer.name == 'SB_ROOFS'
            hit = Geom.intersect_line_plane(local_ray, face.plane)
            next unless hit && face.classify_point(hit) != Sketchup::Face::PointOutside
            next unless (hit - local_ray[0]).dot(local_ray[1]) > 0
            [hit.distance(local_ray[0]), face, hit]
          end
          chosen = hits.min_by(&:first)
          return nil unless chosen
          face, hit = chosen[1], chosen[2]
          world = trace_display_point(@roof.transformation * hit)
          normal = face.normal.transform(@roof.transformation)
          @trace_plane = [world, normal]
        end
        return super unless @trace_plane
        Geom.intersect_line_plane(view.pickray(x, y), @trace_plane)
      end

      def trace_display_point(point)
        return point unless @shape == 'Raked'
        RoofCeilingLining.underside(@roof, @roof_parameters, point)
      rescue ArgumentError
        @trace_plane ? point.project_to_plane(@trace_plane) : point
      end

      def activate
        super
        Sketchup.status_text = 'Trace the ceiling perimeter. Close the outline or press Enter to preview.'
      end

      def onLButtonDown(flags, x, y, view)
        point_on_trace_plane(view, x, y) if @shape == 'Raked' && @roof_parameters['perimeter_mm'] && @points.empty?
        super unless @finishing
      end

      def onMouseMove(flags, x, y, view)
        super unless @finishing
      end

      def onCancel(reason, view)
        return super unless @finishing
        Sketchup.active_model.select_tool(nil)
        view.invalidate
      end

      def finish
        return if @finishing || @points.size < 3
        CompoundRoof.validate_points!(@points)
        @finishing = true
        UI.start_timer(0.1, false) do
          parameters = JSON.parse(@roof_snapshot)
          inverse = @roof.transformation.inverse
          local = @points.map { |point| (inverse * point).to_a.map(&:to_mm) }
          @lining = parameters.fetch(RoofCeilingLining::KEY, {}).merge(
            'outline_mm'=>local.map { |point| point.first(2) },
            'top_mm'=>local.first.last, 'shape'=>@shape)
          @lining['material'] ||= 'Gyprock 10mm Standard'
          @lining['thickness_mm'] ||= 10
          @preview = RoofCeilingLining.vertices(@roof, parameters, @lining).map { |xyz| @roof.transformation * Geom::Point3d.new(xyz.map(&:mm)) }
          Sketchup.status_text = 'Check the ceiling preview. Enter applies it, Escape cancels.'
          Sketchup.active_model.active_view.invalidate
        rescue StandardError => error
          @finishing = false
          UI.messagebox(error.message)
        end
      end

      def onKeyDown(key, repeat, flags, view)
        return super unless key == 13 && @preview
        RoofCeilingLining.update(@roof, @roof_snapshot, @lining)
        Sketchup.active_model.select_tool(nil)
        RoofCeilingLining.reopen(@roof)
      rescue StandardError => error
        UI.messagebox(error.message)
      end

      def draw(view)
        return super unless @preview
        view.drawing_color = Sketchup::Color.new(235, 155, 35)
        view.line_width = 4
        view.draw(GL_LINE_LOOP, @preview)
      end
    end

    class SkillionLowEdgeTool
      def initialize(face, boxed = false)
        @face = face
        @boxed = boxed
        @hovered_edge = nil
      end

      def activate
        Sketchup.status_text = 'SBG skillion: click the low outside edge. The roof rises inward from that edge. Esc cancels.'
      end

      def deactivate(view)
        view.invalidate if view
      end

      def onMouseMove(_flags, x, y, view)
        @hovered_edge = picked_edge(x, y, view)
        view.tooltip = @hovered_edge ? 'Low edge' : 'Click one edge of the selected footprint'
        view.invalidate
      end

      def onLButtonDown(_flags, x, y, view)
        edge = picked_edge(x, y, view)
        return unless edge
        Sketchup.active_model.select_tool(nil)
        UI.start_timer(0.1, false) do
          if @face&.valid? && edge.valid?
            @boxed ? BoxedPatioRoof.start(@face, edge) : CompoundRoof.start_shaped_skillion(@face, edge)
          end
        end
      end

      def onCancel(_reason, view)
        Sketchup.active_model.select_tool(nil)
        view.invalidate if view
      end

      def draw(view)
        return unless @face&.valid?
        points = @face.outer_loop.vertices.map(&:position)
        lines = points.each_with_index.flat_map { |point, index| [point, points[(index + 1) % points.length]] }
        view.line_width = 3
        view.drawing_color = Sketchup::Color.new(80, 210, 225)
        view.draw2d(GL_LINES, lines.map { |point| view.screen_coords(point) })
        return unless @hovered_edge&.valid?
        view.line_width = 6
        view.drawing_color = Sketchup::Color.new(255, 140, 35)
        highlighted = @hovered_edge.vertices.map(&:position)
        view.draw2d(GL_LINES, highlighted.map { |point| view.screen_coords(point) })
      end

      private

      def picked_edge(x, y, view)
        # Retained guides may be hidden; pick the same screen-space outline we draw.
        candidates = @face.outer_loop.edges.map do |edge|
          a,b = edge.vertices.map { |vertex| view.screen_coords(vertex.position) }
          dx=b.x-a.x;dy=b.y-a.y;length=dx*dx+dy*dy
          next if length<1
          t=[0.0,[( (x-a.x)*dx+(y-a.y)*dy )/length,1.0].min].max
          [Math.hypot(x-a.x-t*dx,y-a.y-t*dy),edge]
        end.compact
        closest=candidates.min_by(&:first)
        closest && closest.first<=12 ? closest.last : nil
      end
    end

    def start_shaped_skillion(face, low_edge)
      model = Sketchup.active_model
      raise 'Exit group editing before creating a skillion roof' if model.active_path
      raise 'The selected skillion footprint is no longer available' unless face&.valid?
      raise 'Choose one outside footprint edge as the low edge' unless low_edge&.valid? && face.edges.include?(low_edge)
      active_level = SlabStage.active_level(model)
      raise 'Open the saved project floor in Trace before creating a skillion roof.' unless active_level
      level_tag = model.layers[TraceSetup.model_level_tag_name(active_level.fetch('id'))]
      raise 'The project floor tag is missing. Complete Project Setup before creating the roof.' unless level_tag

      points = face.outer_loop.vertices.map(&:position)
      validate_perimeter!(face, points)
      edge_index = face.outer_loop.edges.index(low_edge)
      first = points[edge_index]
      second = points[(edge_index + 1) % points.length]
      dx = second.x.to_mm - first.x.to_mm
      dy = second.y.to_mm - first.y.to_mm
      length = Math.hypot(dx, dy)
      raise 'The selected low edge has no usable length' if length <= TOLERANCE_MM
      orientation = signed_area_mm2(points).negative? ? -1.0 : 1.0
      inward = orientation.positive? ? [-dy / length, dx / length] : [dy / length, -dx / length]
      slope_axis = dx.abs > dy.abs ? 1 : 0
      slope_sign = inward[slope_axis].negative? ? -1.0 : 1.0

      wall_context = detect_wall_context(model, points)
      bearing = Float(wall_context.fetch('bearing_z_mm'))
      wall_outline = points.map { |point| [point.x.to_mm, point.y.to_mm] }
      values = MeasurementUnits.inputbox(
        ['Pitch (degrees)', 'Construction', 'Eave width (mm)', 'Framing family', 'Rafter depth (mm)', 'Member spacing (mm)'],
        [8.0, 'Conventional — cut on site', 450.0, 'LVL', 300.0, 600.0],
        ['', 'Conventional — cut on site|Trussed', '', 'LVL|Timber', '', ''],
        'SBG shaped skillion roof', lengths: [2,4,5])
      return unless values
      pitch, construction, eave, framing_family, rafter_depth, spacing = values
      pitch = Float(pitch)
      eave = Float(eave)
      rafter_depth = Float(rafter_depth)
      spacing = Float(spacing)
      roof_points, edge_sources = offset_external_eaves(points, wall_context['abutment_edges'], eave)
      outline = orthogonal_outline_mm(roof_points)
      edge_eaves = edge_sources.map do |source_index|
        source_index && !wall_context['abutment_edges'].include?(source_index) ? eave : 0.0
      end
      reference_coordinate = wall_outline.map { |point| point[slope_axis] }.public_send(slope_sign.positive? ? :min : :max)
      skin = 5.0
      blanket = 10.0
      batten = 35.0
      reference_z = bearing + 30.0 + (skin + blanket + batten + rafter_depth) / Math.cos(pitch.degrees)
      parameters = {
        'name' => 'SB Shaped skillion roof',
        'roof_outline_mm' => outline,
        'traced_wall_outline_mm' => wall_outline,
        'slope_axis' => slope_axis,
        'slope_sign' => slope_sign,
        'pitch' => pitch,
        'roof_reference_z_mm' => reference_z,
        'roof_reference_coordinate_mm' => reference_coordinate,
        'edge_eaves_mm' => edge_eaves,
        'source_edge_eaves_mm' => Array.new(wall_outline.length, eave),
        'perimeter_source_edges' => edge_sources,
        'source_abutment_edges' => wall_context['abutment_edges'],
        'source_exposed_abutment_edges' => [],
        'bearing_level' => bearing,
        'bearing_source' => wall_context['bearing_source'],
        'abutment_edges' => wall_context['abutment_edges'],
        'abutment_wall_pids' => wall_context['abutment_wall_pids'],
        'support_wall_pids' => wall_context['support_wall_pids'],
        'construction' => construction,
        'framing_family' => framing_family,
        'rafter_depth' => rafter_depth,
        'spacing' => spacing,
        'skin' => skin,
        'blanket_installed_mm' => blanket,
        'batten_depth' => batten,
        'fabrication_cut_trial' => true,
        'show_cover' => true,
        'show_blanket' => true,
        'include_eaves' => true,
        'include_gutters' => true,
        'roof_tag' => 'SB_ROOFS'
      }

      SolidBuildingGroupBuild.with_operation('SBG shaped skillion roof') do |active_model|
        roof = SkillionOutline.build(active_model, parameters)
        roof.set_attribute(D, 'external_envelope_level_id', active_level.fetch('id'))
        roof.layer = level_tag
        active_model.selection.clear
        active_model.selection.add(roof)
      end
    rescue StandardError => error
      UI.messagebox("SBG shaped skillion roof: #{error.message}")
    end

    def start
      model = Sketchup.active_model
      raise 'Exit group editing before creating a compound roof' if model.active_path

      faces = model.selection.grep(Sketchup::Face)
      face = faces.first
      unless face && faces.length == 1
        UI.messagebox('SBG compound roof: trace a closed roof perimeter as one horizontal face, then select that face.')
        return
      end

      points = face.outer_loop.vertices.map(&:position)
      validate_perimeter!(face, points)
      picked_height=!(defined?(TraceViewModes) && TraceViewModes.trace_scene?(model.pages.selected_page))
      wall_context = detect_wall_context(model, points, picked_height_mm:(picked_height ? points.first.z.to_mm : nil))
      points = points.map do |point|
        Geom::Point3d.new(point.x, point.y, wall_context['bearing_z_mm'].mm)
      end
      roof_finishes = RoofDetails.choices('Colorbond corrugated')
      raise 'The SBG Colorbond roof catalogue is unavailable' if roof_finishes.empty?
      default_finish = roof_finishes.find { |record| record['name'].include?('Monument') } || roof_finishes.first
      parameters = {
        'pitch_degrees' => 25.0,
        'eave_overhang_mm' => 450.0,
        'eave_lining_style' => 'Level / square',
        'include_eaves_lining' => true,
        'wall_footprint_mm' => points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] },
        'finished_wall_offsets_mm' => wall_context['finished_wall_offsets_mm'],
        'construction' => 'Trussed',
        'cover_type' => 'Colorbond corrugated',
        'roof_material_id' => default_finish.fetch('id'),
        'perimeter_mm' => points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] },
        'gable_edges' => [],
        'abutment_edges' => wall_context['abutment_edges'],
        'abutment_wall_pids' => wall_context['abutment_wall_pids'],
        'support_wall_pids' => wall_context['support_wall_pids'],
        'bearing_source' => wall_context['bearing_source'],
        'bearing_from_picked_height' => picked_height,
        'show_framing' => false,
        'framing_status' => 'not_generated'
      }
      model.selection.clear
      new_roof_editor(parameters)
    rescue StandardError => error
      UI.messagebox("SBG compound roof: #{error.message}")
    end

    # Match the traced perimeter to existing SBG wall centre-lines. Supporting
    # wall tops establish the roof bearing; taller walls beginning above that
    # bearing become abutments and must not seed an inward roof plane.
    def detect_wall_context(model, points, traced_level_id = nil, picked_height_mm: nil)
      active_level = SlabStage.active_level(model) rescue nil
      active_level_id = traced_level_id || (picked_height_mm.nil? && active_level && active_level['id'].to_s)
      segments = model.entities.grep(Sketchup::Group).filter_map do |wall|
        next unless wall.get_attribute(D, 'kind') == 'wall'
        wall_points = Generators.wall_points(wall)
        next if wall_points.length < 2
        wall_points.each_cons(2).with_index.map do |(first, second), index|
          parameters = defined?(SegmentWalls) ? SegmentWalls.parameters(wall, index) : Generators.wall_parameters(wall)
          height = Float(parameters.fetch('wall_height_mm', wall.get_attribute(D, 'height_mm', 0.0)))
          base_offset = Float(parameters.fetch('floor_base_offset_mm', 0.0))
          {
            'wall_pid' => wall.persistent_id,
            'external_half_thickness_mm' => Float(parameters.fetch('overall_thickness_mm', wall.get_attribute(D, 'thickness_mm', 0.0))) / 2.0,
            'external_side' => parameters.fetch('external_side', wall.get_attribute(D, 'external_side', 'Left')),
            'first' => first, 'second' => second,
            'wall' => wall, 'segment_index' => index,
            'finish_role' => parameters['layer_stack'] ? :finish_outer : :outer,
            'bottom_z_mm' => [first.z.to_mm, second.z.to_mm].min + base_offset,
            'top_z_mm' => [first.z.to_mm, second.z.to_mm].max + base_offset + height,
            'level_id' => wall.get_attribute(D, 'external_envelope_level_id').to_s
          }
        end
      rescue StandardError
        nil
      end.flatten.compact

      edge_matches = {}
      points.each_with_index do |first, index|
        second = points[(index + 1) % points.length]
        matches = segments.filter_map do |segment|
          overlap = collinear_edge_overlap_mm(first, second, segment['first'], segment['second'])
          segment.merge('overlap_mm' => overlap) if overlap >= MIN_WALL_EDGE_OVERLAP_MM
        end
        edge_matches[index] = matches unless matches.empty?
      end
      matched_segments = edge_matches.values.flatten
      level_segments = if active_level_id && !active_level_id.empty?
        matched_segments.select { |segment| segment['level_id'] == active_level_id }
      else
        matched_segments
      end
      return {
        'bearing_z_mm' => points.first.z.to_mm,
        'bearing_source' => 'traced face; no matching SBG wall top detected',
        'abutment_edges' => [], 'abutment_wall_pids' => {}, 'support_wall_pids' => [],
        'finished_wall_offsets_mm' => Array.new(points.length, 0.0)
      } if level_segments.empty?
      # Freehand picks on wall tops disambiguate stacked walls; Trace keeps its level/overlap selection.
      if !picked_height_mm.nil? && traced_level_id.nil?
        near_pick=level_segments.select{|segment|(segment['top_z_mm']-Float(picked_height_mm)).abs<=WALL_LEVEL_TOLERANCE_MM}
        level_segments=near_pick unless near_pick.empty?
      end
      top_levels = level_segments.group_by { |segment| (segment['top_z_mm'] / 10.0).round * 10.0 }
      _bearing_cluster, bearing_segments = top_levels.max_by do |_level, candidates|
        candidates.sum { |segment| segment['overlap_mm'] }
      end
      bearing_level = bearing_segments.sum { |segment| segment['top_z_mm'] } / bearing_segments.length.to_f
      support_segments = matched_segments.select do |segment|
        (segment['top_z_mm'] - bearing_level).abs <= WALL_LEVEL_TOLERANCE_MM
      end
      abutment_edges = []
      abutment_wall_pids = {}
      partial_spans = {}
      partial_owners = {}
      finish_paths = {}
      edge_matches.each do |index, matches|
        taller = matches.select do |segment|
          crosses_bearing = segment['bottom_z_mm'] <= bearing_level + WALL_LEVEL_TOLERANCE_MM &&
            segment['top_z_mm'] > bearing_level + WALL_LEVEL_TOLERANCE_MM
          upper_wall = segment['bottom_z_mm'] >= bearing_level + ABUTMENT_BASE_OFFSET_MM &&
            segment['top_z_mm'] > bearing_level + 500.0
          crosses_bearing || upper_wall
        end
        next if taller.empty?
        abutment_edges << index
        abutment_wall_pids[index.to_s] = taller.map { |segment| segment['wall_pid'] }.uniq
        first, second = points[index], points[(index + 1) % points.length]
        dx, dy = second.x.to_mm - first.x.to_mm, second.y.to_mm - first.y.to_mm
        length = Math.hypot(dx, dy)
        spans = taller.map do |segment|
          # Use the existing mitred finish path, not the centreline's shorter stop.
          key = [segment['wall_pid'], segment['finish_role']]
          ends = if defined?(SegmentWalls)
            (finish_paths[key] ||= SegmentWalls.path(segment['wall'], segment['finish_role']))[segment['segment_index'], 2]
          else
            segment.values_at('first', 'second')
          end
          projected = ends.map { |point| ((point.x.to_mm - first.x.to_mm) * dx + (point.y.to_mm - first.y.to_mm) * dy) / length }.minmax
          [[projected.first, 0.0].max, [projected.last, length].min, segment['wall_pid']]
        end.select { |a, b, _pid| b - a > TOLERANCE_MM }.sort
        merged = []
        spans.each do |a, b, _pid|
          if merged.last && a <= merged.last.last + TOLERANCE_MM
            merged.last[1] = [merged.last.last, b].max
          else
            merged << [a, b]
          end
        end
        unless merged.one? && merged.first.first <= TOLERANCE_MM && merged.first.last >= length - TOLERANCE_MM
          partial_spans[index.to_s] = merged
          partial_owners[index.to_s] = spans
        end
      end
      orientation = signed_area_mm2(points).negative? ? -1.0 : 1.0
      finished_wall_offsets = points.each_index.map do |index|
        first = points[index]
        second = points[(index + 1) % points.length]
        dx = second.x.to_mm - first.x.to_mm
        dy = second.y.to_mm - first.y.to_mm
        length = Math.hypot(dx, dy)
        normal = orientation.positive? ? [dy / length, -dx / length] : [-dy / length, dx / length]
        matches = Array(edge_matches[index]).select do |segment|
          (segment['top_z_mm'] - bearing_level).abs <= WALL_LEVEL_TOLERANCE_MM
        end
        offsets = matches.flat_map do |segment|
          wall_first, wall_second = segment.values_at('first', 'second')
          wall_dx = wall_second.x.to_mm - wall_first.x.to_mm
          wall_dy = wall_second.y.to_mm - wall_first.y.to_mm
          wall_length = Math.hypot(wall_dx, wall_dy)
          next [] if wall_length <= TOLERANCE_MM
          sign = segment['external_side'] == 'Left' ? 1.0 : -1.0
          half = segment['external_half_thickness_mm']
          x = wall_first.x.to_mm - sign * wall_dy / wall_length * half
          y = wall_first.y.to_mm + sign * wall_dx / wall_length * half
          [(x - first.x.to_mm) * normal[0] + (y - first.y.to_mm) * normal[1]]
        end
        [[offsets.max.to_f, 0.0].max, WALL_MATCH_TOLERANCE_MM].min
      end
      {
        'bearing_z_mm' => bearing_level,
        'bearing_source' => active_level_id && !active_level_id.empty? ?
          "matched SBG supporting wall top plates on Trace level #{active_level_id}" :
          'matched SBG supporting wall top plates',
        'abutment_edges' => abutment_edges.sort,
        'abutment_wall_pids' => abutment_wall_pids,
        'support_wall_pids' => support_segments.map { |segment| segment['wall_pid'] }.uniq,
        'finished_wall_offsets_mm' => finished_wall_offsets,
        'partial_abutment_spans_mm' => partial_spans,
        'partial_abutment_wall_spans_mm' => partial_owners
      }
    end

    def finished_generated_return_roles(parameters, model = Sketchup.active_model, indices: nil)
      perimeter = parameters.fetch('perimeter_mm')
      sources = Array(parameters['perimeter_source_edges'])
      return parameters unless sources.length == perimeter.length
      automatic = parameters.fetch('generated_return_wall_roles', {})
      retained = automatic.select do |key, owner|
        i = Integer(key)
        sources[i].nil? && Array(parameters['abutment_edges']).include?(i) &&
          Array(parameters.dig('abutment_wall_pids', key)).sort == Array(owner).sort &&
          !(Array(parameters['gable_edges']) + Array(parameters['exposed_abutment_edges'])).include?(i)
      end
      blocked = Array(parameters['abutment_edges']) + Array(parameters['gable_edges']) + Array(parameters['exposed_abutment_edges'])
      candidates = perimeter.each_index.select { |i| retained.key?(i.to_s) || ((!indices || indices.include?(i)) && sources[i].nil? && !blocked.include?(i)) }
      return parameters if candidates.empty?
      bearing = Float(perimeter.first[2])
      spans = candidates.to_h { |i| [i, []] }
      model.entities.grep(Sketchup::Group).each do |wall|
        begin
        next unless wall.get_attribute(D, 'kind') == 'wall'
        points = Generators.wall_points(wall)
        paths = {}
        points.each_cons(2).with_index do |(a, b), segment|
          values = SegmentWalls.parameters(wall, segment)
          bottom = [a.z.to_mm, b.z.to_mm].min + Float(values.fetch('floor_base_offset_mm', 0))
          top = [a.z.to_mm, b.z.to_mm].max + Float(values.fetch('floor_base_offset_mm', 0)) + Float(values.fetch('wall_height_mm', wall.get_attribute(D, 'height_mm', 0)))
          next unless (bottom <= bearing + WALL_LEVEL_TOLERANCE_MM && top > bearing + WALL_LEVEL_TOLERANCE_MM) ||
            (bottom >= bearing + ABUTMENT_BASE_OFFSET_MM && top > bearing + 500)
          role = values['layer_stack'] ? :finish_outer : :outer
          first, last = (paths[role] ||= SegmentWalls.path(wall, role))[segment, 2]
          next unless first && last
          candidates.each do |index|
            u, v = perimeter.values_at(index, (index + 1) % perimeter.length)
            dx = v[0] - u[0]; dy = v[1] - u[1]; length = Math.hypot(dx, dy)
            next if length <= TOLERANCE_MM
            ends = [first, last].map { |q| [q.x.to_mm, q.y.to_mm] }
            next unless ends.all? { |x, y| ((x-u[0])*dy-(y-u[1])*dx).abs <= TOLERANCE_MM*length }
            lo, hi = ends.map { |x, y| ((x-u[0])*dx+(y-u[1])*dy)/length }.minmax
            lo = [lo, 0].max; hi = [hi, length].min
            spans[index] << [lo, hi, wall.persistent_id] if hi-lo > TOLERANCE_MM
          end
        end
        rescue StandardError
          next # Match wall-context inspection: unrelated invalid walls are not candidates.
        end
      end
      owners = {}
      spans.each do |index, intervals|
        covered = 0.0
        intervals.sort.each do |lo, hi, _id|
          break if lo > covered + TOLERANCE_MM
          covered = [covered, hi].max
        end
        u, v = perimeter.values_at(index, (index + 1) % perimeter.length)
        length = Math.hypot(v[0]-u[0], v[1]-u[1])
        owners[index.to_s] = intervals.map(&:last).uniq if length > TOLERANCE_MM && covered >= length-TOLERANCE_MM
      end
      unless retained.keys.all? { |key| owners.key?(key) && Array(owners[key]).sort == Array(retained[key]).sort }
        raise 'This eave would extend an automatic roof return beyond its finished wall; no roof was changed'
      end
      return parameters if owners.empty?
      parameters.merge('abutment_edges' => (Array(parameters['abutment_edges']) + owners.keys.map(&:to_i)).uniq.sort,
        'abutment_wall_pids' => parameters.fetch('abutment_wall_pids', {}).merge(owners),
        'generated_return_wall_roles' => retained.merge(owners))
    end

    def split_partial_wall_abutments(points, context)
      spans = context.fetch('partial_abutment_spans_mm', {})
      return [points, context] if spans.empty?

      result, sources, abutments, owners = [], [], [], {}
      points.each_with_index do |first, index|
        second = points[(index + 1) % points.length]
        dx, dy = second.x.to_mm - first.x.to_mm, second.y.to_mm - first.y.to_mm
        length = Math.hypot(dx, dy)
        intervals = spans[index.to_s]
        wall_spans = context.fetch('partial_abutment_wall_spans_mm', {})[index.to_s]
        cuts = ([0.0, length] + Array(intervals).flatten + Array(wall_spans).flat_map { |a,b,_pid| [a,b] }).sort.each_with_object([]) do |distance, list|
          list << distance if list.empty? || distance - list.last > TOLERANCE_MM
        end
        cuts.each_cons(2) do |a, b|
          slot = result.length
          result << Geom::Point3d.new((first.x.to_mm + dx * a / length).mm, (first.y.to_mm + dy * a / length).mm, first.z)
          sources << index
          covered = intervals ? intervals.any? { |low, high| (a + b) / 2.0 >= low && (a + b) / 2.0 <= high } : context['abutment_edges'].include?(index)
          if covered
            abutments << slot
            owners[slot.to_s] = wall_spans ? wall_spans.select { |low,high,_pid| (a+b)/2.0 >= low && (a+b)/2.0 <= high }.map(&:last).uniq : context['abutment_wall_pids'][index.to_s]
          end
        end
      end
      validate_points!(result)
      revised = context.merge(
        'abutment_edges' => abutments,
        'abutment_wall_pids' => owners,
        'finished_wall_offsets_mm' => sources.map { |i| context['finished_wall_offsets_mm'][i] },
        'partial_abutment_spans_mm' => {}
      )
      [result, revised]
    end

    def collinear_edge_overlap_mm(first, second, wall_first, wall_second)
      edge = second - first
      wall = wall_second - wall_first
      edge_length = Math.hypot(edge.x.to_mm, edge.y.to_mm)
      wall_length = Math.hypot(wall.x.to_mm, wall.y.to_mm)
      return 0.0 if edge_length <= TOLERANCE_MM || wall_length <= TOLERANCE_MM
      cross = (edge.x.to_mm * wall.y.to_mm - edge.y.to_mm * wall.x.to_mm).abs
      return 0.0 if cross > edge_length * wall_length * 0.01
      ux = edge.x.to_mm / edge_length
      uy = edge.y.to_mm / edge_length
      perpendicular = ((wall_first.x.to_mm - first.x.to_mm) * uy -
        (wall_first.y.to_mm - first.y.to_mm) * ux).abs
      return 0.0 if perpendicular > WALL_MATCH_TOLERANCE_MM
      projections = [wall_first, wall_second].map do |point|
        (point.x.to_mm - first.x.to_mm) * ux + (point.y.to_mm - first.y.to_mm) * uy
      end
      [([projections.max, edge_length].min - [projections.min, 0.0].max), 0.0].max
    end

    # Offset only true external eaves from the structural wall footprint.
    # Abutment lines stay on the upper-wall frame so apron flashing and
    # framing terminate correctly. A change from fixed abutment to offset eave
    # on one straight wall creates a short return segment automatically.
    def offset_external_eaves(points, abutment_edges, overhang_mm)
      count = points.length
      source_indices = (0...count).to_a
      if signed_area_mm2(points).negative?
        points = points.reverse
        # Reversing vertices reverses and shifts their outgoing edge indices.
        source_indices = count.times.map { |index| (count - 2 - index) % count }
      end
      requested_offsets = overhang_mm.is_a?(Array) ? overhang_mm.map { |value| Float(value) } : Array.new(count, Float(overhang_mm))
      raise 'The roof edge-offset list no longer matches the selected wall footprint' unless requested_offsets.length == count
      offsets = source_indices.map { |source| abutment_edges.include?(source) ? 0.0 : requested_offsets[source] }
      lines = count.times.map do |index|
        first = points[index]
        second = points[(index + 1) % count]
        dx = second.x.to_mm - first.x.to_mm
        dy = second.y.to_mm - first.y.to_mm
        length = Math.hypot(dx, dy)
        raise 'A roof footprint edge has no usable length' if length <= TOLERANCE_MM
        normal = [dy / length, -dx / length]
        offset = offsets[index]
        {
          point: [first.x.to_mm + normal[0] * offset, first.y.to_mm + normal[1] * offset],
          direction: [dx, dy],
          vertex: [first.x.to_mm + normal[0] * offset, first.y.to_mm + normal[1] * offset]
        }
      end
      joins = count.times.map do |index|
        previous = lines[(index - 1) % count]
        current = lines[index]
        denominator = previous[:direction][0] * current[:direction][1] -
          previous[:direction][1] * current[:direction][0]
        if denominator.abs <= 1.0e-9
          previous_vertex = [
            points[index].x.to_mm + (previous[:point][0] - points[(index - 1) % count].x.to_mm),
            points[index].y.to_mm + (previous[:point][1] - points[(index - 1) % count].y.to_mm)
          ]
          current_vertex = current[:vertex]
          Math.hypot(previous_vertex[0] - current_vertex[0], previous_vertex[1] - current_vertex[1]) <= TOLERANCE_MM ?
            [current_vertex] : [previous_vertex, current_vertex]
        else
          qx = current[:point][0] - previous[:point][0]
          qy = current[:point][1] - previous[:point][1]
          fraction = (qx * current[:direction][1] - qy * current[:direction][0]) / denominator
          [[previous[:point][0] + previous[:direction][0] * fraction,
            previous[:point][1] + previous[:direction][1] * fraction]]
        end
      end

      result = joins.first.map { |xy| Geom::Point3d.new(xy[0].mm, xy[1].mm, points.first.z) }
      sources = []
      sources << nil if joins.first.length == 2
      count.times do |edge_index|
        current_index = result.length - 1
        sources[current_index] = source_indices[edge_index]
        following = joins[(edge_index + 1) % count]
        unless edge_index == count - 1
          result << Geom::Point3d.new(following.first[0].mm, following.first[1].mm, points.first.z)
        end
        if following.length == 2 && edge_index != count - 1
          connector_index = result.length - 1
          sources[connector_index] = nil
          result << Geom::Point3d.new(following.last[0].mm, following.last[1].mm, points.first.z)
        end
      end
      sources = sources.first(result.length)
      # Unequal offsets at a split wall end add generated return connectors.
      # At a concave corner those connectors can cross and enclose a clockwise
      # internal loop. Keep the exterior boundary, not that overlapping walk;
      # never reclassify a finite exposed span as a wall abutment to hide it.
      corrected = false
      loop do
        xy = result.map { |point| [point.x.to_mm, point.y.to_mm] }
        crossing = nil
        xy.each_index do |i|
          next unless sources[i].nil?
          ((i + 2)...xy.length).each do |j|
            next unless sources[j].nil?
            next if i.zero? && j == xy.length - 1
            a, b = xy[i], xy[(i + 1) % xy.length]
            c, d = xy[j], xy[(j + 1) % xy.length]
            u = [b[0] - a[0], b[1] - a[1]]
            v = [d[0] - c[0], d[1] - c[1]]
            denominator = u[0] * v[1] - u[1] * v[0]
            next if denominator.abs <= 1.0e-9
            q = [c[0] - a[0], c[1] - a[1]]
            t = (q[0] * v[1] - q[1] * v[0]) / denominator
            s = (q[0] * u[1] - q[1] * u[0]) / denominator
            next unless t > 0 && t < 1 && s > 0 && s < 1
            crossing = [i, j, [a[0] + t * u[0], a[1] + t * u[1]]]
            break
          end
          break if crossing
        end
        break unless crossing
        i, j, intersection = crossing
        exterior = xy[0..i] + [intersection] + xy[(j + 1)..-1]
        interior = [intersection] + xy[(i + 1)..j]
        if FloorOutline.area(exterior) > 0 && FloorOutline.area(interior) < 0
          next_xy = exterior
          next_sources = sources[0..i] + sources[j..-1]
        elsif FloorOutline.area(interior) > 0 && FloorOutline.area(exterior) < 0
          next_xy = interior
          next_sources = sources[i..j]
        else
          break # Not an internal offset loop; retain the normal rejection.
        end
        removed_sources = sources.compact - next_sources.compact
        if (removed_sources & abutment_edges).any?
          raise 'The roof eave overlap would remove a wall abutment edge'
        end
        result = next_xy.map { |x, y| Geom::Point3d.new(x.mm, y.mm, points.first.z) }
        sources = next_sources
        corrected = true
      end
      if corrected
        original = FloorOutline.validate(points.map { |point| [point.x.to_mm, point.y.to_mm] })
        candidate = FloorOutline.validate(result.map { |point| [point.x.to_mm, point.y.to_mm] })
        # Check complete coverage, including edges, not just corner samples.
        missing = FloorOutline.subtract(FloorOutline.triangles(original), FloorOutline.triangles(candidate)).sum { |part| FloorOutline.area(part).abs }
        raise 'The roof eave offset leaves part of the wall footprint uncovered' if missing > 0.01
      end
      validate_points!(result)
      [result, sources]
    end

    def framing_material_parameters(parameters)
      identity=parameters['roof_framing_material_id']
      return parameters if identity.to_s.empty?
      record=ProjectLibrary.material_records.find { |row| row['id']==identity }
      return parameters unless record
      factor=record['dimension_units']=='in' ? 25.4 : 1.0
      result=parameters.dup
      [['height','section_depth_mm',%w[truss_chord_depth_mm rafter_depth_mm]],
       ['width','section_width_mm',%w[member_width_mm]]].each do |field,section,keys|
        next if record.fetch('dimensions_not_applicable',{})[field]
        value=record[field]
        value=value.nil? || value=='' ? record[section] : Float(value)*factor
        next unless value.is_a?(Numeric) && value.finite? && value>0
        if field=='height'
          result['truss_verge_depth_mm'] ||= parameters.fetch('truss_chord_depth_mm',140.0)
        end
        keys.each { |key| result[key]=value }
      end
      result
    end

    # Freehand picks identify the bearing plate, not the sheet/eave plane.
    def freehand_bearing_parameters(parameters)
      return parameters unless parameters['bearing_from_picked_height'] &&
        parameters.fetch('construction', 'Trussed') == 'Trussed'
      footprint = parameters['wall_footprint_mm']
      return parameters if !footprint || footprint.empty?
      lift = Float(parameters.fetch('truss_chord_depth_mm', 140.0)) + 2.0
      perimeter = parameters.fetch('perimeter_mm')
      delta = Float(footprint.first[2]) + lift - Float(perimeter.first[2])
      parameters.merge('freehand_bearing_lift_mm' => lift,
        'perimeter_mm' => perimeter.map { |x, y, z| [x, y, Float(z) + delta] })
    end

    def conventional_bearing_parameters(parameters)
      unless parameters['construction'] == 'Conventional — cut on site'
        return parameters.reject { |key,_| key=='conventional_edge_base_heights_mm' }
      end
      bearings = CompoundRoofFraming.conventional_bearings(parameters)
      picked_footprint = parameters['bearing_from_picked_height'] && parameters['wall_footprint_mm']
      return parameters if bearings.empty? && !picked_footprint
      points = parameter_points(parameters)
      blocked = Array(parameters['gable_edges']) + Array(parameters['abutment_edges'])
      pitch = Float(parameters.fetch('pitch_degrees')).degrees
      depth = Float(parameters.fetch('rafter_depth_mm',190.0))
      seating = CompoundRoofFraming.roof_frame_seating_mm(parameters)
      targets = {}
      points.each_with_index do |first,index|
        next if blocked.include?(index)
        second = points[(index+1)%points.length]
        dx,dy = second.x.to_mm-first.x.to_mm,second.y.to_mm-first.y.to_mm
        length = Math.hypot(dx,dy)
        next if length < 1
        x,y = (first.x.to_mm+second.x.to_mm)/2,(first.y.to_mm+second.y.to_mm)/2
        hit = CompoundRoofFraming.conventional_bearing_hit([x,y,0],[x-dy/length*100000,y+dx/length*100000,0],bearings)
        if hit && picked_footprint
          bearing_point=Geom::Point3d.new((x-dy/length*hit[:distance]).mm,(y+dx/length*hit[:distance]).mm,first.z)
          hit=nil unless point_in_polygon_mm?(bearing_point,points) || point_on_polygon_boundary_mm?(bearing_point,points)
        end
        if hit
          targets[index] = hit[:z]+depth/Math.cos(pitch)-depth/5.0+seating-hit[:distance]*Math.tan(pitch)
        elsif picked_footprint
          # Unbacked freehand edges retain the picked bearing level, never a remote wall.
          offset=Array(parameters['edge_eaves_mm'])[index] || parameters.fetch('eave_overhang_mm',450.0)
          targets[index] = Float(picked_footprint.first[2])+depth/Math.cos(pitch)-depth/5.0+seating-Float(offset)*Math.tan(pitch)
        end
      end
      return parameters if targets.empty?
      target = targets.values.min
      delta = target-Float(parameters['perimeter_mm'].first[2])
      parameters.merge('conventional_bearing_reference_mm'=>target,
        'conventional_edge_base_heights_mm'=>points.each_index.map { |index| targets.fetch(index,target) },
        'perimeter_mm'=>parameters['perimeter_mm'].map { |x,y,z| [x,y,Float(z)+delta] })
    end

    def full_gable_network(network, parameters)
      points=parameter_points(parameters)
      return network unless points.instance_variable_get(:@roof_distance_offsets_mm)
      inactive=Array(parameters['gable_edges'])+Array(parameters['abutment_edges'])
      tangent=points.instance_variable_get(:@roof_tangent)
      retained=Array(network['gable']).reject do |edge|
        Array(parameters['gable_edges']).any? do |index|
          edge.all? { |xyz| point_on_segment_mm?(Geom::Point3d.new(xyz.map(&:mm)),points[index],points[(index+1)%points.length]) }
        end
      end
      baselines=Array(parameters['gable_edges']).map do |index|
        [points[index],points[(index+1)%points.length]].map do |point|
          [point.x.to_mm,point.y.to_mm,points.first.z.to_mm+roof_height_mm(point.x.to_mm,point.y.to_mm,points,inactive)*tangent]
        end
      end
      network.merge('gable'=>retained+baselines)
    end

    def gable_support_parameters(parameters, network)
      return parameters unless parameters['conventional_edge_base_heights_mm']
      perimeter=parameters.fetch('perimeter_mm').map(&:dup)
      Array(parameters['gable_edges']).each do |index|
        a,b=perimeter[index],perimeter[(index+1)%perimeter.length]
        baseline=Array(network['gable']).find do |edge|
          edge.all? { |xyz| point_on_segment_mm?(Geom::Point3d.new(xyz[0].mm,xyz[1].mm,0),Geom::Point3d.new(a[0].mm,a[1].mm,0),Geom::Point3d.new(b[0].mm,b[1].mm,0)) }
        end
        next unless baseline
        [index,(index+1)%perimeter.length].each do |vertex|
          point=perimeter[vertex]
          match=baseline.min_by { |xyz| Math.hypot(xyz[0]-point[0],xyz[1]-point[1]) }
          point[2]=match[2]
        end
      end
      parameters.merge('perimeter_mm'=>perimeter)
    end

    def full_gable_wall_edge(parameters, index)
      perimeter = parameters.fetch('perimeter_mm')
      first,second = perimeter[index],perimeter[(index+1)%perimeter.length]
      dx,dy = second[0]-first[0],second[1]-first[1]
      length = Math.hypot(dx,dy)
      return nil if length <= TOLERANCE_MM
      ux,uy = dx/length,dy/length
      wall = Array(parameters['finished_wall_footprint_mm'])
      wall = Array(parameters['wall_footprint_mm']) if wall.empty?
      candidates = wall.each_index.filter_map do |i|
        a,b = wall[i],wall[(i+1)%wall.length]
        wx,wy = b[0]-a[0],b[1]-a[1]
        next if (ux*wy-uy*wx).abs > 0.01
        distances = [a,b].map { |v| (v[0]-first[0])*(-uy)+(v[1]-first[1])*ux }
        next if distances.min < -TOLERANCE_MM
        runs = [a,b].map { |v| (v[0]-first[0])*ux+(v[1]-first[1])*uy }.sort
        next if [runs[1],length].min-[runs[0],0].max <= TOLERANCE_MM
        {distance:distances.sum/2.0, runs:runs, z:(a[2]+b[2])/2.0}
      end
      closest = candidates.min_by { |edge| edge[:distance] }
      return nil unless closest
      aligned = candidates.select { |edge| (edge[:distance]-closest[:distance]).abs<TOLERANCE_MM }
      runs = aligned.flat_map { |edge| edge[:runs] }.minmax
      runs.map { |run| [first[0]+ux*run-uy*closest[:distance],first[1]+uy*run+ux*closest[:distance],closest[:z]] }
    end

    def full_gable_parameters(parameters)
      offsets = parameters.fetch('gable_offsets_mm',{}).transform_keys(&:to_s)
      extra_setbacks = parameters.fetch('gable_extra_setbacks_mm', {}).transform_keys(&:to_s)
      Array(parameters['gable_edges']).each do |index|
        wall = full_gable_wall_edge(parameters,index)
        raise 'Full gable requires its finished wall boundary' unless wall
        perimeter = parameters.fetch('perimeter_mm')
        a,b = perimeter[index],perimeter[(index+1)%perimeter.length]
        dx,dy = b[0]-a[0],b[1]-a[1]
        length = Math.hypot(dx,dy)
        extra = Float(extra_setbacks.fetch(index.to_s, 0.0))
        raise 'Additional gable setback must be a finite distance between 0 and 2000mm' unless extra.finite? && extra.between?(0, 2000)
        offsets[index.to_s] = ((wall.first[0]-a[0])*(-dy)+(wall.first[1]-a[1])*dx)/length + extra
        raise 'Combined gable setback from the barge must be between 0 and 2000mm' unless offsets[index.to_s].between?(0, 2000)
      end
      parameters.merge('gable_offsets_mm'=>offsets)
    end

    def layer_surface_parameters(parameters)
      return parameters unless parameters['layer_stack'] && !parameters.key?('_layer_surface_lift_mm')
      pitch=Float(parameters.fetch('pitch_degrees'))
      inserts=Array(parameters['insert_gables'])
      unless inserts.empty?
        unless parameters['cover_type']=='Asphalt shingles'
          raise ArgumentError, 'Ordered layers on metal inserted gables need an explicit junction detail.'
        end
      end
      if inserts.any? { |insert| (Float(insert.fetch('pitch_degrees',pitch))-pitch).abs>=0.0001 }
        rows=LayerStack.physical_rows(Array(parameters['roof_recorded_layers'])).reject { |row| row['enabled']==false }
        unless rows.length==1 && rows.first['representation']=='drawn'
          raise ArgumentError, 'Mixed-pitch inserted gables need a single drawn structural deck.'
        end
      end
      cosine=Math.cos(pitch.degrees)
      lift=RoofAddedLayers.offset(parameters,'covering',face:'end',normal_z:cosine)/cosine
      if parameters['cover_type']=='Asphalt shingles'
        lift-=(parameters['blanket_installed_mm']+parameters['batten_depth_mm'])/cosine
      end
      parameters.merge('_layer_surface_lift_mm'=>lift,'perimeter_mm'=>parameters.fetch('perimeter_mm').map{|x,y,z|[x,y,Float(z)+lift]})
    end

    def layer_reference_parameters(parameters)
      return parameters unless parameters.key?('_layer_surface_lift_mm')
      lift=parameters['_layer_surface_lift_mm']
      parameters.reject{|key,_|key=='_layer_surface_lift_mm'}.merge('perimeter_mm'=>parameters.fetch('perimeter_mm').map{|x,y,z|[x,y,Float(z)-lift]})
    end

    def build(model, parameters, parent = nil, detail_context: nil)
      p = full_gable_parameters(conventional_bearing_parameters(freehand_bearing_parameters(framing_material_parameters(parameters.transform_keys(&:to_s)))))
      p['include_gutters'] = true unless p.key?('include_gutters')
      p['include_cappings'] = true unless p.key?('include_cappings')
      p['show_blanket'] = true unless p.key?('show_blanket')
      p['show_battens'] = true unless p.key?('show_battens')
      p['show_framing'] = true unless p.key?('show_framing')
      p['blanket_mm'] ||= 55.0
      p['blanket_installed_mm'] ||= 10.0
      p['batten_spacing_mm'] ||= 900.0
      p['batten_width_mm'] ||= 70.0
      p['batten_depth_mm'] ||= 35.0
      p['frame_spacing_mm'] ||= 600.0
      p['member_width_mm'] ||= 45.0
      p['truss_chord_depth_mm'] ||= 140.0
      p['web_depth_mm'] ||= 90.0
      p['rafter_depth_mm'] ||= 190.0
      p['ridge_width_mm'] ||= 35.0
      p['ridge_depth_mm'] ||= 240.0
      p['gutter_lip_clearance_mm'] ||= 10.0
      p['capping_wing_mm'] ||= 125.0
      p['barge_wing_mm'] ||= 160.0
      p['barge_overlap_mm'] ||= 30.0
      p['gable_offsets_mm'] ||= {}
      p['gable_material_ids'] ||= {}
      p['abutment_edges'] ||= []
      p['exposed_abutment_edges'] ||= []
      p['insert_gables'] ||= []
      p['abutment_wall_pids'] ||= {}
      pitch = Float(p.fetch('pitch_degrees'))
      raise 'Pitch must be between 5 and 60 degrees' unless pitch.finite? && pitch.between?(5, 60)
      covering=LibraryAdapter.texture_record(p['roof_material_id']) if p['roof_material_id']
      p['cover_type']=covering && covering['gable_shingle_covering']==true ? 'Asphalt shingles' : 'Colorbond corrugated'
      if p['cover_type']=='Asphalt shingles'
        p['include_blanket']=false
        RoofDetails.validate_shingle_cover!(p.merge('pitch'=>pitch))
      end
      p=layer_surface_parameters(p)

      raw = p.fetch('perimeter_mm')
      points = parameter_points(p, include_finished_sections: false)
      validate_points!(points)
      points.reverse! if signed_area_mm2(points).negative?
      base_z_mm = points.first.z.to_mm
      gable_edges = Array(p.fetch('gable_edges', [])).map { |index| Integer(index) }.uniq.sort
      abutment_edges = Array(p.fetch('abutment_edges', [])).map { |index| Integer(index) }.uniq.sort
      exposed_abutment_edges = Array(p.fetch('exposed_abutment_edges', [])).map { |index| Integer(index) }.uniq.sort
      inactive_edges = (gable_edges + abutment_edges).uniq.sort
      raise 'A compound roof must retain at least one pitched eave edge' if inactive_edges.length >= points.length
      invalid_gable_edges = gable_edges.reject { |index| index.between?(0, points.length - 1) }
      raise 'A selected gable edge is no longer part of this roof perimeter' unless invalid_gable_edges.empty?
      invalid_abutment_edges = abutment_edges.reject { |index| index.between?(0, points.length - 1) }
      raise 'A selected wall-abutment edge is no longer part of this roof perimeter' unless invalid_abutment_edges.empty?
      raise 'An exposed abutment must also be a wall abutment' unless (exposed_abutment_edges - abutment_edges).empty?
      raise 'A perimeter edge cannot be both a gable and a wall abutment' unless (gable_edges & abutment_edges).empty?

      partition = model.entities.add_group
      partition.name = 'SBG compound roof calculation — temporary'
      begin
        base_face = partition.entities.add_face(points)
        raise 'The traced perimeter could not form a roof face' unless base_face
        add_partition_lines(partition.entities, points, inactive_edges) unless p['stepped_abutment_layout']
        edges = partition.entities.grep(Sketchup::Edge)
        partition.entities.intersect_with(true, IDENTITY, partition.entities, IDENTITY, true, edges)
        cells = partition.entities.grep(Sketchup::Face).select do |candidate|
          point_in_polygon_mm?(face_centroid(candidate), points)
        end
        raise 'The roof calculation became too complex; simplify the traced perimeter' if cells.length > MAX_PARTITION_FACES

        group = parent || model.entities.add_group
        group.entities.clear! if parent
        group.name = 'SB Compound roof — equal pitch envelope'
        group.layer = model.layers[0]
        roof_sheet_layer = model.layers['SB_ROOFS'] || model.layers.add('SB_ROOFS')
        p['roof_material_id'] ||= default_roof_material_id
        material = RoofDetails.material_for(model,p,'roof','SB Roof covering')
        tan_pitch = Math.tan(pitch.degrees)
        triangle_count = 0

        bulk = cells.length >= BULK_PARTITION_FACES && group.entities.respond_to?(:build)
        projection = points.map { |point| [point.x.to_mm, point.y.to_mm] } if bulk
        height_cache = {}
        if bulk && detail_context && (caches = detail_context[:height_caches])
          # Repeated stability candidates use the same height field even when their triangles differ.
          key = [projection, inactive_edges, points.instance_variable_get(:@roof_distance_offsets_mm)]
          height_cache = (caches[key] ||= {})
        end
        height_at = lambda do |x, y|
          height_cache[[x, y]] ||= roof_height_mm(x, y, points, inactive_edges, projection: projection)
        end
        emit_roof_faces(group.entities, bulk) do |builder|
          cells.each do |cell|
            mesh = cell.mesh(0)
            mesh.polygons.each do |polygon|
              indices = polygon.map(&:abs)
              next unless indices.length == 3
              vertices = indices.map do |index|
                flat = mesh.point_at(index)
                Geom::Point3d.new(flat.x, flat.y, (base_z_mm + height_at.call(flat.x.to_mm, flat.y.to_mm) * tan_pitch).mm)
              end
              next if triangle_area_mm2(vertices) < 0.01
              roof_face = builder.add_face(vertices)
              next unless roof_face
              roof_face.reverse! if roof_face.normal.z.negative?
              roof_face.material = material
              roof_face.back_material = material
              triangle_count += 1
            end
          end
        end
        stepped = p['stepped_abutment_layout']
        raise 'No roof planes were generated from the traced perimeter' if triangle_count.zero? && !stepped

        # Keep the assembly container untagged so each roof subsystem can be
        # shown independently. SB_ROOFS controls only the roof-sheet geometry.
        group.entities.grep(Sketchup::Face).each { |face| face.layer = roof_sheet_layer }
        group.entities.grep(Sketchup::Edge).each { |edge| edge.layer = roof_sheet_layer }

        overlap_faces_removed = remove_coplanar_overlaps(group)
        # Dense native intersections can leave overlapping or missing sheet slivers.
        unless !stepped && roof_surface_area_report(group, p.merge('resolved_insert_gables' => []))[:passed] &&
               (!bulk || group.entities.grep(Sketchup::Edge).none? { |edge| edge.faces.length > 2 })
          # Keep the usual partition first, then retry tiny junction faces at a larger scale.
          scales = stepped ? [100.0] : [1.0, 100.0]
          precision_retry = false
          scales.each do |scale|
            group.entities.clear!
            cells = if stepped
              layout = points.instance_variable_get(:@stepped_abutment_points)
              FloorOutline.clip(precise_partition_cells(layout, points.instance_variable_get(:@stepped_abutment_inactive)), FloorOutline.triangles(points.map { |v| [v.x.to_mm, v.y.to_mm] }))
            else
              precise_partition_cells(points, inactive_edges)
            end
            box_gutter_edge = balcony_box_gutter_edge(p) if stepped
            if stepped && (box_gutter_edge || !Array(stepped['closed_return_wall_pids']).empty? || detail_context&.fetch(:trial_stepped_split, false))
              split = stepped_split_surface(points, stepped, cells, base_z_mm, tan_pitch, height_at)
            end
            sheets = split ? split.fetch(:sheets) : cells.map do |cell|
              cell.map { |x, y| [x, y, base_z_mm + height_at.call(x, y) * tan_pitch] }
            end
            if precision_retry
              sheets = canonical_precision_sheet_vertices(sheets, p.fetch('perimeter_mm')) do |x, y|
                base_z_mm + height_at.call(x, y) * tan_pitch
              end
            end
            emitted = emit_roof_faces_with_precision_retry(group.entities, bulk || stepped, scale) do |builder|
              sheets.each do |cell|
                (1...cell.length - 1).each do |fan|
                  vertices = [cell[0], cell[fan], cell[fan + 1]].map do |x, y, z|
                    Geom::Point3d.new((x * scale).mm, (y * scale).mm, (z * scale).mm)
                  end
                  next if triangle_area_mm2(vertices) < 0.01
                  face = builder.add_face(vertices)
                  next unless face
                  face.reverse! if face.normal.z.negative?
                  face.material = face.back_material = material
                end
              end
            end
            unless emitted
              precision_retry = true
              next
            end
            group.entities.transform_entities(Geom::Transformation.scaling(1.0 / scale), group.entities.to_a)
            group.entities.grep(Sketchup::Face).each { |face| face.layer = roof_sheet_layer }
            group.entities.grep(Sketchup::Edge).each { |edge| edge.layer = roof_sheet_layer }
            overlap_faces_removed += remove_coplanar_overlaps(group)
            if split
              flashing = group.entities.add_group
              flashing.name = 'Tapered step flashing'
              flashing.set_attribute(D, 'role', 'stepped_abutment_flashing')
              flashing.layer = roof_sheet_layer
              flashing_material = CompoundRoofDetails.capping_finish(model, p)
              split.fetch(:flashing).each do |polygon|
                face = flashing.entities.add_face(polygon.map { |point| Geom::Point3d.new(*point.map(&:mm)) })
                raise 'Could not close the stepped roof junction' unless face
                face.material = face.back_material = flashing_material
              end
            end
            break if roof_surface_area_report(group, p.merge('resolved_insert_gables' => []))[:passed] &&
              (!bulk || group.entities.grep(Sketchup::Edge).none? { |edge| edge.faces.length > 2 })
          end
        end
        if bulk && group.entities.grep(Sketchup::Edge).any? { |edge| edge.faces.length > 2 }
          raise 'The generated roof contains overlapping sheet edges'
        end

        if stepped && p['abutment_ridge_extension_mm']
          group = extend_abutment_ridge(model, parent, group, p, roof_sheet_layer, tan_pitch)
        end

        # The calculation deliberately triangulates each plane. Hide only the
        # coplanar construction edges so hips, valleys and ridges stay visible.
        group.entities.grep(Sketchup::Edge).each do |edge|
          next unless edge.faces.length == 2
          next unless edge.faces[0].normal.dot(edge.faces[1].normal) > 0.999_999
          edge.soft = true
          edge.smooth = true
        end

        base_network = roof_network(group, points, gable_edges, abutment_edges,
          welded_ridge: !!p['abutment_ridge_extension_mm'])
        finish_network = p['abutment_ridge_extension_mm'] ?
          roof_network(group, points, gable_edges, abutment_edges) : base_network
        network = build_insert_gables(model, group, p, points, inactive_edges, base_z_mm, tan_pitch, base_network)
        build_gable_cladding(model, group, p, points, gable_edges, inactive_edges, base_z_mm, tan_pitch)
        RoofEaveLengths.framing_handoff(model, group, p, network) if p.fetch('show_framing', true)
        if detail_context
          # Preserve the exact pre-normalization inputs used by the detail builders.
          detail_context[:parameters] = Marshal.load(Marshal.dump(p))
          detail_context[:network] = finish_network
        else
          build_finish_details(model, group, p, finish_network)
        end

        p['perimeter_mm'] = points.map { |point| [point.x.to_mm, point.y.to_mm, base_z_mm] }
        p['gable_edges'] ||= []
        p['abutment_edges'] ||= []
        p['exposed_abutment_edges'] ||= []
        group.set_attribute(D, 'kind', 'compound_roof')
        group.set_attribute(D, 'roof_envelope_version', 2)
        group.set_attribute(D, 'compound_roof_version', 1)
        group.set_attribute(D, 'roof_plane_count', group.entities.grep(Sketchup::Face).length)
        group.set_attribute(D, 'overlap_faces_removed', overlap_faces_removed)
        group.set_attribute(D, 'roof_network_json', network.to_json)
        group.set_attribute(D, 'roof_network_counts_json', network.transform_values(&:length).to_json)
        framing_generated = p.fetch('show_framing', true)
        p['framing_status'] = framing_generated ? 'current' : p.fetch('framing_status', 'not_generated')
        RoofCeilingLining.build(model, group, layer_reference_parameters(p)) if p[RoofCeilingLining::KEY]
        group.set_attribute(D, 'compound_parameters_json', layer_reference_parameters(p).to_json)
        group.set_attribute(D, 'framing_status', p['framing_status'])
        group.set_attribute(D, 'requires_engineering_review', true)
        group.set_attribute(D, 'scope', framing_generated ?
          'Equal-pitch compound roof with generated framing; engineering review required' :
          'Finished equal-pitch compound roof envelope; framing not generated')
        RoofAddedLayers.build(model,group,p,ordered_supported:true,ordered_outline:points.map{|point|[point.x.to_mm,point.y.to_mm]})
        group
      ensure
        model.entities.erase_entities(partition) if partition.valid?
      end
    end

    def extend_abutment_ridge(model, parent, source, parameters, layer, tangent)
      start, finish = parameters.fetch('abutment_ridge_extension_mm')
      raise 'A wall ridge extension requires two 3D endpoints' unless [start, finish].all? do |point|
        point.is_a?(Array) && point.length == 3 && point.all? { |value| value.is_a?(Numeric) && value.finite? }
      end
      axis = (finish[0] - start[0]).abs >= (finish[1] - start[1]).abs ? 0 : 1
      cross = 1 - axis
      limits = [start[axis], finish[axis]].minmax
      unless limits.last - limits.first > TOLERANCE_MM &&
             (start[cross] - finish[cross]).abs <= TOLERANCE_MM &&
             (start[2] - finish[2]).abs <= TOLERANCE_MM
        raise 'A wall ridge extension must be level and aligned with the roof plan'
      end

      perimeter = parameter_points(parameters)
      hit = Geom::Point3d.new(*finish.map(&:mm))
      unless Array(parameters['abutment_edges']).any? do |edge|
        point_on_segment_mm?(hit, perimeter.fetch(edge), perimeter.fetch((edge + 1) % perimeter.length))
      end
        raise 'The specified ridge extension no longer meets an abutted wall'
      end

      unless source.entities.grep(Sketchup::Group).empty?
        raise 'A wall ridge extension cannot replace an existing split flashing detail'
      end
      replacement = model.entities.add_group
      replacement.name = source.name
      replacement.layer = source.layer
      scale = 100.0
      source.entities.grep(Sketchup::Face).each do |face|
        a, b, c, d = face.plane
        raise 'Unexpected vertical roof sheet' if c.abs < 1e-9
        current = ->(x, y) { (-d - a * x.mm - b * y.mm).to_mm / c }
        polygon = face.outer_loop.vertices.map { |vertex| vertex.position.to_a.take(2).map(&:to_mm) }
        before = clip_ridge_piece(polygon) { |point| limits.first - point[axis] }
        after = clip_ridge_piece(polygon) { |point| point[axis] - limits.last }
        middle = clip_ridge_piece(polygon) { |point| point[axis] - limits.first }
        middle = clip_ridge_piece(middle) { |point| limits.last - point[axis] }
        pieces = [[before, current], [after, current]]
        [-1, 1].each do |side|
          section = clip_ridge_piece(middle) { |point| side * (point[cross] - start[cross]) }
          raise_plane = ->(x, y) { start[2] - tangent * side * ([x, y][cross] - start[cross]) }
          difference = ->(point) { raise_plane.call(*point) - current.call(*point) }
          if section.all? { |point| difference.call(point).abs < 1e-7 }
            pieces << [section, current]
          else
            pieces << [clip_ridge_piece(section, &difference), raise_plane]
            pieces << [clip_ridge_piece(section) { |point| -difference.call(point) }, current]
          end
        end
        pieces.each do |part, elevation|
          next if part.length < 3 || FloorOutline.area(part).abs < 0.05
          vertices = part.map do |x, y|
            Geom::Point3d.new(*[x, y, elevation.call(x, y)].map { |value| (value * scale).mm })
          end.uniq
          (1...vertices.length - 1).each do |i|
            triangle = vertices.values_at(0, i, i + 1)
            next if triangle_area_mm2(triangle) < 0.05
            begin
              sheet = replacement.entities.add_face(triangle)
            rescue ArgumentError
              raise if triangle_area_mm2(triangle) > scale * scale
              next
            end
            next unless sheet
            sheet.reverse! if sheet.normal.z.negative?
            sheet.material = sheet.back_material = face.material
          end
        end
      end
      open_edges = replacement.entities.grep(Sketchup::Edge).select { |edge| edge.faces.one? }
      junctions = open_edges.flat_map(&:vertices).uniq.map(&:position)
      open_edges.each do |edge|
        junctions.each do |point|
          next unless edge.valid? && point.distance_to_line(edge.line) < 1.0e-6.mm
          start, finish = edge.vertices.map(&:position)
          next unless point.distance(start) > 1.0e-6.mm && point.distance(finish) > 1.0e-6.mm &&
            (point - start).dot(point - finish) < 0
          edge.split(point)
        end
      end
      joined = model.entities.add_group
      joined.name = replacement.name
      joined.layer = replacement.layer
      joined.entities.add_instance(replacement.definition, IDENTITY).explode
      replacement.erase!
      replacement = joined
      replacement.entities.transform_entities(Geom::Transformation.scaling(1.0 / scale), replacement.entities.to_a)
      remove_coplanar_overlaps(replacement)
      unless roof_surface_area_report(replacement, parameters)[:passed]
        raise 'The ridge extension left gaps or overlap in the roof sheets'
      end
      unless replacement.entities.grep(Sketchup::Edge).any? do |edge|
        roof_edge_role(edge) == 'ridge' && edge.vertices.any? { |vertex| vertex.position.distance(hit) <= TOLERANCE_MM.mm }
      end
        raise 'The rebuilt ridge did not reach the abutment'
      end
      replacement.entities.each { |entity| entity.layer = layer }
      if parent
        source.entities.clear!
        source.entities.add_instance(replacement.definition, Geom::Transformation.new).explode
        replacement.erase!
        source
      else
        source.erase!
        replacement
      end
    rescue
      replacement.erase! if replacement&.valid?
      raise
    end

    def clip_ridge_piece(polygon)
      polygon.each_index.flat_map do |index|
        first, last = polygon[index], polygon[(index + 1) % polygon.length]
        from, to = yield(first), yield(last)
        vertices = from >= 0 ? [first] : []
        if (from >= 0) != (to >= 0)
          fraction = from / (from - to)
          vertices << first.zip(last).map { |a, b| a + (b - a) * fraction }
        end
        vertices
      end
    end

    def stepped_split_controls(points, stepped)
      axis, direction, first = stepped.fetch('wall_run')
      outline = stepped.fetch('outline')
      coordinate = outline.fetch(first + 1).fetch(axis)
      return_edge = outline.fetch(first)
      across = 1 - axis
      inactive = points.instance_variable_get(:@stepped_abutment_inactive)
      previous = (first - 1) % outline.length
      fallback = false
      if return_edge == outline.fetch(first + 1) && inactive.include?(previous) && !Array(stepped['closed_return_wall_pids']).empty?
        anchor = outline.fetch(previous)
        edge_map = points.instance_variable_get(:@stepped_abutment_edge_map)
        actual_eave = outline.each_index.any? do |index|
          next false if inactive.include?(index) || Array(edge_map[index]).empty?
          a, b = outline[index], outline[(index + 1) % outline.length]
          [a, b].include?(anchor) && [a, b].all? do |point|
            (point[across] - anchor[across]).abs <= TOLERANCE_MM && (point[axis] - coordinate) * direction <= TOLERANCE_MM
          end && Array(edge_map[index]).any? do |edge|
            edge.is_a?(Integer) && edge.between?(0, points.length-1) &&
              [points[edge],points[(edge+1)%points.length]].all? { |point| FloorOutline.on_segment?(a,b,[point.x.to_mm,point.y.to_mm]) }
          end
        end
        if actual_eave
          return_edge = anchor
          fallback = true
        end
      end
      # Limit the trial to the eave line adjoining this wall return on
      # the balcony side. Use the actual return direction for mirrored roofs.
      balcony_eaves = outline.each_index.select do |index|
        next false if inactive.include?(index)
        next false if fallback && Array(points.instance_variable_get(:@stepped_abutment_edge_map)[index]).empty?

        a, b = outline[index], outline[(index + 1) % outline.length]
        [a, b].all? do |point|
          (point[across] - return_edge[across]).abs <= TOLERANCE_MM &&
            (point[axis] - coordinate) * direction <= TOLERANCE_MM
        end
      end
      return if balcony_eaves.empty?

      [axis, direction, coordinate, inactive | balcony_eaves]
    end

    def stepped_split_surface(points, stepped, cells, base_z_mm, tan_pitch, height_at)
      controls = stepped_split_controls(points, stepped)
      return unless controls

      axis, direction, coordinate, main_inactive = controls
      layout = points.instance_variable_get(:@stepped_abutment_points)
      main_heights = {}
      main_height = lambda do |x, y|
        main_heights[[x, y]] ||= base_z_mm + tan_pitch * roof_height_candidates(
          x, y, layout, main_inactive, require_visible: false
        ).map(&:last).min
      end
      balcony_height = ->(x, y) { base_z_mm + tan_pitch * height_at.call(x, y) }
      result = SteppedAbutmentSurface.split_sections(
        cells, axis: axis, coordinate: coordinate, main_direction: direction,
        main_height: main_height, balcony_height: balcony_height
      )
      result unless result.fetch(:flashing).empty?
    end

    def emit_roof_faces_with_precision_retry(entities, bulk, scale, &block)
      emit_roof_faces(entities, bulk, &block)
      true
    rescue ArgumentError => error
      raise unless scale == 1.0 && error.message == 'Points are not planar'

      # The existing next attempt rebuilds these same required sheets at 100x.
      entities.clear!
      false
    end

    def canonical_precision_sheet_vertices(sheets, perimeter, &height)
      weld_mm = 0.0254 # SketchUp's native 0.001-inch coincidence scale.
      plane_epsilon = 1.0e-6
      planes = {}
      plane_for = lambda do |point|
        next planes[point] if planes.key?(point)
        x,y,z = point
        near_boundary = perimeter.each_with_index.any? do |a,index|
          b=perimeter[(index+1)%perimeter.length];dx=b[0]-a[0];dy=b[1]-a[1];length=dx*dx+dy*dy
          t=length.zero? ? 0 : [[((x-a[0])*dx+(y-a[1])*dy)/length,0].max,1].min
          Math.hypot(x-a[0]-t*dx,y-a[1]-t*dy)<=2*weld_mm
        end
        if near_boundary
          planes[point]=nil
          next nil
        end
        centre=height.call(x,y)
        gx=(height.call(x+weld_mm,y)-height.call(x-weld_mm,y))/(2*weld_mm)
        gy=(height.call(x,y+weld_mm)-height.call(x,y-weld_mm))/(2*weld_mm)
        affine=(centre-z).abs<=plane_epsilon && [-1,0,1].product([-1,0,1]).all? do |dx,dy|
          (height.call(x+dx*weld_mm,y+dy*weld_mm)-centre-gx*dx*weld_mm-gy*dy*weld_mm).abs<=plane_epsilon
        end
        planes[point]=affine ? [gx,gy] : nil
      end
      bins=Hash.new{|hash,key|hash[key]=[]};mapping={}
      sheets.flatten(1).uniq.sort.each do |point|
        x,y,z=point;key=[(x/weld_mm).floor,(y/weld_mm).floor]
        candidates=(-1..1).flat_map{|dx|(-1..1).flat_map{|dy|bins[[key[0]+dx,key[1]+dy]]}}.uniq
        cluster=candidates.find do |members|
          next false unless members.all?{|other|Math.sqrt(point.zip(other).sum{|a,b|(a-b)**2})<=weld_mm}
          own=plane_for.call(point);next false unless own
          members.all? do |other|
            plane=plane_for.call(other)
            plane && own.zip(plane).all?{|a,b|(a-b).abs<=plane_epsilon} &&
              (other[2]+plane[0]*(x-other[0])+plane[1]*(y-other[1])-z).abs<=plane_epsilon
          end
        end
        if cluster
          cluster<<point;mapping[point]=cluster.first
        else
          cluster=[point];bins[key]<<cluster;mapping[point]=point
        end
      end
      sheets.map{|cell|cell.map{|point|mapping.fetch(point)}}
    end

    def emit_roof_faces(entities, bulk, &block)
      bulk ? entities.build(&block) : block.call(entities)
    end

    def remove_coplanar_overlaps(group)
      removed = 0
      loop do
        target = group.entities.grep(Sketchup::Edge).find do |edge|
          edge.faces.length > 2 && edge.faces.combination(2).all? { |first, second| first.normal.dot(second.normal) > 0.999_999 }
        end
        break unless target
        first_point, second_point = target.vertices.map(&:position)
        midpoint = Geom.linear_combination(0.5, first_point, 0.5, second_point)
        direction = second_point - first_point
        normal = target.faces.first.normal
        sides = target.faces.group_by do |face|
          value = direction.cross(face_centroid(face) - midpoint).dot(normal)
          value < 0 ? -1 : 1
        end
        duplicates = sides.values.find { |faces| faces.length > 1 }
        break unless duplicates
        keep = duplicates.max_by(&:area)
        erase = duplicates.reject { |face| face == keep }
        group.entities.erase_entities(erase)
        removed += erase.length
      end
      removed
    end

    def edit(group)
      raise 'Select a valid SBG compound roof' unless group&.valid?
      parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      roof_finishes = RoofDetails.choices('Colorbond corrugated')
      raise 'The SBG Colorbond roof catalogue is unavailable' if roof_finishes.empty?
      selected = roof_finishes.find { |record| record['id'] == parameters['roof_material_id'] } || roof_finishes.first
      framing_current = group.get_attribute(D, 'framing_status') == 'current'
      data = editor_data(parameters, roof_finishes, selected['id'], framing_current, 'edit')
      framing = group.entities.grep(Sketchup::Group).find { |item| item.get_attribute(D, 'role') == 'roof_framing' }
      data[:fit_summary] = framing ? CompoundRoofFraming.fit_summary(framing) : 'Fit assessment available after framing generation; connections remain unverified.'
      data[:fit_summary] = "Previous framing only — regenerate after roof changes. #{data[:fit_summary]}" if framing && !framing_current
      data.delete(:fit_summary) if parameters.fetch('construction', 'Trussed').start_with?('Conventional')
      @roof_editor&.close
      @roof_editor = UI::HtmlDialog.new(
        dialog_title: 'Solid Building Group — Roof', preferences_key: 'sbg_compound_roof_editor',
        scrollable: true, resizable: true, width: 650, height: 780,
        style: UI::HtmlDialog::STYLE_DIALOG
      )
      attach_covered_ceiling_editor(group, parameters, data)
      editor = @roof_editor
      RoofLibrary.attach(editor,parameters)
      editor.add_action_callback('close') { editor.close }
      editor.add_action_callback('apply_roof') do |_dialog, payload|
        values = JSON.parse(payload)
        editor.close
        next unless group.valid?
        replacement = apply_editor_values(group, values)
        edit(replacement) if replacement&.valid?
      rescue StandardError => error
        UI.messagebox("SBG compound roof: #{error.message}")
      end
      editor.add_action_callback('edit_gable') do
        editor.close
        start_gable_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('add_insert_gable') do
        editor.close
        start_insert_gable_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('edit_insert_gable') do
        editor.close
        start_existing_insert_gable_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('set_insert_ceiling') do
        editor.close
        start_front_insert_ceiling_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('clear_insert_ceiling') do
        next unless group.valid?
        parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
        editor.close
        replacement = replace_with_update(group,
          envelope_update(parameters).merge('front_insert_ceiling_polygons_mm' => []),
          'SBG clear Insert Gable ceiling boundary')
        edit(replacement) if replacement&.valid?
      rescue StandardError => error
        UI.messagebox("SBG Insert Gable ceiling: #{error.message}")
      end
      editor.add_action_callback('edit_eave') do
        editor.close
        start_eave_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('edit_abutment') do
        editor.close
        start_abutment_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('edit_exposed_abutment') do
        editor.close
        start_exposed_abutment_editor(group, reopen_editor: true)
      end
      editor.add_action_callback('generate_framing') do |_dialog, payload|
        next unless group.valid?
        values = JSON.parse(payload)
        generate_framing_with_values(group, values['construction'], values['frame_spacing_mm'])
        editor.close
        edit(group) if group.valid?
      rescue StandardError => error
        UI.messagebox("SBG compound roof framing: #{error.message}")
      end
      editor.show
    rescue StandardError => error
      UI.messagebox("SBG compound roof: #{error.message}")
    end

    def attach_covered_ceiling_editor(group, parameters, data)
      lining = parameters[RoofCeilingLining::KEY]
      controls = '<div class="actions"><button onclick="sketchup.set_covered_ceiling()">Set ceiling from face</button>'
      if lining
        controls += '<p>Ceiling lining <button onclick="sketchup.choose_covered_lining()">Choose lining</button> ' +                    '<button onclick="sketchup.clear_covered_ceiling()">Clear ceiling</button></p>'
      end
      html = roof_editor_html(data)
      html = html.sub(/<button onclick="sketchup\.set_insert_ceiling\(\)">.*?<\/button>/, '')
        .sub(/<button class="secondary" onclick="sketchup\.clear_insert_ceiling\(\)">.*?<\/button>/, '')
        .sub(/ For a front-eave Insert Gable, draw one level face to the required porch-ceiling outline, then use Set porch ceiling from a face\./, '')
      panel_anchor = "panel.append(document.getElementById('overhang_note'));"
      raise 'Could not find the Eaves and lining panel.' unless html.include?(panel_anchor)
      @roof_editor.set_html(html.sub(panel_anchor, panel_anchor + "panel.insertAdjacentHTML('beforeend',#{(controls + '</div>').to_json});"))
      editor = @roof_editor
      attach_covered_ceiling_callbacks(editor, group, parameters)

    end

    def attach_covered_ceiling_callbacks(editor, group, parameters)
      lining = parameters[RoofCeilingLining::KEY]
      raw = group.get_attribute(D, RoofCeilingLining.parameter_key(group))
      editor.add_action_callback('set_covered_ceiling') do
        choice = UI.inputbox(['Ceiling shape'], [lining&.fetch('shape', 'Raked') || 'Raked'], ['Flat|Raked'], 'SBG covered-area ceiling')
        next unless choice
        editor.close
        Sketchup.active_model.select_tool(CoveredCeilingDraw.new(group, raw, choice.first))
      end
      editor.add_action_callback('choose_covered_lining') do
        next unless lining
        ProjectLibrary.choose(target: nil, category: 'Sheet Linings') do |record|
          RoofCeilingLining.update(group, raw, lining.merge('material_id'=>record.fetch('id'), 'material'=>record.fetch('name')))
          RoofCeilingLining.reopen(group)
        rescue StandardError => error
          UI.messagebox(error.message)
        end
      end
      editor.add_action_callback('clear_covered_ceiling') do
        next unless lining
        RoofCeilingLining.update(group, raw, nil)
        RoofCeilingLining.reopen(group)
      rescue StandardError => error
        UI.messagebox(error.message)
      end
    end

    def edit_shaped_skillion(group)
      raise 'Select a valid SBG shaped skillion roof' unless group&.valid?
      parameters = JSON.parse(group.get_attribute(D, 'gable_parameters_json'))
      roof_finishes = RoofDetails.choices('Colorbond corrugated')
      raise 'The SBG Colorbond roof catalogue is unavailable' if roof_finishes.empty?
      selected = roof_finishes.find { |record| record['id'] == parameters['roof_material_id'] } || roof_finishes.first
      displayed = parameters.merge(
        'pitch_degrees' => parameters.fetch('pitch'),
        'eave_overhang_mm' => Array(parameters['edge_eaves_mm']).map(&:to_f).max || 0.0,
        'frame_spacing_mm' => parameters.fetch('spacing'),
        'include_eaves_lining' => parameters.fetch('include_eaves', true),
        'eave_lining_style' => parameters.fetch('eave_lining_style', 'Raked / splayed'),
        'gutter_lip_clearance_mm' => parameters.fetch('gutter_lip_clearance_mm', 10.0),
        'include_cappings' => parameters.fetch('include_cappings', true),
        'show_battens' => parameters.fetch('show_battens', true)
      )
      data = editor_data(displayed, roof_finishes, selected['id'], true, 'edit_skillion')
      data[:edge_tools] = true
      data[:framing_action] = true
      data[:status_text] = 'Shaped skillion roof — Apply Roof Changes rebuilds the envelope and framing'
      @roof_editor&.close
      @roof_editor = UI::HtmlDialog.new(
        dialog_title: 'Solid Building Group — Roof', preferences_key: 'sbg_compound_roof_editor',
        scrollable: true, resizable: true, width: 650, height: 780,
        style: UI::HtmlDialog::STYLE_DIALOG
      )
      editor = @roof_editor
      attach_covered_ceiling_editor(group, parameters, data)
      RoofLibrary.attach(editor,parameters,cover_control:true)
      editor.add_action_callback('close') { editor.close }
      {'edit_eave'=>:eave, 'edit_abutment'=>:abutment, 'edit_exposed_abutment'=>:exposed_abutment}.each do |callback, action|
        editor.add_action_callback(callback) do
          editor.close
          SkillionRoofActions.start(group, action)
        end
      end
      {'edit_gable'=>:full_gable, 'add_insert_gable'=>:add_insert_gable,
       'edit_insert_gable'=>:edit_insert_gable}.each do |callback, action|
        editor.add_action_callback(callback) do
          editor.close
          SkillionRoofActions.start_form_conversion(group, action)
        end
      end
      editor.add_action_callback('generate_framing') do |_dialog, payload|
        values = JSON.parse(payload)
        SkillionOutline.regenerate_framing(group, values.fetch('construction'), values.fetch('frame_spacing_mm'))
        editor.close
        edit_shaped_skillion(group) if group.valid?
      rescue StandardError => error
        UI.messagebox("SBG shaped skillion framing: #{error.message}")
      end
      editor.add_action_callback('apply_roof') do |_dialog, payload|
        values = JSON.parse(payload)
        editor.close
        next unless group.valid?
        replacement = apply_shaped_skillion_values(group, values)
        edit_shaped_skillion(replacement) if replacement&.valid?
      rescue StandardError => error
        UI.messagebox("SBG shaped skillion roof: #{error.message}")
      end
      editor.show
    rescue StandardError => error
      UI.messagebox("SBG shaped skillion roof: #{error.message}")
    end

    def apply_shaped_skillion_values(group, values)
      parameters = JSON.parse(group.get_attribute(D, 'gable_parameters_json'))
      pitch = Float(values.fetch('pitch_degrees'))
      raise 'Pitch must be between 5 and 30 degrees' unless pitch.between?(5, 30)
      spacing = Float(values.fetch('frame_spacing_mm'))
      raise 'Frame spacing must be between 300 and 1200mm' unless spacing.between?(300, 1200)
      eave = Float(values.fetch('eave_overhang_mm'))
      raise 'Eave width must be between 0 and 2000mm' unless eave.between?(0, 2000)
      gutter_clearance = Float(values.fetch('gutter_lip_clearance_mm'))
      raise 'Gutter lip clearance must be between 0 and 100mm' unless gutter_clearance.between?(0, 100)

      traced_outline = parameters['traced_wall_outline_mm'] || parameters.fetch('roof_outline_mm')
      layout = SkillionRoofActions.layout(parameters)
      displayed_eave = Array(parameters['edge_eaves_mm']).map(&:to_f).max || 0.0
      offsets = (eave - displayed_eave).abs < 0.000001 ? layout[:offsets] : Array.new(layout[:outline].length, eave)
      edge_update = SkillionRoofActions.rebuild(parameters, offsets: offsets, abutments: layout[:abutments], exposed: layout[:exposed])
      slope_axis = Integer(parameters.fetch('slope_axis'))
      slope_sign = Float(parameters.fetch('slope_sign'))
      reference_coordinate = traced_outline.map { |point| Float(point[slope_axis]) }
        .public_send(slope_sign.positive? ? :min : :max)
      rafter_depth = Float(parameters.fetch('rafter_depth'))
      skin = Float(parameters.fetch('skin', 5.0))
      blanket = Float(parameters.fetch('blanket_installed_mm', 10.0))
      batten = Float(parameters.fetch('batten_depth', 35.0))
      bearing = Float(parameters.fetch('bearing_level'))
      reference_z = bearing + 30.0 + (skin + blanket + batten + rafter_depth) / Math.cos(pitch.degrees)

      update = edge_update.merge(
        'traced_wall_outline_mm' => traced_outline,
        'pitch' => pitch,
        'roof_reference_coordinate_mm' => pitch == parameters.fetch('pitch').to_f ? parameters.fetch('roof_reference_coordinate_mm') : reference_coordinate,
        'roof_reference_z_mm' => pitch == parameters.fetch('pitch').to_f ? parameters.fetch('roof_reference_z_mm') : reference_z,
        'construction' => values.fetch('construction'),
        'spacing' => spacing,
        'roof_material_id' => values.fetch('roof_material_id'),
        'fascia_material_id' => values.fetch('fascia_material_id'),
        'gutter_material_id' => values.fetch('gutter_material_id'),
        'barge_material_id' => values['capping_material_id'].to_s.empty? ? values.fetch('roof_material_id') : values['capping_material_id'],
        'eave_lining_style' => values.fetch('eave_lining_style'),
        'gutter_lip_clearance_mm' => gutter_clearance,
        'include_gutters' => !!values['include_gutters'],
        'include_cappings' => !!values['include_cappings'],
        'include_eaves' => !!values['include_eaves_lining'],
        'show_blanket' => !!values['show_blanket'],
        'show_battens' => !!values['show_battens']
      )
      update=RoofLibrary.apply(update,values)
      replace_shaped_skillion(group,update,'SBG edit shaped skillion roof')
    end

    def replace_shaped_skillion(group, parameters, operation_name, &after_replace)
      replace_skillion_contents(group, parameters, operation_name, compound: false, &after_replace)
    end

    def convert_shaped_skillion(group, parameters, operation_name)
      replace_skillion_contents(group, parameters, operation_name, compound: true)
    end

    def replace_skillion_contents(group, parameters, operation_name, compound:)
      raise 'Select a valid shaped skillion roof.' unless group&.valid? && group.get_attribute(D,'kind')=='skillion_roof'
      raise 'Unlock the roof before editing it.' if group.locked?
      raise 'Exit group editing before editing the roof.' if Sketchup.active_model.active_path
      raw=group.get_attribute(D,'gable_parameters_json')
      SolidBuildingGroupBuild.with_operation(operation_name) do |model|
        raise 'The roof changed; reopen its editor.' unless group.valid? && group.get_attribute(D,'gable_parameters_json')==raw
        candidate=compound ? build_stable(model,parameters) : SkillionOutline.build(model,parameters)
        previous=group.entities.to_a
        instance=group.entities.add_instance(candidate.definition,Geom::Transformation.new)
        copied=instance.explode
        raise 'The edited roof could not be transferred.' unless copied && !copied.empty?
        group.entities.erase_entities(previous) unless previous.empty?
        candidate.attribute_dictionaries&.each { |dictionary| dictionary.each_pair { |key,value| group.set_attribute(dictionary.name,key,value) } }
        if compound
          group.delete_attribute(D,'gable_parameters_json')
          group.delete_attribute(D,'gable_assembly_version')
        end
        group.layer = SkillionOutline.container_layer(model, group.layer.name)
        model.entities.erase_entities(candidate)
        yield model if block_given?
        model.selection.clear
        model.selection.add(group)
      end
      group
    end

    def orthogonal_outline_mm(points)
      points.map { |point| [point.x.to_mm.round(6), point.y.to_mm.round(6)] }
    end

    def new_roof_editor(parameters)
      saved=ConstructionDefaults.specification('roof') if defined?(ConstructionDefaults)
      parameters=RoofLibrary.apply(parameters,saved['choices']) if saved
      roof_finishes = RoofDetails.choices('Colorbond corrugated')
      selected = roof_finishes.find { |record| record['id'] == parameters['roof_material_id'] } || roof_finishes.first
      data = editor_data(parameters, roof_finishes, selected.fetch('id'), false, 'new')
      @roof_editor&.close
      @roof_editor = UI::HtmlDialog.new(
        dialog_title: 'Solid Building Group — New Roof', preferences_key: 'sbg_compound_roof_editor',
        scrollable: true, resizable: true, width: 650, height: 820,
        style: UI::HtmlDialog::STYLE_DIALOG
      )
      @roof_editor.set_html(roof_editor_html(data))
      editor = @roof_editor
      RoofLibrary.attach(editor,parameters)
      editor.add_action_callback('close') { editor.close }
      editor.add_action_callback('apply_roof') do |_dialog, payload|
        roof = create_from_editor_values(parameters, JSON.parse(payload))
        editor.close
        edit(roof) if roof&.valid?
      rescue StandardError => error
        UI.messagebox("SBG compound roof: #{error.message}")
      end
      editor.show
    rescue StandardError => error
      UI.messagebox("SBG compound roof: #{error.message}")
    end

    def editor_data(parameters, roof_finishes, selected_finish_id, framing_current, mode)
      if LibraryAdapter.us_residential?
        roof_finishes += LibraryAdapter.materials_for('roof.covering').select { |record| record['gable_shingle_covering']==true }
      end
      roof_finishes=RoofLibrary.retain_selected(roof_finishes,[parameters['roof_material_id']])
      selected_finish_id=parameters['roof_material_id'] || selected_finish_id
      metals = RoofDetails.choices('Fascia')
      metals=RoofLibrary.retain_selected(metals,parameters.values_at('fascia_material_id','gutter_material_id','capping_material_id'))
      raise 'The SBG fascia and gutter colour catalogue is unavailable' if metals.empty?
      default_metal = metals.find { |record| record['name'].include?('Monument') } || metals.first
      valid_metal = lambda do |key|
        candidate = parameters[key]
        metals.any? { |record| record['id'] == candidate } ? candidate : default_metal['id']
      end
      {
        parameters: parameters, mode: mode,
        finishes: roof_finishes.map { |record| { id: record['id'], name: record['name'] } },
        metals: metals.map do |record|
          label = record['name'].sub(/\AStramit\s+/i, '').sub(/\s+Fascia\z/i, '')
          { id: record['id'], name: label }
        end,
        selected_finish_id: selected_finish_id,
        selected_fascia_id: valid_metal.call('fascia_material_id'),
        selected_gutter_id: valid_metal.call('gutter_material_id'),
        selected_capping_id: parameters['capping_material_id'].to_s,
        framing_current: framing_current
      }
    end

    def roof_editor_html(data)
      payload = data.to_json.gsub('<', '\u003c')
      framing_note = data[:mode] == 'edit_skillion' ? 'Generate or Update Framing changes framing only. Apply Roof Changes rebuilds the roof assembly and framing.' : 'Framing runs only when this button is pressed. Roof changes mark existing framing as needing regeneration.'
      html=<<~HTML
        <!doctype html><html><head><meta charset="utf-8"><style>
        :root{--blue:#0788d1;--ink:#263238;--muted:#65747c;--line:#d8e0e4;--soft:#f3f7f9;--warn:#9a6200}
        *{box-sizing:border-box}body{font:14px Arial;margin:0;color:var(--ink);background:#fff}header{background:var(--blue);color:#fff;padding:18px 22px}h2{margin:0;font-size:21px}.body{padding:18px 22px 24px}section{border:1px solid var(--line);border-radius:8px;margin:0 0 14px;padding:14px 16px}h3{font-size:15px;margin:0 0 12px;color:#176893}.grid{display:grid;grid-template-columns:1fr 1fr;gap:10px 14px}label{display:block;font-size:12px;color:var(--muted)}input,select{display:block;width:100%;padding:8px;margin-top:4px;border:1px solid #aebbc2;border-radius:4px;background:#fff}.checks{display:grid;grid-template-columns:1fr 1fr;gap:8px}.check{display:flex;align-items:center;gap:8px;color:var(--ink)}.check input{width:auto;margin:0}.actions{display:flex;gap:8px;flex-wrap:wrap}.actions button,footer button{border:0;border-radius:4px;padding:10px 15px;cursor:pointer;background:var(--blue);color:#fff}.actions button.secondary,footer button.secondary{background:#e7eef2;color:#24424f}.note{font-size:12px;color:var(--muted);line-height:1.4;margin:8px 0 0}.status{display:inline-block;margin-top:8px;padding:5px 9px;border-radius:12px;background:#eaf6fd;color:#075d8c;font-size:12px}.status.warn{background:#fff4d9;color:var(--warn)}footer{position:sticky;bottom:0;background:#fff;border-top:1px solid var(--line);padding:14px 22px;display:flex;justify-content:flex-end;gap:8px}
        </style></head><body><header><h2>SBG Roof</h2><div id="status" class="status"></div></header><div class="body">
        <section class="actions"><button onclick="sketchup.roof_library(JSON.stringify(values()))">Construction library and presets</button><p class="note">Choose materials or save a construction recipe. Gable and eave geometry stays in this roof editor.</p></section>
        <section><h3>Roof and Colorbond</h3><div class="grid"><label>Pitch (degrees)<input id="pitch" type="number" min="5" max="60" step="0.5"></label><label>Roof covering<select id="finish"></select></label><label id="overhang_label">Eave — finished wall face to fascia line (mm)<input id="overhang" type="number" min="0" max="2000" step="10"></label><label>Eaves lining<select id="eave_style"><option>Level / square</option><option>Raked / splayed</option></select></label></div><p id="overhang_note" class="note">The gutter is generated beyond the fascia and is excluded from the entered eave width.</p></section>
        <section id="edge_tools"><h3>Gables, Eaves and Wall Abutments</h3><div class="actions"><button onclick="sketchup.edit_gable()">Select full gable or hip/eave edge</button><button onclick="sketchup.add_insert_gable()">Add Insert Gable</button><button onclick="sketchup.edit_insert_gable()">Edit or remove Insert Gable</button><button onclick="sketchup.set_insert_ceiling()">Set porch ceiling from a face</button><button class="secondary" onclick="sketchup.clear_insert_ceiling()">Clear porch ceiling boundary</button><button onclick="sketchup.edit_eave()">Adjust an eave overhang</button><button onclick="sketchup.edit_abutment()">Set or clear wall abutment</button><button onclick="sketchup.edit_exposed_abutment()">Set or clear exposed abutment</button></div><p class="note">A full gable replaces a complete roof end. An Insert Gable starts from a measured line anywhere on one roof plane. Its cladding defaults 200mm behind the barge and can be edited per gable. For a front-eave Insert Gable, draw one level face to the required porch-ceiling outline, then use Set porch ceiling from a face. A wall abutment has concealed flashing with no gutter or fascia. An exposed abutment also has no gutter, but retains fascia on its visible end.</p></section>
        <section><h3>Finishes and Drainage</h3><div class="grid"><label>Fascia profile<input value="SBG 20 × 180 mm (fixed profile)" readonly></label><label>Gutter profile<input value="Quad 115 Slotted Hi-Front (fixed profile)" readonly></label><label>Fascia material<select id="fascia"></select></label><label>Gutter material<select id="gutter"></select></label><label>Gutter lip clearance (mm)<input id="gutter_clearance" type="number" min="0" max="100" step="1"></label><label>Ridge, hip, valley and abutment-flashing colour<select id="capping"></select></label></div><div class="checks" style="margin-top:12px"><label class="check"><input id="gutters" type="checkbox">Include gutters</label><label class="check"><input id="cappings" type="checkbox">Include ridge, hip and gable cappings</label><label class="check"><input id="eaves_lining" type="checkbox">Include eaves lining</label><label class="check"><input id="blanket" type="checkbox">Include roof blanket / sarking</label><label class="check"><input id="battens" type="checkbox">Include roof battens</label></div></section>
        <section><h3>Framing</h3><div class="grid"><label>Framing type<select id="construction"><option>Trussed</option><option>Conventional — cut on site</option></select></label><label>Frame spacing (mm)<input id="spacing" type="number" min="300" max="1200" step="50"></label></div><div id="framing_action" class="actions"><button style="margin-top:12px" onclick="generateFraming()">Generate or Update Framing</button></div><p class="note">#{framing_note}</p><p id="fit_summary" class="note"></p></section>
        </div><footer><button class="secondary" onclick="sketchup.close()">Close</button><button onclick="applyRoof()">Apply Roof Changes</button></footer>
        <script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script>
        <script>
        let roofUnits=null;const data=#{payload};const p=data.parameters;
        document.getElementById('pitch').value=p.pitch_degrees||25;document.getElementById('overhang').value=p.eave_overhang_mm==null?450:p.eave_overhang_mm;document.getElementById('eave_style').value=p.eave_lining_style||'Level / square';document.getElementById('gutter_clearance').value=p.gutter_lip_clearance_mm==null?10:p.gutter_lip_clearance_mm;document.getElementById('construction').value=p.construction||'Trussed';document.getElementById('spacing').value=p.frame_spacing_mm||600;
        const finish=document.getElementById('finish');data.finishes.forEach(r=>{const o=document.createElement('option');o.value=r.id;o.textContent=r.name;finish.appendChild(o)});finish.value=data.selected_finish_id;
        function fillMetal(id,selected,matchRoof){const el=document.getElementById(id);if(matchRoof){const o=document.createElement('option');o.value='';o.textContent='Match roof colour';el.appendChild(o)}data.metals.forEach(r=>{const o=document.createElement('option');o.value=r.id;o.textContent=r.name;el.appendChild(o)});el.value=selected||''}fillMetal('fascia',data.selected_fascia_id,false);fillMetal('gutter',data.selected_gutter_id,false);fillMetal('capping',data.selected_capping_id,true);
        [['gutters','include_gutters'],['cappings','include_cappings'],['eaves_lining','include_eaves_lining'],['blanket','show_blanket'],['battens','show_battens']].forEach(([id,key])=>document.getElementById(id).checked=p[key]!==false);
        const fitSummary=document.getElementById('fit_summary');fitSummary.textContent=data.fit_summary||'';fitSummary.hidden=!data.fit_summary;
        const isNew=data.mode==='new';document.getElementById('edge_tools').style.display=(isNew||data.edge_tools===false)?'none':'';document.getElementById('framing_action').style.display=(isNew||data.framing_action===false)?'none':'';document.querySelector('footer button:last-child').textContent=isNew?'Create Roof':'Apply Roof Changes';
        const status=document.getElementById('status');status.textContent=data.status_text||(isNew?'Roof ready to create':(data.framing_current?'Framing current':'Framing needs generation'));status.classList.toggle('warn',!isNew&&!data.framing_current&&data.mode!=='edit_skillion');
        function values(){return{pitch_degrees:document.getElementById('pitch').value,eave_overhang_mm:document.getElementById('overhang').value,eave_lining_style:document.getElementById('eave_style').value,roof_material_id:finish.value,fascia_material_id:document.getElementById('fascia').value,gutter_material_id:document.getElementById('gutter').value,gutter_lip_clearance_mm:document.getElementById('gutter_clearance').value,capping_material_id:document.getElementById('capping').value,construction:document.getElementById('construction').value,frame_spacing_mm:document.getElementById('spacing').value,include_gutters:document.getElementById('gutters').checked,include_cappings:document.getElementById('cappings').checked,include_eaves_lining:document.getElementById('eaves_lining').checked,show_blanket:document.getElementById('blanket').checked,show_battens:document.getElementById('battens').checked}}
        const geometricValues=values;let libraryChoices={};values=function(){return {...libraryChoices,...geometricValues()}};
        function receiveRoofConstruction(chosen){libraryChoices=chosen;Object.assign(p,chosen);[['roof_material_id','finish'],['fascia_material_id','fascia'],['gutter_material_id','gutter']].forEach(([key,id])=>{if(!Object.prototype.hasOwnProperty.call(chosen,key))return;const el=document.getElementById(id);if(!Array.from(el.options).some(o=>o.value===chosen[key])){const option=document.createElement('option');option.value=chosen[key];option.textContent='Selected library material';el.appendChild(option)}el.value=chosen[key]});if(Object.prototype.hasOwnProperty.call(chosen,'show_blanket'))document.getElementById('blanket').checked=chosen.show_blanket}
        function applyRoof(){if(roofUnits&&!roofUnits.sync())return;sketchup.apply_roof(JSON.stringify(values()))}function generateFraming(){if(roofUnits&&!roofUnits.sync())return;sketchup.generate_framing(JSON.stringify(values()))}if(#{MeasurementUnits.imperial?.to_json})roofUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',['#overhang','#gutter_clearance','#spacing']);
        </script></body></html>
      HTML
      # Keep the existing callback controls, but present their settings in the same grouped layout as walls/floors.
      html=html.sub(/<section class="actions"><button onclick="sketchup.roof_library.*?<\/section>/m,'')
      html=html.sub('<h3>Roof and Colorbond</h3>','<h3>Construction</h3>')
      library_parameters=data[:parameters].merge('roof_material_id'=>data[:parameters]['roof_material_id'] || data[:selected_finish_id])
      html=html.sub('<section id="edge_tools">',RoofLibrary.inline_editor(library_parameters)+'<section id="edge_tools">')
      html=html.sub(/<section><h3>Finishes and Drainage<\/h3>(.*?)<\/section>/m,'<details><summary>Fascia, gutters and flashings</summary>\1</details>')
      html=html.sub(/<section><h3>Framing<\/h3>(.*?)<\/section>/m,'<details><summary>Framing controls</summary>\1</details>')
      layout=<<~JS
        <style>body{font-family:'Segoe UI',Arial}details{border-top:1px solid #dbe2e7;margin:14px 0;padding:12px 0}summary{font-size:15px;font-weight:600;color:#176b93;cursor:pointer;margin-bottom:10px}#roofConstructionRoot .row input[type=checkbox]{display:inline-block}#roofConstructionRoot .row button{padding:5px 9px}</style>
        <script>(()=>{const construction=document.getElementById('pitch').parentElement.parentElement;['construction','spacing'].forEach(id=>construction.append(document.getElementById(id).parentElement));const panel=document.createElement('details'),heading=document.createElement('summary'),body=document.createElement('div');heading.textContent='Eaves and lining';body.className='grid';panel.append(heading,body);['overhang','eave_style','eaves_lining'].forEach(id=>body.append(document.getElementById(id).parentElement));panel.append(document.getElementById('overhang_note'));document.getElementById('roofConstructionRoot').after(panel);document.getElementById('finish').parentElement.style.display='none';document.getElementById('blanket').parentElement.style.display='none';document.getElementById('blanket').parentElement.lastChild.textContent='Roof blanket insulation';})();</script>
      JS
      html.sub('</body>',layout+'</body>')
    end

    def editor_geometry_values(parameters, overhang, include_gutters)
      wall_points = parameters.fetch('wall_footprint_mm').map do |xyz|
        Geom::Point3d.new(Float(xyz[0]).mm, Float(xyz[1]).mm, Float(xyz[2]).mm)
      end
      wall_context = detect_wall_context(Sketchup.active_model, wall_points, picked_height_mm:(parameters['bearing_from_picked_height'] ? wall_points.first.z.to_mm : nil))
      split_geometry = {}
      unless wall_context.fetch('partial_abutment_spans_mm', {}).empty?
        sources = Array(parameters['perimeter_source_edges'])
        saved_abutments = Array(parameters['abutment_edges']).map { |i| sources.empty? ? i : sources[i] }.compact.uniq.sort
        saved_owners = Array(parameters['abutment_edges']).each_with_object({}) do |index, result|
          source = sources.empty? ? index : sources[index]
          result[source.to_s] = Array(result[source.to_s]) | Array(parameters.fetch('abutment_wall_pids', {})[index.to_s])
        end
        automatic = wall_context['partial_abutment_spans_mm'].keys.all? do |key|
          ids = Array(saved_owners[key])
          !ids.empty? && ids.sort == Array(wall_context['abutment_wall_pids'][key]).sort
        end
        protected_keys = RoofEaveLengths::REFERENCE_KEYS + %w[eave_saved_edge_lengths_mm eave_saved_height_controls stepped_abutment_layout square_exposed_balcony_end abutment_ridge_extension_mm]
        custom = protected_keys.any? { |key| parameters[key] } || %w[gable_edges exposed_abutment_edges insert_gables].any? { |key| !Array(parameters[key]).empty? }
        unless automatic && !custom && saved_abutments == wall_context['abutment_edges']
          raise 'This partially abutted footprint has saved custom edge edits. No roof was changed; review its wall-end transition before rebuilding.'
        end
        wall_points, wall_context = split_partial_wall_abutments(wall_points, wall_context)
        split_geometry['wall_footprint_mm'] = wall_points.map { |point| point.to_a.map(&:to_mm) }
      end
      stored_offsets = Array(parameters['finished_wall_offsets_mm'])
      stored_sources = Array(parameters['perimeter_source_edges'])
      stored_context = stored_offsets.length == wall_points.length && !stored_sources.empty? &&
        !parameters['stepped_abutment_layout']
      source_abutments = if stored_context
        Array(parameters['abutment_edges']).map { |index| stored_sources[index.to_i] || index }.map(&:to_i).uniq
      else
        Array(wall_context['abutment_edges']).map(&:to_i)
      end
      finished_offsets = (stored_context ? stored_offsets : Array(wall_context['finished_wall_offsets_mm'])).map { |value| Float(value) }
      finished_offsets = Array.new(wall_points.length, 0.0) unless finished_offsets.length == wall_points.length
      fascia_thickness = Float(parameters.fetch('fascia_thickness_mm', 20.0))
      # The entered eave is the plan distance from the external finished-wall
      # face to the fascia line. Gutters are a separate assembly outside that
      # line and must never reduce the architectural eave dimension.
      roof_edge_offsets = finished_offsets.map { |finish| finish + overhang }
      finished_wall_points, = offset_external_eaves(wall_points, [], finished_offsets)
      points, edge_sources = offset_external_eaves(wall_points, source_abutments, roof_edge_offsets)
      abutment_edges = edge_sources.each_index.select do |index|
        source = edge_sources[index]
        source && source_abutments.include?(source)
      end
      source_wall_pids = if stored_context
        Array(parameters['abutment_edges']).each_with_object({}) do |index, result|
          source = stored_sources[index.to_i] || index
          result[source.to_s] = Array(result[source.to_s]) | Array(parameters.fetch('abutment_wall_pids', {})[index.to_s])
        end
      else
        wall_context.fetch('abutment_wall_pids', {})
      end
      abutment_wall_pids = abutment_edges.to_h do |index|
        [index.to_s, Array(source_wall_pids[edge_sources[index].to_s])]
      end
      geometry = split_geometry.merge({
        'eave_overhang_mm' => overhang,
        'eave_measurement_basis' => 'external finished wall face to fascia line; gutter excluded',
        'fascia_thickness_mm' => fascia_thickness,
        'perimeter_source_edges' => edge_sources,
        'finished_wall_offsets_mm' => finished_offsets,
        'finished_wall_footprint_mm' => finished_wall_points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] },
        'perimeter_mm' => points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] },
        'abutment_edges' => abutment_edges,
        'abutment_wall_pids' => abutment_wall_pids,
        'support_wall_pids' => stored_context ? parameters['support_wall_pids'] : wall_context['support_wall_pids'],
        'bearing_source' => stored_context ? parameters['bearing_source'] : wall_context['bearing_source']
      })
      classified = finished_generated_return_roles(parameters.merge(geometry))
      geometry = geometry.merge(classified.select { |key, _| %w[abutment_edges abutment_wall_pids generated_return_wall_roles].include?(key) })
      geometry[RoofEaveLengths::MANUAL_BOUNDARIES]=RoofEaveLengths.remapped_manual_boundaries(parameters,parameters.merge(geometry)) if parameters.key?(RoofEaveLengths::MANUAL_BOUNDARIES)
      layout = detect_stepped_abutment_layout(wall_points, geometry)
      return parameters['stepped_abutment_layout'] ? geometry.merge('stepped_abutment_layout' => nil) : geometry unless layout
      # The editor must rebuild from the trace before reapplying the saved cuts.
      stepped_editor_geometry(geometry, layout)
    end

    def detect_stepped_abutment_layout(wall_points, geometry)
      blocked = geometry.fetch('abutment_edges')
      return if blocked.length < 5
      model = Sketchup.active_model
      supports = Array(geometry['support_wall_pids']).filter_map { |id| model.find_entity_by_persistent_id(id) }
      owners = supports.map { |group| BuildingContext.inherited(model, group) }.uniq
      return unless owners.one? && owners.first['level_id']
      owner = owners.first
      job = JobInfo.data(model)
      return if owner['unit_id'].nil? && job.dig('project', 'dwelling_mode') == 'multi'
      levels = TraceSetup.confirmed_levels(job)
      level_index = levels.index { |level| level['id'].to_s == owner['level_id'].to_s }
      upper = levels[level_index + 1] if level_index
      return unless upper
      outline = geometry.fetch('perimeter_mm').map { |x, y, _| [x, y] }
      target = FloorOutline.triangles(FloorOutline.validate(outline))
      cuts = model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.get_attribute(D, 'kind') == 'floor'
        spec = JSON.parse(group.get_attribute(D, 'timber_floor_spec', '{}'))
        next unless spec['type'] == 'Balcony bearer and joist'
        balcony_owner = BuildingContext.inherited(model, group)
        next unless balcony_owner['level_id'].to_s == upper['id'].to_s && balcony_owner['unit_id'] == owner['unit_id']
        points = Array(spec['outline_mm']).map do |x, y|
          point = Geom::Point3d.new(x.mm, y.mm, 0).transform(group.transformation)
          [point.x.to_mm.round(4), point.y.to_mm.round(4)]
        end
        next unless points.length == 4
        box = FloorOutline.bounds(points)
        next unless points.sort == FloorOutline.rect(box).sort
        next if group.bounds.max.z <= wall_points.first.z
        box if FloorOutline.clip(target, [FloorOutline.validate(points)]).any?
      end
      return if cuts.empty?

      geometry.fetch('abutment_wall_pids').values.flatten.uniq.each do |wall_id|
        run = blocked.select { |i| geometry['abutment_wall_pids'][i.to_s].include?(wall_id) }
        start_index = run.find { |i| !run.include?((i - 1) % outline.length) }
        next unless run.length >= 5 && start_index &&
          run.length.times.all? { |offset| run.include?((start_index + offset) % outline.length) }
        # A connected wall run may straddle the polygon's last/first edge.
        rotation = start_index + run.length > outline.length ? start_index : 0
        reference_outline = outline.rotate(rotation)
        first = start_index - rotation
        last = first + run.length - 1
        start = reference_outline[first]
        finish = reference_outline[(last + 1) % outline.length]
        along = (finish[0] - start[0]).abs > (finish[1] - start[1]).abs ? 0 : 1
        axis = 1 - along
        direction = finish[along] <=> start[along]
        setbacks = (first..last).filter_map do |i|
          a, b = reference_outline[i], reference_outline[(i + 1) % outline.length]
          a[axis] if (a[axis] - b[axis]).abs <= TOLERANCE_MM &&
            (b[along] - a[along]) * direction > TOLERANCE_MM
        end
        next if setbacks.empty? || setbacks.max - setbacks.min <= TOLERANCE_MM

        depth = stepped_abutment_reference_depth(reference_outline, along, direction, setbacks)
        straight_start = start.dup
        straight_finish = finish.dup
        straight_start[axis] = straight_finish[axis] = depth
        ref = reference_outline.take(first + 1) + [straight_start, straight_finish] + reference_outline.drop(last + 1)
        next unless ref.length <= MAX_PERIMETER_EDGES
        inactive = blocked.reject { |i| run.include?(i) }.map { |i| (i - rotation) % outline.length }
        inactive.map! { |i| i > last ? i - run.length + 3 : i }
        layout = {'outline' => ref, 'inactive' => (inactive + [first, first+1, first+2]).sort, 'cuts' => cuts, 'wall_run' => [along, direction, first]}
        previous = (start_index - 1) % outline.length
        prior_wall_ids = Array(geometry.dig('abutment_wall_pids', previous.to_s))
        if straight_start == start && blocked.include?(previous) && !prior_wall_ids.empty?
          layout['closed_return_wall_pids'] = prior_wall_ids
        end
        return layout
      end
      nil
    end

    def stepped_abutment_reference_depth(outline, along, direction, setbacks)
      # The outward normal points away from the roof section and its eaves.
      winding = FloorOutline.area(outline).negative? ? -1 : 1
      outward = (along.zero? ? -direction : direction) * winding
      outward.positive? ? setbacks.max : setbacks.min
    end

    def stepped_editor_geometry(geometry, layout)
      original = geometry.fetch('perimeter_mm').map { |x, y, _| [x, y] }
      clipped = SteppedAbutmentSurface.boundary(original, layout.fetch('cuts'))
      # The polygon union removes collinear vertices even when the edge role changes.
      clipped = clipped.each_index.flat_map do |i|
        first = clipped[i]
        last = clipped[(i + 1) % clipped.length]
        splits = original.select do |point|
          FloorOutline.on_segment?(first, last, point) &&
            [first, last].all? { |end_point| Math.hypot(point[0] - end_point[0], point[1] - end_point[1]) > TOLERANCE_MM }
        end
        [first] + splits.sort_by { |x, y| Math.hypot(x - first[0], y - first[1]) }
      end
      source_index = ->(outline, a, b) do
        outline.each_index.find do |i|
          u, v = outline[i], outline[(i + 1) % outline.length]
          FloorOutline.on_segment?(u, v, a) && FloorOutline.on_segment?(u, v, b)
        end
      end
      sources = clipped.each_index.map { |i| source_index.call(original, clipped[i], clipped[(i + 1) % clipped.length]) }
      abutments = sources.each_index.select { |i| !sources[i] || geometry['abutment_edges'].include?(sources[i]) }
      reference = layout.fetch('outline')
      edge_map = reference.each_index.map do |i|
        next [] if layout.fetch('inactive').include?(i)
        sources.each_index.select do |j|
          !abutments.include?(j) && source_index.call(reference, clipped[j], clipped[(j + 1) % clipped.length]) == i
        end
      end
      along, direction, first = layout.fetch('wall_run')
      neighboring = [(first - 1) % reference.length, (first + 3) % reference.length]
      enclosed_ends = reference.each_index.select do |index|
        a = reference[index]
        b = reference[(index + 1) % reference.length]
        next false unless edge_map[index].empty? && (a[1 - along] - b[1 - along]).abs <= TOLERANCE_MM &&
          (b[along] - a[along]) * direction > TOLERANCE_MM

        neighboring.include?(index) || abutments.any? do |i|
          u = clipped[i]
          v = clipped[(i + 1) % clipped.length]
          next false unless [u, v].all? { |point| (point[1 - along] - a[1 - along]).abs <= TOLERANCE_MM }
          reference_min, reference_max = [a[along], b[along]].minmax
          trim_min, trim_max = [u[along], v[along]].minmax
          [reference_max, trim_max].min - [reference_min, trim_min].max > TOLERANCE_MM
        end
      end
      inactive = layout.fetch('inactive') | enclosed_ends
      layout = layout.merge('inactive' => inactive.sort)
      z = geometry.fetch('perimeter_mm').first[2]
      geometry.merge(
        'perimeter_mm' => clipped.map { |x, y| [x, y, z] },
        'perimeter_source_edges' => sources.map { |i| geometry['perimeter_source_edges'][i] if i },
        'abutment_edges' => abutments,
        'abutment_wall_pids' => abutments.to_h { |i| [i.to_s, geometry['abutment_wall_pids'].fetch(sources[i].to_s, [])] },
        'generated_return_wall_roles' => abutments.each_with_object({}) { |i, result|
          owner = geometry.fetch('generated_return_wall_roles', {})[sources[i].to_s]
          result[i.to_s] = owner if owner && sources[i] && geometry['perimeter_source_edges'][sources[i]].nil?
        },
        'stepped_abutment_layout' => layout.merge('edge_map' => edge_map)
      )
    end

    def apply_editor_values(group, values)
      parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      pitch = Float(values.fetch('pitch_degrees'))
      raise 'Pitch must be between 5 and 60 degrees' unless pitch.between?(5, 60)
      spacing = Float(values.fetch('frame_spacing_mm'))
      raise 'Frame spacing must be between 300 and 1200mm' unless spacing.between?(300, 1200)
      overhang = Float(values.fetch('eave_overhang_mm'))
      raise 'Overall eave must be between 0 and 2000mm' unless overhang.between?(0, 2000)
      gutter_clearance = Float(values.fetch('gutter_lip_clearance_mm'))
      raise 'Gutter lip clearance must be between 0 and 100mm' unless gutter_clearance.between?(0, 100)
      include_gutters = !!values['include_gutters']
      geometry_changed = parameters['eave_measurement_basis'] != 'external finished wall face to fascia line; gutter excluded' ||
        (overhang - Float(parameters.fetch('eave_overhang_mm', 450.0))).abs > TOLERANCE_MM ||
        include_gutters != parameters.fetch('include_gutters', true)
      # Finish, pitch and framing edits must not retrace the wall footprint.
      # Retain every manual eave, gable and abutment edge unless the user has
      # actually changed the global eave/drainage geometry.
      geometry = geometry_changed ? editor_geometry_values(parameters, overhang, include_gutters) : {
        'eave_overhang_mm' => overhang,
        'eave_measurement_basis' => 'external finished wall face to fascia line; gutter excluded'
      }
      update = envelope_update(parameters).merge(geometry).merge(
        'pitch_degrees' => pitch, 'construction' => values.fetch('construction'),
        'frame_spacing_mm' => spacing, 'cover_type' => 'Colorbond corrugated',
        'roof_material_id' => values.fetch('roof_material_id'),
        'fascia_material_id' => values.fetch('fascia_material_id'),
        'gutter_material_id' => values.fetch('gutter_material_id'),
        'capping_material_id' => values['capping_material_id'].to_s.empty? ? nil : values['capping_material_id'],
        'eave_lining_style' => values.fetch('eave_lining_style'),
        'include_eaves_lining' => !!values['include_eaves_lining'],
        'gutter_projection_mm' => Float(parameters.fetch('gutter_projection_mm', 50.0)),
        'gutter_lip_clearance_mm' => gutter_clearance,
        'include_gutters' => include_gutters, 'include_cappings' => !!values['include_cappings'],
        'show_blanket' => !!values['show_blanket'], 'show_battens' => !!values['show_battens']
      )
      update=framing_material_parameters(RoofLibrary.apply(update,values.reject { |key,_| key=='show_cover' }))
      if !update['roof_framing_material_id'].to_s.empty? && group.entities.grep(Sketchup::Group).any? { |child| child.get_attribute(D,'role')=='roof_framing' }
        update['show_framing']=true
        update['framing_status']='current'
      end
      replace_with_update(group, update, 'SBG edit compound roof')
    end

    def create_from_editor_values(parameters, values)
      pitch = Float(values.fetch('pitch_degrees'))
      raise 'Pitch must be between 5 and 60 degrees' unless pitch.between?(5, 60)
      spacing = Float(values.fetch('frame_spacing_mm'))
      raise 'Frame spacing must be between 300 and 1200mm' unless spacing.between?(300, 1200)
      overhang = Float(values.fetch('eave_overhang_mm'))
      raise 'External eave overhang must be between 0 and 2000mm' unless overhang.between?(0, 2000)
      gutter_clearance = Float(values.fetch('gutter_lip_clearance_mm'))
      raise 'Gutter lip clearance must be between 0 and 100mm' unless gutter_clearance.between?(0, 100)
      include_gutters = !!values['include_gutters']
      geometry = editor_geometry_values(parameters, overhang, include_gutters)
      update = parameters.merge(geometry).merge(
        'pitch_degrees' => pitch,
        'construction' => values.fetch('construction'), 'frame_spacing_mm' => spacing,
        'roof_material_id' => values.fetch('roof_material_id'),
        'fascia_material_id' => values.fetch('fascia_material_id'),
        'gutter_material_id' => values.fetch('gutter_material_id'),
        'capping_material_id' => values['capping_material_id'].to_s.empty? ? nil : values['capping_material_id'],
        'eave_lining_style' => values.fetch('eave_lining_style'),
        'include_eaves_lining' => !!values['include_eaves_lining'],
        'gutter_projection_mm' => Float(parameters.fetch('gutter_projection_mm', 50.0)),
        'gutter_lip_clearance_mm' => gutter_clearance,
        'include_gutters' => include_gutters, 'include_cappings' => !!values['include_cappings'],
        'show_blanket' => !!values['show_blanket'], 'show_battens' => !!values['show_battens'],
        'show_framing' => false, 'framing_status' => 'not_generated'
      )
      update=RoofLibrary.apply(update,values.reject { |key,_| key=='show_cover' })
      roof = nil
      SolidBuildingGroupBuild.with_operation('SBG compound roof envelope') do |model|
        roof = build_stable(model, update)
        model.selection.clear
        model.selection.add(roof)
      end
      roof
    end

    def start_gable_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before changing compound-roof gables' if model.active_path
      group ||= model.selection.grep(Sketchup::Group).find { |item| item.get_attribute(D, 'kind') == 'compound_roof' }
      unless group
        UI.messagebox('Select one SBG compound roof, then start the gable-edge tool.')
        return
      end
      model.select_tool(ToolPalette::Picker.new(
        'SBG Gable: click the exact outside edge, gable panel, or roof face touching that edge. Esc exits.'
      ) do |path, x, y, view|
        target = path.find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'compound_roof' }
        next unless target == group
        parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
        index = perimeter_edge_index_from_pick(path, x, y, view, parameters)
        unless index
          Sketchup.status_text = 'Click the exact outside edge, gable panel, or roof face touching that edge. Esc exits.'
          next
        end
        gables = Array(parameters['gable_edges']).map(&:to_i)
        if Array(parameters['abutment_edges']).map(&:to_i).include?(index)
          Sketchup.status_text = 'That is a wall-abutment edge. Clear the abutment before changing it to a gable.'
          next
        end
        offsets = parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
        extra_setbacks = parameters.fetch('gable_extra_setbacks_mm', {}).transform_keys(&:to_s)
        material_ids = parameters.fetch('gable_material_ids', {}).transform_keys(&:to_s)
        colours = parameters.fetch('gable_colour_hexes', {}).transform_keys(&:to_s)
        if gables.include?(index)
          choice = MeasurementUnits.inputbox(
            ['Selected edge', 'Additional setback behind finished wall (mm)'],
            ['Keep full gable', extra_setbacks.fetch(index.to_s, 0.0)],
            ['Keep full gable|Change back to hip/eave', ''],
            'SBG compound roof gable', lengths: [1])
          next unless choice
          if choice[0] == 'Change back to hip/eave'
            gables.delete(index)
            offsets.delete(index.to_s)
            extra_setbacks.delete(index.to_s)
            material_ids.delete(index.to_s)
            colours.delete(index.to_s)
            state = 'hip/eave'
          else
            extra = Float(choice[1])
            raise 'Additional gable setback must be a finite distance between 0 and 2000mm' unless extra.finite? && extra.between?(0, 2000)
            extra_setbacks[index.to_s] = extra
            offsets.delete(index.to_s)
            material_ids[index.to_s] = prompt_gable_material(material_ids[index.to_s] || parameters['gable_cladding_id'])
            state = extra.zero? ? 'full gable flush with finished wall' : "full gable #{MeasurementUnits.format_length_mm(extra)} behind finished wall"
          end
        else
          gables << index
          offsets.delete(index.to_s)
          extra_setbacks.delete(index.to_s)
          material_ids[index.to_s] = parameters['gable_cladding_id']
          colours.delete(index.to_s)
          state = 'full gable flush with finished wall'
        end
        update = envelope_update(parameters).merge('gable_edges' => gables.uniq.sort, 'gable_offsets_mm' => offsets,
          'gable_extra_setbacks_mm' => extra_setbacks,
          'gable_material_ids' => material_ids,'gable_colour_hexes'=>colours)
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = replace_with_update(group, update, 'SBG change compound roof gable')
          Sketchup.status_text = "Compound roof edge #{index + 1} changed to #{state}."
          edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG compound roof gable: #{error.message}")
        end
      end)
    rescue StandardError => error
      UI.messagebox("SBG compound roof gable: #{error.message}")
    end

    class InsertGablePicker
      def initialize(group, reopen_editor)
        @group = group
        @reopen_editor = reopen_editor
        @first_point = nil
        @current_point = nil
        @signed_width_mm = 0.0
      end

      def activate
        Sketchup.vcb_label = 'Insert width'
        Sketchup.vcb_value = ''
        Sketchup.status_text = 'SBG Insert Gable: click the first point anywhere on one roof sheet.'
      end

      def onLButtonDown(_flags, x, y, view)
        if @first_point.nil?
          face, point = roof_sheet_pick(view, x, y)
          unless face && point
            Sketchup.status_text = 'Click on the roof sheet or close to its outside edge; cappings and gutters are ignored.'
            return
          end
          @first_point = point
          @host_face = face
          @normal = face.normal
          @normal.reverse! if @normal.z.negative?
          raise 'The selected roof face is too steep for an insert gable' if @normal.z.abs < 0.001
          @contour = Z_AXIS.cross(@normal)
          raise 'The selected roof face has no horizontal gable direction' if @contour.length < 0.001
          @contour.normalize!
          @upslope = Geom::Vector3d.new(-@normal.x / @normal.z, -@normal.y / @normal.z, 0)
          raise 'The selected roof face has no usable upslope direction' if @upslope.length < 0.001
          @upslope.normalize!
          @plane = [@first_point, @normal]
          @current_point = @first_point
          Sketchup.status_text = 'SBG Insert Gable: drag square across the roof, click the second point, or type the exact width.'
          view.invalidate
          return
        end
        update_preview(x, y, view)
        finish(@current_point)
      rescue StandardError => error
        UI.messagebox("SBG Insert Gable: #{error.message}")
      end

      def onMouseMove(_flags, x, y, view)
        return unless @first_point
        update_preview(x, y, view)
      rescue StandardError
        @current_point = nil
      end

      def onUserText(text, view)
        return unless @first_point
        width = MeasurementUnits.parse_length_mm(text)
        raise 'Insert-gable width must be at least 600mm' if width < 600.0
        direction = @contour.clone
        direction.reverse! if @signed_width_mm.negative?
        @current_point = @first_point.offset(direction, width.mm)
        @signed_width_mm = direction.dot(@current_point - @first_point).positive? ? width : -width
        view.invalidate
        finish(@current_point)
      rescue StandardError => error
        UI.messagebox("SBG Insert Gable: #{error.message}")
      end

      def draw(view)
        return unless @first_point
        first = @first_point.transform(@group.transformation)
        current = (@current_point || @first_point).transform(@group.transformation)
        first_screen = view.screen_coords(first)
        current_screen = view.screen_coords(current)
        view.drawing_color = 'cyan'
        view.line_width = 5
        view.line_stipple = ''
        # Draw in screen space so the guide and snap dots remain visible over
        # roof sheets, textures, cappings and other model geometry.
        view.draw_points([first_screen, current_screen], 16, 1, 'cyan')
        view.draw2d(GL_LINES, [first_screen, current_screen]) unless first == current
        marker = 8.0
        cross = [
          Geom::Point3d.new(first_screen.x - marker, first_screen.y, 0),
          Geom::Point3d.new(first_screen.x + marker, first_screen.y, 0),
          Geom::Point3d.new(first_screen.x, first_screen.y - marker, 0),
          Geom::Point3d.new(first_screen.x, first_screen.y + marker, 0)
        ]
        view.draw2d(GL_LINES, cross)
        midpoint = Geom.linear_combination(0.5, first_screen, 0.5, current_screen)
        view.draw_text(midpoint, "90°  #{MeasurementUnits.format_length_mm(@signed_width_mm.abs)}")
      end

      def onCancel(_reason, view)
        Sketchup.active_model.select_tool(nil)
        view.invalidate
      end

      private

      def roof_sheet_pick(view, x, y)
        faces = @group.entities.grep(Sketchup::Face).select { |face| face.layer&.name == 'SB_ROOFS' }
        return nil if faces.empty?
        inverse = @group.transformation.inverse
        world_ray = view.pickray(x, y)
        local_ray = [world_ray[0].transform(inverse), world_ray[1].transform(inverse)]
        invalid = [Sketchup::Face::PointUnknown, Sketchup::Face::PointOutside, Sketchup::Face::PointNotOnPlane]
        direct = faces.filter_map do |face|
          point = Geom.intersect_line_plane(local_ray, face.plane)
          next unless point && !invalid.include?(face.classify_point(point))
          world = point.transform(@group.transformation)
          [face, point, world.distance(world_ray[0])]
        end.min_by(&:last)

        # At fascia, gutter and capping lines, the detail can be the front-most
        # pick even though the user is clearly indicating the roof-sheet edge.
        # A ray can still intersect the sheet farther upslope, so test the
        # visible outside boundary before accepting that direct face hit.  Do
        # not use shared ridge, valley or triangulation edges as snap targets.
        nearest = faces.flat_map do |face|
          face.edges.filter_map do |edge|
            roof_face_count = edge.faces.count { |joined| joined.layer&.name == 'SB_ROOFS' }
            next unless roof_face_count == 1
            first, second = edge.vertices.map(&:position)
            screen_first = view.screen_coords(first.transform(@group.transformation))
            screen_second = view.screen_coords(second.transform(@group.transformation))
            dx = screen_second.x.to_f - screen_first.x.to_f
            dy = screen_second.y.to_f - screen_first.y.to_f
            length_sq = dx * dx + dy * dy
            next if length_sq <= 0.001
            fraction = (((x - screen_first.x.to_f) * dx) + ((y - screen_first.y.to_f) * dy)) / length_sq
            fraction = [[fraction, 0.0].max, 1.0].min
            screen_x = screen_first.x.to_f + dx * fraction
            screen_y = screen_first.y.to_f + dy * fraction
            distance = Math.sqrt((x - screen_x)**2 + (y - screen_y)**2)
            point = Geom.linear_combination(1.0 - fraction, first, fraction, second)
            [face, point, distance]
          end
        end.compact.min_by(&:last)
        return nearest.first(2) if nearest && nearest.last <= 24.0
        direct&.first(2)
      end

      def update_preview(x, y, view)
        world_ray = view.pickray(x, y)
        inverse = @group.transformation.inverse
        ray = [world_ray[0].transform(inverse), world_ray[1].transform(inverse)]
        point = Geom.intersect_line_plane(ray, @plane)
        return unless point
        @signed_width_mm = (point - @first_point).dot(@contour).to_mm
        vector = @contour.clone
        vector.reverse! if @signed_width_mm.negative?
        @current_point = @first_point.offset(vector, @signed_width_mm.abs.mm)
        Sketchup.vcb_value = MeasurementUnits.format_length_mm(@signed_width_mm.abs)
        view.invalidate
      end

      def finish(second_point)
        raise 'Move across the roof or enter an insert-gable width' unless second_point
        width = @first_point.distance(second_point).to_mm
        raise 'Insert-gable width must be at least 600mm' if width < 600.0
        raise 'The second point must stay on the same roof plane' unless point_on_selected_roof_plane?(second_point)
        parameters = JSON.parse(@group.get_attribute(D, 'compound_parameters_json'))
        values = MeasurementUnits.inputbox(['Insert-gable pitch (degrees)', 'Gable cladding setback behind barge (mm)'],
          [parameters.fetch('pitch_degrees', 25.0), 200.0], ['', ''],
          'SBG roof — Insert Gable', lengths: [1])
        return unless values
        material_id = parameters['gable_cladding_id']
        update = CompoundRoof.insert_gable_update(parameters,
          first_point: @first_point, second_point: second_point, upslope: @upslope,
          pitch_degrees: values[0], cladding_setback_mm: values[1], material_id: material_id)
        # Keep the exact manual pick on the protected source group until the
        # replacement succeeds.  If validation rejects the rebuild, the
        # original roof survives and the failed coordinates remain available
        # for diagnosis instead of being discarded with the picker.
        @group.set_attribute(D, 'last_insert_attempt_json', {
          'first_xy_mm' => [@first_point.x.to_mm, @first_point.y.to_mm],
          'second_xy_mm' => [second_point.x.to_mm, second_point.y.to_mm],
          'upslope_xy' => @upslope.to_a.first(2),
          'pitch_degrees' => Float(values[0]),
          'cladding_setback_mm' => Float(values[1]),
          'material_id' => material_id
        }.to_json)
        model = Sketchup.active_model
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless @group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = CompoundRoof.replace_with_update(@group, update, 'SBG add Insert Gable')
          Sketchup.status_text = "Insert Gable added at #{MeasurementUnits.format_length_mm(width)} wide; framing needs generation."
          CompoundRoof.edit(replacement) if @reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG Insert Gable: #{error.message}")
        end
      end

      def point_on_selected_roof_plane?(point)
        invalid = [Sketchup::Face::PointUnknown, Sketchup::Face::PointOutside, Sketchup::Face::PointNotOnPlane]
        @group.entities.grep(Sketchup::Face).any? do |face|
          next false unless face.layer&.name == 'SB_ROOFS'
          next false unless face.normal.dot(@normal).abs >= 0.999_9
          next false unless point.distance_to_plane(face.plane).to_mm <= 1.0
          !invalid.include?(face.classify_point(point))
        end
      end
    end

    def start_insert_gable_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before adding an Insert Gable' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then start Add Insert Gable.')
        return
      end
      model.select_tool(InsertGablePicker.new(group, reopen_editor))
    rescue StandardError => error
      UI.messagebox("SBG Insert Gable: #{error.message}")
    end

    def start_existing_insert_gable_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before editing an Insert Gable' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then start Edit Insert Gable.')
        return
      end
      model.select_tool(ToolPalette::Picker.new(
        'SBG Insert Gable: click its cladding face or one of its roof sheets. Esc exits.'
      ) do |path, _x, _y, _view|
        target = path.find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'compound_roof' }
        next unless target == group
        item = path.reverse.find do |candidate|
          (candidate.is_a?(Sketchup::Group) && candidate.get_attribute(D, 'role') == 'insert_gable_cladding') ||
            (candidate.is_a?(Sketchup::Face) && candidate.get_attribute(D, 'role') == 'insert_gable_sheet')
        end
        index = item&.get_attribute(D, 'insert_gable_index')
        unless index
          Sketchup.status_text = 'Click the Insert Gable cladding face or one of its roof sheets. Esc exits.'
          next
        end
        parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
        inserts = Array(parameters['insert_gables']).map(&:dup)
        insert = inserts.fetch(Integer(index))
        choice = MeasurementUnits.inputbox(
          ['Selected Insert Gable', 'Pitch (degrees)', 'Cladding setback behind barge (mm)'],
          ['Keep and update', insert.fetch('pitch_degrees', parameters.fetch('pitch_degrees', 25.0)),
            insert.fetch('cladding_setback_mm', 200.0)],
          ['Keep and update|Remove Insert Gable', '', ''], 'SBG roof — Edit Insert Gable', lengths: [2])
        next unless choice
        if choice[0] == 'Remove Insert Gable'
          inserts.delete_at(Integer(index))
          state = 'removed'
        else
          pitch = Float(choice[1])
          setback = Float(choice[2])
          raise 'Insert-gable pitch must be between 5 and 60 degrees' unless pitch.between?(5, 60)
          raise 'Insert-gable cladding setback must be between 0 and 2000mm' unless setback.between?(0, 2000)
          insert['pitch_degrees'] = pitch
          insert['cladding_setback_mm'] = setback
          insert['material_id'] = prompt_gable_material(insert['material_id'] || parameters['gable_cladding_id'])
          state = "updated with #{MeasurementUnits.format_length_mm(setback)} cladding setback"
        end
        update = envelope_update(parameters).merge('insert_gables' => inserts)
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = replace_with_update(group, update, 'SBG edit Insert Gable')
          Sketchup.status_text = "Insert Gable #{Integer(index) + 1} #{state}; framing needs generation."
          edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG Insert Gable: #{error.message}")
        end
      end)
    rescue StandardError => error
      UI.messagebox("SBG Insert Gable: #{error.message}")
    end

    class FrontInsertCeilingPicker
      def initialize(group, reopen_editor)
        @group = group
        @reopen_editor = reopen_editor
        @world_points = nil
      end

      def activate
        Sketchup.status_text = 'SBG porch ceiling: click one level face drawn to the required finished ceiling outline. Esc exits.'
      end

      def onMouseMove(_flags, x, y, view)
        @world_points = picked_level_face_points(view, x, y)
        view.invalidate
      rescue StandardError
        @world_points = nil
        view.invalidate
      end

      def draw(view)
        return unless @world_points && @world_points.length >= 3
        view.drawing_color = 'cyan'
        view.line_width = 5
        view.line_stipple = ''
        view.draw(GL_LINE_STRIP, @world_points + [@world_points.first])
      end

      def onLButtonDown(flags, x, y, view)
        onMouseMove(flags, x, y, view)
        unless @world_points
          Sketchup.status_text = 'Click a single level face drawn to the required porch-ceiling outline.'
          return
        end
        local_points = @world_points.map { |point| point.transform(@group.transformation.inverse) }
        parameters = JSON.parse(@group.get_attribute(D, 'compound_parameters_json'))
        update = CompoundRoof.front_insert_ceiling_update(parameters,
          local_points.map { |point| [point.x.to_mm, point.y.to_mm] })
        model = Sketchup.active_model
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless @group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = CompoundRoof.replace_with_update(@group, update,
            'SBG set Insert Gable ceiling boundary')
          Sketchup.status_text = 'Porch ceiling boundary saved; regenerate framing to add or update its supporting joists.'
          CompoundRoof.edit(replacement) if @reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG Insert Gable ceiling: #{error.message}")
        end
      rescue StandardError => error
        UI.messagebox("SBG Insert Gable ceiling: #{error.message}")
      end

      def onCancel(_reason, view)
        Sketchup.active_model.select_tool(nil)
        view.invalidate
      end

      private

      def picked_level_face_points(view, x, y)
        picker = view.pick_helper
        picker.do_pick(x, y)
        path = picker.path_at(0)
        return nil unless path
        face_index = path.rindex { |item| item.is_a?(Sketchup::Face) }
        return nil unless face_index
        face = path[face_index]
        transformation = Geom::Transformation.new
        path[0...face_index].each do |item|
          transformation *= item.transformation if item.respond_to?(:transformation)
        end
        normal = face.normal.transform(transformation)
        return nil unless normal.z.abs >= 0.999
        points = face.outer_loop.vertices.map { |vertex| vertex.position.transform(transformation) }
        return nil if points.length < 3
        levels = points.map { |point| point.z.to_mm }
        return nil if levels.max - levels.min > 2.0
        points
      end
    end

    def start_front_insert_ceiling_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before setting the porch ceiling boundary' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then set its porch ceiling boundary.')
        return
      end
      parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      fronts = Array(parameters['resolved_insert_gables']).select { |insert| insert['termination'] == 'front_eave' }
      raise 'This roof has no front-eave Insert Gable' if fronts.empty?
      model.select_tool(FrontInsertCeilingPicker.new(group, reopen_editor))
    rescue StandardError => error
      UI.messagebox("SBG Insert Gable ceiling: #{error.message}")
    end

    def front_insert_ceiling_update(parameters, points_mm, insert_index: nil)
      points = Array(points_mm).map { |point| [Float(point[0]), Float(point[1])] }
      points.pop if points.length > 2 && Math.hypot(points.first[0] - points.last[0], points.first[1] - points.last[1]) <= TOLERANCE_MM
      points = points.each_with_object([]) do |point, cleaned|
        cleaned << point if cleaned.empty? || Math.hypot(point[0] - cleaned.last[0], point[1] - cleaned.last[1]) > TOLERANCE_MM
      end
      raise 'The porch ceiling boundary needs at least three distinct corners' if points.length < 3
      area = points.each_with_index.sum do |point, index|
        following = points[(index + 1) % points.length]
        point[0] * following[1] - following[0] * point[1]
      end.abs / 2.0
      raise 'The porch ceiling boundary is too small' if area < 10_000.0

      resolved = Array(parameters['resolved_insert_gables'])
      front_indices = resolved.each_index.select { |index| resolved[index]['termination'] == 'front_eave' }
      raise 'This roof has no front-eave Insert Gable' if front_indices.empty?
      centroid = [points.sum(&:first) / points.length, points.sum(&:last) / points.length]
      selected_index = if insert_index
        Integer(insert_index)
      else
        front_indices.min_by do |index|
          insert = resolved.fetch(index)
          first = Array(insert.fetch('first'))
          second = Array(insert.fetch('second'))
          midpoint = [(Float(first[0]) + Float(second[0])) / 2.0,
            (Float(first[1]) + Float(second[1])) / 2.0]
          Math.hypot(centroid[0] - midpoint[0], centroid[1] - midpoint[1])
        end
      end
      raise 'Choose the front-eave Insert Gable for this ceiling' unless front_indices.include?(selected_index)
      records = Array(parameters['front_insert_ceiling_polygons_mm']).reject do |record|
        Integer(record['insert_gable_index'] || record[:insert_gable_index] || -1) == selected_index
      end
      records << { 'insert_gable_index' => selected_index, 'points_mm' => points }
      envelope_update(parameters).merge('front_insert_ceiling_polygons_mm' => records)
    end

    def replace_with_update(group, update, operation_name)
      previous = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      if ['SBG change compound roof eave', 'SBG change compound roof wall abutment', 'SBG change compound roof exposed abutment'].include?(operation_name)
        previous = RoofEaveLengths.source_parameters(group, previous)
      end
      update = RoofEaveLengths.reconcile_update(previous, update, operation_name)
      accepted_backfall = []
      preserve_existing_drainage = false
      square_end_changed = false
      retain_stepped_split = false
      exposure_keys = %w[exposed_abutment_edges show_framing framing_status resolved_insert_gables]
      if operation_name == 'SBG change compound roof exposed abutment' &&
        Array(previous['exposed_abutment_edges']) != Array(update['exposed_abutment_edges']) &&
        previous.reject { |key,_| exposure_keys.include?(key) } == update.reject { |key,_| exposure_keys.include?(key) }
        return update_abutment_exposure(group, previous, update.fetch('exposed_abutment_edges'), operation_name)
      end
      if previous['stepped_abutment_layout'] || update['stepped_abutment_layout']
        scoped_edge_changed = RoofEaveLengths.scoped_edge_update?(previous, update, operation_name,
          JSON.parse(group.get_attribute(D, 'roof_network_json')))
        retain_stepped_split = scoped_edge_changed && group.entities.grep(Sketchup::Group).any? do |part|
          part.get_attribute(D, 'role') == 'stepped_abutment_flashing'
        end
        # Exposure only changes finish details on an existing wall abutment.
        role_keys = %w[gable_edges gable_offsets_mm insert_gables]
        boundary_changed = %w[perimeter_mm wall_footprint_mm abutment_edges].any? { |key| previous[key] != update[key] }
        retained_edge_settings = role_keys + %w[exposed_abutment_edges gable_material_ids gable_colour_hexes]
        has_edge_settings = retained_edge_settings.any? { |key| previous[key].respond_to?(:empty?) && !previous[key].empty? }
        exposure_changed = Array(previous['exposed_abutment_edges']) != Array(update['exposed_abutment_edges'])
        square_end_changed = ['SBG change compound roof exposed abutment', 'SBG change compound roof wall abutment'].include?(operation_name) &&
          !!previous['square_exposed_balcony_end'] != !!update['square_exposed_balcony_end'] &&
          previous['wall_footprint_mm'] == update['wall_footprint_mm']
        if square_end_changed
          if (recipe = update['square_exposed_balcony_end'])
            accepted_backfall = stepped_abutment_backfall_edges(group, previous)
            update = update.merge('square_exposed_balcony_end' => recipe.merge('prior_backfall' => accepted_backfall))
          else
            accepted_backfall = previous.fetch('square_exposed_balcony_end').fetch('prior_backfall', [])
          end
        end
        preserve_existing_drainage = operation_name == 'SBG edit compound roof' &&
          previous['stepped_abutment_layout'] && !boundary_changed &&
          %w[pitch_degrees gable_edges gable_offsets_mm insert_gables stepped_abutment_layout
             abutment_ridge_extension_mm balcony_box_gutter_segment_mm include_gutters
             square_exposed_balcony_end].all? { |key| previous[key] == update[key] }
        if !scoped_edge_changed && (role_keys.any? { |key| previous[key] != update[key] } ||
           (exposure_changed && boundary_changed && !square_end_changed) ||
           (!square_end_changed && boundary_changed && (operation_name != 'SBG edit compound roof' || !update['stepped_abutment_layout'] || has_edge_settings)))
          raise ArgumentError, 'Recreate this stepped-abutment roof from its trace to change its edge layout.'
        end
      end
      transformation = group.transformation
      name = group.name
      layer = group.layer
      replacement = nil
      SolidBuildingGroupBuild.with_operation(operation_name) do |model|
        replacement = build_stable(model, update, attempts: square_end_changed ? 1 : 5,
          accepted_backfall: accepted_backfall, drainage_reference: preserve_existing_drainage ? group : nil,
          stepped_split: retain_stepped_split,
          eave_drainage_reference: scoped_edge_changed ? group : nil)
        if update[RoofEaveLengths::REFERENCE] && update.key?('eave_reference_network') && update['eave_reference_network'].nil?
          source_roof = nil
          begin
            source = RoofEaveLengths.framing_inputs(update).reject { |key,_| RoofEaveLengths::REFERENCE_KEYS.include?(key) }
            source = source.merge(update.fetch(RoofEaveLengths::REFERENCE).select { |key,_| RoofEaveLengths::GEOMETRY.include?(key) })
            source['square_exposed_balcony_end'] = update.fetch(RoofEaveLengths::REFERENCE)['square_exposed_balcony_end']
            source_network = replacement.get_attribute(D, 'roof_network_json')
            unless !update[RoofEaveLengths::WEIGHTS] && RoofEaveLengths::GEOMETRY.all? { |key| source[key] == update[key] }
              source_roof = build_stable(model, source.merge('show_framing' => false, 'framing_status' => 'needs_generation'),
                stepped_split: retain_stepped_split, eave_drainage_reference: replacement)
              source_network = source_roof.get_attribute(D, 'roof_network_json')
            end
            saved = JSON.parse(replacement.get_attribute(D, 'compound_parameters_json'))
            saved['eave_reference_network'] = JSON.parse(source_network)
            replacement.set_attribute(D, 'compound_parameters_json', JSON.generate(saved))
          ensure
            source_roof.erase! if source_roof&.valid?
          end
        end
        BuildingContext.stamp(replacement, BuildingContext.inherited(model, group))
        replacement.transformation = transformation
        replacement.name = name unless name.to_s.empty?
        replacement.layer = layer if layer
        model.entities.erase_entities(group)
        model.selection.clear
        model.selection.add(replacement)
      end
      replacement
    end

    def update_abutment_exposure(group, saved, exposed, operation_name)
      unless (exposed - Array(saved['abutment_edges'])).empty?
        raise ArgumentError, 'An exposed abutment must also be a wall abutment'
      end

      parameters = saved.merge('exposed_abutment_edges' => exposed)
      SolidBuildingGroupBuild.with_operation(operation_name) do |model|
        group.make_unique
        existing = group.entities.grep(Sketchup::Group).select do |part|
          part.get_attribute(D, 'role') == 'roof_fascia'
        end
        CompoundRoofDetails.build_fascia(model, group, layer_surface_parameters(parameters), roof_network(group))
        group.entities.erase_entities(existing) unless existing.empty?
        group.set_attribute(D, 'compound_parameters_json', parameters.to_json)
      end
      group
    end

    def perimeter_edge_index_for(edge, parameters)
      perimeter = parameters.fetch('perimeter_mm').map do |xyz|
        Geom::Point3d.new(Float(xyz[0]).mm, Float(xyz[1]).mm, Float(xyz[2]).mm)
      end
      vertices = edge.vertices.map(&:position)
      perimeter.each_with_index.find do |first, index|
        second = perimeter[(index + 1) % perimeter.length]
        vertices.all? { |point| point_on_segment_mm?(point, first, second) }
      end&.last
    end

    def perimeter_edge_index_from_pick(path, x, y, view, parameters)
      gable = path.reverse.find do |item|
        item.is_a?(Sketchup::Group) && item.get_attribute(D, 'role') == 'gable_cladding'
      end
      return Integer(gable.get_attribute(D, 'perimeter_edge_index')) if gable

      edge = path.reverse.find { |item| item.is_a?(Sketchup::Edge) }
      edge_index = perimeter_edge_index_for(edge, parameters) if edge
      return edge_index if edge_index

      face = path.reverse.find { |item| item.is_a?(Sketchup::Face) }
      if face
        face_edges = face.edges.filter_map do |face_edge|
          index = perimeter_edge_index_for(face_edge, parameters)
          [face_edge, index] if index
        end
        return face_edges.first.last if face_edges.length == 1
        if face_edges.length > 1
          input = Sketchup::InputPoint.new
          input.pick(view, x, y)
          if input.valid?
            picked = input.position
            nearest = face_edges.min_by do |face_edge, _index|
              first, second = face_edge.vertices.map(&:position)
              picked.distance_to_line([first, second])
            end
            return nearest.last
          end
        end
      end

      nearest = parameter_points(parameters).each_with_index.map do |first, index|
        second = parameter_points(parameters)[(index + 1) % parameter_points(parameters).length]
        a = view.screen_coords(first)
        b = view.screen_coords(second)
        dx = b.x - a.x
        dy = b.y - a.y
        length_sq = dx * dx + dy * dy
        next if length_sq <= 0.001
        t = (((x - a.x) * dx) + ((y - a.y) * dy)) / length_sq
        t = [[t, 0.0].max, 1.0].min
        distance = Math.sqrt((x - (a.x + dx * t))**2 + (y - (a.y + dy * t))**2)
        [index, distance]
      end.compact.min_by(&:last)
      nearest && nearest.last <= 24.0 ? nearest.first : nil
    end

    def screen_fraction_on_perimeter_edge(index, x, y, view, parameters)
      points = parameter_points(parameters)
      first = view.screen_coords(points.fetch(index))
      second = view.screen_coords(points.fetch((index + 1) % points.length))
      dx = second.x - first.x
      dy = second.y - first.y
      length_sq = dx * dx + dy * dy
      raise 'The selected eave is not visible enough to define the gable span' if length_sq <= 0.001
      [[(((x - first.x) * dx) + ((y - first.y) * dy)) / length_sq, 0.0].max, 1.0].min
    end

    def envelope_update(parameters)
      parameters.reject { |key, _value| key == 'resolved_insert_gables' }
        .merge('show_framing' => false, 'framing_status' => 'needs_generation')
    end

    def parameter_points(parameters, include_finished_sections: true)
      points = parameters.fetch('perimeter_mm').map do |xyz|
        Geom::Point3d.new(Float(xyz[0]).mm, Float(xyz[1]).mm, Float(xyz[2]).mm)
      end
      if (layout = parameters['stepped_abutment_layout'])
        outline = layout.fetch('outline').map { |x, y| Geom::Point3d.new(Float(x).mm, Float(y).mm, points.first.z) }
        if (offsets = RoofEaveLengths.validated_surface_offsets(parameters))
          outline.instance_variable_set(:@roof_distance_offsets_mm, offsets)
          points.instance_variable_set(:@roof_distance_offsets_mm, Array.new(points.length, 0.0))
          points.instance_variable_set(:@roof_tangent, Math.tan(Float(parameters.fetch('pitch_degrees')).degrees))
        end
        points.instance_variable_set(:@stepped_abutment_points, outline)
        points.instance_variable_set(:@stepped_abutment_inactive, layout.fetch('inactive'))
        points.instance_variable_set(:@stepped_abutment_edge_map, layout.fetch('edge_map'))
        if include_finished_sections && layout['wall_run'] && (balcony_box_gutter_edge(parameters) || !Array(layout['closed_return_wall_pids']).empty?)
          points.instance_variable_set(:@stepped_split_controls, stepped_split_controls(points, layout))
        end
        if include_finished_sections && parameters['abutment_ridge_extension_mm']
          start, finish = parameters.fetch('abutment_ridge_extension_mm')
          axis = (finish[0] - start[0]).abs >= (finish[1] - start[1]).abs ? 0 : 1
          tangent = Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
          rise = (start[2] - points.first.z.to_mm) / tangent
          points.instance_variable_set(:@abutment_ridge_height, [axis, start, finish, rise])
        end
      end
      heights = parameters['conventional_edge_base_heights_mm']
      if parameters['construction'] == 'Conventional — cut on site' && heights && heights.length==points.length &&
        heights.max-heights.min > TOLERANCE_MM
        tangent = Math.tan(Float(parameters.fetch('pitch_degrees')).degrees)
        points.instance_variable_set(:@roof_distance_offsets_mm,heights.map { |z| (Float(z)-points.first.z.to_mm)/tangent })
        points.instance_variable_set(:@roof_tangent,tangent)
      end
      points
    end

    def selected_compound_roof(group = nil)
      group || Sketchup.active_model.selection.grep(Sketchup::Group).find do |item|
        item.get_attribute(D, 'kind') == 'compound_roof'
      end
    end

    def generate_framing(group = nil)
      model = Sketchup.active_model
      raise 'Exit group editing before generating compound-roof framing' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then generate or update its framing.')
        return
      end
      parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      input = MeasurementUnits.inputbox(
        ['Framing construction', 'Frame spacing (mm)'],
        [parameters.fetch('construction', 'Trussed'), parameters.fetch('frame_spacing_mm', 600.0)],
        ['Trussed|Conventional — cut on site', ''],
        'SBG compound roof — generate or update framing', lengths: [1])
      return unless input
      generate_framing_with_values(group, input[0], input[1])
    rescue StandardError => error
      UI.messagebox("SBG compound roof framing: #{error.message}")
    end

    def generate_framing_with_values(group, construction, spacing_value)
      parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
      spacing = Float(spacing_value)
      raise 'Frame spacing must be between 300 and 1200mm' unless spacing.between?(300, 1200)
      parameters=framing_material_parameters(parameters)
      parameters['construction'] = construction
      parameters['frame_spacing_mm'] = spacing
      parameters['show_framing'] = true
      parameters['framing_status'] = 'current'
      seated = full_gable_parameters(conventional_bearing_parameters(freehand_bearing_parameters(parameters)))
      if (seated['perimeter_mm'].first[2]-parameters['perimeter_mm'].first[2]).abs > TOLERANCE_MM ||
        seated['gable_offsets_mm'] != parameters['gable_offsets_mm'] ||
        seated['conventional_edge_base_heights_mm'] != parameters['conventional_edge_base_heights_mm']
        return replace_with_update(group, seated, 'SBG seat compound roof framing')
      end
      network = full_gable_network(JSON.parse(group.get_attribute(D, 'roof_network_json')),layer_surface_parameters(parameters))
      SolidBuildingGroupBuild.with_operation('SBG generate compound roof framing') do |active_model|
        # Copied roofs can share nested definitions with the approved original.
        group.make_unique
        group.entities.grep(Sketchup::Group).each do |part|
          part.make_unique if %w[roof_battens gable_cladding insert_gable_cladding].include?(part.get_attribute(D, 'role'))
        end
        existing = group.entities.grep(Sketchup::Group).select { |item| item.get_attribute(D, 'role') == 'roof_framing' }
        group.entities.erase_entities(existing) unless existing.empty?
        framing = RoofEaveLengths.framing_handoff(active_model, group, parameters, network)
        if framing.get_attribute(D, 'coverage_passed') == false
          gap = framing.get_attribute(D, 'coverage_max_gap_mm')
          message = "Roof framing coverage failed#{gap ? "; largest gap #{MeasurementUnits.format_length_mm(gap)}" : ''}"
          raise [message, CompoundRoofFraming.fit_summary(framing)].reject(&:empty?).join('. ')
        end
        group.set_attribute(D, 'compound_parameters_json', parameters.to_json)
        group.set_attribute(D, 'roof_network_json', network.to_json)
        group.set_attribute(D, 'framing_status', 'current')
        group.set_attribute(D, 'scope', 'Equal-pitch compound roof with generated framing; engineering review required')
        active_model.selection.clear
        active_model.selection.add(group)
      end
      generated = group.valid? && group.get_attribute(D, 'framing_status') == 'current' &&
        group.entities.grep(Sketchup::Group).any? { |item| item.get_attribute(D, 'role') == 'roof_framing' }
      return unless generated
      framing = group.entities.grep(Sketchup::Group).find { |item| item.get_attribute(D, 'role') == 'roof_framing' }
      Sketchup.status_text = ["Compound roof #{construction.downcase} framing generated from the finished roof.",
        CompoundRoofFraming.fit_summary(framing, generation: true)].reject(&:empty?).join(' ')
      group
    end

    def start_abutment_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before changing compound-roof wall abutments' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then start the wall-abutment tool.')
        return
      end
      model.select_tool(ToolPalette::Picker.new(
        'SBG Wall Abutment: click the exact roof perimeter edge beside the wall. Esc exits.'
      ) do |path, x, y, view|
        target = path.find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'compound_roof' }
        next unless target == group
        parameters = RoofEaveLengths.source_parameters(group)
        index = perimeter_edge_index_from_pick(path, x, y, view, parameters)
        unless index
          Sketchup.status_text = 'Click the exact roof perimeter edge beside the wall. Esc exits.'
          next
        end
        index = RoofEaveLengths.canonical_eave_index(parameters, index)
        gables = Array(parameters['gable_edges']).map(&:to_i)
        if gables.include?(index)
          Sketchup.status_text = 'That edge is a gable. Change it back to an eave before making it a wall abutment.'
          next
        end
        update, state = RoofEaveLengths.wall_abutment_update(parameters, index)
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = replace_with_update(group, update, 'SBG change compound roof wall abutment')
          Sketchup.status_text = "Compound roof edge #{index + 1} changed to #{state}; framing needs generation."
          edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG compound roof wall abutment: #{error.message}")
        end
      end)
    rescue StandardError => error
      UI.messagebox("SBG compound roof wall abutment: #{error.message}")
    end

    def start_exposed_abutment_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before changing compound-roof exposed abutments' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then start the exposed-abutment tool.')
        return
      end
      model.select_tool(ToolPalette::Picker.new(
        'SBG Exposed Abutment: click the exact visible roof perimeter edge. Esc exits.'
      ) do |path, x, y, view|
        target = path.find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'compound_roof' }
        parameters = RoofEaveLengths.source_parameters(group)
        index = exposed_abutment_pick_index(group, path, x, y, view, parameters, target == group)
        unless index
          Sketchup.status_text = 'Click the exact visible roof perimeter edge. Esc exits.'
          next
        end
        if Array(parameters['gable_edges']).map(&:to_i).include?(index)
          Sketchup.status_text = 'That edge is a gable. Change it back before making it an exposed abutment.'
          next
        end
        update, state = exposed_abutment_update(parameters, index)
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = replace_with_update(group, update, 'SBG change compound roof exposed abutment')
          message = "Compound roof edge #{index + 1} changed to #{state}."
          message += ' Framing needs generation.' unless replacement == group
          Sketchup.status_text = message
          edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG compound roof exposed abutment: #{error.message}")
        end
      end)
    rescue StandardError => error
      UI.messagebox("SBG compound roof exposed abutment: #{error.message}")
    end

    def exposed_abutment_pick_index(group, path, x, y, view, parameters, picked_roof)
      if picked_roof
        picked_edge = path.reverse.find { |item| item.is_a?(Sketchup::Edge) && item.parent == group.definition }
        index = perimeter_edge_index_for(picked_edge, parameters) if picked_edge
        return index if index
      end

      # Balcony railings and flashing can win the pick even when the cursor
      # is on the roof edge. Project the actual sheet boundaries at roof height.
      if parameters['stepped_abutment_layout']
        face = path.reverse.find do |item|
          picked_roof && item.is_a?(Sketchup::Face) && item.parent == group.definition
        end
        face_boundary = face && coplanar_sheet_edges(face)
        candidates = face_boundary || group.entities.grep(Sketchup::Edge)
        boundary = candidates.filter_map do |edge|
          next unless edge.faces.length == 1 && edge.visible? && edge.layer.visible?

          index = perimeter_edge_index_for(edge, parameters)
          next unless index

          first, last = edge.vertices.map { |vertex| view.screen_coords(vertex.position.transform(group.transformation)) }
          dx, dy = last.x - first.x, last.y - first.y
          length = dx * dx + dy * dy
          next if length < 0.001

          along = [[((x - first.x) * dx + (y - first.y) * dy) / length, 0.0].max, 1.0].min
          [index, Math.hypot(x - first.x - along * dx, y - first.y - along * dy)]
        end
        nearest = boundary.min_by(&:last)
        return nearest.first if nearest && (face_boundary || nearest.last <= 24.0)
      end
      perimeter_edge_index_from_pick(path, x, y, view, parameters) if picked_roof
    end

    def coplanar_sheet_edges(face)
      seen = {}
      pending = [face]
      boundary = []
      until pending.empty?
        current = pending.pop
        next if seen[current]

        seen[current] = true
        current.edges.each do |edge|
          if edge.faces.length == 1
            boundary << edge
          else
            edge.faces.each do |neighbour|
              pending << neighbour if !seen[neighbour] &&
                neighbour.normal.dot(face.normal) > 0.999999
            end
          end
        end
      end
      boundary
    end

    def exposed_abutment_update(parameters, index)
      recipe = parameters['square_exposed_balcony_end']
      index = recipe.fetch('finish_edges').last if recipe && Array(recipe['pick_edges']).include?(index)
      if parameters[RoofEaveLengths::REFERENCE] && parameters['stepped_abutment_layout']
        plain = parameters.reject { |key,_| RoofEaveLengths::REFERENCE_KEYS.include?(key) }
        if !Array(parameters['abutment_edges']).include?(index) || square_exposed_balcony_end_update(plain, index)
          return RoofEaveLengths.paired_role_update(parameters, index, :exposed)
        end
      end
      recipe = parameters['square_exposed_balcony_end']
      if recipe && Array(recipe['finish_edges']).include?(index) &&
        (Array(recipe['finish_edges']) & Array(parameters['exposed_abutment_edges'])).empty?
        return RoofEaveLengths.square_wall_to_exposed_update(parameters, index)
      end
      if Array(parameters['abutment_edges']).include?(index) && Array(parameters['exposed_abutment_edges']).include?(index) &&
        !(recipe && Array(recipe['finish_edges']).include?(index))
        return RoofEaveLengths.wall_abutment_update(parameters, index)
      end
      square_update = square_exposed_balcony_end_update(parameters, index)
      return square_update if square_update

      abutments = Array(parameters['abutment_edges']).map(&:to_i)
      exposed = Array(parameters['exposed_abutment_edges']).map(&:to_i)
      existing_abutment = abutments.include?(index)
      unless existing_abutment
        update, = RoofEaveLengths.wall_abutment_update(parameters, index)
        update['exposed_abutment_edges'] = (Array(update['exposed_abutment_edges']) | [index]).sort
        return [update, 'exposed abutment with fascia']
      end
      if exposed.delete(index)
        state = 'concealed wall abutment'
      else
        exposed << index
        state = 'exposed abutment with fascia'
      end
      update = envelope_update(parameters).merge(
        'perimeter_mm' => parameters.fetch('perimeter_mm'),
        'abutment_edges' => abutments.uniq.sort,
        'exposed_abutment_edges' => exposed.uniq.sort
      )
      [RoofEaveLengths.manual_boundary_update(parameters,update,index), state]
    end

    def square_exposed_balcony_end_update(parameters, index)
      layout = parameters['stepped_abutment_layout']
      return unless layout && parameters['abutment_ridge_extension_mm']

      abutments = Array(parameters['abutment_edges'])
      exposed = Array(parameters['exposed_abutment_edges'])
      stored = parameters['square_exposed_balcony_end']
      return if stored && !stored.fetch('pick_edges').include?(index)

      if stored
        changed = stored.fetch('finish_edges')
        restored_perimeter = parameters.fetch('perimeter_mm').dup
        stored.fetch('prior_points', {}).each { |i, point| restored_perimeter[Integer(i)] = point }
        update = parameters.merge(
          'square_exposed_balcony_end' => nil,
          'perimeter_mm' => restored_perimeter,
          'abutment_edges' => ((abutments - changed) | stored.fetch('prior_abutments')).sort,
          'exposed_abutment_edges' => ((exposed - changed) | stored.fetch('prior_exposed')).sort,
          'stepped_abutment_layout' => layout.merge('inactive' => layout.fetch('inactive') - [stored.fetch('control')])
        )
        return [update, 'standard balcony return']
      end

      outline = layout.fetch('outline')
      perimeter = parameters.fetch('perimeter_mm').map { |point| point.take(2) }
      edge_map = layout.fetch('edge_map')
      controls = outline.each_index.filter_map do |control|
        next if layout.fetch('inactive').include?(control)
        mapped = Array(edge_map[control])
        next unless mapped.one? && !abutments.include?(mapped.first)

        eave = mapped.first
        eave_start, eave_end = perimeter.values_at(eave, (eave + 1) % perimeter.length)
        return_edge = (eave - 1) % perimeter.length
        cut_edge = (eave - 2) % perimeter.length
        back_edge = (eave - 3) % perimeter.length
        finish_edges = [cut_edge, return_edge, eave]
        pick_edges = [back_edge, *finish_edges]
        next unless pick_edges.include?(index) && ([back_edge, cut_edge, return_edge] - abutments).empty?

        cut_start, cut_end = perimeter.values_at(cut_edge, return_edge)
        axis = (cut_start[0] - cut_end[0]).abs <= TOLERANCE_MM ? 1 : 0
        cross = 1 - axis
        near = ->(a, b) { (a - b).abs <= TOLERANCE_MM }
        start, finish = outline.values_at(control, (control + 1) % outline.length)
        next unless near.call(cut_start[cross], cut_end[cross]) &&
          near.call(eave_start[axis], cut_end[axis]) && near.call(eave_start[cross], eave_end[cross]) &&
          near.call(start[axis], cut_start[axis]) && near.call(finish[axis], eave_end[axis]) &&
          near.call(start[cross], eave_start[cross]) && near.call(finish[cross], eave_end[cross])
        next unless layout.fetch('cuts').any? do |box|
          corners = FloorOutline.rect(box)
          corners.each_with_index.any? do |a, i|
            b = corners[(i + 1) % corners.length]
            [cut_start, cut_end].all? { |point| FloorOutline.on_segment?(a, b, point) }
          end
        end

        {
          'control' => control, 'pick_edges' => pick_edges, 'finish_edges' => finish_edges,
          'prior_abutments' => abutments & finish_edges, 'prior_exposed' => exposed & finish_edges
        }
      end
      return unless controls.one?

      recipe = controls.first
      changed = recipe.fetch('finish_edges')
      square_perimeter = parameters.fetch('perimeter_mm').map(&:dup)
      first, middle, short = changed
      final = (short + 1) % square_perimeter.length
      axis = (perimeter[first][0] - perimeter[middle][0]).abs <= TOLERANCE_MM ? 1 : 0
      cross = 1 - axis
      recipe['prior_points'] = [short, final].to_h { |i| [i.to_s, parameters.fetch('perimeter_mm')[i]] }
      # Preserve perimeter IDs by keeping the intermediate finish segments collinear.
      square_perimeter[short][axis] = (perimeter[middle][axis] + perimeter[final][axis]) / 2.0
      [short, final].each { |i| square_perimeter[i][cross] = perimeter[first][cross] }
      update = parameters.merge(
        'square_exposed_balcony_end' => recipe,
        'perimeter_mm' => square_perimeter,
        'abutment_edges' => (abutments | changed).sort,
        'exposed_abutment_edges' => (exposed | changed).sort,
        'stepped_abutment_layout' => layout.merge('inactive' => (layout.fetch('inactive') | [recipe.fetch('control')]).sort)
      )
      [update, 'square exposed balcony abutment']
    end

    # The editable eave value is the finished plan projection from the external
    # wall face to the fascia line. The gutter remains outside that line.
    # An abutment defaults to the user's traced wall line, not a whole-wall
    # bounding-box allowance left behind after subtracting the nominal eave.
    def set_abutment_to_traced_edge!(points, index, parameters)
      source_index = Array(parameters['perimeter_source_edges'])[index]
      raise 'This roof edge has no recorded traced wall datum' if source_index.nil?
      source = Array(parameters['wall_footprint_mm'])[Integer(source_index)]
      raise 'This roof edge has no recorded traced wall datum' unless source
      first = points.fetch(index)
      second = points.fetch((index + 1) % points.length)
      dx = second.x.to_mm - first.x.to_mm
      dy = second.y.to_mm - first.y.to_mm
      length = Math.hypot(dx, dy)
      raise 'The selected roof edge has no usable length' if length <= TOLERANCE_MM
      outward_x, outward_y = dy / length, -dx / length
      current_offset = (first.x.to_mm - Float(source[0])) * outward_x +
        (first.y.to_mm - Float(source[1])) * outward_y
      offset_perimeter_edge!(points, index, -current_offset)
    end

    def roof_edge_eave_projection(parameters)
      projection = Float(parameters.fetch('eave_overhang_mm', 450.0))
      raise 'The eave projection must be greater than zero' if projection <= TOLERANCE_MM
      projection
    end

    def offset_perimeter_edge!(points, index, delta_mm)
      first = points.fetch(index)
      second_index = (index + 1) % points.length
      second = points.fetch(second_index)
      dx = second.x.to_mm - first.x.to_mm
      dy = second.y.to_mm - first.y.to_mm
      length = Math.sqrt(dx * dx + dy * dy)
      raise 'The selected roof edge has no usable length' if length <= TOLERANCE_MM
      outward_x = dy / length
      outward_y = -dx / length
      [index, second_index].each do |point_index|
        point = points[point_index]
        points[point_index] = Geom::Point3d.new(
          (point.x.to_mm + outward_x * delta_mm).mm,
          (point.y.to_mm + outward_y * delta_mm).mm,
          point.z
        )
      end
      points
    end

    def projecting_gable_update(parameters, host_index:, width_mm:, offset_mm:, projection_mm:,
      face_setback_mm: 0.0, material_id: nil)
      points = parameter_points(parameters)
      host_index = Integer(host_index)
      raise 'The selected projecting-gable host edge is invalid' unless host_index.between?(0, points.length - 1)
      inactive = (Array(parameters['gable_edges']) + Array(parameters['abutment_edges'])).map(&:to_i)
      raise 'Choose an external eave edge for the projecting gable' if inactive.include?(host_index)
      width = Float(width_mm)
      offset = Float(offset_mm)
      projection = Float(projection_mm)
      raise 'Projecting-gable width must be at least 600mm' if width < 600.0
      raise 'Projecting-gable depth must be at least 300mm' if projection < 300.0
      first = points[host_index]
      following = points[(host_index + 1) % points.length]
      dx = following.x.to_mm - first.x.to_mm
      dy = following.y.to_mm - first.y.to_mm
      length = Math.sqrt(dx * dx + dy * dy)
      raise 'The selected eave is too short for a partial projecting gable' if length <= width + 2.0 * TOLERANCE_MM
      raise 'Projecting-gable offset must leave eave on both sides' unless offset > TOLERANCE_MM && offset + width < length - TOLERANCE_MM
      along_x = dx / length
      along_y = dy / length
      outward_x = dy / length
      outward_y = -dx / length
      point_at = lambda do |along, outward|
        Geom::Point3d.new(
          (first.x.to_mm + along_x * along + outward_x * outward).mm,
          (first.y.to_mm + along_y * along + outward_y * outward).mm,
          first.z
        )
      end
      start = point_at.call(offset, 0.0)
      finish = point_at.call(offset + width, 0.0)
      projected_start = point_at.call(offset, projection)
      projected_finish = point_at.call(offset + width, projection)
      inserted = [first, start, projected_start, projected_finish, finish]
      new_points = points[0...host_index] + inserted + points[(host_index + 1)..]
      validate_points!(new_points)
      shift_index = lambda { |index| index < host_index ? index : index + 4 }
      remap = lambda do |values|
        Array(values).map(&:to_i).reject { |index| index == host_index }.map { |index| shift_index.call(index) }.uniq.sort
      end
      front_index = host_index + 2
      update = envelope_update(parameters)
      update['perimeter_mm'] = new_points.map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] }
      update['gable_edges'] = (remap.call(parameters['gable_edges']) | [front_index]).sort
      update['abutment_edges'] = remap.call(parameters['abutment_edges'])
      update['exposed_abutment_edges'] = remap.call(parameters['exposed_abutment_edges'])
      sources = Array(parameters['perimeter_source_edges'])
      unless sources.empty?
        source = sources.fetch(host_index)
        update['perimeter_source_edges'] = sources[0...host_index] + Array.new(5, source) + sources[(host_index + 1)..]
      end
      remap_map = lambda do |values|
        values.to_h.each_with_object({}) do |(key, value), result|
          index = Integer(key)
          next if index == host_index
          result[shift_index.call(index).to_s] = value
        end
      end
      offsets = remap_map.call(parameters['gable_offsets_mm'] || {})
      offsets[front_index.to_s] = Float(face_setback_mm)
      update['gable_offsets_mm'] = offsets
      update['gable_extra_setbacks_mm'] = remap_map.call(parameters['gable_extra_setbacks_mm'] || {}) if parameters.key?('gable_extra_setbacks_mm')
      materials = remap_map.call(parameters['gable_material_ids'] || {})
      materials[front_index.to_s] = material_id if material_id
      update['gable_material_ids'] = materials
      update['gable_colour_hexes'] = remap_map.call(parameters['gable_colour_hexes'] || {})
      wall_pids = remap_map.call(parameters['abutment_wall_pids'] || {})
      update['abutment_wall_pids'] = wall_pids
      update['projecting_gables'] = Array(parameters['projecting_gables']) + [{
        'host_edge' => host_index, 'front_edge' => front_index, 'width_mm' => width,
        'offset_mm' => offset, 'projection_mm' => projection
      }]
      update['show_framing'] = false
      update['framing_status'] = 'needs_generation'
      update
    end

    def insert_gable_update(parameters, first_point:, second_point:, upslope:, pitch_degrees:,
      cladding_setback_mm: 200.0, material_id: nil)
      width = first_point.distance(second_point).to_mm
      raise 'Insert-gable width must be at least 600mm' if width < 600.0
      pitch = Float(pitch_degrees)
      raise 'Insert-gable pitch must be between 5 and 60 degrees' unless pitch.between?(5, 60)
      setback = Float(cladding_setback_mm)
      raise 'Insert-gable cladding setback must be between 0 and 2000mm' unless setback.between?(0, 2000)
      direction = Array(upslope.to_a.first(2)).map { |value| Float(value) }
      length = Math.sqrt(direction[0]**2 + direction[1]**2)
      raise 'Insert gable has no usable upslope direction' if length <= 0.001
      direction.map! { |value| value / length }
      insert = {
        'first_xy_mm' => [first_point.x.to_mm, first_point.y.to_mm],
        'second_xy_mm' => [second_point.x.to_mm, second_point.y.to_mm],
        'upslope_xy' => direction,
        'pitch_degrees' => pitch,
        'cladding_setback_mm' => setback
      }
      insert['material_id'] = material_id if material_id
      update = envelope_update(parameters)
      update['insert_gables'] = Array(parameters['insert_gables']) + [insert]
      update
    end

    def selected_eave_projection(parameters, index)
      points = parameter_points(parameters)
      first = points.fetch(index)
      second = points.fetch((index + 1) % points.length)
      source_index = Array(parameters['perimeter_source_edges'])[index]
      raise 'This eave has no recorded wall datum' if source_index.nil?
      source = Array(parameters['wall_footprint_mm']).fetch(Integer(source_index))
      dx = second.x.to_mm - first.x.to_mm
      dy = second.y.to_mm - first.y.to_mm
      length = Math.hypot(dx, dy)
      raise 'The selected eave edge has no usable length' if length <= TOLERANCE_MM
      finish = Float(Array(parameters['finished_wall_offsets_mm'])[source_index] || 0.0)
      ((first.x.to_mm - Float(source[0])) * dy -
        (first.y.to_mm - Float(source[1])) * dx) / length - finish
    end

    def start_eave_editor(group = nil, reopen_editor: false)
      model = Sketchup.active_model
      raise 'Exit group editing before changing compound-roof eaves' if model.active_path
      group = selected_compound_roof(group)
      unless group
        UI.messagebox('Select one SBG compound roof, then start the eave tool.')
        return
      end
      model.select_tool(ToolPalette::Picker.new(
        'SBG Eave: click the roof face or exact outside eave edge to move. Esc exits.'
      ) do |path, x, y, view|
        target = path.find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'kind') == 'compound_roof' }
        next unless target == group
        parameters = RoofEaveLengths.source_parameters(group)
        index = perimeter_edge_index_from_pick(path, x, y, view, parameters)
        unless index
          Sketchup.status_text = 'Click a roof face or exact outside eave edge. Esc exits.'
          next
        end
        index = RoofEaveLengths.canonical_eave_index(parameters, index)
        if Array(parameters['gable_edges']).map(&:to_i).include?(index)
          Sketchup.status_text = 'That is a gable edge. Use the gable tool for this roof end.'
          next
        end
        if Array(parameters['abutment_edges']).map(&:to_i).include?(index) && !Array(parameters['exposed_abutment_edges']).map(&:to_i).include?(index)
          Sketchup.status_text = 'That is a wall-abutment edge. Clear the abutment before moving it as an eave.'
          next
        end
        current_overhang = selected_eave_projection(parameters, index)
        input = MeasurementUnits.inputbox(
          ['Eave overhang from finished wall to fascia (mm)'], [current_overhang.round(1)], [''],
          "SBG compound roof — eave #{index + 1}", lengths: [0])
        next unless input
        requested_overhang = Float(input[0])
        raise 'Eave overhang must be a finite, non-negative measurement' unless requested_overhang.finite? && requested_overhang >= 0
        next if (requested_overhang - current_overhang).abs <= TOLERANCE_MM
        update = RoofEaveLengths.eave_update(parameters, index, requested_overhang,
          JSON.parse(group.get_attribute(D, 'roof_network_json')))
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          replacement = replace_with_update(group, update, 'SBG change compound roof eave')
          Sketchup.status_text = "Compound roof eave #{index + 1} set to #{MeasurementUnits.format_length_mm(requested_overhang)}; framing needs generation."
          edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG compound roof eave: #{error.message}")
        end
      end)
    rescue StandardError => error
      UI.messagebox("SBG compound roof eave: #{error.message}")
    end

    def default_roof_material_id
      records = RoofDetails.choices('Colorbond corrugated')
      record = records.find { |item| item['name'].include?('Monument') } || records.first
      raise 'The SBG Colorbond roof catalogue is unavailable' unless record
      record['id']
    end

    def prompt_gable_material(current_id = nil)
      current = LibraryAdapter.texture_record(current_id)
      category = current && GABLE_MATERIAL_CATEGORIES.include?(current['category']) ? current['category'] : 'Cladding'
      category_input = UI.inputbox(
        ['Gable material family'], [category], [GABLE_MATERIAL_CATEGORIES.join('|')],
        'SBG compound roof — gable material'
      )
      raise 'Gable material selection was cancelled' unless category_input
      choices = LibraryAdapter.texture_choices([category_input[0]])
      raise "No SBG materials are available for #{category_input[0]}" if choices.empty?
      selected_label = choices.find { |_label, record| record['id'] == current_id }&.first || choices.keys.first
      material_input = UI.inputbox(
        ['Gable material'], [selected_label], [choices.keys.join('|')],
        'SBG compound roof — gable material'
      )
      raise 'Gable material selection was cancelled' unless material_input
      choices.fetch(material_input[0]).fetch('id')
    end

    def build_finish_details(model, roof, parameters, base_network)
      CompoundRoofDetails.build(model, roof, parameters, base_network)
      CompoundRoofDetails.build_insert_gable_details(model, roof, parameters)
      RoofPlanLines.build_compound(model, roof, parameters: parameters)
    end

    # SketchUp may choose different triangle diagonals when the same complex
    # surface is regenerated. Retain the simplest skeleton that repeats, so a
    # tiny triangulation sliver cannot create an extra roof zone.
    def build_stable(model, parameters, attempts: 5, accepted_backfall: [], drainage_reference: nil, stepped_split: false, eave_drainage_reference: nil)
      parameters = full_gable_parameters(conventional_bearing_parameters(freehand_bearing_parameters(parameters)))
      # Editing geometry hides framing while the replacement is built, but it
      # must receive the same stability coverage as a framed build. Three
      # attempts occasionally left only one superficially valid candidate and
      # allowed visible slivers through on the reverse Insert Gable route.
      effective_attempts = attempts
      build_errors = []
      candidates = []
      detail_contexts = {}
      height_caches = {}
      effective_attempts.times do
        before_entities = model.entities.to_a
        begin
          context = { height_caches: height_caches, trial_stepped_split: stepped_split }
          candidate = build(model, parameters, detail_context: context)
          candidates << candidate
          detail_contexts[candidate] = context
        rescue StandardError => error
          # Complex insert-gable clipping can choose a different triangle
          # diagonal on each attempt. One unstable candidate must not cancel
          # the stable candidates this method is specifically designed to
          # compare. Remove that partial attempt and keep sampling.
          created = model.entities.to_a - before_entities
          model.entities.erase_entities(created.select(&:valid?)) unless created.empty?
          build_errors << error
        end
      end
      raise build_errors.first if candidates.empty?
      surface_reports = candidates.to_h do |candidate|
        # Each candidate stores the derived Insert Gable geometry calculated
        # during its own build.  Validate against that candidate state, not the
        # pre-build editor hash (which intentionally contains no derived
        # records).  Otherwise changing an insert pitch is falsely reported as
        # missing roof area even when the envelope is complete.
        candidate_parameters = JSON.parse(candidate.get_attribute(D, 'compound_parameters_json'))
        report = roof_surface_area_report(candidate, candidate_parameters)
        if candidate_parameters['stepped_abutment_layout']
          report[:backfall_edges] = stepped_abutment_backfall_edges(candidate, candidate_parameters)
          has_split = candidate.entities.grep(Sketchup::Group).any? do |part|
            part.get_attribute(D, 'role') == 'stepped_abutment_flashing'
          end
          if has_split && (box_gutter_edge = balcony_box_gutter_edge(candidate_parameters))
            report[:backfall_edges].delete(box_gutter_edge)
          end
        end
        candidate.set_attribute(D, 'roof_surface_expected_mm2', report[:expected_mm2])
        candidate.set_attribute(D, 'roof_surface_actual_mm2', report[:actual_mm2])
        candidate.set_attribute(D, 'roof_surface_missing_mm2', report[:missing_mm2])
        candidate.set_attribute(D, 'roof_surface_complete', report[:passed])
        [candidate, report]
      end
      geometry_eligible = candidates.select do |candidate|
        framing = candidate.entities.grep(Sketchup::Group).find do |group|
          group.get_attribute(D, 'role') == 'roof_framing'
        end
        surface_reports.fetch(candidate)[:passed] &&
          (!framing || framing.get_attribute(D, 'coverage_passed') != false)
      end
      reference_backfall = []
      drainage_reference ||= eave_drainage_reference
      if drainage_reference
        reference_parameters = JSON.parse(drainage_reference.get_attribute(D, 'compound_parameters_json'))
        reference_backfall = stepped_abutment_backfall_edges(drainage_reference, reference_parameters)
      end
      eligible = geometry_eligible.select do |candidate|
        remaining = Array(surface_reports.fetch(candidate)[:backfall_edges]) - accepted_backfall
        next true if remaining.empty?
        next false unless drainage_reference && (remaining - reference_backfall).empty?

        if eave_drainage_reference
          reference_signature = RoofEaveLengths.wall_drainage_signature(drainage_reference, reference_parameters.merge('abutment_edges' => remaining))
          candidate_parameters = JSON.parse(candidate.get_attribute(D, 'compound_parameters_json'))
          reference_signature && reference_signature == RoofEaveLengths.wall_drainage_signature(candidate, candidate_parameters.merge('abutment_edges' => remaining))
        else
          roof_network_signature(candidate) == roof_network_signature(drainage_reference) &&
            roof_sheet_geometry_signature(candidate) == roof_sheet_geometry_signature(drainage_reference)
        end
      end
      if eligible.empty?
        unless geometry_eligible.empty?
          reports = geometry_eligible.map { |candidate| surface_reports.fetch(candidate) }
          drainage = reports.min_by { |report| [report.fetch(:backfall_edges).length, report.fetch(:missing_mm2).abs] }
          edges = drainage.fetch(:backfall_edges).map { |index| index + 1 }
          model.entities.erase_entities(candidates.select(&:valid?))
          raise "Roof drainage detail required at abutment edges #{edges.join(', ')}. The current roof layout sends water toward the wall. Revise the junction or specify a separate drainage outlet."
        end

        smallest_report = surface_reports.values.min_by { |report| report[:missing_mm2].abs }
        smallest_surface_miss = smallest_report && smallest_report[:missing_mm2].abs
        largest_gap = candidates.filter_map do |candidate|
          framing = candidate.entities.grep(Sketchup::Group).find do |group|
            group.get_attribute(D, 'role') == 'roof_framing'
          end
          framing&.get_attribute(D, 'coverage_max_gap_mm')
        end.max
        fit_notes = candidates.filter_map do |candidate|
          framing = candidate.entities.grep(Sketchup::Group).find { |item| item.get_attribute(D, 'role') == 'roof_framing' }
          note = CompoundRoofFraming.fit_summary(framing) if framing
          note unless note.to_s.empty?
        end.uniq
        model.entities.erase_entities(candidates.select(&:valid?))
        detail = fit_notes
        backfall = surface_reports.values.flat_map { |report| Array(report[:backfall_edges]) }.uniq.sort
        detail << "roof falls toward stepped abutment edges #{backfall.map { |index| index + 1 }.join(', ')}" unless backfall.empty?
        detail << "smallest roof-surface error #{MeasurementUnits.format_area_m2(smallest_surface_miss / 1_000_000.0)} (#{smallest_surface_miss.round(1)} mm²; allowed #{smallest_report[:tolerance_mm2]} mm²)" if smallest_surface_miss
        detail << "#{smallest_report[:internal_open_edges]} internal open roof edges" if smallest_report && smallest_report[:internal_open_edges].to_i.positive?
        detail << "largest framing gap #{MeasurementUnits.format_length_mm(largest_gap)}" if largest_gap
        raise "Roof generation validation failed in all #{effective_attempts} attempts#{detail.empty? ? '' : "; #{detail.join(', ')}"}"
      end

      winner = nil
      until eligible.empty?
        grouped = eligible.group_by { |candidate| roof_network_signature(candidate) }
        repeated = grouped.values.select { |items| items.length >= 2 }
        repeated = grouped.values if repeated.empty?
        winning_set = repeated.min_by do |items|
          network = JSON.parse(items.first.get_attribute(D, 'roof_network_json'))
          internal_count = %w[ridge hip valley].sum { |role| Array(network[role]).length }
          [internal_count, -items.length, items.first.entities.grep(Sketchup::Face).length]
        end
        winner = winning_set.min_by do |candidate|
          report = surface_reports.fetch(candidate)
          [report[:missing_mm2].abs, candidate.entities.grep(Sketchup::Face).length]
        end
        begin
          context = detail_contexts.fetch(winner)
          build_finish_details(model, winner, context.fetch(:parameters), context.fetch(:network))
          break
        rescue StandardError => error
          raise if error.is_a?(CompoundRoofDetails::CappingRecoveryError)
          build_errors << error
          model.entities.erase_entities([winner]) if winner.valid?
          candidates.delete(winner)
          eligible.delete(winner)
          winner = nil
        end
      end
      unless winner
        model.entities.erase_entities(candidates.select(&:valid?))
        raise build_errors.last
      end
      model.entities.erase_entities(candidates.reject { |candidate| candidate == winner })
      winner.set_attribute(D, 'stability_attempts', effective_attempts)
      winner.set_attribute(D, 'stability_matching_attempts', winning_set.length)
      winner.set_attribute(D, 'stability_coverage_pass_count', eligible.length)
      winner
    end

    # A complete equal-pitch roof has a fixed sloping surface area: its plan
    # area divided by cos(pitch). This catches a missing triangle even when the
    # remaining roof network and framing are otherwise valid.
    def build_insert_gables(model, roof, parameters, perimeter, inactive_edges, base_z_mm, tan_main, network)
      inserts = Array(parameters['insert_gables'])
      # This collection is derived on every rebuild.  In particular, removing
      # the final insert must not leave the previous ridge/valley records in a
      # copied parameter hash and ask the detail pass to cap geometry which no
      # longer exists.
      parameters['resolved_insert_gables'] = []
      if inserts.empty?
        loose_edges = roof.entities.grep(Sketchup::Edge).select { |edge| edge.faces.empty? }
        roof.entities.erase_entities(loose_edges) unless loose_edges.empty?
        return network
      end
      result = network.transform_values { |segments| Array(segments).map(&:dup) }
      resolved = []
      roof_material = RoofDetails.material_for(model,parameters,'roof','SB Roof covering',default_roof_material_id)
      sheet_tag = model.layers['SB_ROOFS'] || model.layers.add('SB_ROOFS')
      inserts.each_with_index do |insert, index|
        first_xy = Array(insert.fetch('first_xy_mm')).map { |value| Float(value) }
        second_xy = Array(insert.fetch('second_xy_mm')).map { |value| Float(value) }
        upslope = Array(insert.fetch('upslope_xy')).map { |value| Float(value) }
        up_length = Math.sqrt(upslope[0]**2 + upslope[1]**2)
        raise "Insert gable #{index + 1} has no usable upslope direction" if up_length <= 0.001
        upslope.map! { |value| value / up_length }
        width = Math.sqrt((second_xy[0] - first_xy[0])**2 + (second_xy[1] - first_xy[1])**2)
        raise "Insert gable #{index + 1} must be at least 600mm wide" if width < 600.0
        baseline_points = [first_xy, second_xy].map do |xy|
          Geom::Point3d.new(xy[0].mm, xy[1].mm, base_z_mm.mm)
        end
        unless baseline_points.all? do |point|
          point_in_polygon_mm?(point, perimeter) || point_on_polygon_boundary_mm?(point, perimeter)
        end
          raise "Insert gable #{index + 1} baseline extends beyond the host roof; shorten it or reposition it"
        end
        first_z = base_z_mm + roof_height_mm(first_xy[0], first_xy[1], perimeter, inactive_edges) * tan_main
        second_z = base_z_mm + roof_height_mm(second_xy[0], second_xy[1], perimeter, inactive_edges) * tan_main
        raise "Insert gable #{index + 1} baseline must run square across one roof plane" if (first_z - second_z).abs > 5.0
        base_z = (first_z + second_z) / 2.0
        gable_pitch = Float(insert.fetch('pitch_degrees', parameters.fetch('pitch_degrees')))
        raise 'Insert-gable pitch must be between 5 and 60 degrees' unless gable_pitch.between?(5, 60)
        rise = Math.tan(gable_pitch.degrees) * width / 2.0
        runback = rise / tan_main
        midpoint = [(first_xy[0] + second_xy[0]) / 2.0, (first_xy[1] + second_xy[1]) / 2.0]
        back_xy = [midpoint[0] + upslope[0] * runback, midpoint[1] + upslope[1] * runback]
        back_flat = Geom::Point3d.new(back_xy[0].mm, back_xy[1].mm, base_z_mm.mm)
        raise "Insert gable #{index + 1} runs beyond the host roof" unless point_in_polygon_mm?(back_flat, perimeter)
        first = Geom::Point3d.new(first_xy[0].mm, first_xy[1].mm, base_z.mm)
        second = Geom::Point3d.new(second_xy[0].mm, second_xy[1].mm, base_z.mm)
        apex = Geom::Point3d.new(midpoint[0].mm, midpoint[1].mm, (base_z + rise).mm)
        back = Geom::Point3d.new(back_xy[0].mm, back_xy[1].mm, (base_z + rise).mm)
        # An insert started at the outside eave is a flush cross-gable end:
        # its baseline replaces that part of the eaves fascia and gutter.  An
        # insert started upslope remains a true roof insert and leaves the
        # roof/eaves below it intact.
        front_eave_edge_index = perimeter.each_index.find do |edge_index|
          next false if inactive_edges.include?(edge_index)
          edge_first = perimeter[edge_index]
          edge_second = perimeter[(edge_index + 1) % perimeter.length]
          edge_dx = edge_second.x.to_mm - edge_first.x.to_mm
          edge_dy = edge_second.y.to_mm - edge_first.y.to_mm
          edge_length = Math.sqrt(edge_dx**2 + edge_dy**2)
          next false if edge_length <= TOLERANCE_MM
          baseline_dx = second_xy[0] - first_xy[0]
          baseline_dy = second_xy[1] - first_xy[1]
          baseline_length = Math.sqrt(baseline_dx**2 + baseline_dy**2)
          next false if baseline_length <= TOLERANCE_MM
          parallel = ((edge_dx * baseline_dx + edge_dy * baseline_dy) / (edge_length * baseline_length)).abs
          next false if parallel < 0.999
          distance_to_segment = lambda do |xy|
            fraction = ((xy[0] - edge_first.x.to_mm) * edge_dx + (xy[1] - edge_first.y.to_mm) * edge_dy) / (edge_length**2)
            fraction = [[fraction, 0.0].max, 1.0].min
            projected_x = edge_first.x.to_mm + edge_dx * fraction
            projected_y = edge_first.y.to_mm + edge_dy * fraction
            Math.sqrt((xy[0] - projected_x)**2 + (xy[1] - projected_y)**2)
          end
          distance_to_segment.call(first_xy) <= 25.0 && distance_to_segment.call(second_xy) <= 25.0
        end
        eave_first = nil
        eave_second = nil
        if front_eave_edge_index
          edge_first = perimeter[front_eave_edge_index]
          edge_second = perimeter[(front_eave_edge_index + 1) % perimeter.length]
          edge_dx = edge_second.x.to_mm - edge_first.x.to_mm
          edge_dy = edge_second.y.to_mm - edge_first.y.to_mm
          edge_length_sq = edge_dx**2 + edge_dy**2
          snap_to_eave = lambda do |xy|
            fraction = ((xy[0] - edge_first.x.to_mm) * edge_dx + (xy[1] - edge_first.y.to_mm) * edge_dy) / edge_length_sq
            fraction = [[fraction, 0.0].max, 1.0].min
            edge_length = Math.sqrt(edge_length_sq)
            fraction = 0.0 if fraction * edge_length <= 25.0
            fraction = 1.0 if (1.0 - fraction) * edge_length <= 25.0
            [edge_first.x.to_mm + edge_dx * fraction, edge_first.y.to_mm + edge_dy * fraction]
          end
          snapped_first = snap_to_eave.call(first_xy)
          snapped_second = snap_to_eave.call(second_xy)
          # A pick within the eave tolerance represents the eave itself, not a
          # separate insert a few millimetres upslope.  Rebuild the complete
          # insert from the snapped baseline so roof sheets, blanket, battens
          # and the host cutout all share the same exact termination.
          first_xy = snapped_first
          second_xy = snapped_second
          width = Math.sqrt((second_xy[0] - first_xy[0])**2 + (second_xy[1] - first_xy[1])**2)
          rise = Math.tan(gable_pitch.degrees) * width / 2.0
          runback = rise / tan_main
          midpoint = [(first_xy[0] + second_xy[0]) / 2.0, (first_xy[1] + second_xy[1]) / 2.0]
          back_xy = [midpoint[0] + upslope[0] * runback, midpoint[1] + upslope[1] * runback]
          back_flat = Geom::Point3d.new(back_xy[0].mm, back_xy[1].mm, base_z_mm.mm)
          raise "Insert gable #{index + 1} runs beyond the host roof" unless point_in_polygon_mm?(back_flat, perimeter)
          base_z = base_z_mm
          first = Geom::Point3d.new(first_xy[0].mm, first_xy[1].mm, base_z.mm)
          second = Geom::Point3d.new(second_xy[0].mm, second_xy[1].mm, base_z.mm)
          apex = Geom::Point3d.new(midpoint[0].mm, midpoint[1].mm, (base_z + rise).mm)
          back = Geom::Point3d.new(back_xy[0].mm, back_xy[1].mm, (base_z + rise).mm)
          eave_first = [first_xy[0], first_xy[1], base_z_mm]
          eave_second = [second_xy[0], second_xy[1], base_z_mm]
        end
        cut_host_roof_for_insert(roof, first, second, back, front_eave: !front_eave_edge_index.nil?)
        faces = [roof.entities.add_face(first, apex, back), roof.entities.add_face(apex, second, back)]
        raise "Insert gable #{index + 1} roof planes could not be created" if faces.any?(&:nil?)
        faces.each do |face|
          face.reverse! if face.normal.z.negative?
          face.material = roof_material
          face.back_material = roof_material
          face.layer = sheet_tag
          face.set_attribute(D, 'role', 'insert_gable_sheet')
          face.set_attribute(D, 'insert_gable_index', index)
          face.edges.each { |edge| edge.layer = sheet_tag }
        end
        material_id = insert['material_id'] || parameters['gable_cladding_id']
        cladding = gable_finish_material(model,parameters,material_id,Geom.linear_combination(0.5,first,0.5,second),insert['colour_hex'])
        panel = roof.entities.add_group
        panel.name = "Insert gable #{index + 1} cladding"
        panel.layer = model.layers['SB_ROOF_GABLE_CLADDING'] || model.layers.add('SB_ROOF_GABLE_CLADDING')
        setback = Float(insert.fetch('cladding_setback_mm', 200.0))
        raise 'Insert-gable cladding setback must be between 0 and 2000mm' unless setback.between?(0, 2000)
        setback_vector = Geom::Vector3d.new(upslope[0], upslope[1], 0)
        panel_first = first
        panel_second = second
        if front_eave_edge_index
          # With no host roof continuing below a front-eave insert, the gable
          # cladding closes the complete gable end to the porch-ceiling
          # support line. The set-down truss is trimmed inside the panel ends
          # independently; its chord underside does not redefine this face.
          bottom_z = Float(parameters.fetch('front_insert_ceiling_level_mm',
            base_z_mm - Float(parameters.fetch('fascia_depth_mm', 180.0))))
          panel_first = Geom::Point3d.new(first.x, first.y, bottom_z.mm)
          panel_second = Geom::Point3d.new(second.x, second.y, bottom_z.mm)
        end
        panel_points = [panel_first, panel_second, apex].map do |point|
          point.offset(setback_vector, setback.mm)
        end
        panel_face = panel.entities.add_face(panel_points)
        raise "Insert gable #{index + 1} cladding could not be created" unless panel_face
        panel_face.pushpull(15.mm)
        panel.entities.grep(Sketchup::Face).each { |face| face.material = cladding; face.back_material = cladding }
        panel.set_attribute(D, 'role', 'insert_gable_cladding')
        panel.set_attribute(D, 'insert_gable_index', index)
        panel.set_attribute(D, 'setback_mm', setback)
        panel.set_attribute(D, 'material_id', cladding.get_attribute(D,'library_material_id') || material_id)
        panel.set_attribute(D, 'finish_source', material_id && material_id!='match_wall' ? 'library' : 'wall')
        coordinates = ->(a, b) { [a, b].map { |point| [point.x.to_mm, point.y.to_mm, point.z.to_mm] } }
        result['gable'] << coordinates.call(first, second)
        result['ridge'] << coordinates.call(apex, back)
        result['valley'] << coordinates.call(first, back)
        result['valley'] << coordinates.call(second, back)
        resolved << {
          'first' => coordinates.call(first, first).first, 'second' => coordinates.call(second, second).first,
          'apex' => coordinates.call(apex, apex).first, 'back' => coordinates.call(back, back).first,
          'width_mm' => width, 'runback_mm' => runback, 'pitch_degrees' => gable_pitch,
          'cladding_setback_mm' => setback,
          'termination' => front_eave_edge_index.nil? ? 'roof_insert' : 'front_eave',
          'front_eave_edge_index' => front_eave_edge_index,
          'eave_first' => eave_first, 'eave_second' => eave_second
        }
      end
      # Intersecting the host sheet with an insert boundary can leave the
      # temporary baseline as a visible, untagged loose edge.  It is only a
      # cutting aid: remove every edge with no supporting face, then restore
      # the standard roof-sheet tag to the retained cut boundaries.
      loose_edges = roof.entities.grep(Sketchup::Edge).select { |edge| edge.faces.empty? }
      roof.entities.erase_entities(loose_edges) unless loose_edges.empty?
      roof.entities.grep(Sketchup::Edge).each do |edge|
        edge.layer = sheet_tag
        next unless edge.faces.length == 2
        next unless edge.faces[0].normal.dot(edge.faces[1].normal) > 0.999_999
        edge.soft = true
        edge.smooth = true
      end
      parameters['resolved_insert_gables'] = resolved
      result
    end

    def cut_host_roof_for_insert(roof, first, second, back, front_eave: false)
      host_plane_face = roof.entities.grep(Sketchup::Face).min_by do |face|
        [first, second, back].sum { |point| point.distance_to_plane(face.plane).to_mm.abs }
      end
      if host_plane_face
        distances = [first, second, back].map { |point| point.distance_to_plane(host_plane_face.plane).to_mm.abs }
        if distances.max <= 5.0
          first.set!(first.project_to_plane(host_plane_face.plane))
          second.set!(second.project_to_plane(host_plane_face.plane))
          back.set!(back.project_to_plane(host_plane_face.plane))
        end
      end
      triangle = [first, second, back]
      plane = Geom.fit_plane_to_points(triangle)
      triangle_bounds = [triangle.map(&:x).min, triangle.map(&:x).max,
        triangle.map(&:y).min, triangle.map(&:y).max]
      targets = roof.entities.grep(Sketchup::Face).select do |face|
        next false unless face.layer&.name == 'SB_ROOFS'
        vertices = face.vertices.map(&:position)
        next false unless vertices.all? { |point| point.distance_to_plane(plane).to_mm <= 1.0 }
        xs = vertices.map(&:x)
        ys = vertices.map(&:y)
        xs.max >= triangle_bounds[0] && xs.min <= triangle_bounds[1] &&
          ys.max >= triangle_bounds[2] && ys.min <= triangle_bounds[3]
      end
      raise 'Insert Gable could not cut its opening from the host roof' if targets.empty?

      # Coplanar SketchUp intersection is not a reliable planar Boolean.  On a
      # wide insert it can leave concave host cells straddling the cut: deleting
      # by centroid removes too much sheet, while deleting only all-in cells
      # leaves an overlap.  Triangulate just the affected host cells and clip
      # every triangle exactly against the insert footprint before rebuilding.
      replacements = []
      original_area = 0.0
      kept_area = 0.0
      targets.each do |face|
        mesh = face.mesh(0)
        mesh.polygons.each do |indices|
          points = indices.map { |index| mesh.point_at(index.abs) }
          next if points.length < 3
          (1...(points.length - 1)).each do |offset|
            cell = [points[0], points[offset], points[offset + 1]]
            cell_area = polygon_area_mm2(cell)
            next if cell_area <= 0.001
            original_area += cell_area
            subtract_plan_triangle(cell, triangle).each do |piece|
              area = polygon_area_mm2(piece)
              next if area <= 0.001
              kept_area += area
              replacements << [piece, face.material, face.back_material, face.layer]
            end
          end
        end
      end
      removed_area = original_area - kept_area
      required_area = polygon_area_mm2(triangle)
      area_tolerance = [required_area * 0.0001, 10.0].max
      if (removed_area - required_area).abs > area_tolerance
        raise "Insert Gable opening crosses outside its host roof by #{MeasurementUnits.format_area_m2((required_area - removed_area).abs / 1_000_000.0)}"
      end

      host_normal = host_plane_face&.normal&.clone
      roof.entities.erase_entities(targets)
      replacements.each do |points, material, back_material, layer|
        points = clean_plan_polygon(points)
        next if points.length < 3 || polygon_area_mm2(points) <= 0.001
        face = roof.entities.add_face(points)
        raise 'Insert Gable could not rebuild the clipped host roof' unless face
        face.reverse! if host_normal && face.normal.dot(host_normal).negative?
        face.material = material
        face.back_material = back_material
        face.layer = layer
        face.edges.each { |edge| edge.layer = layer }
      end
    end

    def subtract_plan_triangle(subject, triangle)
      orientation = plan_signed_area(triangle).negative? ? -1.0 : 1.0
      pending = [subject]
      kept = []
      triangle.each_index do |index|
        first = triangle[index]
        second = triangle[(index + 1) % triangle.length]
        next_pending = []
        pending.each do |polygon|
          inside = clip_plan_half_plane(polygon, first, second, orientation)
          outside = clip_plan_half_plane(polygon, first, second, -orientation)
          next_pending << inside if inside.length >= 3
          kept << outside if outside.length >= 3
        end
        pending = next_pending
        break if pending.empty?
      end
      kept
    end

    def clip_plan_half_plane(points, first, second, orientation)
      signed = lambda do |point|
        orientation * ((second.x - first.x) * (point.y - first.y) -
          (second.y - first.y) * (point.x - first.x))
      end
      result = []
      previous = points.last
      previous_value = signed.call(previous)
      previous_inside = previous_value >= -1.0e-9
      points.each do |current|
        current_value = signed.call(current)
        current_inside = current_value >= -1.0e-9
        if current_inside != previous_inside
          denominator = previous_value - current_value
          unless denominator.abs <= 1.0e-12
            fraction = previous_value / denominator
            result << Geom.linear_combination(1.0 - fraction, previous, fraction, current)
          end
        end
        result << current if current_inside
        previous = current
        previous_value = current_value
        previous_inside = current_inside
      end
      clean_plan_polygon(result)
    end

    def clean_plan_polygon(points)
      # Keep distinct short clipping edges; only collapse numerical duplicates.
      duplicate_mm = 1.0e-6
      cleaned = []
      points.each do |point|
        next if cleaned.last && cleaned.last.distance(point).to_mm <= duplicate_mm
        # Half-plane clipping can return the same intersection corner twice
        # non-consecutively when the host face and insert edge meet exactly.
        # SketchUp rejects that otherwise-valid loop as "Duplicate points in
        # array", so collapse every repeated corner before rebuilding it.
        next if cleaned.any? { |existing| existing.distance(point).to_mm <= duplicate_mm }
        cleaned << point
      end
      cleaned.pop if cleaned.length > 1 && cleaned.first.distance(cleaned.last).to_mm <= duplicate_mm
      cleaned
    end

    def plan_signed_area(points)
      points.each_with_index.sum do |first, index|
        second = points[(index + 1) % points.length]
        first.x * second.y - second.x * first.y
      end / 2.0
    end

    def polygon_area_mm2(points)
      return 0.0 if points.length < 3
      origin = points.first
      area_in2 = (1...(points.length - 1)).sum do |index|
        (points[index] - origin).cross(points[index + 1] - origin).length / 2.0
      end
      area_in2 * 25.4 * 25.4
    end

    def point_in_triangle_plan_mm?(point, triangle)
      coordinates = triangle.map { |item| [item.x.to_mm, item.y.to_mm] }
      sample = [point.x.to_mm, point.y.to_mm]
      signed = coordinates.each_index.map do |index|
        first = coordinates[index]
        second = coordinates[(index + 1) % 3]
        (sample[0] - second[0]) * (first[1] - second[1]) -
          (first[0] - second[0]) * (sample[1] - second[1])
      end
      signed.all? { |value| value >= -TOLERANCE_MM } || signed.all? { |value| value <= TOLERANCE_MM }
    end

    # A specified box gutter addresses runoff on its exact balcony cut only.
    # Match the saved segment geometrically so a footprint edit cannot transfer
    # the detail to a wall or a different return.
    def balcony_box_gutter_edge(parameters)
      segment = parameters['balcony_box_gutter_segment_mm']
      return unless segment.is_a?(Array) && segment.length == 2 &&
                    segment.all? { |v| v.is_a?(Array) && v.length == 2 && v.all? { |n| n.is_a?(Numeric) && n.finite? } }

      perimeter = parameters.fetch('perimeter_mm')
      cuts = parameters.dig('stepped_abutment_layout', 'cuts')
      return unless cuts && cuts.any? do |box|
        corners = FloorOutline.rect(box)
        corners.each_with_index.any? do |a, i|
          b = corners[(i + 1) % corners.length]
          segment.all? { |point| FloorOutline.on_segment?(a, b, point) }
        end
      end

      Array(parameters['abutment_edges']).find do |i|
        next false unless Array(parameters.dig('abutment_wall_pids', i.to_s)).empty?
        a, b = perimeter.values_at(i, (i + 1) % perimeter.length).map { |v| v.take(2) }
        [segment, segment.reverse].any? do |first, last|
          Math.hypot(a[0] - first[0], a[1] - first[1]) <= TOLERANCE_MM &&
            Math.hypot(b[0] - last[0], b[1] - last[1]) <= TOLERANCE_MM
        end
      end
    end

    def stepped_abutment_backfall_edges(group, parameters)
      perimeter = parameters.fetch('perimeter_mm')
      boundary = perimeter.map { |x, y, _| Geom::Point3d.new(x.mm, y.mm, 0) }
      winding = signed_area_mm2(boundary).negative? ? -1 : 1
      abutments = Array(parameters['abutment_edges'])
      gables = Array(parameters['gable_edges'])
      square_end = parameters['square_exposed_balcony_end']
      square_edges = square_end&.key?('prior_points') ? square_end.fetch('finish_edges') : []
      tolerance = TOLERANCE_MM.mm
      group.entities.grep(Sketchup::Edge).flat_map do |edge|
        a, b = [edge.start.position, edge.end.position]
        if edge.faces.length == 2
          low, high = [a, b].sort_by(&:z)
          next [] if high.z - low.z <= tolerance

          # A pitched valley can terminate at a wall even when neither face shares a wall edge.
          contacts = boundary.each_index.select do |index|
            point_on_segment_mm?(low, boundary[index], boundary[(index + 1) % boundary.length])
          end
          walls = contacts & abutments
          next [] if walls.empty? || !(contacts - abutments - gables).empty?
          next roof_edge_role(edge) == 'valley' ? walls : []
        end
        next [] unless edge.faces.length == 1

        normal = edge.faces.first.normal
        next [] if normal.z.abs < 1.0e-9

        abutments.select do |index|
          first, last = boundary[index], boundary[(index + 1) % boundary.length]
          dx, dy = last.x - first.x, last.y - first.y
          length = Math.hypot(dx, dy)
          next false if length.zero?

          next false unless [a, b].all? do |point|
            ((point.x - first.x) * dy - (point.y - first.y) * dx).abs <= tolerance * length
          end
          from, to = [a, b].map do |point|
            ((point.x - first.x) * dx + (point.y - first.y) * dy) / length
          end.minmax
          next false unless [to, length].min - [from, 0].max > tolerance

          # Positive inward rise sends runoff toward the wall.
          inward_rise = winding * (normal.x * dy - normal.y * dx) / (length * normal.z)
          # Ridge reconstruction rounds vertices to 0.001 mm. At a short
          # exposed sheet edge that can register a nominally parallel fall.
          threshold = square_edges.include?(index) && (b - a).length <= 10.mm ? 2.0e-4 : 1.0e-4
          inward_rise > threshold
        end
      end.uniq.sort
    end

    def roof_surface_area_report(group, parameters)
      perimeter = parameters.fetch('perimeter_mm')
      plan_twice = perimeter.each_with_index.sum do |first, index|
        second = perimeter[(index + 1) % perimeter.length]
        Float(first[0]) * Float(second[1]) - Float(second[0]) * Float(first[1])
      end.abs
      plan_mm2 = plan_twice / 2.0
      main_pitch = Float(parameters.fetch('pitch_degrees'))
      expected_mm2 = plan_mm2 / Math.cos(main_pitch.degrees)
      Array(parameters['resolved_insert_gables']).each do |insert|
        insert_plan_mm2 = Float(insert.fetch('width_mm')) * Float(insert.fetch('runback_mm')) / 2.0
        insert_pitch = Float(insert.fetch('pitch_degrees', main_pitch))
        expected_mm2 += insert_plan_mm2 / Math.cos(insert_pitch.degrees) -
          insert_plan_mm2 / Math.cos(main_pitch.degrees)
      end
      actual_mm2 = group.entities.grep(Sketchup::Face).sum { |face| face.area * 25.4 * 25.4 }
      missing_mm2 = expected_mm2 - actual_mm2
      # This is a closed equal-pitch surface, so numerical drift is tiny. A
      # percentage tolerance hid millimetre-scale sliver faces that were very
      # visible in SketchUp even though their total area looked insignificant.
      tolerance_mm2 = [expected_mm2 * 0.000005, 100.0].max
      boundary = perimeter.map { |xyz| Geom::Point3d.new(Float(xyz[0]).mm, Float(xyz[1]).mm, 0) }
      flashing_edges = group.entities.grep(Sketchup::Group).flat_map do |item|
        next [] unless item.get_attribute(D, 'role') == 'stepped_abutment_flashing'

        item.entities.grep(Sketchup::Edge).filter_map do |edge|
          next unless edge.faces.length == 1

          [edge.start, edge.end].map { |vertex| vertex.position.transform(item.transformation) }
        end
      end
      exposed_edges = group.entities.grep(Sketchup::Edge).select { |edge| edge.faces.length == 1 }
      insert_boundaries = insert_sheet_boundaries(group, parameters, exposed_edges)
      internal_open_edges = exposed_edges.count do |edge|
        next false if segments_cover_sheet_edge?(edge, flashing_edges)
        next false if insert_boundaries.include?(edge)

        midpoint = edge.bounds.center
        !point_on_polygon_boundary_mm?(Geom::Point3d.new(midpoint.x, midpoint.y, 0), boundary)
      end
      {
        expected_mm2: expected_mm2.round(1),
        actual_mm2: actual_mm2.round(1),
        missing_mm2: missing_mm2.round(1),
        tolerance_mm2: tolerance_mm2.round(1),
        internal_open_edges: internal_open_edges,
        passed: missing_mm2.abs <= tolerance_mm2 && internal_open_edges.zero?
      }
    end

    def insert_sheet_boundaries(roof, parameters, open_edges)
      accepted = []
      Array(parameters['resolved_insert_gables']).each_with_index do |insert, index|
        first, second, apex, back = %w[first second apex back].map do |key|
          Geom::Point3d.new(*insert.fetch(key).map(&:mm))
        end
        belongs_to_insert = lambda do |edge|
          face = edge.faces.first
          face.get_attribute(D, 'role') == 'insert_gable_sheet' && face.get_attribute(D, 'insert_gable_index') == index
        end
        inserted, host = open_edges.partition(&belongs_to_insert)
        [[first, back], [second, back]].each do |valley|
          host_runs = host.select { |edge| segments_cover_sheet_edge?(edge, [valley]) }
          insert_runs = inserted.select { |edge| segments_cover_sheet_edge?(edge, [valley]) }
          host_spans = host_runs.map { |edge| edge.vertices.map(&:position) }
          insert_spans = insert_runs.map { |edge| edge.vertices.map(&:position) }
          accepted.concat(host_runs.select { |edge| segments_cover_sheet_edge?(edge, insert_spans) })
          accepted.concat(insert_runs.select { |edge| segments_cover_sheet_edge?(edge, host_spans) })
        end
        has_panel = roof.entities.grep(Sketchup::Group).any? do |part|
          part.get_attribute(D, 'role') == 'insert_gable_cladding' &&
            part.get_attribute(D, 'insert_gable_index') == index && RoofTrussBlocks.insert_cladding_complete?(part,D)
        end
        next unless has_panel

        accepted.concat(inserted.select { |edge| segments_cover_sheet_edge?(edge, [[first, apex], [apex, second]]) })
        if insert['termination'] == 'roof_insert'
          accepted.concat(host.select { |edge| segments_cover_sheet_edge?(edge, [[first, second]]) })
        end
      end
      accepted
    end

    def segments_cover_sheet_edge?(edge, boundary_segments)
      start = edge.start.position
      vector = edge.end.position - start
      length = vector.length
      return false if length.zero?

      direction = vector.normalize
      tolerance = TOLERANCE_MM.mm
      spans = boundary_segments.filter_map do |first, last|
        offsets = [first - start, last - start]
        next unless offsets.all? { |offset| offset.cross(direction).length <= tolerance }

        offsets.map { |offset| offset.dot(direction) }.minmax
      end
      covered = 0.0
      spans.sort.each do |from, to|
        break if from > covered + tolerance

        covered = [covered, to].max
        return true if covered >= length - tolerance
      end
      false
    end

    def roof_sheet_geometry_signature(group)
      group.entities.grep(Sketchup::Face).map do |face|
        face.loops.map do |loop|
          loop.vertices.map { |vertex| vertex.position.to_a.map { |value| value.to_mm.round(2) } }.sort
        end.sort
      end.sort
    end

    def roof_network_signature(group)
      network = JSON.parse(group.get_attribute(D, 'roof_network_json'))
      network.keys.sort.map do |role|
        segments = network[role].map do |points|
          rounded = points.map { |point| point.map { |value| value.round(1) } }.sort
          rounded
        end.sort
        [role, segments]
      end.to_json
    end

    # Store one clean, merged roof skeleton for every downstream builder.
    # This keeps gutters, cappings and either framing method tied to the same
    # tested envelope rather than asking each feature to recalculate the roof.
    def roof_network(group, perimeter_points = nil, selected_gable_edges = nil, selected_abutment_edges = nil, welded_ridge: false)
      if perimeter_points.nil?
        stored = group.get_attribute(D, 'roof_network_json')
        return JSON.parse(stored) if stored
      end
      stored_parameters = nil
      perimeter = perimeter_points || begin
        stored_parameters = JSON.parse(group.get_attribute(D, 'compound_parameters_json'))
        stored_parameters.fetch('perimeter_mm').map do |xyz|
          Geom::Point3d.new(Float(xyz[0]).mm, Float(xyz[1]).mm, Float(xyz[2]).mm)
        end
      end
      gable_edges = Array(selected_gable_edges || stored_parameters&.fetch('gable_edges', [])).map(&:to_i)
      abutment_edges = Array(selected_abutment_edges || stored_parameters&.fetch('abutment_edges', [])).map(&:to_i)
      inactive_edges = (gable_edges + abutment_edges).uniq
      segments = perimeter.each_with_index.map do |point, index|
        following = perimeter[(index + 1) % perimeter.length]
        {
          'role' => if gable_edges.include?(index)
            'gable'
          elsif abutment_edges.include?(index)
            'abutment'
          else
            'eave'
          end,
          'points_mm' => [[point.x.to_mm, point.y.to_mm, point.z.to_mm],
            [following.x.to_mm, following.y.to_mm, following.z.to_mm]]
        }
      end
      if perimeter.instance_variable_get(:@roof_distance_offsets_mm)
        segments = perimeter.each_with_index.flat_map do |first,index|
          second=perimeter[(index+1)%perimeter.length]
          role=gable_edges.include?(index) ? 'gable' : (abutment_edges.include?(index) ? 'abutment' : 'eave')
          if role=='gable'
            # Framing expects one full-width baseline; the two rakes are surface edges.
            tangent=perimeter.instance_variable_get(:@roof_tangent)
            raise 'Weighted gable baseline requires its roof pitch' unless tangent
            baseline=[first,second].map do |point|
              z=perimeter.first.z.to_mm+roof_height_mm(point.x.to_mm,point.y.to_mm,perimeter,inactive_edges)*tangent
              [point.x.to_mm,point.y.to_mm,z]
            end
            next [{'role'=>role,'points_mm'=>baseline}]
          end
          group.entities.grep(Sketchup::Edge).filter_map do |edge|
            vertices=edge.vertices.map(&:position)
            next unless vertices.all? { |point| point_on_segment_mm?(point,first,second) }
            {'role'=>role,'points_mm'=>vertices.map { |point| [point.x.to_mm,point.y.to_mm,point.z.to_mm] }}
          end
        end
      end
      segments.concat(group.entities.grep(Sketchup::Edge).filter_map do |edge|
        next if edge.soft? || edge.smooth?
        role = roof_edge_role(edge)
        next unless role
        {
          'role' => role,
          'points_mm' => edge.vertices.map do |vertex|
            point = vertex.position
            [point.x.to_mm, point.y.to_mm, point.z.to_mm]
          end
        }
      end)
      merged = merge_collinear_segments(segments, welded_ridge: welded_ridge)
      %w[eave gable abutment ridge hip valley].to_h do |role|
        [role, merged.select { |segment| segment['role'] == role }.map { |segment| segment['points_mm'] }]
      end
    end

    def partition_roof_network(cells, perimeter, gable_edges, abutment_edges, base_z_mm, tan_pitch)
      inactive_edges = (gable_edges + abutment_edges).uniq
      cell_roles = cells.to_h do |cell|
        centre = face_centroid(cell)
        [cell, active_roof_edge_index(centre.x.to_mm, centre.y.to_mm, perimeter, inactive_edges)]
      end
      segments = perimeter.each_with_index.map do |point, index|
        following = perimeter[(index + 1) % perimeter.length]
        {
          'role' => if gable_edges.include?(index)
            'gable'
          elsif abutment_edges.include?(index)
            'abutment'
          else
            'eave'
          end,
          'points_mm' => [[point.x.to_mm, point.y.to_mm, base_z_mm],
            [following.x.to_mm, following.y.to_mm, base_z_mm]]
        }
      end
      cells.flat_map(&:edges).uniq.each do |edge|
        adjacent = edge.faces.select { |face| cell_roles.key?(face) }
        next unless adjacent.length == 2
        next if cell_roles[adjacent[0]] == cell_roles[adjacent[1]]
        flat = edge.vertices.map(&:position)
        raised = flat.map do |point|
          height = roof_height_mm(point.x.to_mm, point.y.to_mm, perimeter, inactive_edges)
          [point.x.to_mm, point.y.to_mm, base_z_mm + height * tan_pitch]
        end
        role = partition_edge_role(raised, adjacent, perimeter, inactive_edges, base_z_mm, tan_pitch)
        segments << {'role' => role, 'points_mm' => raised} if role
      end
      merged = merge_collinear_segments(segments)
      %w[eave gable abutment ridge hip valley].to_h do |role|
        [role, merged.select { |segment| segment['role'] == role }.map { |segment| segment['points_mm'] }]
      end
    end

    def partition_edge_role(points_mm, adjacent_cells, perimeter, gable_edges, base_z_mm, tan_pitch)
      first, second = points_mm
      direction_x = second[0] - first[0]
      direction_y = second[1] - first[1]
      plan_length_squared = direction_x * direction_x + direction_y * direction_y
      return nil if plan_length_squared <= TOLERANCE_MM**2
      offsets = adjacent_cells.map do |cell|
        centre = face_centroid(cell)
        fraction = ((centre.x.to_mm - first[0]) * direction_x +
          (centre.y.to_mm - first[1]) * direction_y) / plan_length_squared
        edge_z = first[2] + (second[2] - first[2]) * fraction
        centre_z = base_z_mm + roof_height_mm(centre.x.to_mm, centre.y.to_mm, perimeter, gable_edges) * tan_pitch
        centre_z - edge_z
      end
      return 'valley' if offsets.all? { |offset| offset > TOLERANCE_MM }
      return nil unless offsets.all? { |offset| offset < -TOLERANCE_MM }
      (second[2] - first[2]).abs <= TOLERANCE_MM ? 'ridge' : 'hip'
    end

    def gable_finish_material(model,parameters,material_id,point,colour=nil)
      if material_id && material_id!='match_wall'
        source=Catalogue.library_material(model,material_id,'SB Gable cladding',[220,220,215])
        return colour ? CladdingColour.material(model,{'profile_name'=>'Cladding - NSW','external_finish_material_id'=>material_id,'cladding_colour_hex'=>colour},source) : source
      end
      candidates=model.entities.grep(Sketchup::Group).select{|wall|Array(parameters['support_wall_pids']).include?(wall.persistent_id)}
      matches=candidates.flat_map do |wall|
        SegmentWalls.path(wall,:outer).each_cons(2).with_index.map do |(a,b),index|
          [SlabStage.point_segment_distance([point.x.to_mm,point.y.to_mm],[a.x.to_mm,a.y.to_mm],[b.x.to_mm,b.y.to_mm]),wall,index]
        end
      end
      match=matches.min_by(&:first)
      if match
        wall_parameters=SegmentWalls.parameters(match[1],match[2])
        wall_parameters=wall_parameters.merge('profile_name'=>'Cladding - NSW','cladding_colour_hex'=>colour) if colour
        source=Catalogue.library_material(model,wall_parameters['external_finish_material_id'],wall_parameters['external_finish_material_name'],[220,220,215])
        return CladdingColour.material(model,wall_parameters,source)
      end
      Catalogue.material(model,'SB Gable cladding — provisional',[220,220,215])
    end

    def gable_cladding_top_profile(first, second, roof_edges, perimeter, inactive_edges, base_z_mm, tan_pitch, setback, bottom_z_mm)
      dx, dy = second.x.to_mm - first.x.to_mm, second.y.to_mm - first.y.to_mm
      length = Math.hypot(dx, dy)
      raise 'Gable cladding needs a nonzero width' if length <= TOLERANCE_MM
      ux, uy = dx / length, dy / length
      nx, ny = -uy, ux
      fractions = [0.0, 1.0]
      roof_edges.flatten(1).each do |point|
        depth = (point.x.to_mm - first.x.to_mm) * nx + (point.y.to_mm - first.y.to_mm) * ny
        next unless depth.between?(setback, setback + 15.0)
        fraction = ((point.x.to_mm - first.x.to_mm) * ux + (point.y.to_mm - first.y.to_mm) * uy) / length
        fractions << fraction if fraction.between?(0.0, 1.0)
      end
      # Intersect both faces of the 15mm panel with the sheet's actual edge
      # network, so a changed setback also retains intervening roof breaks.
      [setback, setback + 15.0].each do |depth|
        roof_edges.each do |a, b|
          da = (a.x.to_mm - first.x.to_mm) * nx + (a.y.to_mm - first.y.to_mm) * ny - depth
          db = (b.x.to_mm - first.x.to_mm) * nx + (b.y.to_mm - first.y.to_mm) * ny - depth
          points = if da.abs <= TOLERANCE_MM && db.abs <= TOLERANCE_MM
            [a, b]
          elsif (da - db).abs > 0.000001 && (da / (da - db)).between?(0.0, 1.0)
            [Geom.linear_combination(1.0 - da / (da - db), a, da / (da - db), b)]
          else
            []
          end
          points.each do |point|
            fraction = ((point.x.to_mm - first.x.to_mm) * ux + (point.y.to_mm - first.y.to_mm) * uy) / length
            fractions << fraction if fraction.between?(0.0, 1.0)
          end
        end
      end
      fractions.sort.uniq { |fraction| fraction.round(8) }.map do |fraction|
        x, y = first.x.to_mm + dx * fraction, first.y.to_mm + dy * fraction
        depths = [setback, setback + 15.0]
        roof_edges.each do |a, b|
          da = (a.x.to_mm - x) * ux + (a.y.to_mm - y) * uy
          db = (b.x.to_mm - x) * ux + (b.y.to_mm - y) * uy
          next unless (da - db).abs > 0.000001 && (da / (da - db)).between?(0.0, 1.0)
          point = Geom.linear_combination(1.0 - da / (da - db), a, da / (da - db), b)
          depth = (point.x.to_mm - x) * nx + (point.y.to_mm - y) * ny
          depths << depth if depth.between?(setback, setback + 15.0)
        end
        roof_z = depths.map do |depth|
          base_z_mm + roof_height_mm(x + nx * depth, y + ny * depth, perimeter, inactive_edges) * tan_pitch
        end.min
        raise 'Gable setback extends beyond usable roof coverage' if roof_z < bottom_z_mm - TOLERANCE_MM
        # Leave 20mm under the sheet; a zero-height eave endpoint closes at the
        # wall datum rather than creating a self-crossed panel below its base.
        z = [roof_z - 20.0, bottom_z_mm].max
        Geom::Point3d.new(x.mm, y.mm, z.mm)
      end
    end

    def build_gable_cladding(model, roof, parameters, perimeter, gable_edges, inactive_edges, base_z_mm, tan_pitch)
      return if gable_edges.empty?
      offsets = parameters.fetch('gable_offsets_mm', {}).transform_keys(&:to_s)
      material_ids = parameters.fetch('gable_material_ids', {}).transform_keys(&:to_s)
      gable_edges.each do |index|
        selected_material_id = material_ids[index.to_s] || parameters['gable_cladding_id']
        midpoint=Geom.linear_combination(0.5,perimeter[index],0.5,perimeter[(index+1)%perimeter.length])
        material = gable_finish_material(model,parameters,selected_material_id,midpoint,parameters.fetch('gable_colour_hexes',{})[index.to_s])
        first = perimeter[index]
        second = perimeter[(index + 1) % perimeter.length]
        direction_x = second.x.to_mm - first.x.to_mm
        direction_y = second.y.to_mm - first.y.to_mm
        length_squared = direction_x * direction_x + direction_y * direction_y
        wall_edge = full_gable_wall_edge(parameters,index)
        if wall_edge
          fractions = wall_edge.map { |point| ((point[0]-first.x.to_mm)*direction_x+(point[1]-first.y.to_mm)*direction_y)/length_squared }.sort
          origin = first
          first = Geom::Point3d.new((origin.x.to_mm+direction_x*fractions[0]).mm,(origin.y.to_mm+direction_y*fractions[0]).mm,origin.z)
          second = Geom::Point3d.new((origin.x.to_mm+direction_x*fractions[1]).mm,(origin.y.to_mm+direction_y*fractions[1]).mm,origin.z)
          direction_x, direction_y = second.x.to_mm-first.x.to_mm,second.y.to_mm-first.y.to_mm
          length_squared = direction_x*direction_x+direction_y*direction_y
        end
        gable_bottom_z_mm = wall_edge ? wall_edge.first[2] : base_z_mm - Float(parameters.fetch('fascia_depth_mm', 180.0)) - parameters.fetch('_layer_surface_lift_mm',0.0)
        setback = Float(offsets.fetch(index.to_s, 200.0))
        raise 'Gable setback must be between 0 and 2000mm' unless setback.finite? && setback.between?(0, 2000)
        roof_edges = roof.entities.grep(Sketchup::Edge).map { |edge| edge.vertices.map(&:position) }
        top = gable_cladding_top_profile(first, second, roof_edges, perimeter, inactive_edges, base_z_mm, tan_pitch, setback, gable_bottom_z_mm)
        panel = roof.entities.add_group
        panel.name = "Gable end #{index + 1} cladding"
        panel.layer = model.layers['SB_ROOF_GABLE_CLADDING'] || model.layers.add('SB_ROOF_GABLE_CLADDING')
        # A full gable closes the wall end down to the top-frame / eaves-
        # lining datum.  The roof springing line is at +base_z_mm+; using it
        # for the panel bottom left an open strip one fascia-depth high.
        bottom = [Geom::Point3d.new(first.x, first.y, gable_bottom_z_mm.mm),
          Geom::Point3d.new(second.x, second.y, gable_bottom_z_mm.mm)]
        edge_length = Math.sqrt(direction_x * direction_x + direction_y * direction_y)
        inward = Geom::Vector3d.new(-direction_y / edge_length, direction_x / edge_length, 0)
        outline = bottom + top.reverse
        outline = outline.each_with_object([]) { |point, list| list << point unless list.last && list.last.distance(point).to_mm <= TOLERANCE_MM }
        outline.pop if outline.length > 2 && outline.first.distance(outline.last).to_mm <= TOLERANCE_MM
        outline.map! { |point| point.offset(inward, setback.mm) } if setback > 0
        face = panel.entities.add_face(outline)
        raise "Gable edge #{index + 1} could not form a closed panel" unless face
        face.reverse! if face.normal.dot(inward) < 0
        face.pushpull(15.mm)
        panel.entities.grep(Sketchup::Face).each { |item| item.material = material; item.back_material = material }
        panel.set_attribute(D, 'role', 'gable_cladding')
        panel.set_attribute(D, 'material_id', material.get_attribute(D,'library_material_id') || selected_material_id)
        panel.set_attribute(D, 'finish_source', selected_material_id && selected_material_id!='match_wall' ? 'library' : 'wall')
        panel.set_attribute(D, 'perimeter_edge_index', index)
        panel.set_attribute(D, 'setback_mm', setback)
      end
    end

    def roof_edge_role(edge)
      return nil unless edge.faces.length == 2

      first, second = edge.vertices.map(&:position)
      direction_x = second.x - first.x
      direction_y = second.y - first.y
      run = Math.hypot(direction_x, direction_y)
      return nil if run.to_mm <= TOLERANCE_MM
      nx, ny = -direction_y / run, direction_x / run

      # Face slope identifies a fold independently of how narrowly it was meshed.
      slopes = edge.faces.map do |face|
        centre = face_centroid(face)
        side = (centre.x - first.x) * nx + (centre.y - first.y) * ny
        normal = face.normal
        next nil if side.abs < 1.0e-10 || normal.z.abs < 1.0e-10
        (-normal.x * nx - normal.y * ny) / normal.z * (side < 0 ? -1 : 1)
      end
      return nil if slopes.any?(&:nil?)
      return 'valley' if slopes.all? { |slope| slope > 1.0e-6 }
      return nil unless slopes.all? { |slope| slope < -1.0e-6 }

      (second.z - first.z).abs / run <= 1.0e-6 ? 'ridge' : 'hip'
    end

    def merge_collinear_segments(segments, welded_ridge: false)
      result = segments.map do |segment|
        {'role' => segment['role'], 'points_mm' => segment['points_mm'].map(&:dup)}
      end
      loop do
        merged = false
        result.each_with_index do |first, first_index|
          ((first_index + 1)...result.length).each do |second_index|
            second = result[second_index]
            next unless first['role'] == second['role']
            endpoints = shared_endpoints(first['points_mm'], second['points_mm'])
            next unless endpoints
            shared, outer_first, outer_second = endpoints
            fold = %w[ridge hip valley].include?(first['role'])
            joined = welded_ridge && fold ?
              welded_fold_continues?(shared, outer_first, outer_second) :
              collinear_opposite?(shared, outer_first, outer_second)
            next unless joined
            first['points_mm'] = [outer_first, outer_second]
            result.delete_at(second_index)
            merged = true
            break
          end
          break if merged
        end
        break unless merged
      end
      result
    end

    def welded_fold_continues?(shared, first, last)
      a, b, c = [first, last, shared].map { |point| Geom::Point3d.new(*point.map(&:mm)) }
      span = b - a
      return false if span.length <= TOLERANCE_MM.mm

      offset = c - a
      # Welding can change a vertex by a fraction of a millimetre.
      # A join that falls within that tolerance is one continuous fold.
      offset.dot(span).positive? && (b - c).dot(span).positive? &&
        offset.cross(span).length / span.length <= TOLERANCE_MM.mm
    end

    def shared_endpoints(first, second)
      first.each_with_index do |point, first_index|
        second.each_with_index do |other, second_index|
          next unless points_close_mm?(point, other)
          return [point, first[1 - first_index], second[1 - second_index]]
        end
      end
      nil
    end

    def points_close_mm?(first, second)
      Math.sqrt(first.zip(second).sum { |a, b| (a - b)**2 }) <= TOLERANCE_MM
    end

    def collinear_opposite?(shared, first, second)
      a = first.zip(shared).map { |value, origin| value - origin }
      b = second.zip(shared).map { |value, origin| value - origin }
      lengths = [Math.sqrt(a.sum { |value| value * value }), Math.sqrt(b.sum { |value| value * value })]
      return false if lengths.any? { |length| length <= TOLERANCE_MM }
      cross = [
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0]
      ]
      cross_length = Math.sqrt(cross.sum { |value| value * value })
      dot = a.zip(b).sum { |value, other| value * other }
      # Roof partitioning can leave consecutive pieces of the same physical
      # hip or ridge about one millionth of a radian out of line. Merge that
      # numerical noise so downstream cappings and truss families receive one
      # continuous run instead of a false extra junction.
      cross_length <= lengths[0] * lengths[1] * 1.0e-5 && dot < 0
    end

    def validate_perimeter!(face, points)
      raise 'The traced perimeter must not contain holes' unless face.loops.length == 1
      validate_points!(points)
    end

    def validate_points!(points)
      raise 'A compound roof needs at least four perimeter corners' if points.length < 4
      raise "A maximum of #{MAX_PERIMETER_EDGES} perimeter edges is supported in this milestone" if points.length > MAX_PERIMETER_EDGES
      z_values = points.map { |point| point.z.to_mm }
      raise 'The traced roof perimeter must be horizontal' if z_values.max - z_values.min > TOLERANCE_MM
      points.each_with_index do |point, index|
        following = points[(index + 1) % points.length]
        dx = (following.x - point.x).to_mm.abs
        dy = (following.y - point.y).to_mm.abs
        raise 'The first compound-roof milestone supports square, orthogonal corners only' if dx > TOLERANCE_MM && dy > TOLERANCE_MM
        raise 'Remove zero-length perimeter edges before creating the roof' if dx <= TOLERANCE_MM && dy <= TOLERANCE_MM
      end
      raise 'The traced perimeter has no usable area' if signed_area_mm2(points).abs < 1.0
    end

    def signed_area_mm2(points)
      points.each_with_index.sum do |point, index|
        following = points[(index + 1) % points.length]
        point.x.to_mm * following.y.to_mm - following.x.to_mm * point.y.to_mm
      end / 2.0
    end

    def roof_height_mm(x, y, points, gable_edges = [], projection: nil)
      controls = points.instance_variable_get(:@stepped_split_controls)
      if controls && ([x, y][controls[0]] - controls[2]) * controls[1] > TOLERANCE_MM
        layout = points.instance_variable_get(:@stepped_abutment_points)
        candidates = roof_height_candidates(x, y, layout, controls[3], require_visible: false)
      else
        candidates = roof_height_candidates(x, y, points, gable_edges, projection: projection)
      end
      raise 'Roof-height calculation could not see any perimeter edge' if candidates.empty?

      height = candidates.map(&:last).min
      extension = points.instance_variable_get(:@abutment_ridge_height)
      return height unless extension

      axis, start, finish, rise = extension
      point = [x, y]
      return height unless point[axis].between?(*[start[axis], finish[axis]].minmax)

      # Match the raised sheets before framing samples the wall and jack ends.
      [height, rise - (point[1 - axis] - start[1 - axis]).abs].max
    end

    def active_roof_edge_index(x, y, points, gable_edges = [])
      candidates = roof_height_candidates(x, y, points, gable_edges)
      raise 'Roof-height calculation could not see any perimeter edge' if candidates.empty?
      index, = candidates.min_by { |edge_index, distance| [distance, edge_index] }
      return index unless points.instance_variable_get(:@stepped_abutment_points)
      # A calculation eave may be entirely removed by a balcony trim.
      index if index.between?(0, points.length - 1) && !gable_edges.include?(index)
    end

    def roof_height_candidates(x, y, points, gable_edges, projection: nil, require_visible: true)
      if (layout = points.instance_variable_get(:@stepped_abutment_points))
        inactive = points.instance_variable_get(:@stepped_abutment_inactive)
        edge_map = points.instance_variable_get(:@stepped_abutment_edge_map)
        return roof_height_candidates(x, y, layout, inactive, require_visible: require_visible).map do |index, distance|
          edges = Array(edge_map.fetch(index)).select { |i| i.between?(0, points.length - 1) && !gable_edges.include?(i) }
          edge = edges.min_by do |i|
            first, second = points[i], points[(i + 1) % points.length]
            dx = [0.0, [first.x, second.x].min.to_mm - x, x - [first.x, second.x].max.to_mm].max
            dy = [0.0, [first.y, second.y].min.to_mm - y, y - [first.y, second.y].max.to_mm].max
            [Math.hypot(dx, dy), i]
          end
          [edge || -1, distance]
        end
      end
      offsets = points.instance_variable_get(:@roof_distance_offsets_mm)
      corners = require_visible ? roof_corner_distances(points, gable_edges) : []
      visible = lambda do |qx, qy|
        !require_visible || (corners.empty? ? visible_path_mm?(x, y, qx, qy, points, projection: projection) :
                                             interior_roof_path_mm?(x, y, qx, qy, points))
      end
      candidates = points.each_with_index.filter_map do |point, index|
        next if gable_edges.include?(index)
        following = points[(index + 1) % points.length]
        x0 = point.x.to_mm
        y0 = point.y.to_mm
        x1 = following.x.to_mm
        y1 = following.y.to_mm
        if (y1 - y0).abs <= TOLERANCE_MM
          qx = [[x, [x0, x1].min].max, [x0, x1].max].min
          distance = [(x - qx).abs, (y - y0).abs].max
          [index, distance + (offsets ? offsets[index] : 0.0)] if visible.call(qx, y0)
        else
          qy = [[y, [y0, y1].min].max, [y0, y1].max].min
          distance = [(y - qy).abs, (x - x0).abs].max
          [index, distance + (offsets ? offsets[index] : 0.0)] if visible.call(x0, qy)
        end
      end
      if require_visible
        corners.each do |cx, cy, index, distance|
          next unless interior_roof_path_mm?(x, y, cx, cy, points)
          candidates << [index, distance + [(x - cx).abs, (y - cy).abs].max]
        end
      end
      candidates
    end

    # An eave's wavefront continues around a recess instead of disappearing there.
    def roof_corner_distances(points, inactive)
      return [] if points.instance_variable_get(:@stepped_abutment_points)
      xy = points.map { |point| [point.x.to_mm, point.y.to_mm] }
      offsets = points.instance_variable_get(:@roof_distance_offsets_mm)
      key = [xy, inactive.sort, offsets&.dup]
      cached = points.instance_variable_get(:@roof_corner_distances)
      return cached.last if cached && cached.first == key

      orientation = signed_area_mm2(points) < 0 ? -1 : 1
      # Zero-length reference connectors retain edge identities, not extra turns.
      ring = xy.chunk_while { |a, b| a == b }.map(&:first)
      ring.pop if ring.length > 1 && ring.first == ring.last
      corners = ring.each_index.select do |i|
        a, b, c = ring[(i - 1) % ring.length], ring[i], ring[(i + 1) % ring.length]
        ((b[0]-a[0])*(c[1]-b[1])-(b[1]-a[1])*(c[0]-b[0])) * orientation < 0
      end.map { |i| ring[i] }
      distances = corners.map do |x, y|
        xy.each_index.filter_map do |index|
          next if inactive.include?(index)
          a, b = xy[index], xy[(index + 1) % xy.length]
          qx, qy = [[x, [a[0], b[0]].min].max, [a[0], b[0]].max].min,
                   [[y, [a[1], b[1]].min].max, [a[1], b[1]].max].min
          distance = [[qx,qy],a,b].filter_map do |tx,ty|
            [(x-tx).abs,(y-ty).abs].max if interior_roof_path_mm?(x,y,tx,ty,points)
          end.min
          [index,distance+(offsets ? offsets[index] : 0.0)] if distance
        end.min_by { |index, distance| [distance, index] }
      end
      links = corners.map do |a|
        corners.map { |b| interior_roof_path_mm?(*a, *b, points) ? [(a[0]-b[0]).abs, (a[1]-b[1]).abs].max : nil }
      end
      remaining = corners.each_index.to_a
      until remaining.empty?
        current = remaining.select { |i| distances[i] }.min_by { |i| [distances[i][1], distances[i][0]] }
        break unless current
        remaining.delete(current)
        remaining.each do |i|
          next unless links[current][i]
          candidate = [distances[current][0], distances[current][1] + links[current][i]]
          distances[i] = candidate if !distances[i] || ([candidate[1], candidate[0]] <=> [distances[i][1], distances[i][0]]) < 0
        end
      end
      result = corners.each_index.filter_map { |i| [*corners[i], *distances[i]] if distances[i] }
      points.instance_variable_set(:@roof_corner_distances, [key, result])
      result
    end

    def interior_roof_path_mm?(x, y, qx, qy, polygon)
      dx, dy = qx-x, qy-y
      fractions = [0.0, 1.0]
      polygon.each_with_index do |a, index|
        b = polygon[(index + 1) % polygon.length]
        ax, ay = a.x.to_mm, a.y.to_mm
        ex, ey = b.x.to_mm-ax, b.y.to_mm-ay
        cross = dx*ey-dy*ex
        if cross.abs > 1.0e-9
          t = ((ax-x)*ey-(ay-y)*ex)/cross
          u = ((ax-x)*dy-(ay-y)*dx)/cross
          fractions << t if t.between?(0.0, 1.0) && u.between?(0.0, 1.0)
        elsif ((ax-x)*dy-(ay-y)*dx).abs <= 1.0e-9
          axis = dx.abs >= dy.abs ? 0 : 1
          span = axis.zero? ? dx : dy
          next if span.abs < 1.0e-9
          [a,b].each do |point|
            t = (axis.zero? ? point.x.to_mm-x : point.y.to_mm-y)/span
            fractions << t if t.between?(0.0, 1.0)
          end
        end
      end
      projection = polygon.map { |point| [point.x.to_mm, point.y.to_mm] }
      fractions.uniq.sort.each_cons(2).all? do |a,b|
        t = (a+b)/2.0
        projected_polygon_contains_mm?(x+dx*t, y+dy*t, projection)
      end
    end

    def point_on_segment_mm?(point, first, second)
      x = point.x.to_mm
      y = point.y.to_mm
      x1 = first.x.to_mm
      y1 = first.y.to_mm
      x2 = second.x.to_mm
      y2 = second.y.to_mm
      cross = (x - x1) * (y2 - y1) - (y - y1) * (x2 - x1)
      return false if cross.abs > TOLERANCE_MM * [1.0, (x2 - x1).abs, (y2 - y1).abs].max
      x.between?([x1, x2].min - TOLERANCE_MM, [x1, x2].max + TOLERANCE_MM) &&
        y.between?([y1, y2].min - TOLERANCE_MM, [y1, y2].max + TOLERANCE_MM)
    end

    def visible_path_mm?(x, y, qx, qy, polygon, projection: nil)
      return true if (x - qx).abs < TOLERANCE_MM && (y - qy).abs < TOLERANCE_MM
      [0.1, 0.3, 0.5, 0.7, 0.9].all? do |fraction|
        sample = Geom::Point3d.new(
          (qx + (x - qx) * fraction).mm,
          (qy + (y - qy) * fraction).mm,
          polygon.first.z
        )
        if projection
          projected_polygon_contains_mm?(sample.x.to_mm, sample.y.to_mm, projection)
        else
          point_in_polygon_mm?(sample, polygon) || point_on_polygon_boundary_mm?(sample, polygon)
        end
      end
    end

    def projected_polygon_contains_mm?(x, y, projection)
      inside = false
      projection.each_with_index do |(ax, ay), index|
        bx, by = projection[(index + 1) % projection.length]
        dx = bx - ax
        dy = by - ay
        inside = !inside if (ay > y) != (by > y) && x < dx * (y - ay) / dy + ax
        cross = (x - ax) * dy - (y - ay) * dx
        next if cross.abs > TOLERANCE_MM * [1.0, dx.abs, dy.abs].max
        return true if x.between?([ax, bx].min - TOLERANCE_MM, [ax, bx].max + TOLERANCE_MM) &&
                       y.between?([ay, by].min - TOLERANCE_MM, [ay, by].max + TOLERANCE_MM)
      end
      inside
    end

    def point_on_polygon_boundary_mm?(point, polygon)
      polygon.each_with_index.any? do |first, index|
        point_on_segment_mm?(point, first, polygon[(index + 1) % polygon.length])
      end
    end

    def add_partition_lines(entities, points, inactive_edges = nil)
      x_values = points.map { |point| point.x.to_mm }.uniq
      y_values = points.map { |point| point.y.to_mm }.uniq
      # L-infinity distance to an orthogonal segment is piecewise linear in
      # +/-X and +/-Y.  Including both directions at every perimeter ordinate
      # ensures the arrangement also cuts the transition rays created by
      # reflex corners, not only the ordinary hip bisectors.
      forms = distance_forms(points)
      (inactive_edges ? roof_corner_distances(points, inactive_edges) : []).each do |x, y, _index, distance|
        forms.concat([[1.0,0.0,-x+distance],[-1.0,0.0,x+distance],
                      [0.0,1.0,-y+distance],[0.0,-1.0,y+distance]])
      end
      offsets = points.instance_variable_get(:@roof_distance_offsets_mm)
      if offsets
        points.each_with_index do |a,index|
          b=points[(index+1)%points.length]
          [a,b].each do |point|
            x,y=point.x.to_mm,point.y.to_mm
            shift=offsets[index]
            forms.concat([[1.0,0.0,-x+shift],[-1.0,0.0,x+shift],[0.0,1.0,-y+shift],[0.0,-1.0,y+shift]])
          end
        end
      end
      equations = []
      x_values.each { |x| equations << [1.0, 0.0, -x] }
      y_values.each { |y| equations << [0.0, 1.0, -y] }
      points.each do |point|
        x = point.x.to_mm
        y = point.y.to_mm
        equations << [1.0, 1.0, -(x + y)]
        equations << [1.0, -1.0, -(x - y)]
      end
      forms.combination(2) do |first, second|
        equations << [first[0] - second[0], first[1] - second[1], first[2] - second[2]]
      end
      equations.reject! { |a, b, _c| a.abs < 1.0e-9 && b.abs < 1.0e-9 }
      equations.uniq! { |a, b, c| normalised_equation(a, b, c) }

      # A finite edge distance is a maximum of affine components, not a
      # collection of independent planes. Comparing components that cannot
      # both attain their own distance maximum only adds irrelevant cuts.
      # Keep the established route for weighted and stepped representations.
      if inactive_edges && !inactive_edges.empty? && !offsets &&
          !points.instance_variable_get(:@stepped_abutment_points)
        feasible = feasible_distance_equations(points, inactive_edges)
        equations.select! { |a, b, c| feasible[normalised_equation(a, b, c)] }
      end

      z = points.first.z
      equations.each do |equation|
        clipped_line_segments(equation, points).each do |first, second|
          entities.add_line(
            Geom::Point3d.new(first[0].mm, first[1].mm, z),
            Geom::Point3d.new(second[0].mm, second[1].mm, z)
          )
        end
      end
    end

    def distance_forms(points)
      x_values = points.map { |point| point.x.to_mm }.uniq
      y_values = points.map { |point| point.y.to_mm }.uniq
      forms = []
      x_values.each do |x|
        forms << [1.0, 0.0, -x]
        forms << [-1.0, 0.0, x]
      end
      y_values.each do |y|
        forms << [0.0, 1.0, -y]
        forms << [0.0, -1.0, y]
      end
      forms
    end

    def feasible_distance_equations(points, inactive)
      groups = points.each_index.filter_map do |index|
        next if inactive.include?(index)
        a, b = points[index], points[(index + 1) % points.length]
        xmin, xmax = [a.x.to_mm, b.x.to_mm].minmax
        ymin, ymax = [a.y.to_mm, b.y.to_mm].minmax
        [[-1.0, 0.0, xmin], [1.0, 0.0, -xmax],
         [0.0, -1.0, ymin], [0.0, 1.0, -ymax]]
      end
      roof_corner_distances(points, inactive).each do |x, y, _index, distance|
        groups << [[1.0, 0.0, -x + distance], [-1.0, 0.0, x + distance],
                   [0.0, 1.0, -y + distance], [0.0, -1.0, y + distance]]
      end
      terms = groups.flat_map { |group| group.map { |form| [form, group] } }
      accepted = {}
      terms.combination(2) do |(a, ga), (b, gb)|
        equation = a.zip(b).map { |u, v| u - v }
        next if equation[0].abs < 1.0e-9 && equation[1].abs < 1.0e-9
        key = normalised_equation(*equation)
        next if accepted[key]
        constraints = ga.map { |other| a.zip(other).map { |u, v| u - v } } +
          gb.map { |other| b.zip(other).map { |u, v| u - v } }
        accepted[key] = clipped_line_segments(equation, points).any? do |first, last|
          low, high = 0.0, 1.0
          dx, dy = last[0] - first[0], last[1] - first[1]
          constraints.each do |x, y, constant|
            initial = x * first[0] + y * first[1] + constant
            change = x * dx + y * dy
            if change.abs < 1.0e-9
              high = -1.0 if initial < -1.0e-7
            elsif change.positive?
              low = [low, -initial / change].max
            else
              high = [high, -initial / change].min
            end
            break if high < low - 1.0e-9
          end
          high >= low - 1.0e-9
        end
      end
      # Preserve the original ordinate and vertex-ray domain partitions.
      points.each do |point|
        x, y = point.x.to_mm, point.y.to_mm
        [[1, 0, -x], [0, 1, -y], [1, 1, -x - y], [1, -1, -x + y]].each do |equation|
          accepted[normalised_equation(*equation)] = true
        end
      end
      accepted
    end

    def precise_partition_cells(points, inactive_edges = nil)
      cells = FloorOutline.triangles(points.map { |point| [point.x.to_mm, point.y.to_mm] })
      lines = []
      collector = Object.new
      collector.define_singleton_method(:add_line) { |a, b| lines << [[a.x.to_mm, a.y.to_mm], [b.x.to_mm, b.y.to_mm]] }
      add_partition_lines(collector, points, inactive_edges)
      lines.uniq! { |a, b| normalised_equation(b[1] - a[1], a[0] - b[0], a[1] * b[0] - a[0] * b[1]) }
      lines.each do |a, b|
        cells = cells.flat_map do |cell|
          sides = cell.map { |point| FloorOutline.cross(a, b, point) }
          next [cell] unless sides.min < -FloorOutline::EPS && sides.max > FloorOutline::EPS
          [FloorOutline.half(cell, a, b, true), FloorOutline.half(cell, a, b, false)].reject(&:empty?)
        end
        raise 'The roof calculation became too complex; simplify the traced perimeter' if cells.length > MAX_PARTITION_FACES
      end
      cells
    end

    def normalised_equation(a, b, c)
      length = Math.sqrt(a * a + b * b)
      values = [a / length, b / length, c / length]
      values.map! { |value| -value } if values[0] < -1.0e-9 || (values[0].abs <= 1.0e-9 && values[1] < 0)
      values.map { |value| value.round(5) }
    end

    def clipped_line_segments(equation, polygon)
      a, b, c = equation
      intersections = []
      polygon.each_with_index do |first, index|
        second = polygon[(index + 1) % polygon.length]
        x1 = first.x.to_mm
        y1 = first.y.to_mm
        x2 = second.x.to_mm
        y2 = second.y.to_mm
        value1 = a * x1 + b * y1 + c
        value2 = a * x2 + b * y2 + c
        if value1.abs < 1.0e-6 && value2.abs < 1.0e-6
          intersections << [x1, y1] << [x2, y2]
        elsif value1.abs < 1.0e-6
          intersections << [x1, y1]
        elsif value2.abs < 1.0e-6
          intersections << [x2, y2]
        elsif value1 * value2 < 0
          fraction = value1 / (value1 - value2)
          intersections << [x1 + (x2 - x1) * fraction, y1 + (y2 - y1) * fraction]
        end
      end
      intersections.uniq! { |x, y| [x.round(5), y.round(5)] }
      direction = [-b, a]
      intersections.sort_by! { |x, y| x * direction[0] + y * direction[1] }
      intersections.each_cons(2).select do |first, second|
        next false if (first[0] - second[0]).abs < 1.0e-6 && (first[1] - second[1]).abs < 1.0e-6
        midpoint = Geom::Point3d.new(((first[0] + second[0]) / 2.0).mm, ((first[1] + second[1]) / 2.0).mm, polygon.first.z)
        point_in_polygon_mm?(midpoint, polygon)
      end
    end

    def face_centroid(face)
      points = face.outer_loop.vertices.map(&:position)
      Geom::Point3d.new(
        points.sum(&:x) / points.length,
        points.sum(&:y) / points.length,
        points.sum(&:z) / points.length
      )
    end

    def point_in_polygon_mm?(point, polygon)
      x = point.x.to_mm
      y = point.y.to_mm
      inside = false
      polygon.each_with_index do |first, index|
        second = polygon[(index + 1) % polygon.length]
        x1 = first.x.to_mm
        y1 = first.y.to_mm
        x2 = second.x.to_mm
        y2 = second.y.to_mm
        next unless (y1 > y) != (y2 > y)
        crossing = (x2 - x1) * (y - y1) / (y2 - y1) + x1
        inside = !inside if x < crossing
      end
      inside
    end

    def triangle_area_mm2(vertices)
      (vertices[1] - vertices[0]).cross(vertices[2] - vertices[0]).length * 25.4 * 25.4 / 2.0
    end

    def install_menu(menu = nil)
      unless @menu_installed
        return unless menu
        SolidBuildingGroupBuild.add_menu_command(menu, 'Roof setup', 'roof.svg') { launch }
        SolidBuildingGroupBuild.add_menu_command(menu, 'Create compound roof envelope from selected face', 'roof.svg') { start }
        @menu_installed = true
      end
      return if @gable_menu_installed
      SolidBuildingGroupBuild.add_menu_command(menu, 'Change selected compound roof gable', 'roof.svg') { start_gable_editor }
      SolidBuildingGroupBuild.add_menu_command(menu, 'Change selected compound roof eave', 'roof.svg') { start_eave_editor }
      SolidBuildingGroupBuild.add_menu_command(menu, 'Generate or update selected compound roof framing', 'roof.svg') { generate_framing }
      UI.add_context_menu_handler do |menu|
        selected = Sketchup.active_model.selection.grep(Sketchup::Group).find { |item| item.get_attribute(D, 'kind') == 'compound_roof' }
        if selected
          menu.add_item('SBG — Change compound roof gable') { start_gable_editor(selected) }
          menu.add_item('SBG — Change compound roof eave') { start_eave_editor(selected) }
          menu.add_item('SBG — Generate or update compound roof framing') { generate_framing(selected) }
        end
      end
      @gable_menu_installed = true
    end
  end
end
