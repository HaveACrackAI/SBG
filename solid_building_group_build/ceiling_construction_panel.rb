# frozen_string_literal: true
require 'json'
require 'cgi'

module SolidBuildingGroupBuild
  module CeilingConstructionPanel
    module_function

    def show(settings, insulation_choices, optional_lining: false, &save)
      dialog = UI::HtmlDialog.new(dialog_title: 'SBG Ceiling Construction', width: 670,
        height: 520, resizable: true, scrollable: true, style: UI::HtmlDialog::STYLE_DIALOG)
      @dialog = dialog
      data = JSON.generate(settings.merge('insulation_options'=>insulation_choices.transform_values { |record| record.fetch('id') })).gsub('<', '\\u003c')
      floor_panel = File.read(File.join(__dir__, 'ui', 'floor_library.html'), encoding: 'UTF-8')
      construction_styles = floor_panel[/<style>(.*?)<\/style>/m, 1]
      raise 'Construction panel stylesheet is unavailable.' unless construction_styles
      wall_script = File.read(File.join(__dir__, 'ui', 'wall_library.js'), encoding: 'UTF-8')
      wall_rows = wall_script.lines.select { |line| line.lstrip.start_with?('.wall-layer-row', '@media') && line.include?('.wall-layer-row') }.join
      dialog.set_html(<<~HTML)
        <!doctype html><meta charset="utf-8">
        <style>#{construction_styles}
