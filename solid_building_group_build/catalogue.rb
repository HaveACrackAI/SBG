# frozen_string_literal: true

module SolidBuildingGroupBuild
  module Catalogue
    MM = 1.mm

    # Solid Building Group defaults. office_catalogue.json may override these
    # without changing the Ruby code, making the library AI-editable.
    DEFAULT_WALLS = {
      'Double brick cavity - SBG' => {
        thickness: 270.mm, external_finish: 'Face brick', structural: 'Two masonry leaves', lining: 'Face brick', masonry_leaves_mm: [110, 110], cavity_mm: 50
      },
      'Solid double masonry - SBG' => {
        thickness: 230.mm, external_finish: 'Face brick', structural: 'Solid masonry', lining: 'Face brick', masonry_leaves_mm: [230], cavity_mm: 0
      },
      'Single masonry - SBG' => {
        thickness: 110.mm, external_finish: 'Face brick', structural: 'Single masonry leaf', lining: 'Face brick', masonry_leaves_mm: [110], cavity_mm: 0
      },
      'Brick veneer - NSW' => {
        thickness: 260.mm, external_finish: 'Face brick', structural: '90x45 timber frame', lining: '10mm plasterboard'
      },
      'Cladding - NSW' => {
        thickness: 135.mm, external_finish: 'Cladding over battens', structural: '90x45 timber frame', lining: '10mm plasterboard'
      },
      'Internal timber frame - NSW' => {
        thickness: 110.mm, external_finish: '10mm plasterboard', structural: '90x45 timber frame', lining: '10mm plasterboard'
      }
    }.freeze

    DEFAULT_SLABS = {
      'Residential slab - 100mm' => { thickness: 100.mm, material: [173, 172, 166] },
      'Garage slab - 100mm' => { thickness: 100.mm, material: [149, 151, 146] }
    }.freeze

    DEFAULT_CEILINGS = {
      '10mm plasterboard ceiling' => { thickness: 10.mm, material: [242, 242, 238] }
    }.freeze

    DEFAULT_ROOFS = {
      'Colorbond skillion - 5deg' => { pitch: 5.0, material: [54, 57, 59] },
      'Colorbond skillion - 8deg' => { pitch: 8.0, material: [54, 57, 59] },
      'Colorbond gable - 22.5deg' => { pitch: 22.5, material: [54, 57, 59] },
      'Colorbond hipped - 22.5deg' => { pitch: 22.5, material: [54, 57, 59] }
    }.freeze

    # Complete SBG-owned construction family register. These are the
    # extension's intended assemblies, expressed as construction contracts
    # rather than as imported supplier files. Every generated group carries
    # one of these stable IDs for AI placement, editing, scenes and takeoff.
    FLOOR_FAMILIES = {
      'concrete_slab' => { label: 'Concrete slab on ground', build: 'solid_slab', default_thickness_mm: 100 },
      'concrete_slab_stepdown' => { label: 'Concrete slab step-down', build: 'solid_slab', default_thickness_mm: 100 },
      'suspended_timber_floor' => { label: 'Suspended timber bearer and joist floor', build: 'bearer_joist', default_depth_mm: 240 },
      'suspended_steel_floor' => { label: 'Suspended steel bearer and joist floor', build: 'bearer_joist', default_depth_mm: 240 },
      'upper_timber_floor' => { label: 'Upper timber joist floor', build: 'bearer_joist', default_depth_mm: 240 },
      'decking_floor' => { label: 'External timber decking', build: 'decking', default_depth_mm: 140 }
    }.freeze

    ROOF_FAMILIES = {
      'skillion' => { label: 'Skillion roof', build: 'skillion', planes: 1 },
      'gable' => { label: 'Gable roof', build: 'gable', planes: 2 },
      'hipped' => { label: 'Hipped roof', build: 'hipped', planes: 4 },
      'flat' => { label: 'Flat roof', build: 'flat', planes: 1 },
      'lean_to' => { label: 'Lean-to roof', build: 'skillion', planes: 1 },
      'parapet' => { label: 'Parapet roof', build: 'flat', planes: 1 }
    }.freeze

    STRUCTURAL_FAMILIES = {
      'timber_post' => { label: 'Timber post', default_size_mm: [90, 90] },
      'steel_post' => { label: 'Steel post', default_size_mm: [89, 89] },
      'timber_beam' => { label: 'Timber beam', default_size_mm: [190, 45] },
      'lvl_beam' => { label: 'LVL beam', default_size_mm: [240, 45] },
      'steel_beam' => { label: 'Steel beam', default_size_mm: [200, 100] },
      'lintel' => { label: 'Masonry lintel', default_size_mm: [100, 75] }
    }.freeze

    STAIR_HANDRAIL_FAMILIES = {
      'timber_stair' => { label: 'Timber stair', handrail: true },
      'concrete_stair' => { label: 'Concrete stair', handrail: true },
      'steel_stair' => { label: 'Steel stair', handrail: true },
      'ramp' => { label: 'Accessible ramp', handrail: true },
      'timber_handrail' => { label: 'Timber handrail', handrail: true },
      'steel_handrail' => { label: 'Steel handrail', handrail: true }
    }.freeze

    CEILING_FAMILIES = {
      'plasterboard_ceiling' => { label: '10 mm plasterboard ceiling', thickness_mm: 10 },
      'suspended_ceiling' => { label: 'Suspended plasterboard ceiling', thickness_mm: 10 },
      'raked_ceiling' => { label: 'Raked plasterboard ceiling', thickness_mm: 10 },
      'exposed_ceiling' => { label: 'Exposed structure ceiling', thickness_mm: 0 }
    }.freeze

    SCENE_FAMILIES = %w[model finishes framing structure roof floor takeoff].freeze

    DEFAULT_OPENINGS = {
      'Brick window' => { sill: true, sill_projection: 50.mm, external_trim: 0.mm },
      'Cladding window' => { sill: false, sill_projection: 0.mm, external_trim: 70.mm }
    }.freeze

    WINDOW_GLASS = {
      'Clear Float' => { rgb: [171, 205, 220], alpha: 0.45 },
      'Comfort Plus' => { rgb: [190, 213, 224], alpha: 0.42 },
      'Energy Advantage' => { rgb: [154, 191, 202], alpha: 0.42 },
      'Evergreen Glass' => { rgb: [122, 166, 145], alpha: 0.43 },
      # SketchUp cannot blur objects behind a pane. Keep frosted glass almost
      # opaque so it reads as privacy glazing instead of clear tinted glass.
      'Frosted Glass' => { rgb: [232, 236, 237], alpha: 0.94 },
      'Grey Laminated Glass' => { rgb: [112, 126, 137], alpha: 0.46 }
    }.freeze

    WINDOW_FRAME_FINISHES = {
      'Ultra Silver Gloss' => [98, 104, 108],
      'Black Aluminium' => [42, 45, 47],
      'White Aluminium' => [237, 238, 236],
      'Monument Aluminium' => [54, 57, 59]
    }.freeze

    # SBG hardware catalogue: a compact, independently maintained selector
    # for the functional hardware families used by our door contracts.  Each
    # record states what the generator must create rather than copying a
    # supplier's component geometry.
    DOOR_HARDWARE_SETS = {
      'External entry set — lever + deadlock' => { handle: 'lever', deadlock: true, privacy: false, weather_seal: true, hinges: 3, door_stop: true },
      'External pull handle + deadlock' => { handle: 'pull', deadlock: true, privacy: false, weather_seal: true, hinges: 3, door_stop: true },
      'Internal passage lever' => { handle: 'lever', deadlock: false, privacy: false, weather_seal: false, hinges: 3, door_stop: true },
      'Internal privacy lever' => { handle: 'lever', deadlock: false, privacy: true, weather_seal: false, hinges: 3, door_stop: true },
      'Cavity sliding privacy lock' => { handle: 'cavity_pull', deadlock: false, privacy: true, weather_seal: false, hinges: 0, door_stop: false },
      'Garage panel-lift remote set' => { handle: 'garage_remote', deadlock: true, privacy: false, weather_seal: true, hinges: 0, door_stop: false }
    }.freeze

    DOOR_JAMB_MATERIALS = {
      'Primed timber jamb' => [232, 232, 226],
      'Meranti timber jamb' => [151, 103, 70],
      'Aluminium door frame' => [98, 104, 108]
    }.freeze

    # SBG-owned opening family catalogue. These are functional construction
    # contracts, not imported third-party components. Each family records the
    # generator behaviour and allowable settings so AI and manual editing use
    # the same source of truth.
    WINDOW_FAMILIES = {
      'fixed' => { label: 'Fixed window', operation: 'fixed', panes: 1, shape: 'rectangular' },
      'sliding' => { label: 'Sliding window', operation: 'sliding', panes: 2, shape: 'rectangular' },
      'sliding_double' => { label: 'Double sliding window', operation: 'sliding', panes: 3, shape: 'rectangular' },
      'stacker' => { label: 'Stacker window', operation: 'sliding', panes: 3, shape: 'rectangular' },
      'stacker_double' => { label: 'Double stacker window', operation: 'sliding', panes: 4, shape: 'rectangular' },
      'awning' => { label: 'Awning window', operation: 'awning', panes: 1, shape: 'rectangular' },
      'casement' => { label: 'Casement window', operation: 'casement', panes: 1, shape: 'rectangular' },
      'french' => { label: 'French window', operation: 'casement', panes: 2, shape: 'rectangular' },
      'single_hung' => { label: 'Single hung window', operation: 'hung', panes: 2, shape: 'rectangular' },
      'double_hung' => { label: 'Double hung window', operation: 'hung', panes: 2, shape: 'rectangular' },
      'bifold' => { label: 'Bi-fold window', operation: 'bifold', panes: 4, shape: 'rectangular' },
      'bifold_double' => { label: 'Double bi-fold window', operation: 'bifold', panes: 6, shape: 'rectangular' },
      'louvre_glass' => { label: 'Glass louvre window', operation: 'louvre', panes: 6, shape: 'rectangular' },
      'louvre_metal' => { label: 'Metal louvre window', operation: 'louvre', panes: 6, shape: 'rectangular' },
      'hopper' => { label: 'Hopper window', operation: 'hopper', panes: 1, shape: 'rectangular' },
      'tilt_turn' => { label: 'Tilt and turn window', operation: 'tilt_turn', panes: 1, shape: 'rectangular' },
      'curtain' => { label: 'Curtain wall window', operation: 'fixed', panes: 4, shape: 'rectangular' },
      'custom' => { label: 'Custom rectangular window', operation: 'fixed', panes: 1, shape: 'rectangular' },
      'square_set' => { label: 'Square-set opening', operation: 'none', panes: 0, shape: 'rectangular' },
      'arched' => { label: 'Arched window', operation: 'fixed', panes: 1, shape: 'arched' },
      'round' => { label: 'Round window', operation: 'fixed', panes: 1, shape: 'round' },
      'raked' => { label: 'Raked window', operation: 'fixed', panes: 1, shape: 'raked' },
      'gable' => { label: 'Gable window', operation: 'fixed', panes: 1, shape: 'gable' },
      'skillion' => { label: 'Skillion window', operation: 'fixed', panes: 1, shape: 'skillion' },
      'corner' => { label: 'Corner window', operation: 'fixed', panes: 2, shape: 'corner' },
      'full_height_glazed_panel' => { label: 'Full-height glazed panel', operation: 'fixed', panes: 1, shape: 'rectangular', floor_level: true }
    }.freeze

    DOOR_FAMILY_LIBRARY = {
      'timber_glazed_entry' => { label: 'Timber glazed entry door', class: 'External Doors', operation: 'hinged', leaves: 1, hardware: 'External entry set — lever + deadlock' },
      'external_hinged' => { label: 'External hinged door', class: 'External Doors', operation: 'hinged', leaves: 1, hardware: 'External entry set — lever + deadlock' },
      'external_hinged_double' => { label: 'External double hinged door', class: 'External Doors', operation: 'hinged', leaves: 2, hardware: 'External entry set — lever + deadlock' },
      'external_glass_hinged' => { label: 'External glazed hinged door', class: 'External Doors', operation: 'hinged', leaves: 1, hardware: 'External entry set — lever + deadlock' },
      'pivot' => { label: 'Pivot door', class: 'External Doors', operation: 'pivot', leaves: 1, hardware: 'External pull handle + deadlock' },
      'french' => { label: 'French door', class: 'External Doors', operation: 'hinged', leaves: 2, hardware: 'External entry set — lever + deadlock' },
      'sliding' => { label: 'External sliding door', class: 'External Doors', operation: 'sliding', leaves: 2, hardware: 'External pull handle + deadlock' },
      'stacker_sliding' => { label: 'Stacker sliding door', class: 'External Doors', operation: 'sliding', leaves: 3, hardware: 'External pull handle + deadlock' },
      'bifold' => { label: 'External bi-fold door', class: 'External Doors', operation: 'bifold', leaves: 4, hardware: 'External pull handle + deadlock' },
      'internal_hinged' => { label: 'Internal hinged door', class: 'Internal Doors', operation: 'hinged', leaves: 1, hardware: 'Internal passage lever' },
      'double_hinged' => { label: 'Internal double hinged door', class: 'Internal Doors', operation: 'hinged', leaves: 2, hardware: 'Internal passage lever' },
      'internal_sliding' => { label: 'Internal sliding door', class: 'Internal Doors', operation: 'sliding', leaves: 1, hardware: 'Cavity sliding privacy lock' },
      'cavity' => { label: 'Cavity sliding door', class: 'Internal Doors', operation: 'sliding', leaves: 1, hardware: 'Cavity sliding privacy lock' },
      'internal_bifold' => { label: 'Internal bi-fold door', class: 'Internal Doors', operation: 'bifold', leaves: 2, hardware: 'Internal passage lever' },
      'square_set' => { label: 'Square-set opening', class: 'Internal Doors', operation: 'none', leaves: 0, hardware: nil },
      'panel_lift' => { label: 'Panel-lift garage door', class: 'Garage Doors', operation: 'garage_panel', leaves: 1, hardware: 'Garage panel-lift remote set' },
      'roller' => { label: 'Roller garage door', class: 'Garage Doors', operation: 'garage_roller', leaves: 1, hardware: 'Garage panel-lift remote set' },
      'tilt' => { label: 'Tilt garage door', class: 'Garage Doors', operation: 'garage_tilt', leaves: 1, hardware: 'Garage panel-lift remote set' }
    }.freeze

    EXTERNAL_CLADDING_TRIMS = {
      'James Hardie Scyon Axent Trim 405257 — 70x19mm' => {
        product_code: '405257', manufacturer: 'James Hardie', product: 'Scyon Axent Trim',
        width_mm: 70, thickness_mm: 19, length_mm: 3000, finish: 'Smooth'
      }
    }.freeze

    # Global SBG Australian residential opening model rules. These control
    # every generated framed opening; they are deliberately separated from a
    # project structural schedule. The latter can override member sizes in
    # office_catalogue.json after engineering confirmation.
    AU_RESIDENTIAL_OPENING_RULES = {
      rule_set: 'sbg.au.residential.opening/1.0',
      jamb_layout: 'double_king_and_jack_studs',
      include_cripple_studs_below_sill: true,
      include_cripple_studs_above_header: true,
      head_trimmer_mm: 45,
      header_depth_mm: 140,
      header_thickness_mm: 35,
      header_bearing_mm: 45,
      masonry_lintel_enabled: true,
      masonry_lintel_bearing_mm: 150,
      masonry_lintel_height_mm: 100,
      masonry_lintel_leg_mm: 75,
      masonry_lintel_thickness_mm: 6,
      masonry_lintel_recess_mm: 20,
      brick_sill_thickness_mm: 110,
      brick_sill_depth_mm: 230,
      brick_sill_pitch_degrees: 15,
      default_opening_direction: 'left'
    }.freeze

    # These are SBG construction defaults, expressed independently of any
    # third-party extension. The SBG library can override them by assembly ID.
    WALL_SYSTEMS = {
      brick_veneer: {
        assembly_id: 'sbg.wall.external.brick_veneer.250', classification: 'external',
        external_finish_mm: 110, cavity_mm: 50, frame_depth_mm: 90, lining_mm: 10,
        stud_width_mm: 45, stud_spacing_mm: 600, top_plates: 2, bottom_plates: 1,
        nogs_enabled: true, nog_spacing_mm: 1350, sarking: true,
        brick_sill: true, sill_projection_mm: 50, external_architrave_mm: 0
      },
      cladding: {
        assembly_id: 'sbg.wall.external.cladding.120', classification: 'external',
        external_finish_mm: 15, cavity_mm: 20, frame_depth_mm: 90, lining_mm: 10,
        stud_width_mm: 45, stud_spacing_mm: 600, top_plates: 2, bottom_plates: 1,
        nogs_enabled: true, nog_spacing_mm: 1350, sarking: true,
        brick_sill: false, sill_projection_mm: 0, external_architrave_mm: 70
      },
      internal_timber: {
        assembly_id: 'sbg.wall.internal.timber.90', classification: 'internal',
        external_finish_mm: 10, cavity_mm: 0, frame_depth_mm: 90, lining_mm: 10,
        stud_width_mm: 45, stud_spacing_mm: 600, top_plates: 1, bottom_plates: 1,
        nogs_enabled: true, nog_spacing_mm: 1350, sarking: false,
        brick_sill: false, sill_projection_mm: 0, external_architrave_mm: 0
      }
    }.freeze

    def self.office_catalogue_path
      File.join(File.dirname(__FILE__), 'office_catalogue.json')
    end

    def self.office_catalogue
      return {} unless File.exist?(office_catalogue_path)
      JSON.parse(File.read(office_catalogue_path))
    rescue JSON::ParserError => error
      UI.messagebox("Solid Building Group Build: office_catalogue.json is invalid: #{error.message}")
      {}
    end

    def self.length(value)
      return value.mm if value.is_a?(Numeric)
      text = value.to_s.strip
      # Catalogue numbers are declared in mm, independent of project display.
      text += 'mm' unless text.match?(/[a-z'\"]/i)
      text.sub(/(?<=\d)\s*in\z/i, '"').to_l
    end

    def self.profile_set(defaults, key, length_fields = [])
      configured = office_catalogue.fetch(key, {})
      overrides = configured.each_with_object({}) do |(name, values), result|
        profile = values.transform_keys(&:to_sym)
        length_fields.each { |field| profile[field] = length(profile[field]) if profile[field] }
        result[name] = profile
      end
      defaults.merge(overrides)
    end

    def self.walls
      profiles=profile_set(DEFAULT_WALLS, 'walls', [:thickness])
      profiles['Bagged brick veneer - NSW']=profiles.fetch('Brick veneer - NSW').merge(external_finish:'Common brick + bagging')
      {'Brick veneer - NSW'=>profiles.fetch('Brick veneer - NSW')}.merge(profiles)
    end
    def self.slabs = profile_set(DEFAULT_SLABS, 'slabs', [:thickness])
    def self.ceilings = profile_set(DEFAULT_CEILINGS, 'ceilings', [:thickness])
    def self.roofs = profile_set(DEFAULT_ROOFS, 'roofs')
    def self.floor_families = FLOOR_FAMILIES
    def self.roof_families = ROOF_FAMILIES
    def self.structural_families = STRUCTURAL_FAMILIES
    def self.stair_handrail_families = STAIR_HANDRAIL_FAMILIES
    def self.ceiling_families = CEILING_FAMILIES
    def self.openings = profile_set(DEFAULT_OPENINGS, 'openings', [:sill_projection, :external_trim])
    def self.opening_rules
      AU_RESIDENTIAL_OPENING_RULES.merge(office_catalogue.fetch('opening_rules', {}).transform_keys(&:to_sym))
    end

    def self.material(model, name, rgb)
      material = model.materials[name]
      return material if material

      material = model.materials.add(name)
      material.color = Sketchup::Color.new(*rgb)
      material
    end

    def self.window_glass_material(model, name)
      item = WINDOW_GLASS.fetch(name, WINDOW_GLASS['Clear Float'])
      material_name = "SB Glass — #{name}"
      result = material(model, material_name, item[:rgb])
      # Reapply catalogue appearance when editing an existing model so a
      # corrected glass definition repairs previously created windows too.
      result.color = Sketchup::Color.new(*item[:rgb])
      result.alpha = item[:alpha]
      result
    end

    def self.window_frame_material(model, name)
      material(model, "SB Window frame — #{name}", WINDOW_FRAME_FINISHES.fetch(name, WINDOW_FRAME_FINISHES['Ultra Silver Gloss']))
    end

    def self.door_hardware_set(name)
      DOOR_HARDWARE_SETS.fetch(name, DOOR_HARDWARE_SETS['External entry set — lever + deadlock'])
    end

    def self.door_jamb_material(model, name)
      material(model, "SB Door jamb — #{name}", DOOR_JAMB_MATERIALS.fetch(name, DOOR_JAMB_MATERIALS['Primed timber jamb']))
    end

    def self.library_material(model, choice_or_id, fallback_name, fallback_rgb)
      record = defined?(LibraryAdapter) ? LibraryAdapter.texture_record(choice_or_id) : nil
      return material(model, fallback_name, fallback_rgb) unless record

      name = "SBG #{record['name']}"
      name += " #{record['id'].split('.').last}" if record['tint_rgb']
      material = model.materials[name]
      created = material.nil?
      material ||= model.materials.add(name)
      path = LibraryAdapter.texture_path(record)
      texture_key = record['us_asset_path'] || record['texture_path']
      if path && File.exist?(path)
        stored_path = material.get_attribute('solid_building_group_build', 'library_texture_path').to_s
        if material.texture.nil? || stored_path != texture_key.to_s
          existing_colour = material.color unless created
          material.texture = path
          width = record['texture_width'].to_s
          material.texture.size = length(width) unless width.empty? || length(width) <= 0
          material.texture.size = [length(width),length(record['texture_height'])] if record['texture_height']
          material.color = existing_colour if existing_colour
        end
        # Surface calibration can change without replacing the supplier bitmap.
        if (record['us_asset_path'] || ['Cladding', 'Brickwork / Block Walls'].include?(record['category'])) && material.texture &&
            !record['texture_width'].to_s.empty? && !record['texture_height'].to_s.empty?
          width = length(record['texture_width'].to_s)
          height = length(record['texture_height'].to_s)
          if width > 0 && height > 0 &&
              ((material.texture.width - width).abs > 0.001 || (material.texture.height - height).abs > 0.001)
            material.texture.size = [width, height]
          end
        end
      elsif created
        material.color = Sketchup::Color.new(*fallback_rgb)
      end
      material.set_attribute('solid_building_group_build', 'library_material_id', record['id'])
      material.color=Sketchup::Color.new(*record['tint_rgb']) if created && record['tint_rgb']
      material.set_attribute('solid_building_group_build','display_colour_note',record['display_colour_note']) if record['display_colour_note']
      %w[base_material_id additional_finish_id finish_unit].each{|key|material.set_attribute('solid_building_group_build',key,record[key]) if record[key]}
      material.set_attribute('solid_building_group_build', 'library_texture_path', texture_key)
      material
    end

    def self.wall_system(profile_name)
      profile = walls.fetch(profile_name)
      name = profile_name.downcase
      key = if name.include?('brick')
              :brick_veneer
            elsif name.include?('cladding')
              :cladding
            else
              :internal_timber
            end
      system = WALL_SYSTEMS.fetch(key).dup
      # SBG's independently maintained assembly catalogue is the preferred
      # source for layer dimensions when it is available.
      if defined?(LibraryAdapter)
        assemblies = Array(LibraryAdapter.catalogue('assemblies/walls.json')['assemblies'])
        assembly = assemblies.find { |item| item['id'] == system[:assembly_id] }
        if assembly
          layers = Array(assembly['layers_external_to_internal'])
          system[:external_finish_mm] = layers.first['thickness_mm'].to_f if layers.first
          cavity = layers.find { |layer| layer['role'] == 'drainage_cavity' }
          frame = layers.find { |layer| layer['role'] == 'structure' }
          lining = layers.reverse.find { |layer| layer['role'].to_s.include?('lining') }
          system[:cavity_mm] = cavity['thickness_mm'].to_f if cavity
          system[:frame_depth_mm] = frame['thickness_mm'].to_f if frame
          system[:lining_mm] = lining['thickness_mm'].to_f if lining
          detail = assembly['opening_detail'] || {}
          system[:brick_sill] = detail['brick_sill'] unless detail['brick_sill'].nil?
          system[:external_architrave_mm] = detail['external_architrave_mm'].to_f if detail['external_architrave_mm']
        end
      end
      # Office wall-framing default, independent of legacy assembly dimensions.
      # Explicit choices remain in each wall's stored parameters.
      system[:frame_depth_mm] = 90
      system[:stud_width_mm] = 45
      system[:overall_thickness_mm] = system.values_at(:external_finish_mm,:cavity_mm,:frame_depth_mm,:lining_mm).sum(&:to_f)
      system
    end
  end
end
