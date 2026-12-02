# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
module SolidBuildingGroupBuild
  module FenceRun
    extend self
    D='solid_building_group_build'
    def start(entry,rule)
      model=Sketchup.active_model
      raise 'Leave group editing before drawing a fence.' if model.active_path
      values=MeasurementUnits.inputbox(['Panel width (mm)','Panel height (mm)','Ground clearance (mm)'],[2400,1800,0],['','',''],'Colorbond fence run', lengths: [0,1,2])
      return unless values
      width,height,clearance=values.map { |v|Float(v) }
      raise 'Enter positive panel dimensions and nonnegative clearance.' unless [width,height,clearance].all?(&:finite?) && width>0 && height>0 && clearance>=0
      spec={'width'=>width,'height'=>height,'clearance'=>clearance,'path'=>entry[:path],'rule'=>rule || ComponentSettings.defaults('Fencing')}
      edges=model.selection.grep(Sketchup::Edge)
      if edges.any?
        build(model,spec,chain(edges))
      else
        model.select_tool(PathTool.new(spec))
      end
    rescue StandardError=>e
      UI.messagebox(e.message)
    end
    def chain(edges)
      vertices=edges.flat_map(&:vertices).uniq
      ends=vertices.select { |v|edges.count { |e|e.vertices.include?(v) }==1 }
      raise 'Select one connected, open boundary chain without branches.' unless ends.length==2 && vertices.all? { |v|edges.count { |e|e.vertices.include?(v) }<=2 }
      points=[]; left=edges.dup; vertex=ends.first
      points << vertex.position
      until left.empty?
        edge=left.find { |e|e.vertices.include?(vertex) }
        raise 'Boundary edges are disconnected.' unless edge
        vertex=(edge.vertices-[vertex]).first; points << vertex.position; left.delete(edge)
      end
      points.map { |p|[p.x.to_mm,p.y.to_mm,p.z.to_mm] }
    end
    def segments(path,width)
      raise 'Choose at least two fence points.' if path.length<2
      path.each_cons(2).flat_map do |a,b|
        length=Math.hypot(b[0]-a[0],b[1]-a[1])
        raise 'Fence points must be distinct.' if length<1
        count=(length/width).ceil
        Array.new(count) do |i|
          start=i*width; finish=[(i+1)*width,length].min
          [start,finish].map { |distance|t=distance/length;[a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t,a.fetch(2,0)+(b.fetch(2,0)-a.fetch(2,0))*t] }
        end
      end
    end
    def panel_transform(bounds,a,b,height,clearance)
      length=Math.hypot(b.x-a.x,b.y-a.y)
      raise 'Zero fence segment.' if length<0.001
      along=Geom::Vector3d.new((b.x-a.x)/bounds.width,(b.y-a.y)/bounds.width,(b.z-a.z)/bounds.width)
      # Keep local Z upright; shear the run axis to follow the ground slope.
      up=Geom::Vector3d.new(0,0,height.mm/bounds.depth)
      normal=Geom::Vector3d.new(-(b.y-a.y)/length,(b.x-a.x)/length,0)
      origin=a.offset(Z_AXIS,clearance.mm)
      Geom::Transformation.new([along.x,along.y,along.z,0,normal.x,normal.y,normal.z,0,up.x,up.y,up.z,0,origin.x,origin.y,origin.z,1])*Geom::Transformation.translation(Geom::Vector3d.new(-bounds.min.x,-bounds.min.y,-bounds.min.z))
    end
    def build(model,spec,path,existing=nil, operation: true)
      panels=segments(path,spec['width']).map { |a,b|[Geom::Point3d.new(*a.map(&:mm)),Geom::Point3d.new(*b.map(&:mm))] }
      model.start_operation('Create Colorbond fence run',true) if operation
      begin
        definition=model.definitions.load(spec['path'])
        bounds=definition.bounds
        raise 'Fence library panel has unexpected axes.' unless bounds.width>bounds.height && bounds.depth>bounds.height
        run=model.entities.add_group;run.name='SBG Colorbond Fence Run'
        panels.each { |a,b|run.entities.add_instance(definition,panel_transform(bounds,a,b,spec['height'],spec['clearance'])) }
        ComponentSettings.apply(model,run,spec['rule']) if operation
        run.set_attribute(D,'kind','fence_run');run.set_attribute(D,'fence_run_spec_json',spec.merge('points'=>path,'alignment'=>'Picked straight line').to_json)
        existing.erase! if existing && existing.valid?
        model.commit_operation if operation
        model.selection.clear;model.selection.add(run) if operation
        run
      rescue StandardError
        model.abort_operation if operation
        raise
      end
    end
    def edit(run)
      spec=JSON.parse(run.get_attribute(D,'fence_run_spec_json'))
      values=MeasurementUnits.inputbox(['Panel width (mm)','Panel height (mm)','Ground clearance (mm)'],[spec['width'],spec['height'],spec['clearance']],['','',''],'Edit Colorbond fence run', lengths: [0,1,2])
      return unless values
      width,height,clearance=values.map { |v|Float(v) }
      raise 'Enter positive panel dimensions and nonnegative clearance.' unless [width,height,clearance].all?(&:finite?) && width>0 && height>0 && clearance>=0
      spec.merge!('width'=>width,'height'=>height,'clearance'=>clearance)
      path=spec['points'].map { |x,y,z|p=Geom::Point3d.new(x.mm,y.mm,(z || 0).mm).transform(run.transformation);[p.x.to_mm,p.y.to_mm,p.z.to_mm] }
      build(Sketchup.active_model,spec,path,run)
    rescue StandardError=>e
      UI.messagebox(e.message)
    end
    class PathTool
      def initialize(spec)
        @spec=spec;@points=[];@input=Sketchup::InputPoint.new;@anchor=Sketchup::InputPoint.new
      end
      def activate
        Sketchup.status_text='Fence: click points; hold Shift to lock the inferred direction. Enter creates; Escape cancels.'
      end
      def onMouseMove(_flags,x,y,view)
        @anchor.valid? ? @input.pick(view,x,y,@anchor) : @input.pick(view,x,y)
        view.tooltip=@input.tooltip if @input.valid?
        view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        onMouseMove(_flags,x,y,view)
        if @input.valid?
          @points << @input.position.clone
          @anchor.copy!(@input)
          view.lock_inference if @shift_locked
          @shift_locked=false
        end
        view.invalidate
      end
      def draw(view)
        @input.draw(view) if @input.valid?
        view.drawing_color='cyan';view.line_width=view.inference_locked? ? 5 : 3
        view.draw(GL_LINE_STRIP,@points+[@input.position]) if @points.any? && @input.valid?
        view.draw_points(@points,7,1,'cyan') if @points.any?
      end
      def onKeyDown(key,_repeat,_flags,view)
        if key==CONSTRAIN_MODIFIER_KEY
          if @input.valid? && @anchor.valid? && @input.position.distance(@anchor.position)>0.001.mm && !@shift_locked
            view.lock_inference(@anchor,@input)
            @shift_locked=true
            view.invalidate
          end
          return
        end
        return unless key==13
        FenceRun.build(view.model,@spec,@points.map { |p|[p.x.to_mm,p.y.to_mm,p.z.to_mm] });view.model.select_tool(nil)
      rescue StandardError=>e
        UI.messagebox(e.message)
      end
      def onKeyUp(key,_repeat,_flags,view)
        return unless key==CONSTRAIN_MODIFIER_KEY && @shift_locked
        view.lock_inference
        @shift_locked=false
        view.invalidate
      end
      def deactivate(view)
        view.lock_inference if @shift_locked
        @shift_locked=false
      end
      def onCancel(_reason,view)
        view.model.select_tool(nil)
      end
    end
  end
end
