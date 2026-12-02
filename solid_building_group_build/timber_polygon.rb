# frozen_string_literal: true
require_relative 'floor_outline'
module SolidBuildingGroupBuild
  module TimberFloor
    def build_polygon(model,wall,values)
      balcony=values['type']==TYPES.last
      s=DEFAULT.merge(balcony ? BALCONY_DEFAULT : {}).merge(values);p=FloorOutline.validate(s.fetch('outline_mm'));base=Float(s.fetch('bearing_level'));bearer=s['type']!=TYPES.first
      raise ArgumentError,'Invalid floor type, direction or level.' unless TYPES.include?(s['type']) && %w[X Y].include?(s['direction']) && base.finite?
      if balcony
        %w[sill_level sheet_drop tile adhesive].each{|key|s[key]=Float(s.fetch(key));raise ArgumentError,"Invalid #{key}" unless s[key].finite?}
        raise ArgumentError,'Finish allowance must leave at least 50mm below the sill.' unless s['tile']>=0 && s['adhesive']>=0 && s['sheet_drop']-s['tile']-s['adhesive']>=50
        raise ArgumentError,'19mm balcony FC sheets require joists no more than 450mm apart.' unless s['sheet']==19 && s['spacing'].to_f<=450
        base=s['sill_level']-s['sheet_drop']-s['sheet']-s['joist_depth'].to_f
        s['bearing_level']=base
      end
      DEFAULT.each{|k,v|if v.is_a?(Numeric);s[k]=Float(s[k]);raise ArgumentError,"Invalid #{k}" unless s[k].finite? && s[k]>0;end}
      validate_joist_fit(s)
      s['outline_mm']=p;r=FloorOutline.bounds(p);s['footprint']=r
      outer=FloorOutline.triangles(p);inner_outline=FloorOutline.inset(p,s['rim_width']);inner=FloorOutline.triangles(inner_outline)
      holes=s.fetch('stair_openings',[]).map{|record|opening_outline(record)}
      raise ArgumentError,'Stair cuts in bearer floors need a separate support design.' if bearer && !holes.empty?
      holes.each do |hole|
        expected=FloorOutline.area(hole).abs
        covered=FloorOutline.clip(outer,FloorOutline.triangles(hole)).sum{|part|FloorOutline.area(part)}
        raise ArgumentError,'Opening must stay inside the shaped floor.' unless (covered-expected).abs<0.1
        opening_trimmer_rects(hole).each do |rect|
          expected=(rect[2]-rect[0])*(rect[3]-rect[1])
          covered=FloorOutline.clip(outer,[FloorOutline.rect(rect)]).sum{|part|FloorOutline.area(part)}
          raise ArgumentError,'Opening must stay inside the shaped floor with 90mm trimmer clearance.' unless (covered-expected).abs<0.1
        end
      end
      frame_cutters=holes.flat_map{|hole|FloorOutline.triangles(hole)+opening_trimmer_rects(hole).map{|rect|FloorOutline.rect(rect)}}
      bottom=base+(bearer && !balcony ? s['bearer_depth'] : 0);top=bottom+s['joist_depth']
      g=model.entities.add_group;g.name="SB Upper floor — #{display_type(s['type'])} (shaped)";g.layer=model.layers['SB_FLOORS'] || model.layers.add('SB_FLOORS')
      timber=Catalogue.material(model,'SB Floor LVL',[181,142,92])
      if balcony
        g.name='SB Balcony — traced outline, LVL and 19mm FC (engineering review)'
        g.layer=TagStandard.ensure_tag(model,'SB_BALCONIES')
        timber=Catalogue.material(model,'SB Balcony treated LVL — provisional',[181,142,92])
      end
      p.each_index do |index|
        following=(index+1)%p.length
        member=FloorOutline.validate([p[index],p[following],inner_outline[following],inner_outline[index]])
        FloorOutline.solid(g,"LVL perimeter part #{index+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_RIM'),[member],top-s['rim_depth'],top,timber)
      end
      along_y=s['direction']=='Y';rw=s['rim_width'];width=s['joist_width']
      a0,a1=along_y ? [r[0]+rw,r[2]-rw] : [r[1]+rw,r[3]-rw]
      b0,b1=along_y ? [r[1],r[3]] : [r[0],r[2]]
      raise ArgumentError,'Too many framing members; increase spacing.' if (a1-a0)/s['spacing']>250 || (b1-b0)/s['bearer_spacing']>250
      centres=[];c=a0+width/2
      while c<=a1-width/2+0.001;centres<<c;c+=s['spacing'];end
      centres<<a1-width/2 if centres.empty? || a1-width/2-centres.last>width
      centres.each_with_index do |centre,i|
        rect=along_y ? [centre-width/2,b0,centre+width/2,b1] : [b0,centre-width/2,b1,centre+width/2]
        pieces=FloorOutline.clip(inner,[FloorOutline.rect(rect)])
        pieces=FloorOutline.subtract(pieces,frame_cutters) unless frame_cutters.empty?
        if bearer
          FloorOutline.solid(g,"Joist #{i+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_JOISTS'),pieces,bottom,top,timber)
        else
          f=s['flange'];w=s['web']/2
          web=along_y ? [centre-w,b0,centre+w,b1] : [b0,centre-w,b1,centre+w]
          FloorOutline.solid(g,"I-joist #{i+1} lower flange",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_JOISTS'),pieces,bottom,bottom+f,timber)
          web_parts=FloorOutline.clip(inner,[FloorOutline.rect(web)])
          web_parts=FloorOutline.subtract(web_parts,frame_cutters) unless frame_cutters.empty?
          FloorOutline.solid(g,"I-joist #{i+1} web",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_JOISTS'),web_parts,bottom+f,top-f,timber)
          FloorOutline.solid(g,"I-joist #{i+1} upper flange",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_JOISTS'),pieces,top-f,top,timber)
        end
      end
      centres.each_cons(2).with_index do |(a,b),i|
        middle=(b0+b1)/2
        rect=along_y ? [a+width/2,middle-rw/2,b-width/2,middle+rw/2] : [middle-rw/2,a+width/2,middle+rw/2,b-width/2]
        pieces=FloorOutline.clip(inner,[FloorOutline.rect(rect)])
        pieces=FloorOutline.subtract(pieces,frame_cutters) unless frame_cutters.empty?
        FloorOutline.solid(g,"Blocking #{i+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_BLOCKING'),pieces,bottom,top,timber) if b-a>width+0.01
      end
      if bearer && !balcony
        positions=[];v=b0
        while v<=b1-s['bearer_width'];positions<<v;v+=s['bearer_spacing'];end
        last=b1-s['bearer_width'];positions<<last if positions.empty? || last-positions.last>s['bearer_width']
        positions.each_with_index do |v,i|
          rect=along_y ? [r[0],v,r[2],v+s['bearer_width']] : [v,r[1],v+s['bearer_width'],r[3]]
          FloorOutline.solid(g,"Bearer #{i+1}",'SB_FLOOR_BEARERS',FloorOutline.clip(outer,[FloorOutline.rect(rect)]),base,bottom,timber)
        end
      end
      FloorSheets.build(model,g,s,r,top+FloorConstruction.sheeting_offset(s),centres)
      if balcony
        tile=Catalogue.material(model,'SB Balcony tile allowance',[170,169,163])
        glue=Catalogue.material(model,'SB Balcony adhesive allowance',[145,145,140])
        FloorOutline.solid(g,'Balcony tile adhesive allowance','SB_BALCONY_FINISHES',outer,top+s['sheet'],top+s['sheet']+s['adhesive'],glue) if s['adhesive']>0
        FloorOutline.solid(g,'Balcony tile finish allowance','SB_BALCONY_FINISHES',outer,top+s['sheet']+s['adhesive'],top+s['sheet']+s['adhesive']+s['tile'],tile) if s['tile']>0
        g.set_attribute(D,'finished_surface_mm',top+s['sheet']+s['adhesive']+s['tile'])
      end
      holes.each_with_index do |hole,i|
        opening_trimmer_rects(hole).each do |rect|
          parts=FloorOutline.clip(outer,[FloorOutline.rect(rect)])
          trim=FloorOutline.solid(g,"Stair opening #{i+1} LVL trimmer — engineering allowance",'SB_FLOOR_OPENING_TRIMMERS',parts,bottom,top,timber)
          trim.set_attribute(D,'requires_engineering_review',true) if trim
        end
      end
      {'kind'=>'floor','timber_floor_spec'=>s.to_json,'host_wall_pid'=>wall && wall.persistent_id,'floor_top_mm'=>top+s['sheet'],
       'requires_engineering_review'=>true,'support_status'=>'Irregular spans, cut sheet edges and connections require engineering review',
       'i_profile_status'=>'Generic editable cross-section; not certified proprietary product','wet_area_recesses'=>false}.each{|k,v|g.set_attribute(D,k,v)}
      FloorLibrary.apply_materials(model,g,s)
      BuildingContext.stamp(g,s.slice('unit_id','level_id')) if defined?(BuildingContext)
      g
    rescue Exception
      g.erase! if g && g.valid?
      raise
    end
  end
end
