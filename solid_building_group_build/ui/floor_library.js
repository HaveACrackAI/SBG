(() => {
  'use strict';
  let config, spec, materials, recorded, ordered=false, dimensionDraft={},edgeOffsetDraft=null,edgeRebateDraft={};
  const display=value=>config.unit==='in'?window.SBGMeasurementUnits.formatInches(value)+'"':String(Number(Number(value).toFixed(2)));
  const byId=id=>document.getElementById(id);
  const copy=value=>JSON.parse(JSON.stringify(value));
  const node=(tag,text)=>{const element=document.createElement(tag);if(text!==undefined)element.textContent=text;return element;};
  const labels={joists:'Joists, perimeter and blocking',bearers:'Bearers',sheeting:'Floor sheeting',concrete:'Concrete',pods:'Waffle pods',foundation:'Foundation masonry',fill:'Prepared fill'};
  const bearerLayout=()=>['timber','slab'].includes(config.kind);
  const thicknessKeys={joists:'joist_depth',bearers:'bearer_depth',sheeting:'sheet',concrete:'topping_mm',pods:'pod_height_mm'};
  function dimensionInput(key){const input=node('input');input.type='text';input.value=Object.prototype.hasOwnProperty.call(dimensionDraft,key)?dimensionDraft[key]:display(spec[key]||0);input.oninput=()=>dimensionDraft[key]=input.value;input.dataset.dimension=key;return input;}
  let nextLayerId=0;
  function renderRecorded(){
    byId('recorded').replaceChildren();
    SBGOrderedLayers.mode(byId('recorded'),ordered,value=>{ordered=value;if(value)SBGOrderedLayers.prepare(recorded);renderRecorded();});
    recorded.forEach((record,index)=>{
      record.id ||= 'floor-layer-'+Date.now()+'-'+nextLayerId++;
      record.position ||= 'above_structure';
      const row=node('div');row.className='recorded';
      const include=node('input');include.type='checkbox';include.checked=record.enabled!==false;include.title='Include layer';include.onchange=()=>record.enabled=include.checked;
      const image=node('img');image.className='material-swatch';image.alt='';const preview=record.preview_image||(config.material_previews||{})[record.material_id];if(preview)image.src=preview;
      const text=node('div',record.name||'Additional layer');text.append(node('small',record.material_name||(record.representation==='drawn'?'Choose material':'Recorded specification')));
      const thickness=node('input');thickness.type='text';thickness.className='recorded-thickness';thickness.value=typeof record.thickness_mm==='number'?display(record.thickness_mm):record.thickness_mm;thickness.oninput=()=>record.thickness_mm=thickness.value;
      const depth=node('label',`Thickness (${config.unit})`);depth.append(thickness);
      const state=node('label'),draw=node('input');draw.type='checkbox';draw.checked=record.representation==='drawn';draw.disabled=ordered&&record.physical===false;draw.onchange=()=>record.representation=draw.checked?'drawn':'recorded';state.append(draw,document.createTextNode(' Draw'));
      const choose=node('button','Choose');choose.onclick=()=>sketchup.chooseFloorMaterial('recorded:'+record.id);
      const position=node('select');position.className='layer-position';position.title='Layer position';
      const positions=[['above_structure','Above existing floor'],['within_structure','Below sheeting / topping (clear spaces)'],['below_structure','Below existing floor']];
      if(ordered&&config.kind==='timber')positions.push(['before:sheeting','Between structure and sheeting']);
      if(!positions.some(([value])=>value===record.position))positions.push([record.position,record.position.replaceAll('_',' ')]);
      positions.forEach(([value,label])=>{const option=node('option',label);option.value=value;position.append(option);});position.value=record.position;position.onchange=()=>record.position=position.value;
      const name=node('input');name.className='layer-position';name.value=record.name;name.placeholder='Layer name';name.oninput=()=>{record.name=name.value;text.textContent=name.value;text.append(node('small',record.material_name||(record.representation==='drawn'?'Choose material':'Recorded specification')));};
      const remove=node('button','Remove layer');remove.className='layer-remove';remove.onclick=()=>{recorded.splice(index,1);renderRecorded();};
      row.append(include,image,text,depth,state,choose,position,name,remove);
      if(config.us_catalogue){
        const finish=node('button','Choose floor finish');
        finish.onclick=()=>sketchup.chooseFloorMaterial('finish:'+record.id);
        choose.after(finish);
      }
      if(ordered)SBGOrderedLayers.rowControls(row,recorded,record,renderRecorded);byId('recorded').append(row);
    });
  }
  function syncDeckingFields(reset=false){
    if(config.kind!=='timber')return;
    const deck=config.decking_products?.[materials.sheeting?.id];
    Object.entries(config.decking_fields||{}).forEach(([key,title])=>{
      if(deck){config.fields[key]=title;if(reset||!Number.isFinite(Number(spec[key]))){spec[key]=deck[key];dimensionDraft[key]=display(deck[key]);}}
      else{delete config.fields[key];delete spec[key];delete dimensionDraft[key];}
    });
  }
  function render(){
    syncDeckingFields();
    document.body.classList.toggle('bearer-layout',bearerLayout());
    if(bearerLayout()){const panel=byId('recordedPanel');panel.open=true;byId('layers').after(panel);}
    byId('type').textContent=spec.type;
    byId('buildDirection').value=spec.placement_side||'Above';
    byId('alignmentPanel').hidden=config.kind!=='timber';byId('alignment').value=spec.floor_alignment||'auto';byId('edgeOffset').value=edgeOffsetDraft??display(spec.floor_edge_offset_mm||0);
    byId('dimensions').replaceChildren();byId('stepDowns').replaceChildren();byId('stepDownPanel').hidden=config.kind!=='slab'||spec.type==='Slab on ground';
    Object.entries(config.fields).forEach(([key,title])=>{
      if(bearerLayout() && config.roles.some(role=>thicknessKeys[role]===key))return;
      const label=node('label',`${title} (${config.unit})`);label.append(dimensionInput(key));byId(key.startsWith('rebate_')?'stepDowns':'dimensions').append(label);
    });
    if(config.kind==='timber'){
      const label=node('label','Joist direction'),direction=node('select');direction.id='direction';
      ['X','Y'].forEach(value=>{const option=node('option',value);option.value=value;direction.append(option);});direction.value=spec.direction||'Y';label.append(direction);byId('dimensions').append(label);
    }
    byId('layers').replaceChildren();
    config.roles.forEach(role=>{
      const record=materials[role]||{},row=node('div');row.className='layer';const image=node('img');image.alt='';const preview=record.preview_image||(config.material_previews||{})[record.id];if(preview)image.src=preview;
      if(bearerLayout()){image.className='material-swatch';image.style.background=role==='sheeting'?'rgb(194,174,132)':'rgb(181,142,92)';}
      const isDeck=role==='sheeting'&&config.decking_products?.[record.id];
      const text=node('div',isDeck?'Deck boards':labels[role]||role);text.append(node('small',record.name||'Existing standard material'));
      const choose=node('button','Choose');choose.onclick=()=>sketchup.chooseFloorMaterial(role);
      let representation;
      if(role==='sheeting'){
        const drawLabel=node('label'),draw=node('input');draw.type='checkbox';draw.id='sheetDrawn';draw.checked=spec.sheet_drawn!==false && spec.show_sheet!==false;drawLabel.append(draw,document.createTextNode(' Draw'));if(bearerLayout())representation=drawLabel;else text.append(drawLabel);
      }
      if(bearerLayout()){
        const key=thicknessKeys[role];const depth=node('label',`${role==='pods'?'Pod height':(config.kind==='slab'&&['Stiffened raft slab','Infill slab'].includes(spec.type)?'Slab thickness':'Thickness')} (${config.unit})`);if(key&&Object.prototype.hasOwnProperty.call(config.fields,key))depth.append(dimensionInput(key));else depth.append(node('span','\u2014'));
        if(!representation){representation=node('label');const draw=node('input');draw.type='checkbox';draw.checked=true;draw.disabled=true;representation.append(draw,document.createTextNode(' Draw'));}
        row.append(node('span'),image,text,depth,representation,choose);
      }else row.append(image,text,choose);byId('layers').append(row);
    });
    renderRecorded();
  }
  function payload(){
    const dimensions={};document.querySelectorAll('[data-dimension]').forEach(input=>{const key=input.dataset.dimension;dimensions[key]=input.value===display(spec[key]||0)?`${spec[key]||0}mm`:input.value;});
    const recordedPayload=recorded.map(row=>({...row,thickness_mm:typeof row.thickness_mm==='number'?`${row.thickness_mm}mm`:row.thickness_mm}));
    const core=config.kind==='timber'?['structure','sheeting']:['structure'];
    const layer_stack=ordered?SBGOrderedLayers.recipe(core,recorded,{id:'structure',face:config.kind==='timber'?'start':'end'},{above_structure:'after:'+core.at(-1),below_structure:'before:structure',within_structure:'after:structure'}):null;
    const data={dimensions,materials,recorded_layers:recordedPayload,layer_stack};

    if(config.kind==='timber'){const offset=byId('edgeOffset').value,storedOffset=spec.floor_edge_offset_mm||0;data.placement_side=byId('buildDirection').value;data.floor_alignment=byId('alignment').value;data.floor_edge_offset=offset===display(storedOffset)?`${storedOffset}mm`:offset;data.direction=byId('direction').value;data.sheet_drawn=byId('sheetDrawn').checked;data.decking_enabled=!!config.decking_products?.[materials.sheeting?.id];}
    return data;
  }
  window.receiveFloorConstruction=data=>{
    byId('apply').textContent=data.defaults_editor?'Save default':'Continue';
    config=data;spec=copy(data.spec);ordered=!!spec.layer_stack;dimensionDraft={};edgeOffsetDraft=null;edgeRebateDraft={};materials=copy(spec.floor_materials||{});recorded=copy(spec.recorded_floor_layers||[]);
    SBGOrderedLayers.restore(config.kind==='timber'?['structure','sheeting']:['structure'],recorded,spec.layer_stack,{'before:structure':'below_structure','after:sheeting':'above_structure','after:structure':'above_structure'});
    byId('preset').replaceChildren();const current=node('option','Current construction');current.value='';byId('preset').append(current);
    (data.presets||[]).forEach(record=>{const option=node('option',record.name);option.value=record.id;byId('preset').append(option);});render();
  };
  window.receiveFloorMaterial=(role,record)=>{if(role.startsWith('recorded:')){const layer=recorded.find(row=>row.id===role.slice(9));if(!layer)return;Object.assign(layer,{material_id:record.id,material_name:record.name,preview_image:record.preview_image});const amount=Number(record.thickness)*(record.dimension_units==='in'?25.4:1);if(!record.dimensions_not_applicable?.thickness&&Number.isFinite(amount)&&amount>0)layer.thickness_mm=amount;renderRecorded();return;}if(config.kind==='timber'){spec.placement_side=byId('buildDirection').value;spec.floor_alignment=byId('alignment').value;edgeOffsetDraft=byId('edgeOffset').value;}document.querySelectorAll('[data-dimension]').forEach(input=>dimensionDraft[input.dataset.dimension]=input.value);if(byId('sheetDrawn')){spec.sheet_drawn=byId('sheetDrawn').checked;if(spec.sheet_drawn)spec.show_sheet=true;}if(byId('direction'))spec.direction=byId('direction').value;materials[role]={id:record.id,name:record.name,preview_image:record.preview_image};
    if(config.kind==='timber'){
      const size=(axis,canonical)=>{
        if(record.dimensions_not_applicable?.[axis])return null;
        const raw=record[axis];
        const value=raw!==null&&raw!==undefined&&raw!==''?Number(raw)*(record.dimension_units==='in'?25.4:1):Number(record[canonical]);
        return Number.isFinite(value)&&value>0?value:null;
      };
      const set=(key,value)=>{if(value!==null&&Object.prototype.hasOwnProperty.call(config.fields,key)){spec[key]=value;dimensionDraft[key]=display(value);}};
      if(role==='joists'){
        const depth=size('height','section_depth_mm'),width=size('width','section_width_mm');
        set('joist_depth',depth);set('joist_width',width);set('rim_depth',depth);set('rim_width',width);
        set('flange',size('flange_thickness','flange_thickness_mm'));set('web',size('web_thickness','web_thickness_mm'));
      }else if(role==='bearers'){
        set('bearer_depth',size('height','section_depth_mm'));set('bearer_width',size('width','section_width_mm'));
      }else if(role==='sheeting'){
        const deck=config.decking_products?.[record.id];
        syncDeckingFields(true);
        set('sheet',size('thickness','section_thickness_mm')??(deck?20:null));
      }
    }
    if(config.kind==='slab'&&spec.type==='Waffle pod slab'&&role==='pods'){
      const units=record.dimension_units==='in'?25.4:1;
      const size=axis=>record.dimensions_not_applicable?.[axis]?null:Number(record[axis])*units;
      const height=size('height'),width=size('width');
      if(Number.isFinite(height)&&height>0){spec.pod_height_mm=height;dimensionDraft.pod_height_mm=display(height);}
      if(Number.isFinite(width)&&width>0){spec.pod_mm=width;dimensionDraft.pod_mm=display(width);}
    }
    render();};
  window.floorError=message=>byId('error').textContent=message;
  byId('preset').onchange=()=>{const anchor=byId('buildDirection').value;const record=config.presets.find(item=>item.id===byId('preset').value);spec=copy(record?{...config.spec,...record.specification.construction}:config.spec);spec.layer_stack=(record?record.specification.construction.layer_stack:config.spec.layer_stack)||null;ordered=!!spec.layer_stack;spec.placement_side=anchor;dimensionDraft={};edgeOffsetDraft=null;edgeRebateDraft={};materials=copy(spec.floor_materials||{});recorded=copy(spec.recorded_floor_layers||[]);SBGOrderedLayers.restore(config.kind==='timber'?['structure','sheeting']:['structure'],recorded,spec.layer_stack,{'before:structure':'below_structure','after:sheeting':'above_structure','after:structure':'above_structure'});render();};
  byId('new').onclick=()=>byId('newPreset').style.display='block';
  byId('savePreset').onclick=()=>sketchup.saveFloorPreset(JSON.stringify({...payload(),name:byId('presetName').value}));
  byId('addLayer').onclick=()=>{recorded.push({name:'Additional layer',thickness_mm:0,representation:'drawn',enabled:true,physical:true,position:'above_structure'});renderRecorded();};
  byId('apply').onclick=()=>sketchup.applyFloorConstruction(JSON.stringify(payload()));
  byId('cancel').onclick=()=>sketchup.cancelFloorConstruction();
  sketchup.loadFloorConstruction();
})();
