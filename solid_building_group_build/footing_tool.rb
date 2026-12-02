# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
require_relative 'building_context'

module SolidBuildingGroupBuild
  module FootingTool
    extend self

    D = 'solid_building_group_build'
    DEFAULT_WIDTH_MM = 400.0
    DEFAULT_DEPTH_MM = 350.0
    DEFAULT_STAGE_MM = 1000.0
    LEVEL_TOLERANCE_MM = 2.0

    def start
      values = MeasurementUnits.inputbox(
        ['Footing width (mm)', 'Footing depth (mm)', 'Approximate step length (mm)'],
        [DEFAULT_WIDTH_MM, DEFAULT_DEPTH_MM, DEFAULT_STAGE_MM],
        'SBG footing', lengths: [0,1,2])
      return unless values

      width, depth, stage = values.map { |value| Float(value) }
      raise ArgumentError, 'Footing dimensions must be positive.' unless [width, depth, stage].all? { |value| value.finite? && value.positive? }

      Sketchup.active_model.select_tool(DrawTool.new(width, depth, stage))
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    def build(model, start_point, end_point, width_mm, depth_mm, target_stage_mm)
      end_point = orthogonal_endpoint(start_point, end_point)
      dx = end_point.x.to_mm - start_point.x.to_mm
      dy = end_point.y.to_mm - start_point.y.to_mm
      run_mm = Math.hypot(dx, dy)
      raise ArgumentError, 'The footing run is too short.' if run_mm < 1.0

      rise_mm = end_point.z.to_mm - start_point.z.to_mm
      straight = rise_mm.abs <= LEVEL_TOLERANCE_MM
      stages = if straight
                 1
               else
                 horizontal = [(run_mm / target_stage_mm).round, 1].max
                 vertical = (rise_mm.abs / depth_mm).ceil + 1
                 [horizontal, vertical].max
               end

      ux = dx / run_mm
      uy = dy / run_mm
      px = -uy * width_mm / 2.0
      py = ux * width_mm / 2.0
      segment_mm = run_mm / stages
      level_steps = [stages - 1, 1].max

      parent = model.entities.add_group
      parent.name = straight ? 'SBG Straight Footing' : 'SBG Stepped Footing'
      TagStandard.container(parent)
      concrete = Catalogue.material(model, 'SB Slab concrete', [174, 174, 168])

      stages.times do |index|
        along_a = segment_mm * index
        along_b = segment_mm * (index + 1)
        top_mm = straight ? start_point.z.to_mm : start_point.z.to_mm + (rise_mm * index / level_steps)
        ax = start_point.x.to_mm + ux * along_a
        ay = start_point.y.to_mm + uy * along_a
        bx = start_point.x.to_mm + ux * along_b
        by = start_point.y.to_mm + uy * along_b
        points = [
          [ax + px, ay + py, top_mm - depth_mm],
          [bx + px, by + py, top_mm - depth_mm],
          [bx - px, by - py, top_mm - depth_mm],
          [ax - px, ay - py, top_mm - depth_mm]
        ].map { |point| point.map(&:mm) }

        piece = parent.entities.add_group
        piece.name = straight ? 'Straight footing' : "Footing stage #{index + 1} of #{stages}"
        piece.layer = model.layers['SB_SLAB_STRIP_FOOTINGS'] || model.layers.add('SB_SLAB_STRIP_FOOTINGS')
        face = piece.entities.add_face(points)
        raise ArgumentError, 'Could not create the footing profile.' unless face
        face.reverse! if face.normal.z < 0
        face.pushpull(depth_mm.mm)
        piece.entities.grep(Sketchup::Face).each do |item|
          item.material = concrete
          item.back_material = concrete
        end
        piece.set_attribute(D, 'role', 'slab_strip_footings')
      end

      spec = {
        'kind' => 'footing',
        'width_mm' => width_mm,
        'depth_mm' => depth_mm,
        'target_stage_mm' => target_stage_mm,
        'stage_count' => stages,
        'start_mm' => start_point.to_a.map(&:to_mm),
        'end_mm' => end_point.to_a.map(&:to_mm),
        'straight' => straight
      }
      parent.set_attribute(D, 'kind', 'footing')
      parent.set_attribute(D, 'footing_spec_json', spec.to_json)
      parent
    rescue StandardError
      parent.erase! if parent&.valid?
      raise
    end

    def orthogonal_endpoint(start_point, end_point)
      dx = end_point.x - start_point.x
      dy = end_point.y - start_point.y
      if dx.abs >= dy.abs
        Geom::Point3d.new(end_point.x, start_point.y, end_point.z)
      else
        Geom::Point3d.new(start_point.x, end_point.y, end_point.z)
      end
    end

    class DrawTool
      def initialize(width_mm, depth_mm, target_stage_mm)
        @width_mm = width_mm
        @depth_mm = depth_mm
        @target_stage_mm = target_stage_mm
      end

      def activate
        @context = BuildingContext.current(Sketchup.active_model)
        @start = nil
        @input = Sketchup::InputPoint.new
        Sketchup.status_text = 'Footing: click the lower start point, then click the finish point and level. Esc exits.'
      end

      def onMouseMove(_flags, x, y, view)
        @input.pick(view, x, y)
        view.invalidate
      end

      def onLButtonDown(_flags, x, y, view)
        @input.pick(view, x, y)
        return unless @input.valid?

        if @start.nil?
          @start = @input.position.clone
          Sketchup.status_text = 'Footing: click the finish point at its final level. The tool will create a straight or evenly stepped footing.'
          return
        end

        model = Sketchup.active_model
        model.start_operation('Create SBG footing', true)
        footing = FootingTool.build(model, @start, @input.position, @width_mm, @depth_mm, @target_stage_mm)
        BuildingContext.stamp(footing, @context)
        model.commit_operation
        @start = nil
        Sketchup.status_text = 'Footing created. Click another lower start point, or press Esc to finish.'
        view.invalidate
      rescue StandardError => error
        model.abort_operation if model
        UI.messagebox(error.message)
      end

      def onCancel(_reason, view)
        if @start
          @start = nil
          Sketchup.status_text = 'Footing start cleared. Click a new lower start point, or press Esc again to exit.'
          view.invalidate
        else
          Sketchup.active_model.select_tool(nil)
        end
      end

      def draw(view)
        @input.draw(view) if @input&.valid?
        return unless @start && @input&.valid?

        finish = FootingTool.orthogonal_endpoint(@start, @input.position)
        view.line_width = 3
        view.drawing_color = Sketchup::Color.new(0, 190, 220)
        view.draw(GL_LINES, @start, finish)
      end

      def getExtents
        bounds = Geom::BoundingBox.new
        bounds.add(@start) if @start
        bounds.add(@input.position) if @input&.valid?
        bounds
      end
    end
  end
end
