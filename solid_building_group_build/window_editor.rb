# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module WindowEditor
    extend self
    NUMBERS={
      'width_mm'=>['Width (mm)',1200], 'height_mm'=>['Height (mm)',1200],
      'sill_mm'=>['Sill above floor (mm)',900], 'header_height_mm'=>['Header height (mm)',2100],
      'frame_width_mm'=>['Frame width (mm)',45], 'frame_depth_mm'=>['Frame depth (mm)',90],
      'recess_mm'=>['Recess (mm)',0], 'sill_depth_mm'=>['Brick sill depth (mm)',230],
      'sill_thickness_mm'=>['Brick sill thickness (mm)',110], 'sill_pitch_degrees'=>['Brick sill pitch (degrees)',15],
      'internal_architrave_width_mm'=>['Internal architrave width (mm)',70],
      'internal_architrave_thickness_mm'=>['Internal architrave thickness (mm)',18],
      'external_architrave_width_mm'=>['External trim width (mm)',70],
      'external_architrave_thickness_mm'=>['External trim thickness (mm)',19],
      'header_depth_mm'=>['Structural header depth (mm)',140],
      'header_thickness_mm'=>['Structural header thickness (mm)',35],
      'header_bearing_mm'=>['Header bearing (mm)',45]
    }.freeze
    def exterior_order_reversed?(wall)
      wall.get_attribute(Generators::DICTIONARY,'external_side') == 'Left'
    end
    def reverse_panel_modes(value)
      value.to_s.split(',').map(&:strip).reverse.map { |mode| mode == 'left' ? 'right' : (mode == 'right' ? 'left' : mode) }.join(',')
    end
    def show(window,wall,spec)
      @dialog&.close
      display_spec=spec.dup
      display_spec['panel_modes']=reverse_panel_modes(display_spec['panel_modes']) if exterior_order_reversed?(wall) && display_spec['panel_modes']
      data={spec:display_spec,numbers:NUMBERS,families:Catalogue::WINDOW_FAMILIES,
        finishes:Catalogue::WINDOW_FRAME_FINISHES.keys,glass:Catalogue::WINDOW_GLASS.keys,
        trims:Catalogue::EXTERNAL_CLADDING_TRIMS.keys}
      @dialog=UI::HtmlDialog.new(dialog_title:'SBG — Edit window',width:620,height:780,scrollable:true,resizable:true)
      @dialog.set_html(<<~HTML)
        <!doctype html><html><head><meta charset="utf-8"><style>
        body{font:14px Arial;margin:18px;color:#263238}h2{font-size:20px}h3{font-size:15px;border-bottom:1px solid #ccc;padding-bottom:6px;color:#176893}.grid{display:grid;grid-template-columns:1fr 1fr;gap:10px}label{display:block;font-size:13px}input,select{display:block;box-sizing:border-box;width:100%;padding:7px;margin-top:4px}button{padding:10px 22px;margin:16px 8px 0 0}.hidden{display:none!important}small{display:block;color:#65747c;margin-bottom:8px}#error{color:#a02020}</style></head><body>
        <h2>Edit window</h2><form id="form"><h3>Construction</h3><div id="base" class="grid"></div>
        <section id="arrangement"><h3>Panel arrangement</h3><small>Panels run from the start of the wall segment along its external face.</small><div id="layout" class="grid"></div><div id="modes" class="grid"></div></section>
        <h3>Frame and glass</h3><div id="materials" class="grid"></div>
        <h3>Sill and trims</h3><div id="trims" class="grid"></div>
        <details><summary>Structural header settings — engineering review required</summary><div id="structure" class="grid"></div></details>
        <p id="error"></p><div class="actions"><button type="button" onclick="sketchup.cancel()">Cancel</button><button type="submit">Apply</button></div></form>
        <script>#{File.read(File.join(__dir__,'ui','measurement_units.js'))}</script>
        <script>
        let windowUnits=null;
        const data=#{ProjectLibrary.javascript(data)},s=data.spec,form=document.getElementById('form');
        function field(parent,key,label,options,value){let row=document.createElement('label');row.id='row_'+key;row.textContent=label;let e=document.createElement(options?'select':'input');e.id=e.name=key;if(options)options.forEach(o=>{let item=document.createElement('option');item.value=Array.isArray(o)?o[0]:o;item.textContent=Array.isArray(o)?o[1]:String(o).replaceAll('_',' ');e.append(item)});else e.type='number';e.value=value;row.append(e);document.getElementById(parent).append(row);return e}
        function select(parent,key,label,options,fallback){return field(parent,key,label,options,s[key]??fallback)}
        select('base','window_type','Window type',Object.entries(data.families).map(([k,v])=>[k,v.label]),'fixed');
        const label=field('base','label','Window label',null,0);label.type='text';label.value=s.label||'W1';
        Object.entries(data.numbers).forEach(([key,[name,defaultValue]])=>{let parent=key.startsWith('header_')&&key!=='header_height_mm'?'structure':key.includes('architrave')||['sill_depth_mm','sill_thickness_mm','sill_pitch_degrees'].includes(key)?'trims':['frame_width_mm','frame_depth_mm','recess_mm'].includes(key)?'materials':'base';field(parent,key,name,null,s[key]??defaultValue)});
        select('materials','frame_type','Frame type',['aluminium','timber','uPVC','other'],'aluminium');select('materials','frame_finish','Frame finish',data.finishes,'Ultra Silver Gloss');select('materials','glass_type','Glass',data.glass,'Clear Float');select('materials','range','Range',['residential','commercial'],'residential');
        select('trims','has_lintel','Include masonry lintel',[['true','Include'],['false','Omit']],true);select('trims','include_sill','Include brick sill',[['true','Include'],['false','Omit']],true);select('trims','architrave_sides','Architraves',['none','internal','both'],'internal');select('trims','external_architrave_product','External trim product',data.trims,data.trims[0]);
        field('layout','panel_count','Panels across',[1,2,3,4,5,6],s.panel_count??data.families[s.window_type||'fixed'].panes);
        select('layout','opening_direction','Opening direction',['left','right'],'left');
        select('layout','sliding_preset','Fixed panel position',[['fixed_left','Fixed left — right sash slides left'],['fixed_right','Fixed right — left sash slides right'],['fixed_centre','Fixed centre — both outer sashes slide inward'],['custom','Custom — choose every panel']],s.sliding_preset||'custom');
        select('layout','sliding_band_layout','Vertical arrangement',[['single','Sliding only'],['fixed_above_sliding','Fixed above, sliding below'],['sliding_above_fixed','Sliding above, fixed below'],['sliding_above_sliding','Two sliding rows — use Fixed centre for six panes']],s.band_layout||'single');
        select('layout','band_layout','Awning arrangement',[['single','Awning only'],['triple_awning','Three stacked awning sections'],['fixed_above_awning','Fixed above, awning below'],['awning_above_fixed','Awning above, fixed below'],['awning_above_awning','Awning above and below — both open outward']],'single');
        let ratio=field('layout','bottom_band_percent','Bottom band height (%)',null,s.bottom_band_percent??50);ratio.min=20;ratio.max=80;
        select('layout','include_winder','Awning winder',[['true','Include'],['false','Omit']],true);
        function visible(key,on){let row=document.getElementById('row_'+key);row.classList.toggle('hidden',!on);row.querySelectorAll('input,select').forEach(e=>e.disabled=!on)}
        let lastType=document.getElementById('window_type').value;
        function update(){let type=document.getElementById('window_type').value,op=data.families[type].operation,changed=type!==lastType,count=document.getElementById('panel_count');if(changed){count.value=data.families[type].panes||1;document.getElementById('modes').innerHTML='';lastType=type}
          let preset=document.getElementById('sliding_preset').value;visible('panel_count',['awning','bifold','casement'].includes(op)||(op==='sliding'&&preset==='custom'));visible('opening_direction',op==='casement');visible('sliding_preset',op==='sliding');visible('sliding_band_layout',op==='sliding');
          visible('band_layout',op==='awning');visible('include_winder',op==='awning');visible('bottom_band_percent',op==='awning'&&document.getElementById('band_layout').value!=='single');
          if(op==='sliding')visible('bottom_band_percent',document.getElementById('sliding_band_layout').value!=='single');
          document.getElementById('arrangement').classList.toggle('hidden',!['sliding','awning','bifold','casement'].includes(op));
          let modes=document.getElementById('modes'),old=[...modes.querySelectorAll('select')].map(e=>e.value),saved=changed?[]:(s.panel_modes||'').split(',');modes.innerHTML='';
          if(op==='sliding'){if(preset==='fixed_centre'&&Number(count.value)!==3){count.value=3;old=[]}else if(['fixed_left','fixed_right'].includes(preset)&&Number(count.value)!==2){count.value=2;old=[]}let presetModes=preset==='fixed_centre'?['right','fixed','left']:preset==='fixed_left'?['fixed','left']:preset==='fixed_right'?['right','fixed']:[];for(let i=0;i<Number(count.value);i++){let opts=[['fixed','Fixed'],...(i>0?[['left','Slide left']]:[]),...(i<Number(count.value)-1?[['right','Slide right']]:[])];let e=field('modes','mode_'+i,`Panel ${i+1}`,opts,presetModes[i]||old[i]||saved[i]||(i===0?'fixed':'left'));if(!e.value)e.value='fixed';e.disabled=preset!=='custom'}modes.classList.toggle('hidden',preset!=='custom')}else modes.classList.remove('hidden');
          let sides=document.getElementById('architrave_sides').value;['internal_architrave_width_mm','internal_architrave_thickness_mm'].forEach(k=>visible(k,sides!=='none'));['external_architrave_width_mm','external_architrave_thickness_mm','external_architrave_product'].forEach(k=>visible(k,sides==='both'));['sill_depth_mm','sill_thickness_mm','sill_pitch_degrees'].forEach(k=>visible(k,document.getElementById('include_sill').value==='true'));windowUnits?.refresh();
        }
        ['window_type','panel_count','sliding_preset','sliding_band_layout','band_layout','architrave_sides','include_sill'].forEach(k=>document.getElementById(k).addEventListener('change',update));
        ['height_mm','sill_mm'].forEach(k=>document.getElementById(k).addEventListener('input',()=>{document.getElementById('header_height_mm').value=Number(document.getElementById('height_mm').value)+Number(document.getElementById('sill_mm').value);windowUnits?.refresh()}));
        document.getElementById('header_height_mm').addEventListener('input',()=>{document.getElementById('sill_mm').value=Number(document.getElementById('header_height_mm').value)-Number(document.getElementById('height_mm').value);windowUnits?.refresh()});
        form.onsubmit=e=>{e.preventDefault();if(windowUnits&&!windowUnits.sync())return;let values=Object.fromEntries(new FormData(form));if(data.families[values.window_type].operation==='sliding'){values.panel_count=Number(document.getElementById('panel_count').value);values.panel_modes=[...document.querySelectorAll('#modes select')].map(e=>e.value).join(',');values.band_layout=values.sliding_band_layout;values.opening_direction=values.sliding_preset==='fixed_right'?'right':'left'}else delete values.sliding_preset;delete values.sliding_band_layout;Object.keys(values).filter(k=>k.startsWith('mode_')).forEach(k=>delete values[k]);sketchup.save(JSON.stringify(values))};update();if(#{MeasurementUnits.imperial?.to_json})windowUnits=SBGMeasurementUnits.enhanceForm(document,'imperial',#{NUMBERS.keys.reject{|key|key=='sill_pitch_degrees'}.map{|key|'#'+key}.to_json});
        </script>
        <style>body{font:14px "Segoe UI",sans-serif;background:#f7f9fb;color:#17334a;margin:20px}details{border-top:1px solid #dbe3e9;margin-top:16px;padding-top:12px}summary{font-weight:600;cursor:pointer}.component-fields{display:grid;grid-template-columns:1fr 1fr;gap:12px 20px;margin-top:14px}.component-choice{grid-column:1/-1;display:flex;align-items:center;gap:12px;padding-bottom:10px;border-bottom:1px solid #e2e7ec}.component-choice span{flex:1}.component-choice button{padding:5px 9px;margin:0;background:#1688bf;color:white;border:0;border-radius:3px}#arrangement{grid-column:1/-1}.actions{display:flex;justify-content:flex-end;gap:8px;position:sticky;bottom:0;background:#f7f9fb;padding:14px 0;border-top:1px solid #dbe3e9;margin-top:16px}.actions button{margin:0;padding:7px 14px}button{cursor:pointer}button[type=submit]{background:#1688bf;color:white;border:0;border-radius:3px}label{font-weight:600}input,select{font:inherit;border:1px solid #b8c3cc;border-radius:3px}</style>
        <script>#{File.read(File.join(__dir__,'ui','opening_trim_choices.js'))}</script>
        <script>#{File.read(File.join(__dir__,'ui','opening_colours.js'))}</script>
        <script>#{File.read(File.join(__dir__,'ui','window_components.js'))}</script></body></html>
      HTML
      OpeningColours.attach(@dialog,'choose_window_colour')
      @dialog.add_action_callback('choose_window_component') do |_,slot|
        raise 'Unknown window component' unless %w[window frame glass architrave hardware internal_architrave external_architrave].include?(slot)
        trim = %w[internal_architrave external_architrave].include?(slot)
        ProjectLibrary.choose(target:nil,category:trim ? OpeningTrims::CATEGORY : nil) do |record|
          record = trim ? OpeningTrims.choice(record) : record.slice('id','name')
          @dialog.execute_script("receiveWindowComponent(#{ProjectLibrary.javascript(slot)},#{ProjectLibrary.javascript(record)})") if @dialog.visible?
        end
      rescue StandardError=>error
        @dialog.execute_script("document.getElementById('error').textContent=#{ProjectLibrary.javascript(error.message)}") if @dialog.visible?
      end
      @dialog.add_action_callback('cancel'){@dialog.close}
      @dialog.add_action_callback('save') do |_ctx,payload|
        model=Sketchup.active_model
        started=false
        begin
          values=JSON.parse(payload)
          (NUMBERS.keys+%w[panel_count bottom_band_percent]).each{|k|values[k]=Float(values[k]) if values.key?(k)}
          values['panel_count']=values['panel_count'].to_i if values.key?('panel_count')
          %w[has_lintel include_sill include_winder].each{|k|values[k]=values[k]=='true' if values.key?(k)}
          values['panel_modes']=reverse_panel_modes(values['panel_modes']) if exterior_order_reversed?(wall) && values['panel_modes']
          clean=spec.reject{|k,_|%w[panel_count panel_modes band_layout bottom_band_percent include_winder].include?(k)}
          updated=OpeningColours.validate(OpeningTrims.validate(clean.merge(values)))
          raise ArgumentError,'Selected window or wall was removed. Close and reopen the editor.' unless window.valid? && wall.valid?
          model.start_operation('SBG edit window',true);started=true
          model.entities.erase_entities(window)
          wall.set_attribute(Generators::DICTIONARY,'openings_json',Generators.wall_openings(wall).reject{|o|o['id']==spec['id']}.to_json)
          Generators.insert_window(model,wall,updated['width_mm'],updated['height_mm'],updated['sill_mm'],segment_index:updated['segment_index'].to_i,offset_mm:updated['offset_mm'].to_f,options:updated)
          model.commit_operation;started=false;@dialog.close
        rescue StandardError=>error
          model.abort_operation if started
          @dialog.execute_script("document.getElementById('error').textContent=#{JSON.generate(error.message)}")
        end
      end
      @dialog.show
    end
  end
end
