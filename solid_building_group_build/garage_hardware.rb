# frozen_string_literal: true
module SolidBuildingGroupBuild
  module GarageHardware
    extend self

    # Generic, editable coordination geometry, not a supplier installation
    # specification. X runs across the opening, Y into the garage, Z upward.
    def build(parent, model, spec, origin, across, inside, sill, width, height)
      raise ArgumentError, 'Garage door opening must exceed 800 mm.' if width < 800.mm || height < 800.mm
      tag = model.layers['SB_GARAGE_HARDWARE'] || model.layers.add('SB_GARAGE_HARDWARE')
      steel = Catalogue.material(model, 'SB Galvanised garage hardware', [155,160,165])
      motor = Catalogue.material(model, 'SB Garage motor housing', [65,68,72])
      origin = origin.offset(Z_AXIS, sill)
      transform = Geom::Transformation.axes(origin, across, inside, Z_AXIS)
      # Mirrored axes are intentional when the wall runs in the opposite sense.
      group = parent.entities.add_group
      group.name = 'SB Garage mechanism — generic coordination model'
      group.layer = tag
      group.transformation = transform
      group.set_attribute(Generators::DICTIONARY, 'role', 'garage_mechanism')
      group.set_attribute(Generators::DICTIONARY, 'supplier_verified', false)
      group.set_attribute(Generators::DICTIONARY, 'mechanism_version', 1)
      operation = spec.fetch('operation')
      if operation == 'garage_panel'
        radius = 250.mm
        y = 100.mm
        # Round rail centreline representation with a curved transition. Track
        # channel cross-sections and mounting brackets are still supplier-specific.
        [-65.mm, width + 65.mm].each do |x|
          route = [Geom::Point3d.new(x,y,0),Geom::Point3d.new(x,y,height-radius)]
          (1..8).each do |step|
            angle = Math::PI * step / 16
            route << Geom::Point3d.new(x,y+radius-radius*Math.cos(angle),height-radius+radius*Math.sin(angle))
          end
          route << Geom::Point3d.new(x,y+height+400.mm,height)
          route.each_cons(2).with_index { |(a,b),i| cylinder(group,tag,steel,"Track section #{i+1}",a,b,12.mm) }
          panel_count = [(height.to_mm / 500).ceil, 3].max
          (0..panel_count).each do |i|
            z = [i * height / panel_count, height - 25.mm].min
            cylinder(group,tag,steel,'Roller axle',[x-35.mm,y,z],[x+35.mm,y,z],7.mm)
            cylinder(group,tag,steel,'Track roller',[x-8.mm,y,z],[x+8.mm,y,z],22.mm)
          end
          box(group,tag,steel,'Rear track support',x-15.mm,y+height+300.mm,height,30.mm,40.mm,250.mm)
        end
        cylinder(group,tag,steel,'Torsion shaft',[-100.mm,100.mm,height+180.mm],[width+100.mm,100.mm,height+180.mm],15.mm)
        cylinder(group,tag,motor,'Torsion spring envelope',[width/2-250.mm,100.mm,height+180.mm],[width/2+250.mm,100.mm,height+180.mm],45.mm)
        if spec.fetch('garage_motorised',true)
          box(group,tag,steel,'Drive rail',width/2-20.mm,100.mm,height+280.mm,40.mm,height+650.mm,35.mm)
          box(group,tag,motor,'Ceiling motor housing',width/2-140.mm,height+500.mm,height+220.mm,280.mm,320.mm,140.mm)
        end
      elsif operation == 'garage_roller'
        barrel_z = height + 220.mm
        cylinder(group,tag,steel,'Roller barrel',[-60.mm,200.mm,barrel_z],[width+60.mm,200.mm,barrel_z],180.mm)
        [-70.mm,width+30.mm].each { |x| box(group,tag,steel,'Roller guide',x,30.mm,0,40.mm,60.mm,height) }
        if spec.fetch('garage_motorised',true)
          cylinder(group,tag,motor,'Side motor housing',[width+60.mm,200.mm,barrel_z],[width+220.mm,200.mm,barrel_z],110.mm)
        end
      elsif operation == 'garage_tilt'
        [-70.mm,width+70.mm].each do |x|
          cylinder(group,tag,steel,'Tilt pivot arm',[x,100.mm,height*0.3],[x,450.mm,height*0.7],18.mm)
          cylinder(group,tag,motor,'Tilt spring envelope',[x,160.mm,height*0.15],[x,400.mm,height*0.55],35.mm)
        end
      end
      group
    end

    def cylinder(parent, tag, material, name, a, b, radius)
      a = Geom::Point3d.new(a); b = Geom::Point3d.new(b)
      axis = b-a
      item = parent.entities.add_group
      item.name = name; item.layer = tag
      edges = item.entities.add_circle(a,axis,radius,16)
      face = item.entities.add_face(edges)
      face.reverse! if face.normal.dot(axis) < 0
      face.pushpull(axis.length)
      item.entities.grep(Sketchup::Face).each { |f| f.material=material; f.back_material=material }
      item
    end

    def box(parent, tag, material, name, x,y,z,w,d,h)
      item = parent.entities.add_group
      item.name=name; item.layer=tag
      face=item.entities.add_face([x,y,z],[x+w,y,z],[x+w,y+d,z],[x,y+d,z])
      face.reverse! if face.normal.z < 0
      face.pushpull(h)
      item.entities.grep(Sketchup::Face).each { |f| f.material=material; f.back_material=material }
      item
    end
  end
end
