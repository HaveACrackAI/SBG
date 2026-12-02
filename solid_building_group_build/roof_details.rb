# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'gutter_run'
module SolidBuildingGroupBuild
  module RoofDetails
    extend self
    D='solid_building_group_build'
    # Indicative screen colours only; confirm physical manufacturer samples.
    COLOURS={'Monument'=>[54,57,59],'Basalt'=>[95,95,93],'Classic Cream'=>[222,208,166],
      'Cottage Green'=>[52,70,55],'Cove'=>[152,147,133],'Deep Ocean'=>[54,66,76],
      'Dune'=>[184,178,167],'Evening Haze'=>[190,185,166],'Gully'=>[127,122,108],
      'Ironstone'=>[73,77,84],'Jasper'=>[108,97,83],'Mangrove'=>[101,105,82],
      'Manor Red'=>[112,53,45],'Night Sky'=>[37,38,39],'Pale Eucalypt'=>[123,135,110],
      'Paperbark'=>[204,191,166],'Shale Grey'=>[184,186,181],'Southerly'=>[210,209,203],
      'Surfmist'=>[224,224,210],
      'Terrain'=>[139,79,54],'Wallaby'=>[126,120,111],'Windspray'=>[146,153,150],
      'Woodland Grey'=>[80,84,75]}.freeze
    def choices(type)
      if LibraryAdapter.us_residential?
        target = {'Fascia'=>'roof.fascia','Gutter'=>'roof.gutter'}.fetch(type,'roof.covering')
        records = LibraryAdapter.materials_for(target)
        records = records.select { |record| record['subgroup'] == (type == 'Roof tiles' ? 'Roof Tiles' : 'Metal Sheeting') } if target == 'roof.covering'
        return records.uniq { |record| record['name'] }.sort_by { |record| record['name'] }
      end
      pattern=case type
      when 'Roof tiles' then /\ABristile Roofing /
      when 'Fascia' then /\AStramit (?!Galvanized|Zincalume).+ Fascia\z/
      else /\AStramit Corrugated (?!Galvanized|Zincalume).+ \(0\.42\)\z/
      end
      LibraryAdapter.texture_materials.select do |record|
        targets=Array(record['sbg_targets'])
        current=case type
        when 'Roof tiles' then record['brand']=='Monier' && record['subgroup']=='Roof Tiles'
        when 'Fascia' then record['brand']=='LYSAGHT' && targets.include?('roof.fascia')
        else record['brand']=='LYSAGHT' && record['subgroup']=='Metal Sheeting' && targets.include?('roof.covering')
        end
        current || record['name'].match?(pattern)
      end.uniq{|v|v['name']}.sort_by{|v|v['name']}
    end
    def default_record(type)
      records=choices(type)
      records.find{|record|record['name'].include?('Monument')} ||
        records.find{|record|record['name']=='LYSAGHT CUSTOM ORB 0.42 mm'} || records.first
    end
    def material_for(model,parameters,slot,fallback,default_id=nil)
      id=parameters[slot+'_material_id'] || default_id
      colour=parameters[slot+'_colour_id']
      if colour=='match_roof'
        roof_record=LibraryAdapter.texture_record(parameters['roof_material_id'])
        if roof_record && roof_record['subgroup']=='Roof Tiles'
          colour=nil
        else
          roof=material(model,parameters['roof_material_id'],'SB Roof covering',parameters['roof_colour_id'])
          colour='#'+roof.color.to_a.first(3).map{|channel|channel.to_i.to_s(16).rjust(2,'0')}.join
        end
      elsif %w[barge capping].include?(slot) && (parameters[slot+'_material_id'].to_s.empty? || id==parameters['roof_material_id'])
        colour=parameters['roof_colour_id']
      end
      material(model,id,fallback,colour)
    end

    def material(m,id,fallback,colour_choice=nil)
      record=LibraryAdapter.texture_record(id)
      if !colour_choice.to_s.empty? && record && record['subgroup']!='Roof Tiles'
        if colour_choice.match?(/\A#[0-9a-fA-F]{6}\z/)
          rgb=colour_choice.delete_prefix('#').scan(/../).map{|hex|hex.to_i(16)}
          label=colour_choice.upcase
        else
          colour_record=LibraryAdapter.texture_record(colour_choice)
          raise 'Selected roof colour is unavailable. Choose it again from Colours.' unless colour_record && colour_record['category']=='Colours'
          rgb=colour_record['material_rgb'] || colour_record.fetch('colour').delete_prefix('#').scan(/../).map{|hex|hex.to_i(16)}
          label=colour_record['name']+' '+rgb.map{|channel|channel.to_i.to_s(16).rjust(2,'0')}.join
        end
        source=material(m,id,fallback)
        name=source.name+' — '+label+' [roof colour]'
        result=m.materials[name]
        unless result
          result=m.materials.add(name)
          if source.texture
            result.texture=source.texture.filename
            result.texture.size=[source.texture.width,source.texture.height]
          end
          result.alpha=source.alpha
          result.color=Sketchup::Color.new(*rgb)
          result.set_attribute(D,'library_material_id',id)
          result.set_attribute(D,'colour_material_id',colour_choice)
          result.set_attribute(D,'library_texture_path',record['texture_path']) if record['texture_path']
        end
        return result
      end
      colour=record && COLOURS.find{|name,rgb|record['name'].include?(name)}
      # Fascia artwork is a monochrome profile diagram: do not tile it on steel.
      if colour && record['name'].include?('Fascia')
        mat=Catalogue.material(m,"SB Colorbond #{colour.first} — indicative",colour.last)
        mat.set_attribute(D,'library_material_id',id);return mat
      end
      material_name=record && "SBG #{record['name']}"
      material_name += " #{record['id'].split('.').last}" if material_name && record['tint_rgb']
      existing=material_name && m.materials[material_name]
      mat=Catalogue.library_material(m,id,fallback,[54,57,59]);mat.color=Sketchup::Color.new(*colour.last) if colour && !existing;mat
    end
    def validate_shingle_cover!(p)
      record = LibraryAdapter.texture_record(p['roof_material_id'])
      raise 'Choose a supported asphalt shingle product.' unless record && record['gable_shingle_covering'] == true
      raise 'This asphalt shingle requires a roof slope of at least 2:12.' if Math.tan(p['pitch'].degrees) + 1e-9 < 2.0/12.0
      order = Array(p.dig('layer_stack','order'))
      frame_index = order.index('frame')
      cover_index = order.index('covering')
      sheathing = Array(p['roof_recorded_layers']).any? do |layer|
        deck_index = order.index(layer['id'])
        layer['role'] == 'sheathing' && layer['enabled'] != false && layer['representation'] == 'drawn' &&
          layer['physical'] == true && layer['thickness_mm'].to_f >= 9.525 &&
          frame_index && deck_index && cover_index && deck_index.between?(frame_index+1, cover_index-1) &&
          Array(LibraryAdapter.texture_record(layer['material_id']).to_h['sbg_targets']).include?('roof.sheathing')
      end
      raise 'Add a drawn structural roof deck before building this shingle roof.' unless p['layer_stack'] && sheathing
    end

    def finishes(p)
      types = ['Colorbond corrugated', 'Roof tiles']
      supported_shingle = p.fetch('roof_shape','Gable') == 'Gable' || (p['roof_shape'] == 'Skillion' && !p['boxed_surround'])
      shingles = if LibraryAdapter.us_residential? && supported_shingle
                   LibraryAdapter.texture_materials(['Roofing']).select { |record| record['gable_shingle_covering'] == true }
                 else
                   []
                 end
      types << 'Asphalt shingles' unless shingles.empty?
      type=UI.inputbox([shingles.empty? ? 'Roof type — metal or tiles' : 'Roof type'],[p.fetch('cover_type','Colorbond corrugated')],[types.join('|')],'SBG roof type first, then product and colour');return unless type
      roof=type[0]=='Asphalt shingles' ? shingles : choices(type[0]);metal=choices('Fascia')
      roof=RoofLibrary.retain_selected(roof,[p['roof_material_id']]) if type[0]==p.fetch('cover_type','Colorbond corrugated')
      us = LibraryAdapter.us_residential?
      retained_metal = us ? p.values_at('fascia_material_id','barge_material_id') : p.values_at('fascia_material_id','gutter_material_id','barge_material_id')
      metal=RoofLibrary.retain_selected(metal,retained_metal)
      raise 'Roof finish catalogue missing' if roof.empty? || metal.empty?
      gutter = us ? RoofLibrary.retain_selected(choices('Gutter'), [p['gutter_material_id']]) : metal
      raise 'US gutter catalogue missing' if gutter.empty?
      lists=[roof,metal,gutter]
      keys=%w[roof_material_id fascia_material_id gutter_material_id]
      defaults=lists.each_with_index.map{|rows,i|(rows.find{|v|v['id']==p[keys[i]]} || rows.find{|v|v['name'].include?('Monument')} || rows.first)['name']}
      labels = us ? ['Roof product / colour','Fascia product / colour','Gutter product / colour','Include gutters'] : ['Roof product / colour','Colorbond fascia colour','Colorbond gutter colour','Include gutters']
      v=UI.inputbox(labels,defaults+[p.fetch('include_gutters',true) ? 'Yes' : 'No'],lists.map{|rows|rows.map{|r|r['name']}.join('|')}+['Yes|No'],'SBG material selections');return unless v
      result={'cover_type'=>type[0],'include_gutters'=>v[3]=='Yes'}
      keys.each_with_index{|k,i|result[k]=lists[i].find{|r|r['name']==v[i]}['id']}
      if type[0]=='Asphalt shingles'
        starter = LibraryAdapter.us_residential_catalogue.fetch('defaults').fetch('roof').fetch('specification').fetch('choices')
        result.merge!(starter.slice('roof_recorded_layers','layer_stack','roof_layer_enabled')) unless p['layer_stack']
        result['roof_layer_enabled'] = (result['roof_layer_enabled'] || p['roof_layer_enabled'] || {}).merge('roof_battens_material_id'=>false)
        result['roof_sarking_material_id'] = p['roof_sarking_material_id'] || 'us.gaf.feltbuster'
      end
      if type[0]=='Colorbond corrugated'
        insulation=MeasurementUnits.inputbox(['Blanket nominal thickness for costing (mm)','Show blanket insulation','Compressed depth allowance for model (mm)','Sheet projection into gutter (mm)','Sheet edge above gutter lip (mm)'],
          [p.fetch('blanket_mm',55.0),p.fetch('show_blanket',p.fetch('show_cover',true)) ? 'Yes' : 'No',p.fetch('blanket_installed_mm',10.0),p.fetch('gutter_projection_mm',50.0),p.fetch('gutter_lip_clearance_mm',10.0)],
          ['','Yes|No','','',''],'SBG Colorbond — blanket and eaves junction', lengths: [0,2,3,4]);return unless insulation
        result.merge!('blanket_mm'=>insulation[0],'show_blanket'=>insulation[1]=='Yes','blanket_installed_mm'=>insulation[2],'gutter_projection_mm'=>insulation[3],'gutter_lip_clearance_mm'=>insulation[4])
        names=['Match roof']+metal.map{|r|r['name']}
        selected=metal.find{|r|r['id']==p['barge_material_id']}
        cap=UI.inputbox(['Barge capping colour'],[selected ? selected['name'] : 'Match roof'],[names.join('|')],'SBG gable-edge flashing colour');return unless cap
        result['barge_material_id']=cap.first=='Match roof' ? nil : metal.find{|r|r['name']==cap.first}['id']
      end
      result
    end
    def build(m,g,p,r,z,ridge,wood)
      x0,y0,x1,y1=r;e=p['overhang'];t=Math.tan(p['pitch'].degrees);mid=(y0+y1)/2
      # Ladder noggins terminate at the end truss and fly-rafter faces.
      [[x0+p['member_width']/2,x0-e+32.5],[x1-p['member_width']/2,x1+e-32.5]].each do |inside,fly|
        [-1,1].each do |side|
          edge=side<0 ? y0-e+10 : y1+e-10
          GableRoof.plumb_member(g,'Verge fly rafter',[fly,edge,z-(e-10)*t],[fly,mid,ridge],45,p['chord_depth'],wood,'SB_ROOF_VERGE')
          count=(((y1-y0)/2+e)/600).ceil
          (0...count).each do |j|
            distance=80+(((y1-y0)/2+e)-160)*j/[count-1,1].max;y=mid+side*distance
            a,b=[inside,fly].minmax;a+=22.5;b-=22.5
            GableRoof.member(g,'Verge ladder noggin — fixings unverified',[a,y,ridge-distance*t],[b,y,ridge-distance*t],45,90,wood,'SB_ROOF_VERGE')
          end
        end
      end
      return unless p.fetch('include_gutters',true)
      mat=material_for(m,p,'gutter','SB Colorbond gutter')
      # Generic 115 x 90 open gutter, 1mm model shell; not a branded profile.
      [-1,1].each do |side|
        y=side<0 ? y0-e-11 : y1+e+11
        c=Math.cos(p['pitch'].degrees)
        build_up=p['chord_depth']/c/2+p['batten_depth']/c+(p['include_blanket'] ? p['blanket_installed_mm']/c : 0)
        sheet_underside=z-(e+11+p['gutter_projection_mm'])*t+build_up+RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
        level=sheet_underside-p['gutter_lip_clearance_mm']
        GutterRun.build(m,g,[[x0-e,y,level],[x1+e,y,level]],mat,side:side)
      end
    end
  end
end
