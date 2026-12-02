# frozen_string_literal: true
require_relative 'roof_finish'
require_relative 'roof_plan_lines'
module SolidBuildingGroupBuild
  # Owner-directed costing assembly, not a structural or hydraulic design.
  module PatioCanopy
    extend self
    D='solid_building_group_build'
    STANDARD_NAME='SBG Boxed Patio Canopy'.freeze
    def stock(m,parent,name,type,w,depth,a,b,tag)
      part=StructuralTool.build(m,:beam,{'type'=>type,'width_mm'=>w,'depth_mm'=>depth},Geom::Point3d.new(a.map(&:mm)),Geom::Point3d.new(b.map(&:mm)))
      copy=parent.entities.add_instance(part.definition,part.transformation);copy.name=name
      part.attribute_dictionary(D).each_pair{|k,v|copy.set_attribute(D,k,v)}
      copy.layer=m.layers[tag] || m.layers.add(tag);part.erase!;copy
    end
    def blueboard_frame(m,parent,a,b,bottom,top,outward)
      g=parent.entities.add_group;g.name='SBG blueboard timber frame';g.layer=m.layers['SB_PATIO_FRAME'] || m.layers.add('SB_PATIO_FRAME')
      length=Math.hypot(b[0]-a[0],b[1]-a[1]);direction=[(b[0]-a[0])/length,(b[1]-a[1])/length]
      [bottom+22.5,top-22.5].each{|z|stock(m,g,'90x45 frame plate','Timber',90,45,a+[z],b+[z],'SB_PATIO_TIMBER')}
      n=[((length-45)/600).ceil,1].max
      (0..n).each do |i|
        dist=22.5+(length-45)*i/n;pt=[a[0]+direction[0]*dist,a[1]+direction[1]*dist]
        # Vertical members use 90 depth across the frame and 45 along it.
        sw=direction[0].abs>0.5 ? 45 : 90;sd=direction[0].abs>0.5 ? 90 : 45
        stock(m,g,'90x45 frame stud','Timber',sw,sd,pt+[bottom+45],pt+[top-45],'SB_PATIO_TIMBER')
      end
      mat=Catalogue.material(m,'SB Blueboard 7.5mm — render base',[160,190,210])
      # Use the existing solid folded-profile primitive for an untextured FC skin.
      # Skins are built together below so their external corners are mitred.
      g.set_attribute(D,'kind','blueboard_frame');g.set_attribute(D,'frame_spec_json',{'stud_mm'=>[90,45],'spacing_max_mm'=>600,'external_sheet_mm'=>7.5,'render_finish'=>'pending','scope'=>'Costing assembly; installation details require product review'}.to_json)
      g
    end
    def build(m,p)
      width=p.fetch('width_mm');depth=p.fetch('projection_mm');top=p.fetch('top_mm');base=p.fetch('base_mm')
      band=p.fetch('band_depth_mm',900);bottom=top-band;pitch=5.0;t=Math.tan(pitch.degrees);c=Math.cos(pitch.degrees)
      raise 'Canopy too small' unless width>900 && depth>800 && bottom>base+2100
      g=m.entities.add_group;g.name="SBG Unit #{p['unit']} patio canopy";g.layer=m.layers["Patio canopy - Unit #{p['unit']}"] || m.layers.add("Patio canopy - Unit #{p['unit']}")
      # Local X spans the front, local Y points from house to front.
      [175,width-175].each do |x|
        a=Geom::Point3d.new(x.mm,(depth-175).mm,base.mm);b=Geom::Point3d.new(x.mm,(depth-175).mm,bottom.mm)
        part=StructuralTool.build(m,:column,{'type'=>'Brick','width_mm'=>350,'depth_mm'=>350,'height_mm'=>bottom-base},a,b)
        copy=g.entities.add_instance(part.definition,part.transformation);copy.name='SBG 350x350 brick column'
        part.attribute_dictionary(D).each_pair{|k,v|copy.set_attribute(D,k,v)};copy.layer=part.layer;part.erase!
      end
      # Three blueboard-faced perimeter frames, no metal wall upturns.
      side=52.5;front=depth-52.5
      blueboard_frame(m,g,[side,45],[side,depth-105],bottom,top,[-1,0])
      blueboard_frame(m,g,[width-side,45],[width-side,depth-105],bottom,top,[1,0])
      blueboard_frame(m,g,[7.5,front],[width-7.5,front],bottom,top,[0,1])
      board=Catalogue.material(m,'SB Blueboard 7.5mm — render base',[160,190,210])
      # One-millimetre modelling clearance prevents coincident timber edges showing through.
      skins=[[[-1,0],[6.5,0],[6.5,depth-6.5],[-1,depth+1]],
             [[width+1,0],[width+1,depth+1],[width-6.5,depth-6.5],[width-6.5,0]],
             [[-1,depth+1],[6.5,depth-6.5],[width-6.5,depth-6.5],[width+1,depth+1]],
             [[7.5,0],[105,0],[105,7.5],[7.5,7.5]],
             [[width-105,0],[width-7.5,0],[width-7.5,7.5],[width-105,7.5]]]
      skins.each_with_index do |poly,i|
        skin=RoofFinish.folded(g,"SBG blueboard mitred surround #{i+1}",[bottom,top].map{|zv|poly.map{|x,y|[x,y,zv]}},board,'SB_PATIO_BLUEBOARD')
        skin.set_attribute(D,'scope','7.5mm blueboard render-base FC skin; mitred outside corners; render finish pending')
      end
      # Provisional LVL front bearer, supported by the two columns.
      stock(m,g,'190x90 LVL front bearer','LVL',90,190,[52.5,depth-330,bottom+95],[width-52.5,depth-330,bottom+95],'SB_PATIO_TIMBER')
      wood=Catalogue.material(m,'SB patio framing timber',[181,142,92])
      roofmat=RoofDetails.material_for(m,p,'roof','SB Colorbond Monument')
      blanket=Catalogue.material(m,'SB roof blanket',[180,185,180])
      y0=45.0;y1=depth-355.0
      # Low rafter underside bears on front bearer; rear rises at five degrees.
      low=bottom+190+190/c+50/c
      z=lambda{|y|low+(y1-y)*t}
      raise 'Roof exceeds blueboard surround' unless z.call(y0)<top-20
      stock(m,g,'190x45 rear LVL waling plate','LVL',45,190,[105,22.5,z.call(y0)-50/c-95],[width-105,22.5,z.call(y0)-50/c-95],'SB_PATIO_TIMBER')
      n=[((width-255)/600).ceil,1].max
      (0..n).each do |i|
        x=127.5+(width-255)*i/n
        GableRoof.plumb_member(g,'190x45 provisional LVL patio rafter',[x,y0,z.call(y0)-(50+95)/c],[x,y1-2,z.call(y1-2)-(50+95)/c],45,190,wood,'SB_PATIO_TIMBER')
      end
      n=[((y1-y0)/600).ceil,1].max
      (0..n).each do |i|
        y=y0+(y1-y0)*i/n
        stock(m,g,'Patio roof batten','Timber',70,35,[105,y,z.call(y)-(15+17.5)/c],[width-105,y,z.call(y)-(15+17.5)/c],'SB_PATIO_TIMBER')
      end
      poly=[[105,y0],[width-105,y0],[width-105,y1+50],[105,y1+50]]
      EavesRidge.sheet(g,'SBG patio Colorbond roof — 5 degrees to front',poly.map{|x,y|[x,y,z.call(y)]},5,roofmat,'SB_ROOF_COVERING')
      EavesRidge.sheet(g,'SBG patio roof blanket',poly.map{|x,y|[x,y,z.call(y)-5/c]},10,blanket,'SB_ROOF_BLANKET')
      # Front box gutter: 250x100 placeholder for costing, not sized hydraulically.
      gy=y1;gz=low-25
      section=[[gy,gz],[gy,gz-100],[gy+250,gz-100],[gy+250,gz],[gy+249,gz],[gy+249,gz-99],[gy+1,gz-99],[gy+1,gz]]
      RoofFinish.folded(g,'SBG front box gutter — provisional 250x100', [105,width-105].map{|x|section.map{|y,zv|[x,y,zv]}},roofmat,'SB_PATIO_BOX_GUTTER')
      fc=Catalogue.material(m,'SB Gyprock Aquachek — painted white',[235,235,230])
      lining=EavesRidge.sheet(g,'SBG patio Aquachek soffit — provisional 10mm',[[0,0,bottom-2],[width,0,bottom-2],[width,depth,bottom-2],[0,depth,bottom-2]],10,fc,'SB_ROOF_EAVES')
      origin=p.fetch('origin_mm').map(&:mm);x=p.fetch('x_axis');y=p.fetch('y_axis')
      g.transformation=Geom::Transformation.axes(Geom::Point3d.new(origin),Geom::Vector3d.new(x),Geom::Vector3d.new(y),Z_AXIS)
      g.set_attribute(D,'kind','patio_canopy');g.set_attribute(D,'assembly_standard',STANDARD_NAME);g.set_attribute(D,'canopy_spec_json',p.merge('pitch'=>5,'column_mm'=>350,'blueboard_mm'=>7.5,'box_gutter_mm'=>[250,100],'scope'=>'Owner-directed presentation/costing. Members, column support, wall anchors, gutter outlets/overflow and hydraulic capacity require engineering.').to_json)
      RoofPlanLines.build(m,g,{'slope_axis'=>1})
      g
    end
  end
end
