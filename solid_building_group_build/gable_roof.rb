# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'roof_details'
require_relative 'eaves_ridge'
require_relative 'barge_capping'
require_relative 'skillion_roof'
require_relative 'tag_standard'
module SolidBuildingGroupBuild
  # Geometric prototype only. No load, connection or structural span analysis.
  module GableRoof
    extend self
    D='solid_building_group_build'
    DEFAULT={'pitch'=>22.5,'overhang'=>450.0,'spacing'=>600.0,'chord_depth'=>140.0,
      'member_width'=>45.0,'web_depth'=>90.0,'batten_depth'=>35.0,'batten_width'=>70.0,
      'batten_spacing'=>900.0,'skin'=>5.0,'show_cover'=>true}.freeze

    def plumb_member(parent,name,a,b,width,depth,material,tag)
      raise 'Plumb roof member must lie in its truss plane' unless (a[0]-b[0]).abs<0.01 && (a[1]-b[1]).abs>0.01
      slope=(b[2]-a[2])/(b[1]-a[1])
      half=depth*Math.sqrt(1+slope*slope)/2
      g=parent.entities.add_group;g.name=name
      g.layer=Sketchup.active_model.layers[tag] || Sketchup.active_model.layers.add(tag)
      # Constant perpendicular depth, with vertical end planes at exact Y.
      x=a[0]-width/2
      f=g.entities.add_face([[x,a[1],a[2]-half],[x,b[1],b[2]-half],
        [x,b[1],b[2]+half],[x,a[1],a[2]+half]].map{|p|p.map(&:mm)})
      f.reverse! if f.normal.x<0;f.pushpull(width.mm)
      g.entities.grep(Sketchup::Face).each{|face|face.material=material;face.back_material=material}
      raise "Invalid plumb-cut solid: #{name}" unless g.manifold?
      g.set_attribute(D,'length_mm',Math.sqrt((b[1]-a[1])**2+(b[2]-a[2])**2))
      g.set_attribute(D,'section_mm',[depth,width]);g.set_attribute(D,'end_cut','plumb')
      g
    end

    def member(parent,name,a,b,width,depth,material,tag,roll=0)
      a=Geom::Point3d.new(a.map(&:mm));b=Geom::Point3d.new(b.map(&:mm))
      axis=b-a;length=axis.length;raise 'Zero-length roof member' if length.to_mm<0.1
      axis.normalize!
      across=axis.parallel?(X_AXIS) ? Y_AXIS : X_AXIS
      up=axis.cross(across).normalize
      up.reverse! if up.z<0
      if roll!=0
        rotation=Geom::Transformation.rotation(ORIGIN,axis,roll.degrees)
        across=across.transform(rotation);up=up.transform(rotation)
      end
      points=[[-1,-1],[1,-1],[1,1],[-1,1]].map{|x,y|a.offset(across,x*width.mm/2).offset(up,y*depth.mm/2)}
      g=parent.entities.add_group;g.name=name;g.layer=Sketchup.active_model.layers[tag] || Sketchup.active_model.layers.add(tag)
      f=g.entities.add_face(points);f.reverse! if f.normal.dot(axis)<0;f.pushpull(length)
      g.entities.grep(Sketchup::Face).each{|face|face.material=material;face.back_material=material}
      raise "Invalid solid: #{name}" unless g.manifold?
      g.set_attribute(D,'length_mm',length.to_mm);g.set_attribute(D,'section_mm',[depth,width]);g
    end

    def build(m,values)
      return SkillionRoof.build(m,values) if values['roof_shape']=='Skillion'
      if values.fetch('ridge_axis','X')=='Y'
        r=values.fetch('footprint')
        local=values.merge('ridge_axis'=>'X','footprint'=>[0,0,r[3]-r[1],r[2]-r[0]])
        roof=build(m,local)
        roof.transform!(Geom::Transformation.translation([r[2].mm,r[1].mm,0])*Geom::Transformation.rotation(ORIGIN,Z_AXIS,90.degrees))
        stored=JSON.parse(roof.get_attribute(D,'gable_parameters_json')).merge('ridge_axis'=>'Y','footprint'=>r)
        roof.set_attribute(D,'gable_parameters_json',stored.to_json)
        return roof
      end
      p=DEFAULT.merge(values)
      p['construction'] ||= 'Trussed'
      p['end_shape'] ||= 'Both ends gabled'
      raise 'Unsupported roof construction' unless ['Trussed','Conventional — cut on site'].include?(p['construction'])
      raise 'Only both-gabled framing is implemented' unless p['end_shape']=='Both ends gabled'
      conventional=p['construction']=='Conventional — cut on site'
      p['chord_depth']=p.delete('truss_chord_depth') if !conventional && p.key?('truss_chord_depth')
      if conventional
        p['truss_chord_depth'] ||= p['chord_depth']
        {'rafter_depth'=>190.0,'ridge_depth'=>240.0,'ridge_width'=>35.0,'joist_depth'=>190.0,'collar_depth'=>90.0}.each do |key,default|
          p[key]=Float(p.fetch(key,default))
          raise "Invalid #{key}: use 20–600mm" unless p[key].finite? && p[key].between?(20,600)
        end
        p['chord_depth']=p['rafter_depth']
      end
      p['cover_type'] ||= 'Colorbond corrugated'
      raise 'Unknown roof covering type' unless ['Colorbond corrugated','Roof tiles','Asphalt shingles'].include?(p['cover_type'])
      shingle_cover = p['cover_type'] == 'Asphalt shingles'
      RoofDetails.validate_shingle_cover!(p) if shingle_cover
      p['blanket_mm']=Float(p.fetch('blanket_mm',55.0))
      raise 'Blanket thickness must be 1–200mm' unless p['blanket_mm'].finite? && p['blanket_mm'].between?(1,200)
      p['include_blanket']=p['cover_type']=='Colorbond corrugated'
      p['blanket_installed_mm']=Float(p.fetch('blanket_installed_mm',10.0))
      raise 'Installed blanket depth must be positive and no greater than nominal' unless p['blanket_installed_mm'].finite? && p['blanket_installed_mm']>0 && p['blanket_installed_mm']<=p['blanket_mm']
      p['gutter_projection_mm']=Float(p.fetch('gutter_projection_mm',50.0))
      p['gutter_lip_clearance_mm']=Float(p.fetch('gutter_lip_clearance_mm',10.0))
      p['eave_measurement_basis']='external finished wall face to fascia line; gutter excluded'
      raise 'Sheet projection must be 50–90mm into this generic gutter' unless p['gutter_projection_mm'].finite? && p['gutter_projection_mm'].between?(50,90)
      raise 'Gutter lip clearance must be 5–40mm' unless p['gutter_lip_clearance_mm'].finite? && p['gutter_lip_clearance_mm'].between?(5,40)
      p['show_blanket']=p.fetch('show_blanket',p.fetch('show_cover',true))
      DEFAULT.each{|k,v|next unless v.is_a?(Numeric);p[k]=Float(p[k]);raise "Invalid #{k}" unless p[k].finite? && p[k]>0}
      raise 'Pitch must be between 5 and 60 degrees' unless p['pitch'].between?(5,60)
      r=p.fetch('footprint').map{|v|Float(v)};base=Float(p.fetch('bearing_level'))
      raise 'Invalid footprint' unless r.size==4 && (r+[base]).all?(&:finite?) && r[2]>r[0] && r[3]>r[1]
      raise 'Member dimensions exceed roof size' if p['member_width']>=(r[2]-r[0])/2 || p['chord_depth']>=(r[3]-r[1])/4
      raise 'Too many members' if (r[2]-r[0])/p['spacing']>200 || (r[3]-r[1])/p['batten_spacing']>100
      t=Math.tan(p['pitch'].degrees);c=Math.cos(p['pitch'].degrees)
      x0,y0,x1,y1=r;middle=(y0+y1)/2;e=p['overhang'];half=(y1-y0)/2
      # Raised heel leaves both chords above the supporting wall plates.
      heel=conventional ? p['chord_depth']/c/2-p['chord_depth']/5 : p['chord_depth']+p['chord_depth']/c/2
      z=base+heel;ridge=z+half*t
      g=m.entities.add_group;g.name="SB #{p['construction']} roof — both ends gabled";TagStandard.container(g)
      wood=Catalogue.material(m,'SB Roof timber — provisional sections',[186,151,105])
      p['roof_material_id'] ||= RoofDetails.default_record('Colorbond corrugated').fetch('id')
      p['fascia_material_id'] ||= RoofDetails.default_record('Fascia').fetch('id')
      p['gutter_material_id'] ||= p['fascia_material_id']
      metal=RoofDetails.material_for(m,p,'fascia','SB Colorbond fascia')
      positions=[x0+p['member_width']/2];while positions.last+p['spacing']<x1-p['member_width']/2;positions<<positions.last+p['spacing'];end
      positions<<x1-p['member_width']/2 if x1-p['member_width']/2-positions.last>0.1
      if conventional
        conventional_frame(g,p,r,base,z,ridge,positions,wood)
      else
      positions.each_with_index do |x,i|
        truss=g.entities.add_group;truss.name="Truss #{i+1} — indicative Fink layout";truss.layer=m.layers['SB_ROOF_TRUSSES'] || m.layers.add('SB_ROOF_TRUSSES')
        lower=base+p['chord_depth']/2
        left=[x,y0,z];peak=[x,middle,ridge];right=[x,y1,z]
        plumb_member(truss,'Top chord left',[x,y0-e+10,z-(e-10)*t],peak,p['member_width'],p['chord_depth'],wood,'SB_ROOF_CHORDS')
        plumb_member(truss,'Top chord right',peak,[x,y1+e-10,z-(e-10)*t],p['member_width'],p['chord_depth'],wood,'SB_ROOF_CHORDS')
        member(truss,'Bottom chord',[x,y0,lower],[x,y1,lower],p['member_width'],p['chord_depth'],wood,'SB_ROOF_CHORDS')
        ql=[x,y0+half/2,z+half*t/2];qr=[x,y1-half/2,z+half*t/2]
        bl=[x,y0+half/2,lower];br=[x,y1-half/2,lower]
        [[left,bl],[bl,ql],[bl,peak],[peak,br],[qr,br],[br,right]].each_with_index do |(a,b),j|
          member(truss,"Web #{j+1}",a,b,p['member_width'],p['web_depth'],wood,'SB_ROOF_WEBS')
        end
      end
      end
      batten_shift=RoofAddedLayers.offset(p,'battens',face:'end',normal_z:c)/c
      blanket_shift=RoofAddedLayers.offset(p,'blanket',face:'end',normal_z:c)/c
      cover_shift=RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
      surface=p['chord_depth']/c/2+(shingle_cover ? 0.0 : p['batten_depth']/c)
      n=((half+e)/c/p['batten_spacing']).ceil
      (shingle_cover ? [] : [-1,1]).each do |side|
        (0..n).each do |j|
          inset=p['batten_width']/2+10
          distance=inset+(half+e-2*inset)*j/n;y=middle+side*distance
          member(g,"Roof batten #{side}:#{j+1}",[x0-e,y,ridge-distance*t+surface-p['batten_depth']/c/2+batten_shift],
            [x1+e,y,ridge-distance*t+surface-p['batten_depth']/c/2+batten_shift],p['batten_width'],p['batten_depth'],wood,'SB_ROOF_BATTENS',-side*p['pitch'])
        end
      end
      blanket_rise=p['include_blanket'] ? p['blanket_installed_mm']/c : 0.0
      if p['include_blanket'] && (!p['layer_stack'] || p.dig('roof_layer_enabled','roof_insulation_material_id')!=false)
        blanket=HipRoof.build(m,{'family'=>'gable','length_mm'=>x1-x0+2*e,'width_mm'=>y1-y0+2*e,
          'thickness_mm'=>blanket_rise,'pitch_degrees'=>p['pitch'],'origin_mm'=>[x0-e,y0-e,z-e*t+surface+blanket_rise+blanket_shift]})
        insulation=g.entities.add_instance(blanket.definition,blanket.transformation)
        insulation.name="Roof blanket insulation — nominal #{p['blanket_mm']}mm"
        insulation.layer=m.layers['SB_ROOF_BLANKET_INSULATION'] || m.layers.add('SB_ROOF_BLANKET_INSULATION')
        insulation.hidden=!p['show_blanket']
        foil=Catalogue.material(m,'SB Roof blanket — foil facing',[175,179,183])
        insulation.definition.entities.grep(Sketchup::Face).each{|f|f.material=foil;f.back_material=foil}
        insulation.set_attribute(D,'role','roof_blanket_insulation')
        insulation.set_attribute(D,'nominal_thickness_mm',p['blanket_mm'])
        insulation.set_attribute(D,'installed_modelling_depth_mm',p['blanket_installed_mm'])
        insulation.set_attribute(D,'scope','Compressed-depth modelling allowance; nominal thickness retained for costing; no certified R-value or compression calculation')
        m.entities.erase_entities(blanket)
      end
      sheet_extension=11+p['gutter_projection_mm']
      cover=HipRoof.build(m,{'family'=>'gable','length_mm'=>x1-x0+2*e,'width_mm'=>y1-y0+2*(e+sheet_extension),
        'thickness_mm'=>p['skin'],'pitch_degrees'=>p['pitch'],'origin_mm'=>[x0-e,y0-e-sheet_extension,z-(e+sheet_extension)*t+surface+blanket_rise+p['skin']+cover_shift]})
      copy=g.entities.add_instance(cover.definition,cover.transformation);copy.name='Roof covering — schematic metal';copy.layer=m.layers['SB_ROOF_COVERING'] || m.layers.add('SB_ROOF_COVERING')
      copy.hidden=!p['show_cover'];m.entities.erase_entities(cover)
      roofmat=RoofDetails.material_for(m,p,'roof','SB Roof covering')
      copy.definition.entities.grep(Sketchup::Face).each{|face|face.material=roofmat;face.back_material=roofmat}
      copy.name="Roof covering — #{p.fetch('cover_type','Colorbond corrugated')} texture envelope"
      [y0-e,y1+e].each{|y|member(g,'Eaves fascia',[x0-e,y,z-e*t-20],[x1+e,y,z-e*t-20],20,190,metal,'SB_ROOF_FASCIA')}
      [x0-e,x1+e].each do |x|
        member(g,'Barge left',[x,y0-e,z-e*t],[x,middle,ridge],20,190,metal,'SB_ROOF_FASCIA')
        member(g,'Barge right',[x,middle,ridge],[x,y1+e,z-e*t],20,190,metal,'SB_ROOF_FASCIA')
      end
      # Gable closures are part of this roof assembly, not patches on the wall.
      cladding=Catalogue.library_material(m,p['cladding_id'],'SB Gable cladding',[220,220,215])
      [x0-30,x1+15].each_with_index do |x,i|
        panel=g.entities.add_group;panel.name="Gable end #{i+1} cladding";panel.layer=m.layers['SB_ROOF_GABLE_CLADDING'] || m.layers.add('SB_ROOF_GABLE_CLADDING')
        f=panel.entities.add_face([[x,y0-30,base],[x,y1+30,base],[x,y1+30,z-30*t],[x,middle,ridge],[x,y0-30,z-30*t]].map{|pt|pt.map(&:mm)})
        f.reverse! if f.normal.x<0;f.pushpull(15.mm)
        panel.entities.grep(Sketchup::Face).each{|face|face.material=cladding;face.back_material=cladding}
      end
      [x0+p['member_width']/2,x1-p['member_width']/2].each do |x|
        y=y0+300
        while y<y1
          top=ridge-(y-middle).abs*t-p['chord_depth']/c/2
          member(g,'Gable vertical infill',[x,y,base],[x,y,top],p['member_width'],90,wood,'SB_ROOF_GABLE_FRAMING') if top>base+1
          y+=600
        end
      end
      RoofDetails.build(m,g,p,r,z,ridge,wood)
      p['eave_style'] ||= 'Square'
      EavesRidge.build(m,g,p,r,z,ridge)
      BargeCapping.build(m,g,p,r,z,ridge)
      {'kind'=>'gable_roof','roof_envelope_version'=>1,'gable_assembly_version'=>1,'gable_parameters_json'=>p.to_json,
        'requires_engineering_review'=>true,'scope'=>'Preliminary framing quantities only; spans, supports, connections, bracing and tie-downs require design',
        'truss_count'=>conventional ? 0 : positions.length,'rafter_pair_count'=>conventional ? positions.length : 0,'ridge_level_mm'=>ridge+surface+blanket_rise+p['skin']+cover_shift}.each{|k,v|g.set_attribute(D,k,v)}
      RoofAddedLayers.build(m,g,p,ordered_supported:true,ordered_outline:[[x0-e,y0-e],[x1+e,y0-e],[x1+e,y1+e],[x0-e,y1+e]])
      g
    end

    # Coupled framing prototype: ceiling joists tie opposing rafters; ridge is a board, not a load-bearing beam.
    def conventional_frame(g,p,r,base,z,ridge,positions,wood)
      x0,y0,x1,y1=r;mid=(y0+y1)/2;t=Math.tan(p['pitch'].degrees);c=Math.cos(p['pitch'].degrees)
      depth=p['chord_depth'];half_depth=depth/c/2;rw=p['ridge_width'];e=p['overhang']
      ridge_top=ridge+half_depth-rw/2*t
      member(g,'Ridge board — not a structural ridge beam',[x0,mid,ridge_top-p['ridge_depth']/2],[x1,mid,ridge_top-p['ridge_depth']/2],rw,p['ridge_depth'],wood,'SB_ROOF_RIDGE_BOARD')
      positions.each_with_index do |x,i|
        [false,true].each do |mirror|
          # A level seat at the wall plate with a vertical heel cut; remaining depth is 80% at the heel.
          outer=y0-e+10;inner=mid-rw/2
          seat_end=y0+(depth/5)/t
          raise 'Roof too narrow for rafter seat' if seat_end>=inner
          bottom=lambda{|y|z+(y-y0)*t-half_depth}
          top=lambda{|y|z+(y-y0)*t+half_depth}
          yz=[[outer,bottom.call(outer)],[y0,bottom.call(y0)],[y0,base],[seat_end,base],[inner,bottom.call(inner)],[inner,top.call(inner)],[outer,top.call(outer)]]
          yz.map!{|y,h|[y0+y1-y,h]} if mirror
          part=g.entities.add_group;part.name="Rafter #{i+1} #{mirror ? 'right' : 'left'} — birdsmouth allowance"
          part.layer=Sketchup.active_model.layers['SB_ROOF_RAFTERS'] || Sketchup.active_model.layers.add('SB_ROOF_RAFTERS')
          face=part.entities.add_face(yz.map{|y,h|[(x-p['member_width']/2).mm,y.mm,h.mm]})
          face.reverse! if face.normal.x<0;face.pushpull(p['member_width'].mm)
          part.entities.grep(Sketchup::Face).each{|f|f.material=wood;f.back_material=wood}
          raise 'Invalid rafter solid' unless part.manifold?
          part.set_attribute(D,'section_mm',[depth,p['member_width']]);part.set_attribute(D,'length_mm',(inner-outer)/c)
        end
        # Joist sits beside its rafter pair, on the wall plates; end pairs face inward.
        jx=x+(x>(x0+x1)/2 ? -1 : 1)*p['member_width']
        member(g,"Ceiling joist / rafter tie #{i+1}",[jx,y0,base+p['joist_depth']/2],[jx,y1,base+p['joist_depth']/2],p['member_width'],p['joist_depth'],wood,'SB_ROOF_CEILING_JOISTS')
        q=(mid-y0)/3
        member(g,"Collar tie #{i+1}",[jx,mid-q,ridge-q*t],[jx,mid+q,ridge-q*t],p['member_width'],p['collar_depth'],wood,'SB_ROOF_COLLAR_TIES')
      end
    end

    def start(wall=nil)
      m=Sketchup.active_model
      raise 'Exit group editing before placing a roof' if m.active_path
      # Existing toolbar commands can retain their original action until a
      # SketchUp restart. Route a selected footprint through the unified roof
      # setup here as well, so the old button cannot incorrectly ask for a
      # wall run when the user has supplied a roof face.
      if wall.nil? && m.selection.grep(Sketchup::Face).length == 1
        return CompoundRoof.launch
      end
      selected=m.selection.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='wall'}
      raise 'Select one enclosing wall run, not separate wall groups' if selected.size>1 && !wall
      wall ||= selected.first
      unless wall
        m.select_tool(ToolPalette::Picker.new('SBG Gable roof: click the enclosing upper wall run. Esc cancels.'){|path|
          target=path.find{|g|g.is_a?(Sketchup::Group) && g.get_attribute(D,'kind')=='wall'}
          if target
            UI.start_timer(0.1,false){if target.valid? && Sketchup.active_model==m;m.select_tool(nil);start(target);end}
          end
        });return
      end
      if m.entities.grep(Sketchup::Group).any?{|g|g.get_attribute(D,'gable_assembly_version') && JSON.parse(g.get_attribute(D,'gable_parameters_json'))['host_wall_pid']==wall.persistent_id}
        UI.messagebox('This wall run already has a gable roof. Use Edit to change it.');return
      end
      SlabTool.rectangle(wall)
      points=SegmentWalls.path(wall,:frame_outer)
      heights=(0...points.size-1).map{|i|SegmentWalls.parameters(wall,i)['wall_height_mm'].to_f}
      raise 'Roof needs level wall tops' unless heights.max-heights.min<0.01
      p={'footprint'=>[points.map(&:x).min.to_mm,points.map(&:y).min.to_mm,points.map(&:x).max.to_mm,points.map(&:y).max.to_mm],
        'bearing_level'=>points.first.z.to_mm+heights.first,'cladding_id'=>SegmentWalls.parameters(wall,0)['external_finish_material_id'],'host_wall_pid'=>wall.persistent_id}
      input=MeasurementUnits.inputbox(['Construction (skillion uses rafters)','Ridge direction (gable only)','Pitch (degrees)','Overhang (mm)','Wall-top height (mm) — detected','Roof shape / ends'],
        ['Trussed','Along red axis (X)',22.5,450,p['bearing_level'],'Both ends gabled'],['Trussed|Conventional — cut on site','Along red axis (X)|Along green axis (Y)','','','','Both ends gabled|Skillion'], 'SBG roof from selected walls', lengths: [3,4]);return unless input
      p.merge!('construction'=>input[0],'end_shape'=>input[5])
      p.merge!('ridge_axis'=>input[1].include?('(Y)') ? 'Y' : 'X','pitch'=>input[2],'overhang'=>input[3])
      if input[5]=='Skillion'
        p['roof_shape']='Skillion';p=SkillionRoof.settings(p);return unless p
      end
      raise 'Wall-top height is detected automatically; edit the walls to change it' unless Float(input[4])==p['bearing_level']
      m.select_tool(nil);m.selection.clear
      RoofLibrary.show(p) do |construction|
        SolidBuildingGroupBuild.with_operation('SBG framed roof'){|model|SkillionRoof.sync_walls(model,construction) if construction['roof_shape']=='Skillion';build(model,construction)}
      end
    rescue StandardError=>error
      UI.messagebox("SBG roof: #{error.message}")
    end

    def edit(group)
      p=JSON.parse(group.get_attribute(D,'gable_parameters_json'))
      p['construction'] ||= 'Trussed';p['end_shape'] ||= 'Both ends gabled'
      sections='Construction library|Construction and end shape|Dimensions and framing|Materials and gutters|Eaves quad'
      sections+='|Eaves and ridge' unless p['roof_shape']=='Skillion'
      section=UI.inputbox(['Edit section'],['Dimensions and framing'],[sections],'SBG roof');return unless section
      if section.first=='Construction library'
        return RoofLibrary.show(p) { |updated| queue_replace(group,updated,fit_walls:false) }
      end
      if section.first=='Eaves quad'
        options=EavesQuad.settings(p);return unless options
        return queue_replace(group,p.merge(options))
      end
      if section.first=='Construction and end shape'
        options=UI.inputbox(['Construction','Roof shape / ends','Ridge direction (gable only)'],[p['construction'],p['roof_shape']=='Skillion' ? 'Skillion' : p['end_shape'],p.fetch('ridge_axis','X')],['Trussed|Conventional — cut on site','Both ends gabled|Skillion','X|Y'],'SBG roof construction');return unless options
        update=p.merge('construction'=>options[0],'end_shape'=>'Both ends gabled','ridge_axis'=>options[2],'roof_shape'=>options[1]=='Skillion' ? 'Skillion' : 'Gable')
        if update['roof_shape']=='Skillion'
          update=SkillionRoof.settings(update);return unless update
        end
        return queue_replace(group,update)
      end
      if p['roof_shape']=='Skillion' && section.first!='Materials and gutters'
        update=SkillionRoof.settings(p);return unless update
        return queue_replace(group,update)
      end
      if section.first=='Eaves and ridge'
        settings=EavesRidge.settings(p);return unless settings
        return queue_replace(group,p.merge(settings))
      end
      if section.first=='Materials and gutters'
        settings=RoofDetails.finishes(p);return unless settings
        return queue_replace(group,p.merge(settings))
      end
      keys=%w[pitch overhang spacing chord_depth member_width web_depth batten_depth batten_width batten_spacing show_cover]
      labels=['Pitch (degrees)','Eave — finished wall face to fascia line (mm)','Truss spacing (mm)','Provisional chord depth (mm)','Member width (mm)','Provisional web depth (mm)','Batten depth (mm)','Batten width (mm)','Batten spacing (mm)','Show roof covering']
      if p['construction']=='Conventional — cut on site'
        keys=%w[pitch overhang spacing rafter_depth member_width ridge_depth ridge_width joist_depth collar_depth batten_depth batten_width batten_spacing show_cover]
        labels=['Pitch (degrees)','Eave — finished wall face to fascia line (mm)','Rafter / joist spacing (mm)','Rafter depth (mm)','Member width (mm)','Ridge board depth (mm)','Ridge board width (mm)','Ceiling joist depth (mm)','Collar tie depth (mm)','Batten depth (mm)','Batten width (mm)','Batten spacing (mm)','Show roof covering']
      end
      values=MeasurementUnits.inputbox(labels,keys.map{|k|k=='show_cover' ? (p[k] ? 'Yes' : 'No') : p[k]},keys.map{|k|k=='show_cover' ? 'Yes|No' : ''},'SBG gable roof — structural design unverified', lengths: keys.each_index.reject { |index| %w[pitch show_cover].include?(keys[index]) })
      return unless values
      update=p.merge(keys.zip(values).to_h);update['show_cover']=update['show_cover']=='Yes'
      queue_replace(group,update)
    end

    def queue_replace(group,update,fit_walls:true)
      m=Sketchup.active_model
      UI.start_timer(0.1,false) do
        next unless group.valid? && Sketchup.active_model==m && !m.active_path
        m.select_tool(nil);m.selection.clear
        begin
          SolidBuildingGroupBuild.with_operation('SBG edit roof') do |model|
            previous=JSON.parse(group.get_attribute(D,'gable_parameters_json'))
            update=SkillionRoof.normalise(update) if update['roof_shape']=='Skillion'
            SkillionRoof.sync_walls(model,update,previous) if fit_walls && (update['roof_shape']=='Skillion' || previous['roof_shape']=='Skillion')
            replacement=build(model,update)
            BuildingContext.stamp(replacement,BuildingContext.inherited(model,group))
            model.entities.erase_entities(group);model.selection.add(replacement)
          end
        rescue StandardError=>error
          UI.messagebox("SBG roof: #{error.message}")
        end
      end
    end
  end
end
