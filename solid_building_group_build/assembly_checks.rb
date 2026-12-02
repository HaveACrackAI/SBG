# frozen_string_literal: true
require_relative 'tag_standard'

module SolidBuildingGroupBuild
  # Geometry checks run on temporary copies and roll back every case. A pass
  # proves the sampled host opening is clear, not product or structural approval.
  module AssemblyChecks
    extend self

    SCENE_MODES = %i[
      presentation plan roof_plan elevation section structure
      structure_no_roof roof_structure floor_structure bearers_joists
      site_plan landscape_plan site_analysis site_management shadow
    ].freeze

    def nested_tag_names(entity)
      children = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
      names = []
      children.each do |child|
        names << child.layer.name unless child.layer.name == 'Layer0'
        if child.is_a?(Sketchup::Group) || child.is_a?(Sketchup::ComponentInstance)
          names.concat(nested_tag_names(child))
        end
      end
      names.uniq
    end

    # Read-only audit used before deployment and after every migration. It does
    # not rename tags, move entities, change scenes or save the model.
    def tag_contract(model)
      tags = model.layers.to_a.reject { |tag| tag.name == 'Layer0' }
      unknown = tags.map(&:name).select do |name|
        name.start_with?('SB_') && TagStandard.folder_name_for(name).nil?
      end
      wrong_folder = tags.filter_map do |tag|
        expected = TagStandard.folder_name_for(tag.name)
        next unless expected
        actual = tag.respond_to?(:folder) ? tag.folder&.name : nil
        { tag: tag.name, expected: expected, actual: actual } unless actual == expected
      end
      roots = model.entities.grep(Sketchup::Group) + model.entities.grep(Sketchup::ComponentInstance)
      controlled_containers = roots.filter_map do |entity|
        children = nested_tag_names(entity)
        next if children.empty? || entity.layer.name == 'Layer0'
        { id: entity.persistent_id, name: entity.name, parent_tag: entity.layer.name, child_tags: children.sort }
      end
      assembly_containers = roots.filter_map do |entity|
        next unless entity.get_attribute(TagStandard::DICTIONARY, 'kind')
        next if nested_tag_names(entity).empty?
        next if entity.layer.name == 'Layer0'
        { id: entity.persistent_id, name: entity.name, tag: entity.layer.name }
      end
      uncovered = tags.map(&:name).filter_map do |name|
        results = SCENE_MODES.product([nil, 0, 1]).map do |mode, level|
          TagStandard.scene_visible?(name, mode, level)
        end
        name unless results.all? { |value| value == true || value == false }
      end
      hidden_tag_controlled = roots.filter_map do |entity|
        next unless TagStandard.tag_controlled?(entity) && entity.hidden?
        { id: entity.persistent_id, name: entity.name, tag: entity.layer.name }
      end
      {
        tag_count: tags.length,
        folder_count: model.layers.respond_to?(:count_folders) ? model.layers.count_folders : nil,
        unknown_standard_tags: unknown.sort,
        legacy_tags_present: (tags.map(&:name) & TagStandard::LEGACY_TAGS).sort,
        wrong_folder_assignments: wrong_folder,
        double_controlled_containers: controlled_containers,
        tagged_assembly_containers: assembly_containers,
        scene_contract_uncovered: uncovered,
        hidden_tag_controlled: hidden_tag_controlled,
        passed: unknown.empty? && wrong_folder.empty? && controlled_containers.empty? &&
          assembly_containers.empty? && uncovered.empty? && hidden_tag_controlled.empty?
      }
    end

    def tag_contract_summary(model)
      result = tag_contract(model)
      {
        tag_count: result[:tag_count],
        folder_count: result[:folder_count],
        unknown_standard_tag_count: result[:unknown_standard_tags].length,
        legacy_tag_count: result[:legacy_tags_present].length,
        wrong_folder_count: result[:wrong_folder_assignments].length,
        double_controlled_container_count: result[:double_controlled_containers].length,
        tagged_assembly_container_count: result[:tagged_assembly_containers].length,
        scene_contract_uncovered_count: result[:scene_contract_uncovered].length,
        hidden_tag_controlled_count: result[:hidden_tag_controlled].length,
        passed: result[:passed]
      }
    end

    def faces(entities, transform = Geom::Transformation.new, output = [])
      entities.each do |entity|
        if entity.is_a?(Sketchup::Face)
          output << [entity, transform]
        elsif entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          children = entity.is_a?(Sketchup::Group) ? entity.entities : entity.definition.entities
          faces(children, transform * entity.transformation, output)
        end
      end
      output
    end

    def opening_obstructions(wall, opening)
      g = Generators
      points = g.wall_points(wall)
      thickness = SegmentWalls.profile(wall,opening['segment_index'].to_i)[:thickness]
      sign = wall.get_attribute(g::DICTIONARY, 'external_side') == 'Left' ? 1 : -1
      path = SegmentWalls.path(wall,:outer)
      index = opening.fetch('segment_index').to_i
      direction = (path[index + 1] - path[index]).normalize
      inward = Geom::Vector3d.new(direction.y * sign, -direction.x * sign, 0)
      base = path[index].offset(direction, opening.fetch('offset_mm').to_f.mm)
      width = opening.fetch('width_mm').to_f
      height = opening.fetch('height_mm').to_f
      sill = opening.fetch('sill_mm').to_f
      host_faces = faces(wall.entities)
      hits = []
      [1, 25, width / 2, width - 25, width - 1].uniq.each do |x|
        [1, 25, height / 2, height - 1].uniq.each do |z|
          sample = base.offset(direction, x.mm) + Geom::Vector3d.new(0, 0, (sill + z).mm)
          host_faces.each do |face, transform|
            inverse = transform.inverse
            line = [sample.transform(inverse), inward.transform(inverse)]
            hit = Geom.intersect_line_plane(line, face.plane)
            next unless hit && face.classify_point(hit) == Sketchup::Face::PointInside
            depth = (hit.transform(transform) - sample).dot(inward).to_mm
            hits << { x_mm: x, z_mm: z, depth_mm: depth.round(3) } if depth > -0.1 && depth < thickness.to_mm + 0.1
          end
        end
      end
      hits.uniq
    end

    def check_family(model, source_wall, kind, family, segment = 0)
      raise ArgumentError, 'Exit component editing before running assembly checks.' if model.active_path
      model.start_operation("SBG temporary check #{family}", true)
      begin
        wall = model.entities.add_group
        source_wall.attribute_dictionary(Generators::DICTIONARY).each_pair do |key, value|
          wall.set_attribute(Generators::DICTIONARY, key, value)
        end
        wall.set_attribute(Generators::DICTIONARY, 'openings_json', '[]')
        Generators.rebuild_wall(model, wall)
        if kind == 'window'
          assembly = Generators.insert_window(model, wall, 1800, 1200, 900,
            segment_index: segment, options: { 'window_type' => family })
        else
          assembly = Generators.insert_door(model, wall, 2400, 2100, 0,
            segment_index: segment, options: { 'door_type' => family })
        end
        opening = Generators.wall_openings(wall).last
        obstructions = opening_obstructions(wall, opening)
        sashes = assembly.entities.grep(Sketchup::Group).select { |g| g.get_attribute(Generators::DICTIONARY, 'role') == 'window_sash' }
        moving = sashes.select { |g| g.get_attribute(Generators::DICTIONARY, 'open_transform') }
        restored = nil
        unless moving.empty?
          closed = moving.map { |g| g.transformation.to_a }
          WindowSashes.toggle(assembly)
          raise 'Opening interaction did not move a sash' unless moving.each_with_index.any? { |g, i| g.transformation.to_a != closed[i] }
          WindowSashes.toggle(assembly)
          restored = moving.each_with_index.all? { |g, i| g.transformation.to_a == closed[i] }
          raise 'Opening interaction failed to restore closed position' unless restored
        end
        { kind: kind, family: family, segment: segment, generated: assembly.valid?,
          host_clear: obstructions.empty?, obstruction_count: obstructions.length,
          sample_hits: obstructions.first(3), face_count: faces(assembly.entities).length,
          sash_count: sashes.length, moving_sashes: moving.length, close_restored: restored,
          scope: 'Generation and sampled host clearance only; appearance and operation require separate tests' }
      rescue StandardError => error
        { kind: kind, family: family, segment: segment, generated: false,
          error: "#{error.class}: #{error.message}" }
      ensure
        model.abort_operation
      end
    end
  end
end
