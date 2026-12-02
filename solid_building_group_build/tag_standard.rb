# frozen_string_literal: true

module SolidBuildingGroupBuild
  # One reusable contract for tag organisation, assembly ownership and scene
  # visibility. Existing production tag names stay stable; folders make those
  # tags findable without breaking saved scenes or LayOut links.
  module TagStandard
    extend self

    DICTIONARY = 'solid_building_group_build'
    LEVEL_KEY = 'level_index'

    # Preserve the approved SBG folder sequence already used by the reference
    # models. Windows & Doors remains nested under Walls.
    FOLDERS = {
      '9 Documentation' => %w[
        Opening\ Labels\ - Room\ Labels SBG\ Overhead\ -
        SB_FIXTURE_PLAN_SYMBOLS SB_GF_FIXTURE_PLAN_SYMBOLS
        SB_L1_FIXTURE_PLAN_SYMBOLS SB_PLAN_WET_AREAS SB_GF_PLAN_WET_AREAS
        SB_L1_PLAN_WET_AREAS SB_STAIR_PLAN_GRAPHICS SB_ROOF_LOWER_PLAN_LINES
        SB_ROOF_PLAN_SYMBOLIC_LINES SB_ROOF_PLAN_WALL_BELOW
      ],
      'Windows & Doors' => %w[
        SB_DOOR SB_WINDOW SB_GARAGE_HARDWARE SB_MASONRY_LINTELS
        SB_EXTERNAL_TRIMS
      ],
      '1 Floor' => %w[
        SB_SLAB SB_PATIO_SLABS SB_ALFRESCO_SLABS SB_FLOOR_ SB_FLOORS
        SB_BALCONIES SB_BALCONY_FINISHES SB_CEILINGS SB_CORNICES
      ],
      '2 Walls' => %w[SB_WALL_ SB_BRICKWORK],
      '3 Beams, Posts & Columns' => %w[
        SB_COLUMNS SB_BEAMS SB_STRUCTURE SB_PATIO_FRAME SB_PATIO_TIMBER
        SB_PATIO_BLUEBOARD SB_PATIO_BOX_GUTTER
      ],
      '4 Roof' => %w[SB_ROOF SB_ROOFS],
      '5 Mech, Elect & Plumb' => %w[
        SB_FIXTURE_3D SB_GF_FIXTURE_3D SB_L1_FIXTURE_3D
        SB_FITOUT_TOILETS SB_FITOUT_SHOWERS
      ],
      '6 Stairs & Balustrades' => %w[SB_STAIR SB_HANDRAILS],
      '7 Landscaping & External' => %w[
        SB_SITE_ SB_PROJECT_SET_OUT SB_LANDSCAP SB_FENCING
        SB_BOUNDARY_FENCES SB_INTER_UNIT_FENCE SB_UNIT_ SB_EXTERNAL_FIXTURES
      ],
      '8 Cabinetry & Furniture' => %w[
        SB_FITOUT_VANITIES SB_FITOUT_ROBES SB_FITOUT_JOINERY
        SB_GF_FITOUT_ SB_L1_FITOUT_
      ]
    }.freeze

    FOLDER_PARENTS = { 'Windows & Doors' => '2 Walls' }.freeze

    LEGACY_TAGS = %w[
      Stud\ Frame Underwall 17A_FRAME 00_Hidden\ on\ Plan Wall\ Linework
      Brickwork 19A_BRICKWORK Hidden\ Wall\ Edges 26_INTERNAL_FINISHES
      WALL_GROUP_STRUCTURAL(FL+RL)
    ].freeze

    STRUCTURAL_EXCLUSIONS = /EXTERNAL_FINISH|INTERNAL_LINING|SARKING|INSULATION|BLANKET|CAVITY|SHEETING|CEILINGS|COVERING|FASCIA|GUTTER|CAPPING|EAVES|GABLE_CLADDING|SLAB_PODS/
    CONSTRUCTION_FRAMING = /\ASB_(?:WALL_FRAMING|FLOOR_(?:SYSTEMS|JOISTS|BEARERS|RIM|BLOCKING)|ROOF_(?:RAFTERS|BATTENS|FRAMING|TRUSSES)|PATIO_(?:FRAME|TIMBER))\z/
    ROOF_FRAMING = %w[SB_ROOF_RAFTERS SB_ROOF_BATTENS SB_ROOF_FRAMING SB_ROOF_TRUSSES].freeze
    GROUND_SLABS = %w[
      SB_SLABS SB_PATIO_SLABS SB_ALFRESCO_SLABS SB_SLAB_TOPPING
      SB_SLAB_EDGE_BEAMS SB_SLAB_PODS SB_SLAB_RIBS
    ].freeze
    ROOF_PLAN_GRAPHICS = %w[SB_ROOF_PLAN_SYMBOLIC_LINES SB_ROOF_PLAN_WALL_BELOW].freeze
    PLAN_ROOF_CLUTTER = %w[SB_ROOF_RIDGE_CAPPING SB_ROOF_BATTENS].freeze

    def folder_name_for(tag_name)
      name = tag_name.to_s
      return nil if name.empty? || name == 'Layer0'
      FOLDERS.each do |folder_name, prefixes|
        return folder_name if prefixes.any? { |prefix| name.start_with?(prefix.gsub('\\ ', ' ')) }
      end
      nil
    end

    def folders(container, output = [])
      container.each_folder do |item|
        output << item
        folders(item, output)
      end
      output
    end

    def folder(model, name)
      item = folders(model.layers).find { |candidate| candidate.name == name }
      return item if item
      item = model.layers.add_folder(name)
      parent_name = FOLDER_PARENTS[name]
      item.folder = folder(model, parent_name) if parent_name && item.respond_to?(:folder=)
      item
    end

    def ensure_tag(model, name)
      tag = model.layers[name] || model.layers.add(name)
      folder_name = folder_name_for(name)
      tag.folder = folder(model, folder_name) if folder_name && tag.respond_to?(:folder=)
      tag
    end

    def assign(entity, tag_name)
      entity.layer = ensure_tag(Sketchup.active_model, tag_name)
      entity
    end

    def container(entity)
      entity.layer = Sketchup.active_model.layers[0]
      entity
    end

    def stamp_level(entity, level_index)
      return entity if level_index.nil?
      entity.set_attribute(DICTIONARY, LEVEL_KEY, Integer(level_index))
      entity
    end

    def level_index(entity)
      value = entity.get_attribute(DICTIONARY, LEVEL_KEY)
      value.nil? ? nil : value.to_i
    end

    def mark_tag_controlled(entity)
      entity.set_attribute(DICTIONARY, 'visibility_control', 'tags')
      entity.hidden = false
      entity
    end

    def tag_controlled?(entity)
      entity.get_attribute(DICTIONARY, 'visibility_control') == 'tags'
    end

    def structural_tag?(name)
      !(name.to_s =~ STRUCTURAL_EXCLUSIONS) && name.to_s.upcase != 'SB_PATIO_BLUEBOARD'
    end

    # This is the single scene-tag contract. Object-level level separation is
    # still handled by SceneTool because saved projects predate level attributes.
    # Once migration is verified, the object fallback can be removed.
    def scene_visible?(name, mode, level_index = nil)
      raw = name.to_s
      upper = raw.upcase
      return mode == :cut_fill if upper == 'SB_SITE_CUT_FILL_PLAN'
      return [:presentation,:site_plan,:landscape_plan,:elevation,:shadow,:site_analysis,:site_management].include?(mode) if upper=='SB_LANDSCAP_DRIVEWAY'
      return mode==:presentation if %w[SB_ROOM_CEILINGS SB_ROOM_CORNICES].include?(upper)

      # Review intent is shown only by the trace-mode controller. Finished
      # scenes never inherit cyan slab or room-zone overlays.
      return false if upper.start_with?('SBG_SLAB_FOOTPRINTS_') || upper.start_with?('SBG_ZONES_')
      # Imported drawing sheets belong exclusively to the two SBG Trace
      # scenes. They must never pass through to presentation, structure,
      # plans, sections, elevations, shadows or site views.
      return false if upper.start_with?('SBG_TRACE_')
      return false if upper.start_with?('SBG TRACE CONTEXT - ')

      # Retained roof tracing guides never appear in Presentation.
      return false if upper == 'SB_ROOF_TRACE_GUIDES'
      return false if [:structure_no_roof, :floor_structure, :bearers_joists].include?(mode) && upper.start_with?('SB_ROOF')
      if mode == :floor_structure && upper.start_with?('SBG_MODEL_')
        setup = JSON.parse(Sketchup.active_model.get_attribute('solid_building_group_build', 'trace_setup_json', '{}'))
        storeys = Array(setup['levels']).sort_by { |storey| storey['rl_mm'].to_f }
        storey_id = storeys[level_index.to_i]&.fetch('id', nil)
        expected = storey_id ? TraceSetup.model_level_tag_name(storey_id) :
          (level_index == 0 ? 'SBG_MODEL_GROUND_LEVEL' : "SBG_MODEL_LEVEL_#{level_index}")
        return upper == expected.upcase
      end

      return mode == :roof_plan || (mode == :plan && level_index == 1) if upper == 'SB_ROOF_LOWER_PLAN_LINES'
      # The shared corrugation is shown directly; suppress the duplicate roof-plan copy.
      return false if upper == 'SB_ROOF_PLAN_SYMBOLIC_LINES'
      return mode == :roof_plan if ROOF_PLAN_GRAPHICS.include?(upper)
      return false if [:plan, :roof_plan].include?(mode) && PLAN_ROOF_CLUTTER.include?(upper)
      # Finished floor plans never show the bearer/joist construction or the
      # structural sheet panel layout. Those belong only in structure views.
      if [:plan, :roof_plan].include?(mode) &&
          upper =~ /\ASB_FLOOR_(?:SYSTEMS|JOISTS|BEARERS|RIM|BLOCKING|SHEETING)\z/
        return false
      end
      if raw.start_with?('SBG Overhead - Plan ')
        return mode == :plan && raw == "SBG Overhead - Plan #{level_index}"
      end
      if raw.start_with?('Opening Labels - ')
        return mode == :plan && level_index == (upper.include?('FIRST FLOOR') ? 1 : 0)
      end
      return mode == :plan if raw == 'Room Labels'
      if raw.start_with?('Room Labels - ')
        return false unless mode == :plan
        return level_index == 0 if upper.include?('GROUND FLOOR')
        return level_index == 1 if upper.include?('FIRST FLOOR')
        return false
      end

      return [:plan, :site_plan, :landscape_plan].include?(mode) if upper == 'SB_FIXTURE_PLAN_SYMBOLS'
      return mode == :plan ? level_index == 0 : [:site_plan, :landscape_plan].include?(mode) if upper == 'SB_GF_FIXTURE_PLAN_SYMBOLS'
      return mode == :plan ? level_index == 1 : [:site_plan, :landscape_plan].include?(mode) if upper == 'SB_L1_FIXTURE_PLAN_SYMBOLS'
      return [:presentation, :elevation, :section].include?(mode) if %w[SB_FIXTURE_3D SB_GF_FIXTURE_3D SB_L1_FIXTURE_3D].include?(upper)
      return mode == :plan && level_index == 0 if upper == 'SB_GF_PLAN_WET_AREAS'
      return mode == :plan && level_index == 1 if upper == 'SB_L1_PLAN_WET_AREAS'
      return mode == :plan if upper == 'SB_STAIR_PLAN_GRAPHICS'
      return false if upper == 'SB_PLAN_WET_AREAS'
      if upper.start_with?('SB_GF_FITOUT_')
        return mode == :plan ? level_index == 0 : [:presentation, :elevation, :section].include?(mode)
      end
      if upper.start_with?('SB_L1_FITOUT_')
        return mode == :plan ? level_index == 1 : [:presentation, :elevation, :section].include?(mode)
      end
      return [:presentation, :plan, :elevation, :section].include?(mode) if upper.start_with?('SB_FITOUT_')
      if ['ROOFS - UNIT 1 LOWER', 'ROOFS - UNIT 2 LOWER'].include?(upper)
        return level_index == 1 if mode == :plan
      end
      return mode != :plan if upper == 'SB_GARAGE_HARDWARE'
      if upper.start_with?('SB_EXTERNAL_FIXTURES')
        return level_index == 0 if mode == :plan
        return [:presentation, :elevation, :site_plan, :landscape_plan].include?(mode)
      end
      return level_index == 0 if mode == :plan && GROUND_SLABS.include?(upper)
      return [:presentation, :landscape_plan].include?(mode) if upper.start_with?('SB_LANDSCAP')
      if upper.start_with?('SB_FENCING') || upper.start_with?('SB_BOUNDARY_FENCES') || upper.start_with?('SB_INTER_UNIT_FENCE')
        return [:presentation, :site_plan, :landscape_plan].include?(mode)
      end
      if upper.start_with?('SB_UNIT_1_DRIVEWAY') || upper.start_with?('SB_UNIT_2_DRIVEWAY')
        return [:presentation, :site_plan, :landscape_plan, :site_analysis, :site_management, :shadow].include?(mode)
      end

      return [:presentation, :elevation].include?(mode) if upper == 'SB_SITE_TERRAIN'
      return mode == :presentation if upper == 'SB_SITE_ASSUMED_GROUND'
      return [:presentation, :elevation].include?(mode) if upper == 'SB_SITE_PROPOSED_TERRAIN'
      return [:site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode) if upper == 'SB_SITE_PLAN_GROUND'
      if upper == 'SB_SITE_BOUNDARY'
        return [:presentation, :site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode)
      end
      if upper == 'SB_SITE_SURVEY_OVERLAY'
        return [:site_plan, :landscape_plan, :site_analysis, :site_management, :shadow].include?(mode)
      end
      if upper == 'SB_SITE_SURVEY_POINTS'
        return [:site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode)
      end

      return false if [:structure, :roof_structure].include?(mode) && upper == 'SB_ROOFS'
      if mode == :roof_structure
        return false if upper == 'SB_COLUMNS'
        return false if upper.start_with?('SB_SLAB') || %w[SB_PATIO_SLABS SB_ALFRESCO_SLABS].include?(upper)
      end
      return false if mode == :presentation && upper =~ CONSTRUCTION_FRAMING
      return false if mode == :shadow && %w[SB_WALL_FRAMING SB_ROOF_BATTENS SB_ROOF_TRUSSES SB_ROOF_FRAMING].include?(upper)
      return false if [:site_plan, :landscape_plan].include?(mode) && upper =~ CONSTRUCTION_FRAMING
      return false if [:site_analysis, :site_management].include?(mode) && ROOF_FRAMING.include?(upper)
      if upper.start_with?('SB_PROJECT_SET_OUT')
        return [:presentation, :site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode)
      end
      if mode == :elevation && upper =~ /SB_(WALL_FRAMING|MASONRY_LINTELS|FLOOR_JOISTS|FLOOR_BEARERS|ROOF_RAFTERS|ROOF_BATTENS|ROOF_TRUSSES|PATIO_FRAME|PATIO_TIMBER)/
        return false
      end
      if upper.start_with?('SB_SITE_') || upper.start_with?('SB_PROJECT_SET_OUT')
        return [:presentation, :elevation, :site_plan, :landscape_plan, :site_analysis, :site_management].include?(mode)
      end
      if upper.include?('EAVES') || upper.include?('CEILING') || raw =~ /Roof-step eaves/i
        return mode==:presentation if %w[SB_ROOM_CEILINGS SB_ROOM_CORNICES].include?(upper)
        return [:presentation, :elevation, :section].include?(mode)
      end
      if mode == :bearers_joists
        return true if raw == 'Layer0'
        # SB_FLOORS owns the complete generated assembly; its child members
        # then use the dedicated structural tags below it.
        return !!(upper =~ /\A(?:SB_FLOORS|SB_FLOOR_(SYSTEMS|JOISTS|BEARERS|RIM|BLOCKING)|SB_BALCONIES)\z/)
      end
      return structural_tag?(raw) if [:structure, :structure_no_roof, :roof_structure, :floor_structure].include?(mode)

      true
    end
  end
end
