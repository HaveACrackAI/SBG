# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module EavesQuad
    extend self
    D='solid_building_group_build'
    def settings(p)
      values=MeasurementUnits.inputbox(['Include external eaves quad','Quad size (mm) — modelling allowance','Material description'],[p.fetch('include_eaves_quad',true) ? 'Yes' : 'No',p.fetch('eaves_quad_mm',18),p.fetch('eaves_quad_material','Painted external timber quad')],['Yes|No','',''],'SBG eaves quad', lengths: [1])
      return unless values
      size=Float(values[1]);raise 'Quad size must be 5–50mm' unless size.finite? && size.between?(5,50)
      {'include_eaves_quad'=>values[0]=='Yes','eaves_quad_mm'=>size,'eaves_quad_material'=>values[2]}
    end
    # Quarter-round section at the soffit underside, projecting away from the wall.
    def run(m,parent,p,points,outward)
      return unless p.fetch('include_eaves',true) && p.fetch('include_eaves_quad',true)
      radius=Float(p.fetch('eaves_quad_mm',18));raise 'Quad size must be 5–50mm' unless radius.finite? && radius.between?(5,50)
      name=p.fetch('eaves_quad_material','Painted external timber quad')
      mat=Catalogue.material(m,name,[235,235,230])
      section=[[0,0]]+(0..8).map{|i|angle=i*Math::PI/16;[radius*Math.cos(angle),-radius*Math.sin(angle)]}
      profiles=points.map{|x,y,z|section.map{|u,v|Geom::Point3d.new((x+u*outward[0]).mm,(y+u*outward[1]).mm,(z+v).mm)}}
      g=parent.entities.add_group;g.name="External eaves quad — #{radius}mm";g.layer=m.layers['SB_ROOF_EAVES_QUAD'] || m.layers.add('SB_ROOF_EAVES_QUAD')
      g.entities.add_face(profiles.first);g.entities.add_face(profiles.last)
      profiles.each_cons(2){|a,b|section.length.times{|i|j=(i+1)%section.length;g.entities.add_face(a[i],a[j],b[j],b[i])}}
      g.entities.grep(Sketchup::Face).each{|f|f.material=mat;f.back_material=mat}
      raise 'Invalid quad solid' unless g.manifold?
      g.set_attribute(D,'role','external_eaves_quad');g.set_attribute(D,'size_mm',radius);g.set_attribute(D,'material_name',name)
      g.set_attribute(D,'length_mm',points.each_cons(2).sum{|a,b|Math.sqrt(a.zip(b).sum{|x,y|(x-y)**2})})
      g
    end
  end
end
