# frozen_string_literal: true

module SolidBuildingGroupBuild
  module ArchitecturalSearchableLabels
    extend self
    D = 'solid_building_group_build'
    OWNER = 'SBG Searchable Plan Labels'

    def visible?(entity, scene)
      raise 'Floor plan must save tag visibility' unless scene.layers
      default = (entity.layer.page_behavior & LAYER_HIDDEN_BY_DEFAULT).zero?
      tagged = scene.layers.include?(entity.layer) ? !default : default
      folder = entity.layer.folder
      while folder
        return false if Array(scene.layer_folders).include?(folder)
        folder = folder.folder
      end
      tagged && scene.get_drawingelement_visibility(entity)
    end

    def lettering_bounds(group)
      bounds = Geom::BoundingBox.new
      group.definition.entities.grep(Sketchup::Edge).each { |edge| bounds.add(edge.bounds) }
      bounds.valid? ? bounds : nil
    end

    def records(model, scene)
      rows = []
      add = lambda do |group, transform, text, key, rgb|
        bounds = lettering_bounds(group)
        next if text.to_s.empty? || !bounds
        rows << { text: text.to_s, bounds: bounds, transform: transform, key: key, rgb: rgb }
      end
      walk = lambda do |entities, transform, path, library|
        entities.each do |entity|
          next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          next unless visible?(entity, scene)
          world = transform * entity.transformation
          ids = path + [entity.persistent_id]
          key = ids.join('/')
          in_library = library || entity.get_attribute(D, 'kind') == 'library_component'
          if entity.get_attribute('SBG_Opening_Plan_Label', 'ownership') == 'opening-owned'
            add.call(entity, world, entity.get_attribute('SBG_Opening_Plan_Label', 'text'), key + '/mark', AnnotationStandard::OPENING_RGB)
            detail = entity.definition.entities.grep(Sketchup::Group).find { |child| child.name == 'SBG opening type and size' }
            if detail && visible?(detail, scene)
              add.call(detail, world * detail.transformation, entity.get_attribute('SBG_Opening_Plan_Label', 'details'), key + '/details', AnnotationStandard::OPENING_RGB)
            end
          elsif entity.get_attribute('SBG_Room_Reference', 'kind') == 'room_label'
            add.call(entity, world, entity.get_attribute('SBG_Room_Reference', 'room_name'), key, AnnotationStandard::ROOM_RGB)
          elsif entity.get_attribute(D, 'kind') == 'plan_level_marker'
            text_group = entity.definition.entities.grep(Sketchup::Group).find { |child| lettering_bounds(child) }
            if text_group && visible?(text_group, scene)
              add.call(text_group, world * text_group.transformation, entity.get_attribute(D, 'rl_text'), key, AnnotationStandard::ROOM_RGB)
            end
          elsif in_library && entity.name.start_with?('Plan label - ')
            add.call(entity, world, entity.name.delete_prefix('Plan label - '), key, AnnotationStandard::ROOM_RGB)
          elsif in_library && entity.name == 'Linen label'
            add.call(entity, world, 'Linen', key, AnnotationStandard::ROOM_RGB)
          else
            walk.call(entity.definition.entities, world, ids, in_library)
          end
        end
      end
      walk.call(model.entities, Geom::Transformation.new, [], false)
      rows
    end

    def projected(row, viewport)
      bounds = row.fetch(:bounds)
      world = row.fetch(:transform)
      centre = viewport.model_to_paper_point(bounds.center.transform(world))
      a = viewport.model_to_paper_point(Geom::Point3d.new(bounds.min.x, bounds.center.y, bounds.min.z).transform(world))
      b = viewport.model_to_paper_point(Geom::Point3d.new(bounds.max.x, bounds.center.y, bounds.min.z).transform(world))
      c = viewport.model_to_paper_point(Geom::Point3d.new(bounds.center.x, bounds.min.y, bounds.min.z).transform(world))
      d = viewport.model_to_paper_point(Geom::Point3d.new(bounds.center.x, bounds.max.y, bounds.min.z).transform(world))
      width = a.distance(b)
      height = c.distance(d)
      return if width < 0.000001 || height < 0.000001
      clip = viewport.clip_mask ? viewport.clip_mask.bounds : viewport.bounds
      corners = 8.times.map { |index| viewport.model_to_paper_point(bounds.corner(index).transform(world)) }
      xs = corners.map(&:x); ys = corners.map(&:y)
      return if xs.min < clip.upper_left.x || xs.max > clip.lower_right.x || ys.min < clip.upper_left.y || ys.max > clip.lower_right.y
      { centre: centre, angle: Math.atan2(b.y - a.y, b.x - a.x), size: height * 72.0 / 0.7 }
    end

    def build(document, page, viewport, model, scene)
      raise 'Searchable labels require an orthographic floor plan' if viewport.perspective?
      rows = records(model, scene).filter_map { |row| placement = projected(row, viewport); [row, placement] if placement }
      text_layer = document.layers.find { |layer| layer.name == OWNER } || document.layers.add(OWNER, false)
      paper_layer = document.layers.find { |layer| layer.name == OWNER + ' Background' } || document.layers.add(OWNER + ' Background', false)
      document.layers.reorder(text_layer, 0)
      document.layers.reorder(paper_layer, 1)
      scene_key = scene.get_attribute(D, 'scene_key')
      previous = viewport.group
      previous.ungroup if previous && previous.get_attribute(OWNER, 'drawing_group') == scene_key
      page.entities.to_a.each do |entity|
        document.remove_entity(entity) if entity.get_attribute(OWNER, 'scene_key') == scene_key
      end
      children = [viewport]
      rows.each do |row, placement|
        text = Layout::FormattedText.new(row[:text], placement[:centre], Layout::FormattedText::ANCHOR_TYPE_CENTER_CENTER)
        style = Layout::Style.new
        style.font_family = AnnotationStandard::LABEL_FONT
        style.font_size = placement[:size]
        style.text_bold = AnnotationStandard::LABEL_BOLD
        style.text_italic = AnnotationStandard::LABEL_ITALIC
        style.text_alignment = Layout::Style::ALIGN_CENTER
        style.text_color = Sketchup::Color.new(*row[:rgb])
        text.style = style
        text.transform!(Geom::Transformation2d.rotation(placement[:centre], placement[:angle]))
        text.set_attribute(OWNER, 'scene_key', scene_key)
        text.set_attribute(OWNER, 'source_key', row[:key])
        document.add_entity(text, text_layer, page)
        children << text
      end
      # Cover only the new underlay; every original drawing layer stays above it.
      background = Layout::Rectangle.new(viewport.clip_mask ? viewport.clip_mask.bounds : viewport.bounds)
      style = Layout::Style.new
      style.stroked = false; style.solid_filled = true; style.fill_color = Sketchup::Color.new('white')
      background.style = style
      background.set_attribute(OWNER, 'scene_key', scene_key)
      document.add_entity(background, paper_layer, page)
      children << background
      drawing = Layout::Group.new(children)
      drawing.set_attribute(OWNER, 'drawing_group', scene_key)
      page.set_attribute(OWNER, 'label_count', rows.length)
      rows.length
    end
  end
end
