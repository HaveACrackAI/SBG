# frozen_string_literal: true
require_relative 'tag_standard'
require_relative 'assembly_checks'

module SolidBuildingGroupBuild
  # Controlled, reversible migration for an existing model. The default is a
  # read-only plan; apply! must only be used after the model backup gate passes.
  module TagMigration
    extend self

    def roots(model)
      model.entities.grep(Sketchup::Group) + model.entities.grep(Sketchup::ComponentInstance)
    end

    def nested_tag_names(entity)
      AssemblyChecks.nested_tag_names(entity)
    end

    def plan(model)
      folder_moves = model.layers.to_a.filter_map do |tag|
        expected = TagStandard.folder_name_for(tag.name)
        next unless expected
        actual = tag.respond_to?(:folder) ? tag.folder&.name : nil
        { tag: tag.name, from: actual, to: expected } unless actual == expected
      end
      container_moves = roots(model).filter_map do |entity|
        child_tags = nested_tag_names(entity)
        next if child_tags.empty? || entity.layer.name == 'Layer0'
        {
          id: entity.persistent_id,
          name: entity.name,
          from: entity.layer.name,
          to: 'Layer0',
          child_tags: child_tags.sort
        }
      end
      {
        folder_moves: folder_moves,
        container_moves: container_moves,
        legacy_tags_retained: (model.layers.map(&:name) & TagStandard::LEGACY_TAGS).sort,
        deletes: [],
        renames: []
      }
    end

    def perform!(model, changes)
      changes[:folder_moves].each do |move|
        tag = model.layers[move[:tag]]
        tag.folder = TagStandard.folder(model, move[:to])
      end
      by_id = roots(model).to_h { |entity| [entity.persistent_id, entity] }
      changes[:container_moves].each do |move|
        entity = by_id[move[:id]]
        entity.layer = model.layers[0] if entity&.valid?
      end
    end

    def apply!(model)
      changes = plan(model)
      model.start_operation('SBG standardise tag structure', true)
      begin
        perform!(model, changes)
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      changes.merge(after: AssemblyChecks.tag_contract(model))
    end

    def verify_reversible(model)
      changes = plan(model)
      before = {
        folders: model.layers.respond_to?(:count_folders) ? model.layers.count_folders : nil,
        containers: changes[:container_moves].to_h { |move| [move[:id], move[:from]] }
      }
      during = nil
      model.start_operation('SBG temporary tag migration check', true)
      begin
        perform!(model, changes)
        during = AssemblyChecks.tag_contract_summary(model)
      ensure
        model.abort_operation
      end
      after_plan = plan(model)
      after = {
        folders: model.layers.respond_to?(:count_folders) ? model.layers.count_folders : nil,
        containers: after_plan[:container_moves].to_h { |move| [move[:id], move[:from]] }
      }
      {
        proposed: {
          folder_moves: changes[:folder_moves].length,
          container_moves: changes[:container_moves].length,
          deletes: changes[:deletes].length,
          renames: changes[:renames].length
        },
        migrated_contract: during,
        rollback_restored: before == after
      }
    end
  end
end
