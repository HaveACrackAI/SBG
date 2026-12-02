# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'skillion_outline'
require_relative 'tag_standard'
module SolidBuildingGroupBuild
  module SkillionRoof
    extend self
    D='solid_building_group_build'
    def materials
      choices = LibraryAdapter.texture_choices(target:'wall.framing')
      choices = choices.merge(LibraryAdapter.texture_choices(target:'roof.framing')) if LibraryAdapter.us_residential?
      choices.select{|name,r|name.match?(/\bLVL\b/i) && LibraryAdapter.section_dimensions(r)}
    end

    def normalise(values)
      p=GableRoof::DEFAULT.merge(values)
      p['roof_shape']='Skillion';p['construction'] ||= 'Conventional — cut on site'
      return SkillionOutline.normalise(p) if p['roof_outline_mm']
      p['skillion_direction'] ||= '+Y'
      raise 'Choose +X, -X, +Y or -Y for the high side' unless %w[+X -X +Y -Y].include?(p['skillion_direction'])
      p['rafter_material_id'] ||= LibraryAdapter.framing_section(300,45,family:'LVL')&.fetch('id')
      p['rafter_material_id'] ||= materials.values.first&.fetch('id') if LibraryAdapter.us_residential?
      record=materials.values.find{|v|v['id']==p['rafter_material_id']}
      raise 'Choose an available LVL section' unless record
      p['rafter_depth'],p['member_width']=LibraryAdapter.section_dimensions(record)
      p['rafter_material_name']=record['name']
      %w[pitch overhang spacing batten_depth batten_width batten_spacing skin].each{|k|p[k]=Float(p[k]);raise "Invalid #{k}" unless p[k].finite? && p[k]>0}
      raise 'Corrugated skillion pitch must be 5–30 degrees' unless p['pitch'].between?(5,30)
      raise 'Overhang must be 60–1200mm' unless p['overhang'].between?(60,1200)
      p['cover_type'] ||= 'Colorbond corrugated'
      raise 'Choose corrugated metal or asphalt shingles for this skillion' unless %w[Colorbond\ corrugated Asphalt\ shingles].include?(p['cover_type'])
      if p['cover_type']=='Asphalt shingles'
        RoofDetails.validate_shingle_cover!(p)
        p['include_blanket']=false
      end
      p['blanket_mm']=Float(p.fetch('blanket_mm',55));p['blanket_installed_mm']=Float(p.fetch('blanket_installed_mm',10))
      raise 'Invalid blanket depths' unless p['blanket_mm'].finite? && p['blanket_installed_mm'].finite? && p['blanket_installed_mm']>0 && p['blanket_mm']>=p['blanket_installed_mm']
      p['gutter_projection_mm']=Float(p.fetch('gutter_projection_mm',50))
      raise 'Sheet projection must be 50–90mm' unless p['gutter_projection_mm'].finite? && p['gutter_projection_mm'].between?(50,90)
      p['gutter_lip_clearance_mm']=Float(p.fetch('gutter_lip_clearance_mm',10))
      raise 'Invalid gutter clearance' unless p['gutter_lip_clearance_mm'].finite? && p['gutter_lip_clearance_mm'].between?(5,40)
      p['eave_measurement_basis']='external finished wall face to fascia line; gutter excluded'
      p['bearing_level']=Float(p.fetch('bearing_level'));p['footprint']=p.fetch('footprint').map{|n|Float(n)}
      r=p['footprint'];raise 'Invalid footprint' unless r.length==4 && (r+[p['bearing_level']]).all?(&:finite?) && r[2]>r[0] && r[3]>r[1]
      p
    end

    def layout(p)
      x0,y0,x1,y1=p['footprint'];dx=x1-x0;dy=y1-y0
      case p['skillion_direction']
      when '+Y' then [dx,dy,Geom::Transformation.translation([x0.mm,y0.mm,0])]
      when '-Y' then [dx,dy,Geom::Transformation.translation([x1.mm,y1.mm,0])*Geom::Transformation.rotation(ORIGIN,Z_AXIS,180.degrees)]
      when '+X' then [dy,dx,Geom::Transformation.translation([x0.mm,y1.mm,0])*Geom::Transformation.rotation(ORIGIN,Z_AXIS,-90.degrees)]
      when '-X' then [dy,dx,Geom::Transformation.translation([x1.mm,y0.mm,0])*Geom::Transformation.rotation(ORIGIN,Z_AXIS,90.degrees)]
      end
    end

    def build(m,values)
      return SkillionOutline.build(m,values) if values['roof_outline_mm']
      p=normalise(values);length,span,transform=layout(p)
      raise 'Too many framing members' if length/p['spacing']>200 || span/p['batten_spacing']>200
      e=p['overhang'];t=Math.tan(p['pitch'].degrees);c=Math.cos(p['pitch'].degrees);base=p['bearing_level'];depth=p['rafter_depth'];w=p['member_width']
      raise 'Footprint too small for this section' if [length,span].min<4*w
      g=m.entities.add_group;g.name='SB Skillion roof — LVL rafters';TagStandard.container(g)
      wood=Catalogue.library_material(m,p['rafter_material_id'],p['rafter_material_name'],[186,151,105])
      p['roof_material_id'] ||= RoofDetails.default_record('Colorbond corrugated').fetch('id')
      p['fascia_material_id'] ||= RoofDetails.default_record('Fascia').fetch('id')
      p['gutter_material_id'] ||= p['fascia_material_id']
      metal=RoofDetails.material_for(m,p,'fascia','SB Skillion fascia')
      # Unnotched LVL on provisional shaped bearing packers; no unverified LVL birdsmouth rule.
      bottom=lambda{|y|base+30+90*t+y*t};centre=lambda{|y|bottom.call(y)+depth/c/2}
      shingle_cover = p['cover_type']=='Asphalt shingles'
      base_sheet_level=lambda do |y|
        top = bottom.call(y)+depth/c
        top = top+p['batten_depth']/c+p['blanket_installed_mm']/c unless shingle_cover
        top+p['skin']
      end
      cover_shift=RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
      blanket_shift=RoofAddedLayers.offset(p,'blanket',face:'end',normal_z:c)/c
      batten_shift=RoofAddedLayers.offset(p,'battens',face:'end',normal_z:c)/c
      sheet_level=lambda{|y|base_sheet_level.call(y)+cover_shift}
      xs=[w/2];xs<<xs.last+p['spacing'] while xs.last+p['spacing']<length-w/2
      xs<<length-w/2 if length-w/2-xs.last>0.1
      xs.each_with_index do |x,i|
        member=GableRoof.plumb_member(g,"LVL rafter #{i+1} — #{p['rafter_material_name']}",[x,-e+10,centre.call(-e+10)],[x,span+e-10,centre.call(span+e-10)],w,depth,wood,'SB_ROOF_RAFTERS')
        member.set_attribute(D,'material_id',p['rafter_material_id'])
        [[0,90],[span-90,span]].each_with_index do |(a,b),j|
          bearing=base+(j==0 ? 0 : span*t)
          # Leave sufficient packer depth at both ends of its 90mm seat.
          raise 'Pitch too steep for current bearing allowance' if bottom.call(a)<=bearing
          pack=g.entities.add_group;pack.name="Rafter #{i+1} bearing packer #{j+1} — connection design required";pack.layer=member.layer
          f=pack.entities.add_face([[x-w/2,a,bearing],[x-w/2,b,bearing],[x-w/2,b,bottom.call(b)],[x-w/2,a,bottom.call(a)]].map{|v|v.map(&:mm)})
          f.reverse! if f.normal.x<0;f.pushpull(w.mm)
          pack.entities.grep(Sketchup::Face).each{|face|face.material=wood;face.back_material=wood}
        end
      end
      # Blocking between rafters at bearings and mid-span, for quantity modelling only.
      [45,span/2,span-45].each do |y|
        xs.each_cons(2){|a,b|next if b-a<=w;GableRoof.member(g,'LVL blocking',[a+w/2,y,centre.call(y)],[b-w/2,y,centre.call(y)],w,depth,wood,'SB_ROOF_BLOCKING',p['pitch'])}
      end
      n=((span+2*e)/c/p['batten_spacing']).ceil
      (shingle_cover ? [] : (0..n)).each do |i|
        y=-e+p['batten_width']/2+(span+2*e-p['batten_width'])*i/n
        GableRoof.member(g,"Roof batten #{i+1}",[-e,y,bottom.call(y)+depth/c+p['batten_depth']/c/2+batten_shift],[length+e,y,bottom.call(y)+depth/c+p['batten_depth']/c/2+batten_shift],p['batten_width'],p['batten_depth'],wood,'SB_ROOF_BATTENS',p['pitch'])
      end
      sheet=lambda do |name,x0,y0,x1,y1,level,thickness,mat,tag|
        EavesRidge.sheet(g,name,[[x0,y0,level.call(y0)],[x1,y0,level.call(y0)],[x1,y1,level.call(y1)],[x0,y1,level.call(y1)]],thickness,mat,tag)
      end
      foil=Catalogue.material(m,'SB Roof blanket — foil facing',[175,179,183])
      blanket=sheet.call('Roof blanket — nominal '+p['blanket_mm'].to_s+'mm',-e,-e,length+e,span+e,lambda{|y|base_sheet_level.call(y)-p['skin']+blanket_shift},p['blanket_installed_mm'],foil,'SB_ROOF_BLANKET_INSULATION')
      blanket.hidden=!p.fetch('show_blanket',true);blanket.set_attribute(D,'nominal_thickness_mm',p['blanket_mm'])
      blanket.erase! if shingle_cover || (p['layer_stack'] && p.dig('roof_layer_enabled','roof_insulation_material_id')==false)
      projection=11+p['gutter_projection_mm'];low=-e-projection
      roofmat=RoofDetails.material_for(m,p,'roof','SB Skillion covering')
      cover=sheet.call(shingle_cover ? 'Skillion asphalt shingle envelope' : 'Skillion corrugated covering',-e,low,length+e,span+e,sheet_level,p['skin']*c,roofmat,'SB_ROOF_COVERING');cover.hidden=!p.fetch('show_cover',true)
      # Deep fascias conceal the full rafter end, not just a thin floating roof shell.
      edge_lift=[cover_shift,0.0].max
      fascia_depth=depth/c+60+edge_lift
      [-e,span+e].each{|y|GableRoof.member(g,y<0 ? 'Low eaves fascia' : 'High-side fascia',[-e,y,bottom.call(y)+depth/c+edge_lift-fascia_depth/2],[length+e,y,bottom.call(y)+depth/c+edge_lift-fascia_depth/2],20,fascia_depth,metal,'SB_ROOF_FASCIA')}
      [-e,length+e].each{|x|GableRoof.plumb_member(g,'Raking barge',[x,-e,centre.call(-e)+edge_lift/2],[x,span+e,centre.call(span+e)+edge_lift/2],20,depth+edge_lift*c,metal,'SB_ROOF_FASCIA')}
      gutter=RoofDetails.material_for(m,p,'gutter','SB Skillion gutter')
      GutterRun.build(m,g,[[-e,-e-11,sheet_level.call(low)-p['skin']-p['gutter_lip_clearance_mm']],[length+e,-e-11,sheet_level.call(low)-p['skin']-p['gutter_lip_clearance_mm']]],gutter,side:-1) if p.fetch('include_gutters',true)
      capmat=RoofDetails.material_for(m,p,'barge','SB Skillion capping',p['roof_material_id'])
      (shingle_cover ? [] : [-e-11,length+e+11]).each_with_index do |x,i|
        folded_cap(m,g,"Raking barge capping #{i+1}",[x,low],[x,span+e],i==0 ? [1,0] : [-1,0],sheet_level,capmat)
      end
      folded_cap(m,g,'High-side apron capping',[-e,span+e+11],[length+e,span+e+11],[0,-1],sheet_level,capmat) unless shingle_cover
      if p.fetch('include_eaves',true)
        fc=Catalogue.material(m,'SB Eaves FC lining — painted white',[235,235,230])
        [-1,1].each do |side|
          ya,yb=side<0 ? [-e,0] : [span,span+e]
          level=bottom.call(side<0 ? -e : span)-30
          EavesQuad.run(m,g,p,[[0,side<0 ? -30 : span+30,level-4.5],[length,side<0 ? -30 : span+30,level-4.5]],[0,side])
          count=((length+2*e)/2400).ceil
          count.times{|i|a=-e+(length+2*e)*i/count;b=-e+(length+2*e)*(i+1)/count;sheet.call('Square eaves FC sheet',a,ya,b,yb,lambda{|_|level},4.5,fc,'SB_ROOF_EAVES')}
        end
        [[-e,0],[length,length+e]].each{|a,b|sheet.call('Raking side soffit FC',a,0,b,span,lambda{|y|bottom.call(y)-30},4.5,fc,'SB_ROOF_EAVES')}
        [[-30,-1],[length+30,1]].each{|x,side|EavesQuad.run(m,g,p,[[x,0,bottom.call(0)-34.5],[x,span,bottom.call(span)-34.5]],[side,0])}
      end
      g.transform!(transform)
      {'kind'=>'skillion_roof','roof_envelope_version'=>1,'gable_assembly_version'=>1,'gable_parameters_json'=>p.to_json,'rafter_count'=>xs.length,'requires_engineering_review'=>true,'scope'=>'Preliminary LVL quantities. No verified span selection, connections, tie-down or bracing design.'}.each{|k,v|g.set_attribute(D,k,v)}
      RoofAddedLayers.build(m,g,p,ordered_supported:true,ordered_outline:[[-e,-e],[length+e,-e],[length+e,span+e],[-e,span+e]])
      g
    end

    def folded_cap(m,g,name,a,b,inward,level,mat)
      mat=RoofFinish.plain_material(m,mat)
      section=[[0,0],[160,0],[160,-1],[1,-1],[1,-75],[0,-75]]
      profiles=[a,b].map{|x,y|section.map{|u,h|xx=x+inward[0]*u;yy=y+inward[1]*u;zz=level.arity==1 ? level.call(yy) : level.call(xx,yy);[xx.mm,yy.mm,(zz+1+h).mm]}}
      part=g.entities.add_group;part.name=name;part.layer=m.layers['SB_ROOF_BARGE_CAPPING'] || m.layers.add('SB_ROOF_BARGE_CAPPING')
      part.entities.add_face(profiles.first);part.entities.add_face(profiles.last)
      section.length.times{|i|j=(i+1)%section.length;part.entities.add_face(profiles[0][i],profiles[0][j],profiles[1][j],profiles[1][i])}
      part.entities.grep(Sketchup::Face).each{|f|f.material=mat;f.back_material=mat}
      raise 'Invalid skillion capping' unless part.manifold?
    end

    def sync_walls(m,p,previous={})
      return if p['roof_outline_mm'] # Multi-plane wall fitting is handled separately.
      pid=p['host_wall_pid'];wall=m.find_entity_by_persistent_id(pid) if pid
      raise 'Cannot find the host wall run' unless wall && wall.valid? && Generators.wall_container_axes_valid?(wall)
      current=SegmentWalls.records(wall)
      if p['roof_shape']=='Skillion'
        p['original_wall_tops'] ||= previous['original_wall_tops'] || (0...Generators.wall_points(wall).length-1).to_h{|i|[i.to_s,SegmentWalls.parameters(wall,i).slice('wall_height_mm','top_profile','top_profile_pitch_degrees')]}
        points=SegmentWalls.path(wall,:frame_outer);_,_,transform=layout(p);inverse=transform.inverse;t=Math.tan(p['pitch'].degrees)
        (0...points.length-1).each do |i|
          raise 'Skillion wall fitting currently requires framed walls' if SegmentWalls.profile(wall,i)[:masonry_leaves_mm]
          a=points[i];b=points[i+1];za=p['bearing_level']+a.transform(inverse).y.to_mm*t;zb=p['bearing_level']+b.transform(inverse).y.to_mm*t
          shape=(za-zb).abs<0.01 ? 'standard' : za<zb ? 'skillion_right' : 'skillion_left'
          current[i.to_s]=SegmentWalls.parameters(wall,i).merge('wall_height_mm'=>[za,zb].min-a.z.to_mm,'top_profile'=>shape,'top_profile_pitch_degrees'=>p['pitch'])
        end
      elsif previous['original_wall_tops']
        previous['original_wall_tops'].each{|i,values|current[i]=SegmentWalls.parameters(wall,i.to_i).merge(values)}
      else
        return
      end
      m.selection.clear;wall.set_attribute(D,'segment_parameters_json',current.to_json)
      Generators.rebuild_wall(m,wall)
      sync_internal_walls(m,p,wall)
    end

    def sync_internal_walls(m,p,host)
      host_base=Generators.wall_points(host).first.z.to_mm
      m.entities.grep(Sketchup::Group).each do |wall|
        next if wall==host || wall.get_attribute(D,'kind')!='wall' || !Generators.wall_container_axes_valid?(wall)
        points=Generators.wall_points(wall)
        next unless points.all?{|pt|(pt.z.to_mm-host_base).abs<0.01}
        count=points.length-1
        next unless (0...count).all?{|i|SegmentWalls.parameters(wall,i)['classification']=='internal'}
        r=p['footprint']
        next unless points.all?{|pt|pt.x.to_mm.between?(r[0],r[2]) && pt.y.to_mm.between?(r[1],r[3])}
        records=SegmentWalls.records(wall)
        if p['roof_shape']=='Skillion'
          original=wall.get_attribute(D,'skillion_original_tops')
          wall.set_attribute(D,'skillion_original_tops',(0...count).to_h{|i|[i.to_s,SegmentWalls.parameters(wall,i).slice('wall_height_mm','top_profile','top_profile_pitch_degrees')]}.to_json) unless original
          _,_,transform=layout(p);inverse=transform.inverse;t=Math.tan(p['pitch'].degrees)
          frame=SegmentWalls.path(wall,:frame_outer)
          count.times do |i|
            a,b=frame[i,2];za=p['bearing_level']+a.transform(inverse).y.to_mm*t;zb=p['bearing_level']+b.transform(inverse).y.to_mm*t
            shape=(za-zb).abs<0.01 ? 'standard' : za<zb ? 'skillion_right' : 'skillion_left'
            angle=Math.atan2((zb-za).abs,a.distance(b).to_mm)*180/Math::PI
            records[i.to_s]=SegmentWalls.parameters(wall,i).merge('wall_height_mm'=>[za,zb].min-a.z.to_mm,'top_profile'=>shape,'top_profile_pitch_degrees'=>angle)
          end
          wall.set_attribute(D,'skillion_host_wall_pid',host.persistent_id)
        else
          next unless wall.get_attribute(D,'skillion_host_wall_pid')==host.persistent_id
          original=JSON.parse(wall.get_attribute(D,'skillion_original_tops','{}'))
          original.each{|i,v|records[i]=SegmentWalls.parameters(wall,i.to_i).merge(v)}
          wall.delete_attribute(D,'skillion_original_tops');wall.delete_attribute(D,'skillion_host_wall_pid')
        end
        wall.set_attribute(D,'segment_parameters_json',records.to_json)
        Generators.rebuild_wall(m,wall)
      end
    end

    def settings(p)
      return SkillionOutline.settings(p) if p['roof_outline_mm']
      choices=materials;defaults=normalise(p)
      fields=['High side direction','Pitch (degrees)','Eave — finished wall face to fascia line (mm)','LVL rafter material / section','Rafter spacing (mm)','Batten depth (mm)','Batten width (mm)','Batten spacing (mm)','Show roof covering','Show blanket','Include eaves']
      keys=%w[skillion_direction pitch overhang rafter_material_id spacing batten_depth batten_width batten_spacing show_cover show_blanket include_eaves]
      values=keys.map{|k|k=='rafter_material_id' ? choices.key(choices.values.find{|r|r['id']==defaults[k]}) : k.start_with?('show_','include_') ? (defaults.fetch(k,true) ? 'Yes' : 'No') : defaults[k]}
      input=MeasurementUnits.inputbox(fields,values,['+Y|-Y|+X|-X','','',choices.keys.join('|'),'','','','','Yes|No','Yes|No','Yes|No'],'SBG skillion — preliminary sections', lengths: [2,4,5,6,7]);return unless input
      update=p.merge(keys.zip(input).to_h);update['rafter_material_id']=choices.fetch(input[3])['id']
      %w[show_cover show_blanket include_eaves].each{|k|update[k]=update[k]=='Yes'}
      normalise(update)
    end
  end
end
