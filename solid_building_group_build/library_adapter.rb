# frozen_string_literal: true

require_relative 'material_routes'
require_relative 'bagged_brick'

module SolidBuildingGroupBuild
  # Reads the SBG-controlled catalogue layer. This lets generated objects use
  # stable SBG IDs instead of relying on another extension's runtime objects.
  module LibraryAdapter
    extend self

    DEFAULT_LIBRARY_ROOT = File.expand_path('../../SB Library/SBG', __dir__).tr('\\', '/').freeze
    INTERNAL_LINING_CHOICES = [
      'Gyprock 10mm Standard',
      'Gyprock Aquachek 10mm',
      'Villaboard Wet Area',
      'Gyprock Firecheck 13mm'
    ].freeze

    def library_root
      ENV['SBG_LIBRARY_PATH'] || DEFAULT_LIBRARY_ROOT
    end

    def path(*parts)
      File.join(library_root, *parts)
    end

    def read_json(relative_path)
      JSON.parse(File.read(path(relative_path)))
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def manifest
      read_json('manifest.json')
    end

    def catalogue(relative_path)
      read_json(relative_path) || {}
    end

    def texture_index
      relative = manifest.to_h.fetch('catalogues', {})['texture_index'] || 'materials/texture_index.json'
      catalogue(relative)
    end

    def us_residential_catalogue
      @us_residential_catalogue ||= begin
        data = JSON.parse(File.read(File.join(__dir__, 'us_residential_library.json'), encoding: 'UTF-8'))
        outlines = catalogue('local_catalogue_assets/profile_outlines.json')
        (data.fetch('materials') + Array(data['retired_trim_profiles'])).each do |record|
          next unless record['redistribution_allowed'] == false && record['asset_kind'] == 'profile_geometry'
          outline = outlines[record['id']]
          record['profile_outline_mm'] ||= outline if outline.is_a?(Array)
        end
        data
      end
    end

    def us_residential?(model = (Sketchup.active_model if defined?(Sketchup) && Sketchup.respond_to?(:active_model)))
      model && model.get_attribute('solid_building_group_build', 'project_material_catalogue') == 'us_residential'
    end

    def texture_materials(categories = nil)
      us = us_residential?
      source = us ? us_materials.select { |record| us_catalogue_visible?(record) } : australian_materials
      records = source.map { |record| map_catalogue_record(record) }
      if defined?(ProjectLibrary)
        records += ProjectLibrary.us_rendering_records.reject { |row| row['deleted'] } if us
        personal = ProjectLibrary.personal_material_records_for_adapter
        personal = personal.select { |record| ProjectLibrary.us_personal_material?(record) == us }
        records += personal
      end
      records += australian_construction_materials(records) unless us
      return records if categories.nil?

      wanted = Array(categories).flat_map { |category| category_aliases(category) }
      records.select { |record| wanted.include?(record['category']) }
    end

    def us_materials
      us_residential_catalogue.fetch('materials')
    end

    def us_catalogue_visible?(record)
      return false if record['starter_visible']==false
      if record['redistribution_allowed'] == false
        return false if record['asset_kind'] == 'profile_geometry' && !record['profile_outline_mm']
        return false if record['us_asset_path'] && !us_asset_file(record)
        return false if record['us_preview_asset_path'] && !us_asset_file(record, preview: true)
      end
      return true unless ['Masonry', 'Solid Walls'].include?(record['category'])
      record['us_asset_path'] && record['texture_width'] && record['texture_height']
    end

    def australian_materials
      records = Array(texture_index['materials']) + [BaggedBrick.record(BaggedBrick::DEFAULT_ID)]
      records += SteelSections.australian_starter_records if defined?(SteelSections)
      records
    end

    def australian_construction_materials(existing)
      data = @australian_construction_materials ||= JSON.parse(File.read(File.join(__dir__, 'au_construction_materials.json'), encoding: 'UTF-8'))
      ids = existing.to_h { |record| [record['id'], true] }
      data.reject { |record| ids.key?(record['id']) }.map do |record|
        result = record.merge('origin'=>'imported')
        result['display_texture_path'] = australian_construction_asset(result) if result['starter_image']
        result
      end
    end

    def australian_construction_asset(record)
      image = record['starter_image']
      return unless record['country']=='AU' && image.to_s.match?(/\Aau\.[a-z0-9.-]+\.(?:jpg|jpeg|png)\z/i)

      catalogue_asset_file('au_starters', image)
    end

    def map_catalogue_record(record)
      return record if record['id'].to_s.start_with?('us.') && record['sbg_targets'].is_a?(Array)
      MaterialRoutes.map(record)
    end

    def category_aliases(category)
      groups = [
        ['Masonry', 'Brickwork / Block Walls'], ['Metal Sheeting', 'Roofing'],
        ['Insulation', 'Insulation / Sarking'], ['Slabs & Footings', 'Slabs and Footings'],
        ['Solid Wall', 'Solid Walls'], ['Skirting profiles', 'Architraves / Skirtings Profiles']
      ]
      groups.find { |names| names.include?(category) } || [category]
    end

    def section_dimensions(record)
      depth = record['section_depth_mm']; width = record['section_width_mm']
      unless depth && width
        match = record['name'].to_s.match(/\A([\d.]+)x([\d.]+)/)
        depth, width = match.captures.map(&:to_f) if match
      end
      [depth, width].map { |value| Float(value) }
    rescue ArgumentError, TypeError
      nil
    end

    def framing_section(depth, width, family: 'timber', target: 'wall.framing')
      materials_for(target).find do |record|
        dimensions = section_dimensions(record)
        next false unless dimensions && dimensions.zip([depth, width]).all? { |a,b| (a-b.to_f).abs < 0.01 }
        name = record['name'].to_s
        case family
        when 'LVL' then name.match?(/\bLVL\b/i)
        when 'steel' then record['subgroup']=='Housing steel framing' || name.include?('Steel Framing')
        else (record['subgroup']=='Timber framing' || name.include?('Timber Structural')) && !name.match?(/\bLVL\b/)
        end
      end
    end

    def materials_for(target)
      texture_materials.select { |record| Array(record['sbg_targets']).include?(target) }
    end

    def texture_choice(record)
      record['name'].to_s
    end

    def texture_choices(categories = nil, target: nil)
      records = (target ? materials_for(target) : texture_materials(categories)).sort_by { |record| [record['name'].to_s, record['brand'].to_s] }
      records = records.reject { |record| record['reference_only'] == true }
      records = records.reject{|record|ProjectLibrary.removed_material_ids.include?(record['id'])} if defined?(ProjectLibrary)
      name_counts = records.group_by { |record| texture_choice(record) }.transform_values(&:length)
      used = {}
      records.each_with_object({}) do |record, choices|
        label = texture_choice(record)
        label = "#{label} (#{record['brand']})" if name_counts[label] > 1
        label = "#{label} [#{record['id'].to_s[0, 8]}]" if used[label]
        used[label] = true
        choices[label] = record
      end
    end

    def texture_record(choice_or_id)
      key = choice_or_id.to_s
      return BaggedBrick.record(key) if BaggedBrick.record(key)
      if defined?(ProjectLibrary) && key.start_with?('us.rendering.')
        return ProjectLibrary.us_rendering_records.find { |row| row['id'] == key }
      end
      selected = texture_materials.find { |record| record['id'] == key }
      return selected if selected
      if defined?(ProjectLibrary) && !key.empty?
        saved_personal=ProjectLibrary.personal_material_records_for_adapter.find { |record| record['id']==key && (record['origin']=='personal' || (record['country']=='AU' && record['subgroup'].to_s.downcase.include?('decking') && Array(record['sbg_targets']).include?('floor.sheeting'))) }
        return saved_personal if saved_personal
      end
      other = if us_residential?
                key.start_with?('us.') ? us_materials : australian_materials
              elsif key.start_with?('us.')
                us_residential_catalogue.fetch('materials')
              else
                []
              end
      saved = other.find { |record| record['id'] == key }
      saved ||= Array(us_residential_catalogue['retired_trim_profiles']).find { |record| record['id'] == key } if key.start_with?('us.')
      saved ? map_catalogue_record(saved) : texture_choices.find { |label, _record| label == key }&.last
    end

    def framing_record(parameters)
      selected=texture_record(parameters['framing_material_id'])
      return selected if selected
      size="#{parameters.fetch('stud_depth_mm',90).to_f.round}x#{parameters.fetch('stud_width_mm',45).to_f.round}"
      name=parameters.fetch('frame_type','timber')=='steel' ? "#{size} Steel Framing" : "#{size} Timber Structural"
      materials_for('wall.framing').find{|r|r['name']==name} || framing_section(parameters.fetch('stud_depth_mm',90),parameters.fetch('stud_width_mm',45),family:parameters.fetch('frame_type','timber'))
    end

    def us_asset_file(record, preview: false)
      return unless record && record['country'] == 'US' && record['id'].to_s.start_with?('us.')

      relative = record[preview ? 'us_preview_asset_path' : 'us_asset_path']
      return unless relative.is_a?(String) && relative.match?(%r{\Aassets/us_residential/(?:[\w.-]+/)*[\w.-]+\.(?:jpe?g|png)\z}i)
      return if relative.split('/').any? { |part| part == '.' || part == '..' }

      catalogue_asset_file('us_residential', relative.delete_prefix('assets/us_residential/'))
    end

    def catalogue_asset_file(directory, filename)
      [__dir__, path('local_catalogue_assets')].each do |base|
        begin
          package = File.realpath(base)
          expected_root = File.join(package, 'assets', directory)
          root = File.realpath(expected_root)
          next unless root == expected_root

          file = File.realpath(File.join(root, filename))
          return file if file.start_with?(root + File::SEPARATOR) && File.file?(file) && File.readable?(file)
        rescue SystemCallError
          next
        end
      end
      nil
    end

    def preview_path(record)
      us_asset_file(record, preview: true) || texture_path(record)
    end

    def texture_path(record)
      packaged = us_asset_file(record)
      return packaged if packaged
      return record['display_texture_path'] if record && record['display_texture_path']
      if record && record['origin']=='personal' && defined?(ProjectLibrary)
        stored=ProjectLibrary.personal_material_records_for_adapter.find{|item|item['id']==record['id']}
        return stored['display_texture_path'] if stored && stored['display_texture_path']
      end
      return nil unless record && record['texture_path']
      return record['texture_path'] if BaggedBrick.record(record['id'])

      File.join(File.dirname(library_root), record['texture_path'])
    end

    def sbg_available?
      !manifest.nil?
    end

    def sbg_summary
      return nil unless sbg_available?

      catalogues = manifest.fetch('catalogues', {})
      {
        materials: Array(catalogue(catalogues['materials'])['materials']).length,
        walls: Array(catalogue(catalogues['walls'])['assemblies']).length,
        slabs: Array(catalogue(catalogues['slabs'])['assemblies']).length,
        roofs: Array(catalogue(catalogues['roofs'])['assemblies']).length,
        parents: Array(catalogue(catalogues['parents'])['parents']).length,
        ai_rules: Array(catalogue(catalogues['ai_rules'])['rules']).length,
        qa_rules: Array(catalogue(catalogues['qa_rules'])['checks']).length
      }
    end

    def available?
      defined?(Rubysketch::PlusSpec::Estimation3::LibraryEntity::Material)
    end

    def local_material_names
      return [] unless available?
      ObjectSpace.each_object(Rubysketch::PlusSpec::Estimation3::LibraryEntity::Material)
                 .filter_map { |item| item.displayname rescue nil }
                 .uniq.sort
    end

    def status_message
      summary = sbg_summary
      if summary
        return "SBG library connected: #{summary[:materials]} materials, #{summary[:walls]} walls, #{summary[:slabs]} slabs, #{summary[:roofs]} roofs, #{summary[:parents]} parametric parents, #{summary[:ai_rules]} AI rules and #{summary[:qa_rules]} QA checks."
      end

      names = local_material_names
      return "SBG library not found at #{library_root}." if names.empty?
      "SBG library not found at #{library_root}. A separate local runtime library currently exposes #{names.length} material names."
    end
  end
end
