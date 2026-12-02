# frozen_string_literal: true
require 'securerandom'
require 'tmpdir'
module SolidBuildingGroupBuild
  # Worker touches files/processes only; all SketchUp/UI work stays in poll.
  module ImperialImport
    extend self
    PathOnly = Struct.new(:path)

    def active?
      !@job.nil?
    end

    def cancel(dialog=nil)
      job=@job
      return unless job && (!dialog || job[:dialog].equal?(dialog))
      File.write(job[:cancel_path],'cancel')
      job[:cancelled]=true
    end

    def start(dialog,model,pdf,kind,options,registration:nil,existing_packet:nil,&complete)
      raise 'A drawing import is already running.' if active?
      saved_path=model.path.to_s.dup
      raise 'Save the SketchUp model before importing drawings.' if saved_path.empty?
      # Cancellation data belongs beside this project, not a shared global path.
      folder=File.join(File.dirname(saved_path),'SBG Project Data','import-jobs',SecureRandom.uuid)
      FileUtils.mkdir_p(folder)
      job={dialog:dialog,model:model,path:saved_path,cancel_path:File.join(folder,'cancel'),cancelled:false}
      path_only=PathOnly.new(saved_path)
      captured_options=options.dup
      architectural=registration ? JSON.parse(JSON.generate(registration)) : nil
      existing=existing_packet ? JSON.parse(JSON.generate(existing_packet)) : nil
      @job=job
      label=existing ? 'Registering the survey with your reviewed building alignment…' : 'Reading drawings…'
      dialog.execute_script("window.setBusy('drawingStatus',#{JSON.generate(label)})")
      job[:worker]=Thread.new do
        begin
          context={cancel_path:job[:cancel_path]}
          job[:packet]=existing || DrawingPacket.build(pdf,path_only,kind,**captured_options,supervisor:context)
          if kind=='survey' && architectural && DrawingPacket.compatible?(architectural,job[:packet]) && DrawingPacket.placement_review_missing(architectural).empty? && (architectural['plan_area_registration_required'] || job[:packet].dig('terrain_evidence','status')=='packet_locked')
            begin
              job[:registered]=DrawingPacket.register_site(architectural,job[:packet],supervisor:context)
            rescue StandardError=>error
              # Reading succeeded. Keep that evidence while placement remains
              # explicitly unverified; cancellation still discards completion.
              job[:registration_error]=error.message
            end
          end
        rescue StandardError=>error
          job[:error]=error.message
        ensure
          @job=nil if job[:setup_failed] && @job.equal?(job)
        end
      end
      timer=UI.start_timer(0.1,true) do
        valid=model==Sketchup.active_model && model.path==saved_path && dialog.visible?
        cancel(dialog) unless valid || job[:cancelled]
        next if job[:worker].alive?
        UI.stop_timer(timer)
        begin
          if valid && @job.equal?(job)
            if job[:cancelled]
              dialog.execute_script("window.setStatus('drawingStatus','Drawing import cancelled.',true)")
            elsif job[:error]
              dialog.execute_script("window.setStatus('drawingStatus',#{JSON.generate(job[:error])},true)")
            else
              message=complete.call(job[:packet],job[:registered],job[:registration_error])
              dialog.execute_script("window.setStatus('drawingStatus',#{JSON.generate(message)},false)")
            end
          end
        rescue StandardError=>error
          dialog.execute_script("window.setStatus('drawingStatus',#{JSON.generate(error.message)},true)") if valid
        ensure
          dialog.execute_script("window.finishBusy('drawingStatus')") if dialog.visible?
          @job=nil if @job.equal?(job)
        end
      end
      job[:timer]=timer
      nil
    rescue StandardError=>error
      if job && @job.equal?(job)
        job[:setup_failed]=true
        begin
          cancel(dialog)
        rescue StandardError
          # Supervisor still owns the process tree and watches parent lifetime.
        end
        begin
          UI.stop_timer(job[:timer]) if job[:timer]
          dialog.execute_script("window.setStatus('drawingStatus',#{JSON.generate(error.message)},true)")
          dialog.execute_script("window.finishBusy('drawingStatus')")
        rescue StandardError
          # A closed dialog bridge cannot receive cleanup feedback.
        end
        @job=nil unless job[:worker]&.alive?
      end
      raise
    end
  end
end
