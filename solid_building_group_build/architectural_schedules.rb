# frozen_string_literal: true
require_relative 'architectural_assets'
require_relative 'measurement_units'
module SolidBuildingGroupBuild
 module ArchitecturalSchedules
 extend self
 A=ArchitecturalAssets
 def add(e);@d.add_entity(e,@l,@p);e;end
 def txt(s,x,y,w=100,h=7,size=8,bold=false);add(A.text(s,x,y,w,h,size,bold));end
 def dim(x,y,x2,y2,offset,vertical=false)
  e=Layout::LinearDimension.new(A.pt(x,y),A.pt(x2,y2),offset/25.4,vertical ? Layout::LinearDimension::DIMENSION_LINE_VERTICAL : Layout::LinearDimension::DIMENSION_LINE_HORIZONTAL)
  e.style=SolidBuildingGroupBuild::AnnotationStandard.dimension_style;e.auto_scale=false;e.scale=0.01;add(e)
  if vertical
   e.start_extent_point=A.pt(x+offset,y);e.end_extent_point=A.pt(x2+offset,y2)
  else
   e.start_extent_point=A.pt(x,y+offset);e.end_extent_point=A.pt(x2,y2+offset)
  end
 end
 def edges(es,t,arr)
  es.each do |e|
   if e.is_a?(Sketchup::Edge)
    arr<<[e.start.position.transform(t),e.end.position.transform(t)] unless e.hidden?
   elsif e.is_a?(Sketchup::Group)
    edges(e.entities,t*e.transformation,arr) unless e.hidden?
   elsif e.is_a?(Sketchup::ComponentInstance)
    edges(e.definition.entities,t*e.transformation,arr) unless e.hidden?
   end
  end
 end
 def size_text(value)
  MeasurementUnits.imperial?(@model) ? MeasurementUnits.format_length_mm(value,@model) : value.round
 end
 def opening(g,s,cx,base,window=true)
  subs=g.entities.grep(Sketchup::Group).select{|q|q.name.match?(window ? /Window frame|Window sash/ : /frame|jamb|leaf|panel|glass/i)}
  arr=[];subs.each{|q|edges(q.entities,q.transformation,arr)}
  raise 'No opening geometry '+s['label'] if arr.empty?
  pts=arr.flatten;bb=Geom::BoundingBox.new;pts.each{|q|bb.add(q)};axis=bb.width>bb.height ? 0 : 1
  lo=pts.map{|q|q[axis]}.min;hi=pts.map{|q|q[axis]}.max;z0=pts.map(&:z).min
  w=s['width_mm']/(100.0*A::PAPER_FACTOR);h=s['height_mm']/(100.0*A::PAPER_FACTOR);sill=window ? s['sill_mm']/(100.0*A::PAPER_FACTOR) : 0;x=cx-w/2;y=base-sill-h
  # Orthographic front projection of actual frame/sash geometry, normalized to opening extents.
  z1=pts.map(&:z).max
  project=lambda{|q|[x+(q[axis]-lo)/(hi-lo)*w,y+h-(q.z-z0)/(z1-z0)*h]}
  seen={};arr.each{|a,b|a=project.call(a);b=project.call(b);next if Math.hypot(a[0]-b[0],a[1]-b[1])<0.07;key=[a.map{|v|v.round(2)},b.map{|v|v.round(2)}].sort;next if seen[key];seen[key]=true;add(A.line(*a,*b,0.18))}
  dim(x,y,x+w,y,-5);dim(x,y,x,y+h,-5,true)
  txt(s['label'],cx-14,base+3,40,6,9,true)
  txt(window ? "SILL #{size_text(s['sill_mm'])}  /  #{s['window_type'].upcase}" : s['door_type'].tr('_',' ').upcase,cx-23,base+10,68,6,7)
  # Opening markers are included in the projected sash geometry.
  add(A.line(x-3,base,x+w+3,base,0.13,Sketchup::Color.new(140,140,140),true))
 end

 def table(title, heads, widths, data, x,y)
  navy=Sketchup::Color.new(44,71,92); blue=Sketchup::Color.new(217,232,245)
  widths=heads.each_with_index.map do |heading,index|
   content=[heading.to_s,*data.map{|row|row[index].to_s}]
   longest=content.map(&:length).max
   minimum=%w[H W SILL].include?(heading) ? 12 : 14
   [[longest*1.65+4,minimum].max,widths[index]].min
  end
  total=widths.sum;txt(title,x,y,total,6,9,true)
  add(A.rect(x,y+6,total,5,navy,0.2));xx=x
  heads.each_with_index{|h,i|add(A.text(h,xx+1,y+6.7,widths[i]-1,4,7,true,Sketchup::Color.new('white')));xx+=widths[i]}
  data.each_with_index do |vals,i|
   yy=y+11+i*3.5;add(A.rect(x,yy,total,3.5,i.even? ? blue : Sketchup::Color.new('white'),0.1));xx=x
   vals.each_with_index{|v,j|txt(v.to_s,xx+1,yy+0.3,widths[j]-1,3.2,7);xx+=widths[j]}
  end
 end
 def build(document,page,model,windows)
  @model=model;@d=document;@p=page;@l=document.layers.find{|l|l.name=='SBG Notes and Symbols'}
  key=windows ? 'window_spec_json' : 'door_spec_json'
  entries=ArchitecturalGenerator.records(model,key).sort_by{|_,s|s['label'].to_s[/\d+/].to_i}
  diagrams=windows ? entries : entries.select{|_,s|%w[panel_lift stacker_sliding sliding timber_glazed_entry external_hinged].include?(s['door_type'])}
  cols=windows ? 8 : 4;spacing=windows ? 68 : 136
  raise 'Opening illustrations require additional pagination.' if diagrams.length>cols*2
  diagrams.each_with_index{|(g,s),i|opening(g,s,(windows ? 48 : 93)+(i%cols)*spacing,80+(i/cols)*92,windows)}
  if windows
   data=entries.map{|_,s|[s['label'],size_text(s['height_mm']),size_text(s['width_mm']),size_text(s['sill_mm']),s['window_type'].to_s.tr('_',' ').upcase,s['glazing'],s['frame_finish']]}
   table('WINDOW SCHEDULE',['REF','H','W','SILL','OPERATION','GLAZING','FRAME FINISH'],[35,35,35,35,100,80,220],data,25,210)
  else
   data=entries.map{|_,s|[s['label'],size_text(s['height_mm']),size_text(s['width_mm']),s['leaf_width_mm'] ? size_text(s['leaf_width_mm']) : '-',s['door_type'].to_s.tr('_',' ').upcase,s['frame_finish']]}
   table('ALL DOORS AND OPENINGS',['REF','H','W','LEAF W','OPERATION','FRAME FINISH'],[35,35,35,45,160,230],data,25,210)
  end
  txt(MeasurementUnits.imperial?(model) ? 'FRONT PROJECTIONS 1:100 @ A3. H / W in feet and inches; confirm fabrication sizes and selections.' : 'FRONT PROJECTIONS 1:100 @ A3. H / W = stored model opening sizes in mm; confirm fabrication sizes and selections.',25,325,540,8,8)
  page.set_attribute('SBG','schedule_records',entries.length)
  page.set_attribute('SBG','illustrated_openings',diagrams.length)
 end
 end
end
