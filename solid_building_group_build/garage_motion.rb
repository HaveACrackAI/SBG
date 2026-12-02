# frozen_string_literal: true
module SolidBuildingGroupBuild
  # Discrete closed/open coordination poses. These preserve the user's closed
  # leaf exactly; they are not manufacturer-specific mechanism simulations.
  module GarageMotion
    extend self
    def toggle(model,door)
      d=Generators::DICTIONARY
      spec=JSON.parse(door.get_attribute(d,'door_spec_json','{}'))
      body=Generators.assembly_body(door)
      operation=spec.fetch('operation')
      raise ArgumentError,'Not a supported garage door.' unless %w[garage_roller garage_panel garage_tilt].include?(operation)
      leaf=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='door_leaf'}
      hardware=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='door_hardware'}
      mechanism=hardware && hardware.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='garage_mechanism'}
      raise ArgumentError,'Garage leaf or mechanism reference is missing.' unless leaf && mechanism
      opened=door.get_attribute(d,'interaction_open',false)
      if opened
        leaf.hidden=door.get_attribute(d,'garage_closed_hidden',false)
        leaf.transformation=Geom::Transformation.new(door.get_attribute(d,'garage_closed_transform'))
        poses=body.entities.grep(Sketchup::Group).select{|g|g.get_attribute(d,'role')=='garage_open_pose'}
        poses.each{|g|g.hidden=true}
        mechanism.entities.grep(Sketchup::Group).each{|g|g.hidden=g.get_attribute(d,'closed_hidden',false) if g.get_attribute(d,'motion_visibility')}
      else
        door.set_attribute(d,'garage_closed_hidden',leaf.hidden?)
        door.set_attribute(d,'garage_closed_transform',leaf.transformation.to_a)
        width=spec.fetch('width_mm').to_f.mm; height=spec.fetch('height_mm').to_f.mm
        frame=spec.fetch('frame_width_mm',50).to_f.mm
        basis=hardware.transformation*mechanism.transformation
        if operation=='garage_tilt'
          pivot=Geom::Point3d.new(width/2,0,height-frame).transform(basis)
          axis=basis.xaxis
          angle=basis.xaxis.cross(basis.yaxis).z>0 ? 90.degrees : -90.degrees
          leaf.transformation=Geom::Transformation.rotation(pivot,axis,angle)*leaf.transformation
        else
          pose=body.entities.grep(Sketchup::Group).find{|g|g.get_attribute(d,'role')=='garage_open_pose'}
          pose ||= build_pose(model,body,leaf,basis,operation,width,height,frame)
          leaf.hidden=true;pose.hidden=false
          if operation=='garage_panel'
            mechanism.entities.grep(Sketchup::Group).select{|g|['Roller axle','Track roller'].include?(g.name)}.each do |g|
              g.set_attribute(d,'closed_hidden',g.hidden?);g.set_attribute(d,'motion_visibility',true);g.hidden=true
            end
          end
        end
      end
      door.set_attribute(d,'interaction_open',!opened)
      door.set_attribute(d,'garage_motion_scope','Generic open/closed poses, not continuous or supplier-certified motion')
      !opened
    end

    def build_pose(model,door,leaf,basis,operation,width,height,frame)
      d=Generators::DICTIONARY
      pose=door.entities.add_group
      pose.name=operation=='garage_roller' ? 'SB Roller curtain — wound position' : 'SB Panel lift — overhead position'
      pose.layer=leaf.layer;pose.transformation=basis
      pose.set_attribute(d,'role','garage_open_pose')
      faces=[]
      walk=lambda{|entities|entities.each{|e|faces<<e if e.is_a?(Sketchup::Face);walk.call(e.entities) if e.is_a?(Sketchup::Group)}}
      walk.call(leaf.entities)
      material=faces.select(&:material).max_by(&:area)&.material || Catalogue.material(model,'SB Garage silver finish',[180,185,190])
      if operation=='garage_roller'
        # A wound annulus around the existing barrel. The occupied section is
        # based on a 6 mm effective curtain thickness for this generic pose.
        inner=180.mm; outer=Math.sqrt(inner**2+(height-2*frame)*6.mm/Math::PI)
        start=Geom::Point3d.new(frame,200.mm,height+220.mm)
        ring=lambda{|x,r,i|angle=2*Math::PI*i/48;Geom::Point3d.new(x,start.y+r*Math.cos(angle),start.z+r*Math.sin(angle))}
        48.times do |i|
          a=ring.call(frame,outer,i);b=ring.call(frame,outer,i+1)
          c=ring.call(frame,inner,i);e=ring.call(frame,inner,i+1)
          v=Geom::Vector3d.new(width-2*frame,0,0)
          [[a,b,b+v,a+v],[c,c+v,e+v,e],[a,c,e,b],[a+v,b+v,e+v,c+v]].each{|vertices|pose.entities.add_face(vertices)}
        end
        pose.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      else
        count=[(height.to_mm/500).ceil,3].max
        span=(height-2*frame)/count
        count.times do |i|
          panel=GarageHardware.box(pose,pose.layer,material,"Raised section #{i+1}",frame,350.mm+i*span,height-40.mm,width-2*frame,span-2.mm,40.mm)
          panel.set_attribute(d,'role','raised_garage_section')
        end
        steel=Catalogue.material(model,'SB Galvanised garage hardware',[155,160,165])
        [ -65.mm,width+65.mm ].each do |x|
          (0..count).each{|i|GarageHardware.cylinder(pose,pose.layer,steel,'Raised track roller',[x-8.mm,350.mm+i*span,height],[x+8.mm,350.mm+i*span,height],22.mm)}
        end
      end
      pose
    end
  end
end
