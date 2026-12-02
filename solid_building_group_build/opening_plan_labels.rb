# frozen_string_literal: true
require 'json'
require_relative 'annotation_standard'
require_relative 'opening_label_content'
module SolidBuildingGroupBuild
  module OpeningPlanLabels
    extend self
    D = 'SBG_Opening_Plan_Label'
    K = 'solid_building_group_build'
    PLACEMENT_VERSION = 'SBG-approved-visible-clearance-2026-09-21'.freeze
    WINDOW_OFFSET_MM = 495.0
    DOOR_OFFSET_MM = 332.0
    RECESSED_DOOR_OFFSET_MM = 232.0
    SQUARE_SET_OFFSET_MM = 432.0
    OWNERSHIP = 'opening-owned'.freeze

    def frame(source)
      source.entities.grep(Sketchup::Group).find { |e| e.name.match?(/Window frame|Door jamb|Door frame/i) }
    end

    def readable_axis_angle(source, frame_group, spec = nil)
      if frame_group
        local_axis = frame_group.bounds.width > frame_group.bounds.height ? X_AXIS : Y_AXIS
        axis = local_axis.transform(source.transformation)
      elsif spec && (pair = host_segment(source, spec))
        axis = pair[1] - pair[0]
      else
        bounds = source.bounds
        local_axis = bounds.width > bounds.height ? X_AXIS : Y_AXIS
        axis = local_axis.transform(source.transformation)
      end
      axis.z = 0
      axis.normalize!
      angle = Math.atan2(axis.y, axis.x)
      angle -= Math::PI if angle > Math::PI / 2.0 + 0.01
      angle += Math::PI if angle < -Math::PI / 2.0 - 0.01
      angle
    end

    def host_segment(source, spec)
      host = Generators.host_wall_for(Sketchup.active_model, source)
      return unless host
      pair = SegmentWalls.path(host, :outer)[spec['segment_index'].to_i, 2]
      return unless pair&.length == 2
      # SegmentWalls paths are already stored in model coordinates. Applying
      # the host transform again sends labels to a mirrored, distant point.
      pair
    end

    def frame_centre(source, frame_group, spec = nil)
      return frame_group.bounds.center.transform(source.transformation) if frame_group
      if spec && (pair = host_segment(source, spec))
        a, b = pair
        direction = b - a
        if direction.length > 0.1.mm
          direction.normalize!
          centre = a.offset(direction, (spec['offset_mm'].to_f + spec['width_mm'].to_f / 2.0).mm)
          centre.z = source.bounds.center.z
          return centre
        end
      end
      source.bounds.center
    end

    def placement_direction(source, frame_group, spec, existing_origin = nil)
      centre = frame_centre(source, frame_group, spec)
      children = source.entities.grep(Sketchup::Group)
      vector = nil
      if spec['kind'] == 'window'
        local_centre = frame_group ? frame_group.bounds.center : source.bounds.center
        sill = children.find { |e| e.name.start_with?('SB Brick window sill') }
        arch = children.find { |e| e.name.match?(/architrave/i) }
        local_vector = sill ? sill.bounds.center - local_centre : (arch ? local_centre - arch.bounds.center : nil)
        vector = local_vector.transform(source.transformation) if local_vector && local_vector.length > 0.1.mm
      elsif %w[internal_hinged cavity square_set].include?(spec['door_type'])
        # Internal door and square-set labels are centred along the opening.
        # A swing, when present, is used only to choose which side of the wall
        # receives the label; its diagonal must not pull the label sideways.
        if frame_group
          local_axis = frame_group.bounds.width > frame_group.bounds.height ? X_AXIS : Y_AXIS
          axis = local_axis.transform(source.transformation)
        elsif (pair = host_segment(source, spec))
          axis = pair[1] - pair[0]
        else
          axis = source.transformation.xaxis
        end
        axis.z = 0
        axis.normalize!
        normal = Geom::Vector3d.new(-axis.y, axis.x, 0)
        normal.normalize!
        swing = children.find { |e| e.name.start_with?('SB Door swing') }
        guide = swing.bounds.center.transform(source.transformation) - centre if swing
        guide ||= existing_origin - centre if existing_origin
        normal.reverse! if guide && guide.length > 0.1.mm && guide.dot(normal) < 0
        vector = normal
      else
        swing = children.find { |e| e.name.start_with?('SB Door swing') }
        vector = swing.bounds.center.transform(source.transformation) - centre if swing
      end
      if (!vector || vector.length < 0.1.mm) && existing_origin
        vector = existing_origin - centre
      end
      if !vector || vector.length < 0.1.mm
        vector = source.transformation.yaxis.reverse
      end
      vector.z = 0
      raise "Ambiguous label side for #{spec['label']}" if vector.length < 0.1.mm
      vector.normalize!
      vector
    end

    def approved_offset(spec)
      return WINDOW_OFFSET_MM if spec['kind'] == 'window'
      return SQUARE_SET_OFFSET_MM if spec['door_type'] == 'square_set'
      spec['door_type'] == 'cavity' ? RECESSED_DOOR_OFFSET_MM : DOOR_OFFSET_MM
    end

    def place_to_standard(group, source, spec)
      frame_group = frame(source)
      centre = frame_centre(source, frame_group, spec)
      direction = placement_direction(source, frame_group, spec, group.transformation.origin)
      target = centre.offset(direction, approved_offset(spec).mm)
      current_world = source.transformation * group.transformation
      target.z = current_world.origin.z
      angle = readable_axis_angle(source, frame_group, spec)
      world = Geom::Transformation.translation(target.to_a) * Geom::Transformation.rotation(ORIGIN, Z_AXIS, angle)
      group.transformation = source.transformation.inverse * world
      group.set_attribute(D, 'frame_offset_mm', approved_offset(spec))
      group.set_attribute(D, 'placement_rule', PLACEMENT_VERSION)
      group.set_attribute(D, 'placement_reviewed', false)
    end

    def stored_transform(spec)
      values = spec['plan_label_transform']
      return unless values.is_a?(Array) && values.length == 16
      Geom::Transformation.new(values.map { |value| Float(value) })
    rescue ArgumentError, TypeError
      nil
    end

    def persist_spec(source, spec, model)
      key = spec['kind'] == 'window' ? 'window_spec_json' : 'door_spec_json'
      source.set_attribute(K, key, spec.to_json)
      host = Generators.host_wall_for(model, source)
      return unless host
      openings = Generators.wall_openings(host)
      index = openings.index { |opening| opening['id'] == spec['id'] }
      return unless index
      openings[index] = spec
      host.set_attribute(K, 'openings_json', openings.to_json)
    end

    def top_level_candidate(model, source, spec)
      labels = model.entities.grep(Sketchup::Group).select { |group| group.get_attribute(D, 'source_pid') }
      labels.find { |group| group.get_attribute(D, 'source_pid') == source.persistent_id } ||
        labels.find { |group| group.get_attribute(D, 'opening_id') == spec['id'] } ||
        begin
          matches = labels.select { |group| group.get_attribute(D, 'text') == spec['label'] }
          matches.one? ? matches.first : nil
        end
    end

    def owned_label(source)
      source.entities.grep(Sketchup::Group).find { |group| group.get_attribute(D, 'ownership') == OWNERSHIP }
    end

    def floor_name(source,host,model)
      setup=JSON.parse(model.get_attribute(K,'trace_setup_json','{}'))
      levels=Array(setup['levels']).sort_by { |level| level['rl_mm'].to_f }
      level_id=source.get_attribute(K,'level_id') || host.get_attribute(K,'level_id') || host.get_attribute(K,'external_envelope_level_id')
      index=levels.index { |level| level['id'].to_s==level_id.to_s } unless level_id.to_s.empty?
      if index.nil?
        base=SceneTool.base(host,SceneTool.roots(model))
        return base>2000 ? 'First Floor' : 'Ground Floor' if levels.empty?
        index=levels.each_index.min_by { |i| (levels[i]['rl_mm'].to_f-base).abs }
      end
      index.zero? ? 'Ground Floor' : 'First Floor'
    end

    # The plan annotation belongs to its opening assembly. Its local transform
    # is stored with the opening spec, so rebuilding a door or window cannot
    # orphan the label or reset an approved manual offset.
    def sync_source(source, spec, model = Sketchup.active_model)
      raise 'Opening source was removed' unless source&.valid?
      host = Generators.host_wall_for(model, source)
      raise "Missing host for #{spec['label']}" unless host
      level = floor_name(source,host,model)
      tag = model.layers["Opening Labels - #{level}"] || model.layers.add("Opening Labels - #{level}")
      group = owned_label(source)
      legacy = group ? nil : top_level_candidate(model, source, spec)
      local_transform = stored_transform(spec)
      local_transform ||= source.transformation.inverse * legacy.transformation if legacy
      fresh = group.nil?
      group ||= source.entities.add_group
      group.name = "Plan label - #{spec['label']}"
      group.layer = tag
      group.set_attribute(D, 'ownership', OWNERSHIP)
      group.set_attribute(D, 'opening_id', spec['id'])
      group.set_attribute(D, 'text', spec['label'])
      group.set_attribute(D, 'level', level)
      rebuild_lettering(group, spec, model)
      if local_transform
        group.transformation = local_transform
      elsif fresh
        frame_group = frame(source)
        q = frame_centre(source, frame_group, spec)
        q.z = (SceneTool.base(host, SceneTool.roots(model)) + 1850).mm
        group.transformation = source.transformation.inverse * Geom::Transformation.translation(q.to_a)
        place_to_standard(group, source, spec)
      end
      spec['plan_label_transform'] = group.transformation.to_a
      persist_spec(source, spec, model)
      legacy.erase! if legacy&.valid?
      expected = OpeningLabelContent.details(spec)
      actual = group.get_attribute(D, 'details')
      raise "Opening label audit failed for #{spec['label']}: expected #{expected}, found #{actual}" unless actual == expected
      group
    end

    def rebuild_lettering(group, spec, model)
      group.entities.clear!
      group.entities.add_3d_text(spec['label'], TextAlignCenter, AnnotationStandard::LABEL_FONT,
        AnnotationStandard::LABEL_BOLD, AnnotationStandard::LABEL_ITALIC,
        AnnotationStandard::OPENING_LABEL_HEIGHT_MM.mm, 0.1.mm, 0, true, 0)
      b=group.definition.bounds
      group.entities.transform_entities(Geom::Transformation.translation([-b.center.x,-b.center.y,-b.min.z]),group.entities.to_a)
      red=model.materials['SBG Plan Label Red'] || model.materials.add('SBG Plan Label Red')
      red.color=Sketchup::Color.new(*AnnotationStandard::OPENING_RGB)
      group.entities.grep(Sketchup::Face).each{|f|f.material=red;f.back_material=red}
      group.entities.grep(Sketchup::Edge).each{|e|e.material=red;e.hidden=false}
      group.delete_attribute(D,'details')
      OpeningLabelContent.apply(group,spec)
      group.set_attribute('SBG_Plan_Lettering','style',AnnotationStandard::VERSION)
      group.set_attribute('SBG_Plan_Lettering','size_revision',AnnotationStandard::LABEL_SIZE_REVISION)
    end

    # Refreshes and migrates legacy top-level labels into their opening owners.
    def refresh(m = Sketchup.active_model)
      raise 'Exit group editing first' if m.active_path
      sources = m.entities.grep(Sketchup::Group).filter_map do |g|
        raw = g.get_attribute(K, 'window_spec_json') || g.get_attribute(K, 'door_spec_json')
        next unless raw
        s = JSON.parse(raw)
        next if s['label'].to_s.empty?
        [g, s]
      end
      result = []
      m.start_operation('Refresh floor-plan opening labels', true)
      begin
        sources.each do |source, spec|
          result << sync_source(source, spec, m)
        end
        m.pages.each do |page|
          ['Ground Floor', 'First Floor'].each do |level|
            tag = m.layers["Opening Labels - #{level}"]
            next unless tag
            page.set_visibility(tag, page.name.downcase == "#{level.downcase} plan")
          end
        end
        ['Ground Floor', 'First Floor'].each do |level|
          tag = m.layers["Opening Labels - #{level}"]
          tag.visible = m.pages.selected_page&.name.to_s.downcase == "#{level.downcase} plan" if tag
        end
        m.commit_operation
      rescue Exception
        m.abort_operation
        raise
      end
      legacy = m.entities.grep(Sketchup::Group).select { |g| g.get_attribute(D, 'source_pid') }
      raise "#{legacy.length} legacy opening labels remain after migration" unless legacy.empty?
      result.map { |g| {label:g.get_attribute(D,'text'), level:g.get_attribute(D,'level'), pid:g.persistent_id, ownership:g.get_attribute(D,'ownership')} }
    end

    def install_menu(menu = nil)
      return if @menu_installed
      return unless menu
      SolidBuildingGroupBuild.add_menu_command(menu, 'Refresh opening plan labels', 'edit.svg') do
        refresh
      end
      @menu_installed = true
    end
  end
end
