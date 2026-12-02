# frozen_string_literal: true
require_relative 'stair_tool'
require_relative 'place_opening_tool'
require_relative 'delete_assembly'
require_relative 'slab_tool'
require_relative 'timber_floor'
require_relative 'ceiling_tool'
require_relative 'driveway'
require_relative 'floor_input'
require_relative 'scene_tool'
require_relative 'architectural_generator'
require_relative 'job_info'
require_relative 'component_browser'
require_relative 'trace_view_modes'
require_relative 'zone_stage'
require_relative 'footing_tool'
require_relative 'terrain_stamp'
require_relative 'skillion_wall_infills'
require_relative 'footing_infills'
module SolidBuildingGroupBuild
  module ToolPalette
    extend self
    class Picker
      def initialize(message, gable_faces:false, &action)
        @message,@action=message,action
        @gable_faces=gable_faces
      end
      def activate
        @hover_path=@hover_object=@hover_segment=@hover_face=@hover_transform=nil
        @wall_highlight_key=@wall_highlight_points=nil
        Sketchup.status_text=@message
      end
      def onMouseMove(_flags,x,y,view)
        @ceiling_hover = @gable_faces && TraceViewModes.trace_scene?(view.model.pages.selected_page) &&
          TraceViewModes.mode(view.model) == 'ceilings'
        if @ceiling_hover
          @ceiling_outline = ZoneCeiling.hover_outline(view, x, y)
        end
        picker=view.pick_helper
        picker.do_pick(x,y)
        @hover_path=picker.path_at(0)
        @hover_object=(@hover_path||[]).find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(Generators::DICTIONARY,'kind')}
        @hover_object||=(defined?(ZoneStage) && ZoneStage.pick(x,y,view)) || (defined?(SlabStage) && SlabStage.pick(x,y,view))
        if @gable_faces
          gable=(@hover_path||[]).reverse.find{|e|e.is_a?(Sketchup::Group)&&%w[gable_cladding insert_gable_cladding].include?(e.get_attribute(Generators::DICTIONARY,'role'))}
          if gable
            @hover_object=gable;@gable_transform=Geom::Transformation.new
            @hover_path.each do |entity|
              @gable_transform*=entity.transformation if entity.respond_to?(:transformation)
              break if entity==gable
            end
          end
        end
        @hover_face=(@hover_path||[]).reverse.find{|e|e.is_a?(Sketchup::Face)}
        @hover_transform=picker.transformation_at(0) if @hover_face
        @hover_segment=nil
        if @hover_object&.get_attribute(Generators::DICTIONARY,'kind')=='wall'
          input=Sketchup::InputPoint.new;input.pick(view,x,y)
          @hover_segment=WallPicker.segment_at(@hover_object,input.position) if input.valid?
        end
        view.invalidate
      end
      def draw(view)
        if @ceiling_hover && @ceiling_outline
          level = ZoneStage.active_level(view.model, require_unit: false)
          z = (level['rl_mm'].to_f + 4).mm
          project = ->((x, y)) { view.screen_coords(Geom::Point3d.new(x.mm, y.mm, z)) }
          view.drawing_color = Sketchup::Color.new(235, 155, 35, 125)
          view.draw2d(GL_TRIANGLES, FloorOutline.triangles(@ceiling_outline).flatten(1).map(&project))
          view.drawing_color = Sketchup::Color.new(235, 155, 35)
          view.line_width = 4
          view.draw2d(GL_LINE_LOOP, @ceiling_outline.map(&project))
          return
        end
        return unless @hover_object
        if @hover_object.get_attribute(Generators::DICTIONARY,'kind')=='wall' && @hover_segment
          if @hover_face && !horizontal_face?(@hover_face,@hover_transform)
            draw_face(view,@hover_face,@hover_transform)
          else
            draw_wall_segment_faces(view,@hover_object,@hover_segment)
          end
        else
          if @gable_faces && %w[gable_cladding insert_gable_cladding].include?(@hover_object.get_attribute(Generators::DICTIONARY,'role'))
            draw_actual_geometry(view,@hover_object,Sketchup::Color.new(0,168,198),@gable_transform)
          else
            draw_actual_geometry(view,@hover_object)
          end
        end
      end
      def horizontal_face?(face,transform)
        points=face.outer_loop.vertices.map{|vertex|vertex.position.transform(transform)}
        points.map(&:z).max-points.map(&:z).min<=1.mm
      end
      def draw_face(view,face,transform)
        mesh=face.mesh(0)
        view.drawing_color=Sketchup::Color.new(0,190,220,90)
        mesh.polygons.each do |polygon|
          points=polygon.map{|index|mesh.point_at(index.abs).transform(transform)}
          view.draw(GL_POLYGON,points)
        end
        outline=face.outer_loop.vertices.map{|vertex|vertex.position.transform(transform)}
        view.drawing_color=Sketchup::Color.new(0,190,220);view.line_width=4;view.draw(GL_LINE_LOOP,outline)
      end
      def draw_actual_geometry(view,object,colour=Sketchup::Color.new(0,168,198),transform=object.transformation)
        faces,edges=geometry(object,transform)
        view.drawing_color=Sketchup::Color.new(colour.red,colour.green,colour.blue,75)
        faces.each{|points|view.draw(GL_POLYGON,points) if points.length>=3}
        view.drawing_color=colour;view.line_width=3
        edges.each{|points|view.draw(GL_LINES,points)}
      end
      def draw_wall_segment_faces(view,wall,segment)
        key=[wall.persistent_id,segment]
        if @wall_highlight_key!=key
          outer=SegmentWalls.path(wall,:outer)[segment,2]
          inner=SegmentWalls.path(wall,:inner)[segment,2]
          @wall_highlight_key=key
          @wall_highlight_points=if outer&.length==2 && inner&.length==2
            height=SegmentWalls.parameters(wall,segment)['wall_height_mm'].to_f.mm
            [outer[0],outer[1],inner[1],inner[0]].map{|point|point.offset(Z_AXIS,height)}
          end
        end
        return unless @wall_highlight_points
        selected=[@wall_highlight_points]
        view.drawing_color=Sketchup::Color.new(0,168,198,110)
        selected.each{|points|view.draw(GL_POLYGON,points) if points.length>=3}
        view.drawing_color='#00a8c6';view.line_width=4
        selected.each{|points|view.draw(GL_LINE_LOOP,points)}
      end
      def geometry(object,transform,depth=0)
        return [[],[]] if depth>5
        faces=[];edges=[]
        entities=object.respond_to?(:definition) ? object.definition.entities : object.entities
        entities.each do |entity|
          if entity.is_a?(Sketchup::Face)
            mesh=entity.mesh(0)
            mesh.polygons.each do |polygon|
              faces << polygon.map{|index|mesh.point_at(index.abs).transform(transform)}
            end
          elsif entity.is_a?(Sketchup::Edge)
            edges << [entity.start.position.transform(transform),entity.end.position.transform(transform)]
          elsif entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
            nested_faces,nested_edges=geometry(entity,transform*entity.transformation,depth+1)
            faces.concat(nested_faces);edges.concat(nested_edges)
          end
        end
        [faces,edges]
      end
      def onLButtonDown(_flags,x,y,view)
        onMouseMove(0,x,y,view)
        path=@hover_path
        review_area=(defined?(ZoneStage) && ZoneStage.pick(x,y,view)) || (defined?(SlabStage) && SlabStage.pick(x,y,view))
        return unless path || review_area
        @action.call(path||[],x,y,view)
      end
      def onCancel(_reason,_view)
        Sketchup.active_model.select_tool(nil)
      end
    end

    class Hand < Picker
      def self.swing_hit?(path)
        path.any?{|e|e.is_a?(Sketchup::Group) && e.get_attribute(Generators::DICTIONARY,'role')=='door_swing_indicator'}
      end
      def initialize
        super('SBG Finger: in Trace click a door swing to change handing; in Presentation click the door face to open or close. Esc exits.') do |path,x,y,view|
          object=path.find{|e|e.is_a?(Sketchup::Group) && %w[window door].include?(e.get_attribute(Generators::DICTIONARY,'kind'))}
          next unless object
          kind=object.get_attribute(Generators::DICTIONARY,'kind')
          spec=kind=='door' ? JSON.parse(object.get_attribute(Generators::DICTIONARY,'door_spec_json','{}')) : {}
          trace=defined?(TraceViewModes) && TraceViewModes.trace_scene?
          hinged=kind=='door' && spec['operation']=='hinged'
          internal=kind=='door' && spec['door_class']=='Internal Doors'
          # Once a hinged door is highlighted in Trace, the complete door is
          # the handing target. Requiring the click path to contain the thin
          # swing subgroup fails where two door assemblies overlap.
          handing=trace && (hinged || (internal && spec['operation']=='sliding'))
          if kind=='window' && trace
            input=Sketchup::InputPoint.new;input.pick(view,x,y)
            Sketchup.active_model.select_tool(WallEditTools::Tool.new(:move,object,input.valid? ? input.position : nil))
            next
          end
          if kind=='door' && trace && !handing
            Sketchup.status_text='Trace view: click the door swing arc or leaf line to change handing.'
            next
          end
          SolidBuildingGroupBuild.with_operation(handing ? 'SBG cycle door handing' : 'SBG interact') do |_model|
            if object.get_attribute(Generators::DICTIONARY,'kind')=='window'
              sash=path.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(Generators::DICTIONARY,'role')=='window_sash'}
              next if sash && sash.get_attribute(Generators::DICTIONARY,'operation')=='fixed'
              WindowSashes.toggle(object,sash)
            else
              if handing
                state=InteractionUpgrade.cycle_handing(Sketchup.active_model,object)
                @hover_object=Sketchup.active_model.selection.grep(Sketchup::Group).first
                @hover_path=[@hover_object].compact
                Sketchup.status_text="Door handing: #{state.tr('_',' ')}. Click the door again for the next position."
              else
                InteractionUpgrade.toggle(Sketchup.active_model,object)
              end
            end
          end
        end
      end
      def onMouseMove(flags,x,y,view)
        super
        kind=@hover_object&.get_attribute(Generators::DICTIONARY,'kind')
        @hover_path=@hover_object=nil unless %w[window door].include?(kind)
        view.invalidate
      end
      def draw(view)
        draw_actual_geometry(view,@hover_object,Sketchup::Color.new(235,105,190)) if @hover_object
      end
      def onLButtonDown(flags,x,y,view)
        return if @busy
        @busy=true
        begin
          # Use the exact door already highlighted by onMouseMove. Re-picking
          # on the click can resolve to a different door when swing arcs
          # overlap, making the visible selection appear unresponsive.
          path=@hover_path
          @action.call(path,x,y,view) if path && @hover_object
        ensure
          @busy=false
          view.invalidate
        end
      end
      def onSetCursor
        @cursor ||= UI.create_cursor(File.join(__dir__,'icons','finger.svg'),6,2)
        UI.set_cursor(@cursor)
      end
    end

    class WallPicker
      def jamb_placement?
        @kind==:door || (@kind==:window && defined?(TraceViewModes) && TraceViewModes.trace_scene?)
      end
      def initialize(kind)
        @kind=kind
        selected=SolidBuildingGroupBuild.selected_sbg_group(kind.to_s)
        @spec=JSON.parse(selected.get_attribute(Generators::DICTIONARY,"#{kind}_spec_json")) if selected
      end
      def activate
        Sketchup.status_text = if @kind == :door
          'SBG Door: click the first cyan jamb point on the wall. Esc exits.'
        elsif jamb_placement?
          'SBG Window: click the first cyan jamb point on the wall. Esc exits.'
        else
          "SBG #{@kind}: click the wall segment to use; the blue line identifies the segment. Esc exits."
        end
      end
      def self.segment_at(wall,point)
        local=point
        points=Generators.wall_points(wall)
        points.each_cons(2).with_index.min_by do |(a,b),_i|
          ab=b-a
          delta=Geom::Vector3d.new(local.x-a.x,local.y-a.y,0)
          t=[[delta.dot(ab)/ab.dot(ab),0.0].max,1.0].min
          near=Geom.linear_combination(1.0-t,a,t,b)
          (near.x-local.x)**2+(near.y-local.y)**2
        end.last
      end
      def onMouseMove(_flags,x,y,view)
        @wall=@segment=@jamb_point=nil
        picker=view.pick_helper;picker.do_pick(x,y)
        path=picker.path_at(0)
        if path
          @wall=path.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(Generators::DICTIONARY,'kind')=='wall'}
          if @wall
            input=Sketchup::InputPoint.new;input.pick(view,x,y)
            if input.valid?
              @segment=self.class.segment_at(@wall,input.position)
              if jamb_placement? && @segment
                a,b=SegmentWalls.path(@wall,:outer)[@segment,2]
                vector=b-a
                ratio=[[((input.position-a).dot(vector)/vector.dot(vector)),0.0].max,1.0].min
                @jamb_point=Geom.linear_combination(1.0-ratio,a,ratio,b)
              end
            end
          end
        end
        view.invalidate
      end
      def draw(view)
        return unless @wall && @segment
        if jamb_placement? && @jamb_point
          view.draw_points([@jamb_point],14,3,'#00bedc')
          view.draw_text(view.screen_coords(@jamb_point),'First jamb',color:'#008aa0')
          return
        end
        points=Generators.wall_points(@wall)
        z=@wall.get_attribute(Generators::DICTIONARY,'height_mm',2700).to_f.mm/2
        line=points[@segment,2].map{|p|p.offset(Z_AXIS,z)}
        view.drawing_color='blue';view.line_width=5;view.draw(GL_LINES,line)
        view.draw_text(view.screen_coords(line.first),"Wall segment #{@segment+1}")
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view)
        return unless @wall && @segment
        model=Sketchup.active_model
        if model.active_path || @wall.parent!=model
          UI.messagebox('Exit group editing before inserting an opening into this wall.')
          return
        end
        model.selection.clear
        model.selection.add(@wall) unless @kind==:door
        if @kind==:edit
          model.selection.clear
          model.select_tool(SegmentWalls::MultiEditTool.new(@wall,@segment))
        else
          first_point=jamb_placement? ? @jamb_point : nil
          model.select_tool(PlaceOpeningTool.new(@kind,@wall,@segment,@spec,first_point))
        end
      end
      def onCancel(_reason,view)
        Sketchup.active_model.select_tool(nil);view.invalidate
      end
    end

    def insert(kind)
      Sketchup.active_model.select_tool(WallPicker.new(kind))
    end

    def roof_editor_route(group, kind: group.get_attribute(Generators::DICTIONARY, 'kind'))
      return [BoxedPatioRoof, :edit] if kind == 'boxed_patio_roof'
      return [CompoundRoof, :edit] if kind == 'compound_roof'
      if kind == 'skillion_roof'
        raw = group.get_attribute(Generators::DICTIONARY, 'gable_parameters_json')
        parameters = raw && JSON.parse(raw)
        return [CompoundRoof, :edit_shaped_skillion] if parameters && parameters['roof_outline_mm']
      end
      [HipRoof, :edit_dialog]
    end

    def edit_roof(group)
      target, action = roof_editor_route(group)
      target.public_send(action, group)
    end

    def edit
      model=Sketchup.active_model
      if TraceViewModes.trace_scene? && TraceViewModes.mode(model) == 'ceilings'
        model.select_tool(ZoneCeiling::BatchEditTool.new(model))
        return
      end
      driveway=model.selection.grep(Sketchup::Group).find { |g|g.get_attribute(Generators::DICTIONARY,'kind')=='driveway' }
      balustrade=model.selection.grep(Sketchup::Group).find { |g|g.get_attribute(Generators::DICTIONARY,'kind')=='balustrade_run' }
      if balustrade
        model.select_tool(nil)
        BalustradeRun.edit(balustrade)
        return
      end
      if driveway
        model.select_tool(nil)
        Driveway.edit(driveway)
        return
      end
      selected_fence=model.selection.grep(Sketchup::Group).find { |g|g.get_attribute(Generators::DICTIONARY,'kind')=='fence_run' }
      if selected_fence
        FenceRun.edit(selected_fence)
        return
      end
      selected_bed=model.selection.grep(Sketchup::Group).find{|g|g.get_attribute(Generators::DICTIONARY,'kind')=='garden_bed'}
      if selected_bed
        model.select_tool(nil)
        GardenBed.edit(selected_bed)
        return
      end
      selected_footing=model.selection.grep(Sketchup::Group).find{|g|g.get_attribute(Generators::DICTIONARY,'kind')=='footing'}
      if selected_footing
        model.select_tool(nil)
        FootingInfills.start(selected_footing)
        return
      end
      selected_walls=model.selection.grep(Sketchup::Group).select{|g|g.get_attribute(Generators::DICTIONARY,'kind')=='wall' && !g.get_attribute(Generators::DICTIONARY,'roof_infill_json') && !g.get_attribute(Generators::DICTIONARY,'footing_infill_json')}
      unless selected_walls.empty?
        require_relative 'wall_ceiling_fit'
        internal_count = selected_walls.count { |wall| WallCeilingFit.internal?(wall) }
        fit_action = if internal_count == selected_walls.length
          WallCeilingFit::LABEL
        elsif internal_count.zero?
          'Fit selected walls to skillion roofs'
        end
        choices = [fit_action, 'Edit wall construction'].compact
        choices << ZoneCeiling::LEVEL_GENERATION if TraceViewModes.presentation_scene?
        action=UI.inputbox(['Action'],[choices.first],[choices.join('|')],'SBG Edit selected walls')
        return unless action
        if TraceViewModes.presentation_scene? && action.first == ZoneCeiling::LEVEL_GENERATION
          ZoneCeiling.generate_level(model, selected_walls)
          return
        elsif action.first == WallCeilingFit::LABEL
          model.select_tool(WallCeilingFit::Tool.new)
          return
        elsif action.first=='Fit selected walls to skillion roofs'
          SkillionWallInfills.start(selected_walls);return
        end
      end
      selected_roof=model.selection.grep(Sketchup::Group).find do |group|
        group.get_attribute(Generators::DICTIONARY,'roof_envelope_version')
      end
      if selected_roof
        UI.start_timer(0.1,false) do
          next unless Sketchup.active_model==model && selected_roof.valid? && !model.active_path
          edit_roof(selected_roof)
        end
        return
      end
      pending=false
      picker=Picker.new('SBG Pencil: hover for cyan selection; click a wall, window, door or SBG assembly. Esc exits.',gable_faces:true){|path,x,y,view|
        next if pending
        gable=path.reverse.find{|e|e.is_a?(Sketchup::Group)&&%w[gable_cladding insert_gable_cladding].include?(e.get_attribute(Generators::DICTIONARY,'role'))}
        roof=path.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(Generators::DICTIONARY,'kind')=='compound_roof'}
        if gable && roof
          pending=true
          UI.start_timer(0.1,false) do
            next unless gable.valid? && roof.valid?
            Sketchup.active_model.select_tool(nil)
            CompoundRoof.edit_gable_finish(roof,gable)
          end
          next
        end
        object=(defined?(ZoneStage) && ZoneStage.pick(x,y,view)) || (defined?(SlabStage) && SlabStage.pick(x,y,view)) || path.find{|e|e.is_a?(Sketchup::Group)&&(e.get_attribute(Generators::DICTIONARY,'kind') || (defined?(TerrainStamp) && TerrainStamp.terrain?(e)))}
        next unless object
        model=Sketchup.active_model
        kind=object.get_attribute(Generators::DICTIONARY,'kind')
        kind='terrain' if kind.nil? && defined?(TerrainStamp) && TerrainStamp.terrain?(object)
        segment=nil
        wall_pick_point=nil
        if kind=='wall'
          input=Sketchup::InputPoint.new;input.pick(view,x,y)
          next unless input.valid?
          segment=WallPicker.segment_at(object,input.position)
          wall_pick_point=input.position.clone
        end
        pending=true
        # Leave the pick callback before deactivating its tool or opening UI.
        UI.start_timer(0.1,false) do
          begin
          next unless Sketchup.active_model==model && object.valid?
          if kind=='slab'
            model.select_tool(nil)
            SlabTool.edit(object)
            next
          end
          # Keep the pencil's face tint as the only selection feedback. A
          # SketchUp selection here draws the parent group's blue container.
          model.selection.clear
          case kind
          when 'balustrade_run'
            model.select_tool(nil)
            BalustradeRun.edit(object)
          when 'driveway'
            model.select_tool(nil)
            Driveway.edit(object)
          when 'fence_run'
            model.select_tool(nil)
            FenceRun.edit(object)
          when 'garden_bed'
            model.select_tool(nil)
            GardenBed.edit(object)
          when 'footing'
            model.select_tool(nil)
            FootingInfills.start(object)
          when 'slab_footprint'
            model.select_tool(nil)
            SlabStage.edit(object)
          when 'zone'
            model.select_tool(nil)
            if TraceViewModes.trace_scene? && TraceViewModes.mode(model) == 'ceilings'
              ZoneCeiling.edit_from_zone(model, object, x, y, view)
            else
              ZoneStage.edit(object)
            end
          when 'terrain'
            model.select_tool(nil)
            TerrainStamp.start(object)
          when 'wall'
            external=object.get_attribute(Generators::DICTIONARY,'source')=='reviewed_trace_perimeter'
            trace_level_id=model.pages.selected_page&.get_attribute(TraceSetup::D,'trace_level_id').to_s
            move_choice=trace_level_id.empty? ? 'Select level and trace plan for SketchUp Move' : 'Select trace plan only for SketchUp Move'
            choices=external ? "Adjust segment length|Align wall runs|#{move_choice}|Edit wall construction" : 'Edit wall construction|Align wall runs|Move wall'
            require_relative 'wall_ceiling_fit'
            unless object.get_attribute(Generators::DICTIONARY,'roof_infill_json') || object.get_attribute(Generators::DICTIONARY,'footing_infill_json')
              choices += WallCeilingFit.internal?(object) ? "|#{WallCeilingFit::LABEL}" : '|Fit selected walls to skillion roofs'
            end
            choices+='|Add Roof Step Infill Wall' unless object.get_attribute(Generators::DICTIONARY,'roof_infill_json') || object.get_attribute(Generators::DICTIONARY,'footing_infill_json')
            answer=UI.inputbox(['Action'],[choices.split('|').first],[choices],'SBG Pencil — wall')
            unless answer
              pending=false
              next
            end
            if answer.first == WallCeilingFit::LABEL
              model.select_tool(WallCeilingFit::Tool.new(object, wall_pick_point))
            elsif answer.first=='Add Roof Step Infill Wall'
              require_relative 'roof_step_infill'
              model.select_tool(RoofStepInfill::Tool.new)
            elsif answer.first=='Fit selected walls to skillion roofs'
              SkillionWallInfills.start([object])
            elsif answer.first=='Adjust segment length'
              model.select_tool(WallEditTools::ShellDimensionTool.new(object,segment))
            elsif answer.first=='Align wall runs'
              reference=WallEditTools.face_selection_from_pick(object,segment,wall_pick_point,view,x,y)
              model.select_tool(WallEditTools::AlignWallRuns.new(reference))
            elsif answer.first=='Select trace plan only for SketchUp Move'
              WallEditTools.start_native_trace_plan_move(object)
            elsif answer.first=='Select level and trace plan for SketchUp Move'
              WallEditTools.start_native_level_move(object)
            elsif answer.first=='Move wall'
              model.select_tool(WallEditTools::Tool.new(:move,object))
            else
              model.select_tool(SegmentWalls::MultiEditTool.new(object,segment))
            end
          when 'window','door'
            answer=UI.inputbox(['Action'],['Move along wall'],['Move along wall|Edit properties'],"SBG Pencil — #{kind}")
            unless answer
              pending=false
              next
            end
            if answer.first=='Move along wall'
              input=Sketchup::InputPoint.new;input.pick(view,x,y)
              model.select_tool(WallEditTools::Tool.new(:move,object,input.valid? ? input.position : nil))
            else
              model.selection.add(object)
              kind=='window' ? SolidBuildingGroupBuild.configure_selected_window : SolidBuildingGroupBuild.configure_selected_door
              pending=false
              picker.activate
              view.invalidate
            end
          when 'column','beam' then StructuralTool.edit(object)
          when 'floor'
            TimberFloor.edit(object,true)
            pending=false
          when 'ceiling' then CeilingTool.edit_area(object)
          when 'stair' then StairTool.edit(object)
          else
            edit_roof(object) if object.get_attribute(Generators::DICTIONARY,'roof_envelope_version') || %w[compound_roof boxed_patio_roof skillion_roof gable_roof hipped_roof flat_roof].include?(kind)
          end
          ensure
            pending=false
          end
        end
      }
      def picker.onSetCursor
        @cursor ||= UI.create_cursor(File.join(__dir__,'icons','pencil_cursor.svg'),3,21)
        UI.set_cursor(@cursor)
      end
      Sketchup.active_model.select_tool(picker)
    end

    def floor
      choices=TraceViewModes.trace_scene? ? 'Floor / slab area|Room zone|Footing|Driveway' : 'Floor / slab construction|Footing|Driveway'
      workflow=UI.inputbox(['Floor / slab workflow'],[choices.split('|').first],[choices],'SBG Floor / Slab')
      return unless workflow
      return Driveway.start if workflow.first=='Driveway'
      return ZoneStage.start if workflow.first=='Room zone'
      return FootingTool.start if workflow.first=='Footing'
      if TraceViewModes.trace_scene?
        Sketchup.active_model.set_attribute(TraceViewModes::D,TraceViewModes::ATTRIBUTE,'slabs')
        TraceSetup.apply_trace_scene(Sketchup.active_model,Sketchup.active_model.pages.selected_page)
      end
      choice=FloorInput.choose_assembly
      return unless choice
      FloorInput.start(*choice)
    end

    def elevation_command
      @elevation_command ||= UI::Command.new('Elevations') { TraceSetup.show_elevations }.tap do |command|
        command.small_icon=command.large_icon=File.join(__dir__,'icons','elevations.svg')
        command.tooltip='SBG Elevations'
        command.status_bar_text='Show or hide imported elevations in a compact reference viewer'
      end
    end

    TOOLBAR_NAME = 'SBG SketchUp Tools' unless const_defined?(:TOOLBAR_NAME, false)
    LEGACY_TOOLBAR_NAME = 'SBG Building Tools' unless const_defined?(:LEGACY_TOOLBAR_NAME, false)

    def install(rebuild: false)
      if @toolbar && (rebuild || !@unit_button_installed)
        @toolbar.hide
        @toolbar = nil
      end
      if @elevation_toolbar
        @elevation_toolbar.hide
        @elevation_toolbar=nil
      end
      if @toolbar && (!@toolbar.respond_to?(:name) || @toolbar.name != TOOLBAR_NAME)
        @toolbar.hide
        @toolbar=nil
      end
      if @toolbar
        @toolbar.show
        ObjectSpace.each_object(UI::Toolbar) do |toolbar|
          toolbar.hide if toolbar.respond_to?(:name) && toolbar.name == LEGACY_TOOLBAR_NAME
        end
        return @toolbar
      end
      ObjectSpace.each_object(UI::Toolbar) do |toolbar|
        toolbar.hide if toolbar.respond_to?(:name) && toolbar.name == LEGACY_TOOLBAR_NAME
      end
      @toolbar=UI::Toolbar.new(TOOLBAR_NAME)
      JobInfo.install(@toolbar)
      @toolbar.add_item(elevation_command)
      @toolbar.add_separator
      items=[
        ['wall','Wall','Click a continuous wall path',-> {DrawWallTool.start}],
        ['window','Window','Select or click a host wall to insert a window',-> {insert(:window)}],
        ['door','Door','Select or click a host wall to insert a door',-> {insert(:door)}],
        ['floor','Floor','Editable slabs, timber floors and ceilings from a closed outline, face or wall boundary',-> {floor}],
        ['column','Column','Choose type, then click column base centre',-> {StructuralTool.start(:column)}],
        ['beam','Beam','Choose type, then draw beam centreline',-> {StructuralTool.start(:beam)}],
        ['roof','Roof','Choose the roof workflow, then use walls, a selected face, a drawn footprint or entered dimensions',-> {CompoundRoof.launch}],
        ['stairs','Stairs','Trace the stairwell opening; Enter fits stairs to Trace levels or manual heights',-> {StairTool.start}],
        ['edit','Edit','Click an SBG assembly to edit',-> {edit}],
        ['finger','Interact','Click an operable window or door; click a door swing line to cycle handing',-> {Sketchup.active_model.select_tool(Hand.new)}]
      ]
      @commands=items.map do |icon,label,hint,action|
        command=UI::Command.new(label,&action)
        command.small_icon=command.large_icon=File.join(__dir__,'icons',"#{icon}.svg")
        command.tooltip="SBG #{label}";command.status_bar_text=hint
        @toolbar.add_item(command)
        command
      end
      @toolbar.add_separator
      WallEditTools.install(@toolbar)
      ComponentBrowser.install(@toolbar)
      DeleteAssembly.install(@toolbar)
      @toolbar.add_separator
      TraceViewModes.install(@toolbar)
      SceneTool.install(@toolbar)
      ArchitecturalGenerator.install(@toolbar)
      @toolbar.add_item(TraceViewModes.unit_command)
      @unit_button_installed = true
      @toolbar.show
      ObjectSpace.each_object(UI::Toolbar) do |toolbar|
        toolbar.hide if toolbar.respond_to?(:name) && toolbar.name == LEGACY_TOOLBAR_NAME
      end
    end

    def workflow_commands
      install unless @toolbar
      [
        JobInfo.command,
        elevation_command,
        *@commands,
        WallEditTools.command,
        ComponentBrowser.command,
        DeleteAssembly.command,
        TraceViewModes.command,
        SceneTool.command
      ]
    end
  end
end
