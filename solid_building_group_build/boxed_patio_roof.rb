# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'skillion_outline'
module SolidBuildingGroupBuild
  module BoxedPatioRoof
    extend self
    D = 'solid_building_group_build'
    FINISHES = ['Rendered cladding', 'Cladding', 'Brick'].freeze

    def inset(poly, distance)
      area = poly.each_with_index.sum { |a,i| b=poly[(i+1)%poly.size]; a[0]*b[1]-b[0]*a[1] }
      lines = poly.each_with_index.map do |a,i|
        b=poly[(i+1)%poly.size]; dx=b[0]-a[0]; dy=b[1]-a[1]; len=Math.hypot(dx,dy)
        raise 'Duplicate footprint corner' if len < 1
        n=[-dy/len,dx/len].map { |v| area>0 ? v : -v }
        [Geom::Point3d.new(a[0]+n[0]*distance,a[1]+n[1]*distance,0),Geom::Vector3d.new(dx,dy,0)]
      end
      result=lines.each_index.map do |i|
        pt=Geom.intersect_line_line(lines[(i-1)%lines.size],lines[i])
        raise 'Remove collinear corners from the footprint' unless pt
        [pt.x.to_f,pt.y.to_f]
      end
      poly.each_index do |i|
        j=(i+1)%poly.size
        dot=(result[j][0]-result[i][0])*(poly[j][0]-poly[i][0])+(result[j][1]-result[i][1])*(poly[j][1]-poly[i][1])
        raise 'Footprint too narrow for the surround and gutter' unless dot>1
      end
      result
    end

    def settings(p)
      keys=%w[pitch ceiling_mm band_depth_mm surround_width_mm finish spacing gutter_width_mm gutter_depth_mm]
      colours=RoofDetails.choices('Colorbond corrugated')
      if LibraryAdapter.us_residential?
        colours+=LibraryAdapter.materials_for('roof.covering').select { |row| row['gable_shingle_covering']==true }
      end
      colours=RoofLibrary.retain_selected(colours,[p['roof_material_id']])
      colour=colours.find { |row|row['id']==p['roof_material_id'] } || colours.find { |row|row['name'].include?('Monument') } || colours.first
      values=MeasurementUnits.inputbox(['Roof pitch (degrees)','Ceiling level Z (mm)','Surround height above ceiling (mm)','Surround width (mm)','Surround finish','Rafter spacing (mm)','Box gutter width (mm)','Box gutter depth (mm)','Roof and capping colour'],keys.map { |k|p[k] }+[colour['name']],['','','','',FINISHES.join('|'),'','','',colours.map { |row|row['name'] }.join('|')],'SBG boxed patio roof — test', lengths: [1,2,3,5,6,7])
      return unless values
      p.merge(keys.zip(values.first(keys.length)).to_h).merge('roof_material_id'=>colours.find { |row|row['name']==values.last }.fetch('id'))
    end

    def start(face, edge)
      m=Sketchup.active_model
      raise 'Exit group editing first' if m.active_path
      points=face.outer_loop.vertices.map(&:position)
      CompoundRoof.validate_perimeter!(face,points)
      poly=CompoundRoof.orthogonal_outline_mm(points)
      index=face.outer_loop.edges.index(edge)
      raise 'Select an outside footprint edge' unless index
      a=poly[index]; b=poly[(index+1)%poly.size]
      axis=(a[0]-b[0]).abs<0.1 ? 0 : 1
      area=poly.each_with_index.sum { |v,i|q=poly[(i+1)%poly.size];v[0]*q[1]-q[0]*v[1] }
      n=[-(b[1]-a[1]),b[0]-a[0]].map { |v|area>0 ? v : -v }
      sign=n[axis]>0 ? 1 : -1
      extreme=poly.map { |v|v[axis] }.public_send(sign>0 ? :min : :max)
      raise 'Choose an outermost low edge so the whole roof drains toward it' unless (a[axis]-extreme).abs<0.1
      low_edges=poly.each_index.select { |i| (poly[i][axis]-extreme).abs<0.1 && (poly[(i+1)%poly.size][axis]-extreme).abs<0.1 }
      raise 'This test version needs one continuous low gutter edge' unless low_edges==[index]
      bearing=begin
        guide = face.parent.respond_to?(:instances) ? face.parent.instances.first : face.parent
        traced_level_id = guide.get_attribute(D,'level_id') if guide.respond_to?(:get_attribute)
        Float(CompoundRoof.detect_wall_context(m,points,traced_level_id).fetch('bearing_z_mm'))
      rescue StandardError
        points.first.z.to_mm
      end
      p={'outline_mm'=>poly,'low_edge_index'=>index,'slope_axis'=>axis,'slope_sign'=>sign,'pitch'=>5.0,'ceiling_mm'=>bearing,'band_depth_mm'=>900.0,'surround_width_mm'=>120.0,'finish'=>FINISHES.first,'rafter_depth'=>190.0,'spacing'=>600.0,'gutter_width_mm'=>250.0,'gutter_depth_mm'=>100.0}
      p=settings(p); return unless p
      RoofLibrary.show(p,cover_control:false,blanket_control:false,finish_controls:false) do |construction|
        create_with_construction(m,construction)
      end
    rescue StandardError=>e
      UI.messagebox("SBG boxed patio roof: #{e.message}")
    end

    def create_with_construction(m,p)
      SolidBuildingGroupBuild.with_operation('SBG boxed patio roof') do |model|
        roof=build(model,p)
        level=SlabStage.active_level(model) rescue nil
        if level
          roof.set_attribute(D,'external_envelope_level_id',level['id'])
          tag=model.layers[TraceSetup.model_level_tag_name(level['id'])];roof.layer=tag if tag
        end
        model.selection.clear;model.selection.add(roof)
      end
    rescue StandardError=>e
      UI.messagebox("SBG boxed patio roof: #{e.message}")
    end

    def rafter_section(values)
      identity = values['roof_framing_material_id']
      if identity.to_s.empty?
        depth = values.fetch('rafter_depth', 190)
        width = values.fetch('member_width', 45)
        record = LibraryAdapter.framing_section(depth, width, family: 'LVL') ||
          LibraryAdapter.framing_section(depth, width)
      else
        record = ProjectLibrary.material_records.find do |row|
          row['id'] == identity && Array(row['sbg_targets']).include?('roof.framing')
        end
      end
      dimensions = LibraryAdapter.section_dimensions(record) if record
      unless dimensions && dimensions.all? { |value| value.finite? && value.positive? }
        raise 'Choose an available roof framing section with a depth and width.'
      end
      [record, *dimensions]
    end

    def build(model,values)
      p=values.dup
      framing, p['rafter_depth'], p['member_width'] = rafter_section(p)
      p['roof_framing_material_id'] = framing.fetch('id')
      %w[pitch ceiling_mm band_depth_mm surround_width_mm rafter_depth spacing gutter_width_mm gutter_depth_mm].each do |k|
        p[k]=Float(p.fetch(k));raise "Invalid #{k}" unless p[k].finite?
        raise "#{k} must be positive" if k!='ceiling_mm' && p[k]<=0
      end
      raise 'Roof pitch must be 5–30 degrees' unless p['pitch'].between?(5,30)
      raise 'Unknown surround finish' unless FINISHES.include?(p['finish'])
      poly=p.fetch('outline_mm');wall=inset(poly,p['surround_width_mm']);inner=inset(poly,p['surround_width_mm']+p['gutter_width_mm'])
      ceiling=p['ceiling_mm'];top=ceiling+p['band_depth_mm'];axis=p['slope_axis'];sign=p['slope_sign']
      reference=inner.map { |pt|pt[axis] }.public_send(sign>0 ? :min : :max)
      rise=wall.map { |pt|sign*(pt[axis]-reference) }.max*Math.tan(p['pitch'].degrees)
      # Ceiling top + 90mm joist + 20mm clear air, then the actual normal
      # roof build-up: 190mm (or selected depth) rafter, 35mm batten,
      # 10mm compressed blanket and 5mm sheet. The gutter is checked
      # independently; its depth must not be counted above the rafters.
      cosine=Math.cos(p['pitch'].degrees)
      ceiling_frame_top=ceiling+100
      framing_minimum=ceiling_frame_top+20+(p['rafter_depth']+50)/cosine
      gutter_minimum=ceiling_frame_top+20+p['gutter_depth_mm']+15
      covering=LibraryAdapter.texture_record(p['roof_material_id']) if p['roof_material_id']
      shingle_cover=covering && covering['gable_shingle_covering']==true
      roof_z=[framing_minimum,gutter_minimum].max
      required=roof_z-ceiling+rise+20
      raise "This roof needs at least #{required.ceil}mm surround height with the selected pitch, fall direction and framing. Entered: #{p['band_depth_mm'].round}mm." if !shingle_cover && required>p['band_depth_mm']+0.01
      p['automatic_roof_reference_z_mm']=roof_z
      p['minimum_surround_height_mm']=required
      roof_level=lambda { |pt|roof_z+Math.tan(p['pitch'].degrees)*sign*(pt[axis]-reference) }
      params={'name'=>'SB Boxed patio roof','roof_outline_mm'=>inner,'slope_axis'=>axis,'slope_sign'=>sign,'pitch'=>p['pitch'],'roof_reference_z_mm'=>roof_z,'roof_reference_coordinate_mm'=>reference,'edge_eaves_mm'=>inner.map { 0.0 },'bearing_level'=>ceiling+10,'construction'=>'Conventional — cut on site','framing_family'=>'LVL','rafter_depth'=>p['rafter_depth'],'spacing'=>p['spacing'],'include_eaves'=>false,'include_gutters'=>false,'boxed_surround'=>true}
      params.merge!(p.slice('roof_insulation_material_id','blanket_mm','blanket_installed_mm','roof_insulation_applied'))
      params.merge!(p.slice(*RoofLibrary::KEYS)) if p['layer_stack']
      params['roof_material_id']=p['roof_material_id'] if p['roof_material_id']
      params['cover_type']='Asphalt shingles' if shingle_cover
      params[RoofCeilingLining::KEY] = p[RoofCeilingLining::KEY] if p[RoofCeilingLining::KEY]
      params['member_width'] = p['member_width']
      params['roof_framing_material_id'] = p['roof_framing_material_id']
      if p['layer_stack']
        native=SkillionOutline.normalise(params)
        cover_lift=RoofAddedLayers.offset(native,'covering',face:'end',normal_z:cosine)/cosine
        if shingle_cover
          cover_lift-=(native['blanket_installed_mm']+native['batten_depth'])/cosine
          roof_z=[framing_minimum,gutter_minimum-cover_lift].max
          params['roof_reference_z_mm']=roof_z
          p['automatic_roof_reference_z_mm']=roof_z
          required=roof_z-ceiling+rise+20
        end
        stack=RoofAddedLayers.stack(native,normal_z:cosine)
        finish_lift=cover_lift+(stack['end_mm']-stack['layers']['covering']['end_mm'])/cosine
        required+=finish_lift
        raise "The physical roof build-up needs at least #{required.ceil}mm surround height." if required>p['band_depth_mm']+0.01
        p['minimum_surround_height_mm']=required
        roof_level=lambda{|pt|roof_z+cover_lift+Math.tan(p['pitch'].degrees)*sign*(pt[axis]-reference)}
      end
      g=SkillionOutline.build(model,params,framing_record:framing)
      g.set_attribute(D,'kind','boxed_patio_roof');g.set_attribute(D,'boxed_patio_parameters_json',p.to_json)
      metal = if shingle_cover
                RoofFinish.plain_material(model, RoofDetails.material_for(model,params,'fascia','SB Boxed roof metal',RoofDetails.default_record('Fascia')&.fetch('id')))
              else
                RoofFinish.plain_material(model, RoofDetails.material_for(model,params,'roof','SB Boxed roof metal',SkillionOutline.normalise(params)['roof_material_id']))
              end
      lining=Catalogue.material(model,'SB Boxed patio ceiling',[235,235,230])
      skin=Catalogue.material(model,"SB Boxed patio #{p['finish']}",p['finish']=='Brick' ? [154,91,65] : [220,218,208])
      wood=Catalogue.material(model,'SB Boxed patio framing',[181,142,92])
      EavesRidge.sheet(g,'SBG level patio ceiling',wall.map { |pt|pt+[ceiling] },10,lining,'SB_ROOF_EAVES')
      # Mitred segment prisms preserve the traced outer corners.
      poly.each_index do |i|
        j=(i+1)%poly.size;strip=[poly[i],poly[j],wall[j],wall[i]]
        if p['finish']=='Brick'
          RoofFinish.folded(g,'SBG masonry surround',[ceiling,top].map { |z|strip.map { |pt|pt+[z] } },skin,'SB_ROOF_GABLE_CLADDING')
        else
          outer_skin=inset(poly,8)
          panel=[poly[i],poly[j],outer_skin[j],outer_skin[i]]
          RoofFinish.folded(g,'SBG clad surround',[ceiling,top].map { |z|panel.map { |pt|pt+[z] } },skin,'SB_ROOF_GABLE_CLADDING')
          inside_skin=inset(poly,p['surround_width_mm']-8)
          panel=[inside_skin[i],inside_skin[j],wall[j],wall[i]]
          RoofFinish.folded(g,'SBG inner surround lining',[ceiling,top].map { |z|panel.map { |pt|pt+[z] } },skin,'SB_ROOF_GABLE_CLADDING')
          a=poly[i].zip(wall[i]).map { |x,y|(x+y)/2 };b=poly[j].zip(wall[j]).map { |x,y|(x+y)/2 }
          [ceiling+22.5,top-22.5].each { |z|SkillionOutline.member(g,'SBG surround plate',a+[z],b+[z],90,45,wood,'SB_ROOF_RAFTERS') }
          len=Math.hypot(b[0]-a[0],b[1]-a[1]);count=[(len/600).ceil,1].max
          (0..count).each do |k|
            pt=[a[0]+(b[0]-a[0])*k/count,a[1]+(b[1]-a[1])*k/count]
            GableRoof.member(g,'SBG surround stud',pt+[ceiling+45],pt+[top-45],45,90,wood,'SB_ROOF_RAFTERS')
          end
        end
        RoofFinish.folded(g,'SBG surround capping',[top,top+1].map { |z|strip.map { |pt|pt+[z] } },metal,'SB_ROOF_BARGE_CAPPING')
        # Close the roof margins with folded aprons instead of leaving the
        # gutter reservation open around the other sides of the roof.
        unless i==p['low_edge_index']
          EavesRidge.sheet(g,'SBG roof surround apron',[wall[i],wall[j],inner[j],inner[i]].map { |pt|pt+[roof_level.call(pt)] },1,metal,'SB_ROOF_BARGE_CAPPING')
          EavesRidge.sheet(g,'SBG apron wall upstand',[wall[i]+[roof_level.call(wall[i])],wall[j]+[roof_level.call(wall[j])],wall[j]+[top],wall[i]+[top]],1,metal,'SB_ROOF_BARGE_CAPPING')
        end
      end
      # Level ceiling joists are independent of the sloping roof rafters.
      cross=1-axis
      SkillionOutline.stations(*wall.map { |pt|pt[cross] }.minmax,45,600).each do |at|
        SkillionOutline.strips(wall,at,cross,45).each do |lo,hi|
          a=[0.0,0.0];b=a.dup;a[cross]=b[cross]=at;a[axis]=lo+2;b[axis]=hi-2
          SkillionOutline.member(g,'SBG ceiling joist',a+[ceiling+55],b+[ceiling+55],45,90,wood,'SB_ROOF_TRUSSES')
        end
      end
      i=p['low_edge_index'];j=(i+1)%poly.size;a=wall[i];b=wall[j]
      len=Math.hypot(b[0]-a[0],b[1]-a[1]);normal=[- (b[1]-a[1])/len,(b[0]-a[0])/len]
      area=poly.each_with_index.sum { |v,k|q=poly[(k+1)%poly.size];v[0]*q[1]-q[0]*v[1] };normal.map! { |v|-v } if area<0
      width=p['gutter_width_mm'];depth=p['gutter_depth_mm'];lip=roof_z-15+(cover_lift || 0.0)
      section=[[0,lip],[0,lip-depth],[width,lip-depth],[width,lip],[width-1,lip],[width-1,lip-depth+1],[1,lip-depth+1],[1,lip]]
      profiles=[a,b].map { |pt|section.map { |u,z|[pt[0]+normal[0]*u,pt[1]+normal[1]*u,z] } }
      RoofFinish.folded(g,'SBG internal box gutter',profiles,metal,'SB_ROOF_GUTTERS')
      g.entities.grep(Sketchup::Group).each do |part|
        part.layer=TagStandard.ensure_tag(model,'SB_PATIO_TIMBER') if %w[SB_ROOF_RAFTERS SB_ROOF_BATTENS SB_ROOF_TRUSSES].include?(part.layer.name)
      end
      g.set_attribute(D,'scope','Test boxed roof assembly; structural supports, gutter drainage/outlets and fabrication details require review')
      recipe=JSON.parse(g.get_attribute(D,'gable_parameters_json')).merge(p.slice(*RoofLibrary::KEYS))
      RoofAddedLayers.build(model,g,recipe) unless p['layer_stack']
      g
    end

    def edit(group)
      p=JSON.parse(group.get_attribute(D,'boxed_patio_parameters_json'));p=settings(p);return unless p
      RoofLibrary.show(p,cover_control:false,blanket_control:false,finish_controls:false,ceiling_roof:group) { |construction| replace_with_construction(group,construction) }
    rescue StandardError=>e
      UI.messagebox("SBG boxed patio roof edit: #{e.message}")
    end

    def replace_with_construction(group,p)
      raise 'The original roof no longer exists' unless group.valid?
      SolidBuildingGroupBuild.with_operation('SBG edit boxed patio roof') do |m|
        states=m.pages.map { |page|[page,page.get_drawingelement_visibility(group)] }
        replacement=build(m,p);replacement.transformation=group.transformation;replacement.layer=SkillionOutline.container_layer(m,group.layer.name);replacement.hidden=group.hidden?
        BuildingContext.stamp(replacement,BuildingContext.inherited(m,group))
        %w[external_envelope_level_id].each { |k|replacement.set_attribute(D,k,group.get_attribute(D,k)) }
        states.each { |page,visible|page.set_drawingelement_visibility(replacement,visible) }
        group.erase!;m.selection.clear;m.selection.add(replacement)
      end
    rescue StandardError=>e
      UI.messagebox("SBG boxed patio roof edit: #{e.message}")
    end
  end
end
