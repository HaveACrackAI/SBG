# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'roof_finish'
require_relative 'roof_ceiling_lining'
require_relative 'outline_soffits'
require_relative 'roof_plan_lines'
module SolidBuildingGroupBuild
  # Orthogonal stepped outlines use the same catalogue, framing primitives,
  # gutter assemblies, capping and edit transaction as the rectangular roof.
  module SkillionOutline
    extend self
    D='solid_building_group_build'
    def normalise(values)
      p=GableRoof::DEFAULT.merge(values)
      p['roof_shape']='Skillion'
      p['cover_type'] ||= 'Colorbond corrugated'
      if p['cover_type']=='Asphalt shingles'
        p['include_blanket']=false
      elsif p['cover_type']!='Colorbond corrugated'
        raise 'Choose corrugated metal or asphalt shingles for this skillion.'
      end
      p['construction'] ||= 'Conventional — cut on site'
      p['framing_family'] ||= 'LVL'
      p['rafter_depth'] ||= p['framing_family']=='LVL' ? 300.0 : 190.0
      p['blanket_mm'] ||= 55.0;p['blanket_installed_mm'] ||= 10.0
      p['eave_sheet_mm'] ||= 4.5
      %w[pitch spacing rafter_depth chord_depth member_width batten_depth batten_width batten_spacing skin blanket_installed_mm].each{|k|p[k]=Float(p[k]);raise "Invalid #{k}" unless p[k].finite? && p[k]>0}
      raise 'Corrugated roof pitch must be 5–30 degrees' unless p['pitch'].between?(5,30)
      RoofDetails.validate_shingle_cover!(p) if p['cover_type']=='Asphalt shingles'
      poly=p.fetch('roof_outline_mm').map{|pt|pt.map{|v|Float(v)}}
      raise 'Invalid roof outline' unless poly.size>=4 && poly.all?{|pt|pt.size==2 && pt.all?(&:finite?)}
      poly.each_with_index{|a,i|b=poly[(i+1)%poly.size];raise 'Roof outline must be orthogonal' unless (a[0]==b[0]) ^ (a[1]==b[1])}
      p['roof_outline_mm']=poly
      p['roof_material_id'] ||= RoofDetails.default_record('Colorbond corrugated').fetch('id')
      p['fascia_material_id'] ||= RoofDetails.default_record('Fascia').fetch('id')
      p['gutter_material_id'] ||= p['fascia_material_id']
      p
    end

    def intervals(poly,at,axis)
      hits=[];other=1-axis
      poly.each_with_index do |a,i|
        b=poly[(i+1)%poly.size]
        next unless (a[axis]<=at && at<b[axis]) || (b[axis]<=at && at<a[axis])
        hits << a[other]+(at-a[axis])*(b[other]-a[other])/(b[axis]-a[axis])
      end
      raise 'Invalid outline intersections' if hits.size.odd?
      hits.sort.each_slice(2).to_a
    end
    def strips(poly,at,axis,width)
      [at-width/2+0.01,at,at+width/2-0.01].map{|v|intervals(poly,v,axis)}.reduce do |a,b|
        a.flat_map{|x|b.filter_map{|y|lo=[x[0],y[0]].max;hi=[x[1],y[1]].min;[lo,hi] if hi-lo>1}}
      end
    end
    def stations(lo,hi,width,spacing)
      n=[((hi-lo-width-4)/spacing).ceil,1].max
      (0..n).map{|i|lo+width/2+2+(hi-lo-width-4)*i/n}
    end
    def covering_outline(p)
      poly=p['roof_outline_mm'];axis=p['slope_axis'];t=Math.tan(p['pitch'].degrees)*p['slope_sign']
      area=poly.each_with_index.sum{|a,i|b=poly[(i+1)%poly.size];a[0]*b[1]-b[0]*a[1]}
      lines=poly.each_with_index.map do |a,i|
        b=poly[(i+1)%poly.size];dx=b[0]-a[0];dy=b[1]-a[1];len=Math.hypot(dx,dy)
        inside=[-dy/len,dx/len].map{|v|area>0 ? v : -v}
        low=p['edge_eaves_mm'][i]>0 && -inside[axis]*t<0
        offset=low ? p.fetch('gutter_projection_mm',50).to_f : 0
        [Geom::Point3d.new(a[0]-inside[0]*offset,a[1]-inside[1]*offset,0),Geom::Vector3d.new(dx,dy,0)]
      end
      lines.each_index.map do |i|
        pt=Geom.intersect_line_line(lines[(i-1)%lines.size],lines[i])
        pt=lines[i][0] unless pt # Collinear split edges have identical offsets.
        [pt.x.to_f,pt.y.to_f]
      end
    end
    def member(parent,name,a,b,width,depth,mat,tag)
      # Reuse the existing plumb-ended framing generator in its local Y plane.
      return GableRoof.plumb_member(parent,name,a,b,width,depth,mat,tag) if (a[0]-b[0]).abs<0.01
      raise 'Non-orthogonal member' unless (a[1]-b[1]).abs<0.01
      part=GableRoof.plumb_member(parent,name,[-a[1],a[0],a[2]],[-b[1],b[0],b[2]],width,depth,mat,tag)
      part.transform!(Geom::Transformation.rotation(ORIGIN,Z_AXIS,-90.degrees));part
    end
    def cap(model,parent,a,b,inward,z,material)
      # The existing folded-cap assembly evaluates height along its local Y.
      axis=(a[0]-b[0]).abs<0.01 ? 1 : 0
      holder=parent.entities.add_group;holder.name='SBG Colorbond barge / apron capping'
      if axis==1
        level=lambda{|x,y|z.call([x,y])}
        SkillionRoof.folded_cap(model,holder,'Folded barge capping',a,b,inward,level,material)
      else
        aa=[-a[1],a[0]];bb=[-b[1],b[0]];ii=[-inward[1],inward[0]]
        level=lambda{|x,y|z.call([y,-x])}
        SkillionRoof.folded_cap(model,holder,'Folded barge capping',aa,bb,ii,level,material)
        holder.transform!(Geom::Transformation.rotation(ORIGIN,Z_AXIS,-90.degrees))
      end
      holder.layer=model.layers['SB_ROOF_BARGE_CAPPING']
    end

    def build_framing(g,p,wood,record)
      poly=p['roof_outline_mm'];axis=p.fetch('slope_axis');cross=1-axis
      t=Math.tan(p['pitch'].degrees)*p.fetch('slope_sign');c=Math.cos(p['pitch'].degrees)
      z=lambda{|pt|p.fetch('roof_reference_z_mm')+t*(pt[axis]-p.fetch('roof_reference_coordinate_mm'))}
      trussed=p['construction']=='Trussed';depth=trussed ? p['chord_depth'] : p['rafter_depth'];w=p['member_width']
      timber_name="#{depth.to_i}x#{w.to_i} H2 #{p['framing_family']=='LVL' && !trussed ? 'LVL ' : ''}Timber Structural"
      buildup=p['skin']+p['blanket_installed_mm']+p['batten_depth']
      stations(*poly.map{|pt|pt[cross]}.minmax,w,p['spacing']).each_with_index do |at,i|
        strips(poly,at,cross,w).each do |lo,hi|
          a=[0.0,0.0];b=a.dup;a[cross]=b[cross]=at;a[axis]=lo+2;b[axis]=hi-2
          if p['wall_plate_end'] && !trussed
            plate_width=p.fetch('wall_plate_width_mm',45).to_f
            a[axis]+=plate_width if p['wall_plate_end']=='min'
            b[axis]-=plate_width if p['wall_plate_end']=='max'
            raise 'Wall plate consumes rafter span' unless b[axis]>a[axis]
          end
          centre=lambda{|pt|z.call(pt)-(buildup+depth/2)/c}
          part=member(g,trussed ? 'SBG monopitch truss top chord' : "SBG #{timber_name} rafter",a+[centre.call(a)],b+[centre.call(b)],w,depth,wood,'SB_ROOF_RAFTERS');part.set_attribute(D,'material_id',record['id'])
          next unless trussed
          inset=p.fetch('truss_end_inset_mm',450).to_f
          a[axis]+=inset;b[axis]-=inset
          next if b[axis]-a[axis]<300
          level=p.fetch('bearing_level')+depth/2
          member(g,'SBG monopitch truss bottom chord',a+[level],b+[level],w,depth,wood,'SB_ROOF_TRUSSES')
          if p['truss_end_upstands']
            [a,b].each_with_index do |endpt,j|
              pt=endpt.dup;pt[axis]+=(j==0 ? 1 : -1)*p['web_depth']/2
              bottom=level+depth/2
              top=[centre.call(pt)-depth/2/c,centre.call(endpt)-depth/2/c].min
              raise 'Insufficient truss heel height' unless top>bottom
              # Vertical stock: width across the truss, web depth along it.
              GableRoof.member(g,'SBG truss end upstand',pt+[bottom],pt+[top],axis==0 ? p['web_depth'] : w,axis==0 ? w : p['web_depth'],wood,'SB_ROOF_TRUSSES')
            end
          end
          # Indicative triangulation follows the same provisional chord/web sizes
          # as the gable assembly, not a manufacturer-approved truss design.
          4.times do |k|
            aa=a.dup;bb=a.dup;aa[axis]+= (b[axis]-a[axis])*k/4;bb[axis]+=(b[axis]-a[axis])*(k+1)/4
            upper=k.even? ? bb : aa;lower=k.even? ? aa : bb
            top=centre.call(upper)-depth/2/c;bottom=level+depth/2
            next if top-bottom<90
            member(g,'SBG provisional truss web',lower+[bottom],upper+[top],w,p['web_depth'],wood,'SB_ROOF_TRUSSES')
          end
        end
      end
      if p['wall_plate_end'] && !trussed
        plate_width=p.fetch('wall_plate_width_mm',45).to_f
        plate_depth=p.fetch('wall_plate_depth_mm',190).to_f
        edge=poly.map{|pt|pt[axis]}.public_send(p['wall_plate_end']=='min' ? :min : :max)
        at=edge+(p['wall_plate_end']=='min' ? 1 : -1)*plate_width/2
        intervals(poly,at,axis).each do |lo,hi|
          a=[0.0,0.0];b=a.dup;a[axis]=b[axis]=at;a[cross]=lo;b[cross]=hi
          level=z.call(a)-buildup/c-plate_depth/2
          plate=member(g,'SBG LVL wall waling plate',a+[level],b+[level],plate_width,plate_depth,wood,'SB_ROOF_RAFTERS')
          plate.set_attribute(D,'material_id',record['id'])
          plate.set_attribute(D,'fixings_status','Wall anchorage and rafter connections require engineering')
        end
      end
    end

    def framing_members(group)
      group.entities.grep(Sketchup::Group).select { |part| %w[SB_ROOF_RAFTERS SB_ROOF_TRUSSES].include?(part.layer.name) }
    end

    def container_layer(model, name)
      return model.layers[0] if name == 'SB_ROOFS' || name == 'Layer0'
      model.layers[name] || model.layers.add(name)
    end

    def regenerate_framing(group, construction, spacing_value)
      raise 'Select a valid shaped skillion roof.' unless group&.valid? && group.get_attribute(D,'kind')=='skillion_roof'
      raise 'Unlock the roof before editing it.' if group.locked?
      raise 'Exit group editing before generating skillion framing.' if Sketchup.active_model.active_path
      raise 'Choose Trussed or Conventional framing.' unless ['Trussed','Conventional — cut on site'].include?(construction)
      spacing=Float(spacing_value)
      raise 'Frame spacing must be between 300 and 1200mm.' unless spacing.finite? && spacing.between?(300,1200)
      raw=group.get_attribute(D,'gable_parameters_json')
      saved=JSON.parse(raw)
      p=normalise(saved).merge('construction'=>construction,'spacing'=>spacing)
      depth=construction=='Trussed' ? p['chord_depth'] : p['rafter_depth'];w=p['member_width']
      family=p['framing_family']=='LVL' && construction!='Trussed' ? 'LVL' : 'timber'
      name="#{depth.to_i}x#{w.to_i} H2 #{family=='LVL' ? 'LVL ' : ''}Timber Structural"
      record=LibraryAdapter.texture_choices(target:'wall.framing')[name] || LibraryAdapter.framing_section(depth,w,family:family)
      record ||= LibraryAdapter.framing_section(depth,w,family:family,target:'roof.framing') if LibraryAdapter.us_residential?
      raise 'Choose an available framing section.' unless record
      SolidBuildingGroupBuild.with_operation('SBG update skillion roof framing') do |model|
        raise 'The roof changed; reopen its editor.' unless group.valid? && group.get_attribute(D,'gable_parameters_json')==raw
        existing=framing_members(group)
        prior=existing.find { |part| part.get_attribute(D,'material_id')==record['id'] }
        wood=prior&.entities&.grep(Sketchup::Face)&.find { |face| face.material }&.material
        wood ||= model.materials.find { |material| material.get_attribute(D,'library_material_id')==record['id'] }
        wood ||= Catalogue.library_material(model,record['id'],record['name'],[186,151,105])
        group.entities.erase_entities(existing) unless existing.empty?
        build_framing(group,p,wood,record)
        group.set_attribute(D,'gable_parameters_json',saved.merge('construction'=>construction,'spacing'=>spacing).to_json)
        group.set_attribute(D,'framing_status','current')
        group.layer = container_layer(model, group.layer.name)
      end
      group
    end

    def build(model,values,framing_record: nil)
      p=normalise(values);poly=p['roof_outline_mm'];axis=p.fetch('slope_axis');cross=1-axis
      t=Math.tan(p['pitch'].degrees)*p.fetch('slope_sign');c=Math.cos(p['pitch'].degrees)
      z=lambda{|pt|p.fetch('roof_reference_z_mm')+t*(pt[axis]-p.fetch('roof_reference_coordinate_mm'))}
      cover_shift=RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
      blanket_shift=RoofAddedLayers.offset(p,'blanket',face:'end',normal_z:c)/c
      batten_shift=RoofAddedLayers.offset(p,'battens',face:'end',normal_z:c)/c
      shingle_cover=p['cover_type']=='Asphalt shingles'
      omitted_depth=shingle_cover ? (p['blanket_installed_mm']+p['batten_depth'])/c : 0.0
      finish_z=lambda{|pt|z.call(pt)+cover_shift-omitted_depth}
      trussed=p['construction']=='Trussed';depth=trussed ? p['chord_depth'] : p['rafter_depth'];w=p['member_width']
      timber_name="#{depth.to_i}x#{w.to_i} H2 #{p['framing_family']=='LVL' && !trussed ? 'LVL ' : ''}Timber Structural"
      record=framing_record || LibraryAdapter.texture_choices(target:'wall.framing')[timber_name] || LibraryAdapter.framing_section(depth,w,family:(p['framing_family']=='LVL' && !trussed ? 'LVL' : 'timber'))
      record ||= LibraryAdapter.framing_section(depth,w,family:(p['framing_family']=='LVL' && !trussed ? 'LVL' : 'timber'),target:'roof.framing') if LibraryAdapter.us_residential?
      raise 'Choose an available framing section' unless record
      wood=Catalogue.library_material(model,record['id'],record['name'],[186,151,105])
      cover=RoofDetails.material_for(model,p,'roof','SB Skillion covering')
      metal=RoofDetails.material_for(model,p,'fascia','SB Skillion fascia')
      gutter=RoofDetails.material_for(model,p,'gutter','SB Skillion gutter')
      capmat=RoofDetails.material_for(model,p,'barge','SB Skillion capping',p['roof_material_id'])
      g=model.entities.add_group
      g.name=p.fetch('name','SB Skillion roof')
      # Hiding roof sheets must not hide the framing in this container.
      g.layer = container_layer(model, p.fetch('roof_tag', 'Layer0'))
      {'kind'=>'skillion_roof','gable_assembly_version'=>2,'roof_envelope_version'=>2,'gable_parameters_json'=>p.to_json,'requires_engineering_review'=>true,'scope'=>'SBG preliminary costing assembly. Framing sections, connections, bearings and ceiling clearances require review.'}.each{|k,v|g.set_attribute(D,k,v)}
      cover_poly=covering_outline(p)
      covering=EavesRidge.sheet(g,shingle_cover ? 'SBG asphalt shingle envelope' : 'SBG Colorbond corrugated covering',cover_poly.map{|pt|pt+[finish_z.call(pt)]},p['skin'],cover,'SB_ROOF_COVERING')
      covering.hidden=!p.fetch('show_cover',true)
      unless shingle_cover
        blanket=Catalogue.material(model,'SB roof blanket',[180,185,180])
        insulation=EavesRidge.sheet(g,'SBG roof blanket',poly.map{|pt|pt+[z.call(pt)-p['skin']/c+blanket_shift]},p['blanket_installed_mm'],blanket,'SB_ROOF_BLANKET')
        insulation.hidden=!p.fetch('show_blanket',true)
        insulation.erase! if p['layer_stack'] && p.dig('roof_layer_enabled','roof_insulation_material_id')==false
      end
      buildup=p['skin']+p['blanket_installed_mm']+p['batten_depth']
      build_framing(g,p,wood,record)
      batten_stations=shingle_cover ? [] : stations(*poly.map{|pt|pt[axis]}.minmax,p['batten_width'],p['batten_spacing'])
      batten_stations.each do |at|
        strips(poly,at,axis,p['batten_width']).each do |lo,hi|
          a=[0.0,0.0];b=a.dup;a[axis]=b[axis]=at;a[cross]=lo+2;b[cross]=hi-2
          h=lambda{|pt|z.call(pt)-(p['skin']+p['blanket_installed_mm']+p['batten_depth']/2)/c+batten_shift}
          member(g,'SBG roof batten',a+[h.call(a)],b+[h.call(b)],p['batten_width'],p['batten_depth'],wood,'SB_ROOF_BATTENS')
        end
      end
      area=poly.each_with_index.sum{|a,i|b=poly[(i+1)%poly.size];a[0]*b[1]-b[0]*a[1]}
      fc=Catalogue.material(model,'SB Eaves FC lining — painted white',[235,235,230])
      poly.each_with_index do |a,i|
        b=poly[(i+1)%poly.size];e=p.fetch('edge_eaves_mm')[i]
        dx=b[0]-a[0];dy=b[1]-a[1];len=Math.hypot(dx,dy);inside=[-dy/len,dx/len].map{|v|area>0 ? v : -v}
        az=z.call(a)-(buildup+depth)/c;bz=z.call(b)-(buildup+depth)/c
        az=bz=p['bearing_level'] if trussed
        ai=[a[0]+inside[0]*e,a[1]+inside[1]*e];bi=[b[0]+inside[0]*e,b[1]+inside[1]*e]
        unless p['soffit_wall_polygons_mm']
          inner_a=z.call(ai)-(buildup+depth)/c;inner_b=z.call(bi)-(buildup+depth)/c
          inner_a=inner_b=p['bearing_level'] if trussed
          EavesRidge.sheet(g,'SBG raked eaves FC sheet',[a+[az],b+[bz],bi+[inner_b],ai+[inner_a]],p['eave_sheet_mm'],fc,'SB_ROOF_EAVES') if e>0 && p.fetch('include_eaves',true)
        end
        fd=trussed ? [z.call(a)-buildup/c-p['bearing_level'],z.call(b)-buildup/c-p['bearing_level']] : depth/c
        source=Array(p['perimeter_source_edges'])[i]
        concealed=p.key?('source_exposed_abutment_edges') && source && Array(p['source_abutment_edges']).include?(source) && !Array(p['source_exposed_abutment_edges']).include?(source)
        edge_lift=[cover_shift,0.0].max
        fd=fd.is_a?(Array) ? fd.map{|value|value+edge_lift} : fd+edge_lift
        RoofFinish.fascia(g,a,b,inside,z.call(a)-buildup/c+edge_lift,z.call(b)-buildup/c+edge_lift,fd,metal) unless p['boxed_surround'] || concealed
        next if e<=0 # Keep approved timber-end closures; no gutter at these edges.
        if -inside[axis]*t<0
          adjustment=p.fetch('gutter_edge_adjustments',{}).fetch(i.to_s,{})
          outset=adjustment.fetch('outset_mm',0).to_f
          drop=adjustment.fetch('lip_below_fascia_top_mm',10).to_f
          ga=[a[0]-inside[0]*outset,a[1]-inside[1]*outset,z.call(a)-buildup/c-drop+edge_lift]
          gb=[b[0]-inside[0]*outset,b[1]-inside[1]*outset,z.call(b)-buildup/c-drop+edge_lift]
          GutterRun.build(model,g,[ga,gb],gutter,side:area>0 ? -1 : 1) if p.fetch('include_gutters',true)
        else
          cap(model,g,cover_poly[i],cover_poly[(i+1)%poly.size],inside,finish_z,capmat) unless shingle_cover
        end
      end
      flashing_parameters=p
      if shingle_cover
        flashing_parameters=p.merge(
          'roof_reference_z_mm'=>p['roof_reference_z_mm']+cover_shift-omitted_depth,
          'barge_material_id'=>p['barge_material_id'] || p['fascia_material_id'])
      end
      RoofFinish.flashings(model,g,flashing_parameters)
      OutlineSoffits.build(model,g,p) if p['soffit_wall_polygons_mm'] && p.fetch('include_eaves',true)
      RoofCeilingLining.build(model,g,p) if p['covered_ceiling_lining']
      RoofPlanLines.build(model,g,p)
      RoofAddedLayers.build(model,g,p,ordered_supported:true,ordered_outline:poly)
      g
    end

    def settings(p)
      p=normalise(p)
      values=MeasurementUnits.inputbox(['Pitch (degrees)','Framing family','Rafter depth (mm)','Member spacing (mm)'],[p['pitch'],p['framing_family'],p['rafter_depth'],p['spacing']],['','LVL|Timber','',''],'SBG stepped skillion - preliminary framing', lengths: [2,3])
      return unless values
      normalise(p.merge(%w[pitch framing_family rafter_depth spacing].zip(values).to_h))
    end
  end
end
