# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  class DrawWallTool
    def initialize(profile,height,side,parameters: nil)
      @profile,@height,@side=profile,height,side
      @parameters=parameters
      @points=[]
      @input=Sketchup::InputPoint.new
      @orthogonal=true
    end
    def activate
      capture_trace_floor_context
      @wall_snap_points=Sketchup.active_model.entities.grep(Sketchup::Group).select do |wall|
        wall.get_attribute(Generators::DICTIONARY,'kind')=='wall' && !wall.hidden? && wall.layer.visible?
      end.flat_map{|wall|SegmentWalls.path(wall,:outer)+SegmentWalls.path(wall,:inner)}
      @wall_snap_points+=FreeDrawSetup.lower_facade_segments(Sketchup.active_model).flatten if defined?(FreeDrawSetup)
      Sketchup.status_text="SBG wall face: click the chosen Left/Right face, type length + Enter; blank Enter finishes. U: #{@orthogonal ? '90 degree lock ON' : 'FREE angle'}. Esc cancels."
      Sketchup.vcb_label="Wall length (#{MeasurementUnits.length_unit_label})"
    end
    def enableVCB?
      true
    end
    def onMouseMove(_flags,x,y,view)
      @input.pick(view,x,y)
      @raw=@input.valid? ? @input.position : nil
      @current=preview_snap(constrained_point(@raw),view)
      Sketchup.vcb_value=if @current && !@points.empty?
        "#{MeasurementUnits.format_length_mm(@points.last.distance(@current).to_mm)}"
      else
        ''
      end
      view.tooltip=@snap_guide ? (@snap_guide[0].distance(@snap_guide[1])<0.1.mm ? 'Wall corner' : 'Aligned with wall corner') : @input.tooltip
      view.invalidate
    end
    def onLButtonDown(flags,x,y,view)
      onMouseMove(flags,x,y,view)
      return unless @current
      return if !@points.empty? && @points.last.distance(@current)<0.1.mm
      stopped=false
      unless @points.empty?
        hit=first_wall_hit(@points.last,@current)
        if hit
          @current=hit
          stopped=true
        end
      end
      if @points.length>=3 && @points.first.distance(@current)<10.mm
        @points<<@points.first
        finish
      else
        @points<<@current.clone
        finish if stopped
      end
      view.invalidate
    end
    def onUserText(text,view)
      return finish if text.strip.empty?
      return if @points.empty? || !@current
      length=MeasurementUnits.parse_length_mm(text).mm
      raise ArgumentError,'Enter a positive wall length.' unless length.to_f.finite? && length>0
      vector=@current-@points.last
      return if vector.length<0.1.mm
      measured=@points.last.offset(vector,length)
      hit=first_wall_hit(@points.last,measured)
      @points<<(hit || measured)
      # Start the next segment at the measured end, not the old cursor point.
      @current=@points.last.clone
      @raw=@current.clone
      @snap_guide=nil
      Sketchup.vcb_value=''
      view.invalidate
      finish if hit
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end
    def constrained_point(point)
      return nil unless point
      return trace_floor_point(point) if @points.empty?
      point=Geom::Point3d.new(point.x,point.y,@points.first.z)
      return point unless @orthogonal
      origin=@points.last
      axis=@points.length>1 ? @points[-1]-@points[-2] : X_AXIS.clone
      axis.normalize!
      perpendicular=Geom::Vector3d.new(-axis.y,axis.x,0)
      delta=point-origin
      direction=delta.dot(axis).abs>=delta.dot(perpendicular).abs ? axis : perpendicular
      origin.offset(direction,delta.dot(direction))
    end
    def preview_snap(point,view)
      @snap_guide=nil
      return point unless point
      targets=(@points[0...-1]+Array(@wall_snap_points)).select{|target|(target.z-point.z).abs<0.1.mm}
      screen_distance=->(a,b){sa=view.screen_coords(a);sb=view.screen_coords(b);Math.hypot(sa.x-sb.x,sa.y-sb.y)}
      corners=targets.select{|target|constrained_point(target).distance(target)<0.1.mm}
      target=corners.min_by{|candidate|screen_distance.call(candidate,point)}
      if target && screen_distance.call(target,point)<=10
        @snap_guide=[target,target]
        return target.clone
      end
      return point unless @orthogonal && !@points.empty? && point.distance(@points.last)>0.1.mm
      origin=@points.last;direction=point-origin;direction.normalize!
      matches=targets.map do |candidate|
        projected=origin.offset(direction,(candidate-origin).dot(direction))
        [screen_distance.call(projected,point),candidate,projected]
      end
      match=matches.min_by(&:first)
      if match && match[0]<=10 && match[2].distance(origin)>0.1.mm
        @snap_guide=match[1,2]
        return match[2]
      end
      point
    end
    def capture_trace_floor_context
      model=Sketchup.active_model
      page=model.pages.selected_page
      @trace_level=nil
      @building_context=nil
      @trace_floor_specs=[]
      return unless defined?(TraceViewModes) && TraceViewModes.trace_scene?(page)
      @trace_level=SlabStage.active_level(model)
      @building_context=BuildingContext.current(model)
      @trace_floor_specs=SlabStage.display_records(model,@trace_level['id']).map(&:last)
    rescue ArgumentError
      @trace_level=nil
      @trace_floor_specs=[]
    end
    def trace_floor_point(point)
      return point unless @trace_level
      xy=[point.x.to_mm,point.y.to_mm]
      containing=@trace_floor_specs.select do |spec|
        outline=Array(spec['outline_mm'])
        outline.length>=3 && FloorOutline.contains?(outline,xy)
      end
      # A smaller footprint is the more specific local floor when reviewed
      # footprints overlap (for example, a step-down inside a larger outline).
      spec=containing.min_by{|item|polygon_area_mm2(Array(item['outline_mm']))}
      base_mm=spec ? spec['top_mm'].to_f : @trace_level['rl_mm'].to_f
      Geom::Point3d.new(point.x,point.y,base_mm.mm)
    end
    def polygon_area_mm2(points)
      points.each_index.sum do |index|
        a=points[index]
        b=points[(index+1)%points.length]
        a[0].to_f*b[1].to_f-b[0].to_f*a[1].to_f
      end.abs/2.0
    end
    def first_wall_hit(a,b)
      direction=b-a
      return nil if direction.length<0.1.mm
      candidates=[]
      Sketchup.active_model.entities.grep(Sketchup::Group).each do |wall|
        next unless wall.get_attribute(Generators::DICTIONARY,'kind')=='wall'
        paths=[SegmentWalls.path(wall,:outer),SegmentWalls.path(wall,:inner)]
        # When a new wing wall starts on an existing wall face, do not let
        # the opposite face of that same host segment truncate the new run.
        # Other segments of the same wall remain valid stops.
        segment_count=paths.map(&:length).min-1
        start_segments=(0...segment_count).select do |index|
          outer_distance=WallJunctions.point_segment_distance_mm(a,paths[0][index],paths[0][index+1])
          inner_distance=WallJunctions.point_segment_distance_mm(a,paths[1][index],paths[1][index+1])
          face_gap=[paths[0][index].distance(paths[1][index]),paths[0][index+1].distance(paths[1][index+1])].max.to_mm
          outer_distance<=2.0 || inner_distance<=2.0 || outer_distance+inner_distance<=face_gap+4.0
        end
        # Stop at a visible wall face, never at the hidden centreline. This
        # makes short returns and walls in front of another run predictable.
        paths.each do |path|
          next if (path.first.z-a.z).abs.to_mm>300.0
          path.each_cons(2).with_index do |(c,d),index|
            next if start_segments.include?(index)
            host=d-c
            cross=direction.x*host.y-direction.y*host.x
            next if cross.abs<1.0e-10
            delta=c-a
            t=(delta.x*host.y-delta.y*host.x)/cross
            u=(delta.x*direction.y-delta.y*direction.x)/cross
            next unless t>0.001 && t<=1.0001 && u.between?(-0.001,1.001)
            candidates<<[t,Geom::Point3d.new(a.x+t*direction.x,a.y+t*direction.y,a.z)]
          end
        end
      end
      candidates.min_by(&:first)&.last
    end
    def onKeyDown(key,repeat,_flags,view)
      if key==85 && repeat<=1
        @orthogonal=!@orthogonal
        @current=preview_snap(constrained_point(@raw),view)
        activate
        view.invalidate
      end
      false
    end
    # SketchUp dispatches typed measurements to onUserText, and a bare
    # Return to onReturn. Do not finish from onKeyDown: that consumes the
    # same Enter used to submit a length (and is unreliable in SU 2026).
    def onReturn(_view)
      finish
    end
    def onCancel(_reason,view)
      if @points.empty?
        Sketchup.active_model.select_tool(nil)
      else
        @points.pop
        @input=Sketchup::InputPoint.new
        @raw=@current=@points.last&.clone
        @snap_guide=nil
        Sketchup.vcb_value=''
        activate
        view.invalidate
      end
    end
    def draw(view)
      @input.draw(view) if @input.valid?
      if @points.empty? && @snap_guide && defined?(FreeDrawSetup) && Sketchup.active_model.pages.selected_page&.get_attribute(FreeDrawSetup::D,'free_draw')
        view.draw_points([@snap_guide[1]],10,2,'magenta')
      end
      preview=@points.dup
      preview<<@current if @current && !@points.empty?
      return if preview.length<2
      view.drawing_color='blue';view.line_width=2
      view.draw(GL_LINE_STRIP,preview)
      view.draw_points(@points,6,3,'blue') unless @points.empty?
      if @snap_guide
        view.drawing_color='magenta';view.line_stipple='-'
        view.draw(GL_LINES,@snap_guide) if @snap_guide[0].distance(@snap_guide[1])>0.1.mm
        view.line_stipple=''
        view.draw_points([@snap_guide[1]],10,2,'magenta')
      end
      a,b=preview[-2],preview[-1]
      return if a.distance(b)<0.1.mm
      direction=b-a;direction.normalize!
      normal=Geom::Vector3d.new(-direction.y,direction.x,0)
      normal.reverse! if @side=='Right'
      inward=normal.reverse
      thickness=@parameters ? @parameters.fetch('overall_thickness_mm').to_f.mm : Catalogue.walls.fetch(@profile)[:thickness]
      # The cursor line is the chosen wall face. The full wall grows to the
      # opposite side instead of straddling the click as a centreline.
      view.drawing_color='orange'
      view.draw(GL_LINES,[a,b])
      view.drawing_color='green'
      view.draw(GL_LINES,[a.offset(inward,thickness),b.offset(inward,thickness)])
      mid=Geom.linear_combination(0.5,a,0.5,b)
      view.draw_text(view.screen_coords(mid.offset(normal,200.mm)), 'CHOSEN FACE',color:'darkorange')
      view.draw_text(view.screen_coords(mid.offset(inward,thickness+200.mm)), 'OPPOSITE FACE',color:'darkgreen')
    end
    def centreline_points
      sign=@side=='Left' ? 1.0 : -1.0
      half=(@parameters ? @parameters.fetch('overall_thickness_mm').to_f.mm : Catalogue.walls.fetch(@profile)[:thickness])/2.0
      Generators.offset_path(@points,-sign*half)
    end
    def finish
      return if @points.length<2
      SolidBuildingGroupBuild.with_operation('SBG draw continuous wall') do |model|
        wall=Generators.create_wall(model,@profile,@height,@side,points:centreline_points,parameters:@parameters)
        BuildingContext.stamp(wall,@building_context) if defined?(BuildingContext)
        if @trace_level
          tag_name=TraceSetup.model_level_tag_name(@trace_level['id'])
          wall.layer=model.layers[tag_name] || model.layers.add(tag_name)
          wall.set_attribute(Generators::DICTIONARY,'external_envelope_level_id',@trace_level['id'])
        end
        WallJunctions.resolve(model) if defined?(WallJunctions)
        model.selection.clear;model.selection.add(wall)
      end
      reset_run
      activate
      Sketchup.active_model.active_view.invalidate
    end
    def reset_run
      @points=[]
      @input=Sketchup::InputPoint.new
      @raw=@current=nil
      @snap_guide=nil
      Sketchup.vcb_value=''
    end
    def self.start
      return WallLibrary.start if defined?(WallLibrary)
      choices=['Brick veneer - NSW']+(Catalogue.walls.keys-['Brick veneer - NSW'])
      input=MeasurementUnits.inputbox(['Wall profile','Height (mm)','Chosen face relative to drawing direction'],[choices.first,2700,'Right'],[choices.join('|'),'','Left|Right'],'SBG — Draw wall', lengths: [1])
      return unless input
      raise ArgumentError,'Wall height must be positive.' unless Float(input[1])>0
      Sketchup.active_model.select_tool(new(input[0],Float(input[1]),input[2]))
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end
    def self.install(menu = nil)
      return if @installed
      return unless menu
      SolidBuildingGroupBuild.add_menu_command(menu, 'Draw continuous wall', 'wall.svg') { start }
      @installed=true
    end
  end
end
