# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'annotation_standard'

module SolidBuildingGroupBuild
  # Read-only guards. Approval is explicit; verification never replaces a baseline.
  module ApprovedDrawingStandard
    VERSION = 'SBG-approved-2026-09-16'.freeze
    LABEL_DICTIONARY = 'SBG_Approved_Labels'.freeze

    def self.label_signature(group)
      walk = lambda do |entities|
        entities.map do |entity|
          material = entity.respond_to?(:material) && entity.material ? entity.material.color.to_a : nil
          case entity
          when Sketchup::Edge
            ['edge', entity.start.position.to_a, entity.end.position.to_a, entity.hidden?, material]
          when Sketchup::Face
            ['face', entity.vertices.map { |v| v.position.to_a }, material, entity.back_material&.color&.to_a]
          when Sketchup::Group
            ['group', entity.transformation.to_a, walk.call(entity.entities)]
          end
        end
      end
      Digest::SHA256.hexdigest(JSON.generate([group.transformation.to_a, group.layer.name, walk.call(group.entities)]))
    end

    def self.verify_labels!(model)
      rows = JSON.parse(model.get_attribute(LABEL_DICTIONARY, 'snapshot', '[]'))
      rows.each do |row|
        group = model.find_entity_by_persistent_id(row.fetch('pid'))
        unless group && group.valid? && label_signature(group) == row.fetch('signature')
          raise "Approved label changed or missing: #{row['name']}. Review with the project owner; do not replace the approval automatically."
        end
      end
      rows.length
    end

    def self.verify_scene_tags!(model)
      model.pages.each do |page|
        key = page.get_attribute('solid_building_group_build', 'scene_key')
        model.layers.each do |tag|
          expected = if tag.name == 'SB_ROOF_LOWER_PLAN_LINES'
                       %w[plan_1 roof_plan].include?(key)
                     elsif tag.name.start_with?('SBG Overhead - Plan ')
                       key == "plan_#{tag.name.delete_prefix('SBG Overhead - Plan ')}"
                     else
                       next
                     end
          # Page#layers stores overrides of the tag default, not visible tags.
          default_visible = (tag.page_behavior & LAYER_HIDDEN_BY_DEFAULT).zero?
          saved_visible = page.layers.include?(tag) ? !default_visible : default_visible
          raise "Annotation tag visibility differs from approval on #{page.name}: #{tag.name}" unless saved_visible == expected
        end
      end
      true
    end

    def self.verify_model!(model)
      count = verify_labels!(model)
      verify_scene_tags!(model)
      { version: VERSION, approved_labels_checked: count, new_project_visual_review_required: count.zero? }
    end

    def self.verify_document!(document, model)
      verify_model!(model)
      AnnotationStandard.verify_dimensions!(document)
      true
    end
  end
end
