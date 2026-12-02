# frozen_string_literal: true
require_relative 'architectural_assets'
require_relative 'measurement_units'
require_relative 'architectural_site_analysis'
require_relative 'architectural_plan_annotations'
require 'tmpdir'
require 'digest'
module SolidBuildingGroupBuild
 module ArchitecturalAnnotations
 extend self
 A=ArchitecturalAssets
 D='solid_building_group_build'
 def add(document,page,e)
  document.add_entity(e,document.layers.find{|l|l.name=='SBG Notes and Symbols'},page);e
 end
 def txt(d,p,s,x,y,w=150,size=8,bold=false)
  add(d,p,A.text(s.to_s.empty? ? ' ' : s.to_s,x,y,w,8,size,bold))
 end
 def line(d,p,*args);add(d,p,A.line(*args));end
 def table(d,p,title,rows,x=20,y=24,width=128)
  pieces=[A.rect(x,y,width,8+rows.size*9+2,Sketchup::Color.new('white'),0.45),A.text(title,x+2,y+1,width-4,6,11,true)]
  rows.each_with_index do |(label,value),i|
   yy=y+9+i*9;shade=i.even? ? 238 : 255
   pieces<<A.rect(x+0.3,yy,width-0.6,9,Sketchup::Color.new(shade,shade,shade),0.1)
   pieces<<A.text(label,x+2,yy+1,width*0.63-4,7,9,i==rows.size-1)
   pieces<<A.text(value.to_s,x+width*0.63,yy+1,width*0.37-2,7,9,i==rows.size-1)
  end
  group=Layout::Group.new(pieces);group.set_attribute('SBG','site_calculation_panel',title)
  d.add_entity(group,d.layers.find{|l|l.name=='SBG Notes and Symbols'},p)
 end
 def area(points)
  return 0 if points.length<3
  points.each_with_index.sum{|a,i|b=points[(i+1)%points.length];a.x.to_mm*b.y.to_mm-b.x.to_mm*a.y.to_mm}.abs/2_000_000.0
 end
 def levels(model)
  datum=JSON.parse(model.get_attribute(D,'project_datum_json','{}'))['model_z_zero_rl_m']
  raise 'Project RL datum missing.' unless datum
  setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))
  (setup['levels']||[]).map{|l|[l['name'],l['rl_mm'].to_f,datum.to_f+l['rl_mm'].to_f/1000]}
 end
 def north(d,p,v,model,x=315,y=30)
  angle=model.shadow_info['NorthAngle'].to_f*Math::PI/180
  a=v.model_to_paper_point(ORIGIN);b=v.model_to_paper_point(Geom::Point3d.new(Math.sin(angle)*1000.mm,Math.cos(angle)*1000.mm,0))
  theta=Math.atan2(b.x-a.x,-(b.y-a.y));dx=Math.sin(theta)*15;dy=-Math.cos(theta)*15
  line(d,p,x,y+15,x+dx,y+15+dy,0.5)
  line(d,p,x+dx,y+15+dy,x+dx-3*Math.sin(theta+0.5),y+15+dy+3*Math.cos(theta+0.5),0.5)
  line(d,p,x+dx,y+15+dy,x+dx-3*Math.sin(theta-0.5),y+15+dy+3*Math.cos(theta-0.5),0.5)
  txt(d,p,'N',x+dx-2,y+dy+7,10,10,true)
  txt(d,p,'MODEL NORTH',x-20,y+34,45,7)
 end
 def scale_bar(d,p,scale,x=20,y=372)
  imperial=MeasurementUnits.imperial?
  unit_mm=imperial ? 304.8 : 1000.0
  ticks=imperial ? [0,5,10,20] : [0,1,2,5]
  width=ticks.last*unit_mm/scale/A::PAPER_FACTOR
  line(d,p,x,y,x+width,y,0.3)
  ticks.each{|value|xx=x+value*unit_mm/scale/A::PAPER_FACTOR;line(d,p,xx,y-2,xx,y+1,0.3);txt(d,p,value.to_s,xx-1,y+2,8,6)}
  txt(d,p,"#{imperial ? 'ft' : 'm'} | 1:#{scale}",x+width+5,y,70,7)
 end
 def planting(model)
  result=[];walk=lambda do |entities,transform|
   entities.each do |e|
    next unless e.is_a?(Sketchup::Group)||e.is_a?(Sketchup::ComponentInstance)
    world=transform*e.transformation
    name=e.is_a?(Sketchup::ComponentInstance) ? e.definition.name : e.name
    if e.is_a?(Sketchup::ComponentInstance) && (e.get_attribute(D,'component_category')=='Landscaping' || name.match?(/Lilly Pilly|Flax.lily|Kangaroo Grass|Palm|Tree/i))
     bounds=Geom::BoundingBox.new
     source=e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities
     source.each{|child|bounds.add(child.bounds) if child.respond_to?(:bounds)}
     result<<[name,bounds.center.transform(world)] unless bounds.empty?
    else
     walk.call(e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities,world)
    end
   end
  end
  walk.call(model.entities,Geom::Transformation.new);result
 end
 def level_references(model,walls)
  references=levels(model)
  datum=JSON.parse(model.get_attribute(D,'project_datum_json','{}'))['model_z_zero_rl_m'].to_f
  names=JSON.parse(model.get_attribute(D,'trace_setup_json','{}')).fetch('levels',[]).to_h{|level|[level['id'].to_s,level['name']]}
  walls.each do |wall|
   path=SegmentWalls.path(wall,:outer)
   top=path.first.z.to_mm+wall.get_attribute(D,'height_mm').to_f
   level=wall.get_attribute(D,'external_envelope_level_id').to_s
   references<<[(names[level]||level)+' ceiling',top,datum+top/1000]
  end
  floors=ZoneStage.floor_level_records(model)
  ArchitecturalGenerator.records(model,'zone_spec_json').each do |_,zone|
   next unless ZoneStage.inferred_type(zone['room_type'].to_s+' '+zone['name'].to_s)=='Garage'
   point=ZoneStage.polygon_centroid(zone['outline_mm'])
   floor=floors.select{|row|row[:level_id].to_s==zone['level_id'].to_s && row[:unit_id].to_s==zone['unit_id'].to_s && ZoneStage.point_inside?(row[:outline_mm],point)}
    .min_by{|row|FloorOutline.area(row[:outline_mm]).abs}
   next unless floor
   z=floor[:top_mm]
   next if references.any?{|reference|(reference[1]-z).abs<1}
   name=zone['name'].to_s.strip;name='Garage' if name.empty?
   references<<[name+' floor',z,datum+z/1000]
  end
  references.uniq{|name,z,_|[name.downcase,z.round]}
 end
 def level_annotations(d,p,v,model)
  walls=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'external_envelope_level_id') && g.get_attribute(D,'kind')=='wall' && g.get_attribute(D,'centreline_mm') && Generators.wall_parameters(g)['classification']=='external'}
  return if walls.empty?
  center=walls.first.bounds.center
  references=level_references(model,walls)
  previous_y=nil
  references.sort_by{|reference|reference[1]}.reverse.each do |name,z,rl|
   point=Geom::Point3d.new(center.x,center.y,z.mm);paper=v.model_to_paper_point(point)
   target_y=paper.y*25.4
   next unless (target_y/A::PAPER_FACTOR).between?(20,330)
   row_y=previous_y ? [target_y,previous_y+6].max : target_y
   previous_y=row_y
   label_y=row_y/A::PAPER_FACTOR
   text="#{name.upcase} RL #{MeasurementUnits.imperial?(model) ? MeasurementUnits.format_length_mm(rl*1000,model) : format('%.3f',rl)}"
   label=Layout::FormattedText.new(text,A.pt(112,label_y),Layout::FormattedText::ANCHOR_TYPE_CENTER_RIGHT)
   style=A.text(text,0,0,100,8,8).style;style.text_alignment=Layout::Style::ALIGN_RIGHT;label.style=style
   add(d,p,label)
   leader=Layout::Path.new(A.pt(115,label_y),A.pt(130,label_y));leader.append_point(A.pt(145,target_y/A::PAPER_FACTOR))
   leader.style=A.line(115,label_y,130,label_y,0.15).style;add(d,p,leader)
   group=Layout::Group.new([label,leader]);group.set_attribute('SBG','level_callout',name);group.set_attribute('SBG','level_mm',z)
  end
  # Reuse the approved short-span dimension text/leader spacing.
  references.sort_by{|reference|reference[1]}.uniq{|reference|reference[1].round}.each_cons(2) do |a,b|
   pa=Geom::Point3d.new(center.x,center.y,a[1].mm);pb=Geom::Point3d.new(center.x,center.y,b[1].mm)
   ArchitecturalDimensions.dimension(d,p,v,[pa,walls.first.persistent_id],[pb,walls.first.persistent_id],:y,A.mm(132),'Height between levels',A.mm(145))
  end
 end
 def section_heads(d,p,v,model)
  walls=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='wall' && g.get_attribute(D,'centreline_mm')}
  return if walls.empty?
  bounds=Geom::BoundingBox.new;walls.each{|g|bounds.add(g.bounds)}
  model.entities.grep(Sketchup::SectionPlane).select{|e|e.name.match?(/section_[AB]$/)}.each do |cut|
   plane=cut.get_plane;n=Geom::Vector3d.new(*plane.first(3));next if n.z.abs>0.1
   tangent=Geom::Vector3d.new(-n.y,n.x,0);center=bounds.center
   center=center.offset(n,-(n.x*center.x+n.y*center.y+plane[3])/n.length**2)
   if n.y.abs>0.99
    ends=[Geom::Point3d.new(bounds.min.x-6500.mm,center.y,center.z),Geom::Point3d.new(bounds.max.x+6500.mm,center.y,center.z)]
   elsif n.x.abs>0.99
    ends=[Geom::Point3d.new(center.x,bounds.min.y-6500.mm,center.z),Geom::Point3d.new(center.x,bounds.max.y+6500.mm,center.z)]
   else
    extent=[bounds.width,bounds.height].max/2+500.mm
    ends=[center.offset(tangent,-extent),center.offset(tangent,extent)]
   end
   ends=ends.map{|q|v.model_to_paper_point(q)}
   ends.each do |q|
    x=q.x*25.4/A::PAPER_FACTOR;y=q.y*25.4/A::PAPER_FACTOR;next unless x.between?(12,575)&&y.between?(15,325)
    parts=[add(d,p,A.circle(x-4,y-4,8)),txt(d,p,cut.name[-1],x-2,y-4,6,8,true),txt(d,p,'A009',x-6,y+5,18,7)]
    toward=v.model_to_paper_point(center.offset(n,1000.mm));origin=v.model_to_paper_point(center)
    dx=toward.x-origin.x;dy=toward.y-origin.y;length=Math.hypot(dx,dy);next if length<0.001
    dx=dx/length*9;dy=dy/length*9
    parts<<line(d,p,x,y,x+dx,y+dy,0.4)
    angle=Math.atan2(dy,dx)
    [-0.5,0.5].each{|a|parts<<line(d,p,x+dx,y+dy,x+dx-3*Math.cos(angle+a),y+dy-3*Math.sin(angle+a),0.4)}
    group=Layout::Group.new(parts);group.set_attribute('SBG','section_reference',cut.name);group.set_attribute('SBG','destination_sheet','A009')
   end
  end
 end
 def material_anchors(model,scene)
  found={}
  walk=lambda do |entities,transform,inherited|
   entities.each do |e|
    next if e.respond_to?(:hidden?) && e.hidden?
    next if e.respond_to?(:layer) && scene.layers.include?(e.layer)
    next if e.is_a?(Sketchup::Drawingelement) && !scene.get_drawingelement_visibility(e)
    if e.is_a?(Sketchup::Face)
     material=e.material||inherited;next unless material
     next if e.area<100.mm**2
     mesh=e.mesh(0);polygon=mesh.polygons.first
     next unless polygon
     vertices=polygon.map{|index|mesh.point_at(index.abs)}
     point=Geom::Point3d.new(*[0,1,2].map{|axis|vertices.sum{|q|q[axis]}/vertices.length}).transform(transform)
     key=material.display_name
     found[key] ||= [];found[key]<<[material,point,e.area]
     found[key]=found[key].sort_by{|r|-r[2]}.first(30)
    elsif e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
     children=e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities
     walk.call(children,transform*e.transformation,e.material||inherited)
    end
   end
  end
  walk.call(model.entities,Geom::Transformation.new,nil)
  section=scene.get_attribute(D,'scene_key').to_s.start_with?('section_')
  found.values.filter_map do |items|
   next items.first if section
   next unless finish_palette(model).include?(items.first[0])
   direction=scene.camera.direction
   items.find do |_,point,_|
    hit=model.raytest([point.offset(direction.reverse,100000.mm),direction],false)
    hit && hit[0].distance(point)<3.mm
   end
  end
 end
 def finish_palette(model)
  families=[/Austral|brick/i,/cladding.*weather|weather.*clad/i,/Stramit Corrugated.*\(0/i,/window frame/i,/garage.*finish/i,/rendered cladding/i,/Axent Trim/i,/SB Colorbond/i]
  families.filter_map{|pattern|model.materials.find{|m|m.display_name.match?(pattern)}}.uniq
 end
 def material_leaders(d,p,v,model,keyed=false)
  scene=model.pages.find{|s|s.get_attribute(D,'scene_key')==v.get_attribute('SBG','source_scene_key')};return unless scene
  candidates=material_anchors(model,scene).filter_map do |material,point,_|
   q=v.model_to_paper_point(point);x=q.x*25.4/A::PAPER_FACTOR;y=q.y*25.4/A::PAPER_FACTOR
   b=v.bounds
   next unless x.between?(b.upper_left.x*25.4/A::PAPER_FACTOR,b.lower_right.x*25.4/A::PAPER_FACTOR) && y.between?(b.upper_left.y*25.4/A::PAPER_FACTOR,b.lower_right.y*25.4/A::PAPER_FACTOR)
   section=scene.get_attribute(D,'scene_key').to_s.start_with?('section_')
   unless section
    direction=scene.camera.direction
    hit=model.raytest([point.offset(direction.reverse,100000.mm),direction],false)
    next unless hit && hit[0].distance(point)<3.mm
   end
   next unless section ? material.display_name.match?(/slab concrete|Floor LVL|sheet flooring|Stramit Corrugated|blanket|plasterboard/i) : finish_palette(model).include?(material)
   [material,x,y]
  end.sort_by{|r|r[2]}
  label_y=nil
  candidates.first(6).each_with_index do |(material,x,y),i|
   lx=[x-38,145].max;ly=[y-15,v.bounds.upper_left.y*25.4/A::PAPER_FACTOR+10+i*11].max
   ly=label_y ? [ly,label_y+10].max : ly;label_y=ly
   label=keyed ? 'F'+format('%02d',finish_palette(model).index(material).to_i+1) : material.display_name.upcase
   txt(d,p,label,lx,ly,90,7);line(d,p,lx+25,ly+7,x,y,0.15)
  end
 end
 def roof_eaves(d,p,v,roof,spec)
  wall=spec['finished_wall_footprint_mm']||spec['wall_footprint_mm'];perimeter=spec['perimeter_mm']
  return unless wall && perimeter
  wall_points=wall.map{|q|Geom::Point3d.new(*q.map(&:mm))}
  network=JSON.parse(roof.get_attribute(D,'roof_network_json','{}'))
  (network['eave']||[]).each do |edge|
   a,b=edge.map{|q|Geom::Point3d.new(*q.map(&:mm))};middle=Geom.linear_combination(0.5,a,0.5,b)
   hits=wall_points.each_with_index.map do |q,i|
    r=wall_points[(i+1)%wall_points.length];direction=r-q
    next if direction.length<1.mm
    t=((middle-q).dot(direction))/direction.length**2;t=[[t,0].max,1].min
    q.offset(direction,t*direction.length)
   end.compact
   face=hits.min_by{|q|q.distance(middle)};next unless face
   length=face.distance(middle).to_mm;next unless length.between?(50,1200)
   pp=v.model_to_paper_point(middle)
   axis=(middle.x-face.x).abs>(middle.y-face.y).abs ? :x : :y
   ArchitecturalDimensions.dimension(d,p,v,[face,roof.persistent_id],[middle,roof.persistent_id],axis,(axis==:x ? pp.y : pp.x)+6/25.4,'Measured eave: finished face to fascia')
   # Fall toward the generated eave, derived from the roof's actual perimeter.
   center=roof.bounds.center;start=Geom.linear_combination(0.45,center,0.55,middle)
   a2=v.model_to_paper_point(start);b2=v.model_to_paper_point(middle)
   x=a2.x*25.4/A::PAPER_FACTOR;y=a2.y*25.4/A::PAPER_FACTOR;dx=(b2.x-a2.x)*25.4/A::PAPER_FACTOR;dy=(b2.y-a2.y)*25.4/A::PAPER_FACTOR
   next if Math.hypot(dx,dy)<1
   factor=14/Math.hypot(dx,dy);dx*=factor;dy*=factor
   red=Sketchup::Color.new(200,35,35);add(d,p,A.line(x,y,x+dx,y+dy,0.4,red))
   angle=Math.atan2(dy,dx);[-0.4,0.4].each{|offset|add(d,p,A.line(x+dx,y+dy,x+dx-3*Math.cos(angle+offset),y+dy-3*Math.sin(angle+offset),0.4,red))}
  end
 end
 def site_operations(d,p)
  layer=d.layers.find{|l|l.name=='SBG Notes and Symbols'}
  [['REUSABLE',20,110],['RECYCLING',20,140],['RESIDUAL',20,170],['TEMP. TOILET',20,205]].each do |name,x,y|
   pieces=[A.rect(x,y,35,22,nil,0.4),A.text(name,x+2,y+7,60,10,8,true)]
   group=Layout::Group.new(pieces);group.set_attribute('SBG','symbol',name)
   group.set_attribute('SBG','placement_status','Set-out required')
   d.add_entity(group,layer,p)
  end
  txt(d,p,'Move each facility to the approved site position.',20,242,125,7)
 end
 def roof_sheet_lines(d,p,v,model)
  scene=model.pages.find{|page|page.get_attribute(D,'scene_key')=='roof_plan'}
  pieces=[]
  walk=lambda do |entities,transform,in_lines|
   entities.each do |entity|
    next if scene ? !scene.get_drawingelement_visibility(entity) : entity.hidden?
    next if scene && scene.layers.include?(entity.layer)
    if entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
     symbolic=entity.get_attribute('SBG','role')=='roof_plan_symbolic_lines'
     walk.call(entity.definition.entities,transform*entity.transformation,in_lines||symbolic)
    elsif in_lines && entity.is_a?(Sketchup::Edge)
     a=entity.start.position.transform(transform);b=entity.end.position.transform(transform)
     middle=Geom.linear_combination(0.5,a,0.5,b)
     origin=middle.offset(Z_AXIS,100000.mm);blocked=false
     100.times do
      hit=model.raytest([origin,Geom::Vector3d.new(0,0,-1)],false)
      break unless hit && hit[0].z>middle.z+3.mm
      visible=hit[1].all?{|part|scene ? (scene.get_drawingelement_visibility(part) && !scene.layers.include?(part.layer)) : !part.hidden?}
      if visible;blocked=true;break;end
      origin=hit[0].offset(Z_AXIS,-0.1.mm)
     end
     next if blocked
     aa=v.model_to_paper_point(a);bb=v.model_to_paper_point(b)
     pieces<<A.line(aa.x*25.4/A::PAPER_FACTOR,aa.y*25.4/A::PAPER_FACTOR,bb.x*25.4/A::PAPER_FACTOR,bb.y*25.4/A::PAPER_FACTOR,0.12,Sketchup::Color.new(175,175,175))
    end
   end
  end
  walk.call(model.entities,Geom::Transformation.new,false)
  model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='boxed_patio_roof'}.each do |roof|
   next if scene && !scene.get_drawingelement_visibility(roof)
   surfaces=[]
   collect=lambda do |entities,tr,cover|
    entities.each do |entity|
     if entity.is_a?(Sketchup::Group)||entity.is_a?(Sketchup::ComponentInstance)
      collect.call(entity.definition.entities,tr*entity.transformation,cover||entity.layer.name=='SB_ROOF_COVERING')
     elsif cover && entity.is_a?(Sketchup::Face) && entity.normal.transform(tr).z>0.5
      surfaces<<[entity.outer_loop.vertices.map{|vertex|vertex.position.transform(tr)},entity.normal.transform(tr)]
     end
    end
   end
   collect.call(roof.entities,roof.transformation,false)
   surfaces.each do |polygon,normal|
    along=Geom::Vector3d.new(-normal.x,-normal.y,0);next if along.length<0.00001;along.normalize!
    cross=Geom::Vector3d.new(-along.y,along.x,0);project=lambda{|point,axis|(point-ORIGIN).dot(axis)}
    lo,hi=polygon.map{|point|project.call(point,cross)}.minmax;step=150.mm;at=(lo/step).ceil*step
    while at<hi
     hits=[]
     polygon.each_with_index do |a,index|
      b=polygon[(index+1)%polygon.length];ca=project.call(a,cross);cb=project.call(b,cross)
      next unless (ca<=at&&at<cb)||(cb<=at&&at<ca)
      hits<<project.call(a,along)+(at-ca)*(project.call(b,along)-project.call(a,along))/(cb-ca)
     end
     hits.sort.each_slice(2) do |start,finish|
      next unless finish && finish-start>2.mm
      endpoints=[start,finish].map do |distance|
       q=ORIGIN.offset(along,distance).offset(cross,at);q.z=polygon.first.z-(normal.x*(q.x-polygon.first.x)+normal.y*(q.y-polygon.first.y))/normal.z
       v.model_to_paper_point(q)
      end
      aa,bb=endpoints;pieces<<A.line(aa.x*25.4/A::PAPER_FACTOR,aa.y*25.4/A::PAPER_FACTOR,bb.x*25.4/A::PAPER_FACTOR,bb.y*25.4/A::PAPER_FACTOR,0.12,Sketchup::Color.new(175,175,175))
     end
     at+=step
    end
   end
  end
  old=p.entities.select{|entity|entity.group && entity.group.get_attribute('SBG','roof_sheet_lines')}
  old.each{|entity|d.remove_entity(entity)}
  unless pieces.empty?
   group=Layout::Group.new(pieces);group.set_attribute('SBG','roof_sheet_lines',pieces.length);add(d,p,group)
  end
  p.set_attribute('SBG','roof_sheet_line_count',pieces.length)
  pieces.length
 end

 def decorate(d,p,model,number,denominator)
  views=p.entities.grep(Layout::SketchUpModel)
  scale_bar(d,p,denominator) if denominator.positive?
  case number
  when 'A001'
   ArchitecturalPlanAnnotations.site_offsets(d,p,views.first,model) if views.first
   job=JSON.parse(model.get_attribute(D,'job_info_json','{}'))
   external=[];internal=[]
   model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'external_envelope_level_id') && g.get_attribute(D,'kind')=='wall' && g.get_attribute(D,'centreline_mm') && Generators.wall_parameters(g)['classification']=='external'}.each do |g|
    level=g.get_attribute(D,'external_envelope_level_id');name=level=='ground-level' ? 'Ground floor' : 'First floor'
    external<<[name+' envelope',MeasurementUnits.imperial?(model) ? MeasurementUnits.format_area_m2(area(SegmentWalls.path(g,:outer)),model) : format('%.2f m2',area(SegmentWalls.path(g,:outer)))]
    internal<<[name+' internal face',MeasurementUnits.imperial?(model) ? MeasurementUnits.format_area_m2(area(SegmentWalls.path(g,:inner)),model) : format('%.2f m2',area(SegmentWalls.path(g,:inner)))]
   end
   outdoor=ArchitecturalGenerator.records(model,'zone_spec_json').filter_map do |_,zone|
    name=zone['room_type'].to_s;next unless name.match?(/patio|alfresco|balcony/i)
    points=(zone['outline_mm']||[]).map{|q|Geom::Point3d.new(q[0].mm,q[1].mm,(q[2]||0).mm)}
    [name,MeasurementUnits.imperial?(model) ? MeasurementUnits.format_area_m2(area(points),model) : format('%.2f m2',area(points))]
   end
   table(d,p,'GROSS BUILDING / OUTDOOR AREAS',external+outdoor,411,64,159)
   table(d,p,'GFA WORKSHEET — BASIS TO CONFIRM',internal+[['Parking deduction','To confirm'],['Upper stair deduction','To confirm'],['Qualifying GFA','Pending basis']],411,155,159)
   table(d,p,'WHOLE SITE / FSR WORKSHEET',[['Recorded site area',MeasurementUnits.imperial?(model) && !job.dig('site','site_area_m2').to_s.empty? ? MeasurementUnits.format_area_m2(job.dig('site','site_area_m2'),model) : job.dig('site','site_area_m2').to_s+' m2'],['Qualifying GFA','Pending basis'],['Whole-site FSR','Pending basis']],411,245,159)
   txt(d,p,'Measured envelopes and outdoor zones are model areas. Planning deductions and qualifying GFA require the project basis.',411,299,159,7)
   north(d,p,views.first,model) if views.first
  when 'A004'
   roof_sheet_lines(d,p,views.first,model)
   red=Sketchup::Color.new(200,35,35)
   model.entities.grep(Sketchup::Group).each do |roof|
    raw=roof.get_attribute(D,'gable_parameters_json')||roof.get_attribute(D,'compound_parameters_json');next unless raw
    spec=JSON.parse(raw);v=views.first;point=roof.bounds.center;ppt=v.model_to_paper_point(point)
    x=ppt.x*25.4/A::PAPER_FACTOR;y=ppt.y*25.4/A::PAPER_FACTOR;next unless x.between?(25,340)&&y.between?(35,325)
    roof_eaves(d,p,v,roof,spec)
    pitch=spec['pitch']||spec['pitch_degrees'];next unless pitch
    e=A.text("#{pitch} degrees",x+3,y-6,45,8,9,false,red);add(d,p,e)
    if spec.key?('slope_axis')
     axis=spec['slope_axis'].to_i;sign=spec['slope_sign'].to_f
     endpoint=point.clone;endpoint[axis]-=sign*1000.mm
     target=v.model_to_paper_point(endpoint);dx=target.x-ppt.x;dy=target.y-ppt.y;length=Math.hypot(dx,dy);next if length<0.001
     dx=dx/length*16;dy=dy/length*16
     add(d,p,A.line(x,y,x+dx,y+dy,0.4,red))
     angle=Math.atan2(dy,dx)
     [0.4,-0.4].each{|offset|add(d,p,A.line(x+dx,y+dy,x+dx-3*Math.cos(angle+offset),y+dy-3*Math.sin(angle+offset),0.4,red))}
    end
   end
  when 'A002','A003'
   section_heads(d,p,views.first,model) if views.first
   legend=Layout::Group.new(A.smoke_alarm_legend(20,319));legend.set_attribute('SBG','symbol','Smoke alarm legend');d.add_entity(legend,d.layers.find{|l|l.name=='SBG Notes and Symbols'},p)
   txt(d,p,MeasurementUnits.imperial?(model) ? 'DIMENSIONS IN FEET AND INCHES. Native set-out chains use the approved SBG dimension style.' : 'DIMENSIONS IN mm. Native set-out chains use the approved SBG dimension style.',20,333,540,8)
   txt(d,p,'AW — AWNING WINDOW. ASW — ALUMINIUM SLIDING WINDOW.',170,325,350,8)
  when 'A005','A006','A007','A008','A009'
   views.each{|v|level_annotations(d,p,v,model);material_leaders(d,p,v,model)}
  when 'A011'
   groups=planting(model).group_by(&:first)
   table(d,p,'PLANTING PALETTE',groups.map{|name,items|[name,items.length.to_s]},20,24,130)
   txt(d,p,'Placed model counts. Stock sizes / botanical selections to confirm.',20,100,130,7)
   if views.first
    north(d,p,views.first,model)
    groups.each_with_index do |(name,items),i|
     pt=views.first.model_to_paper_point(items.first[1]);x=pt.x*25.4/A::PAPER_FACTOR;y=pt.y*25.4/A::PAPER_FACTOR
     next unless x.between?(155,340)&&y.between?(110,325)
     lx=[x-65,20].max;ly=[y-15,120].max
     txt(d,p,name,lx,ly,70,8);line(d,p,lx+55,ly+8,x,y,0.2)
    end
   end
  when 'A012'
   return if ArchitecturalSiteAnalysis.build(d,p,model,views.first)
   north(d,p,views.first,model) if views.first
   txt(d,p,'SITE CONTEXT / PROPOSED DEVELOPMENT',355,29,220,11,true)
   txt(d,p,'Project aerial source and registration require confirmation.',355,45,220,8)
   txt(d,p,'SEASONAL SOLAR / ORIENTATION',355,204,220,11,true)
   txt(d,p,'Verified location and project north required before solar diagram generation.',355,220,220,8)
  when 'A013'
   north(d,p,views.first,model) if views.first
   site_operations(d,p)
   txt(d,p,'SITE OPERATIONS + WASTE',20,24,310,11,true)
   txt(d,p,'Separate reusable, recyclable and residual waste. Keep access clear.',20,40,310,8)
   txt(d,p,'Confirm bins, temporary toilet and control set-out before issue.',20,52,310,8)
  when 'A014','A015','A016'
   views.each_with_index do |v,i|
    scene=model.pages.find{|s|s.get_attribute(D,'scene_key')==v.get_attribute('SBG','source_scene_key')}
    time=scene.shadow_info['ShadowTime'].getutc
    txt(d,p,"#{time.strftime('%d %b %Y')}  -  #{time.strftime('%H:%M')} MODEL STUDY",22+i*186,318,178,8)
    north(d,p,v,model,165+i*186,38)
   end
  when 'A020'
   views.each{|v|material_leaders(d,p,v,model,true)}
   finish_palette(model).each_with_index do |mat,i|
    y=45+i*35
    add(d,p,A.rect(410,y,22,22,mat.color,0.2))
    if mat.texture
     name=Digest::SHA256.hexdigest([model.path,mat.name,mat.color.to_a].join('|'))[0,16]
     asset=File.join(Dir.tmpdir,'sbg-drawing-finish-'+name+'.png')
     raise 'Selected finish texture could not be exported.' unless mat.texture.write(asset,true)
     add(d,p,Layout::Image.new(asset,A.box(410,y,22,22)))
    end
    txt(d,p,"F#{format('%02d',i+1)}",438,y,35,10,true);txt(d,p,mat.display_name,438,y+9,135,8)
   end
   txt(d,p,'Actual model finishes; manufacturer selections require confirmation.',410,335,165,7)
  end
 end
 end
end
