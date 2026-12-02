# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  # Blank drafting views are real project levels, never invented drawing evidence.
  module FreeDrawSetup
    extend self
    D='solid_building_group_build'

    def selected?(data)
      data.dig('project','drawing_method')=='free_draw'
    end

    def status(data)
      missing=[];warnings=[];levels=Array(data['levels'])
      missing << 'Single or Multiple dwellings selected' unless %w[single multi].include?(data.dig('project','dwelling_mode'))
      missing << 'at least one confirmed level' if levels.empty?
      heights=[]
      levels.each do |level|
        begin
          height=Float(level['rl_mm']);wall=Float(level['floor_to_floor_mm'])
          raise ArgumentError unless height.finite? && wall.finite? && wall.positive?
          heights << height
        rescue ArgumentError,TypeError
          missing << 'finite level heights and positive wall heights'
        end
        missing << 'all levels reviewed' unless level['confirmed']==true
      end
      missing << 'a different height for each level' unless heights.uniq.length==heights.length
      %w[id name].each do |key|
        values=levels.map{|level|level[key].to_s.strip.downcase}
        missing << "unique, named level #{key}s" if values.any?(&:empty?) || values.uniq.length!=values.length
      end
      if data.dig('project','dwelling_mode')=='multi'
        units=Array(data['free_draw_units'])
        missing << 'at least two named dwellings' if units.length<2
        %w[id name].each do |key|
          values=units.map{|unit|unit[key].to_s.strip.downcase}
          missing << "unique dwelling #{key}s" if values.any?(&:empty?) || values.uniq.length!=values.length
        end
      end
      survey=data.dig('drawing_packets','survey')
      if survey && survey.dig('terrain_evidence','status')!='packet_locked'
        missing << 'imported survey reviewed before creating its terrain'
      elsif !survey
        warnings << 'No survey: draw a concept at the chosen model levels; no terrain or surveyed site is created.'
      end
      {'ready'=>missing.empty?,'missing'=>missing.uniq,'warnings'=>warnings,'mode'=>'free_draw'}
    end

    def levels(data)
      data.fetch('levels').map do |level|
        level.merge('origin_x_mm'=>0.0,'origin_y_mm'=>0.0,'rotation_degrees'=>0.0,
                    'underlay_path'=>'','model_width_mm'=>0.0)
      end
    end

    def trace_style(model)
      style=model.styles.find{|candidate|candidate.get_attribute(D,'free_draw_trace_style')==true}
      return style if style
      folder=File.join(ENV.fetch('PROGRAMDATA','C:/ProgramData'),'SketchUp',"SketchUp #{Sketchup.version.to_i+2000}",'SketchUp','Styles','Default Styles')
      # A distinct style must be assigned before selecting any blank Trace page.
      style=model.styles.add_style(File.join(folder,'04Shaded with textures.style'),false)
      raise 'Could not create the independent Free Draw Trace style.' unless style.is_a?(Sketchup::Style)
      name='SBG Free Draw Trace';number=1
      while model.styles.any?{|candidate|candidate!=style && candidate.name==name}
        number+=1;name="SBG Free Draw Trace #{number}"
      end
      style.name=name
      style.set_attribute(D,'free_draw_trace_style',true)
      style
    end

    def lower_facade_segments(model)
      page=model.pages.selected_page
      return [] unless page&.get_attribute(D,'free_draw')==true
      setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))
      return [] unless setup['mode']=='free_draw'
      context=BuildingContext.current(model,require_unit:false)
      return [] unless context
      return [] if !TraceViewModes.unit_choices(model).empty? && !context['unit_id']
      ordered=Array(setup['levels']).map{|level|BuildingContext.level(model,level,context['unit_id'] || 'all')}.sort_by{|level|Float(level['rl_mm'])}
      active=ordered.find{|level|level['id']==context['level_id']}
      return [] unless active
      lower=ordered.select{|level|Float(level['rl_mm'])<Float(active['rl_mm'])}.last
      return [] unless lower
      height=Float(active['rl_mm']).mm
      model.entities.grep(Sketchup::Group).flat_map do |wall|
        next [] unless wall.get_attribute(D,'kind')=='wall'
        owner=BuildingContext.inherited(model,wall)
        next [] unless owner['level_id']==lower['id']
        next [] if context['unit_id'] && owner['unit_id']!=context['unit_id']
        SegmentWalls.path(wall,:outer).each_cons(2).with_index.filter_map do |(a,b),segment|
          next unless SegmentWalls.parameters(wall,segment)['classification']=='external'
          [a,b].map{|point|Geom::Point3d.new(point.x,point.y,height)}
        end
      end
    rescue JSON::ParserError,ArgumentError,KeyError
      []
    end

    def draw_lower_facade(view)
      segments=lower_facade_segments(view.model)
      return if segments.empty?
      begin
        view.drawing_color=Sketchup::Color.new(130,130,130)
        view.line_width=1;view.line_stipple='.'
        view.draw2d(GL_LINES,segments.flatten.map{|point|screen=view.screen_coords(point);Geom::Point3d.new(screen.x,screen.y,0)})
      ensure
        view.line_stipple=''
      end
    end

    def check_existing!(model,desired,data)
      setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))
      imported=model.entities.any?{|entity|entity.get_attribute(D,'managed_trace_underlay')}
      trace_pages=model.pages.any?{|page|!page.get_attribute(D,'trace_level_id').to_s.empty?}
      if imported || (trace_pages && setup['mode']!='free_draw')
        raise 'This project already has imported Trace views. Its drawings and views were preserved; start Free Draw in a new project.'
      end
      previous=Array(setup['levels'])
      changed=previous.select do |level|
        replacement=desired.find{|candidate|candidate['id']==level['id']}
        !replacement || replacement['rl_mm'].to_f!=level['rl_mm'].to_f
      end
      changed_ids=changed.map{|level|level['id']}
      occupied=model.entities.any? do |entity|
        context=BuildingContext.inherited(model,entity)
        changed_ids.include?(context['level_id'])
      end
      raise 'A changed or removed level already has model objects. Their heights were preserved; keep that level unchanged.' if occupied
      old_units=Array(setup['units']).map{|unit|unit['id']}
      new_units=data.dig('project','dwelling_mode')=='multi' ? Array(data['free_draw_units']).map{|unit|unit['id']} : []
      removed=old_units-new_units
      if model.entities.any?{|entity|removed.include?(BuildingContext.inherited(model,entity)['unit_id'])}
        raise 'A removed dwelling already has model objects. Its ownership was preserved; keep that dwelling.'
      end
    end

    def create(model,data)
      raise 'Choose Free Draw before creating blank views.' unless selected?(data)
      raise 'The active model changed. Reopen Project Setup.' unless model==Sketchup.active_model
      raise 'Save this new project before creating Free Draw views.' if model.path.to_s.empty?
      raise 'Exit group editing before creating Free Draw views.' if model.active_path
      result=status(data)
      raise "Finish Free Draw setup: #{result['missing'].join('; ')}." unless result['ready']
      desired=levels(data)
      check_existing!(model,desired,data)
      model.start_operation('SBG create Free Draw views',true)
      begin
        survey=data.dig('drawing_packets','survey')
        # Never regenerate an existing site as a side effect of updating views.
        has_site=model.entities.any?{|entity|%w[terrain proposed_terrain].include?(entity.get_attribute(D,'site_role'))}
        terrain=TerrainSetup.create(model,data) if survey && !has_site
        model_page=TraceSetup.find_page(model){|page|page.get_attribute(D,'project_model_view')==true || page.name=='Presentation'}
        fresh_presentation=!model_page
        model_page ||= model.pages.add('Presentation')
        model_page.name='Presentation'
        model_page.set_attribute(D,'project_model_view',true)
        model_page.set_attribute(D,'scene_key','complete')
        model.pages.selected_page=model_page
        TraceSetup.apply_presentation_scene(model,model_page,true) if fresh_presentation
        model.set_attribute(D,'trace_setup_json',JSON.generate({'schema'=>1,'levels'=>desired,'mode'=>'free_draw',
          'units'=>data.dig('project','dwelling_mode')=='multi' ? data['free_draw_units'] : []}))
        model.set_attribute(D,'job_info_json',JSON.generate(data))
        drawing_style=trace_style(model)
        desired.each do |level|
          name=TraceSetup.model_level_tag_name(level['id'])
          model.layers.add(name) unless model.layers[name]
          page=TraceSetup.find_page(model){|candidate|candidate.get_attribute(D,'trace_level_id')==level['id']}
          fresh=!page
          page ||= model.pages.add(TraceSetup::TRACE_PREFIX+level['name'])
          page.name=TraceSetup::TRACE_PREFIX+level['name']
          page.set_attribute(D,'trace_level_id',level['id'])
          page.set_attribute(D,'trace_level_name',level['name'])
          page.set_attribute(D,'trace_level_rl_mm',level['rl_mm'])
          page.set_attribute(D,'free_draw',true)
          page.transition_time=0
          model.styles.selected_style=drawing_style
          page.use_style=drawing_style
          page.set_attribute(D,TraceSetup::LOCKED_STYLE_KEY,drawing_style.name)
          TraceSetup.set_trace_rendering(model)
          page.update(PAGE_USE_RENDERING_OPTIONS)
          model.pages.selected_page=page
          if fresh
            TraceSetup.remember_locked_style(page)
            TraceSetup.set_top_camera(model,level)
            page.update(PAGE_USE_ALL)
          end
          TraceSetup.apply_trace_scene(model,page)
        end
        # Only remove this mode's unused empty level views, never user scenes.
        active_ids=desired.map{|level|level['id']}
        model.pages.to_a.each do |page|
          if page.get_attribute(D,'free_draw') && !active_ids.include?(page.get_attribute(D,'trace_level_id'))
            model.pages.erase(page)
          end
        end
        TraceSetup.install_scene_observer
        TraceSetup.install_model_observers(model)
        model.pages.selected_page=model_page
        SceneTool.camera(model,[terrain],[1,-1,0.55],true) if fresh_presentation && terrain
        TraceSetup.apply_presentation_scene(model,model_page,true)
        model.select_tool(nil)
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      desired.length
    end
  end
end
