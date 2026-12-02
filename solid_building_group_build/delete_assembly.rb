# frozen_string_literal: true
module SolidBuildingGroupBuild
  module DeleteAssembly
    extend self
    def remove(model,object)
      d=Generators::DICTIONARY
      if object && object.valid? && object.parent==model && %w[slab slab_footprint zone].include?(object.get_attribute(d,'kind'))
        model.entities.erase_entities(object)
        model.active_view.invalidate
        return
      end
      raise ArgumentError,'Select a top-level SBG window or door.' unless object && object.valid? && object.parent==model && %w[window door].include?(object.get_attribute(d,'kind'))
      kind=object.get_attribute(d,'kind')
      spec=JSON.parse(object.get_attribute(d,"#{kind}_spec_json"))
      wall=Generators.host_wall_for(model,object)
      raise ArgumentError,'Host wall could not be found; nothing was removed.' unless wall
      openings=Generators.wall_openings(wall)
      raise ArgumentError,'Opening record could not be found; nothing was removed.' unless openings.any?{|o|o['id']==spec['id']}
      wall.set_attribute(d,'openings_json',openings.reject{|o|o['id']==spec['id']}.to_json)
      Generators.rebuild_wall(model,wall)
      model.entities.erase_entities(object)
    end
    def start
      Sketchup.active_model.select_tool(ToolPalette::Picker.new('SBG Delete: click a cyan slab footprint, window or door. Esc cancels.'){|path,x,y,view|
        slab_view=defined?(TraceViewModes) && TraceViewModes.trace_scene?(view.model.pages.selected_page) && TraceViewModes.mode(view.model)=='slabs'
        object=if slab_view
          defined?(SlabStage) && SlabStage.pick(x,y,view)
        else
          (defined?(ZoneStage) && ZoneStage.pick(x,y,view)) || (defined?(SlabStage) && SlabStage.pick(x,y,view)) || path.find{|e|e.is_a?(Sketchup::Group)&&%w[window door].include?(e.get_attribute(Generators::DICTIONARY,'kind'))}
        end
        next unless object
        footprint=%w[slab slab_footprint zone].include?(object.get_attribute(Generators::DICTIONARY,'kind'))
        message=footprint ? "Delete #{object.name}? You can Undo this." : "Delete #{object.name} and repair its wall opening? You can Undo this."
        next unless UI.messagebox(message,MB_YESNO)==IDYES
        SolidBuildingGroupBuild.with_operation(footprint ? 'SBG delete slab footprint' : 'SBG delete assembly and repair wall'){|m|remove(m,object)}
      })
    end
    def install(toolbar)
      @command ||= UI::Command.new('Delete opening'){start}.tap do |command|
        command.small_icon=command.large_icon=File.join(__dir__,'icons','delete.svg')
        command.tooltip='SBG Delete staged slab footprint, room zone or opening'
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
