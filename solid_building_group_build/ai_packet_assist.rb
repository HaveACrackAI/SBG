# frozen_string_literal: true
require 'json'
require 'open3'
require 'fileutils'
require 'securerandom'
require 'digest'
require_relative 'ai_assistant'

module SolidBuildingGroupBuild
  module AIPacketAssist
    extend self

    def start(dialog, model, data)
      JobInfo.selected_dwelling_mode(data)
      raise 'An AI review is already running.' if @worker&.alive?
      raise 'Start the SketchUp MCP server before requesting AI assistance.' unless defined?(MCPforSketchUp::Core::Application) && MCPforSketchUp::Core::Application.running?
      packets = data['drawing_packets'] || {}
      raise 'Import both the architectural and survey packages first.' unless %w[architectural survey].all? { |k|packets[k].is_a?(Hash) && File.file?(packets[k].dig('source','pdf_path').to_s) }
      engine = DrawingPacket.compatible_engine(packets['architectural'], packets['survey'])
      script = DrawingPacket.backend_script('ai_packet_runner.py', packets['architectural'])
      script = File.join(__dir__,'backend','ai_review','metric_runner.py') if engine == 'metric'
      provider, executable = AIAssistant.resolve
      python = DrawingPacket.send(:find_python)
      raise 'The SBG document reader is unavailable.' unless python
      id = SecureRandom.uuid
      saved_job = model.get_attribute(JobInfo::D,'job_info_json')
      model_path = model.path
      root = File.join(review_root(packets), 'AI packet trials', id)
      FileUtils.mkdir_p(root)
      request = File.join(root,'request.json')
      output = File.join(root,'result.json')
      File.write(request,JSON.pretty_generate('request_id'=>id,'model_path'=>model.path,'packets'=>packets,'missing'=>JobInfo.project_setup_status(data)['missing']))
      @pending = nil
      @result = nil
      UI.stop_timer(@timer) if @timer
      @worker = Thread.new do
        begin
          _stdout, stderr, status = Open3.capture3(child_environment(provider, python),python,script,request,output,'--codex',executable)
          raise "AI assistance failed: #{stderr.to_s[-1500..] || stderr}" unless status.success? && File.file?(output)
          @result = JSON.parse(File.read(output))
        rescue StandardError => error
          @result = {'error'=>error.message}
        end
      end
      timer = UI.start_timer(0.5,true) do
        next if @worker.alive?
        UI.stop_timer(timer)
        result = @result
        if model != Sketchup.active_model || !dialog.visible?
          next
        elsif result['error']
          dialog.execute_script("window.setStatus('aiStatus',#{JSON.generate(result['error'])},true)")
          dialog.execute_script("window.finishBusy('aiStatus')")
        elsif result['request_id'] != id
          dialog.execute_script("window.setStatus('aiStatus','AI response did not match this request.',true)")
          dialog.execute_script("window.finishBusy('aiStatus')")
        else
          @pending = {'model'=>model,'model_path'=>model_path,'saved_job'=>saved_job,'before'=>JSON.generate(data),'data'=>data,'result'=>result,'engine'=>engine}
          dialog.execute_script("window.showAIReview(#{JSON.generate(result['report'])})")
          dialog.execute_script("window.finishBusy('aiStatus')")
        end
      end
      @timer = timer
      "AI review running via #{provider.capitalize} in a separate session. Original packets stay unchanged."
    end

    def review_root(packets)
      return JobInfo.output_folder unless JobInfo.company_defaults['output_folder'].to_s.strip.empty?
      packet = packets.dig('architectural','packet_path').to_s
      raise 'The imported drawing packet cache is unavailable. Reimport the drawings first.' unless File.file?(packet)
      File.dirname(packet)
    end

    def child_environment(provider, python)
      candidates = [ENV['SBG_POPPLER_BIN'],
        File.join(__dir__,'runtime','poppler','Library','bin'),
        File.expand_path('../poppler/Library/bin',File.dirname(python)),
        File.expand_path('../native/poppler/Library/bin',File.dirname(python))]
      poppler = candidates.compact.find { |path| File.file?(File.join(path,'pdftoppm.exe')) }
      env = {'SBG_AI_PROVIDER'=>provider}
      env['PATH'] = [poppler,ENV.fetch('PATH','')].join(File::PATH_SEPARATOR) if poppler
      env
    end

    def apply(dialog, model, current)
      pending = @pending
      raise 'No completed AI review is available.' unless pending && pending['model']==model
      raise 'The active project changed during review.' unless model==Sketchup.active_model && model.path==pending['model_path'] && model.get_attribute(JobInfo::D,'job_info_json')==pending['saved_job']
      raise 'Project information changed during review. Run AI assistance again.' unless JSON.generate(current)==pending['before']
      pending['result']['source_hashes'].each do |kind, expected|
        path = current.dig('drawing_packets',kind,'source','pdf_path')
        raise 'The source drawings changed. Run AI assistance again.' unless File.file?(path.to_s) && Digest::SHA256.file(path).hexdigest==expected
      end
      expected_engine = pending.fetch('engine')
      repaired = pending['result'].fetch('packets')
      raise 'AI response changed the packet import engine.' unless DrawingPacket.compatible_engine(repaired['architectural'], repaired['survey']) == expected_engine
      clean = current
      %w[architectural survey].each do |kind|
        clean = JobInfo.merge_packet(clean,pending['result']['packets'].fetch(kind),kind)
      end
      original_fields = current.dig('drawing_packets','architectural','project_fields') || {}
      repaired_fields = pending['result']['packets'].dig('architectural','project_fields') || {}
      {'client'=>'client_name','job_address'=>'street_address','suburb'=>'suburb','state'=>'state','postcode'=>'postcode','lot'=>'lot','deposited_plan'=>'deposited_plan'}.each do |target, source|
        next unless repaired_fields.key?(source)
        # Only replace scanner-derived values; preserve independent user edits.
        if current['project'][target].to_s == original_fields[source].to_s || current['project'][target].to_s.empty?
          clean['project'][target] = repaired_fields[source].to_s
        end
      end
      clean['levels'].each { |level|level['confirmed']=false }
      clean = JobInfo.save(model,clean,false)
      @pending = nil
      payload = {'data'=>clean,'stages'=>JobInfo::STAGES,'presets'=>JobInfo::PRESETS,'drawing_types'=>JobInfo::DRAWING_TYPES}
      dialog.execute_script("window.loadProjectSetup(#{JSON.generate(payload)})")
      status = JobInfo.project_setup_status(clean)
      "AI candidate applied for review. #{status['ready'] ? 'Ready for setup.' : "Still required: #{status['missing'].join('; ')}."} Save the model after review."
    end
  end
end
