# frozen_string_literal: true
require 'json'
require 'digest'
require 'fileutils'

module SolidBuildingGroupBuild
  module ComponentSettings
    extend self
    D = 'solid_building_group_build'
    DEFAULT_STORE = File.join(__dir__, 'component_defaults.json')
    LEGACY_STORE = File.join(__dir__, 'component_settings.json')
    STORE = File.join(ENV.fetch('LOCALAPPDATA'), 'SBG SketchUp', 'component_settings.json')
    SCENES = {'presentation_both'=>'Presentation — Both', 'presentation_ground'=>'Presentation — Ground',
      'presentation_level_1'=>'Presentation — Level One', 'plan'=>'Floor plans (assigned level)',
      'landscape_plan'=>'Landscaping', 'site_plan'=>'Site Plan', 'site_analysis'=>'Site Analysis',
      'site_management'=>'Site Management', 'elevation'=>'Elevations', 'section'=>'Sections',
      'structure'=>'Structure', 'roof_plan'=>'Roof Plan', 'shadow'=>'Shadows', 'trace'=>'Trace'}.freeze

    def load_settings(path)
      return {'categories'=>{},'items'=>{}} unless File.file?(path)
      data=JSON.parse(File.read(path))
      raise ArgumentError,'Invalid component settings file: '+path unless data['categories'].is_a?(Hash) && data['items'].is_a?(Hash)
      data
    end

    def read
      defaults=load_settings(DEFAULT_STORE)
      # One-time migration preserves personal choices from the prototype.
      write(load_settings(LEGACY_STORE)) if !File.file?(STORE) && File.file?(LEGACY_STORE)
      personal=load_settings(STORE)
      {'categories'=>defaults['categories'].merge(personal['categories']),
       'items'=>defaults['items'].merge(personal['items']), 'removed'=>Array(personal['removed'])}
    end

    def write(data)
      defaults=load_settings(DEFAULT_STORE)
      personal={'removed'=>Array(data['removed'])}
      %w[categories items].each do |kind|
        personal[kind]=data.fetch(kind).reject { |key,value| defaults[kind][key]==value }
      end
      FileUtils.mkdir_p(File.dirname(STORE))
      temp=STORE+'.tmp'
      File.write(temp,JSON.pretty_generate(personal))
      File.rename(temp,STORE)
    end

    def item_key(entry)
      entry[:generator] || entry[:path].to_s.tr('\\','/').delete_prefix(ComponentBrowser::ROOT+'/')
    end

    def rule(entry)
      data = read
      data['items'][item_key(entry)] || data['categories'][entry[:category]]
    end

    def removed?(entry)
      Array(read['removed']).include?(item_key(entry))
    end

    def remove_item(entry)
      return unless UI.messagebox('Remove '+entry[:name]+' from the collection? Source files and placed items are retained.',MB_YESNO)==IDYES
      data=read
      data['removed']=(Array(data['removed'])+[item_key(entry)]).uniq
      write(data)
    end

    def restore_item
      data=read
      removed=Array(data['removed'])
      return UI.messagebox('No removed collection items.') if removed.empty?
      result=UI.inputbox(['Item'],[removed.first],[removed.join('|')],'Restore collection item')
      return unless result
      data['removed']=removed.reject { |key| key==result.first }
      write(data)
    end

    def defaults(category)
      outdoor = %w[Landscaping Clotheslines Fencing Water\ Tanks].include?(category)
      scenes = outdoor ? %w[presentation_both landscape_plan site_plan] : %w[presentation_both presentation_ground presentation_level_1 plan elevation section]
      scenes = %w[presentation_both landscape_plan] if category=='Landscaping'
      {'placement'=>outdoor ? 'Terrain' : 'Selected level', 'scenes'=>scenes}
    end

    def form(current,title)
      fields = ['Placement', 'Visibility rule'] + SCENES.values
      initial = [current['placement'], current['profile'] || 'Scene choices'] + SCENES.keys.map { |key| Array(current['scenes']).include?(key) ? 'Yes' : 'No' }
      values = UI.inputbox(fields,initial,['Selected level|Terrain|Free','Scene choices|Roof covering']+Array.new(SCENES.length,'Yes|No'),title)
      return unless values
      {'placement'=>values.first,'profile'=>values[1],'scenes'=>SCENES.keys.each_with_index.filter_map { |key,i| key if values[i+2]=='Yes' }}
    end

    def edit_category(category)
      categories = (ComponentBrowser::CATEGORIES+ComponentBrowser.entries.map { |e|e[:category] }).uniq
      if category.to_s.empty?
        selected = UI.inputbox(['Category'],[categories.first],[categories.join('|')],'Component category settings')
        return unless selected
        category = selected.first
      end
      data = read
      revised = form(data['categories'][category] || defaults(category),'Category settings — '+category)
      return unless revised
      data['categories'][category] = revised
      write(data)
    end

    def edit_item(entry)
      choice = UI.inputbox(['Settings'],['Custom settings'],['Custom settings|Use category defaults'],'Component settings — '+entry[:name])
      return unless choice
      data = read
      key = item_key(entry)
      if choice.first=='Use category defaults'
        data['items'].delete(key)
      else
        revised = form(rule(entry) || defaults(entry[:category]),'Component settings — '+entry[:name])
        return unless revised
        data['items'][key] = revised
      end
      write(data)
    end

    def visible?(rule,mode,index=nil,level_index=nil,presentation='both')
      if rule['profile']=='Roof covering'
        return presentation=='both' if mode.to_sym==:presentation
        return TraceViewModes.mode(Sketchup.active_model).to_s=='roofs' if mode.to_sym==:trace
        return TagStandard.scene_visible?('SB_ROOF_COVERING',mode.to_sym,index)
      end
      scene = case mode.to_sym
      when :presentation then {'both'=>'presentation_both','ground'=>'presentation_ground','level_1'=>'presentation_level_1'}[presentation]
      when :floor_structure,:structure_no_roof,:roof_structure,:bearers_joists then 'structure'
      else mode.to_s
      end
      scenes = Array(rule['scenes'])
      matching_plan_trace = scene=='trace' && rule['placement']=='Selected level' && scenes.include?('plan')
      return false unless scenes.include?(scene) || matching_plan_trace
      if rule['placement']=='Selected level' && !level_index.nil?
        return false if scene=='presentation_ground' && level_index.to_i!=0
        return false if scene=='presentation_level_1' && level_index.to_i!=1
      end
      return false if %w[plan trace].include?(scene) && !level_index.nil? && index.to_i != level_index.to_i
      true
    end

    def saved_rule(entity)
      JSON.parse(entity.get_attribute(D,'component_display_rule_json','null'))
    end

    def storey_index(model,level_id)
      levels=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))['levels'] || []
      levels.sort_by { |level| level['rl_mm'].to_f }.index { |level| level['id'].to_s==level_id.to_s }
    end

    def display_level_index(entity,model=Sketchup.active_model)
      level_id=entity.get_attribute(D,'level_id').to_s
      return storey_index(model,level_id) || entity.get_attribute(D,'component_rule_level_index') unless level_id.empty?
      entity.get_attribute(D,'component_rule_level_index')
    end

    def page_mode(page)
      key = page.get_attribute(D,'scene_key').to_s
      return [:presentation,nil] if page.get_attribute(D,'project_model_view')==true
      trace = page.get_attribute(D,'trace_level_id').to_s
      unless trace.empty?
        return [:trace,storey_index(Sketchup.active_model,trace)]
      end
      return [:plan,key.split('_').last.to_i] if key.match?(/\Aplan_\d+\z/)
      return [:elevation,nil] if key.start_with?('elevation_')
      return [:section,nil] if key.start_with?('section_')
      return [:shadow,nil] if key.start_with?('shadow_')
      return [:floor_structure,key.split('_').last.to_i] if key.match?(/\Astructure_\d+\z/)
      return [key.to_sym,nil] if %w[structure structure_no_roof roof_structure bearers_joists].include?(key)
      [key.to_sym,nil]
    end

    def apply(model,instance,rule,level=nil,index=nil)
      instance.set_attribute(D,'kind','library_component') unless instance.get_attribute(D,'kind')=='garden_bed'
      instance.set_attribute(D,'component_display_rule_json',rule.to_json)
      instance.set_attribute(D,'component_rule_level_index',index) unless index.nil?
      if level
        offset=instance.get_attribute(D,'placement_offset_mm',0).to_f
        delta=(level['rl_mm'].to_f+offset).mm-ComponentBrowser.anchor_z(instance,instance.get_attribute(D,'placement_anchor','base'))
        instance.transform!(Geom::Transformation.translation([0,0,delta]))
        instance.set_attribute(D,'level_id',level['id'])
        instance.set_attribute(D,'placement_source','sbg_component_browser')
      end
      tag_name='SB_COMPONENT_RULE_'+Digest::SHA256.hexdigest([rule,index].to_json)[0,12].upcase
      instance.layer=model.layers[tag_name] || model.layers.add(tag_name)
      isolate_representation_tags(model,instance,tag_name)
      display_index=display_level_index(instance,model)
      model.pages.each do |page|
        mode,page_index=page_mode(page)
        visible=visible?(rule,mode,page_index,display_index,TraceViewModes.presentation_mode(model))
        page.set_visibility(instance.layer,visible)
        drawing=%i[plan landscape_plan site_plan site_analysis site_management roof_plan].include?(mode)
        JSON.parse(instance.get_attribute(D,'component_representation_tags_json','[]')).each do |record|
          tag=model.layers[record['name']]
          page.set_visibility(tag,visible && representation_visible?(instance,record,mode,drawing)) if tag
        end
      end
      mode,page_index=page_mode(model.pages.selected_page)
      instance.hidden=false
      instance.layer.visible=visible?(rule,mode,page_index,display_index,TraceViewModes.presentation_mode(model))
      apply_representation_visibility(model,mode,page_index,TraceViewModes.presentation_mode(model))
    end

    def isolate_representation_tags(model,instance,prefix)
      return unless instance.is_a?(Sketchup::ComponentInstance)
      instance.make_unique
      tags=[]
      walk=lambda do |entities|
        entities.each do |child|
          name=child.layer.name.upcase
          role = name.include?('PLAN') ? 'plan' : (name.include?('3D') ? '3d' : nil)
          if role && name.start_with?('SB_')
            tag_name=prefix+'_'+role.upcase
            child.layer=model.layers[tag_name] || model.layers.add(tag_name)
            tags << {'name'=>tag_name,'role'=>role}
          end
          if child.is_a?(Sketchup::Group) || child.is_a?(Sketchup::ComponentInstance)
            child.make_unique
            walk.call(child.is_a?(Sketchup::Group) ? child.entities : child.definition.entities)
          end
        end
      end
      walk.call(instance.definition.entities)
      instance.set_attribute(D,'component_representation_tags_json',tags.uniq.to_json)
    end

    def representation_visible?(entity,record,mode,drawing)
      if mode.to_sym == :landscape_plan && entity.is_a?(Sketchup::ComponentInstance) &&
          entity.definition.get_attribute(D,'kind') == 'landscape_plant'
        return record['role'] == '3d'
      end
      (record['role']=='plan') == drawing
    end

    def apply_representation_visibility(model,mode,index=nil,presentation='both')
      drawing=%i[plan landscape_plan site_plan site_analysis site_management roof_plan].include?(mode.to_sym)
      model.entities.each do |entity|
        next unless (rule=saved_rule(entity))
        visible=visible?(rule,mode,index,display_level_index(entity,model),presentation)
        entity.layer.visible=visible unless entity.layer.visible? == visible
        tags=JSON.parse(entity.get_attribute(D,'component_representation_tags_json','[]'))
        tags.each do |record|
          tag=model.layers[record['name']]
          if tag
            target=visible && representation_visible?(entity,record,mode,drawing)
            tag.visible=target unless tag.visible? == target
          end
        end
      end
    end

    class PlacementObserver < ComponentBrowser::TracePlacementObserver
      def initialize(model,definition,rule,level,index,placement_rule)
        super(model,definition,level || {},index || 0,placement_rule)
        @building_context=BuildingContext.current(model) if defined?(BuildingContext)
        @display_rule=rule; @target_level=level; @target_index=index
      end
      def stamp(model,placed)
        model.start_operation('Apply component category settings',true,false,true)
        placed.each do |instance|
          instance.set_attribute(D,'placement_anchor',@placement_rule['anchor'])
          instance.set_attribute(D,'placement_offset_mm',@placement_rule['offset_mm'])
          ComponentSettings.apply(model,instance,@display_rule,@target_level,@target_index)
          BuildingContext.stamp(instance,@building_context) if defined?(BuildingContext)
        end
        model.commit_operation
        ComponentBrowser.ensure_floor_lock(model) if @target_level
      rescue StandardError => e
        model.abort_operation
        UI.messagebox('Component settings: '+e.message)
      end
    end
  end
end
