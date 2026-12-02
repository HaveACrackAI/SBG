# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
module SolidBuildingGroupBuild
  module Driveway
    extend self
    D='solid_building_group_build'

    def height(spec,x,y)
      a=spec.fetch('garage_point_mm');b=spec.fetch('road_point_mm')
      dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
      raise ArgumentError,'Garage and road control points must be separate.' if den<100
      spec.fetch('garage_z_mm')+(spec.fetch('road_z_mm')-spec.fetch('garage_z_mm'))*((x-a[0])*dx+(y-a[1])*dy)/den
    end

    def settings(model,spec)
      datum=ZoneStage.project_zero_rl(model)
      raise ArgumentError,'Register the project survey RL datum before creating a driveway.' unless datum
      v=MeasurementUnits.inputbox(['Garage finished RL (m)','Road / crossover finished RL (m)','Concrete thickness (mm)','Finish'],[datum+spec['garage_z_mm']/1000.0,spec['road_z_mm'] && datum+spec['road_z_mm']/1000.0,spec.fetch('thickness_mm',100),spec.fetch('finish','Plain concrete')],['','','','Plain concrete|Exposed aggregate'],'SBG Driveway levels', lengths: [2], metres: [0,1])
      return unless v
      garage,road,thickness=v.first(3).map { |value|Float(value) }
      raise ArgumentError,'Enter finite RLs and positive concrete thickness.' unless [garage,road,thickness].all?(&:finite?) && thickness>0 && thickness<=500
      spec.merge('garage_z_mm'=>(garage-datum)*1000,'road_z_mm'=>(road-datum)*1000,'thickness_mm'=>thickness,'finish'=>v[3])
    end

    def build(model,spec,old=nil)
      points=FloorOutline.validate(spec.fetch('outline_mm'))
      thickness=Float(spec.fetch('thickness_mm'))
      raise ArgumentError,'Invalid driveway thickness.' unless thickness.finite? && thickness>0 && thickness<=500
      a=spec.fetch('garage_point_mm');b=spec.fetch('road_point_mm')
      run=Math.hypot(b[0]-a[0],b[1]-a[1]);raise ArgumentError,'Driveway level controls must be separate.' if run<10
      gradient=(spec.fetch('road_z_mm')-spec.fetch('garage_z_mm'))/run
      group=model.entities.add_group;group.name='SBG Driveway';group.layer=TagStandard.ensure_tag(model,'SB_LANDSCAP_DRIVEWAY')
      face=group.entities.add_face(points.map { |x,y|[x.mm,y.mm,height(spec,x,y).mm] })
      raise ArgumentError,'Could not create the graded driveway face.' unless face
      face.reverse! if face.normal.z<0
      face.pushpull(-thickness.mm)
      raise ArgumentError,'Driveway did not form a solid.' unless group.manifold?
      rgb=spec['finish']=='Exposed aggregate' ? [157,149,136] : [177,177,171]
      mat=Catalogue.material(model,'SB Driveway '+spec.fetch('finish'),rgb)
      group.entities.grep(Sketchup::Face).each { |f|f.material=f.back_material=mat }
      group.set_attribute(D,'kind','driveway');group.set_attribute(D,'driveway_spec_json',spec.merge('outline_mm'=>points,'gradient_percent'=>gradient*100).to_json)
      group.set_attribute(D,'concrete_volume_m3',group.volume.to_f*(25.4**3)/1_000_000_000.0)
      model.pages.each do |page|
        key=page.get_attribute(D,'scene_key').to_s
        visible=TraceViewModes.presentation_scene?(page) || %w[site_plan landscape_plan site_analysis site_management].include?(key) || key.start_with?('elevation_','shadow_')
        page.set_drawingelement_visibility(group,old ? page.get_drawingelement_visibility(old) : visible)
      end
      page=model.pages.selected_page
      key=page&.get_attribute(D,'scene_key').to_s
      group.hidden=!(TraceViewModes.presentation_scene?(page) ? TraceViewModes.presentation_mode(model)=='both' : %w[site_plan landscape_plan site_analysis site_management].include?(key) || key.start_with?('elevation_','shadow_'))
      model.entities.erase_entities(old) if old
      group
    end

    def create(model,spec,old=nil)
      a=spec.fetch('garage_point_mm');b=spec.fetch('road_point_mm');run=Math.hypot(b[0]-a[0],b[1]-a[1])
      raise ArgumentError,'Choose different garage and crossover points.' if run<10
      grade=(spec['road_z_mm']-spec['garage_z_mm'])/run*100
      return unless UI.messagebox(format('Driveway grade: %.2f%%. Create this graded slab?',grade),MB_OKCANCEL)==IDOK
      SolidBuildingGroupBuild.with_operation('SBG Driveway') { |m|build(m,spec,old) }
    end

    def edit(group)
      spec=JSON.parse(group.get_attribute(D,'driveway_spec_json'))
      action=UI.inputbox(['Action'],['Edit levels and finish'],['Edit levels and finish|Redraw boundary'],'SBG Driveway edit');return unless action
      if action.first=='Redraw boundary'
        Sketchup.active_model.select_tool(Draw.new(spec,group))
      else
        revised=settings(Sketchup.active_model,spec)
        create(Sketchup.active_model,revised,group) if revised
      end
    rescue ArgumentError,JSON::ParserError=>e
      UI.messagebox(e.message)
    end

    def start
      Sketchup.active_model.select_tool(Draw.new)
    end

    class Draw
      def initialize(spec=nil,old=nil);@spec=spec;@old=old;@points=[];@ip=Sketchup::InputPoint.new;@stage=:outline;end
      def activate;Sketchup.status_text="Driveway: click garage start, then boundary corners. Aim and type a length (#{MeasurementUnits.length_unit_label}). Enter closes; next click picks road level.";Sketchup.vcb_label="Length (#{MeasurementUnits.length_unit_label})";end
      def aligned_point(point)
        @aligned=false
        return point if @points.empty? || @stage!=:outline
        a=@points.last
        v=Geom::Vector3d.new(point.x-a.x,point.y-a.y,0)
        return point if v.length<0.001
        axis=@points.length>1 ? Geom::Vector3d.new(a.x-@points[-2].x,a.y-@points[-2].y,0).normalize : X_AXIS
        axes=[axis,Geom::Vector3d.new(-axis.y,axis.x,0)]
        best=axes.max_by { |u|v.dot(u).abs }
        distance=v.dot(best)
        # A small inference band snaps straight/90-degree runs; outside it is free.
        if distance.abs/v.length>Math.cos(2*Math::PI/180)
          @aligned=true
          return a.offset(best,distance)
        end
        Geom::Point3d.new(point.x,point.y,a.z)
      end
      def onMouseMove(flags,x,y,view)
        @ip.pick(view,x,y);@cursor=aligned_point(@ip.position) if @ip.valid?
        if @points.any? && @cursor && @stage==:outline
          Sketchup.vcb_value=MeasurementUnits.format_length_mm(Math.hypot(@cursor.x-@points.last.x,@cursor.y-@points.last.y).to_mm)
          Sketchup.status_text=@aligned ? 'Driveway: green = straight / 90-degree alignment. Click or type length; Escape steps back.' : 'Driveway: orange = free angle. Click or type length; Escape steps back.'
        end
        view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        @ip.pick(view,x,y);return unless @ip.valid?
        p=aligned_point(@ip.position)
        if @stage==:road
          finish(p,view)
        elsif @points.length>=3 && Math.hypot(p.x-@points.first.x,p.y-@points.first.y).to_mm<10
          close(view)
        else
          @points<<p
        end
        view.invalidate
      end
      def onUserText(text,view)
        return close(view) if text.strip.empty?
        return unless @stage==:outline && @points.any? && @cursor
        value=text.strip;length=MeasurementUnits.parse_length_mm(value).mm
        raise ArgumentError,'Enter a positive line length.' unless length && length>0
        vector=Geom::Vector3d.new(@cursor.x-@points.last.x,@cursor.y-@points.last.y,0)
        raise ArgumentError,'Aim along the desired line before typing its length.' if vector.length<0.001
        @points<<@points.last.offset(vector,length);view.invalidate
      rescue ArgumentError=>e;UI.messagebox(e.message);end
      def onKeyDown(key,repeat,flags,view);close(view) if key==13 && @stage==:outline;end
      def close(view)
        return if @points.size<3
        FloorOutline.validate(@points.map { |p|[p.x.to_mm,p.y.to_mm] })
        @stage=:road;Sketchup.status_text='Driveway: click the kerb / crossover point to suggest its RL; confirm or enter the finished level.';view.invalidate
      rescue ArgumentError=>e;UI.messagebox(e.message);end
      def finish(road,view)
        return if @finishing
        @finishing=true
        m=Sketchup.active_model;garage=@points.first
        floors=ZoneStage.floor_level_records(m).select { |f|ZoneStage.point_inside?(f[:outline_mm],[garage.x.to_mm,garage.y.to_mm]) }
        suggested=floors.min_by { |f|(f[:top_mm]-garage.z.to_mm).abs }
        garage_z=@spec ? @spec['garage_z_mm'] : (suggested ? suggested[:top_mm] : garage.z.to_mm)
        road_z=nil
        begin
          road_z=GardenBed.ground_point(road.x.to_mm,road.y.to_mm,GardenBed.terrain_faces(m)).z.to_mm
        rescue ArgumentError
          # No coverage at the crossover: leave its RL blank for explicit input.
        end
        spec=(@spec || {}).merge('outline_mm'=>@points.map { |p|[p.x.to_mm,p.y.to_mm] },'garage_point_mm'=>[garage.x.to_mm,garage.y.to_mm],'road_point_mm'=>[road.x.to_mm,road.y.to_mm],'garage_z_mm'=>garage_z,'road_z_mm'=>road_z)
        UI.start_timer(0.1,false) do
          next unless Sketchup.active_model==m && (!@old || @old.valid?)
          m.select_tool(nil)
          begin
            revised=Driveway.settings(m,spec)
            Driveway.create(m,revised,@old) if revised
          rescue ArgumentError=>e;UI.messagebox(e.message);end
        end
      end
      def draw(view)
        @ip.draw(view) if @ip.valid?
        pts=@points.dup;pts<<@cursor if @cursor && @stage==:outline
        if pts.size>1
          screen=pts.map { |p|s=view.screen_coords(p);Geom::Point3d.new(s.x,s.y,0) }
          view.drawing_color='white';view.line_width=6;view.draw2d(GL_LINE_STRIP,screen)
          view.drawing_color='orange';view.line_width=3;view.draw2d(GL_LINE_STRIP,screen)
          view.drawing_color=@aligned ? 'forestgreen' : 'orange';view.line_width=4;view.draw2d(GL_LINES,screen.last(2)) if @stage==:outline
          view.draw2d(GL_LINE_LOOP,screen) if @stage==:road
        end
      end
      def onCancel(reason,view)
        return if reason==2
        if @stage==:road
          @stage=:outline;@finishing=false
          Sketchup.status_text='Driveway: back to boundary drawing. Escape removes the last corner.'
        elsif @points.any?
          @points.pop;@cursor=nil;@aligned=false
          Sketchup.vcb_value='';Sketchup.status_text='Driveway: last corner removed. Continue drawing; Escape steps back.'
        else
          Sketchup.active_model.select_tool(nil)
        end
        view.invalidate
      end
    end
  end
end