#{wall_rows}
        .wall-layer-row .layer-thickness input{display:block;width:100%;min-width:0;box-sizing:border-box}
        .wall-layer-row .layer-representation{display:flex;align-items:center;gap:4px;white-space:nowrap}
        .wall-layer-row .layer-representation input{flex:none}
        </style>
        <body>
        <header><h1>Ceiling construction</h1></header>
        <form id="editor">
          <div class="toolbar"><label>Ceiling shape <select id="shape"><option>Flat</option><option>Raked</option></select></label>
          <label>Wall junction <select id="junction"><option>Square set</option><option>Coved</option></select></label>
          <label id="profile">Cornice profile <span id="cornice">90 mm coved cornice</span><button type="button" onclick="sketchup.chooseCornice()">Choose</button></label></div>
          <h2>Construction layers</h2><div id="layers"></div>
          <div class="wall-layer-row">
            <input type="checkbox" id="includeInsulation" aria-label="Include ceiling insulation">
            <img class="material-swatch" alt="">
            <div>Ceiling insulation<small id="insulation">None</small></div>
            <label class="layer-thickness">Thickness (mm)<input type="number" value="0" disabled></label>
            <label class="layer-representation"><input type="checkbox" disabled> Draw</label>
            <button type="button" class="primary" onclick="sketchup.chooseInsulation()">Choose</button>
          </div>
          <button type="button" class="primary" id="addLayer">Add recorded layer</button>
          <footer><button type="button" onclick="sketchup.cancel()">Cancel</button><button class="primary">Apply</button></footer>
        </form>
        <script>
          const data=#{data}, by=id=>document.getElementById(id);
          by('shape').value=data.ceiling_shape||'Flat';
          by('junction').value=/coved/i.test(data.ceiling_junction||'')?'Coved':'Square set';
          function junction(){by('profile').hidden=by('junction').value!=='Coved';}
          by('junction').onchange=junction;junction();
          let insulationId=data.ceiling_insulation_material_id||null;
          let corniceId=data.ceiling_cornice_profile||'coved_90';
          window.receiveCeilingInsulation=(id,label)=>{insulationId=id;by('insulation').textContent=label;by('includeInsulation').checked=!!id;};
          window.receiveCeilingCornice=(id,label)=>{corniceId=id;by('cornice').textContent=label;};
          if(insulationId)receiveCeilingInsulation(insulationId,Object.keys(data.insulation_options).find(label=>data.insulation_options[label]===insulationId)||'Saved insulation');
          let nextLayer=0;
          function layer(item,required=false){
            const row=document.createElement('div');row.className='wall-layer-row';row.dataset.key=String(nextLayer++);row.dataset.materialId=item.material_id||'';
            const name=document.createElement('input');name.required=true;name.placeholder='Layer material';name.value=item.material||'';name.setAttribute('aria-label','Layer material');
            const thickness=document.createElement('input');thickness.type='number';thickness.min='0.1';thickness.step='any';thickness.required=true;thickness.value=item.thickness_mm||'';thickness.setAttribute('aria-label','Thickness in mm');
            const marker=document.createElement('input');marker.type='checkbox';marker.checked=item.enabled!==false;marker.disabled=required&&!#{optional_lining};
            const swatch=document.createElement('img');swatch.alt='';swatch.className='material-swatch';if(item.preview_image)swatch.src=item.preview_image;
            const title=document.createElement('div');title.textContent=required?'Ceiling lining':'Recorded layer';title.append(name);
            const size=document.createElement('label');size.className='layer-thickness';size.textContent='Thickness (mm)';size.append(thickness);
            const draw=document.createElement('label');draw.className='layer-representation';const drawn=document.createElement('input');drawn.type='checkbox';drawn.checked=required;drawn.disabled=true;draw.append(drawn,' Draw');
            drawn.checked=required&&marker.checked;marker.onchange=()=>{drawn.checked=required&&marker.checked;};
            const choose=document.createElement('button');choose.type='button';choose.className='primary';choose.textContent='Choose';choose.onclick=()=>sketchup.chooseMaterial(row.dataset.key,required?'lining':'recorded');
            name.oninput=()=>{row.dataset.materialId='';swatch.removeAttribute('src');};
            row.append(marker,swatch,title,size,draw,choose);
            if(!required){const remove=document.createElement('button');remove.type='button';remove.textContent='Remove';remove.onclick=()=>row.remove();row.append(remove);}
            by('layers').append(row);
          }
          window.receiveCeilingMaterial=(key,record)=>{
            const row=[...by('layers').children].find(item=>item.dataset.key===key);
            if(!row)return;
            row.dataset.materialId=record.id;
            row.querySelector('input[type=text], input:not([type])').value=record.name;
            const swatch=row.querySelector('img');
            if(record.preview_image)swatch.src=record.preview_image;else swatch.removeAttribute('src');
          };
          const rows=data.ceiling_layers||[{material:data.lining||'Gyprock 10mm Standard',thickness_mm:data.thickness_mm||10}];
          rows.forEach((item,index)=>layer(item,index===0));
          by('addLayer').onclick=()=>layer({});
          by('editor').onsubmit=event=>{
            event.preventDefault();
            const layers=[...by('layers').children].map(row=>({material:row.querySelector('input[type=text], input:not([type])').value.trim(),material_id:row.dataset.materialId||null,enabled:row.firstChild.checked,thickness_mm:Number(row.querySelector('[type=number]').value)}));
            sketchup.apply(JSON.stringify({ceiling_shape:by('shape').value,ceiling_junction:by('junction').value,
              ceiling_cornice_profile:by('junction').value==='Coved'?corniceId:null,
              ceiling_insulation_material_id:by('includeInsulation').checked?insulationId:null,ceiling_layers:layers}));
          };
        </script>
      HTML
      dialog.add_action_callback('chooseMaterial') do |_, key, role|
        next unless key.to_s.match?(/\A\d+\z/)
        ProjectLibrary.choose(target: nil, category: role == 'lining' ? 'Sheet Linings' : nil) do |record|
          display = ProjectLibrary.ui_records.find { |row| row['id'] == record['id'] } || record
          dialog.execute_script("window.receiveCeilingMaterial(#{ProjectLibrary.javascript(key.to_s)},#{ProjectLibrary.javascript(display)})")
        end
      rescue StandardError => error
        UI.messagebox(error.message)
      end
      dialog.add_action_callback('chooseInsulation') do
        target = LibraryAdapter.us_residential? ? 'ceiling.insulation' : 'wall.insulation'
        ProjectLibrary.choose(target: target, category: 'Insulation / Sarking') do |record|
          label = insulation_choices.find { |_, choice| choice['id'] == record['id'] }&.first
          if label
            dialog.execute_script("window.receiveCeilingInsulation(#{ProjectLibrary.javascript(record['id'])},#{ProjectLibrary.javascript(label)})")
          else
            UI.messagebox('Choose a ceiling insulation product.')
          end
        end
      rescue StandardError => error
        UI.messagebox(error.message)
      end
      dialog.add_action_callback('chooseCornice') do
        ProjectLibrary.choose(target: nil, category: 'Ceiling Moldings') do |record|
          raise 'Choose a ceiling molding with an outline.' unless record['category']=='Ceiling Moldings' && record['profile_outline_mm'] && !record['reference_only']
          dialog.execute_script("window.receiveCeilingCornice(#{ProjectLibrary.javascript(record.fetch('id'))},#{ProjectLibrary.javascript(record.fetch('name'))})")
        end
      rescue StandardError => error
        UI.messagebox(error.message)
      end
      dialog.add_action_callback('cancel') { dialog.close }
      dialog.add_action_callback('apply') do |_, payload|
        settings = JSON.parse(payload)
        layers = settings.fetch('ceiling_layers')
        raise ArgumentError, 'Enter a material and positive thickness for every layer.' unless
          layers.is_a?(Array) && !layers.empty? && layers.all? do |layer|
            layer['enabled'] == false ||
              (!layer.fetch('material').strip.empty? && Float(layer.fetch('thickness_mm')).finite? &&
                Float(layer.fetch('thickness_mm')).positive?)
          end
        save.call(settings)
        dialog.close
      rescue StandardError => error
        UI.messagebox(error.message)
      end
      dialog.show
    end
  end
end
