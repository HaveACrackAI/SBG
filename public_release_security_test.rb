# Isolated Ruby fixtures: no active model access, native dialogs or live settings.
require 'json'
require 'tmpdir'
require 'digest'
require 'fileutils'

module PublicReleaseSecurityTest
  def self.run(root)
    fixture = Module.new
    fixture.define_singleton_method(:const_missing) { |name| SolidBuildingGroupBuild.const_get(name) }
    library = Module.new
    library_source = File.read(File.join(root, 'solid_building_group_build/project_library.rb'), encoding: 'UTF-8')
    serializer = library_source[/    def javascript\(value\).*?^    end/m]
    library.module_eval("extend self\n" + serializer)
    fixture.const_set(:ProjectLibrary, library)
    payload = {'label' => "</ScRiPt><script>void(0)</script><!-- & > \" café"}
    encoded = library.javascript(payload)
    raise 'HTML markup leaked through JSON' if encoded.match?(/[<>&]/)
    raise 'Original metadata changed' unless JSON.parse(encoded) == payload

    dialog_class = Class.new do
      attr_reader :html, :callbacks
      def initialize(**); @callbacks = {}; end
      def set_html(value); @html = value; end
      def add_action_callback(name, &block); @callbacks[name] = block; end
      def show; end
      def close; end
    end
    ui = Module.new
    ui.const_set(:HtmlDialog, dialog_class)
    fixture.const_set(:UI, ui)
    %w[window_editor window_layout_editor].each do |name|
      text = File.read(File.join(root, "solid_building_group_build/#{name}.rb"), encoding: 'UTF-8')
      text = text.lines.reject { |line| line.start_with?('require_relative ') }.join
      text = text.sub('module SolidBuildingGroupBuild', 'module DialogFixtures')
      fixture.module_eval(text, File.join(root, "solid_building_group_build/#{name}.rb"))
    end
    dialogs = fixture.const_get(:DialogFixtures)
    dialogs.define_singleton_method(:const_missing) { |name| fixture.const_get(name) }
    [dialogs::WindowEditor, dialogs::WindowLayoutEditor].each do |editor|
      editor.define_singleton_method(:const_missing) { |name| fixture.const_get(name) }
    end
    wall = Object.new
    wall.define_singleton_method(:get_attribute) { |*| 'Right' }
    dialogs::WindowEditor.show(Object.new, wall, payload)
    html = dialogs::WindowEditor.instance_variable_get(:@dialog).html
    raise 'Window metadata escaped script element' if html.include?('</ScRiPt>')
    serialized = html[/const data=(.*?),s=data.spec/, 1]
    raise 'Window label changed' unless JSON.parse(serialized)['spec'] == payload
    updated = {'window_type' => 'sliding', 'panel_modes' => payload['label']}
    dialogs::WindowLayoutEditor.show(Object.new, wall, {}, updated)
    html = dialogs::WindowLayoutEditor.instance_variable_get(:@dialog).html
    raise 'Arrangement metadata escaped script element' if html.include?('</ScRiPt>')
    raise 'Arrangement data changed' unless JSON.parse(html[/const d=(.*?);\n/, 1])['modes'] == payload['label']

    trace = File.read(File.join(root, 'solid_building_group_build/trace_setup.rb'), encoding: 'UTF-8')
    method = trace[trace.index('    def elevation_html(pages)')...trace.index('    def sharp_elevation_preview(page)')]
    viewer = Module.new
    viewer.const_set(:ProjectLibrary, library)
    viewer.module_eval("extend self\n" + method)
    pages = [{'title' => payload['label'], 'path' => 'synthetic.png'}]
    html = viewer.elevation_html(pages)
    raise 'Elevation metadata escaped script element' if html.include?('</ScRiPt>')
    raise 'Elevation data changed' unless JSON.parse(html[/const pages=(.*?);let index/, 1]) == pages

    recovery = File.read(File.join(root, 'solid_building_group_build/project_upgrade.rb'), encoding: 'UTF-8')
    fixture.module_eval(recovery.sub('module SolidBuildingGroupBuild', 'module RecoveryFixtures'))
    recovery_module = fixture.const_get(:RecoveryFixtures)
    job = Module.new
    recovery_module.const_set(:JobInfo, job)
    FileUtils.mkdir_p(File.join(root, 'tmp'))
    Dir.mktmpdir('sbg-public-recovery-', File.join(root, 'tmp')) do |directory|
      output = File.join(directory, 'own-company-output')
      job.define_singleton_method(:output_folder) { output }
      model_class = Struct.new(:path, :save_ok) do
        def modified?; false; end
        def save; save_ok; end
      end
      path = File.join(directory, 'any-user-project.skp')
      File.binwrite(path, 'synthetic project bytes, not a SketchUp model')
      model = model_class.new(path, true)
      result = recovery_module::ProjectUpgrade.create_recovery!(model)
      raise 'Recovery differs' unless File.binread(result) == File.binread(path)
      [[model_class.new('', true), 'Save the project'], [model_class.new(path, false), 'could not be saved']].each do |bad, message|
        begin
          recovery_module::ProjectUpgrade.create_recovery!(bad)
          raise 'Invalid model accepted'
        rescue RuntimeError => error
          raise unless error.message.include?(message)
        end
      end
      File.binwrite(result, 'tampered')
      begin
        recovery_module::ProjectUpgrade.verify_recovery!(model, result)
        raise 'Tampered recovery accepted'
      rescue RuntimeError => error
        raise unless error.message.include?('does not match')
      end
    end
    {passed: ['JSON data round trip', 'window dialog escaping', 'arrangement dialog escaping', 'elevation dialog escaping', 'user-selected project folder', 'unsaved and failed-save rejection', 'tampered recovery rejection'], model_access: false, native_dialogs: false}
  end
end
