# frozen_string_literal: true
module SolidBuildingGroupBuild
  module WindowLayoutEditor
    extend self
    def show(window, wall, previous, updated)
      operation=Catalogue::WINDOW_FAMILIES.fetch(updated['window_type'])[:operation]
      unless %w[sliding awning].include?(operation)
        clean=updated.reject{|k,_|%w[panel_count panel_modes band_layout bottom_band_percent include_winder].include?(k)}
        return apply(window,wall,previous,clean)
      end
      count=updated.fetch('panel_count',Catalogue::WINDOW_FAMILIES.fetch(updated['window_type'])[:panes])
      data={operation:operation,count:count,modes:updated.fetch('panel_modes',''),
        layout:updated.fetch('band_layout','single'),ratio:updated.fetch('bottom_band_percent',50),winder:updated.fetch('include_winder',true)}
      @dialog=UI::HtmlDialog.new(dialog_title:'SBG — Window arrangement',width:480,height:560,scrollable:true,resizable:true)
      @dialog.set_html(<<~HTML)
        <!doctype html><html><head><meta charset="utf-8"><style>
        body{font:14px Arial;padding:16px;color:#263238}label{display:block;margin:14px 0 5px}select,input{padding:6px;width:100%;box-sizing:border-box}button{margin-top:20px;padding:9px 18px}small{color:#536675}.hidden{display:none}</style></head><body>
        <h2>Window arrangement</h2><small>Panels are numbered along the wall run from its start, at the external face. Left/right follows this panel order.</small>
        <form id="f"><label>Panels across</label><select id="count" name="panel_count"></select>
        <div id="sliding"><div id="modes"></div></div>
        <div id="awning"><label>Panel arrangement</label><select id="layout" name="band_layout"><option value="single">Awning only</option><option value="fixed_above_awning">Fixed above, awning below</option><option value="awning_above_fixed">Awning above, fixed below</option></select>
        <div id="split"><label>Bottom band height (%)</label><input type="number" min="20" max="80" name="bottom_band_percent" id="ratio"></div>
        <label>Awning winder</label><select name="include_winder" id="winder"><option value="true">Include</option><option value="false">Omit</option></select></div>
        <button type="submit">Apply window</button><button type="button" onclick="sketchup.cancel()">Cancel</button></form>
        <script>const d=#{ProjectLibrary.javascript(data)};
        const count=document.getElementById('count'),modes=document.getElementById('modes'),layout=document.getElementById('layout');
        count.innerHTML=Array.from({length:d.operation==='sliding'?5:6},(_,i)=>{let n=i+(d.operation==='sliding'?2:1);return `<option>${n}</option>`}).join('');count.value=d.count;
        if(!count.value)count.value=d.operation==='sliding'?2:1;
        document.getElementById('sliding').classList.toggle('hidden',d.operation!=='sliding');document.getElementById('awning').classList.toggle('hidden',d.operation!=='awning');
        function draw(){let old=[...modes.querySelectorAll('select')].map(e=>e.value);let n=Number(count.value);let saved=d.modes.split(',');modes.innerHTML='';for(let i=0;i<n;i++){let label=document.createElement('label');label.textContent=`Panel ${i+1}`;let s=document.createElement('select');s.dataset.panel=i;['fixed',...(i>0?['left']:[]),...(i<n-1?['right']:[])].forEach(v=>{let o=document.createElement('option');o.value=v;o.textContent=v==='fixed'?'Fixed':`Slide ${v}`;s.append(o)});s.value=old[i]||saved[i]||(i===0?'fixed':'left');if(!s.value)s.value='fixed';modes.append(label,s)}}
        function split(){document.getElementById('split').classList.toggle('hidden',layout.value==='single')}
        layout.value=d.layout;document.getElementById('ratio').value=d.ratio;document.getElementById('winder').value=String(d.winder);count.onchange=draw;layout.onchange=split;draw();split();
        document.getElementById('f').onsubmit=e=>{e.preventDefault();let v={panel_count:Number(count.value)};if(d.operation==='sliding')v.panel_modes=[...modes.querySelectorAll('select')].map(s=>s.value).join(',');else{v.band_layout=layout.value;v.include_winder=document.getElementById('winder').value==='true';if(layout.value!=='single')v.bottom_band_percent=Number(document.getElementById('ratio').value)}sketchup.save(JSON.stringify(v))};</script></body></html>
      HTML
      @dialog.add_action_callback('cancel'){@dialog.close}
      @dialog.add_action_callback('save') do |_context,payload|
        values=JSON.parse(payload)
        clean=updated.reject{|k,_|%w[panel_count panel_modes band_layout bottom_band_percent include_winder].include?(k)}
        apply(window,wall,previous,clean.merge(values))
        @dialog.close
      end
      @dialog.show
    end

    def apply(window,wall,previous,updated)
      SolidBuildingGroupBuild.with_operation('SBG window arrangement') do |model|
        raise ArgumentError,'The selected window or host wall no longer exists.' unless window.valid? && wall.valid?
        g=Generators
        model.entities.erase_entities(window)
        wall.set_attribute(g::DICTIONARY,'openings_json',g.wall_openings(wall).reject{|o|o['id']==previous['id']}.to_json)
        g.insert_window(model,wall,updated['width_mm'],updated['height_mm'],updated['sill_mm'],segment_index:updated['segment_index'].to_i,offset_mm:updated['offset_mm'].to_f,options:updated)
      end
    end
  end
end
