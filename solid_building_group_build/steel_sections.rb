require 'uri'

module SolidBuildingGroupBuild
  module SteelSections
    extend self

    # Published flange thicknesses for the existing Australian UB catalogue.
    # Steel Solutions, Universal Beam (UB), steel-beams.pdf.
    UB_FLANGE_MM = {
      '150UB14'=>7, '150UB18'=>9.5, '180UB16.1'=>7, '180UB18.1'=>8, '180UB22.2'=>10,
      '200UB18.2'=>7, '200UB22.3'=>7.8, '200UB25.4'=>7.8, '200UB29.8'=>9.6,
      '250UB25.7'=>8, '250UB31.4'=>8.6, '250UB37.3'=>10.9,
      '310UB32'=>8, '310UB40.4'=>10.2, '310UB46.2'=>11.8,
      '360UB44.7'=>9.7, '360UB50.7'=>11.5, '360UB56.7'=>13,
      '410UB53.7'=>10.9, '410UB59.7'=>12.8,
      '460UB67.1'=>12.7, '460UB74.6'=>14.5, '460UB82.1'=>16, '530UB82'=>13.2
    }.freeze

    def australian_starter_records
      [
        ['150pfc','150 PFC','Steel C-channel','Channels',75,150,6,9.5,
         'https://www.infrabuild.com/wp-content/uploads/sites/8/2019/01/structural-steel-in-housing.pdf'],
        ['ea-40-40-6','40 x 40 x 6 Equal Angle','Steel angle','Angles',40,40,6,nil,
         'https://www.infrabuild.com/steel/products/bar-sections/equal-angles-merchant-bar/'],
        ['tee-200-200-6','200 x 200 x 6 Welded T-section','Steel T-section','Structural tees',200,200,6,6,
         'https://galintel.com.au/traditional-t-bar/'],
        ['flat-50-6','50 x 6 Flat Bar','Steel flat bar','Flat bars',50,6,nil,nil,
         'https://www.infrabuild.com/steel/products/bar-sections/flat-bar-merchant-bar/']
      ].map do |key,name,type,group,width,depth,web,flange,source|
        {'id'=>"au.steel.#{key}",'name'=>name,'brand'=>'Generic AU steel','category'=>'Steel',
         'subgroup'=>group,'source'=>source,'sbg_targets'=>[],'country'=>'AU','origin'=>'imported',
         'currency'=>'AUD','dimension_units'=>'mm','width'=>width,'height'=>depth,
         'section_width_mm'=>width,'section_depth_mm'=>depth,'steel_section_type'=>type,
         'thickness'=>web || depth,'web_thickness_mm'=>web,'flange_thickness_mm'=>flange,
         'notes'=>'Nominal section dimensions. The model uses a schematic profile.'}.compact
      end
    end
    def catalogue
      LibraryAdapter.texture_materials.filter_map { |record| section_spec(record) }
    end

    def section_spec(record)
      return if record['reference_only'] == true
      name=record['name'];meta=record['meta'] || {}
      catalogue_type = record['steel_section_type']
      type=catalogue_type || case name
      when /Universal Beam|Universal Column|\A\d+(?:UB|UC)/ then 'Steel I-section'
      when /\bPFC\b/ then 'Steel C-channel'
      when /\bRHS\b|\bSHS\b/ then 'Steel RHS/SHS'
      when /Equal Angle|Unequal Angle/ then 'Steel angle'
      when /T-Bar/ then 'Steel T-section'
      when /Flat Bar/ then 'Steel flat bar'
      end
      return unless type
      dims=meta.transform_values{|v|v.to_s.to_l.to_mm rescue nil}
      w=dims['steel/width'];h=dims['steel/height'];t=dims['steel/web_thickness'] || dims['steel/thickness'];f=dims['steel/flange_thickness'] || UB_FLANGE_MM[name] || t
      if catalogue_type
        w, h = record.values_at('section_width_mm', 'section_depth_mm')
        t = record['nominal_wall_thickness_mm'] || record['web_thickness_mm']
        f = record['flange_thickness_mm'] || t
      end
      t ||= name[/\A[\d.]+x[\d.]+x([\d.]+)\s+(?:RHS|SHS)/,1]&.to_f
      h ||= t if type=='Steel flat bar'
      needed=[w,h];needed<<t unless type=='Steel flat bar';needed<<f if ['Steel I-section','Steel C-channel','Steel T-section'].include?(type)
      return unless needed.all?{|v|v && v.finite? && v>0}
      return if type!='Steel flat bar' && 2*t>=[w,h].min
      {'type'=>type,'width_mm'=>w,'depth_mm'=>h,'web_mm'=>t,'flange_mm'=>f,'lip_mm'=>record['return_lip_mm'],'catalogue_name'=>name,'material_id'=>record['id']}.compact
    end

    def finish_member(model,group,record,fallback)
      id=record.fetch('id')
      path=LibraryAdapter.catalogue_asset_file('steel_identification',"#{id}.png") if id.match?(/\A[a-zA-Z0-9._-]+\z/)
      faces=group.entities.grep(Sketchup::Face)
      unless path && File.file?(path)
        faces.each { |face| face.material=fallback; face.back_material=fallback }
        return
      end

      dictionary='solid_building_group_build'
      grey=Catalogue.material(model,"SBG steel finish #{id}",[165,175,182])
      grey.set_attribute(dictionary,'library_material_id',id)
      marked=model.materials["SBG steel identification #{id}"] || model.materials.add("SBG steel identification #{id}")
      marked.texture=path unless marked.texture
      marked.set_attribute(dictionary,'library_material_id',id)
      faces.each do |face|
        face.material=grey
        face.back_material=grey
        next if face.normal.parallel?(Z_AXIS)

        points=face.vertices.map(&:position)
        base=points.select { |point| point.z.abs<0.001 }
        next unless base.size==2

        edge=base[1]-base[0]
        next if edge.length<20.mm

        origin=base[0]
        across=edge.normalize
        axis=face.normal.cross(across)
        if axis.dot(Z_AXIS)<0
          origin=base[1]
          across.reverse!
        end
        height=[edge.length,80.mm].min
        face.material=marked
        face.position_material(marked,[
          origin,Geom::Point3d.new(0,0,0),
          origin.offset(Z_AXIS,450.mm),Geom::Point3d.new(1,0,0),
          origin.offset(across,height),Geom::Point3d.new(0,1,0)
        ],true)
      end
    end

    def preview(record)
      spec = section_spec(record)
      return unless spec && defined?(StructuralTool)

      outline = StructuralTool.section(spec)
      if spec['type']=='Steel RHS/SHS'
        half_width = (spec.fetch('width_mm')/2-spec.fetch('web_mm')).mm
        half_depth = (spec.fetch('depth_mm')/2-spec.fetch('web_mm')).mm
        hole = [[-half_width,-half_depth],[half_width,-half_depth],[half_width,half_depth],[-half_width,half_depth]]
      end
      scale = 100.0/[spec.fetch('width_mm').mm,spec.fetch('depth_mm').mm].max
      path = [outline,hole].compact.map do |polygon|
        points = polygon.map { |x,y| "#{(100+x*scale).round(3)},#{(65-y*scale).round(3)}" }
        "M#{points.join(' L')} Z"
      end.join(' ')
      svg = %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 130"><rect width="200" height="130" fill="#edf2f4"/><path d="#{path}" fill="#8496a0" stroke="#354b58" fill-rule="evenodd"/></svg>)
      'data:image/svg+xml,' + URI.encode_www_form_component(svg).gsub('+','%20')
    rescue ArgumentError
      nil
    end
  end
end
