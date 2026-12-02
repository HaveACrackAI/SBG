# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'

module SolidBuildingGroupBuild
  # Experimental controls reuse the existing tread builder and saved floor links.
  module StairDesignerPrototype
    extend self
    D='solid_building_group_build'
    def solve(model,floor,values,outline)
      route=values.fetch('route_outline_mm',outline)
      cells=StairTraceWorkflow.outline_cells(route).first
      widths=[0,cells.length-1].map do |i|
        direction=cells[i][:direction] || (i==0 ? StairTraceWorkflow.cell_direction(cells[0],cells[1]) : StairTraceWorkflow.cell_direction(cells[-2],cells[-1]))
        r=cells[i][:rect];direction[0]==0 ? r[2]-r[0] : r[3]-r[1]
      end
      base=values.merge('auto_fit'=>true,'_auto_solving'=>true,'preferred_min_riser'=>StairTool::MIN_RISER,'preferred_min_going'=>StairTool::MIN_GOING,'bottom_turn_depth_mm'=>widths[0],'top_turn_depth_mm'=>widths[1])
      candidates=[]
      [2,3].product([4,6]).each do |quarter,half|
        trial=base.merge('quarter_winders'=>quarter,'half_winders'=>half)
        dimensions=StairTraceWorkflow.fit_outline(model,nil,trial.merge('lower_extension_mm'=>10_000.0,'_dimensions_only'=>true),route)
        flights=dimensions[:flights].map{|i|dimensions[:cells][i]}
        first_run=flights.first[:run]-10_000.0
        height=dimensions[:high]-dimensions[:low]
        min_count=(height/StairTool::MAX_RISER).ceil
        max_count=(height/StairTool::MIN_RISER).floor
        (min_count..max_count).each do |count|
          rise=height/count
          minimum=[StairTool::MIN_GOING,StairTool::MIN_2R_G-2*rise].max
          maximum=[StairTool::MAX_GOING,StairTool::MAX_2R_G-2*rise].min
          next if maximum<minimum
          ranges=flights.drop(1).map{|flight|([1,(flight[:run]/maximum).ceil].max..[17,(flight[:run]/minimum).floor].min).to_a}
          ranges.reduce([[]]){|rows,range|rows.flat_map{|row|range.map{|n|row+[n]}}}.each do |counts|
            first_count=count-1-dimensions[:turning_steps]-counts.sum
            next unless first_count.between?(1,17)
            target=[[630.0-2*rise,minimum].max,maximum].min
            [target,minimum].each do |going|
              extension=[first_count*going-first_run,0.0].max
              next if first_run+extension>first_count*maximum+0.001
              extension=(extension*10).ceil/10.0
              candidates<<[[(2*rise+(first_run+extension)/first_count-630).abs.round(3),quarter,half,extension,count],trial.merge('lower_extension_mm'=>extension)]
            end
          end
        end
      end
      errors=[]
      candidates.uniq{|_score,trial|trial.values_at('lower_extension_mm','quarter_winders','half_winders')}.sort_by(&:first).each do |_score,trial|
        begin
          result=StairTraceWorkflow.fit_outline(model,floor,trial,route)
          if floor && result['unit_id']
            lower=result['lower_level_id']
            walls=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'external_envelope_level_id')==lower && BuildingContext.inherited(model,g)['unit_id']==result['unit_id']}
            boundaries=walls.filter_map do |wall|
              next unless wall.get_attribute(D,'centreline_mm')
              path=SegmentWalls.path(wall,:frame_outer)
              path[0...-1].map{|p|[p.x.to_mm,p.y.to_mm]} if path.length>3 && path.first.distance(path.last)<0.1.mm
            end
            start=result['steps'].first['poly']
            raise ArgumentError,'The calculated lower start lies outside the unit’s ground-floor wall footprint.' if !boundaries.empty? && boundaries.none?{|boundary|StairTraceWorkflow.outside_area(start,boundary)<=0.1}
          end
          result.delete('_auto_solving');result.delete('_dimensions_only')
          return result
        rescue ArgumentError=>error
          errors<<error.message
        end
      end
      detail=errors.uniq.first(2).join(' ')
      raise ArgumentError,"Automatic fitting could not resolve this route. #{detail.empty? ? 'Use Advanced to fix the intended dimensions, or redraw the route.' : detail}"
    end

    FINISHES={'Natural timber'=>[181,142,92],'Dark timber'=>[88,60,40],'White painted'=>[240,240,235],'Black painted'=>[38,40,43],'Steel grey'=>[115,120,125]}.freeze
    def finish_material(model,choice,default)
      return default if choice.nil? || choice=='Construction default'
      colour=FINISHES.fetch(choice){raise ArgumentError,'Unknown stair finish.'}
      Catalogue.material(model,"SB Stair finish - #{choice}",colour)
    end

    def settings(_model,_floor,saved)
      width=saved.fetch('width',1000.0)
      keys=%w[lower_extension_mm turn quarter_winders half_winders bottom_turn bottom_turn_depth_mm bottom_turn_treatment top_turn top_turn_depth_mm top_turn_treatment construction tread_thickness_mm left_rail right_rail preferred_min_riser preferred_min_going]
      defaults=[saved.fetch('lower_extension_mm',0.0),saved.fetch('turn','Winders'),saved.fetch('quarter_winders',2),saved.fetch('half_winders',4),saved.fetch('bottom_turn','None'),saved.fetch('bottom_turn_depth_mm',width),saved.fetch('bottom_turn_treatment','Winders'),saved.fetch('top_turn','None'),saved.fetch('top_turn_depth_mm',width),saved.fetch('top_turn_treatment','Winders'),saved.fetch('construction','Timber closed'),saved.fetch('tread_thickness_mm',32.0),saved.fetch('left_rail','None'),saved.fetch('right_rail','None'),saved.fetch('preferred_min_riser',170.0)]
      defaults << saved.fetch('preferred_min_going',StairTool::MIN_GOING)
      basic_keys=%w[turn bottom_turn bottom_turn_treatment top_turn top_turn_treatment construction tread_thickness_mm left_rail right_rail calculation_mode finish_options void_guard]
      basic_defaults=basic_keys.map{|key|key=='calculation_mode' ? saved.fetch(key,'Automatic') : key=='finish_options' ? 'Keep finishes' : key=='void_guard' ? saved.fetch(key,'Balustrade') : defaults[keys.index(key)]}
      basic_defaults.map!{|value|value.is_a?(Float) ? value.round(2) : value}
      basic_labels=['Existing route turns','Bottom turn, going upstairs','Bottom turn treatment','Top turn, going upstairs','Top turn treatment','Construction preview','Tread thickness (mm)','Left side, going upstairs','Right side, going upstairs','Calculation','Finishes','Upper opening guard']
      basic_lists=['Winders|Flat landing','None|Left 90°|Right 90°','Winders|Flat landing','None|Left 90°|Right 90°','Winders|Flat landing','Timber closed|Timber open|Steel open|Floating treads (preview)','','None|Wall grab rail|Balustrade','None|Wall grab rail|Balustrade','Automatic|Advanced','Keep finishes|Change finishes','None|Balustrade']
      lengths=[6]
      if saved['arrow_route_mm']
        basic_keys.unshift('arrow_width_mm');basic_labels.unshift('Stair width from opening (mm; review/adjust)')
        basic_defaults.unshift(saved.fetch('arrow_width_mm',width));basic_lists.unshift('');lengths=[0,7]
      end
      basic_answers=MeasurementUnits.inputbox(basic_labels,basic_defaults,basic_lists,'SBG Stair Designer', lengths: lengths)
      return nil unless basic_answers
      basic=saved.merge(basic_keys.zip(basic_answers).to_h)
      if basic['finish_options']=='Change finishes'
        finish_keys=%w[tread_finish riser_finish frame_finish]
        options=(['Construction default']+FINISHES.keys).join('|')
        finishes=UI.inputbox(['Treads','Risers','Stringers and rails'],finish_keys.map{|key|saved.fetch(key,'Construction default')},[options,options,options],'Stair finishes')
        return nil unless finishes
        basic.merge!(finish_keys.zip(finishes).to_h)
      end
      if basic['calculation_mode']=='Advanced'
        advanced_keys=%w[lower_extension_mm quarter_winders half_winders bottom_turn_depth_mm top_turn_depth_mm preferred_min_riser preferred_min_going]
        advanced_defaults=advanced_keys.map{|key|value=basic.fetch(key,defaults[keys.index(key)]);value.is_a?(Float) ? value.round(2) : value}
        advanced=MeasurementUnits.inputbox(['Lower flight beyond opening (mm)','Winders per quarter turn','Winders per half turn','Bottom turning area length (mm)','Top turning area length (mm)','Preferred minimum riser (mm)','Preferred minimum tread going (mm)'],advanced_defaults,['','2|3','4|6','','','',''],'SBG Stair Designer — Advanced', lengths: [0,3,4,5,6])
        return nil unless advanced
        basic.merge!(advanced_keys.zip(advanced).to_h)
        answers=keys.map{|key|basic.fetch(key,defaults[keys.index(key)])}
      else
        answers=keys.map{|key|basic.fetch(key,defaults[keys.index(key)])}
      end
      return nil unless answers
      result=basic.merge(keys.zip(answers).to_h).merge('designer_prototype'=>true,'auto_fit'=>basic['calculation_mode']!='Advanced')
      if result['construction']!=saved.fetch('construction','Timber closed') && result['tread_thickness_mm'].to_f==defaults[11].to_f
        result['tread_thickness_mm']={'Timber closed'=>32.0,'Timber open'=>32.0,'Steel open'=>6.0,'Floating treads (preview)'=>50.0}.fetch(result['construction'])
      end
      result
    end

    def start
      model=Sketchup.active_model
      raise ArgumentError,'Exit group editing before designing stairs.' if model.active_path
      context=BuildingContext.current(model)
      raise ArgumentError,'Use an upper Trace view and select the active unit first.' unless context
      old=model.selection.grep(Sketchup::Group).find{|group|group.get_attribute(D,'stair_spec_json')}
      if old
        saved=JSON.parse(old.get_attribute(D,'stair_spec_json')).merge(BuildingContext.inherited(model,old).reject{|_k,v|v.nil?})
        raise ArgumentError,'Select a stair belonging to the active unit.' if context['unit_id'] && saved['unit_id']!=context['unit_id']
        raise ArgumentError,'Select a traced stair footprint for this prototype.' unless saved['drawn_outline']
        floor=saved['host_floor_pid'] && model.find_entity_by_persistent_id(saved['host_floor_pid'])
        raise ArgumentError,'The linked floor is missing.' if saved['host_floor_pid'] && !floor
        values=settings(model,floor,saved)
        preview(model,floor,values,old) if values
      else
        level=context.fetch('level_id')
        floor=StairTraceWorkflow.selected_floor(model,level)
        StairTraceWorkflow.opening(floor)
        model.select_tool(StairArrowWorkflow::Draw.new(model,floor,context.merge('upper_level_id'=>level,'designer_prototype'=>true)))
      end
    rescue StandardError=>error
      UI.messagebox("SBG Stair Designer: #{error.message}")
    end

    def preview(model,floor,values,old=nil)
      if values['arrow_route_mm']
        route=floor ? StairArrowWorkflow.fitted_route(StairTraceWorkflow.opening(floor)[1],values['arrow_route_mm'],values.fetch('arrow_width_mm')) : values['arrow_route_mm']
        outline=StairArrowWorkflow.outline(route,values.fetch('arrow_width_mm'))
        values=values.merge('arrow_fitted_route_mm'=>route,'drawn_outline'=>outline,'route_outline_mm'=>outline)
      end
      thickness=StairTool.finite(values.fetch('tread_thickness_mm',32.0),'tread thickness')
      raise ArgumentError,'Tread thickness must be positive.' unless thickness>0
      result=StairTraceWorkflow.fit_outline(model,floor,values,values.fetch('route_outline_mm',values.fetch('drawn_outline')))
      raise ArgumentError,'Tread thickness must be less than the calculated riser height.' unless thickness<result['rise']
      result['validation_status']='Design prototype: check turning-step walking line, clearances and structural supports before release.'
      model.select_tool(Preview.new(model,floor,result,old))
      result
    end

    class RouteDraw < StairTraceWorkflow::OutlineDraw
      def activate
        StairDesignerPrototype.instance_variable_set(:@preview_entity,@old)
        Sketchup.status_text='Stair Designer: trace the stair route footprint, starting at the upper arrival edge. The saved floor opening stays separate. Enter previews.'
      end
      def finish
        saved=@values.reject{|key,_value|key=='route_outline_mm'}
        values=StairDesignerPrototype.settings(@model,@floor,saved.merge('drawn_outline'=>FloorOutline.validate(@points)))
        StairDesignerPrototype.preview(@model,@floor,values,@replacing) if values
      rescue StandardError=>error
        UI.messagebox("SBG Stair Designer: #{error.message}")
      end
    end

    class Preview
      def initialize(model,floor,result,old)
        @model,@floor,@result,@old=model,floor,result,old
        @triangles=[]
        model.start_operation('Temporary stair preview',true)
        begin
          sample=StairTraceWorkflow.build(model,nil,result)
          collect=lambda do |entities,transform,material|
            entities.each do |entity|
              if entity.is_a?(Sketchup::Group)
                collect.call(entity.entities,transform*entity.transformation,entity.material || material)
              elsif entity.is_a?(Sketchup::Face)
                mesh=entity.mesh(0)
                colour=(entity.material || material)&.color || Sketchup::Color.new(181,142,92)
                mesh.polygons.each do |polygon|
                  points=polygon.map{|index|mesh.point_at(index.abs).transform(transform)}
                  (1...points.length-1).each{|i|@triangles<<[colour,[points[0],points[i],points[i+1]]]}
                end
              end
            end
          end
          collect.call(sample.entities,Geom::Transformation.new,sample.material)
        ensure
          model.abort_operation
        end
      end
      def activate
        @old_hidden=@old.hidden? if @old && @old.valid?
        @old.hidden=true if @old && @old.valid?
        Sketchup.status_text='Stair Designer preview: E changes settings; R redraws the route; Enter builds after confirmation; Esc cancels.'
      end
      def draw(view)
        @triangles.each{|colour,points|view.drawing_color=colour;view.draw(GL_TRIANGLES,points)}
        z=(@result['upper_ffl']+10).mm
        view.line_width=2
        view.drawing_color='cyan'
        view.draw(GL_LINE_LOOP,@result['opening_outline'].map{|x,y|[x.mm,y.mm,z]}) unless @result['opening_outline'].empty?
        view.drawing_color='magenta'
        @result['steps'].each{|step|view.draw(GL_LINE_LOOP,step['poly'].map{|x,y|[x.mm,y.mm,z]})}
        centres=@result['steps'].map{|step|poly=step['poly'];[poly.sum(&:first)/poly.length,poly.sum(&:last)/poly.length]}
        centres<<@result['exit']
        view.drawing_color='green'
        view.draw(GL_LINE_STRIP,centres.map{|x,y|[x.mm,y.mm,z]})
        x,y=@result['exit'];dx,dy=@result['up_vector']
        [-1,1].each{|side|view.draw(GL_LINES,[[x.mm,y.mm,z],[(x-dx*200-dy*side*100).mm,(y-dy*200+dx*side*100).mm,z]])}
        text="Stair Designer — #{@result['risers']} risers × #{MeasurementUnits.format_length_mm(@result['rise'])} | straight going #{MeasurementUnits.format_length_mm(@result['going'])}\nCalculated lower extension: #{MeasurementUnits.format_length_mm(@result['lower_extension_mm'].to_f)} | turning steps: #{@result['steps'].count{|step|step['kind']=='Winder'}} winders\nCyan: opening   Magenta: stair   Green: UP\nE: settings   R: redraw route   Enter: build   Esc: cancel\nArchitectural preview — turning-step and structural checks remain."
        text+="\nWidth from opening: #{MeasurementUnits.format_length_mm(@result['arrow_width_mm'])} — review wall clearances." if @result['arrow_route_mm']
        view.draw_text([20,45],text,color:'black',size:12)
      end
      def onKeyDown(key,_repeat,_flags,view)
        if key==69
          values=StairDesignerPrototype.settings(@model,@floor,@result)
          StairDesignerPrototype.preview(@model,@floor,values,@old) if values
        elsif key==82
          tool=@result['arrow_route_mm'] ? StairArrowWorkflow::Draw : RouteDraw
          @model.select_tool(tool.new(@model,@floor,@result,@old))
        elsif key==13
          StairTraceWorkflow.create(@model,@floor,@result,replacing:@old)
          @model.select_tool(nil)
        end
        view.invalidate
      rescue StandardError=>error
        UI.messagebox("SBG Stair Designer: #{error.message}")
      end
      def onCancel(_reason,_view);@model.select_tool(nil);end
      def deactivate(view)
        StairDesignerPrototype.instance_variable_set(:@preview_entity,nil)
        @old.hidden=@old_hidden if @old && @old.valid? && !@old_hidden.nil?
        view.invalidate
      end
    end

    def install
      return if @command
      @command=UI::Command.new('SBG Stair Designer'){start}
      UI.menu('Extensions').add_item(@command)
    end
  end
end

require_relative 'stair_arrow_workflow'
