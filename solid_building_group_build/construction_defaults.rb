# frozen_string_literal: true
require 'json'
require 'fileutils'
# A session trial must reuse the library already loaded by SketchUp.
require_relative 'project_library' unless defined?(::SolidBuildingGroupBuild::ProjectLibrary)

module SolidBuildingGroupBuild
  module ConstructionDefaults
    extend self
    D='solid_building_group_build'
    KEY='construction_defaults_json'
    SLOTS={'brick_wall'=>'Brick wall','clad_wall'=>'Clad wall','internal_wall'=>'Internal wall','floor'=>'Slab / floor','roof'=>'Roof','ceiling'=>'Ceiling'}.freeze

    def company_path(us: LibraryAdapter.us_residential?)
      filename=us ? 'construction_defaults_us.json' : 'construction_defaults.json'
      File.join(ProjectLibrary.store_root,filename)
    end

    def saved_company(us: LibraryAdapter.us_residential?)
      path=company_path(us:us)
      File.file?(path) ? JSON.parse(File.read(path)) : {}
    end

    def company(us: LibraryAdapter.us_residential?)
      starters(us:us).merge(saved_company(us:us))
    end

    def starters(us:)
      return LibraryAdapter.us_residential_catalogue.fetch('defaults') if us

      @au_starters ||= JSON.parse(File.read(File.join(__dir__, 'au_construction_starters.json'), encoding: 'UTF-8'))
    end

    def preset_records(us: LibraryAdapter.us_residential?)
      records=ProjectLibrary.request('list_presets')
      bundled=starters(us:us).filter_map do |slot,record|
        next unless SLOTS.key?(slot)

        record.merge('category'=>slot.end_with?('_wall') ? 'wall' : slot)
      end
      bundled+records
    end

    def new_project?(model)
      !model.get_attribute(D,'job_info_json') && model.entities.none?{|entity|entity.get_attribute(D,'kind')}
    end

    def project(model=Sketchup.active_model)
      stored=model.get_attribute(D,KEY)
      stored ? JSON.parse(stored) : (new_project?(model) ? company(us:LibraryAdapter.us_residential?(model)) : {})
    end

    def specification(slot,model=Sketchup.active_model)
      project(model).dig(slot,'specification')
    end

    def wall_slot(type)
      return 'internal_wall' if type.to_s.match?(/internal/i)
      type.to_s.match?(/cladd/i) ? 'clad_wall' : 'brick_wall'
    end

    def eligible?(slot,record)
      spec=record['specification'] || {}
      case slot
      when 'ceiling'
        record['category']=='ceiling' && %w[Flat Raked].include?(spec['ceiling_shape']) &&
          ['Square set', 'Coved'].include?(spec['ceiling_junction'])
      when 'roof' then record['category']=='roof' && spec['kind']=='roof'
      when 'floor' then record['category']=='floor' && %w[slab timber].include?(spec['assembly_kind'])
      else record['category']=='wall' && spec['fields'].is_a?(Hash) && wall_slot(spec.dig('fields','wall_type'))==slot
      end
    end

    def build(identifiers,records=preset_records)
      raise 'Choose construction presets from the list.' unless identifiers.is_a?(Hash) && (identifiers.keys-SLOTS.keys).empty?
      identifiers.each_with_object({}) do |(slot,id),result|
        next if id.to_s.empty?
        record=records.find{|item|item['id']==id && eligible?(slot,item)}
        raise "Choose an available #{SLOTS.fetch(slot).downcase} preset." unless record
        result[slot]=record.slice('id','name','specification')
      end
    end

    def save_company(choices,us: LibraryAdapter.us_residential?)
      path=company_path(us:us)
      FileUtils.mkdir_p(File.dirname(path))
      temporary=path+'.tmp'
      File.write(temporary,JSON.generate(choices))
      File.rename(temporary,path)
    end

    def save_project(model,choices)
      raise 'Return to the original project first.' unless model==Sketchup.active_model
      if LibraryAdapter.us_residential?(model)
        choices = project(model).slice('timber_floor').merge(choices)
      end
      model.start_operation('SBG project construction defaults',true)
      begin
        model.set_attribute(D,KEY,JSON.generate(choices))
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
    end

    def update(slot,specification)
      raise 'Unknown construction default.' unless SLOTS.key?(slot)
      category=slot.end_with?('_wall') ? 'wall' : slot
      current=saved_company
      previous=current[slot] || {}
      record={'name'=>previous['name'] || company.dig(slot,'name') || "Default #{SLOTS.fetch(slot).downcase}",'category'=>category,'specification'=>specification}
      record['id']=previous['id'] if previous['id']
      raise 'Choose the matching construction type.' unless eligible?(slot,record)
      saved=ProjectLibrary.request('save_preset','record'=>record)
      current[slot]=saved.slice('id','name','specification')
      save_company(current)
    end

    def edit(slot,&saved)
      raise 'Unknown construction default.' unless SLOTS.key?(slot)
      spec=company.dig(slot,'specification')
      case slot
      when 'brick_wall','clad_wall','internal_wall' then edit_wall(slot,spec,&saved)
      when 'ceiling'
        require_relative 'ceiling_construction_panel'
        CeilingConstructionPanel.show(spec.to_h, ZoneStage.ceiling_insulation_choices) do |configured|
          update(slot, configured)
          saved.call
        end
      when 'floor'
        selection=FloorInput.choose_assembly unless spec
        return if !spec && !selection
        kind=spec&.fetch('assembly_kind',nil) || selection.first.to_s
        construction=spec&.fetch('construction',nil) || (kind=='slab' ? SlabTool::REFERENCE.merge('type'=>selection.last) : TimberFloor::DEFAULT.merge('type'=>selection.last))
        FloorLibrary.show(kind:kind,spec:construction,defaults_editor:true) do |configured|
          update(slot,FloorConstruction.preset(kind,configured));saved.call
        end
      when 'roof'
        RoofLibrary.show(spec&.fetch('choices',nil) || {},defaults_editor:true) do |configured|
          update(slot,{'kind'=>'roof','choices'=>RoofLibrary.apply({},configured)});saved.call
        end
      end
    end

    def edit_wall(slot,spec,&saved)
      type=spec&.dig('fields','wall_type') || {'brick_wall'=>'Masonry Veneer','clad_wall'=>'Cladding','internal_wall'=>'Internal Only'}.fetch(slot)
      profile=SolidBuildingGroupBuild::WALL_TYPE_TO_PROFILE.fetch(type)
      parameters=Generators.default_wall_parameters(profile,2700,'Right')
      lining=LibraryAdapter::INTERNAL_LINING_CHOICES.to_h{|name|[name,nil]}.merge(LibraryAdapter.texture_choices(target:'wall.internal.lining'))
      external=type=='Internal Only' ? lining : LibraryAdapter.texture_choices([type=='Cladding' ? 'Cladding' : 'Masonry'])
      framing=LibraryAdapter.texture_choices(target:'wall.framing')
      frame=LibraryAdapter.framing_record(parameters)
      frame_name=framing.find{|_,record|frame && record['id']==frame['id']}&.first || framing.keys.first
      SolidBuildingGroupBuild.show_wall_editor_dialog(nil,parameters,type,external,lining,framing,external.keys.first,lining.keys.first,frame_name,
        defaults_editor:true,initial_preset:spec) { |_configured| }
      dialog=SolidBuildingGroupBuild.instance_variable_get(:@wall_dialog)
      dialog.add_action_callback('saveConstructionDefaultWall') do |_,payload|
        begin
          value=JSON.parse(payload)
          raise 'Choose the matching wall type.' unless wall_slot(value.dig('fields','wall_type'))==slot
          %w[wall_height_mm stud_spacing_mm nog_spacing_mm].each do |key|
            number=Float(value.fetch('fields').fetch(key))
            raise 'Wall dimensions must be positive.' unless number.finite? && number>0
          end
          update(slot,(spec || {}).merge(value))
          dialog.close;saved.call
        rescue StandardError=>error
          dialog.execute_script("window.constructionDefaultError(#{ProjectLibrary.javascript(error.message)})")
        end
      end
    end

    def attach(dialog,model)
      draft_us=nil
      region=-> { draft_us.nil? ? LibraryAdapter.us_residential?(model) : draft_us }
      send_data=proc do
        records=preset_records(us:region.call)
        options=SLOTS.to_h{|slot,label|[slot,{'label'=>label,'presets'=>records.select{|record|eligible?(slot,record)}.map{|record|record.slice('id','name')}}]}
        dialog.execute_script("receiveConstructionDefaults(#{ProjectLibrary.javascript({'slots'=>options,'company'=>company(us:region.call),'project'=>project(model)})})")
      end
      dialog.add_action_callback('loadConstructionDefaults') do |_,system|
        draft_us=(system=='imperial') if new_project?(model) && %w[metric imperial].include?(system)
        draft_us=nil unless new_project?(model)
        send_data.call
      end
      dialog.add_action_callback('editConstructionDefault') do |_,slot|
        begin
          raise 'Save Project Setup to open the editor with the selected regional library.' if region.call!=LibraryAdapter.us_residential?(model)
          edit(slot){send_data.call;dialog.execute_script("constructionDefaultsStatus('Construction default updated. Existing projects and assemblies are unchanged.')") if dialog.visible?}
        rescue StandardError=>error
          dialog.execute_script("constructionDefaultsStatus(#{ProjectLibrary.javascript(error.message)},true)")
        end
      end
      %w[saveConstructionDefaults useConstructionDefaults].each do |action|
        dialog.add_action_callback(action) do |_,payload|
          begin
            choices=build(JSON.parse(payload),preset_records(us:region.call))
            if action=='saveConstructionDefaults'
              save_company(choices,us:region.call)
            else
              raise 'Save Project Setup before applying defaults from the selected regional library.' if region.call!=LibraryAdapter.us_residential?(model)
              save_project(model,choices)
            end
            send_data.call
            message=action=='saveConstructionDefaults' ? 'Construction defaults saved for new projects.' : 'Project defaults saved. Existing assemblies are unchanged.'
            dialog.execute_script("constructionDefaultsStatus(#{ProjectLibrary.javascript(message)})")
          rescue StandardError=>error
            dialog.execute_script("constructionDefaultsStatus(#{ProjectLibrary.javascript(error.message)},true)")
          end
        end
      end
    end
  end
end
