# frozen_string_literal: true
require 'json'
require 'digest'

module SolidBuildingGroupBuild
  # File identity and process activation are separate from saved-model conversion.
  module ReleaseState
    extend self
    MANIFEST = 'sbg-release.json'
    REQUIRED = %w[solid_building_group_build.rb solid_building_group_build/main.rb
      solid_building_group_build/release_entry.rb
      solid_building_group_build/project_upgrade.rb solid_building_group_build/tool_palette.rb
      solid_building_group_build/release_state.rb].freeze

    def verify(root)
      root = File.expand_path(root)
      path = File.join(root, MANIFEST)
      return {status: :unverified, issues: ['This installation has no release inventory. Install the complete release package before updating model data.']} unless File.file?(path)
      raw = File.binread(path)
      manifest = JSON.parse(raw)
      files = manifest.fetch('files')
      raise 'Invalid release inventory.' unless manifest['schema_version'] == 1 && files.is_a?(Hash) && !files.empty?
      preserved = ['solid_building_group_build/company_defaults.json']
      raise 'Release inventory must retain user settings.' unless manifest['preserved_paths'] == preserved && (files.keys & preserved).empty?
      raise 'Private company artwork is not release content.' if files.key?('solid_building_group_build/icons/company-report-logo.png')
      raise 'Release paths collide on Windows.' unless files.keys.map(&:downcase).uniq.length == files.length
      raise 'Release inventory omits required tools.' unless (REQUIRED - files.keys).empty?
      lines = files.sort.map { |name, sha| "#{name}\0#{sha}\n" }.join
      raise 'Release inventory identity is invalid.' unless manifest['release_id'] == Digest::SHA256.hexdigest(lines)
      issues = files.filter_map do |name, sha|
        raise 'Unsafe release path.' unless name.is_a?(String) && !name.match?(/[\\:\x00]/) &&
          name.split('/').none? { |part| ['', '.', '..'].include?(part) } &&
          (name == 'solid_building_group_build.rb' || name.start_with?('solid_building_group_build/'))
        raise 'Invalid release checksum.' unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/)
        target = File.expand_path(name, root)
        raise 'Release path escapes installation.' unless target.start_with?(root + File::SEPARATOR)
        next "Missing release file: #{name}" unless File.file?(target)
        actual = File.realpath(target)
        base = File.realpath(root) + File::SEPARATOR
        raise 'Release file points outside installation.' unless actual.start_with?(base)
        "Changed release file: #{name}" unless Digest::SHA256.file(target).hexdigest == sha
      end
      Dir.glob(File.join(root, 'solid_building_group_build', '**', '*')).each do |path|
        next if path.include?('/__pycache__/') && File.extname(path) == '.pyc'
        next unless File.file?(path) && path.match?(/\.(rb|rbe|rbs|py|pyc|js)\z/i)
        relative = path.delete_prefix(root + File::SEPARATOR).tr('\\', '/')
        issues << "Unrecognised executable file: #{relative}" unless files.key?(relative)
      end
      {status: issues.empty? ? :verified : :incomplete, issues: issues,
        release_id: manifest['release_id'], manifest_sha: Digest::SHA256.hexdigest(raw)}
    rescue StandardError => error
      {status: :incomplete, issues: ["Release verification failed: #{error.message}"]}
    end

    def capture_boot(root)
      @boot ||= {root: File.expand_path(root), state: verify(root)}
    end

    def complete_boot(root)
      current = verify(root)
      @boot[:complete] = true if @boot && @boot[:root] == File.expand_path(root) &&
        @boot[:state][:status] == :verified && current[:status] == :verified &&
        @boot[:state][:manifest_sha] == current[:manifest_sha]
    end

    def runtime_sources
      pending = [SolidBuildingGroupBuild]; seen = {}; sources = []
      until pending.empty?
        mod = pending.pop
        next if seen[mod.object_id]
        seen[mod.object_id] = true
        (mod.singleton_methods(false) + mod.singleton_class.private_instance_methods(false)).uniq.each { |name| sources << mod.method(name).source_location&.first }
        (mod.instance_methods(false) + mod.private_instance_methods(false)).uniq.each { |name| sources << mod.instance_method(name).source_location&.first }
        mod.constants(false).each do |name|
          next if mod.autoload?(name)
          value = mod.const_get(name, false)
          pending << value if value.is_a?(Module) && value.name.to_s.start_with?('SolidBuildingGroupBuild::')
        end
      end
      sources.compact.uniq
    end

    def assessment(root = SolidBuildingGroupBuild::ROOT, loaded_features: $LOADED_FEATURES, method_sources: runtime_sources)
      current = verify(root)
      return current unless current[:status] == :verified
      boot = @boot
      unless boot && boot[:root] == File.expand_path(root) &&
          boot[:state][:status] == :verified && boot[:state][:manifest_sha] == current[:manifest_sha]
        return current.merge(status: :restart_required,
          issues: ['Restart SketchUp to load this complete release before updating model data.'])
      end
      unless boot[:complete]
        return current.merge(status: :startup_incomplete,
          issues: ['SBG startup has not completed successfully. Keep the model unchanged until the complete release loads.'])
      end
      prefix = (File.expand_path(root).tr('\\', '/') + '/solid_building_group_build/').downcase
      mixed = loaded_features.any? do |feature|
        path = File.expand_path(feature).tr('\\', '/').downcase
        path.include?('/solid_building_group_build/') && path.match?(/\.(rb|rbe|rbs)\z/) && !path.start_with?(prefix)
      end
      return current.merge(status: :mixed_installation,
        issues: ['More than one SBG code location is loaded. Keep one active release and restart SketchUp before updating model data.']) if mixed
      outside = method_sources.any? do |source|
        !File.expand_path(source).tr('\\', '/').downcase.start_with?((File.expand_path(root).tr('\\', '/') + '/').downcase)
      end
      return current.merge(status: :mixed_installation,
        issues: ['SBG methods have been loaded from outside the active release. Restart with one complete release before updating model data.']) if outside
      current
    end
  end
end
