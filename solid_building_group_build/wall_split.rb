# frozen_string_literal: true

require 'json'
require_relative 'roof_step_split'

module SolidBuildingGroupBuild
  module WallSplit
    extend self
    D = Generators::DICTIONARY

    def signature(wall)
      attributes = wall.attribute_dictionaries.map { |ad| [ad.name, ad.to_a.sort_by(&:first)] }.sort_by(&:first)
      [wall.transformation.to_a, attributes, wall.entities.map(&:persistent_id).sort].to_json
    end

    def validate(wall)
      WallEditTools.validate(wall)
      raise 'Unlock the wall before splitting it.' if wall.locked?
      raise 'Use the roof-infill split for this wall.' if wall.get_attribute(D, 'roof_infill_json') || wall.get_attribute(D, 'footing_infill_json')
      raise 'Resolve the shared cavity pocket before splitting this wall.' unless JSON.parse(wall.get_attribute(D, 'cavity_pocket_continuations_json', '[]')).empty?
      raise 'Reset scaled wall axes before splitting.' unless Generators.wall_container_axes_valid?(wall)
    end

    # Each entry retains its old segment index and whether it starts at the cut.
    # Closed envelopes become two open runs without deleting any perimeter edge.
    def runs(count, index, closed)
      raise 'Choose a wall segment.' unless index.is_a?(Integer) && index.between?(0, count - 1)
      if closed
        [[[index, false]], [[index, true]] + (1...count).map { |n| [(index + n) % count, false] }]
      else
        [(0...index).map { |n| [n, false] } + [[index, false]],
         [[index, true]] + ((index + 1)...count).map { |n| [n, false] }]
      end
    end

    def opening_side(spec, cut_mm)
      offset = Float(spec.fetch('offset_mm'))
      width = Float(spec.fetch('width_mm'))
      bearing = [spec.fetch('lintel_bearing_mm', 0).to_f, spec.fetch('header_bearing_mm', 0).to_f].max
      raise 'Opening dimensions must be finite.' unless [offset, width, bearing, cut_mm].all?(&:finite?) && width.positive? && offset >= 0 && bearing >= 0
      return 0 if offset + width + bearing <= cut_mm
      return 1 if offset - bearing >= cut_mm
      raise 'Move the split clear of the opening and its bearing.'
    end

    def plan(wall, index, point)
      validate(wall)
      points = Generators.wall_points(wall)
      layout = runs(points.length - 1, index, points.first.distance(points.last).to_mm < 0.01)
      a, b = points[index, 2]
      axis = (b - a).normalize
      distance = (point - a).dot(axis).to_mm
      raise 'Pick a cut at least 100 mm from both wall ends.' unless distance.finite? && distance > 100 && distance < a.distance(b).to_mm - 100
      cut = a.offset(axis, distance.mm)
      parameters = (0...points.length - 1).map { |i| SegmentWalls.parameters(wall, i) }
      raise 'Split the standard wall before fitting its roof-shaped top.' if parameters.any? { |p| p.fetch('top_profile', 'standard') != 'standard' || p['external_head_infill'] }
      # Keep original cut lines at all existing ends, including mitred corners.
      roles = WallJunctions::ROLES.dup
      if parameters.all? { |p| p['layer_stack'] }
        ids = parameters.map { |p| WallAssembly.stack(p).fetch('layers').keys }.reduce(&:intersection)
        roles += ids.flat_map { |id| [[id, :start], [id, :end]] }
      end
      paths = roles.to_h { |role| [role, SegmentWalls.path(wall, role)] }
      outer = paths.fetch(:outer)
      cut_offset = (cut - outer[index]).dot(axis).to_mm
      schedule = Generators.wall_openings(wall)
      raise 'Wall opening segments changed. Select the wall again.' unless schedule.all? { |o| o['segment_index'].is_a?(Integer) && o['segment_index'].between?(0, points.length - 2) }
      layout.each_with_index.map do |entries, side|
        run = [entries.first[1] ? cut : points[entries.first[0]]]
        entries.each { |old, tail| run << (old == index && !tail ? cut : points[old + 1]) }
        mapped = schedule.filter_map do |spec|
          old = spec.fetch('segment_index')
          next if old == index && opening_side(spec, cut_offset) != side
          target = entries.index { |i, _| i == old }
          next unless target
          offset = spec.fetch('offset_mm').to_f - (entries[target][1] ? cut_offset : 0)
          spec.merge('segment_index' => target, 'offset_mm' => offset)
        end
        overrides = {}
        [['start', entries.first[0], entries.first[1]],
         ['end', entries.last[0] + 1, entries.last == [index, false]]].each do |name, vertex, at_cut|
          next if at_cut
          overrides[name] = paths.to_h { |role, path| [role.to_s, path[vertex].to_a.first(2).map(&:to_mm)] }
        end
        {points: run, parameters: entries.each_with_index.to_h { |(old, _), i| [i.to_s, parameters[old]] },
         openings: mapped, overrides: overrides, entries: entries, paths: paths, cut: cut}
      end
    end

    def apply(wall, index, point, expected: nil)
      raise 'The wall changed. Select it again.' if expected && (!wall.valid? || signature(wall) != expected)
      parts = plan(wall, index, point)
      model = Sketchup.active_model
      schedule = Generators.wall_openings(wall)
      raise 'Duplicate opening records. Repair the schedule before splitting.' unless schedule.map { |o| o['id'] }.uniq.size == schedule.size
      objects = model.entities.grep(Sketchup::Group).filter_map do |object|
        kind = object.get_attribute(D, 'kind')
        next unless %w[door window].include?(kind)
        spec = JSON.parse(object.get_attribute(D, "#{kind}_spec_json", '{}'))
        next unless schedule.any? { |o| o['id'] == spec['id'] }
        raise 'Wall opening host changed. Select the wall again.' unless Generators.host_wall_for(model, object, repair: false) == wall
        [spec['id'], object]
      end
      raise 'Wall openings changed. Select the wall again.' unless objects.map(&:first).sort == schedule.map { |o| o['id'] }.sort
      objects = objects.to_h
      attributes = wall.attribute_dictionaries.map { |ad| [ad.name, ad.to_a] }
      visibility = model.pages.map { |page| [page, page.get_drawingelement_visibility(wall)] }
      transform, layer, hidden, name = wall.transformation, wall.layer, wall.hidden?, wall.name
      result = nil
      WallEditTools.transaction('SBG split wall') do |m|
        wall.make_unique
        other = wall.copy
        other.make_unique
        attributes.each { |ad, pairs| pairs.each { |key, value| other.set_attribute(ad, key, value) } }
        result = [wall, other]
        result.zip(parts).each do |part, data|
          part.transformation = transform
          part.layer, part.hidden, part.name = layer, hidden, name
          part.set_attribute(D, 'container_transform_json', transform.to_a.to_json)
          part.set_attribute(D, 'centreline_mm', data[:points].map { |p| p.transform(transform.inverse).to_a.map(&:to_mm) }.to_json)
          part.set_attribute(D, 'segment_parameters_json', data[:parameters].to_json)
          base = Generators.wall_parameters(part).merge('opening_schedule' => data[:openings])
          base = base.merge('stable_sbg_id' => "wall-#{part.persistent_id}", 'revision' => 0) if part == other
          part.set_attribute(D, 'wall_parameters_json', base.to_json)
          part.set_attribute(D, 'openings_json', data[:openings].to_json)
          part.set_attribute(D, 'junction_role_overrides_json', data[:overrides].to_json)
          part.set_attribute(D, 'junction_geometry_version', 2)
          visibility.each { |page, visible| page.set_drawingelement_visibility(part, visible) }
          data[:openings].each do |spec|
            path = SegmentWalls.path(part, :outer)
            Generators.validate_opening!(part, spec, path[spec['segment_index']].distance(path[spec['segment_index'] + 1]).to_mm)
            object = objects.fetch(spec.fetch('id'))
            Generators.link_opening_to_wall(object, part)
            object.set_attribute(D, 'host_segment_index', spec.fetch('segment_index'))
            object.set_attribute(D, "#{spec.fetch('kind')}_spec_json", spec.to_json)
          end
          Generators.rebuild_wall(m, part)
          data[:paths].each do |role, old_path|
            fresh = SegmentWalls.path(part, role)
            data[:entries].each_with_index do |(old, tail), i|
              expected_a = tail ? data[:cut].project_to_line([old_path[old], old_path[old + 1] - old_path[old]]) : old_path[old]
              expected_b = old == index && !tail ? data[:cut].project_to_line([old_path[old], old_path[old + 1] - old_path[old]]) : old_path[old + 1]
              raise 'This split would move an existing wall face. No changes were made.' unless fresh[i].distance(expected_a).to_mm < 0.01 && fresh[i + 1].distance(expected_b).to_mm < 0.01
            end
          end
        end
        m.selection.clear
        m.selection.add(result)
      end
      result
    end

    class Tool
      def activate
        Sketchup.status_text = 'Split Wall: click an internal or external wall, then the cut position. Roof infills are also supported.'
      end

      def onCancel(_reason, view)
        @wall = @point = @preview = nil
        view.model.select_tool(nil)
        view.invalidate
      end

      def onLButtonDown(_flags, x, y, view)
        input = Sketchup::InputPoint.new
        input.pick(view, x, y)
        return unless input.valid?
        unless @wall
          picker = view.pick_helper
          picker.do_pick(x, y)
          wall = Array(picker.path_at(0)).find { |e| e.is_a?(Sketchup::Group) && e.get_attribute(D, 'kind') == 'wall' }
          return unless wall
          if wall.get_attribute(D, 'roof_step_key')
            legacy = RoofStepSplit::Tool.new
            view.model.select_tool(legacy)
            legacy.onLButtonDown(0, x, y, view)
            return
          end
          WallSplit.validate(wall)
          @index = ToolPalette::WallPicker.segment_at(wall, input.position)
          return unless @index
          @wall, @signature = wall, WallSplit.signature(wall)
          Sketchup.status_text = 'Click the vertical cut location, then press Enter. Esc cancels.'
          return
        end
        @preview = WallSplit.plan(@wall, @index, input.position)
        @point = input.position
        view.invalidate
      rescue StandardError => error
        @preview = @point = nil
        UI.messagebox(error.message)
      end

      def draw(view)
        return unless @preview
        cut = @preview.first[:cut]
        p = SegmentWalls.parameters(@wall, @index)
        bottom = cut.offset(Z_AXIS, p.fetch('floor_base_offset_mm', 0).to_f.mm)
        top = bottom.offset(Z_AXIS, p.fetch('wall_height_mm').to_f.mm)
        view.drawing_color = Sketchup::Color.new(0, 190, 220)
        view.line_width = 4
        view.draw(GL_LINES, bottom, top)
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && @point
        WallSplit.apply(@wall, @index, @point, expected: @signature)
        view.model.select_tool(nil)
        view.invalidate
        true
      rescue StandardError => error
        @preview = @point = nil
        UI.messagebox(error.message)
        true
      end
    end
  end
end
