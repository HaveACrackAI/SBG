# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'cut_fill_plan'
require 'json'
require 'cgi'
require 'date'
require_relative 'opening_plan_labels'
require_relative 'overhead_plan_outlines'
require_relative 'approved_drawing_standard'
require_relative 'roof_plan_lines'
require_relative 'tag_standard'

module SolidBuildingGroupBuild
  module SceneTool
    extend self
    D = 'solid_building_group_build'

    def roots(m)
      documentation_kinds = %w[zone slab_footprint plan_level_marker plan_wet_area_grid trace_adjacent_outline]
      m.entities.select do |entity|
        next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        assembly_kind = entity.get_attribute(D, 'kind').to_s
        !assembly_kind.empty? && !documentation_kinds.include?(assembly_kind) &&
          entity.get_attribute(D, 'plan_graphics_source').to_s.empty?
      end
    end

    def kind(g)
      g.get_attribute(D, 'kind').to_s
    end

    def base(g, objects)
      host = Generators.host_wall_for(Sketchup.active_model,g)
      return base(host, objects) if host
      if kind(g) == 'wall'
        points = JSON.parse(g.get_attribute(D, 'centreline_mm', '[]'))
        return (Geom::Point3d.new(points.first.map(&:mm)).transform(g.transformation)).z.to_mm unless points.empty?
      end
      return g.get_attribute(D, 'floor_top_mm').to_f if kind(g) == 'floor' && g.get_attribute(D, 'floor_top_mm')
      g.bounds.min.z.to_mm
    end

    def levels(objects)
      # Storeys are defined by the main floor systems, not by every wall base.
      # Garage steps, balcony walls and roof-step infills otherwise create false
      # extra levels in the scene list.
      # Assembly containers are deliberately Untagged. Storey detection must
      # therefore use the floor assembly contract, never the root tag.
      upper = objects.select do |g|
        kind(g) == 'floor' &&
          JSON.parse(g.get_attribute(D, 'timber_floor_spec', '{}'))['type'] != 'Balcony bearer and joist'
      end
        .filter_map { |g| g.get_attribute(D, 'floor_top_mm') }
        .map { |z| z.to_f.round }
        .uniq
        .sort
      walls = objects.select do |g|
        kind(g) == 'wall' && g.layer.name !~ /Roof-step/i && g.name !~ /roof-step/i
      end
      counts = walls.group_by { |g| (base(g, objects) / 5.0).round * 5 }
      ground_pool = upper.empty? ? counts : counts.select { |z,_| z < upper.first - 500 }
      ground = ground_pool.max_by { |_z, groups| groups.length }&.first
      result = ([ground] + upper).compact.uniq.sort
      result.empty? ? walls.map { |g| base(g, objects).round }.uniq.sort : result
    end

    def normalize_cabinet_plan_stack(m)
      heights = ComponentBrowser.level_heights(m)
      m.entities.grep(Sketchup::ComponentInstance).each do |instance|
        name = instance.definition.name
        next unless name =~ /\AWalk-in Pantry(?:#\d+)?\z|\ASBG Washing Machine(?:#\d+)?\z/
        level_id = instance.get_attribute(D, 'level_id').to_s
        floor_z = heights[level_id]
        next unless floor_z
        unless instance.get_attribute(D, 'plan_stack_unique')
          instance.make_unique
          instance.set_attribute(D, 'plan_stack_unique', true)
        end
        index = instance.get_attribute(D, 'level_index', 0).to_i
        instance.definition.entities.grep(Sketchup::Group).each do |child|
          if name.start_with?('Walk-in Pantry') && child.name == '3D cabinetry'
            tag_name = index.zero? ? 'SB_GF_FITOUT_JOINERY' : "SB_L#{index}_FITOUT_JOINERY"
            child.layer = m.layers[tag_name] || m.layers.add(tag_name)
            child.hidden = false
          elsif name.start_with?('SBG Washing Machine')
            offset = {'Plan mask'=>4.0, 'Plan symbol - dashed footprint'=>6.0, 'Plan label - WM'=>8.0}[child.name]
            next unless offset
            z = child.bounds.min.transform(instance.transformation).z
            delta = Geom::Vector3d.new(0, 0, floor_z + offset.mm - z).transform(instance.transformation.inverse)
            child.transform!(Geom::Transformation.translation(delta))
          end
        end
        if name.start_with?('SBG Washing Machine')
          instance.set_attribute(D, 'placement_anchor', 'origin')
          instance.set_attribute(D, 'placement_offset_mm', (instance.transformation.origin.z - floor_z).to_mm)
        end
      end
    end

    def orient_robe_label(label, robe)
      b = robe.bounds
      axis = robe.transformation.xaxis
      angle = Math.atan2(axis.y, axis.x)
      angle -= Math::PI if angle > Math::PI / 2
      angle += Math::PI if angle < -Math::PI / 2
      point = Geom::Point3d.new(b.center.x, b.center.y, b.min.z + 8.mm)
      label.transformation = Geom::Transformation.translation(point.to_a) *
        Geom::Transformation.rotation(ORIGIN, Z_AXIS, angle)
    end

    def ensure_robe_labels(m)
      return unless defined?(ZoneStage)
      m.entities.grep(Sketchup::ComponentInstance).each do |robe|
        next unless robe.definition.name =~ /Framed Sliding Wardrobe/i
        next unless robe.get_attribute(D, 'kind') == 'library_component'
        pid = robe.persistent_id
        existing = m.entities.find { |e| e.get_attribute(D, 'robe_label_host_pid') == pid }
        if existing
          orient_robe_label(existing, robe)
          next
        end
        b = robe.bounds
        level_id = robe.get_attribute(D, 'level_id', 'ground-level')
        spec = {'id'=>"robe-#{pid}", 'name'=>'Robe', 'level_id'=>level_id,
          'level_rl_mm'=>b.min.z.to_mm,
          'outline_mm'=>[[b.min.x.to_mm,b.min.y.to_mm],[b.max.x.to_mm,b.min.y.to_mm],
            [b.max.x.to_mm,b.max.y.to_mm],[b.min.x.to_mm,b.max.y.to_mm]]}
        label = ZoneStage.build_room_label(m, spec)
        orient_robe_label(label, robe)
        label.set_attribute(D, 'robe_label_host_pid', pid)
        label.set_attribute(D, 'plan_graphics_source', 'robe_component_label')
      end
    end

    def normalize_plan_rl_markers(m)
      target_height = 220.0
      m.entities.grep(Sketchup::Group).each do |group|
        next unless group.get_attribute(D, 'kind') == 'plan_level_marker'
        height = group.bounds.height.to_mm
        next unless height.positive? && height < target_height - 0.5
        scale = target_height / height
        transform = Geom::Transformation.scaling(ORIGIN, scale, scale, 1.0)
        group.entities.transform_entities(transform, group.entities.to_a)
        group.set_attribute(D, 'approved_plan_marker_height_mm', target_height)
      end
    end

    def normalize_room_labels(m)
      walk=lambda do |entities|
        entities.grep(Sketchup::Group).each do |group|
          if group.get_attribute('SBG_Room_Reference','kind')=='room_label'
            next if group.get_attribute('SBG_Approved_Labels','approved')
            next if group.get_attribute('SBG_Plan_Lettering','size_revision')==AnnotationStandard::LABEL_SIZE_REVISION
            text=group.get_attribute('SBG_Room_Reference','room_name').to_s
            raise "Missing room label text: #{group.name}" if text.empty?
            group.entities.clear!
            group.entities.add_3d_text(text,TextAlignCenter,AnnotationStandard::LABEL_FONT,
              AnnotationStandard::LABEL_BOLD,AnnotationStandard::LABEL_ITALIC,
              AnnotationStandard::ROOM_LABEL_HEIGHT_MM.mm,0.1.mm,0,true,0)
            b=group.definition.bounds
            group.entities.transform_entities(Geom::Transformation.translation([-b.center.x,-b.center.y,-b.min.z]),group.entities.to_a)
            ink=m.materials['SBG Room Label Black'] || m.materials.add('SBG Room Label Black')
            ink.color=Sketchup::Color.new(*AnnotationStandard::ROOM_RGB)
            group.entities.grep(Sketchup::Face).each{|f|f.material=ink;f.back_material=ink}
            # Floor-plan styles rely on visible vector edges for crisp black
            # lettering. Hiding them makes the room names disappear even when
            # the filled text faces still exist.
            group.entities.grep(Sketchup::Edge).each{|e|e.hidden=false;e.material=ink}
            group.set_attribute('SBG_Plan_Lettering','style',AnnotationStandard::VERSION)
            group.set_attribute('SBG_Plan_Lettering','size_revision',AnnotationStandard::LABEL_SIZE_REVISION)
          else
            walk.call(group.entities)
          end
        end
      end
      walk.call(m.entities)
    end

    def label(i)
      i == 0 ? 'Ground floor' : (i == 1 ? 'First floor' : "Level #{i}")
    end

    def structural_tag?(name)
      TagStandard.structural_tag?(name)
    end

    def tag_visible_for_scene?(name, mode, level_index = nil)
      TagStandard.scene_visible?(name, mode, level_index)
    end

    def style(m, drawing, plan = false)
      key = plan ? 'plan' : (drawing ? 'drawing' : 'colour')
      selected = m.styles.find { |s| s.get_attribute(D, 'scene_style') == key }
      selected ||= m.styles['SBG Plan Documentation'] if plan
      unless selected
        # Plans need their own style. Reusing the ordinary Hidden Line style lets
        # another scene reload its filled section-cut settings and turns the wall
        # build-up back into one heavy black band.
        filename = if plan
          '00Default Style.style'
        elsif drawing
          '02HiddenLine.style'
        else
          '04Shaded with textures.style'
        end
        folder = File.join(ENV.fetch('PROGRAMDATA', 'C:/ProgramData'), 'SketchUp', "SketchUp #{Sketchup.version.to_i + 2000}", 'SketchUp', 'Styles', 'Default Styles')
        path = File.join(folder, filename)
        raise "SketchUp standard style not found: #{filename}" unless File.file?(path)
        m.styles.add_style(path, true)
        selected = m.styles.selected_style
        selected.name = if plan
          'SBG Plan Documentation'
        elsif drawing
          'SBG Drawing - Black and white'
        else
          'SBG Presentation - Colour'
        end
        selected.set_attribute(D, 'scene_style', key)
      end
      selected.set_attribute(D, 'scene_style', key)
      m.styles.selected_style = selected unless m.styles.selected_style == selected

      # A saved style can be edited or imported after it was first created.
      # Re-apply the approved plan rendering on every generation so an old
      # shaded/material style cannot be stored in a regenerated plan scene.
      ro = m.rendering_options
      %w[DrawGround DrawHorizon DisplaySketchAxes DisplaySectionPlanes DrawHidden DrawBackEdges DrawHiddenGeometry DrawHiddenObjects].each { |k| ro[k] = false }
      ro['BackgroundColor'] = Sketchup::Color.new(255,255,255)
      ro['DisplaySectionCuts'] = true
      ro['SectionCutFilled'] = !plan
      ro['SectionCutWidth'] = plan ? 1 : 2
      if plan
        ro['SectionCutDrawEdges'] = true
        ro['EdgeColorMode'] = 0
        ro['RenderMode'] = 1
        ro['DrawSilhouettes'] = false
        ro['DrawLineEnds'] = false
      end
      m.styles.update_selected_style
      m.active_view.refresh
    end

    def section(m, key, point, normal)
      plane = m.entities.grep(Sketchup::SectionPlane).find { |p| p.get_attribute(D, 'scene_cut') == key }
      existing = !plane.nil?
      plane ||= m.entities.add_section_plane(point, normal)
      plane.set_plane([point, normal]) unless existing && key.start_with?('section_')
      plane.name = "SBG #{key}"
      plane.set_attribute(D, 'scene_cut', key)
      plane.activate
      plane
    end

    def plan_cut_z(_m, level, height = 2000.0)
      # SBG plan standard: cut 2000 mm above each finished floor. Standard
      # window heads are 2100 mm, so this reliably intersects the windows.
      level + height
    end

    def camera(m, objects, direction, perspective = false)
      b = Geom::BoundingBox.new
      visible_objects = objects.uniq.select do |g|
        next false unless g.valid?
        next false if g.hidden?
        !g.respond_to?(:layer) || g.layer.visible?
      end
      visible_objects.each { |g| b.add(g.bounds) }
      return if b.empty?
      target = b.center
      distance = [b.diagonal * 2, 1000.mm].max
      v = Geom::Vector3d.new(direction); v.length = distance
      up = direction[0] == 0 && direction[1] == 0 ? Y_AXIS : Z_AXIS
      m.active_view.camera = Sketchup::Camera.new(target + v, target, up, perspective)
      m.active_view.zoom(visible_objects)
      m.active_view.zoom(0.88)
    end

    def site_camera_objects(m, objects, mode)
      return objects unless [:presentation, :elevation].include?(mode)
      excluded = %w[SB_SITE_SURVEY_OVERLAY SB_SITE_PLAN_GROUND SB_SITE_SURVEY_POINTS]
      site = m.entities.select do |entity|
        next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        tag = entity.layer.name.upcase
        tag.start_with?('SB_SITE_', 'SB_LANDSCAP') && !excluded.include?(tag)
      end
      (objects + site).uniq
    end

    def apply_site_framing(m, mode)
      return unless [:site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode)
      boundary = m.entities.grep(Sketchup::Group).find { |g| g.get_attribute(D, 'site_role') == 'boundary' }
      return unless boundary
      b = boundary.bounds
      settings = JSON.parse(m.get_attribute(D, 'site_camera_framing_json', '{}'))
      aspect = m.active_view.vpwidth.to_f / [m.active_view.vpheight, 1].max
      height = [b.height, b.width / aspect].max * settings.fetch('height_factor', 1.8).to_f
      target = b.center
      target.x += b.width * settings.fetch('centre_x_fraction', 0.0).to_f
      target.y += b.height * settings.fetch('centre_y_fraction', 0.0).to_f
      view_camera = Sketchup::Camera.new(target + Geom::Vector3d.new(0,0,[b.diagonal * 2, 1000.mm].max), target, Y_AXIS, false)
      view_camera.height = height
      m.active_view.camera = view_camera
    end

    def capture(m, objects, key, title, mode, level = nil, direction = [1,-1,0.9], drawing = false, cut = nil, level_index = nil)
      floor_levels = levels(objects)
      cut_z = level && (cut ? cut.first[2].to_mm : level + 1200.0)
      if mode == :plan
        begin
          OverheadPlanOutlines.generate_for_plan(m, objects, floor_levels, level_index, cut_z)
        rescue => error
          # An unfinished upper floor or roof removes only the dashed overhead
          # outline from that plan. It must not prevent the usable SBG scenes
          # (walls, framing, elevations and sections) from being generated.
          raise unless error.message.include?('outline needs review')
          warnings=JSON.parse(m.get_attribute(D,'scene_generation_warnings_json','[]'))
          warnings<<"#{title}: #{error.message}"
          m.set_attribute(D,'scene_generation_warnings_json',warnings.uniq.to_json)
        end
      end
      RoofPlanLines.build_roof_plan(m) if mode == :roof_plan
      visibility_objects = objects
      if mode == :floor_structure
        # Some ancillary slabs (alfrescos, patios and split-level slabs) are
        # valid SBG bodies but predate the `kind` attribute. Include them in
        # per-storey visibility so an upper slab cannot leak into a lower view.
        floor_tags = %w[SB_SLABS SB_PATIO_SLABS SB_ALFRESCO_SLABS SB_FLOOR_SYSTEMS]
        ancillary_floors = m.entities.select do |entity|
          next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          role = entity.get_attribute(D, 'role').to_s.upcase
          tag = entity.layer.name.upcase
          role.include?('SLAB_ON_GROUND') || role == 'SLAB' || role == 'FLOOR' || floor_tags.include?(tag)
        end
        visibility_objects = (objects + ancillary_floors).uniq
      end
      if mode == :plan
        plan_fitout = m.entities.select do |entity|
          (entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)) &&
            entity.layer.name.upcase.start_with?('SB_FITOUT_')
        end
        visibility_objects = (visibility_objects + plan_fitout).uniq
      end
      tag_controlled = m.entities.select do |entity|
        (entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)) &&
          TagStandard.tag_controlled?(entity)
      end
      site_objects = m.entities.select do |entity|
        (entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)) &&
          entity.layer.name.upcase.start_with?('SB_SITE_', 'SB_LANDSCAP')
      end
      trace_outlines = m.entities.select { |entity| entity.respond_to?(:get_attribute) && kind(entity) == 'trace_adjacent_outline' }
      visibility_objects = (visibility_objects + tag_controlled + site_objects + trace_outlines).uniq
      visibility_objects.each do |g|
        if kind(g) == 'trace_adjacent_outline'
          g.hidden = true
          next
        end
        if defined?(ComponentSettings) && (component_rule=ComponentSettings.saved_rule(g))
          index=ComponentSettings.display_level_index(g,m)
          g.hidden=!ComponentSettings.visible?(component_rule,mode,level_index,index)
          next
        end
        site_role = g.get_attribute(D, 'site_role').to_s
        if [:shadow, :site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode) && site_role == 'survey_overlay' &&
            g.is_a?(Sketchup::Group) && !g.entities.grep(Sketchup::Image).empty?
          g.hidden = true
          next
        end
        if site_role == 'survey_source'
          g.hidden = true
          next
        end
        if g.layer.name.upcase.start_with?('SB_SITE_', 'SB_LANDSCAP')
          # Site entities are controlled by the approved scene-tag matrix.
          # Clearing a stale object-level hide is necessary for terrain in
          # elevations, while the tag still keeps it out of plans/sections.
          g.hidden = false
          next
        end
        if kind(g) == 'column' && [:floor_structure, :plan, :floor].include?(mode)
          assigned=TraceViewModes.presentation_entity_level(m,g)
          setup=JSON.parse(m.get_attribute(D,'trace_setup_json','{}')) rescue {}
          index=Array(setup['levels']).index { |row|row['id'].to_s==assigned.to_s }
          g.hidden=index.nil? || index!=level_index
          next
        end
        if g.get_attribute(D,'roof_infill_json') && (mode == :floor_structure ||
            ([:roof_structure, :plan, :floor].include?(mode) && SegmentWalls.parameters(g,0)['classification']=='internal'))
          assigned=TraceViewModes.presentation_entity_level(m,g)
          setup=JSON.parse(m.get_attribute(D,'trace_setup_json','{}')) rescue {}
          index=Array(setup['levels']).index { |row|row['id'].to_s==assigned.to_s }
          g.hidden=mode==:roof_structure || index.nil? || index!=level_index
          next
        end
        if %w[boxed_patio_roof patio_canopy].include?(kind(g)) && [:structure, :structure_no_roof, :roof_structure, :floor_structure].include?(mode)
          assigned=TraceViewModes.presentation_entity_level(m,g)
          setup=JSON.parse(m.get_attribute(D,'trace_setup_json','{}')) rescue {}
          index=Array(setup['levels']).index { |row|row['id'].to_s==assigned.to_s }
          g.hidden=mode==:floor_structure && index!=level_index
          next
        end
        if TagStandard.tag_controlled?(g)
          if [:roof_structure, :structure_no_roof, :bearers_joists].include?(mode) && !kind(g).empty?
            k = kind(g)
            visible = case mode
            when :roof_structure then k.include?('roof')
            when :structure_no_roof then !k.include?('roof') && !%w[door window ceiling library_component].include?(k)
            when :bearers_joists then k == 'floor' || g.layer.name.match?(/\ASB_FLOOR/)
            end
            g.hidden = !visible
            next
          end
          if mode == :floor_structure && !g.get_attribute(D, 'kind').to_s.empty?
            nearest = floor_levels.min_by { |floor_z| (base(g, objects) - floor_z).abs }
            g.hidden = nearest != level || kind(g).include?('roof') || %w[door window ceiling library_component].include?(kind(g)) || !!g.get_attribute(D, 'footing_infill_json')
            next
          end
          g.hidden = false
          next
        end
        k = kind(g)
        role = g.get_attribute(D, 'role').to_s.upcase
        tag = g.layer.name.upcase
        k = 'slab' if k.empty? && (role.include?('SLAB_ON_GROUND') || role == 'SLAB' || %w[SB_SLABS SB_PATIO_SLABS SB_ALFRESCO_SLABS].include?(tag))
        k = 'floor' if k.empty? && (role.include?('FLOOR') || tag == 'SB_FLOOR_SYSTEMS')
        fitout = tag.start_with?('SB_FITOUT_')
        z = base(g, objects)
        roof = k.include?('roof')
        visible = case mode
        when :floor, :plan, :floor_structure
          if mode == :floor_structure && (k == 'library_component' || g.get_attribute(D, 'footing_infill_json'))
            false
          elsif roof
            # The top occupied plan shows every lower roof below its cut
            # plane, regardless of project-specific names or tags. The main
            # roof above the cut stays represented by the approved dashed
            # overhead outline instead of live roof geometry.
            mode == :plan && level_index == floor_levels.length - 1 &&
              g.bounds.min.z.to_mm <= level + 1200.0
          elsif mode == :plan && k == 'footing'
            level_index == 0
          elsif k == 'ceiling'
            false
          elsif mode == :plan && k == 'stair'
            g.bounds.min.z.to_mm <= level + 300 && g.bounds.max.z.to_mm >= level - 300
          elsif mode == :plan && fitout
            floor_levels.min_by { |floor_z| (g.bounds.min.z.to_mm - floor_z).abs } == level
          elsif %w[wall door window stair].include?(k)
            g.bounds.min.z.to_mm <= cut_z && g.bounds.max.z.to_mm >= cut_z
          elsif %w[slab floor balcony_balustrade_and_post].include?(k)
            nearest = floor_levels.min_by { |floor_z| (g.bounds.max.z.to_mm - floor_z).abs }
            if mode == :floor_structure
              slab_storey = k == 'slab' ? ComponentSettings.storey_index(m, g.get_attribute(D, 'level_id')) : nil
              slab_storey.nil? ? (g.bounds.max.z.to_mm - level).abs <= 300.0 : slab_storey == level_index
            else
              nearest == level
            end
          else
            (z - level).abs < 300
          end
        when :structure, :structure_no_roof
          !%w[window door ceiling library_component].include?(k) && (mode != :structure_no_roof || !roof)
        when :roof_structure
          roof
        when :roof_plan
          roof
        when :bearers_joists
          k == 'floor' || tag == 'SB_FLOORS' || tag.start_with?('SB_FLOOR_')
        else
          true
        end
        g.hidden = !visible
      end
      structural = [:structure, :structure_no_roof, :roof_structure, :floor_structure, :bearers_joists].include?(mode)
      objects.each { |g| g.hidden = true if %w[door window ceiling].include?(kind(g)) } if structural
      m.layers.each { |tag| tag.visible = tag_visible_for_scene?(tag.name, mode, level_index) }
      ComponentSettings.apply_representation_visibility(m,mode,level_index) if defined?(ComponentSettings)
      m.entities.active_section_plane = nil
      section(m, key, *cut) if cut
      # Roof plans use the same dedicated documentation style as floor plans.
      # Saving them against the colour presentation style lets that style
      # overwrite the per-edge red wall-below line when the scene is reopened.
      plan_documentation = [:plan, :roof_plan].include?(mode)
      style(m, drawing || mode == :roof_plan, plan_documentation)
      # Roof plans use normal black edge rendering. The projected wall-below
      # linework carries its own red material; axis-coloured edges would turn
      # unrelated roof boundaries red and green.
      m.rendering_options['EdgeColorMode'] = 0 if mode == :roof_plan
      m.shadow_info['DisplayShadows'] = false
      camera(m, site_camera_objects(m, objects, mode), direction, mode == :presentation)
      apply_site_framing(m, mode)
      # Older approved models predate the scene-key attribute. Reuse the
      # reviewed scene by its exact title once, then stamp the stable key so
      # subsequent runs cannot create duplicate floor plans or drawing views.
      page = m.pages.find { |p| p.get_attribute(D, 'scene_key') == key }
      page ||= m.pages.find { |p| p.name == title && !p.get_attribute(D, 'scene_key') }
      page ||= m.pages.add(title)
      page.name = title
      page.set_attribute(D, 'scene_key', key)
      page.description = 'SBG generated view. Update through the Scene tool after model changes. Not a completed architectural drawing.'
      page.use_camera = true
      page.use_hidden_objects = true
      page.use_hidden_layers = true
      page.use_section_planes = true
      page.use_rendering_options = true
      page.use_style = m.styles.selected_style
      page.use_shadow_info = true
      page.transition_time = 0
      page.update(PAGE_USE_ALL)
      # Adding a scene applies tags' new-page defaults before update. Persist
      # annotation intent explicitly so a hidden-on-new-pages tag is not lost.
      m.layers.each do |tag|
        next unless tag.name == 'SB_ROOF_LOWER_PLAN_LINES' ||
                    tag.name == RoofPlanLines::WALL_BELOW_TAG ||
                    tag.name.start_with?('SBG Overhead - Plan ')
        page.set_visibility(tag, tag_visible_for_scene?(tag.name, mode, level_index))
      end
      plan_rl_visibility(m, page, level_index) if mode == :plan
      page
    end

    def plan_rl_visibility(model, page, level_index)
      markers=model.entities.grep(Sketchup::Group).select { |group| kind(group)=='plan_level_marker' }
      markers.each do |group|
        index=group.get_attribute(D,'level_index')
        next if index.nil?
        visible=index.to_i==level_index
        page.set_drawingelement_visibility(group,visible)
        page.set_visibility(group.layer,true) if visible
      end
      markers.length
    end

    def elevation_name(direction, north_angle)
      bearing = (Math.atan2(direction[0], direction[1]) * 180 / Math::PI - north_angle) % 360
      %w[North North-east East South-east South South-west West North-west][(bearing / 45.0).round % 8]
    end

    def site_role(entity)
      explicit = entity.get_attribute(D, 'site_role')
      return explicit if explicit
      assembly_kind = kind(entity)
      return 'landscape' if assembly_kind.include?('landscape')
      entity.layer.name.sub(/^SB_SITE_/,'').sub(/^SB_LANDSCAP.*/,'landscape').downcase
    end

    def restore_trace_context_visibility(m)
      m.entities.each do |entity|
        next unless entity.respond_to?(:get_attribute) && kind(entity) == 'trace_adjacent_outline'
        target = entity.get_attribute(D, 'trace_level_id').to_s
        m.pages.each do |page|
          visible = !target.empty? && page.get_attribute(D, 'trace_level_id').to_s == target
          page.set_visibility(entity.layer, visible)
          page.set_drawingelement_visibility(entity, visible)
        end
      end
    end

    def site_scenes(m, objects)
      definitions = {
        'site_plan'=>['Site Plan', %w[boundary plan_ground survey_overlay]],
        'landscape_plan'=>['Landscape Plan', %w[boundary plan_ground landscape survey_overlay]],
        'site_analysis'=>['Site Analysis', %w[boundary plan_ground context survey_overlay]],
        'site_management'=>['Site Management', %w[boundary plan_ground site_management survey_overlay]]
      }
      # Imported site groups can opt in with site_role or the corresponding tag.
      site_objects = m.entities.select do |e|
        (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) &&
          (e.get_attribute(D,'site_role') || kind(e).include?('landscape') ||
            e.layer.name.start_with?('SB_SITE_','SB_LANDSCAP'))
      end
      roles = site_objects.map { |e| site_role(e) }
      definitions.map do |key,(title,required)|
        missing = required - roles
        mode = key.to_sym
        page = capture(m,objects,key,title,mode,nil,[0,0,1],false)
        site_objects.each do |e|
          role = site_role(e)
          # Tag-controlled site objects must remain selectable/editable. Their
          # scene visibility is owned exclusively by the tag contract; an
          # object-level hidden flag would override an enabled tag.
          tag_owned = TagStandard.tag_controlled?(e) || kind(e) == 'driveway'
          e.hidden = false if tag_owned
          e.hidden = !required.include?(role) unless tag_owned
        end
        # The registered survey overlay may be a full drawing sheet extending
        # far beyond the allotment. It must remain visible, but it must never
        # control the scene crop. Fit the view to the building and required
        # site content, excluding only the overlay sheet's bounds.
        fit_objects = (objects + site_objects).uniq.reject do |e|
          role = site_role(e)
          role == 'survey_overlay'
        end
        camera(m,fit_objects,[0,0,1])
        apply_site_framing(m, mode)
        page.set_attribute(D,'missing_site_content',missing.to_json)
        page.description = missing.empty? ? 'Site view only: verify survey, labels and supporting notes before issue.' : "SETUP ONLY - missing #{missing.join(', ')}. Not a completed site drawing."
        page.name = missing.empty? ? title : "#{title} - Setup"
        page.update(PAGE_USE_ALL)
        page
      end
    end

    # Build the clean plan-only ground face directly from the survey boundary.
    # Coordinate matching is deliberate: imported survey lines can meet at the
    # same point without sharing the same SketchUp vertex object.
    def ensure_plan_ground_fill(m)
      boundary = m.entities.find do |e|
        (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) &&
          (e.get_attribute(D, 'site_role') == 'boundary' || e.layer.name == 'SB_SITE_BOUNDARY')
      end
      return nil unless boundary

      # Preserve a registered project plan-ground surface. Rebuilding one from
      # terrain can put a duplicate green face above the survey PDF and hide the
      # very linework the four site scenes are required to show.
      existing = m.entities.find do |e|
        (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) &&
          (e.get_attribute(D, 'site_role') == 'plan_ground' || e.layer.name == 'SB_SITE_PLAN_GROUND') &&
          e.get_attribute(D, 'kind') != 'site_plan_ground_fill'
      end
      existing ||= m.entities.find do |e|
        (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) &&
          (e.get_attribute(D, 'site_role') == 'plan_ground' || e.layer.name == 'SB_SITE_PLAN_GROUND')
      end
      return normalize_plan_ground_fill(m, existing) if existing

      source_entities = boundary.is_a?(Sketchup::Group) ? boundary.entities : boundary.definition.entities
      edges = source_entities.grep(Sketchup::Edge).dup
      return nil if edges.empty?
      first = edges.shift
      start_point = first.start.position
      current_point = first.end.position
      ordered_points = [start_point, current_point]
      tolerance = 0.1.mm
      guard = 0
      until current_point.distance(start_point) <= tolerance
        edge = edges.find do |candidate|
          candidate.start.position.distance(current_point) <= tolerance ||
            candidate.end.position.distance(current_point) <= tolerance
        end
        return nil unless edge
        edges.delete(edge)
        current_point = edge.start.position.distance(current_point) <= tolerance ? edge.end.position : edge.start.position
        ordered_points << current_point unless current_point.distance(start_point) <= tolerance
        guard += 1
        return nil if guard > 1000
      end
      return nil unless edges.empty?

      terrain = m.entities.find do |e|
        (e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)) &&
          (e.get_attribute(D, 'site_role') == 'terrain' || e.layer.name == 'SB_SITE_TERRAIN')
      end
      fill_z = (terrain ? terrain.bounds.min.z : boundary.bounds.min.z) - 20.mm
      points = ordered_points.map do |local|
        world = boundary.transformation * local
        Geom::Point3d.new(world.x, world.y, fill_z)
      end

      tag = m.layers['SB_SITE_PLAN_GROUND'] || m.layers.add('SB_SITE_PLAN_GROUND')
      material = m.materials['SBG Plan Grass - Flat Green']
      unless material
        material = m.materials.add('SBG Plan Grass - Flat Green')
        material.color = Sketchup::Color.new(112, 156, 94)
        material.alpha = 1.0
      end
      fill = m.entities.add_group
      fill.entities.clear!
      face = fill.entities.add_face(points)
      return nil unless face
      fill.name = 'SBG flat green site plan ground'
      fill.layer = tag
      fill.set_attribute(D, 'kind', 'site_plan_ground_fill')
      fill.set_attribute(D, 'site_role', 'plan_ground')
      normalize_plan_ground_fill(m, fill)
    end

    def normalize_plan_ground_fill(m, group)
      # The plan backdrop must remain below terrain and placed site items,
      # including existing fills created before the site's levels were set.
      content = m.entities.select do |entity|
        next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        next false if entity == group || entity.layer.name == 'SB_SITE_PLAN_GROUND' ||
          entity.get_attribute(D, 'site_role') == 'plan_ground'
        tag = entity.layer.name
        tag == 'SB_SITE_TERRAIN' || tag == 'SB_SITE_PROPOSED_TERRAIN' ||
          tag.start_with?('SB_LANDSCAP') || !!entity.get_attribute(D, 'component_display_rule_json')
      end
      unless content.empty?
        target_z = content.map { |entity| entity.bounds.min.z }.min - 20.mm
        delta_z = target_z - group.bounds.max.z
        group.transform!(Geom::Transformation.translation([0, 0, delta_z])) if delta_z.abs > 0.1.mm
      end
      material = m.materials['SBG Plan Grass - Flat Green'] ||
        m.materials['SBG Flat Site Plan Ground'] ||
        m.materials.add('SBG Plan Grass - Flat Green')
      material.color = Sketchup::Color.new(112, 156, 94)
      material.alpha = 1.0
      group.entities.grep(Sketchup::Face).each do |face|
        world_normal = face.normal.transform(group.transformation)
        face.reverse! if world_normal.z < 0
        face.material = material
        face.back_material = material
      end
      group
    end

    # One shared orthographic top camera includes the surveyed site, driveways,
    # building and all three ground shadows, matching the approved shadow views.
    def shadow_camera(m, objects, date)
      b = Geom::BoundingBox.new
      site_context=m.entities.select do |entity|
        next false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
        tag=entity.layer.name.upcase
        tag=='SB_SITE_BOUNDARY' || tag.start_with?('SB_UNIT_') && tag.include?('DRIVEWAY')
      end
      (objects+site_context).uniq.each { |g| b.add(g.bounds) }
      points = (0..7).map { |i| b.corner(i) }
      [9,12,15].each do |hour|
        m.shadow_info['ShadowTime'] = Time.utc(date.year,date.month,date.day,hour)
        sun = m.shadow_info['SunDirection']
        next if sun.z <= 0.01
        (0..7).each do |i|
          p = b.corner(i)
          points << Geom::Point3d.new(p.x - sun.x * p.z / sun.z, p.y - sun.y * p.z / sun.z, 0)
        end
      end
      extent = Geom::BoundingBox.new; points.each { |p| extent.add(p) }
      centre = extent.center
      eye=centre.offset(Z_AXIS,[extent.diagonal*2,1000.mm].max)
      cam = Sketchup::Camera.new(eye, centre, Y_AXIS, false)
      xs = points.map { |p| (p-centre).dot(cam.xaxis) }
      ys = points.map { |p| (p-centre).dot(cam.yaxis) }
      aspect = m.active_view.vpwidth.to_f / m.active_view.vpheight
      cam.height = [ys.max-ys.min, (xs.max-xs.min)/aspect].max * 1.12
      cam
    end

    def generate(m, options = {})
      AIWorkflowController.guard!(m, 'scene_generation') if defined?(AIWorkflowController)
      raise 'Finish editing the current group before creating scenes.' if m.active_path
      ApprovedDrawingStandard.verify_labels!(m)
      ensure_plan_ground_fill(m) if options.fetch('site_views', false)
      objects = roots(m)
      raise 'No SBG building assemblies found.' if objects.empty?
      lv = levels(objects)
      raise 'No SBG wall levels found.' if lv.empty?
      plan_cut_height = Float(options.fetch('plan_cut_height', 2000))
      raise 'Plan cut height must be positive.' unless plan_cut_height > 0
      north = Float(options.fetch('north_angle', m.shadow_info['NorthAngle'])) % 360
      if options.fetch('shadows', false) || options.fetch('site_views', false)
        vector_overlay = m.entities.grep(Sketchup::Group).any? do |group|
          group.get_attribute(D, 'site_role') == 'survey_overlay' &&
            !group.entities.grep(Sketchup::Edge).empty? && group.entities.grep(Sketchup::Image).empty?
        end
        raise 'Import and register the vector survey overlay before generating site or shadow scenes.' unless vector_overlay
      end
      if options.fetch('shadows', false)
        latitude = Float(options.fetch('latitude', -33.87))
        longitude = Float(options.fetch('longitude', 151.21))
        timezone = Float(options.fetch('timezone', 10))
        date = Date.iso8601(options.fetch('shadow_date', '2026-06-21'))
        raise 'Invalid latitude, longitude or UTC offset.' unless (-90..90).cover?(latitude) && (-180..180).cover?(longitude) && (-12..14).cover?(timezone)
      end
      m.selection.clear
      result = []
      m.start_operation('SBG create or update scenes', true)
      begin
        m.set_attribute(D,'scene_generation_warnings_json','[]')
        if defined?(GardenBed)
          m.entities.to_a.each do |entity|
            next if defined?(ComponentSettings) && ComponentSettings.saved_rule(entity)
            GardenBed.register(m,entity) if GardenBed.landscaping?(entity)
          end
        end
        ZoneStage.sync_plan_graphics(m) if defined?(ZoneStage)
        normalize_plan_rl_markers(m)
        normalize_room_labels(m)
        ensure_robe_labels(m)
        normalize_cabinet_plan_stack(m)
        m.shadow_info['NorthAngle'] = north
        # Project Setup owns the single working Presentation scene and its
        # Both / Ground / Level One toggle. Scene generation must never
        # recapture its camera, tags, style or visibility state.
        presentation_page = m.pages.find { |page| page.get_attribute(D, 'project_model_view') == true }
        presentation_page ||= m.pages.find { |page| page.name == 'Presentation' }
        presentation_page ||= m.pages.find { |page| page.get_attribute(D, 'scene_key') == 'complete' }
        presentation_page ||= m.pages.add('Presentation')
        presentation_page.name = 'Presentation'
        presentation_page.set_attribute(D, 'project_model_view', true)
        presentation_page.set_attribute(D, 'scene_key', 'complete')
        presentation_page.description = 'SBG locked presentation view.'
        result << presentation_page
        # Older generator builds created a second rear presentation. the owner's
        # approved workflow has one Presentation scene only.
        m.pages.select do |page|
          page != presentation_page &&
            (page.get_attribute(D, 'scene_key') == 'presentation_back' || page.name == 'Presentation - Rear')
        end.each { |page| m.pages.erase(page) }
        if options.fetch('structure', true)
          result << capture(m, objects, 'structure', 'All structure and framing', :structure)
          result << capture(m, objects, 'structure_no_roof', 'Structure - No roof', :structure_no_roof)
          lv.each_with_index do |z,i|
            result << capture(m, objects, "structure_#{i}", "#{label(i)} - Structure", :floor_structure, z, [1,-1,0.9], false, nil, i)
          end
          result << capture(m, objects, 'roof_structure', 'Roof structure', :roof_structure) if objects.any? { |g| kind(g).include?('roof') }
          result << capture(m, objects, 'bearers_joists', 'Bearers and joists structure', :bearers_joists, nil, [1,-1,0.75], false)
        end
        {'Front'=>[0,-1,0], 'Rear'=>[0,1,0], 'Left'=>[-1,0,0], 'Right'=>[1,0,0]}.each do |name,dir|
          result << capture(m, objects, "elevation_#{name}", "#{elevation_name(dir,north)} elevation", :elevation, nil, dir, false)
        end
        if options.fetch('drawings', true)
          bw = options.fetch('black_white', true)
          lv.each_with_index do |z,i|
            cut_z = plan_cut_z(m, z, plan_cut_height)
            result << capture(m, objects, "plan_#{i}", "#{label(i)} plan", :plan, z, [0,0,1], bw, [[0,0,cut_z.mm], [0,0,-1]], i)
          end
          result << capture(m, objects, 'roof_plan', 'Roof plan', :roof_plan, nil, [0,0,1], false)
          b = Geom::BoundingBox.new; objects.each { |g| b.add(g.bounds) }
          stair = objects.find { |g| kind(g) == 'stair' }
          centre = stair ? stair.bounds.center : b.center
          result << capture(m, objects, 'section_A', 'Section A - Longitudinal', :section, nil, [0,-1,0], bw, [[0,centre.y,0], [0,1,0]])
          result << capture(m, objects, 'section_B', 'Section B - Cross section', :section, nil, [1,0,0], bw, [[centre.x,0,0], [-1,0,0]])
        end
        if options.fetch('shadows', false) || options.fetch('site_views', false)
        vector_overlay = m.entities.grep(Sketchup::Group).any? do |group|
          group.get_attribute(D, 'site_role') == 'survey_overlay' &&
            !group.entities.grep(Sketchup::Edge).empty? && group.entities.grep(Sketchup::Image).empty?
        end
        raise 'Import and register the vector survey overlay before generating site or shadow scenes.' unless vector_overlay
      end
      if options.fetch('shadows', false)
          si = m.shadow_info
          si['Latitude'] = latitude; si['Longitude'] = longitude
          si['TZOffset'] = timezone; si['DaylightSavings'] = false
          si['City'] = options.fetch('location_label', 'TEST - Sydney approximate')
          shadow_view = shadow_camera(m, objects, date)
          [9,12,15].each do |hour|
            page = capture(m, objects, "shadow_#{hour}", "Shadows 3D - #{hour}:00", :shadow)
            # SketchUp reads UTC clock fields as site-local solar clock time;
            # TZOffset is applied internally, not subtracted a second time.
            si['ShadowTime'] = Time.utc(date.year,date.month,date.day,hour)
            si['DisplayShadows'] = true
            si['DisplayOnGroundPlane'] = true
            si['DisplayOnAllFaces'] = true
            page.description = "Shadow test: #{si['City']}; #{date}; #{hour}:00 UTC#{timezone >= 0 ? '+' : ''}#{timezone}; north #{north} degrees. Verify site and survey before documentation."
            m.active_view.camera = shadow_view
            page.update(PAGE_USE_SHADOWINFO | PAGE_USE_CAMERA)
            result << page
          end
        end
        result.concat(site_scenes(m,objects)) if options.fetch('site_views',false)
        # Unchecked options are not permission to delete previously reviewed scenes.
        # Scene removal is a separate explicit action, never an update side effect.
        ApprovedDrawingStandard.verify_model!(m)
        m.set_attribute(D, 'scene_options', options.to_json)
        m.commit_operation
      rescue
        m.abort_operation
        raise
      end
      if options.fetch('cut_fill', false) || (options.fetch('site_views', false) && m.pages.any? { |p| p.get_attribute(D, 'scene_key') == 'cut_fill' })
        CutFillPlan.build(m)
        result << m.pages.find { |p| p.get_attribute(D, 'scene_key') == 'cut_fill' }
      end
      restore_trace_context_visibility(m)
      m.pages.selected_page = result.first
      result
    end

    def start
      m = Sketchup.active_model
      @dialog&.close
      @dialog = UI::HtmlDialog.new(dialog_title: 'SBG Scenes', preferences_key: 'SBGScenes', width: 430, height: 650, resizable: true)
      o = JSON.parse(m.get_attribute(D, 'scene_options', '{}'))
      checks = {'structure'=>'Structure, no-roof structure, roof framing, bearers and joists', 'drawings'=>'Plans and two sections', 'black_white'=>'Black and white plans / sections', 'shadows'=>'Create shadow scenes: 9 am, noon, 3 pm'}
      checks['site_views'] = 'Site, landscape, analysis and management views (Setup until site content exists)'
      checks['cut_fill'] = 'Cut and Fill plan with modelled volumes (surveyed and proposed terrain required)'
      rows = checks.map { |key,title| "<label><input type='checkbox' id='#{key}' #{o.fetch(key,!%w[site_views floors cut_fill].include?(key)) ? 'checked' : ''}> #{title}</label>" }.join
      fields = {'north_angle'=>['North clockwise from green +Y (degrees)',o.fetch('north_angle',m.shadow_info['NorthAngle'])], 'latitude'=>['Latitude',o.fetch('latitude',-33.87)], 'longitude'=>['Longitude',o.fetch('longitude',151.21)], 'timezone'=>['UTC offset (include daylight saving if applicable)',o.fetch('timezone',10)], 'shadow_date'=>['Shadow date (YYYY-MM-DD)',o.fetch('shadow_date','2026-06-21')], 'location_label'=>['Location / test label',o.fetch('location_label','TEST - Sydney approximate')]}
      north_fields = fields.map { |key,(title,value)| "<label>#{title}<br><input id='#{key}' value='#{CGI.escapeHTML(value.to_s)}'></label>" }.join
      links = m.pages.select { |p| p.get_attribute(D, 'scene_key') }.map { |p| "<button onclick='sketchup.showScene(#{CGI.escapeHTML(p.get_attribute(D,'scene_key').to_json)})'>#{CGI.escapeHTML(p.name)}</button>" }.join
      @dialog.set_html("<html><style>body{font:14px Segoe UI;padding:18px;color:#263746}h2{color:#0873a5}label{display:block;margin:12px 0}button{padding:9px;margin:3px;border:1px solid #b9cbd5;background:#f1f7fa;cursor:pointer}small{display:block;margin:12px 0;color:#526572}</style><h2>SBG Scene tool</h2><small>All four colour elevations are always included.</small>#{rows}<label>Plan cut above finished floor (mm) <input id='plan_cut_height' type='number' min='1' value='#{Float(o.fetch('plan_cut_height',2000))}' style='width:80px'></label><h3>North and shadows</h3><small>Edit the values below, tick Create shadow scenes, then click Apply settings and update scenes. No changes are made until you click Apply.</small>#{north_fields}<small>0 = green +Y north; 90 = red +X north. Geometry does not rotate. Example location is for testing only. Changing location affects the model's sun settings globally.</small><button onclick='make()'>Apply settings and update scenes</button><small>Updates generated scenes only. Custom scenes stay untouched. Sections can be repositioned with SketchUp.</small><div id='status'></div><h3>Open a scene</h3>#{links}<script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script><script>let sceneUnits=null;function make(){if(sceneUnits&&!sceneUnits.sync())return;let o={};#{checks.keys.to_json}.forEach(k=>o[k]=document.getElementById(k).checked);#{fields.keys.to_json}.forEach(k=>o[k]=document.getElementById(k).value);o.plan_cut_height=Number(document.getElementById('plan_cut_height').value);sketchup.makeScenes(JSON.stringify(o));}if(#{MeasurementUnits.imperial?(m).to_json})sceneUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',['#plan_cut_height']);</script></html>")
      @dialog.add_action_callback('showScene') do |_ctx,key|
        page = m.pages.find { |p| p.get_attribute(D,'scene_key') == key }
        m.pages.selected_page = page if page
      end
      @dialog.add_action_callback('makeScenes') do |_ctx,json|
        m.select_tool(nil)
        UI.start_timer(0.1,false) do
          begin
            count = generate(m,JSON.parse(json)).length
            warnings=JSON.parse(m.get_attribute(D,'scene_generation_warnings_json','[]'))
            start
            status=warnings.empty? ? "#{count} scenes ready." : "#{count} scenes ready. #{warnings.length} outline warning#{warnings.length==1 ? '' : 's'}; unfinished roof/upper outlines were omitted."
            @dialog.execute_script("document.getElementById('status').textContent=#{status.to_json}")
          rescue => e
            UI.messagebox("SBG Scenes: #{e.message}")
          end
        end
      end
      @dialog.show
    end

    def install(toolbar)
      @command ||= UI::Command.new('Scenes') { start }.tap do |command|
        command.small_icon = command.large_icon = File.join(__dir__, 'icons', 'scenes.svg')
        command.tooltip = 'SBG Scenes - floors, structure and presentation'
      end
      @installed_toolbar_ids ||= {}
      return if @installed_toolbar_ids[toolbar.object_id]
      toolbar.add_item(@command)
      @installed_toolbar_ids[toolbar.object_id]=true
    end

    def command
      @command
    end
  end
end
