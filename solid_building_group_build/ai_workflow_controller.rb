# frozen_string_literal: true

require 'json'
require 'cgi'
require 'date'
require 'time'
require 'pathname'
require 'digest'
require 'uri'

module SolidBuildingGroupBuild
  # Persistent stage controller for AI-led SBG design sessions. It limits the
  # controller route only; normal SBG use remains unchanged until a workflow is
  # explicitly started in the active model.
  module AIWorkflowController
    extend self

    D = 'solid_building_group_build'
    ATTRIBUTE = 'ai_workflow_controller_json'
    MANIFEST_PATH = File.join(__dir__, 'ai_workflow_manifest.json').freeze

    def manifest
      @manifest ||= JSON.parse(File.read(MANIFEST_PATH, encoding: 'UTF-8'))
    end

    def stages
      manifest.fetch('stages')
    end

    def stage_for(id)
      stages.find { |row| row.fetch('id') == id.to_s } || raise(ArgumentError, "Unknown SBG workflow stage: #{id}")
    end

    def state(model = Sketchup.active_model)
      value = saved_record(model)
      return nil if !value || value['status'] == 'reset'
      stage_for(value.fetch('current_stage')) unless value['status'] == 'complete'
      value
    rescue KeyError
      raise 'The saved SBG workflow state is invalid. Recover it before continuing.'
    end

    def saved_record(model)
      raw = model.get_attribute(D, ATTRIBUTE)
      return nil if raw.to_s.empty?
      value = JSON.parse(raw)
      raise 'The saved SBG workflow state is invalid. Recover it before continuing.' unless value.is_a?(Hash)
      value
    rescue JSON::ParserError
      raise 'The saved SBG workflow state is invalid. Recover it before continuing.'
    end
    private :saved_record

    def active?(model = Sketchup.active_model)
      value = state(model)
      value && value['status'] == 'active'
    end

    def start(model = Sketchup.active_model, route: 'new_concept')
      existing = state(model)
      return existing if existing && %w[active manual].include?(existing['status'])
      value = {
        'schema' => 1,
        'guide_revision' => manifest.fetch('guide_revision'),
        'status' => 'active',
        'route' => route.to_s,
        'current_stage' => stages.first.fetch('id'),
        'completed_stages' => [],
        'evidence' => {},
        'decisions' => [],
        'unresolved' => []
      }
      save(model, value.merge(packet_archive(saved_record(model))), 'Start SBG AI workflow')
    end

    def current(model = Sketchup.active_model)
      value = state(model) || start(model)
      return {'state' => value, 'stage' => nil, 'next_prompt' => completion_message} if value['status'] == 'complete'
      row = stage_for(value.fetch('current_stage'))
      if value['status'] == 'manual'
        return {'state' => value, 'stage' => row, 'next_prompt' => 'Manual control. AI work is paused; resume AI and review manual changes before continuing.'}
      end
      {'state' => value, 'stage' => row, 'next_prompt' => "Current stage: #{row.fetch('title')}. #{row.fetch('objective')}"}
    end

    def take_over_manually(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      return value if value['status'] == 'manual'
      raise 'Only an active AI workflow can hand over manual control.' unless value['status'] == 'active'
      save(model, value.merge('status' => 'manual'), 'Take over SBG model manually')
    end

    def resume_ai(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      return value if value['status'] == 'active'
      raise 'This workflow is not under manual control.' unless value['status'] == 'manual'
      save(model, value.merge('status' => 'active'), 'Resume SBG AI workflow')
    end

    def guard!(model, action)
      return true unless active?(model)
      value = state(model)
      row = stage_for(value.fetch('current_stage'))
      if %w[photorealistic_preview scene_generation].include?(action.to_s) && !value['completed_stages'].include?('external_works')
        raise 'Complete outside work and record whole-model client acceptance before preview or final scenes. Use resume_external_works for an older workflow that skipped this stage.'
      end
      return true if row.fetch('allowed_actions').include?(action.to_s)
      if row.fetch('id') == 'site' && action.to_s == 'ai_collaboration' && value.dig('provisional_concept', 'authorised') == true
        return true
      end
      raise "The active SBG workflow is at #{row.fetch('title')}. #{action.to_s.tr('_', ' ')} is locked until its stage."
    end

    def authorise_provisional_concept(model = Sketchup.active_model, approved:, assumptions:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      raise 'A provisional concept can only be authorised while the Site stage remains open.' unless value['status'] == 'active' && value['current_stage'] == 'site'
      raise 'The client must explicitly approve provisional concept work.' unless approved == true
      items = Array(assumptions).map { |item| item.to_s.strip }.reject(&:empty?)
      raise ArgumentError, 'Record the unresolved site assumptions before starting a provisional concept.' if items.empty?
      value['provisional_concept'] = {'authorised' => true, 'assumptions' => items, 'site_stage_open' => true}
      save(model, value, 'Authorise provisional SBG concept')
    end

    def authorise_provisional_site_model(model = Sketchup.active_model, approved:, assumptions:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      unless value['status'] == 'active' && value['completed_stages'].include?('site')
        raise 'Complete the Site stage before authorising provisional site modelling.'
      end
      raise 'The client must explicitly approve modelling from provisional site assumptions.' unless approved == true
      items = Array(assumptions).map { |item| item.to_s.strip }.reject(&:empty?)
      raise ArgumentError, 'Record the provisional site assumptions before modelling.' if items.empty?
      value['provisional_site_model'] = {
        'authorised' => true,
        'assumptions' => items,
        'compliance_verified' => false,
        'final_legal_setout_verified' => false
      }
      save(model, value, 'Authorise provisional SBG site modelling')
    end

    def create_assumed_flat_ground(model = Sketchup.active_model, outline_mm:, level_mm:)
      value = state(model)
      unless value && value['current_stage'] == 'construction' && assumed_flat_site?(value)
        raise 'Assumed ground requires an approved flat-site concept in Staged Construction.'
      end

      groups = model.entities.grep(Sketchup::Group)
      if groups.any? { |group| TerrainStamp.terrain?(group) }
        raise 'Survey or proposed terrain already exists. Preserve the existing site surfaces.'
      end
      outline = FloorOutline.validate(outline_mm)
      z = Float(level_mm)
      raise ArgumentError, 'Assumed ground elevation must be finite.' unless z.finite?

      previous = groups.select { |group| group.get_attribute(D, 'site_role') == 'assumed_flat_ground' }
      model.start_operation('Create assumed flat concept ground', true)
      begin
        ground = model.entities.add_group
        face = ground.entities.add_face(outline.map { |x,y| Geom::Point3d.new(x.mm, y.mm, z.mm) })
        raise ArgumentError, 'The assumed ground outline could not form a face.' unless face
        face.reverse! if face.normal.z < 0
        ground.name = 'SBG Assumed Flat Ground - Concept'
        ground.layer = TagStandard.ensure_tag(model, 'SB_SITE_ASSUMED_GROUND')
        ground.set_attribute(D, 'site_role', 'assumed_flat_ground')
        ground.set_attribute(D, 'assumed_level_mm', z)
        model.entities.erase_entities(previous) unless previous.empty?
        model.commit_operation
        ground
      rescue
        model.abort_operation
        raise
      end
    end

    def complete_stage(model = Sketchup.active_model, evidence: {}, approved: false)
      value = state(model) || raise('Start the SBG AI workflow first.')
      raise 'Resume AI and review manual changes before completing a stage.' if value['status'] == 'manual'
      raise 'The SBG AI workflow is already complete.' unless value['status'] == 'active'
      row = stage_for(value.fetch('current_stage'))
      if %w[client_preview final_scenes].include?(row.fetch('id')) && !value['completed_stages'].include?('external_works')
        raise 'Outside work and whole-model acceptance are missing. Use resume_external_works; preserve completed roof work.'
      end
      supplied = stringify_keys(evidence)
      missing = row.fetch('required_evidence').reject { |key| present?(supplied[key]) }
      raise "Cannot complete #{row.fetch('title')}: missing #{missing.join(', ')}." unless missing.empty?
      if row.fetch('id') == 'site' && supplied['site_approval'] != true
        raise "Site and source evidence needs the client's approval of the verified evidence or recorded assumptions before it can advance."
      end
      if row.fetch('id') == 'site' && supplied['site_evidence_status'] == 'provisional_pending_survey' &&
          value.dig('provisional_concept', 'authorised') != true
        raise 'Record client-approved site assumptions before completing the provisional Site stage.'
      end
      provisional_terrain = assumed_flat_site?(value) ||
        (value.dig('evidence', 'site', 'site_evidence_status') == 'provisional_pending_survey' &&
         value.dig('provisional_concept', 'authorised') == true &&
         value.dig('provisional_site_model', 'authorised') == true)
      terrain_may_be_deferred = provisional_terrain &&
        !model.entities.any? { |entity| TerrainStamp.terrain?(entity) }
      if row.fetch('id') == 'site' && supplied['site_evidence_status'] == 'assumed_flat_site' &&
          value.dig('provisional_concept', 'authorised') != true
        raise 'Record the client-approved flat-site assumptions before completing the Site stage.'
      end
      if row.fetch('id') == 'concept' && !complete_site_relationship_review?(supplied['site_relationships_reviewed'])
        raise 'Concept design needs the overall site relationship review before it can advance.'
      end
      if row.fetch('id') == 'construction_plan' && !valid_garage_slab_level_decision?(supplied['garage_slab_level_decision'])
        raise 'Construction Planning needs a recorded garage slab choice: not applicable, flush, or stepped with a positive drop in millimetres.'
      end
      if row.fetch('id') == 'construction_plan' && !valid_external_slab_level_decisions?(supplied['external_slab_level_decisions'])
        raise 'Construction Planning needs every accepted alfresco, patio and porch slab recorded as flush or stepped with a positive drop in millimetres.'
      end
      if row.fetch('id') == 'construction_plan' && !valid_ground_slab_schedule?(supplied['ground_slab_schedule'])
        raise 'Construction Planning needs every accepted ground-contact slab recorded with its construction type, positive thickness and finished level.'
      end
      deferred_stamp = terrain_may_be_deferred && supplied['terrain_stamp_decision'] == 'deferred_pending_survey'
      if row.fetch('id') == 'construction_plan' && !deferred_stamp && !valid_terrain_stamp_decision?(supplied['terrain_stamp_decision'])
        raise 'Construction Planning needs the chosen terrain-stamp working clearance in millimetres.'
      end
      groundwork = supplied['groundwork_checks']
      deferred_groundwork = terrain_may_be_deferred &&
        value.dig('evidence', 'construction_plan', 'terrain_stamp_decision') == 'deferred_pending_survey' &&
        groundwork.is_a?(Hash) && groundwork['slab_schedule_verified'] == true &&
        groundwork['terrain_stamp'] == 'deferred_pending_survey'
      if row.fetch('id') == 'construction' && !deferred_groundwork && !valid_groundwork_checks?(groundwork)
        raise 'Staged Construction needs the complete slab schedule verified and the proposed terrain stamp checked before it can advance.'
      end
      if row.fetch('approval_required') && approved != true
        raise "#{row.fetch('title')} needs explicit client approval before it can advance."
      end
      value['guide_revision'] = manifest.fetch('guide_revision')
      value['evidence'][row.fetch('id')] = supplied
      value['evidence'][row.fetch('id')]['client_approved'] = true if row.fetch('approval_required')
      value['completed_stages'] << row.fetch('id') unless value['completed_stages'].include?(row.fetch('id'))
      index = stages.index(row)
      if index == stages.length - 1
        value['status'] = 'complete'
        value['current_stage'] = 'complete'
      else
        value['current_stage'] = stages.fetch(index + 1).fetch('id')
      end
      save(model, value, "Complete SBG AI stage: #{row.fetch('title')}")
    end

    def revisit_free_draw_stage(model = Sketchup.active_model, stage:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      raise 'Resume AI and review manual changes before revisiting a stage.' if value['status'] == 'manual'
      unless JobInfo.data(model).dig('project', 'drawing_method') == 'free_draw'
        raise 'Use the applicable site or plan review action for this project.'
      end
      target = stage.to_s
      unless %w[concept construction_plan preflight construction roof external_works].include?(target) &&
          value.fetch('completed_stages').include?(target)
        raise ArgumentError, 'Choose an earlier completed design or build checkpoint.'
      end

      downstream = stages.drop_while { |row| row.fetch('id') != target }.map { |row| row.fetch('id') }
      value['completed_stages'] -= downstream
      previous_checks = (value['previous_checks'] ||= {})
      downstream.each do |id|
        evidence = value.fetch('evidence').delete(id)
        previous_checks[id] = evidence if evidence
      end
      value.delete('execution_plan')
      value['status'] = 'active'
      value['current_stage'] = target
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Revisit SBG Free Draw design checkpoint')
    end

    def reopen_concept_for_site_review(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      unless value['status'] == 'active' && value['current_stage'] == 'construction_plan' && value['completed_stages'].include?('concept')
        raise 'Only a completed Concept stage immediately awaiting Construction Planning can be reopened.'
      end
      value['current_stage'] = 'concept'
      value['completed_stages'].delete('concept')
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Reopen SBG concept site relationship review')
    end

    def resume_external_works(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      return value if value['status'] == 'active' && value['current_stage'] == 'external_works'
      unless value['status'] == 'active' && %w[client_preview final_scenes].include?(value['current_stage']) &&
          value['completed_stages'].include?('roof') && !value['completed_stages'].include?('external_works')
        raise 'Only an active workflow that skipped outside work after Roof can resume this checkpoint.'
      end
      value['current_stage'] = 'external_works'
      value['completed_stages'].delete('client_preview')
      value['evidence'].delete('client_preview')
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Resume missing SBG outside-work review')
    end

    def reopen_external_works_for_refinements(model = Sketchup.active_model, request:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      unless value['status'] == 'active' && %w[client_preview final_scenes].include?(value['current_stage']) &&
          value['completed_stages'].include?('external_works')
        raise 'Final refinements require a completed outside-work review awaiting preview or final scenes.'
      end
      text = request.to_s.strip
      raise ArgumentError, 'Record the client-requested refinement.' if text.empty?
      value['decisions'] << {'decision' => text, 'reason' => 'Client-requested final refinement; recheck affected work before renewed whole-model acceptance.'}
      value['current_stage'] = 'external_works'
      %w[external_works client_preview].each do |id|
        value['completed_stages'].delete(id)
        value['evidence'].delete(id)
      end
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Review client-requested final refinements')
    end

    def reopen_construction_plan_for_garage_slab_review(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      unless value['status'] == 'active' && value['current_stage'] == 'preflight' && value['completed_stages'].include?('construction_plan')
        raise 'Only a completed Construction Planning stage immediately awaiting Preflight can be reopened.'
      end
      value['current_stage'] = 'construction_plan'
      value['completed_stages'].delete('construction_plan')
      value['evidence'].delete('construction_plan')
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Reopen SBG construction plan garage slab review')
    end

    def reopen_preflight_for_coordination(model = Sketchup.active_model, reason:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      unless value['status'] == 'active' && value['current_stage'] == 'construction' && value['completed_stages'].include?('preflight')
        raise 'Only a completed Preflight stage immediately followed by Construction can be reopened.'
      end
      issue = reason.to_s.strip
      raise ArgumentError, 'Record the unresolved technical prerequisite.' if issue.empty?
      value['current_stage'] = 'preflight'
      value['completed_stages'].delete('preflight')
      value['evidence'].delete('preflight')
      value['unresolved'] << {'stage' => 'preflight', 'reason' => issue}
      value['guide_revision'] = manifest.fetch('guide_revision')
      save(model, value, 'Reopen SBG preflight coordination')
    end

    def record_reference(model = Sketchup.active_model, id:, kind:, title:, locator:, provenance:,
                         jurisdiction: nil, published_on: nil, checked_on: nil, review_on: nil)
      value = state(model) || raise('Start the SBG AI workflow first.')
      key, label, source = [id, title, provenance].map { |item| item.to_s.strip }
      raise ArgumentError, 'Give the reference an ID, title and source.' if [key, label, source].any?(&:empty?)
      kind = kind.to_s
      raise ArgumentError, 'Choose photo, pdf or research.' unless %w[photo pdf research].include?(kind)
      location = locator.to_s.strip
      reference = {'kind' => kind, 'title' => label, 'locator' => location, 'provenance' => source,
                   'jurisdiction' => jurisdiction.to_s.strip, 'recorded_at' => Time.now.utc.iso8601}
      {'published_on' => published_on, 'checked_on' => checked_on, 'review_on' => review_on}.each do |field, date|
        reference[field] = Date.iso8601(date.to_s).iso8601 if date
      end
      if kind == 'research'
        url = URI.parse(location)
        raise ArgumentError, 'Give the research source an HTTP or HTTPS address.' unless %w[http https].include?(url.scheme) && url.host && !url.userinfo
      else
        path = packet_reference_path(model, location)
        raise ArgumentError, 'Save the model and use a file path relative to its folder.' unless path
        reference['sha256'] = Digest::SHA256.file(path).hexdigest if File.file?(path) && File.readable?(path)
      end
      references = value['design_references'] ||= {}
      raise ArgumentError, 'That reference ID already exists. Use a new ID for a revised source.' if references.key?(key)
      references[key] = reference
      save(model, value, 'Record SBG design reference')
    end

    def record_brief_note(model = Sketchup.active_model, topic:, text:, status:, provenance:, references: [], conflicts: [])
      value = state(model) || raise('Start the SBG AI workflow first.')
      key, note, source = [topic, text, provenance].map { |item| item.to_s.strip }
      raise ArgumentError, 'Give the note a topic, text and source.' if [key, note, source].any?(&:empty?)
      raise ArgumentError, 'Choose confirmed, inferred, unverified or question.' unless %w[confirmed inferred unverified question].include?(status.to_s)
      refs = packet_reference_ids(value, references)
      conflicts = packet_reference_ids(value, conflicts)
      history = (value['brief_notes'] ||= {})[key] ||= []
      history << {'text' => note, 'status' => status.to_s, 'provenance' => source,
                  'references' => refs, 'conflicts' => conflicts, 'stage' => value['current_stage'],
                  'recorded_at' => Time.now.utc.iso8601}
      save(model, value, 'Record SBG design brief note')
    end

    def record_decision(model = Sketchup.active_model, decision:, reason: nil, topic: nil, status: 'accepted', references: [])
      value = state(model) || raise('Start the SBG AI workflow first.')
      text = decision.to_s.strip
      raise ArgumentError, 'Give the accepted decision.' if text.empty?
      entry = {'decision' => text, 'reason' => reason.to_s.strip}
      unless references == []
        entry['references'] = packet_reference_ids(value, references)
      end
      unless topic.nil?
        key = topic.to_s.strip
        raise ArgumentError, 'Name the decision topic, including dwelling/floor where relevant.' if key.empty?
        raise ArgumentError, 'Choose accepted, deferred or rejected.' unless %w[accepted deferred rejected].include?(status.to_s)
        entry.merge!('topic' => key, 'status' => status.to_s, 'recorded_at' => Time.now.utc.iso8601)
        # The history remains intact; only the current view replaces this topic.
        (value['current_decisions'] ||= {})[key] = entry.dup
      end
      value['decisions'] << entry
      save(model, value, 'Record SBG AI workflow decision')
    end

    # Read-only, compact execution context. Legacy prose is never guessed into facts.
    def working_context(model = Sketchup.active_model)
      value = state(model) || raise('Start the SBG AI workflow first.')
      plan=value['execution_plan']
      plan=nil if plan && plan['stage']!=value['current_stage']
      remaining=plan ? plan.fetch('actions',[]).reject{|action|%w[checked saved].include?(plan.dig('results',action,'status'))} : []
      {
        'status' => value['status'],
        'current_stage' => value['current_stage'],
        'completed_stages' => value['completed_stages'],
        'current_decisions' => value.fetch('current_decisions', {}),
        'legacy_decisions_need_reconciliation' => value.fetch('decisions', []).drop(value.fetch('decision_history_reviewed_through',0)).any? { |entry| !entry.key?('topic') },
        'unresolved' => value.fetch('unresolved', []).reject{|item|item.is_a?(Hash) && value.fetch('completed_stages',[]).include?(item['stage'])},
        'execution_plan' => plan,
        'remaining_actions' => remaining,
        'execution_timings' => value.fetch('execution_timings', {}),
        'client_brief' => value.dig('evidence', 'brief', 'client_brief'),
        'brief_notes' => value.fetch('brief_notes', {}).transform_values(&:last),
        'reference_titles' => value.fetch('design_references', {}).transform_values { |entry| entry.fetch('title') },
        'archived_packet_runs' => value.fetch('archived_packet_runs', []).length,
        'previous_checks' => value.fetch('previous_checks', {}),
        'site_assumptions' => value.dig('provisional_site_model', 'assumptions') || value.dig('provisional_concept', 'assumptions') || []
      }
    end

    def design_packet(model = Sketchup.active_model, topic: nil)
      value = saved_record(model) || raise('Start the SBG AI workflow first.')
      decisions = value.fetch('decisions', [])
      current = value.fetch('current_decisions', {})
      notes = value.fetch('brief_notes', {})
      archived = value.fetch('archived_packet_runs', [])
      if topic
        key = topic.to_s
        decisions = decisions.select { |entry| entry['topic'] == key }
        current = current.select { |name, _| name == key }
        notes = notes.select { |name, _| name == key }
        archived = archived.filter_map do |run|
          previous = run.fetch('decisions').select { |entry| entry['topic'] == key }
          previous_notes = run.fetch('notes').select { |name, _| name == key }
          next if previous.empty? && previous_notes.empty?
          run.merge('decisions' => previous, 'notes' => previous_notes)
        end
      end
      archived_entries = archived.flat_map { |run| run.fetch('decisions') + run.fetch('notes').values.flatten }
      ids = (decisions + notes.values.flatten + archived_entries).flat_map { |entry| Array(entry['references']) + Array(entry['conflicts']) }.uniq
      sources = value.fetch('design_references', {})
      sources = sources.select { |id, _| ids.include?(id) } if topic
      {'client_brief' => value.dig('evidence', 'brief', 'client_brief'),
       'current_decisions' => current, 'decision_history' => decisions,
       'current_notes' => notes.transform_values(&:last), 'note_history' => notes,
       'archived_runs' => archived,
       'references' => sources.transform_values { |entry| packet_reference_status(model, entry) }}
    end

    def confirm_current_brief(model = Sketchup.active_model, evidence:)
      value=state(model) || raise('Start the SBG AI workflow first.')
      text=evidence.to_s.strip
      raise ArgumentError,'Record the reviewed current choices before reconciling history.' if value.fetch('current_decisions',{}).empty? || text.empty?
      value['decision_history_reviewed_through']=value.fetch('decisions',[]).length
      value['current_brief_review']=text
      save(model,value,'Confirm reconciled SBG design brief')
    end

    def plan_execution(model = Sketchup.active_model, objective:, actions:, missing: [])
      value = state(model) || raise('Start the SBG AI workflow first.')
      text = objective.to_s.strip
      raise ArgumentError, 'Give the section objective.' if text.empty?
      raise ArgumentError, 'Give the supported action sequence.' unless actions.is_a?(Array) && !actions.empty? && actions.all? { |item| item.is_a?(String) && !item.strip.empty? }
      raise ArgumentError, 'Missing decisions must be a list of questions.' unless missing.is_a?(Array) && missing.all? { |item| item.is_a?(String) && !item.strip.empty? }
      previous=value['execution_plan']
      retained=previous && previous['stage']==value['current_stage'] && previous['objective']==text ? previous.fetch('results',{}).select{|action,_|actions.include?(action)} : {}
      value['execution_plan'] = {'stage' => value['current_stage'], 'objective' => text, 'actions' => actions, 'missing' => missing, 'results'=>retained}
      save(model, value, 'Plan SBG section execution')
    end

    def record_execution_result(model = Sketchup.active_model, action:, status:, evidence:)
      value=state(model) || raise('Start the SBG AI workflow first.')
      plan=value['execution_plan']
      raise ArgumentError,'Plan the current section before recording its results.' unless plan && plan['stage']==value['current_stage'] && plan['actions'].include?(action)
      raise ArgumentError,'Choose attempted, built, checked or saved.' unless %w[attempted built checked saved].include?(status)
      text=evidence.to_s.strip
      raise ArgumentError,'Record the actual result or verification evidence.' if text.empty?
      (plan['results'] ||= {})[action]={'status'=>status,'evidence'=>text}
      save(model,value,'Record SBG section result')
    end

    # Explicit measured durations only; no invented attribution of host thinking time.
    def record_execution_time(model = Sketchup.active_model, phase:, seconds:)
      value = state(model) || raise('Start the SBG AI workflow first.')
      raise ArgumentError, 'Unknown execution phase.' unless %w[retrieval modelling verification client_wait design_revision].include?(phase.to_s)
      amount = Float(seconds)
      raise ArgumentError, 'Duration must be finite and nonnegative.' unless amount.finite? && amount >= 0
      stage = (value['execution_timings'] ||= {})[value['current_stage']] ||= {}
      stage[phase.to_s] = stage.fetch(phase.to_s, 0) + amount
      save(model, value, 'Record measured SBG execution time')
    end

    def reset(model = Sketchup.active_model)
      archive = packet_archive(saved_record(model))
      unless archive.empty?
        save(model, {'status' => 'reset', 'current_stage' => stages.first.fetch('id')}.merge(archive), 'Reset SBG AI workflow')
        return nil
      end
      model.start_operation('Reset SBG AI workflow', true)
      model.delete_attribute(D, ATTRIBUTE)
      model.commit_operation
      nil
    rescue StandardError
      model.abort_operation
      raise
    end

    def show(model = Sketchup.active_model)
      payload = current(model)
      @dialog&.close
      @dialog = UI::HtmlDialog.new(dialog_title: 'SBG AI Workflow', preferences_key: 'SBGAIWorkflow', width: 520, height: 620, resizable: true)
      @dialog.set_html(dialog_html(payload))
      @dialog.add_action_callback('refreshWorkflow') { |_context| show(model) }
      @dialog.add_action_callback('takeOverManually') { |_context| switch_control(model, :take_over_manually) }
      @dialog.add_action_callback('resumeAI') { |_context| switch_control(model, :resume_ai) }
      @dialog.show
      payload
    rescue StandardError => error
      UI.messagebox("SBG AI workflow: #{error.message}")
      nil
    end

    def switch_control(model, action)
      raise 'The active model changed. Open AI Workflow in the current model.' unless Sketchup.active_model == model
      case action
      when :take_over_manually then take_over_manually(model)
      when :resume_ai then resume_ai(model)
      else raise ArgumentError, 'Choose manual control or resume AI.'
      end
      show(model)
    rescue StandardError => error
      UI.messagebox("SBG AI workflow: #{error.message}")
      nil
    end

    def completion_message
      'Workflow complete. The verified SBG model and standard scenes are ready. Make any final changes now; otherwise use the Architecturals button when you are ready. Architecturals has not been started automatically.'
    end

    private

    def assumed_flat_site?(value)
      value.dig('evidence', 'site', 'site_evidence_status') == 'assumed_flat_site' &&
        value.dig('provisional_concept', 'authorised') == true &&
        value.dig('provisional_site_model', 'authorised') == true
    end

    def packet_archive(value)
      return {} unless value
      runs = value.fetch('archived_packet_runs', [])
      brief = value.dig('evidence', 'brief', 'client_brief')
      decisions = value.fetch('decisions', [])
      notes = value.fetch('brief_notes', {})
      if brief || !decisions.empty? || !notes.empty?
        runs = runs + [{'client_brief' => brief, 'decisions' => decisions, 'notes' => notes,
                        'archived_at' => Time.now.utc.iso8601}]
      end
      references = value.fetch('design_references', {})
      return {} if runs.empty? && references.empty?
      {'archived_packet_runs' => runs, 'design_references' => references}
    end

    def packet_reference_ids(value, ids)
      known = value.fetch('design_references', {})
      raise ArgumentError, 'Choose reference IDs recorded in this model.' unless ids.is_a?(Array) && ids.all? { |id| known.key?(id) }
      ids.uniq
    end

    def packet_reference_path(model, locator)
      return if model.path.to_s.empty? || locator.empty? || locator.match?(/[:\\\x00]/)
      return if Pathname.new(locator).absolute? || locator.split('/').include?('..')
      base = File.dirname(model.path)
      path = File.join(base, locator)
      # Resolve existing symlinks before opening a project reference.
      if File.exist?(path)
        return unless File.realpath(path).start_with?(File.realpath(base) + '/')
      end
      path
    end

    def packet_reference_status(model, entry)
      status = if entry['kind'] == 'research'
                 'check_source'
               else
                 path = packet_reference_path(model, entry.fetch('locator'))
                 if !path || !File.file?(path) || !File.readable?(path)
                   'unavailable'
                 elsif !entry['sha256']
                   'unverified'
                 elsif Digest::SHA256.file(path).hexdigest != entry['sha256']
                   'changed'
                 else
                   'available'
                 end
               end
      status = 'stale' if %w[available check_source].include?(status) && entry['review_on'] && entry['review_on'] <= Date.today.iso8601
      entry.merge('availability' => status)
    rescue SystemCallError
      entry.merge('availability' => 'unavailable')
    end

    def save(model, value, operation)
      model.start_operation(operation, true)
      model.set_attribute(D, ATTRIBUTE, value.to_json)
      model.commit_operation
      value
    rescue StandardError
      model.abort_operation
      raise
    end

    def stringify_keys(value)
      value.each_with_object({}) { |(key, item), result| result[key.to_s] = item }
    end

    def present?(value)
      !(value.nil? || value == false || (value.respond_to?(:empty?) && value.empty?))
    end

    def complete_site_relationship_review?(value)
      return false unless value.is_a?(Hash)
      %w[house_position vehicle_access pedestrian_entry private_outdoor_space orientation_and_levels].all? do |key|
        present?(value[key])
      end
    end

    def valid_garage_slab_level_decision?(value)
      return false unless value.is_a?(Hash)
      status = (value['status'] || value[:status]).to_s
      garage_present = value.key?('garage_present') ? value['garage_present'] : value[:garage_present]
      return garage_present == false if status == 'not_applicable'
      return false unless garage_present == true
      return true if status == 'flush'
      return false unless status == 'stepped'
      Float(value['drop_mm'] || value[:drop_mm]).positive?
    rescue ArgumentError, TypeError
      false
    end

    def valid_external_slab_level_decisions?(value)
      return false unless value.is_a?(Hash) && value['all_accepted_areas_accounted_for'] == true
      areas = value['areas']
      return false unless areas.is_a?(Array)
      areas.all? do |area|
        next false unless area.is_a?(Hash) && present?(area['name'])
        status = area['status'].to_s
        status == 'flush' || (status == 'stepped' && Float(area['drop_mm']).positive?)
      rescue ArgumentError, TypeError
        false
      end
    end

    def valid_ground_slab_schedule?(value)
      return false unless value.is_a?(Hash) && value['all_accepted_areas_accounted_for'] == true
      areas = value['areas']
      return false unless areas.is_a?(Array) && !areas.empty?
      areas.all? do |area|
        next false unless area.is_a?(Hash) && present?(area['name']) && present?(area['construction_type'])
        next false unless Float(area['thickness_mm']).positive?
        status = area['status'].to_s
        status == 'datum' || status == 'flush' || (status == 'stepped' && Float(area['drop_mm']).positive?)
      rescue ArgumentError, TypeError
        false
      end
    end

    def valid_terrain_stamp_decision?(value)
      value.is_a?(Hash) && Float(value['working_clearance_mm']).finite? && Float(value['working_clearance_mm']) >= 0
    rescue ArgumentError, TypeError
      false
    end

    def valid_groundwork_checks?(value)
      return false unless value.is_a?(Hash) && value['slab_schedule_verified'] == true
      terrain = value['terrain_stamp']
      terrain.is_a?(Hash) && terrain['proposed_terrain_valid'] == true &&
        terrain['existing_terrain_preserved'] == true && Float(terrain['working_clearance_mm']) >= 0
    rescue ArgumentError, TypeError
      false
    end

    def dialog_html(payload)
      value = payload.fetch('state')
      completed = Array(value['completed_stages'])
      control = ''
      if value['status'] == 'manual'
        body = '<h2>Manual control</h2><p>You can use the normal SBG tools. AI work is paused. Your workflow stage, decisions and approvals are retained.</p><p>When resuming AI, review the current model and recheck work affected by your manual edits before continuing.</p>'
        control = "<button onclick='sketchup.resumeAI()'>Resume AI</button> "
      elsif value['status'] == 'complete'
        body = "<h2>Workflow complete</h2><p>#{CGI.escapeHTML(completion_message)}</p>"
      else
        row = payload.fetch('stage')
        evidence = row.fetch('required_evidence').map { |item| "<li>#{CGI.escapeHTML(item.tr('_', ' '))}</li>" }.join
        allowed = row.fetch('allowed_actions').map { |item| "<li>#{CGI.escapeHTML(item.tr('_', ' '))}</li>" }.join
        provisional = Array(row['provisional_actions']).map { |item| "<li>#{CGI.escapeHTML(item.tr('_', ' '))}</li>" }.join
        provisional_html = provisional.empty? ? '' : "<h3>Available after explicit provisional approval</h3><ul>#{provisional}</ul>"
        approval = row.fetch('approval_required') ? '<p><strong>Client approval is required to leave this stage.</strong></p>' : ''
        body = "<p class='count'>Stage #{stages.index(row) + 1} of #{stages.length}</p><h2>#{CGI.escapeHTML(row.fetch('title'))}</h2><p>#{CGI.escapeHTML(row.fetch('objective'))}</p>#{approval}<h3>Evidence needed</h3><ul>#{evidence}</ul><h3>Available in this stage</h3><ul>#{allowed}</ul>#{provisional_html}"
        control = "<button onclick='sketchup.takeOverManually()'>Take over manually</button> "
      end
      completed_html = completed.empty? ? '<li>None yet</li>' : completed.map { |id| "<li>#{CGI.escapeHTML(stage_for(id).fetch('title'))}</li>" }.join
      "<!doctype html><html><style>body{font:14px Segoe UI;padding:22px;color:#263746}h2{color:#0873a5;margin:4px 0 12px}h3{margin-top:20px}.count{color:#607786;text-transform:uppercase;letter-spacing:.08em}button{padding:9px 14px;border:1px solid #9fb6c3;background:#edf5f8;cursor:pointer}</style><body>#{control}<button onclick='sketchup.refreshWorkflow()'>Refresh status</button>#{body}<h3>Completed stages</h3><ul>#{completed_html}</ul></body></html>"
    end
  end
end
