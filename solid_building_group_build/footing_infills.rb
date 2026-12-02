# frozen_string_literal: true
require 'json'
require_relative 'measurement_units'

module SolidBuildingGroupBuild
  module FootingInfills
    extend self
    D = 'solid_building_group_build'
    PROFILES = ['Double brick cavity - SBG', 'Single masonry - SBG', 'Cladding - NSW', 'Internal timber frame - NSW'].freeze

    def stages(footing)
      raise 'Select an SBG footing.' unless footing.valid? && footing.get_attribute(D, 'kind') == 'footing'
      raise 'Exit group editing before adding infill.' if Sketchup.active_model.active_path
      spec = JSON.parse(footing.get_attribute(D, 'footing_spec_json'))
      axis = Geom::Vector3d.new(*spec.fetch('end_mm').zip(spec.fetch('start_mm')).map { |b,a| b-a })
      axis.z = 0
      axis.normalize!
      transform = footing.transformation
      raise 'Scaled or tilted footings need review before infilling.' unless (transform.xaxis.length.to_f-1).abs < 0.0001 && (transform.yaxis.length.to_f-1).abs < 0.0001 && (transform.zaxis-Z_AXIS).length.to_f < 0.0001 && transform.xaxis.dot(transform.yaxis).abs < 0.0001
      footing.entities.grep(Sketchup::Group).filter_map do |piece|
        next unless piece.get_attribute(D, 'role') == 'slab_strip_footings'
        top = piece.entities.grep(Sketchup::Face).select { |face| face.normal.z > 0.99 }.max_by(&:area)
        raise 'A footing stage has no horizontal top face.' unless top
        points = top.vertices.map { |v| v.position.transform(piece.transformation) }
        center = Geom::Point3d.new(*(0..2).map { |i| points.sum { |p| p.to_a[i] } / points.length })
        distances = points.map { |p| (p-center).dot(axis) }
        {piece: piece, start: center.offset(axis, distances.min).transform(transform),
         finish: center.offset(axis, distances.max).transform(transform),
         corners: points.map { |p| p.transform(transform) }}
      end.tap { |rows| raise 'No footing stages were found.' if rows.empty? }
    end

    def inferred_top(model, row)
      # Include hidden construction so a presentation scene cannot change the datum.
      mid = Geom::Point3d.new(*row[:start].to_a.zip(row[:finish].to_a).map { |a,b| (a+b)/2 })
      samples = [mid] + row[:corners].map { |p| Geom::Point3d.new(*mid.to_a.zip(p.to_a).map { |a,b| a+(b-a)*0.98 }) }
      samples.filter_map do |sample|
        result = model.raytest([sample.offset(Z_AXIS, 1.mm), Z_AXIS], false)
        next unless result
        point, path = result
        host = path.find { |e| e.respond_to?(:get_attribute) && %w[wall floor slab ceiling].include?(e.get_attribute(D, 'kind')) }
        next unless host && !host.get_attribute(D, 'footing_infill_parent_pid')
        point.z.to_mm
      end.min
    end

    def start(footing)
      model = Sketchup.active_model
      rows = stages(footing)
      inferred = rows.map { |row| inferred_top(model, row) }
      values = UI.inputbox(['Construction', "Top elevation (#{MeasurementUnits.length_unit_label}; Auto follows the building above)"],
        [PROFILES.first, inferred.all? ? 'Auto' : 'Pick'], [PROFILES.join('|'), 'Auto|Pick'], 'SBG footing infill')
      return unless values
      profile, text = values
      raise 'Choose an available infill construction.' unless PROFILES.include?(profile)
      if text.to_s.strip.casecmp('Pick').zero?
        model.select_tool(TopPicker.new(footing, rows, profile))
        return
      end
      tops = text.to_s.strip.casecmp('Auto').zero? ? inferred : Array.new(rows.length, MeasurementUnits.parse_length_mm(text))
      raise 'The building underside was not found above every stage. Enter its top elevation.' if tops.any?(&:nil?)
      apply(model, footing, rows, profile, tops)
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    class TopPicker
      def initialize(footing, rows, profile)
        @footing, @rows, @profile = footing, rows, profile
        @input = Sketchup::InputPoint.new
      end

      def activate
        Sketchup.active_model.selection.clear
        Sketchup.active_model.selection.add(@footing)
        Sketchup.status_text = 'Footing infill: click the underside reference to set the top level. Esc cancels.'
      end

      def onMouseMove(_flags,x,y,view)
        @input.pick(view,x,y)
        view.tooltip = @input.tooltip if @input.valid?
        view.invalidate
      end

      def onLButtonDown(_flags,x,y,view)
        @input.pick(view,x,y)
        return unless @input.valid?
        FootingInfills.apply(Sketchup.active_model,@footing,@rows,@profile,Array.new(@rows.length,@input.position.z.to_mm))
        Sketchup.active_model.select_tool(nil)
      rescue StandardError => error
        UI.messagebox(error.message)
      end

      def draw(view)
        @input.draw(view) if @input.valid?
      end

      def onCancel(_reason,_view)
        Sketchup.active_model.select_tool(nil)
      end
    end

    def apply(model, footing, rows, profile, tops, manage_operation: true)
      operation_started = false
      thickness = Catalogue.walls.fetch(profile)[:thickness].to_mm
      raise 'The selected construction is wider than this footing.' if thickness > JSON.parse(footing.get_attribute(D,'footing_spec_json')).fetch('width_mm') + 0.1
      raise 'Top elevations must be finite and at or above every footing stage.' unless tops.length == rows.length && rows.zip(tops).all? { |row,z| z.finite? && z >= row[:start].z.to_mm - 0.1 }
      existing = model.entities.grep(Sketchup::Group).select { |g| g.get_attribute(D, 'footing_infill_parent_pid') == footing.persistent_id }
      raise 'This footing already has infill. Edit the existing infill walls instead.' unless existing.empty?
      model.start_operation('Add SBG footing infill', true) if manage_operation
      operation_started = manage_operation
      created = rows.zip(tops).filter_map do |row,z|
        height = z - row[:start].z.to_mm
        next if height <= 0.1
        wall = Generators.create_wall(model, profile, height, 'Left', points: [row[:start], row[:finish]])
        wall.name = "Footing infill — #{row[:piece].name}"
        wall.set_attribute(D, 'footing_infill_parent_pid', footing.persistent_id)
        wall.set_attribute(D, 'footing_infill_stage_pid', row[:piece].persistent_id)
        wall.set_attribute(D, 'footing_infill_json', {'heights_mm'=>[height,height], 'plane_mm'=>[height,0,0]}.to_json)
        SkillionWallInfills.build(model, wall)
        level = footing.get_attribute(D, 'level_id')
        wall.set_attribute(D, 'level_id', level) if level
        BuildingContext.stamp(wall, BuildingContext.inherited(model, footing)) if defined?(BuildingContext)
        wall
      end
      raise 'No space remains above these footing stages.' if created.empty?
      model.commit_operation if manage_operation
      operation_started = false
      model.selection.clear
      model.selection.add(created)
      created
    rescue StandardError
      model.abort_operation if operation_started
      raise
    end
  end
end
