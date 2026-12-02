# frozen_string_literal: true
require 'json'
require 'cgi'
require 'base64'
require 'digest'
require 'tmpdir'
require_relative 'trace_setup'
require_relative 'tag_standard'
require_relative 'garden_bed'
require_relative 'fence_run'
require_relative 'balustrade_run'
module SolidBuildingGroupBuild
  module ComponentBrowser
    extend self
    # Keep the production library root when another tool is live-tested from a
    # staging folder. Ruby treats the staged relative require as a different
    # feature, but it must not redirect an already initialized browser.
    ROOT=File.expand_path('../../SBG Components',__dir__).freeze unless const_defined?(:ROOT,false)
    EXCLUDED_COMPONENT_FILES=[
      'SBG Kitchen Island Bench.skp',
      'SBG Large Vanity Basin.skp',
      'SBG 1000 Double Bowl Vanity.skp'
    ].freeze
    CATEGORIES=['Boxed Patio Canopies','Building Assemblies','Vanities','Toilets','Showers','Water Tanks','Clotheslines','Landscaping','Other'].freeze
    DEFAULT_PLACEMENT_RULE={'anchor'=>'base','offset_mm'=>0.0}.freeze
    PLACEMENT_RULES={
      'SBG 45L Laundry Tub'=>{'anchor'=>'origin','offset_mm'=>900.0}.freeze,
      'SBG 900 Double Kitchen Sink'=>{'anchor'=>'top','offset_mm'=>900.0}.freeze,
      'SBG Vanity Basin'=>{'anchor'=>'top','offset_mm'=>900.0}.freeze,
      'SBG Small Vanity Basin'=>{'anchor'=>'top','offset_mm'=>900.0}.freeze,
      'SBG Gas Cooktop'=>{'anchor'=>'base','offset_mm'=>900.0}.freeze
    }.freeze

    class FloorLockObserver < Sketchup::ModelObserver
      def initialize
        @busy=false
      end
      def onTransactionCommit(model)
        return if @busy
        adjustments=ComponentBrowser.floor_adjustments(model)
        return if adjustments.empty?
        @busy=true
        model.start_operation('Keep SBG components on Trace floor',true,false,true)
        adjustments.each do |instance,delta|
          instance.transform!(Geom::Transformation.translation([0,0,delta]))
        end
        model.commit_operation
      rescue StandardError=>error
        model.abort_operation rescue nil
        UI.messagebox("SBG component floor lock: #{error.message}")
      ensure
        @busy=false
      end
    end

    class TracePlacementObserver < Sketchup::ModelObserver
      def initialize(model,definition,level,index,placement_rule=DEFAULT_PLACEMENT_RULE)
        @model=model;@definition=definition;@level=level;@index=index;@placement_rule=placement_rule
        @before=model.entities.grep(Sketchup::ComponentInstance).map(&:persistent_id)
        @placed=[];@timer=nil
      end
      def onTransactionCommit(model)
        placed=model.entities.grep(Sketchup::ComponentInstance).select do |instance|
          instance.definition==@definition && !@before.include?(instance.persistent_id)
        end
        return if placed.empty?
        @placed=(Array(@placed)+placed).uniq
        schedule_stamp
      end
      def onTransactionAbort(model)
        cleanup
      end
      def schedule_stamp
        return if @timer
        @timer=UI.start_timer(0.1,true) do
          # A component instance exists before SketchUp finishes its native
          # placement tool. Stamping at that first transaction is overwritten
          # by the user's final click, so wait until placement has exited.
          next if @model.tools.active_tool_name.to_s.match?(/place.*component/i)
          timer=@timer;@timer=nil;UI.stop_timer(timer) if timer
          placed=Array(@placed).select{|instance|instance.valid?}
          cleanup
          stamp(@model,placed) unless placed.empty?
        end
      end
      def cleanup
        if @timer
          UI.stop_timer(@timer)
          @timer=nil
        end
        @model.remove_observer(self)
      end
      def stamp(model,placed)
        model.start_operation('Stamp SBG component to Trace level',true,false,true)
        level_id=@level.fetch('id').to_s
        tag_name=ComponentBrowser.component_level_tag_name(@index)
        tag=model.layers[tag_name]||model.layers.add(tag_name)
        anchor=@placement_rule.fetch('anchor','base').to_s
        offset_mm=@placement_rule.fetch('offset_mm',0.0).to_f
        target_z=(@level.fetch('rl_mm').to_f+offset_mm).mm
        placed.each do |instance|
          delta=target_z-ComponentBrowser.anchor_z(instance,anchor)
          instance.transform!(Geom::Transformation.translation([0,0,delta])) if delta.abs>0.001.mm
          instance.layer=tag
          instance.set_attribute(TraceSetup::D,'kind','library_component')
          instance.set_attribute(TraceSetup::D,'level_id',level_id)
          instance.set_attribute(TraceSetup::D,'trace_level_id',level_id)
          instance.set_attribute(TraceSetup::D,'unit_id',@level['unit_id']) if @level['unit_id']
          instance.set_attribute(TraceSetup::D,'placement_source','sbg_component_browser')
          instance.set_attribute(TraceSetup::D,'placement_anchor',anchor)
          instance.set_attribute(TraceSetup::D,'placement_offset_mm',offset_mm)
          TagStandard.stamp_level(instance,@index) if defined?(TagStandard)
          TagStandard.mark_tag_controlled(instance) if defined?(TagStandard)
          ComponentBrowser.apply_component_tag_scene_visibility(model,tag,level_id,@index)
        end
        model.commit_operation
        ComponentBrowser.ensure_floor_lock(model)
      rescue StandardError=>error
        model.abort_operation
        UI.messagebox("SBG component level placement: #{error.message}")
      end
    end

    class LandscapePlacementObserver < TracePlacementObserver
      def initialize(model,definition)
        super(model,definition,{},0)
      end
      def stamp(model,placed)
        model.start_operation('Register SBG landscaping',true,false,true)
        placed.each do |instance|
          instance.set_attribute(TraceSetup::D,'kind','library_component')
          instance.set_attribute(TraceSetup::D,'placement_source','sbg_landscape_browser')
          GardenBed.register(model,instance)
        end
        model.commit_operation
      rescue StandardError => error
        model.abort_operation
        UI.messagebox("SBG landscaping placement: #{error.message}")
      end
    end

    def configured_level(model)
      current=active_trace_level(model)
      return current if current
      levels=JSON.parse(model.get_attribute(TraceSetup::D,'trace_setup_json','{}'))['levels'] || []
      raise 'Project levels are not set up.' if levels.empty?
      answer=UI.inputbox(['Placement level'],[levels.first['name']],[levels.map{|l|l['name']}.join('|')],'Component placement level')
      return unless answer
      index=levels.index{|l|l['name']==answer.first}
      [levels.fetch(index),index]
    end

    def active_trace_level(model)
      page=model.pages.selected_page
      level_id=page&.get_attribute(TraceSetup::D,'trace_level_id').to_s
      return nil if level_id.empty?
      setup=JSON.parse(model.get_attribute(TraceSetup::D,'trace_setup_json','{}')) rescue {}
      levels=Array(setup['levels'])
      index=levels.index{|level|level['id'].to_s==level_id}
      level=index && levels[index]
      level=BuildingContext.level(model,level) if level && defined?(BuildingContext)
      level ? [level,index] : nil
    end

    def component_level_tag_name(level_index)
      level_index.to_i.zero? ? 'SB_GF_FITOUT_COMPONENTS' : "SB_L#{level_index}_FITOUT_COMPONENTS"
    end

    def level_heights(model)
      setup=JSON.parse(model.get_attribute(TraceSetup::D,'trace_setup_json','{}')) rescue {}
      Array(setup['levels']).to_h{|level|[level['id'].to_s,level['rl_mm'].to_f.mm]}
    end

    def placement_rule(name)
      PLACEMENT_RULES.fetch(name.to_s,DEFAULT_PLACEMENT_RULE)
    end

    def anchor_z(instance,anchor)
      case anchor.to_s
      when 'top' then instance.bounds.max.z
      when 'origin' then instance.transformation.origin.z
      else instance.bounds.min.z
      end
    end

    def floor_adjustments(model)
      heights=level_heights(model)
      model.entities.grep(Sketchup::ComponentInstance).filter_map do |instance|
        next unless instance.get_attribute(TraceSetup::D,'placement_source')=='sbg_component_browser'
        level_id=instance.get_attribute(TraceSetup::D,'level_id').to_s
        target=heights[level_id]
        if defined?(BuildingContext)
          setup=JSON.parse(model.get_attribute(TraceSetup::D,'trace_setup_json','{}'))
          level=Array(setup['levels']).find{|row|row['id'].to_s==level_id}
          unit=instance.get_attribute(TraceSetup::D,'unit_id')
          target=BuildingContext.level(model,level,unit)['rl_mm'].to_f.mm if level && unit
        end
        next unless target
        anchor=instance.get_attribute(TraceSetup::D,'placement_anchor','base').to_s
        offset_mm=instance.get_attribute(TraceSetup::D,'placement_offset_mm',0.0).to_f
        delta=(target+offset_mm.mm)-anchor_z(instance,anchor)
        delta.abs>0.001.mm ? [instance,delta] : nil
      end
    end

    def ensure_floor_lock(model=Sketchup.active_model)
      @floor_lock_observers||={}
      observer=@floor_lock_observers[model.object_id] || FloorLockObserver.new
      model.remove_observer(observer)
      raise 'Could not attach the SBG component floor lock.' unless model.add_observer(observer)
      @floor_lock_observers[model.object_id]=observer
    end

    def apply_component_tag_scene_visibility(model,tag,level_id,level_index)
      model.pages.each do |page|
        key=page.get_attribute(TraceSetup::D,'scene_key').to_s
        trace_level=page.get_attribute(TraceSetup::D,'trace_level_id').to_s
        visible=if !trace_level.empty?
                  trace_level==level_id.to_s
                elsif key.match?(/\A(?:structure|structure_no_roof|structure_\d+|roof_structure|bearers_joists|roof_plan)\z/)
                  false
                elsif (match=key.match(/\Aplan_(\d+)\z/))
                  match[1].to_i==level_index.to_i
                elsif page.get_attribute(TraceSetup::D,'project_model_view') == true ||
                    key.start_with?('presentation_', 'elevation_', 'section_')
                  true
                else
                  false
                end
        page.set_visibility(tag,visible)
      end
    end
    def entries
      all = [{name:'Garden Bed — metal edging',category:'Landscaping',generator:'garden_bed'},
        {name:'Balustrade — aluminium pickets',category:'Balustrades',generator:'balustrade_aluminium',style:'Aluminium pickets'},
        {name:'Balustrade — glass panels',category:'Balustrades',generator:'balustrade_glass',style:'Glass panels'}] + Dir.glob(File.join(ROOT,'**','*.skp')).sort.filter_map do |path|
        next if EXCLUDED_COMPONENT_FILES.include?(File.basename(path))
        real=File.realpath(path)
        next unless real.downcase.start_with?(File.realpath(ROOT).downcase+File::SEPARATOR)
        relative=path.delete_prefix(ROOT+'/');category=relative.include?('/') ? relative.split('/').first : 'Other'
        name=File.basename(path,'.skp')
        {path:real,name:name,category:category,placement_rule:placement_rule(name)}
      end
        all.reject { |entry| ComponentSettings.removed?(entry) }
      end
      def thumbnail(path)
      return '' unless path
      key=Digest::SHA256.hexdigest(path+File.mtime(path).to_f.to_s)
      file=File.join(Dir.tmpdir,"sbg-component-#{key}.png")
      return '' unless File.exist?(file) || Sketchup.save_thumbnail(path,file)
      'data:image/png;base64,'+Base64.strict_encode64(File.binread(file))
    rescue StandardError
      ''
    end
    def page
      @entries=entries
      categories=(CATEGORIES+@entries.map{|e|e[:category]}).uniq
      cards=@entries.each_with_index.map do |e,i|
        thumb=e[:generator]=='garden_bed' ? 'data:image/svg+xml;base64,'+Base64.strict_encode64(File.binread(File.join(__dir__,'assets','garden-bed-preview.svg'))) : thumbnail(e[:path]);img=thumb.empty? ? '<div class="placeholder">SBG</div>' : "<img alt=\"Component preview\" src=\"#{thumb}\">"
        "<div class=\"card\" data-name=\"#{CGI.escapeHTML(e[:name].downcase)}\" data-category=\"#{CGI.escapeHTML(e[:category])}\"><button style=\"width:100%;padding:0;border:0;background:transparent\" aria-label=\"#{CGI.escapeHTML(e[:name])}\" onclick=\"sketchup.place(#{i})\">#{img}</button><strong>#{CGI.escapeHTML(e[:name])}</strong><small>#{CGI.escapeHTML(e[:category])}</small><button onclick=\"sketchup.itemSettings(#{i})\">Settings</button> #{e[:category]=='Fencing' ? "<button onclick=\"sketchup.fenceRun(#{i})\">Draw fence run</button>" : ''} <button onclick=\"sketchup.removeItem(#{i})\">Remove</button></div>"
      end.join
      <<~HTML
      <!doctype html><html><head><meta charset="utf-8"><style>
      *{box-sizing:border-box}body{font:14px Arial,sans-serif;margin:0;background:#f3f5f6;color:#23303a}header{padding:20px;background:#233b48;color:white}h1{font-size:22px;margin:0 0 8px}p{margin:6px 0;line-height:1.5}.controls{display:flex;gap:8px;padding:16px}input,select,button{font:inherit}input,select{padding:10px;border:1px solid #bac6cc;border-radius:6px}input{flex:1;min-width:80px}button{cursor:pointer}.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(190px,1fr));gap:14px;padding:0 16px 16px}.card{background:white;border:1px solid #d4dce0;border-radius:9px;text-align:left;padding:12px}.card:hover{border-color:#167e88;box-shadow:0 2px 7px #0002}.card img,.placeholder{width:100%;height:145px;object-fit:contain;background:#e8edef}.placeholder{display:grid;place-items:center;font-size:35px}.card strong,.card small,.card span{display:block;margin-top:10px}.card span{color:#147482}.card small{color:#596b74}footer,#empty{padding:16px;color:#53636c}footer button{padding:8px 12px;margin-right:8px}#empty{display:none}
      </style></head><body><header><h1>SBG Components</h1><p>Your standard fixtures and assemblies.</p><p>Choose a component, then click in SketchUp to place it. Escape cancels.</p></header>
      <div class="controls"><input id="search" placeholder="Search components" oninput="filter()"><select id="category" onchange="filter()"><option value="">All categories</option>#{categories.map{|x|"<option>#{CGI.escapeHTML(x)}</option>"}.join}</select></div>
      <div class="grid">#{cards}</div><p id="empty">No components saved in this category yet.</p>
      <footer><button onclick="sketchup.categorySettings(document.getElementById('category').value)">Category settings</button><button onclick="sketchup.restoreItem()">Restore removed item</button><button onclick="sketchup.refresh()">Refresh</button><button onclick="sketchup.folder()">Open collection folder</button><p>Category defaults apply to future placements. Item Settings can override them. Existing placements retain their saved rules.</p></footer>
      <script>function filter(){const q=document.getElementById('search').value.toLowerCase(),cat=document.getElementById('category').value;let n=0;document.querySelectorAll('.card').forEach(el=>{const yes=el.dataset.name.includes(q)&&(!cat||el.dataset.category===cat);el.style.display=yes?'':'none';if(yes)n++});document.getElementById('empty').style.display=n?'none':'block'}filter();</script></body></html>
      HTML
    end
    def show
      ensure_floor_lock
      @dialog ||= begin
        dialog=UI::HtmlDialog.new(dialog_title:'SBG Components',preferences_key:'sbg_component_browser',scrollable:true,resizable:true,width:680,height:640,style:UI::HtmlDialog::STYLE_DIALOG)
        dialog.add_action_callback('place') do |_ctx,index|
          begin
            entry=@entries.fetch(Integer(index))
            display_rule=ComponentSettings.rule(entry)
            if entry[:generator].to_s.start_with?('balustrade_')
              @dialog.close
              BalustradeRun.start(entry[:style],display_rule)
              next
            end
            if entry[:generator]=='garden_bed'
              @dialog.close
              GardenBed.start(display_rule)
              next
            end
            raise 'Component missing' unless File.file?(entry[:path])
            raise 'Leave component editing before placing a library item.' if Sketchup.active_model.active_path
            definition=Sketchup.active_model.definitions.load(entry[:path])
            raise 'Component has no geometry' if definition.entities.length==0
            model=Sketchup.active_model
            if display_rule
              level_data=display_rule['placement']=='Selected level' ? configured_level(model) : nil
              next if display_rule['placement']=='Selected level' && !level_data
              level,index=level_data if level_data
              @placement_observer=ComponentSettings::PlacementObserver.new(model,definition,display_rule,level,index,entry[:placement_rule])
              model.add_observer(@placement_observer)
            elsif entry[:category]=='Landscaping'
              @placement_observer=LandscapePlacementObserver.new(model,definition)
              model.add_observer(@placement_observer)
            elsif (level_data=active_trace_level(model))
              level,index=level_data
              @placement_observer=TracePlacementObserver.new(model,definition,level,index,entry[:placement_rule])
              model.add_observer(@placement_observer)
            end
            model.place_component(definition,false)
          rescue StandardError=>e
            UI.messagebox("Cannot place component: #{e.message}")
          end
        end
        dialog.add_action_callback('fenceRun') do |_ctx,index|
          entry=@entries.fetch(Integer(index))
          @dialog.close
          FenceRun.start(entry,ComponentSettings.rule(entry))
        end
        dialog.add_action_callback('categorySettings') do |_ctx,category|
          begin
            ComponentSettings.edit_category(category)
            @dialog.set_html(page) if @dialog
          rescue StandardError=>e
            UI.messagebox('Component settings: '+e.message)
          end
        end
        dialog.add_action_callback('itemSettings') do |_ctx,index|
          begin
            ComponentSettings.edit_item(@entries.fetch(Integer(index)))
            @dialog.set_html(page) if @dialog
          rescue StandardError=>e
            UI.messagebox('Component settings: '+e.message)
          end
        end
        dialog.add_action_callback('removeItem') do |_ctx,index|
          ComponentSettings.remove_item(@entries.fetch(Integer(index)))
          @dialog.set_html(page)
        end
        dialog.add_action_callback('restoreItem') do |_ctx|
          ComponentSettings.restore_item
          @dialog.set_html(page)
        end
        dialog.add_action_callback('refresh'){|_|@dialog.set_html(page)}
        dialog.add_action_callback('folder'){|_|UI.openURL('file:///'+ROOT.tr('\\','/').gsub(' ','%20'))}
        dialog.set_on_closed{@dialog=nil}
        dialog
      end
      @dialog.set_html(page);@dialog.show
    end
    def install(toolbar)
      ensure_floor_lock
      @command ||= UI::Command.new('SBG Components'){show}.tap do |command|
        command.tooltip='SBG Components';command.status_bar_text='Browse and place standard SBG fixtures and assemblies'
        command.small_icon=command.large_icon=File.join(__dir__,'icons','components.svg')
      end
      @installed_toolbar_ids ||= {}
      return if @installed_toolbar_ids[toolbar.object_id]
      toolbar.add_item(@command)
      @installed_toolbar_ids[toolbar.object_id]=true
    end

    def command
      @command
    end
  end
end
require_relative 'component_settings'
