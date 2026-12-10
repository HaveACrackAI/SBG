# frozen_string_literal: true
require 'sketchup.rb'
require 'extensions.rb'
require 'json'
require 'digest'
require 'fileutils'

module SolidBuildingGroupBuild
  RELEASE_VERSION = '2.6.42'.freeze
  RELEASE_DATE = '10 Dec 2026 - abutment precision and upper framing'.freeze
  EXTENSION_ID = 'au.com.solidbuildinggroup.build'.freeze
  ROOT = File.dirname(__FILE__).freeze

  # Deliberately independent of the replaceable module's require chain.
  # Recovery requires this standard SketchUp startup loader to remain usable.
  module ReleaseRecovery
    extend self
    MANIFEST = 'sbg-release.json'
    PRIVATE = ['solid_building_group_build/company_defaults.json',
               'solid_building_group_build/icons/company-report-logo.png'].freeze

    def store
      File.join(ENV.fetch('LOCALAPPDATA'), 'SBG SketchUp', 'releases')
    end

    def verify(root, require_entry: true)
      manifest = JSON.parse(File.binread(File.join(root, MANIFEST)))
      files = manifest.fetch('files')
      raise 'Invalid release inventory' unless manifest['schema_version']==1 && files.is_a?(Hash) && !files.empty?
      raise 'Release inventory must preserve user settings' unless manifest['preserved_paths']==['solid_building_group_build/company_defaults.json']
      raise 'Private settings cannot be release content' unless (files.keys & PRIVATE).empty?
      raise 'Colliding release paths' unless files.keys.map(&:downcase).uniq.length==files.length
      files.each do |name, sha|
        raise 'Unsafe release path' unless name.is_a?(String) && !name.match?(/[\\:\x00]/) &&
          name.split('/').none? { |part| ['', '.', '..'].include?(part) } &&
          (name=='solid_building_group_build.rb' || name.start_with?('solid_building_group_build/'))
        raise 'Invalid release checksum' unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/)
        target=File.join(root,name)
        raise 'Release path leaves its root' unless File.realpath(target).start_with?(File.realpath(root)+File::SEPARATOR)
        raise "Missing or changed release file: #{name}" unless Digest::SHA256.file(target).hexdigest==sha
      end
      digest=Digest::SHA256.hexdigest(files.sort.map { |name,sha| "#{name}\0#{sha}\n" }.join)
      raise 'Invalid release identity' unless manifest['release_id']==digest
      raise 'Missing release loader or main' unless files.key?('solid_building_group_build.rb') && files.key?('solid_building_group_build/main.rb')
      raise 'Missing release startup entry' if require_entry && !files.key?('solid_building_group_build/release_entry.rb')
      manifest
    end

    def atomic(path, bytes)
      FileUtils.mkdir_p(File.dirname(path))
      temporary=File.join(File.dirname(path),".sbg-#{Process.pid}-#{rand(1_000_000)}")
      created=false
      begin
        File.open(temporary,File::WRONLY|File::CREAT|File::EXCL) { |file| created=true; file.binmode; file.write(bytes); file.flush; file.fsync }
        File.rename(temporary,path)
      ensure
        File.delete(temporary) if created && File.file?(temporary)
      end
    end

    def promote(root, storage=store)
      manifest=verify(root)
      identity=manifest.fetch('release_id')
      destination=File.join(storage,identity[0,16])
      if File.directory?(destination)
        raise 'Recovery snapshot identity collision' unless verify(destination)['release_id']==identity
      else
        pending=File.join(storage,".p-#{Process.pid}-#{rand(1_000_000)}")
        FileUtils.mkdir_p(storage)
        Dir.mkdir(pending)
        manifest.fetch('files').each_key { |name| atomic(File.join(pending,name),File.binread(File.join(root,name))) }
        atomic(File.join(pending,MANIFEST),File.binread(File.join(root,MANIFEST)))
        verify(pending)
        FileUtils.mkdir_p(storage)
        File.rename(pending,destination)
      end
      atomic(File.join(storage,'last_good.json'),JSON.generate({'release_id'=>identity}))
      identity
    end

    def restore(root, storage=store)
      pointer=JSON.parse(File.binread(File.join(storage,'last_good.json')))
      identity=pointer.fetch('release_id')
      raise 'Invalid recovery identity' unless identity.is_a?(String) && identity.match?(/\A[0-9a-f]{64}\z/)
      snapshot=File.join(storage,identity[0,16])
      prior=verify(snapshot,require_entry:false)
      raise 'Recovery pointer identity mismatch' unless prior['release_id']==identity
      current_path=File.join(root,MANIFEST)
      current=JSON.parse(File.binread(current_path)) if File.file?(current_path)
      if current
        hashes=current.fetch('files')
        raise 'Invalid candidate recovery inventory' unless hashes.is_a?(Hash) && current['schema_version']==1 &&
          hashes.values.all? { |sha| sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/) } &&
          current['release_id']==Digest::SHA256.hexdigest(hashes.sort.map { |name,sha| "#{name}\0#{sha}\n" }.join)
      end
      # Only overwrite unchanged, release-owned files (or missing release files).
      # Unrecognised owner edits require manual recovery; never silently replace them.
      planned=prior.fetch('files').keys | Array(current && current['files']&.keys)
      planned.each do |name|
        raise 'Unsafe current recovery inventory' unless name.is_a?(String) && !name.match?(/[\\:\x00]/) &&
          name.split('/').none? { |part| ['', '.', '..'].include?(part) } &&
          (name=='solid_building_group_build.rb' || name.start_with?('solid_building_group_build/')) && !PRIVATE.include?(name)
        path=File.join(root,name)
        parent=File.dirname(path)
        parent=File.dirname(parent) until File.exist?(parent)
        base=File.realpath(root)
        raise 'Linked recovery parent leaves installation' unless File.realpath(parent)==base || File.realpath(parent).start_with?(base+File::SEPARATOR)
        next unless File.exist?(path)
        raise 'Linked recovery target' unless File.realpath(path).start_with?(File.realpath(root)+File::SEPARATOR)
        actual=Digest::SHA256.file(path).hexdigest
        allowed=[prior['files'][name],current && current.fetch('files',{})[name]].compact
        raise "Owner-modified file needs manual recovery: #{name}" unless allowed.include?(actual)
      end
      # Retain a recovery inventory of candidate bytes before touching installation.
      rescue_root=File.join(storage,"failed-#{Time.now.to_i}-#{rand(1_000_000)}")
      planned.each { |name| path=File.join(root,name); atomic(File.join(rescue_root,name),File.binread(path)) if File.file?(path) }
      atomic(File.join(rescue_root,MANIFEST),File.binread(current_path)) if File.file?(current_path)
      prior.fetch('files').each_key { |name| atomic(File.join(root,name),File.binread(File.join(snapshot,name))) }
      (planned-prior.fetch('files').keys).each do |name|
        path=File.join(root,name)
        if File.file?(path)
          disabled="#{path}.sbg-disabled-#{rand(1_000_000)}"
          disabled="#{path}.sbg-disabled-#{rand(1_000_000)}" while File.exist?(disabled)
          File.rename(path,disabled)
        end
      end
      atomic(current_path,File.binread(File.join(snapshot,MANIFEST)))
      verify(root,require_entry:prior['files'].key?('solid_building_group_build/release_entry.rb'))
      identity
    end

    def failed(root,error,storage=store)
      begin
        restore(root,storage)
        message='The previous working SBG release was restored. Restart SketchUp before using SBG tools.'
      rescue StandardError => recovery_error
        message="SBG startup failed. Automatic recovery could not complete: #{recovery_error.message}. Keep the model unchanged and reinstall the last working package."
      end
      @failed=true
      UI.messagebox("#{message}\nStartup error: #{error.message}")
      false
    end

    def preflight(root,storage=store)
      verify(root)
      true
    rescue StandardError => error
      failed(root,error,storage)
    end

    def boot(root,storage=store)
      return false if @failed
      verify(root)
      yield
      result=SolidBuildingGroupBuild::ReleaseState.assessment(root)
      raise 'Release did not complete a healthy startup' unless result[:status]==:verified
      promote(root,storage)
      true
    rescue StandardError, ScriptError => error
      failed(root,error,storage)
    end
  end

  unless file_loaded?(__FILE__)
    if ReleaseRecovery.preflight(ROOT)
      extension=SketchupExtension.new('Solid Building Group Build',File.join(ROOT,'solid_building_group_build','release_entry'))
      extension.description='Independent Australian residential building tools, QA and build-list metadata.'
      extension.version=RELEASE_VERSION
      extension.creator='Solid Building Group'
      Sketchup.register_extension(extension,true)
    end
    file_loaded(__FILE__)
  end
end
