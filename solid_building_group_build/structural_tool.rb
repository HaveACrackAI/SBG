# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'steel_sections'
module SolidBuildingGroupBuild
  class StructuralTool
    TYPES={'Timber'=>[90,90],'LVL'=>[45,240],'Brick'=>[350,350],'Concrete'=>[300,300],'Steel RHS/SHS'=>[100,100],'Steel I-section'=>[100,200],'Steel C-channel'=>[75,150],'Steel angle'=>[75,75],'Steel T-section'=>[100,150],'Steel flat bar'=>[100,10]}.freeze
    TIMBER_POST_SIZES = [90,112,115,135].freeze
    BRICK_FINISHES = %w[None Bagged Rendered].freeze
    def self.settings(kind,previous={},&completion)
      types=kind==:column ? TYPES.keys-['LVL'] : TYPES.keys-['Brick']
      labels = types.to_h do |type|
        label = if type == 'Steel I-section'
          LibraryAdapter.us_residential? ? 'Steel wide flange (W)' : 'Steel universal beam / column (UB / UC)'
        else
          type
        end
        [label,type]
      end
      initial = labels.key(previous['type']) || 'Timber'
      chosen=UI.inputbox(['Material / section type'],[initial],[labels.keys.join('|')],"SBG #{kind}")
      return unless chosen
      type=labels.fetch(chosen.first)
      return choose_steel_section(kind,type,previous,&completion) if type.start_with?('Steel') && completion
      return choose_timber_post(previous, &completion) if kind==:column && type=='Timber' && completion
      if completion
        return choose_timber_beam(type,previous,&completion) if kind==:beam && %w[Timber LVL].include?(type)
        return choose_masonry_member(kind,type,previous,&completion) if %w[Brick Concrete].include?(type)
      end
      selected_record=nil
      timber_post_size=nil
      if kind==:column && type=='Timber'
        labels=TIMBER_POST_SIZES.map{|n| "#{n} x #{MeasurementUnits.format_length_mm(n)}"}+['Custom dimensions']
        previous_size=previous['width_mm'].to_f
        square=previous['depth_mm'].to_f==previous_size
        default=if previous['type']=='Timber'
          square && TIMBER_POST_SIZES.include?(previous_size) ? "#{previous_size.to_i} x #{MeasurementUnits.format_length_mm(previous_size.to_i)}" : 'Custom dimensions'
        else
          labels.first
        end
        pick=UI.inputbox(['Timber post size'],[default],[labels.join('|')],'SBG Timber post')
        return unless pick
        unless pick.first=='Custom dimensions'
          timber_post_size=pick.first.to_i
          previous=previous.merge('type'=>'Timber','width_mm'=>timber_post_size,'depth_mm'=>timber_post_size)
        end
      end
      if type.start_with?('Steel')
        records=SteelSections.catalogue.select{|r|r['type']==type}.to_h{|r|[r['catalogue_name'],r]}
        if previous['type'] == type && previous['material_id'] && previous['catalogue_name'] &&
           (LibraryAdapter.us_residential? || previous['material_id'].start_with?('us.'))
          records[previous['catalogue_name']] ||= previous
        end
        labels=['Custom dimensions']+records.keys
        pick=UI.inputbox(['Section size'],[labels.include?(previous['catalogue_name']) ? previous['catalogue_name'] : labels.first],[labels.join('|')],"SBG #{type}")
        return unless pick
        selected_record=records[pick.first]
        previous=previous.merge(selected_record) if selected_record
      end
      section_settings(kind,type,previous,selected_record,timber_post_size)
    end

    def self.section_settings(kind,type,previous,selected_record=nil,timber_post_size=nil)
      size=TYPES.fetch(type)
      same=previous['type']==type
      default_width=kind==:beam && type=='Timber' ? 45 : size[0]
      default_depth=kind==:beam && type=='Timber' ? 190 : size[1]
      fields=['Width (mm)','Depth (mm)'];defaults=[same ? previous.fetch('width_mm',default_width) : default_width,same ? previous.fetch('depth_mm',default_depth) : default_depth]
      if kind==:column
        fields<<'Height (mm)';defaults<<previous.fetch('height_mm',2700)
      end
      if type.start_with?('Steel') && type!='Steel flat bar'
        fields<<'Wall / web thickness (mm)';defaults<<previous.fetch('web_mm',6)
        if ['Steel I-section','Steel C-channel','Steel T-section'].include?(type);fields<<'Flange thickness (mm)';defaults<<previous.fetch('flange_mm',10);end
      end
      input=MeasurementUnits.inputbox(fields,defaults,"SBG #{kind} — custom section, engineering review required", lengths: fields.each_index.to_a)
      return unless input
      numbers=fields.zip(input.map{|v|Float(v)}).to_h
      raise ArgumentError,'Dimensions must be positive finite millimetres.' unless numbers.values.all?{|v|v.finite? && v>0}
      spec={'type'=>type,'width_mm'=>numbers[fields[0]],'depth_mm'=>numbers[fields[1]],'height_mm'=>numbers['Height (mm)'],'web_mm'=>numbers['Wall / web thickness (mm)'],'flange_mm'=>numbers['Flange thickness (mm)']}.compact
      spec['lip_mm']=selected_record['lip_mm'] if selected_record && selected_record['lip_mm']
      section(spec)
      if timber_post_size && spec['width_mm']==timber_post_size && spec['depth_mm']==timber_post_size
        spec['catalogue_name']="Timber post #{timber_post_size} x #{MeasurementUnits.format_length_mm(timber_post_size)}"
      end
      if selected_record
        spec['material_id']=selected_record['material_id']
        exact=%w[width_mm depth_mm web_mm flange_mm].all?{|k|!spec.key?(k) || spec[k]==selected_record[k]}
        spec['catalogue_name']=exact ? selected_record['catalogue_name'] : "Custom based on #{selected_record['catalogue_name']}"
      end
      spec
    end
    def self.choose_timber_beam(type,previous,&completion)
      groups = type=='LVL' ? ['LVL','Engineered LVL'] : ['Timber framing']
      records = ProjectLibrary.browse_records.select do |row|
        row['category']=='Framing' && groups.include?(row['subgroup']) &&
          row['reference_only']!=true && LibraryAdapter.section_dimensions(row)&.all? { |value| value.finite? && value.positive? }
      end
      options = ['Custom dimensions']
      options.unshift('Library product') unless records.empty?
      choice=UI.inputbox(['Beam section'],[options.first],[options.join('|')],"SBG #{type} beam")
      return unless choice
      if choice.first=='Library product'
        ProjectLibrary.show(category:'Framing',record_ids:records.map { |row| row.fetch('id') }) do |row|
          depth,width=LibraryAdapter.section_dimensions(row)
          spec={'type'=>type,'width_mm'=>width,'depth_mm'=>depth,
                'material_id'=>row.fetch('id'),'catalogue_name'=>row.fetch('name')}
          section(spec)
          completion.call(spec)
        end
      else
        spec=section_settings(:beam,type,previous)
        completion.call(spec) if spec
      end
      nil
    end

    def self.choose_masonry_member(kind,type,previous,&completion)
      spec=section_settings(kind,type,previous)
      return unless spec

      if type=='Brick'
        records=brick_material_choices.values
      else
        records=ProjectLibrary.browse_records.select { |row| Array(row['sbg_targets']).include?('floor.concrete') }
      end
      ids=records.reject { |row| row['reference_only']==true }.map { |row| row.fetch('id') }
      raise ArgumentError,"No #{type.downcase} products are available in this library." if ids.empty?

      ProjectLibrary.show(category:records.first.fetch('category'),record_ids:ids) do |row|
        id=row.fetch('id')
        selected=spec.merge('material_id'=>id,'catalogue_name'=>row.fetch('name'))
        selected['base_masonry_material_id']=id if type=='Brick'
        completion.call(selected)
      end
      nil
    end

    def self.choose_steel_section(kind,type,previous,&completion)
      records = SteelSections.catalogue.select { |row| row['type']==type }.to_h { |row| [row.fetch('material_id'),row] }
      options = ['Custom dimensions']
      options.unshift('Library section') unless records.empty?
      if previous['type']==type && previous['material_id']
        options.unshift('Keep current section')
      end
      choice = UI.inputbox(['Section source'],[options.first],[options.join('|')],'SBG steel section')
      return unless choice
      apply = lambda do |selected|
        spec = selected.dup
        if kind==:column
          height = MeasurementUnits.inputbox(['Height (mm)'],[previous.fetch('height_mm',2700)],'SBG steel column',lengths:[0])
          next unless height
          spec['height_mm']=Float(height.first)
          raise ArgumentError,'Column height must be positive and finite.' unless spec['height_mm'].finite? && spec['height_mm']>0
        end
        section(spec)
        completion.call(spec)
      end
      if choice.first=='Keep current section'
        apply.call(previous)
      elsif choice.first=='Library section'
        ProjectLibrary.show(category:'Steel',record_ids:records.keys) do |record|
          apply.call(records.fetch(record.fetch('id')))
        end
      else
        spec = section_settings(kind,type,previous)
        completion.call(spec) if spec
      end
      nil
    end

    def self.section(s)
      if s['type']=='Timber' && s['section_shape']=='round'
        diameter=Float(s.fetch('diameter_mm'))
        raise ArgumentError,'Post diameter must be positive and finite.' unless diameter.finite? && diameter>0
        radius=diameter.mm/2
        return Array.new(64){|index|angle=index*Math::PI/32;[radius*Math.cos(angle),radius*Math.sin(angle)]}
      end
      w=s['width_mm'].to_f.mm;h=s['depth_mm'].to_f.mm;t=s.fetch('web_mm',6).to_f.mm;f=s.fetch('flange_mm',10).to_f.mm
      if s['type'].start_with?('Steel') && s['type']!='Steel flat bar'
        raise ArgumentError,'Steel thickness must fit within the section.' if t*2>=[w,h].min || (s['type']=='Steel I-section' && f*2>=h)
      end
      case s['type']
      when 'Steel C-channel'
        raise ArgumentError,'Flanges must fit within the section.' if 2*f>=h
        if s['lip_mm']
          lip = Float(s['lip_mm']).mm
          raise ArgumentError, 'Return lips must fit within the channel.' unless lip > f && 2*lip < h && t < w
          return [[-w/2,-h/2],[w/2,-h/2],[w/2,-h/2+lip],[w/2-t,-h/2+lip],
                  [w/2-t,-h/2+f],[-w/2+t,-h/2+f],[-w/2+t,h/2-f],[w/2-t,h/2-f],
                  [w/2-t,h/2-lip],[w/2,h/2-lip],[w/2,h/2],[-w/2,h/2]]
        end
        [[-w/2,-h/2],[w/2,-h/2],[w/2,-h/2+f],[-w/2+t,-h/2+f],[-w/2+t,h/2-f],[w/2,h/2-f],[w/2,h/2],[-w/2,h/2]]
      when 'Steel angle'
        [[-w/2,-h/2],[w/2,-h/2],[w/2,-h/2+t],[-w/2+t,-h/2+t],[-w/2+t,h/2],[-w/2,h/2]]
      when 'Steel T-section'
        raise ArgumentError,'Flange must fit within the section.' if f>=h
        [[-t/2,-h/2],[t/2,-h/2],[t/2,h/2-f],[w/2,h/2-f],[w/2,h/2],[-w/2,h/2],[-w/2,h/2-f],[-t/2,h/2-f]]
      when 'Steel I-section'
        [[-w/2,-h/2],[w/2,-h/2],[w/2,-h/2+f],[t/2,-h/2+f],[t/2,h/2-f],[w/2,h/2-f],[w/2,h/2],[-w/2,h/2],[-w/2,h/2-f],[-t/2,h/2-f],[-t/2,-h/2+f],[-w/2,-h/2+f]]
      else
        [[-w/2,-h/2],[w/2,-h/2],[w/2,h/2],[-w/2,h/2]]
      end
    end
    def self.build(model,kind,spec,a,b)
      raise ArgumentError,'Choose two different points.' if a.distance(b)<0.1.mm
      polygon=section(spec);axis=(b-a).normalize
      x=axis.parallel?(Z_AXIS) ? X_AXIS : Z_AXIS.cross(axis).normalize
      y=axis.cross(x).normalize
      group=model.entities.add_group
      group.name="SB #{kind.to_s.capitalize} — #{spec['catalogue_name'] || "#{spec['type']} #{spec['width_mm']}x#{spec['depth_mm']}"}"
      group.layer=model.layers[kind==:column ? 'SB_COLUMNS' : 'SB_BEAMS'] || model.layers.add(kind==:column ? 'SB_COLUMNS' : 'SB_BEAMS')
      group.transformation=Geom::Transformation.axes(a,x,y,axis)
      face=group.entities.add_face(polygon.map{|u,v|[u,v,0]})
      if spec['type']=='Steel RHS/SHS'
        w=spec['width_mm'].mm/2-spec['web_mm'].mm;h=spec['depth_mm'].mm/2-spec['web_mm'].mm
        hole=group.entities.add_face([[-w,-h,0],[w,-h,0],[w,h,0],[-w,h,0]])
        group.entities.erase_entities(hole)
        face=group.entities.grep(Sketchup::Face).first
      end
      face.reverse! if face.normal.z<0
      face.pushpull(a.distance(b))
      records=LibraryAdapter.texture_materials
      material_record=case spec['type']
      when 'Timber','LVL'
        size=[spec['depth_mm'],spec['width_mm']].map{|v|v.to_f.round}.join('x')
        candidates=records.select{|r|r['name'].to_s.start_with?(size+' ')}
        candidates.find{|r|r['name']=="#{size} #{spec['type']=='LVL' ? 'LVL Timber' : 'Timber'} Structural"} ||
          (spec['type']=='LVL' ? LibraryAdapter.framing_section(spec['depth_mm'],spec['width_mm'],family:'LVL') : records.find{|r|r['category']=='Engineering Timber' && LibraryAdapter.section_dimensions(r)==[spec['depth_mm'].to_f,spec['width_mm'].to_f]})
      when 'Brick' then LibraryAdapter.texture_record('9489e5e7-40ed-4c17-8b88-b4c803a9e7cd')
      end
      material_record=LibraryAdapter.texture_record(spec['material_id']) if spec['material_id']
      rgb=spec['type']=='Brick' ? [156,98,76] : spec['type'].start_with?('Steel') ? [165,175,182] : spec['type']=='Concrete' ? [170,170,165] : [181,142,92]
      mat=Catalogue.library_material(model,material_record && material_record['id'],"SB #{spec['type']}",rgb)
      if spec['type'].start_with?('Steel') && material_record
        SteelSections.finish_member(model,group,material_record,mat)
      else
        group.entities.grep(Sketchup::Face).each{|f|f.material=mat;f.back_material=mat}
      end
      d=Generators::DICTIONARY
      {'kind'=>kind.to_s,'structural_spec_json'=>spec.to_json,'start_mm'=>a.to_a.map(&:to_mm).to_json,'end_mm'=>b.to_a.map(&:to_mm).to_json,'requires_engineering_review'=>true}.each{|k,v|group.set_attribute(d,k,v)}
      if kind == :column && defined?(TraceViewModes)
        level_id=TraceViewModes.presentation_entity_level(model,group)
        group.set_attribute(d,'level_id',level_id) unless level_id.to_s.empty?
      end
      group
    end
    def self.replace(model,object,spec)
      d=Generators::DICTIONARY;kind=object.get_attribute(d,'kind').to_sym
      transform=object.transformation
      raise ArgumentError,'Reset non-uniform scaling before editing the section.' unless [transform.xaxis,transform.yaxis,transform.zaxis].all?{|axis|(axis.length-1).abs<0.000001}
      length=kind==:column ? spec.fetch('height_mm').to_f.mm : object.definition.bounds.depth
      replacement=build(model,kind,spec,ORIGIN,Geom::Point3d.new(0,0,length))
      # Finish a separate valid member before removing the old one. Do not
      # erase/explode geometry inside the selected member during an edit.
      replacement.transformation=transform
      replacement.layer=object.layer
      BuildingContext.stamp(replacement,BuildingContext.inherited(model,object))
      level_id=object.get_attribute(d,'level_id')
      replacement.set_attribute(d,'level_id',level_id) if level_id
      replacement.hidden=object.hidden?
      model.pages.each { |page|page.set_drawingelement_visibility(replacement,page.get_drawingelement_visibility(object)) }
      replacement.set_attribute(d,'start_mm',transform.origin.to_a.map(&:to_mm).to_json)
      replacement.set_attribute(d,'end_mm',transform.origin.offset(transform.zaxis,length).to_a.map(&:to_mm).to_json)
      model.selection.remove(object)
      model.entities.erase_entities(object)
      model.selection.add(replacement)
      replacement
    end
    def self.brick_material_choices
      LibraryAdapter.texture_choices(['Masonry']).reject { |_label,record| BaggedBrick.record(record['id']) }
    end
    def self.brick_column_spec(previous,values)
      dimensions=%w[width_mm depth_mm height_mm].to_h do |key|
        number=Float(values.fetch(key))
        raise ArgumentError,'Column dimensions must be positive finite millimetres.' unless number.finite? && number>0
        [key,number]
      end
      base_id=values.fetch('material_id').to_s
      raise ArgumentError,'Choose a brick material.' unless brick_material_choices.values.any? { |record| record['id']==base_id }
      finish=values.fetch('masonry_finish','None').to_s
      colour=values.fetch('masonry_finish_colour_hex','#e4e2d5').to_s
      appearance=BaggedBrick.apply_finish({},base_id,finish,colour,values['masonry_finish_texture_id'])
      previous.merge(dimensions).merge(
        'type'=>'Brick',
        'material_id'=>appearance.fetch('external_finish_material_id'),
        'base_masonry_material_id'=>base_id,
        'masonry_finish'=>appearance.fetch('masonry_finish'),
        'masonry_finish_colour_hex'=>colour
      )
    end
    def self.edit_brick_column(object,previous)
      choices=brick_material_choices
      raise ArgumentError,'The SBG masonry catalogue is unavailable.' if choices.empty?
      finish_record=BaggedBrick.record(previous['material_id'])
      base_id=previous['base_masonry_material_id'] || finish_record.to_h['base_material_id'] || previous['material_id']
      base_id=choices.values.first['id'] unless choices.values.any? { |record| record['id']==base_id }
      finish=finish_record ? finish_record.fetch('finish_kind','Bagged') : previous.fetch('masonry_finish','None')
      colour=finish_record ? finish_record.fetch('finish_colour_hex','#e4e2d5') : previous.fetch('masonry_finish_colour_hex','#e4e2d5')
      data={
        width_mm:previous.fetch('width_mm',350),depth_mm:previous.fetch('depth_mm',350),height_mm:previous.fetch('height_mm',2700),
        materials:choices.map { |label,record| {label:label,id:record['id']} },selected_material_id:base_id,
        finishes:BRICK_FINISHES,selected_finish:finish,selected_colour:colour,
        finish_textures:LibraryAdapter.texture_materials(['Rendering']).map{|r|{id:r['id'],name:r['name']}},selected_texture:finish_record.to_h['finish_texture_material_id']
      }
      dialog=UI::HtmlDialog.new(dialog_title:'Edit brick column',preferences_key:'sbg_edit_brick_column',
        scrollable:true,resizable:true,width:520,height:520,style:UI::HtmlDialog::STYLE_DIALOG)
      dialog.set_html(<<~HTML)
        <!doctype html><html><head><meta charset="utf-8"><style>
        *{box-sizing:border-box}body{font:14px Arial;margin:18px;color:#263238}.grid{display:grid;grid-template-columns:1fr 1fr;gap:12px}label{display:block;font-size:13px}input,select{display:block;width:100%;padding:8px;margin-top:4px}.wide{grid-column:1/-1}.actions{display:flex;justify-content:flex-end;gap:8px;margin-top:18px}button{padding:9px 18px;border:0;border-radius:3px;background:#168bd0;color:#fff}button.secondary{background:#78858d}#error{color:#a02020;margin-top:10px}.hidden{display:none}</style></head><body>
        <h2>Edit brick column</h2><div class="grid">
        <label>Width (mm)<input id="width_mm" type="number" min="1" step="1"></label>
        <label>Depth (mm)<input id="depth_mm" type="number" min="1" step="1"></label>
        <label>Height (mm)<input id="height_mm" type="number" min="1" step="1"></label>
        <label class="wide">Brick material<select id="material_id"></select></label>
        <label>Surface finish<select id="masonry_finish"></select></label>
        <label id="texture_row">Finish texture<select id="masonry_finish_texture_id"></select></label>
        <label id="colour_row">Bagging / render colour<input id="masonry_finish_colour_hex" type="color"></label>
        </div><div id="error"></div><div class="actions"><button class="secondary" onclick="sketchup.cancel()">Cancel</button><button onclick="apply()">Apply</button></div>
        <script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script>
        <script>
        let columnUnits=null;const data=#{JSON.generate(data)};
        ['width_mm','depth_mm','height_mm'].forEach(id=>document.getElementById(id).value=data[id]);
        const material=document.getElementById('material_id');data.materials.forEach(r=>{const o=document.createElement('option');o.value=r.id;o.textContent=r.label;material.appendChild(o)});material.value=data.selected_material_id;
        const finish=document.getElementById('masonry_finish');data.finishes.forEach(v=>{const o=document.createElement('option');o.value=v;o.textContent=v;finish.appendChild(o)});finish.value=data.selected_finish;
        const colour=document.getElementById('masonry_finish_colour_hex');colour.value=data.selected_colour;
        const texture=document.getElementById('masonry_finish_texture_id');texture.add(new Option('Existing / standard finish texture',''));data.finish_textures.forEach(r=>texture.add(new Option(r.name,r.id)));texture.value=data.selected_texture||'';
        function toggle(){['colour_row','texture_row'].forEach(id=>document.getElementById(id).className=finish.value==='None'?'hidden':'')}finish.addEventListener('change',toggle);toggle();
        function values(){return{width_mm:document.getElementById('width_mm').value,depth_mm:document.getElementById('depth_mm').value,height_mm:document.getElementById('height_mm').value,material_id:material.value,masonry_finish:finish.value,masonry_finish_colour_hex:colour.value,masonry_finish_texture_id:texture.value}}
        function apply(){document.getElementById('error').textContent='';if(columnUnits&&!columnUnits.sync())return;sketchup.apply(JSON.stringify(values()))}if(#{MeasurementUnits.imperial?.to_json})columnUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',['#width_mm','#depth_mm','#height_mm']);
        </script><script>#{WallLibrary.finish_colour_script}</script><script>window.sbgFinishTextureChoices=data.finish_textures;#{File.read(File.join(__dir__,'ui','wall_finish_texture.js'))}</script></body></html>
      HTML
      WallLibrary.attach_finish_colours(dialog)
      dialog.add_action_callback('cancel') { |_context| dialog.close }
      dialog.add_action_callback('apply') do |_context,json|
        begin
          raise ArgumentError,'The selected column is no longer available.' unless object.valid?
          spec=brick_column_spec(previous,JSON.parse(json))
          SolidBuildingGroupBuild.with_operation('SBG edit brick column') { |model| replace(model,object,spec) }
          dialog.close
        rescue StandardError=>e
          dialog.execute_script("document.getElementById('error').textContent=#{JSON.generate(e.message)}")
        end
      end
      dialog.set_on_closed { @brick_column_dialogs&.delete(dialog) }
      @brick_column_dialogs ||= []
      @brick_column_dialogs << dialog
      dialog.show
    end
    def self.choose_timber_post(previous, &completion)
      choice=UI.inputbox(['Post section'],['Library product'],['Library product|Custom dimensions'],'SBG Timber post')
      return unless choice
      apply=proc do |record|
        round=record ? record['section_shape']=='round' || record['name'].to_s.match?(/\bround\b/i) : previous['section_shape']=='round'
        dimensions=record && LibraryAdapter.section_dimensions(record)
        raise ArgumentError,'This post needs a valid section width and depth.' if record && !round && !dimensions
        depth,width=dimensions || [previous.fetch('depth_mm',90),previous.fetch('width_mm',90)]
        fixed_diameter=record && record['diameter_mm']
        values=if round && fixed_diameter
          MeasurementUnits.inputbox(['Height (mm)'],[previous.fetch('height_mm',2700)],
            'SBG Round timber post — height',lengths:[0])
        elsif round
          diameter=record && record['diameter_mm'] || previous['diameter_mm'] || 90
          MeasurementUnits.inputbox(['Diameter (mm)','Height (mm)'],[diameter,previous.fetch('height_mm',2700)],
            'SBG Round timber post',lengths:[0,1])
        elsif record
          MeasurementUnits.inputbox(['Height (mm)'],[previous.fetch('height_mm',2700)],
            'SBG Timber post — height',lengths:[0])
        else
          MeasurementUnits.inputbox(['Width (mm)','Depth (mm)','Height (mm)'],
            [width,depth,previous.fetch('height_mm',2700)],'SBG Timber post — custom section and height',lengths:[0,1,2])
        end
        next unless values
        values=if round && fixed_diameter
          [fixed_diameter,fixed_diameter,values.first]
        elsif round
          [values[0],values[0],values[1]]
        elsif record
          [width,depth,values.first]
        else
          values
        end
        width,depth,height=values.map{|value|Float(value)}
        raise ArgumentError,'Post dimensions must be positive and finite.' unless [width,depth,height].all?{|value|value.finite? && value>0}
        spec={'type'=>'Timber','width_mm'=>width,'depth_mm'=>depth,'height_mm'=>height}
        spec.merge!('section_shape'=>'round','diameter_mm'=>width) if round
        if record
          spec['material_id']=record.fetch('id')
          spec['catalogue_name']=record.fetch('name')
          spec['custom_section']=dimensions!=[depth,width]
        elsif previous['material_id'] && previous['type']=='Timber'
          spec['material_id']=previous['material_id']
          spec['catalogue_name']=previous['catalogue_name']
          spec['custom_section']=true
        end
        section(spec)
        completion.call(spec)
      end
      if choice.first=='Custom dimensions'
        apply.call(nil)
      else
        ProjectLibrary.choose(target:nil,category:'Engineering Timber') do |record|
          raise ArgumentError,'Choose a timber post from Posts and Timbers.' unless record['category']=='Engineering Timber'
          apply.call(record)
        end
      end
      nil
    end

    def self.edit(object)
      model=Sketchup.active_model
      raise ArgumentError,'Exit group editing before editing a member.' if model.active_path
      d=Generators::DICTIONARY;kind=object.get_attribute(d,'kind').to_sym
      previous=JSON.parse(object.get_attribute(d,'structural_spec_json'))
      return edit_brick_column(object,previous) if kind==:column && previous['type']=='Brick'
      apply=proc do |spec|
        raise ArgumentError,'The selected member is no longer available.' unless object.valid?
        SolidBuildingGroupBuild.with_operation('SBG edit structural section'){|m|replace(m,object,spec)}
      end
      spec=settings(kind,previous,&apply)
      apply.call(spec) if spec
    rescue ArgumentError=>e;UI.messagebox(e.message);end
    def self.start(kind)
      raise ArgumentError,'Exit group editing before placing a structural member.' if Sketchup.active_model.active_path
      model=Sketchup.active_model
      apply=proc do |spec|
        raise ArgumentError,'The active model changed. Start the post tool again.' unless Sketchup.active_model==model
        model.select_tool(new(kind,spec))
      end
      spec=settings(kind,&apply)
      apply.call(spec) if spec
    rescue ArgumentError=>e;UI.messagebox(e.message);end
    def initialize(kind,spec);@kind,@spec=kind,spec;@input=Sketchup::InputPoint.new;end
    def activate
      Sketchup.status_text=@kind==:column ? 'SBG Column: click the base centre to place. Esc exits.' : "SBG Beam: click start and end of centreline; or point, type length in #{MeasurementUnits.length_unit_label} + Enter. Esc exits."
      Sketchup.vcb_label=@kind==:column ? "Column height (#{MeasurementUnits.length_unit_label})" : "Beam length (#{MeasurementUnits.length_unit_label})"
    end
    def enableVCB?;true;end
    def self.trace_column_point(model, point)
      context = defined?(ComponentBrowser) && ComponentBrowser.active_trace_level(model)
      return point unless context

      level = context.first
      datum = level.fetch('rl_mm').to_f.mm
      surfaces = model.entities.grep(Sketchup::Group).flat_map do |group|
        next [] unless group.get_attribute(Generators::DICTIONARY, 'kind') == 'floor' &&
          group.get_attribute(Generators::DICTIONARY, 'level_id').to_s == level['id'].to_s

        horizontal_surfaces_at(group.entities, group.transformation, point)
      end
      z = surfaces.max || datum
      Geom::Point3d.new(point.x, point.y, z)
    end

    def self.horizontal_surfaces_at(entities, transform, point)
      entities.flat_map do |entity|
        if entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          horizontal_surfaces_at(entity.definition.entities, transform * entity.transformation, point)
        elsif entity.is_a?(Sketchup::Face) && entity.normal.transform(transform).z > 0.99
          z = entity.vertices.first.position.transform(transform).z
          local = Geom::Point3d.new(point.x, point.y, z).transform(transform.inverse)
          classification = entity.classify_point(local)
          [Sketchup::Face::PointInside, Sketchup::Face::PointOnEdge, Sketchup::Face::PointOnVertex].include?(classification) ? [z] : []
        else
          []
        end
      end
    end
    def onMouseMove(_flags,x,y,view)
      @input.pick(view,x,y);@current=@input.valid? ? @input.position : nil
      @current=self.class.trace_column_point(Sketchup.active_model,@current) if @current && @kind==:column
      view.invalidate
    end
    def onLButtonDown(flags,x,y,view)
      onMouseMove(flags,x,y,view);return unless @current
      if @kind==:column
        place(@current,@current.offset(Z_AXIS,@spec['height_mm'].mm))
      elsif @start
        place(@start,@current);@start=nil
      else
        @start=@current.clone
      end
    end
    def onUserText(text,view)
      length=MeasurementUnits.parse_length_mm(text).mm
      raise ArgumentError,'Length must be positive.' unless length.to_f.finite? && length>0
      if @kind==:column
        @spec['height_mm']=length.to_mm
      elsif @start && @current && @start.distance(@current)>0.1.mm
        place(@start,@start.offset(@current-@start,length));@start=nil
      end
      view.invalidate
    rescue ArgumentError=>e;UI.messagebox(e.message);end
    def place(a,b)
      SolidBuildingGroupBuild.with_operation("SBG place #{@kind}") do |m|
        g=self.class.build(m,@kind,@spec,a,b)
        context=defined?(ComponentBrowser) && ComponentBrowser.active_trace_level(m)
        g.set_attribute(Generators::DICTIONARY,'level_id',context.first['id']) if @kind==:column && context
        m.selection.clear;m.selection.add(g)
      end
    end
    def draw(view)
      @input.draw(view) if @input.valid?
      return unless @current
      a=@kind==:column ? @current : @start;return unless a
      b=@kind==:column ? a.offset(Z_AXIS,@spec['height_mm'].mm) : @current
      return if a.distance(b)<0.1.mm
      axis=(b-a).normalize;x=axis.parallel?(Z_AXIS) ? X_AXIS : Z_AXIS.cross(axis).normalize;y=axis.cross(x).normalize
      ring=self.class.section(@spec).map{|u,v|a.offset(x,u).offset(y,v)}
      other=ring.map{|p|p+(b-a)}
      view.drawing_color='blue';view.line_width=2
      view.draw(GL_LINE_LOOP,ring);view.draw(GL_LINE_LOOP,other);view.draw(GL_LINES,ring.zip(other).flatten)
    end
    def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end
  end
end
