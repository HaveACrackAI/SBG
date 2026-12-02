# frozen_string_literal: true

require 'json'
require 'open3'
require 'fileutils'
require 'securerandom'

module SolidBuildingGroupBuild
  # Converts a reviewed PDF into an SBG drawing packet. OCR and automatic page
  # classification produce review candidates only; they never create SBG
  # construction geometry without user confirmation.
  module ImperialDrawingPacket
    extend self

    def build(pdf_path, model, packet_kind = 'architectural', page_overrides = nil, project_lot: nil, project_area_m2: nil, dwelling_mode: 'single', measurement_system: nil, source_dimension_unit: nil, source_level_unit: nil, supervisor: nil)
      raise ArgumentError, 'Choose a PDF drawing package.' unless File.file?(pdf_path.to_s) && File.extname(pdf_path.to_s).downcase == '.pdf'
      raise ArgumentError, 'Save the SketchUp model before importing drawings.' if model.path.to_s.empty?

      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python

      script = File.join(__dir__, 'backend', 'imperial', 'drawing_packet_builder.py')
      raise 'The SBG drawing packet builder is missing.' unless File.file?(script)

      model_stem = File.basename(model.path, File.extname(model.path))
      output_dir = File.join(File.dirname(model.path), 'SBG Project Data', safe_name(model_stem), safe_name(packet_kind), 'imperial-runs', SecureRandom.uuid)
      FileUtils.mkdir_p(output_dir)
      command = [python, script, pdf_path.to_s, output_dir]
      raise 'Choose Single dwelling or Multiple dwellings.' unless %w[single multi].include?(dwelling_mode)
      command << "--dwelling-mode=#{dwelling_mode}"
      unless page_overrides.nil? || page_overrides.empty?
        overrides_path = File.join(output_dir, 'page-review-overrides.json')
        File.write(overrides_path, JSON.pretty_generate(page_overrides))
        command << overrides_path
      end
      command << "--project-lot=#{project_lot}" unless project_lot.to_s.strip.empty?
      command << "--project-area-m2=#{project_area_m2}" unless project_area_m2.to_s.strip.empty?
      unless measurement_system.to_s.empty?
        raise ArgumentError, 'Choose Metric or Imperial measurements.' unless %w[metric imperial].include?(measurement_system)
        command << "--measurement-system=#{measurement_system}"
      end
      unless source_dimension_unit.to_s.empty?
        raise ArgumentError, 'Choose a supported source drawing dimension unit.' unless %w[mm cm m in ft usft mixed].include?(source_dimension_unit)
        command << "--source-dimension-unit=#{source_dimension_unit}"
      end
      unless source_level_unit.to_s.empty?
        raise ArgumentError, 'Choose a supported source drawing level unit.' unless %w[mm m ft usft].include?(source_level_unit)
        command << "--source-level-unit=#{source_level_unit}"
      end
      run_owned(command,python,output_dir,supervisor)

      # SketchUp 2026 can return an empty stdout string from a successful
      # Windows child process. The packet file is the authoritative handoff.
      packet_path = File.join(output_dir, 'sbg-drawing-packet.json')
      raise 'The SBG drawing packet was not created.' unless File.file?(packet_path)

      packet = JSON.parse(File.read(packet_path))
      packet['packet_path'] = packet_path
      packet
    rescue JSON::ParserError => error
      raise "SBG drawing import returned invalid data: #{error.message}"
    end

    def register_site(architectural_packet, survey_packet, supervisor:nil)
      architectural_path = architectural_packet['packet_path'].to_s
      survey_path = survey_packet['packet_path'].to_s
      raise 'The architectural drawing packet is missing.' unless File.file?(architectural_path)
      raise 'The survey drawing packet is missing.' unless File.file?(survey_path)
      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python
      script = File.join(__dir__, 'backend', 'imperial', 'site_registration_builder.py')
      script = File.join(__dir__, 'backend', 'imperial', 'single_dwelling_registration.py') if architectural_packet['dwelling_mode'] == 'single'
      raise 'The SBG site registration builder is missing.' unless File.file?(script)
      run_dir=File.join(File.dirname(architectural_path),'registration-runs',SecureRandom.uuid)
      FileUtils.mkdir_p(run_dir)
      output_path = File.join(run_dir, 'sbg-registered-drawing-packet.json')
      input_path = architectural_path
      if architectural_packet['plan_area_registration_required'] || architectural_packet['dwelling_mode'] == 'single'
        input_path = File.join(run_dir, 'sbg-unit-registration-input.json')
        File.write(input_path, JSON.pretty_generate(architectural_packet))
      end
      run_owned([python,script,input_path,survey_path,output_path],python,run_dir,supervisor)
      raise 'Site registration did not create its result.' unless File.file?(output_path)
      packet = JSON.parse(File.read(output_path))
      packet['packet_path'] = architectural_path
      packet
    rescue JSON::ParserError => error
      raise "SBG site registration returned invalid data: #{error.message}"
    end

    def crop_plan_area(packet, area_id, bounds)
      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python
      script = File.join(__dir__, 'backend', 'imperial', 'plan_region_editor.py')
      result_path = File.join(File.dirname(packet.fetch('packet_path')), "plan-region-review-#{Process.pid}-#{Time.now.to_f.to_s.tr('.', '-')}.json")
      request = JSON.generate('packet' => packet, 'area_id' => area_id, 'bounds' => bounds, 'result_path' => result_path)
      stdout, stderr, status = Open3.capture3(python, '-X', 'utf8', script, stdin_data: request)
      raise "Plan crop failed: #{stderr.to_s.strip}" unless status.success?
      raise 'The updated plan crop result is missing.' unless File.file?(result_path)
      JSON.parse(File.read(result_path))
    end

    def prepare_trace_handoff(data)
      arch = data.dig('drawing_packets','architectural') || {}
      terrain = data.dig('drawing_packets','survey','terrain_evidence') || {}
      areas = Array(arch['plan_areas'])
      single = data.dig('project','dwelling_mode') != 'multi' && !arch['plan_area_registration_required'] && arch.dig('site_registration','method') == 'survey_title_polygon_shared_site_frame' && arch.dig('approved_trace_handoff','version').to_i < 2
      areas = Array(arch['project_setup_alignment_evidence']) if areas.empty? && arch['approved_trace_handoff']
      return data if single && (areas.empty? || areas.any? { |area|area['alignment_state']!='confirmed' })
      return data unless single || terrain['pdf_to_survey_affine']
      require 'tempfile'
      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python
      root = File.join(JobInfo.output_folder, 'Project Setup handoffs')
      FileUtils.mkdir_p(root)
      script = File.join(__dir__,'backend','imperial','packet_handoff.py')
      Tempfile.create(['sbg-approved-handoff','.json']) do |file|
        result_path = file.path
        file.close
        request = JSON.generate('data'=>data,'output_dir'=>root,'result_path'=>result_path)
        _stdout,stderr,status = Open3.capture3(python,'-X','utf8',script,stdin_data:request)
        raise "Project Setup conversion failed: #{stderr.to_s.strip}" unless status.success?
        JSON.parse(File.read(result_path))
      end
    end

    def create_trace_views(model, data)
      frame = data.dig('drawing_packets','architectural','approved_trace_handoff','site_to_building_affine_mm')
      return TraceSetup.create_views(model,data) if !frame || data.dig('project','dwelling_mode') == 'multi' || data.dig('drawing_packets','architectural','plan_area_registration_required')
      raise 'The single-dwelling setup frame is invalid.' unless frame.length == 6 && frame.all? { |value| Float(value).finite? }
      # Only setup references may be rebuilt. Never move an existing building.
      existing = model.entities.reject { |entity| entity.is_a?(Sketchup::Image) || TerrainSetup::MANAGED_ROLES.include?(entity.get_attribute(TerrainSetup::D,'site_role')) }
      raise 'Preserve the existing building: this setup frame can only be established before modelling.' unless existing.empty?
      a,b,c,d,tx,ty = frame.map(&:to_f)
      transform = Geom::Transformation.new([a,b,0,0,c,d,0,0,0,0,1,0,tx.mm,ty.mm,0,1])
      active_data = ExternalEnvelopeTool.instance_variable_get(:@active_data)
      if active_data&.dig('drawing_packets','architectural','approved_trace_handoff','version') == 1
        model.select_tool(nil)
        Array(data.dig('drawing_packets','architectural','levels')).each do |level|
          draft = ExternalEnvelopeTool.draft_for(level['id'])
          ExternalEnvelopeTool.store_draft(level['id'],draft.map { |point| point.transform(transform) }) if draft
        end
      end
      count = TraceSetup.create_views(model,data)
      model.start_operation('SBG Project Setup building coordinate frame',true,false,true)
      begin
        site = model.entities.select { |entity| TerrainSetup::MANAGED_ROLES.include?(entity.get_attribute(TerrainSetup::D,'site_role')) }
        site.each do |entity|
          locked = entity.locked?
          entity.locked = false if locked
          begin
            entity.transform!(transform)
          ensure
            entity.locked = true if locked
          end
        end
        setup = JSON.parse(model.get_attribute(TerrainSetup::D,'terrain_setup_json','{}'))
        setup['project_setup_building_frame'] = frame
        model.set_attribute(TerrainSetup::D,'terrain_setup_json',JSON.generate(setup))
        # Record the existing orientation convention; sources stay in survey coordinates.
        local = setup.fetch('local_transform')
        survey_transform = transform * Geom::Transformation.translation([(local['tx']*1000).mm,(local['ty']*1000).mm,0]) * Geom::Transformation.rotation(ORIGIN,Z_AXIS,local['angle'])
        orientation = JSON.parse(model.get_attribute(TerrainSetup::D,'project_orientation_json','{}'))
        source_north = orientation.fetch('project_setup_source_north_angle',model.shadow_info['NorthAngle'].to_f)
        north = (source_north - Math.atan2(b,a)*180.0/Math::PI) % 360
        model.shadow_info['NorthAngle'] = north
        model.set_attribute(TerrainSetup::D,'project_orientation_json',JSON.generate(orientation.merge('policy'=>ProjectOrientation::POLICY,'survey_to_model'=>survey_transform.to_a,'model_to_survey'=>survey_transform.inverse.to_a,'source_survey_coordinates_preserved'=>true,'project_setup_source_north_angle'=>source_north,'north_angle'=>north)))
        boundary = model.layers['SB_SITE_BOUNDARY']
        model.pages.each do |page|
          page.set_visibility(boundary,false) if boundary && page.get_attribute(TraceSetup::D,'trace_level_id')
        end
        boundary.visible = false if boundary && model.pages.selected_page&.get_attribute(TraceSetup::D,'trace_level_id')
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      count
    end

    def prepare_single_alignment(packet)
      require 'tempfile'
      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python
      script = File.join(__dir__, 'backend', 'imperial', 'unit_plan_alignment.py')
      result = Tempfile.create(['sbg-single-alignment','.json']) do |file|
        path = file.path
        file.close
        _stdout, stderr, status = Open3.capture3(python, '-X', 'utf8', script, stdin_data: JSON.generate('packet'=>packet,'prepare_single'=>true,'result_path'=>path))
        raise "Alignment preparation failed: #{stderr.to_s.strip}" unless status.success?
        JSON.parse(File.read(path))
      end
      raise result['error'] if result['error']
      result
    end

    def refine_plan_area(packet, area_id, guide)
      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python
      result_path = File.join(File.dirname(packet.fetch('packet_path')), "unit-alignment-review-#{Process.pid}-#{Time.now.to_f.to_s.tr('.', '-')}.json")
      request = JSON.generate('packet' => packet, 'area_id' => area_id, 'guide' => guide, 'result_path' => result_path)
      script = File.join(__dir__, 'backend', 'imperial', 'unit_plan_alignment.py')
      _stdout, stderr, status = Open3.capture3(python, '-X', 'utf8', script, stdin_data: request)
      raise "Unit alignment needs review: #{stderr.to_s.strip}" unless status.success? && File.file?(result_path)
      result = JSON.parse(File.read(result_path))
      raise result['error'] if result['error']
      result
    end

    def render_pdf_page(pdf_path, model, page_number)
      raise ArgumentError, 'Choose an architectural drawing PDF.' unless File.file?(pdf_path.to_s)
      raise ArgumentError, 'Save the SketchUp model before importing drawings.' if model.path.to_s.empty?

      python = find_python
      raise 'The local SBG document reader is unavailable.' unless python

      script = File.join(__dir__, 'backend', 'imperial', 'pdf_page_renderer.py')
      raise 'The SBG PDF page renderer is missing.' unless File.file?(script)

      model_stem = File.basename(model.path, File.extname(model.path))
      output_dir = File.join(File.dirname(model.path), 'SBG Project Data', safe_name(model_stem), 'manual-underlays')
      FileUtils.mkdir_p(output_dir)
      source_stem = safe_name(File.basename(pdf_path.to_s, File.extname(pdf_path.to_s)))
      output_path = File.join(output_dir, "manual-#{source_stem}-page-#{format('%02d', Integer(page_number))}.png")
      _stdout, stderr, status = Open3.capture3(python, script, pdf_path.to_s, page_number.to_s, output_path)
      raise "PDF page import failed: #{stderr.to_s.strip}" unless status.success?
      raise 'The selected PDF page was not rendered.' unless File.file?(output_path)

      output_path
    rescue ArgumentError
      raise
    rescue StandardError => error
      raise "PDF page import failed: #{error.message}"
    end

    private

    def run_owned(command,python,output_dir,supervisor=nil)
      request_id = SecureRandom.uuid
      result_path = File.join(output_dir,'import-process-result.json')
      request_path = File.join(output_dir,'import-process-request.json')
      request = {'request_id'=>request_id,'parent_pid'=>Process.pid,'command'=>command,
                 'cancel_path'=>supervisor ? supervisor.fetch(:cancel_path) : File.join(output_dir,'cancel'),
                 'result_path'=>result_path}
      File.write(request_path,JSON.generate(request))
      _stdout, stderr, status = Open3.capture3(python,File.join(__dir__,'backend','imperial','import_supervisor.py'),request_path)
      result = File.file?(result_path) ? JSON.parse(File.read(result_path)) : {}
      raise "Architectural drawing import failed: #{result['error'] || result['status'] || stderr.to_s.strip}" unless status.success? && result['request_id']==request_id && result['status']=='completed'
    end

    def find_python()
      candidates = [ENV['SBG_PYTHON_EXE']]
      candidates.concat(Dir.glob(File.join(Dir.home, '.cache', 'codex-runtimes', '*', 'dependencies', 'python', 'python.exe')))
      python = candidates.compact.find { |path| File.file?(path) }
      return unless python
      windowless = File.join(File.dirname(python),'pythonw.exe')
      # Never expose a console window for the isolated import supervisor.
      File.file?(windowless) ? windowless : nil
    end

    def safe_name(value)
      cleaned = value.to_s.gsub(/[^A-Za-z0-9 _.-]+/, '').strip
      cleaned.empty? ? 'SBG Project' : cleaned
    end
  end
end
