# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'architectural_assets'
module SolidBuildingGroupBuild
 module ArchitecturalSiteAnalysis
  extend self
  A=ArchitecturalAssets
  D='solid_building_group_build'
  def polygon(points,color,width=0.3,fill=nil)
   e=Layout::Path.new(A.pt(*points[0]),A.pt(*points[1]));points.drop(2).each{|q|e.append_point(A.pt(*q))};e.close
   s=Layout::Style.new;s.stroked=true;s.stroke_width=width;s.stroke_color=color;s.solid_filled=!fill.nil?;s.fill_color=fill if fill;e.style=s;e
  end
  def profile(model)
   path=Sketchup.read_default('SBG Architectural Drawings','site_profile_'+Digest::SHA256.hexdigest(model.path.downcase)[0,16],'')
   return nil unless File.file?(path)
   data=JSON.parse(File.read(path));raise 'Site aerial asset missing.' unless File.file?(data.fetch('image_path'))
   data
  end
  def build(document,page,model,viewport)
   data=profile(model);return false unless data
   controls=data.fetch('model_controls_mm');world=data.fetch('mercator')
   raise 'Four site registration corners required.' unless controls.length==4 && world.length==4
   # Positive, non-reflected axes: garage frontage x=0; model x runs into the lot.
   span_x=controls[3][0]-controls[0][0];span_y=controls[1][1]-controls[0][1]
   raise 'Site profile requires rectangular model control axes.' unless span_x>0 && span_y>0
   corner=world[0];ux=world[3].zip(corner).map{|a,b|(a-b)/span_x};uy=world[1].zip(corner).map{|a,b|(a-b)/span_y}
   origin=[corner[0]-ux[0]*controls[0][0]-uy[0]*controls[0][1],corner[1]-ux[1]*controls[0][0]-uy[1]*controls[0][1]]
   raise 'Site registration is reflected.' unless ux[0]*uy[1]-ux[1]*uy[0]>0
   predicted=[origin[0]+ux[0]*controls[2][0]+uy[0]*controls[2][1],origin[1]+ux[1]*controls[2][0]+uy[1]*controls[2][1]]
   residual=Math.hypot(predicted[0]-world[2][0],predicted[1]-world[2][1])*Math.cos(data.fetch('latitude')*Math::PI/180)
   raise 'Site registration corner residual exceeds 0.2 m.' if residual>0.2
   x=355.0;y=40.0;w=222.0;h=w*data.fetch('image_size')[1]/data.fetch('image_size')[0]
   centre=data.fetch('map_centre_mercator');pixel=data.fetch('image_centre_pixel');resolution=data.fetch('mercator_metres_per_pixel');factor=w/data.fetch('image_size')[0]
   mapper=lambda do |point|
    east=origin[0]+ux[0]*point.x.to_mm+uy[0]*point.y.to_mm;north=origin[1]+ux[1]*point.x.to_mm+uy[1]*point.y.to_mm
    [x+(pixel[0]+(east-centre[0])/resolution)*factor,y+(pixel[1]-(north-centre[1])/resolution)*factor]
   end
   crop=data.fetch('crop_offset',[0,0]);full=data.fetch('full_image_size',data.fetch('image_size'))
   image=Layout::Image.new(data.fetch('image_path'),A.box(x-crop[0]*factor,y-crop[1]*factor,full[0]*factor,full[1]*factor))
   image.clip_mask=Layout::Rectangle.new(A.box(x,y,w,h))
   pieces=[A.text('SITE CONTEXT / PROPOSED DEVELOPMENT',x,29,w,8,11,true),image]
   pieces<<polygon(controls.map{|a,b|mapper.call(Geom::Point3d.new(a.mm,b.mm,0))},Sketchup::Color.new(110,131,87),0.7)
   roof_count=0
   model.entities.grep(Sketchup::Group).each do |group|
    roof=group.get_attribute(D,'gable_parameters_json')||group.get_attribute(D,'compound_parameters_json')
    driveway=group.name.match?(/driveway/i)
    next unless roof||driveway
    walk=lambda do |entities,tr,cover|
     entities.each do |entity|
      if entity.is_a?(Sketchup::Group)||entity.is_a?(Sketchup::ComponentInstance)
       walk.call(entity.definition.entities,tr*entity.transformation,cover||entity.layer.name=='SB_ROOF_COVERING')
      elsif entity.is_a?(Sketchup::Face) && entity.normal.transform(tr).z>0.5 && (cover||entity.layer.name=='SB_ROOFS'||driveway)
       points=entity.outer_loop.vertices.map{|vertex|mapper.call(vertex.position.transform(tr))}
       pieces<<polygon(points,Sketchup::Color.new(69,83,91),0.3,Sketchup::Color.new(218,225,226));roof_count+=1
      end
     end
    end
    walk.call(group.entities,group.transformation,false)
   end
   label=mapper.call(Geom::Point3d.new((controls.sum{|c|c[0]}/4.0).mm,(controls.sum{|c|c[1]}/4.0).mm,0));pieces<<A.text('PROPOSED HOUSE',label[0]-16,label[1]-3,40,6,7,true,Sketchup::Color.new(195,35,35))
   pieces<<A.text(data.fetch('lot_label')+'. Mapped parcel alignment; aerial indicative, not survey set-out.',x,y+h+2,w,8,7)
   pieces<<A.text(data.fetch('source')+'; captured '+data.fetch('capture_date')+'. Imagery capture date not established.',x,y+h+10,w,14,7)
   layer=document.layers.find{|l|l.name=='SBG Notes and Symbols'}
   group=Layout::Group.new(pieces);group.set_attribute('SBG','symbol','Site aerial with proposed house');document.add_entity(group,layer,page)
   # Derive true north from the mapped axes without changing the model's solar settings.
   angle=Math.atan2(-uy[0],ux[0]);nx=Math.sin(angle);ny=Math.cos(angle)
   a=viewport.model_to_paper_point(ORIGIN);b=viewport.model_to_paper_point(Geom::Point3d.new(nx*1000.mm,ny*1000.mm,0));paper_angle=Math.atan2(b.x-a.x,-(b.y-a.y))
   tip=[315+Math.sin(paper_angle)*17,47-Math.cos(paper_angle)*17]
   arrows=[A.line(315,47,*tip,0.6),A.text('N',tip[0]-2,tip[1]-6,8,6,10,true),A.text('TRUE NORTH / MAPPED PARCEL',275,69,70,7,7)]
   arrow=Layout::Group.new(arrows);document.add_entity(arrow,layer,page)
   solar(document,page,layer,data.fetch('latitude'),paper_angle)
   document.set_attribute('SBG','site_analysis_registration',JSON.generate({latitude:data['latitude'],longitude:data['longitude'],corner_residual_m:residual,basis:data['registration_basis'],source:data['source'],roof_faces:roof_count}))
   true
  end
  def solar(document,page,layer,latitude,angle)
   x=459.0;y=294.0;pieces=[];blue=Sketchup::Color.new(40,97,130);gold=Sketchup::Color.new(169,108,29);ink=Sketchup::Color.new(48,57,65)
   at=lambda{|az,r|a=az*Math::PI/180+angle;[x+r*Math.sin(a),y-r*Math.cos(a)]}
   sunrise=lambda do |declination|
    phi=latitude*Math::PI/180;delta=declination*Math::PI/180;h=-0.833*Math::PI/180
    Math.acos((Math.sin(delta)-Math.sin(phi)*Math.sin(h))/(Math.cos(phi)*Math.cos(h)))*180/Math::PI
   end
   pieces<<A.text('SEASONAL SUN / SITE ORIENTATION',355,247,222,8,11,true)
   pieces<<A.line(355,258,577,258,0.45,Sketchup::Color.new(168,168,160))
   [['WINTER',23.44,blue,29,Sketchup::Color.new(198,222,233)],['SUMMER',-23.44,gold,34,Sketchup::Color.new(242,222,175)]].each do |season,declination,color,r,fill|
    az=sunrise.call(declination);angles=(-az..az).step(2).to_a+[az]
    pieces<<polygon(angles.map{|a|at.call(a,r+2)}+angles.reverse.map{|a|at.call(a,r-2)},fill,0.1,fill)
    [az,-az].each{|bearing|tip=at.call(bearing,r);pieces<<A.line(*at.call(bearing,5),*tip,0.6,color)}
    pieces<<A.text("#{season}: #{format('%.1f',az)} degrees sunrise / #{format('%.1f',360-az)} sunset",355,season=='WINTER' ? 344 : 353,222,7,8,false,color)
   end
   (-180..180).step(10){|az|pieces<<A.line(*at.call(az,36),*at.call(az,az%30==0 ? 39 : 37),0.2,ink)}
   tip=at.call(0,43);pieces<<A.line(*at.call(0,5),*tip,0.8,ink);pieces<<A.text('N',tip[0]-2,tip[1]-6,8,6,10,true)
   pieces<<A.text('True-north bearings; flat horizon, refraction included. Seasonal direction bands, not a shadow assessment.',355,362,222,8,7)
   group=Layout::Group.new(pieces);group.set_attribute('SBG','symbol','Site seasonal solar dial');document.add_entity(group,layer,page)
  end
 end
end

