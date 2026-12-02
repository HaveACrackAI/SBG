# frozen_string_literal: true

module SolidBuildingGroupBuild
  module RoofStepSplit
    D = Generators::DICTIONARY
    extend self

    def pieces(spec, x, length)
      a, b, c, d = spec.fetch('footprint_mm')
      raise 'Pick a cut between both wall ends.' unless x > [a[0], d[0], 0].max && x < [b[0], c[0], length].min
      cut = ->(first, last) do
        fraction = (x - first[0]) / (last[0] - first[0])
        first.zip(last).map { |lo, hi| lo + fraction * (hi - lo) }
      end
      outer, inner = cut.call(a, b), cut.call(d, c)
      [[0, x, [a, outer, inner, d]], [x, length, [outer, b, c, inner]]].map do |start, finish, polygon|
        updated = spec.merge('footprint_mm'=>polygon.map { |px, py, pz| [px - start, py, pz] })
        %w[plane_mm finish_base_plane_mm].each do |key|
          next unless spec[key]
          z, dx, dy = spec[key]
          updated[key] = [z + dx * start, dx, dy]
        end
        z, dx, = updated.fetch('plane_mm')
        updated['heights_mm'] = [z, z + dx * (finish - start)]
        [start, finish - start, updated]
      end
    end

    class Tool
      def activate
        Sketchup.status_text = 'Click a roof-step infill, then click the position of the vertical split.'
      end

      def onLButtonDown(_flags, x, y, view)
        if !@wall
          picker = view.pick_helper
          picker.do_pick(x, y)
          @wall = Array(picker.path_at(0)).find { |item| item.is_a?(Sketchup::Group) && item.get_attribute(D, 'roof_step_key') }
          return unless @wall
          @raw = @wall.get_attribute(D, 'roof_infill_json')
          @spec = JSON.parse(@raw)
          @length = Generators.wall_points_local(@wall).first.distance(Generators.wall_points_local(@wall).last).to_mm
          Sketchup.status_text = 'Click the cut location, then press Enter to apply.'
          return
        end
        point = Sketchup::InputPoint.new
        point.pick(view, x, y)
        return unless point.valid?
        at = (@wall.transformation.inverse * point.position).x.to_mm
        @pieces = RoofStepSplit.pieces(@spec, at, @length)
        view.invalidate
      rescue StandardError => error
        @pieces = nil
        UI.messagebox(error.message)
      end

      def draw(view)
        return unless @pieces
        start, _, spec = @pieces.last
        z, dx, dy = spec.fetch('plane_mm')
        edge = spec.fetch('footprint_mm').values_at(0, 3)
        points = edge.map { |x, y, _| [x, y, 0] } + edge.reverse.map { |x, y, _| [x, y, z + dx * x + dy * y] }
        view.drawing_color = Sketchup::Color.new(0, 190, 220)
        view.line_width = 4
        view.draw(GL_LINE_LOOP, points.map { |x, y, h| @wall.transformation * Geom::Point3d.new((x + start).mm, y.mm, h.mm) })
      end

      def onKeyDown(key, _repeat, _flags, view)
        return false unless key == 13 && @pieces
        model = view.model
        raise 'The wall changed. Select it again.' unless @wall.valid? && !@wall.locked? && @wall.get_attribute(D, 'roof_infill_json') == @raw
        transform = @wall.transformation
        root = @wall.get_attribute(D, 'roof_step_split_parent_key') || @wall.get_attribute(D, 'roof_step_key')
        SolidBuildingGroupBuild.with_operation('Split roof-step infill') do
          other = @wall.copy
          other.make_unique
          @wall.attribute_dictionaries&.each do |dictionary|
            dictionary.each_pair { |name, value| other.set_attribute(dictionary.name, name, value) }
          end
          model.pages.each { |page| page.set_drawingelement_visibility(other, page.get_drawingelement_visibility(@wall)) }
          [@wall, other].zip(@pieces).each do |wall, (start, length, spec)|
            tr = transform * Geom::Transformation.translation([start.mm, 0, 0])
            wall.transformation = tr
            wall.set_attribute(D, 'centreline_mm', [[0, 0, 0], [length, 0, 0]].to_json)
            wall.set_attribute(D, 'container_transform_json', tr.to_a.to_json)
            wall.set_attribute(D, 'roof_infill_json', spec.to_json)
            wall.set_attribute(D, 'roof_step_split_parent_key', root)
            wall.set_attribute(D, 'roof_step_key', "#{root}:split:#{wall.persistent_id}")
            SkillionWallInfills.build(model, wall)
          end
        end
        model.select_tool(nil)
        true
      rescue StandardError => error
        UI.messagebox(error.message)
        true
      end
    end
  end
end
