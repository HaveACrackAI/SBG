/* Construction metadata belongs to this wall; personal presets are copied. */
(() => {
  const form = document.getElementById('wallForm');
  const cfg = window.sbgWallLibrary;
  if (!form || !cfg) return;
  const explicitMaterials=window.sbgExplicitWallMaterials=new Set();
  const clone = value => JSON.parse(JSON.stringify(value));
  cfg.layers = cfg.layers || []; cfg.components = cfg.components || {};cfg.skirting=cfg.skirting||{enabled:false,drawn:false,profile:'Square edge',height_mm:0,thickness_mm:0};
  cfg.anchor ||= 'outer';
  const hidden = document.createElement('input');
  hidden.type='hidden'; hidden.name='assembly_payload'; hidden.id='assembly_payload'; hidden.disabled=true;
  form.append(hidden);
  const submit = form.querySelector('button[type=submit]');
  const style=document.createElement('style');style.textContent=`
  body{font:14px 'Segoe UI',Arial;margin:20px;background:#f8fafb;color:#263746}
  h2{font-size:19px;margin-bottom:18px}.grid{gap:12px 16px}
  details{margin:14px 0;padding:12px 0;border-top:1px solid #dbe2e7}summary{font-size:15px;font-weight:600;color:#176b93;cursor:pointer;margin-bottom:10px}
  .wall-preset-bar{display:flex;align-items:end;gap:10px;flex-wrap:wrap;margin-bottom:18px}.wall-preset-bar label{flex:1;min-width:230px}
  .wall-layer-row{display:grid;grid-template-columns:22px 38px minmax(180px,320px) 82px 96px auto;gap:8px;align-items:center;padding:12px 0;border-bottom:1px solid #e1e7eb}
  .wall-layer-row input[type=checkbox]{width:auto;margin:0}.wall-layer-row img{width:38px;height:38px;object-fit:cover;background:#e7edf0;border-radius:3px}
  .wall-layer-row small{display:block;font-size:12px;color:#637782;margin-top:4px}.wall-layer-row label{font-size:12px}.wall-layer-row button{padding:5px 9px;width:auto;white-space:nowrap;justify-self:start;font-size:13px}
  .wall-layer-row .layer-position{grid-column:3/-1}.wall-layer-row .layer-remove{grid-column:3/-1;justify-self:end;width:auto;min-width:0;white-space:nowrap;background:#78858d}
  .wall-components{display:flex;flex-wrap:wrap;gap:16px;border:0;padding:0}.wall-components legend{font-size:15px;font-weight:600;margin:16px 0 12px}.wall-components label{font-weight:400}.wall-components input{display:inline-block;width:auto}
  .preset-name{display:flex;gap:8px;align-items:center;margin:12px 0}.preset-name[hidden]{display:none}
  @media(max-width:690px){.wall-layer-row{grid-template-columns:22px 38px 1fr 70px}.wall-layer-row .layer-thickness{grid-column:3}.wall-layer-row .layer-representation{grid-column:3}.wall-layer-row .layer-position{grid-column:3/-1}.wall-layer-row button{grid-column:4}}
  `;document.head.append(style);
  ['wall_type','external_cavity_mm','external_material','internal_masonry','internal_lining','framing_material'].forEach(id=>{const field=document.getElementById(id);if(field)field.parentElement.style.display='none';});

  const legacyDetails=[];
  const sections = [...form.querySelectorAll('.section')];
  sections.forEach(title => {
    if (!['Framing','Finishes and overrides'].includes(title.textContent.trim())) return;
    const group=document.createElement('details'); group.style.gridColumn='1/-1';
    const heading=document.createElement('summary'); heading.textContent=title.textContent;
    const body=document.createElement('div'); body.className='grid';
    title.before(group); group.append(heading,body);legacyDetails.push(group);
    while(title.nextElementSibling && !title.nextElementSibling.classList.contains('section')) body.append(title.nextElementSibling);
    title.remove();
  });
  const section=document.createElement('details'); section.open=true;
  const summary=document.createElement('summary'); summary.textContent='Wall build-up · outside to inside'; section.append(summary);
  const orderedBox=document.createElement('div');orderedBox.id='wallOrderedMode';
  let ordered=!!cfg.layer_stack;
  SBGOrderedLayers.restore(cfg.layers.filter(row=>row.core).map(row=>row.id),cfg.layers,cfg.layer_stack,{['after:'+cfg.layers.filter(row=>row.core).at(-1)?.id]:'inside_lining'});
  const baseline = JSON.stringify({layer_stack:cfg.layer_stack||null,layers:cfg.layers,components:cfg.components,skirting:cfg.skirting,anchor:cfg.anchor});
  const rows=document.createElement('div');rows.id='wallCoreLayers'; section.append(rows,orderedBox);
  const addedRows=document.createElement('div');addedRows.id='wallAdditionalLayers';section.append(addedRows);
  const add=document.createElement('button'); add.type='button'; add.textContent='Add layer'; section.append(add);
  const componentBox=document.createElement('fieldset');
  componentBox.className='wall-components';const legend=document.createElement('legend'); legend.textContent='Associated components'; componentBox.append(legend); section.append(componentBox);
  const status=document.createElement('p'); status.setAttribute('role','status'); section.append(status);
  const head=document.createElement('div'); head.className='wall-preset-bar';
  const preset=document.createElement('select'); preset.setAttribute('aria-label','Personal wall presets'); [...document.getElementById('wall_type').options].forEach(o=>preset.add(new Option(o.textContent,'builtin:'+o.value)));preset.value='builtin:'+document.getElementById('wall_type').value;
  const naming=document.createElement('div');naming.className='preset-name';naming.hidden=true;const name=document.createElement('input'); name.placeholder='New personal preset name'; name.setAttribute('aria-label','Personal preset name');
  const create=document.createElement('button');create.type='button';create.textContent='New preset';create.onclick=()=>{naming.hidden=false;name.value='';name.focus();status.textContent='Choose your base construction, adjust its build-up, give it a name and save a new personal preset.';};
  const save=document.createElement('button'); save.type='button'; save.textContent='Save as personal preset'; const presetLabel=document.createElement('label');presetLabel.textContent='Construction preset';presetLabel.append(preset);head.append(presetLabel,create);naming.append(name,save);form.prepend(naming);form.prepend(head);
  submit.parentElement.before(section);legacyDetails.forEach(group=>submit.parentElement.before(group));
  const extensionFields=[['external_finish_down_mm','Extend below wall base (mm)'],['external_finish_up_mm','Extend above wall top (mm)']];
  if(extensionFields.some(([id])=>document.getElementById(id))){
    const panel=document.createElement('details');panel.id='wallFinishExtensions';
    const heading=document.createElement('summary');heading.textContent='External finish extensions';
    const body=document.createElement('div');body.className='grid';
    extensionFields.forEach(([id,title])=>{const field=document.getElementById(id);if(!field)return;const row=field.parentElement;const label=row.querySelector('label');if(label)label.textContent=title;body.append(row);});
    const note=document.createElement('small');note.textContent='Extends the external brickwork or cladding. Existing automatic values are retained; frame and internal lining stay unchanged.';
    panel.append(heading,body,note);submit.parentElement.before(panel);
  }
  const skirtPanel=document.createElement('details');const skirtSummary=document.createElement('summary');skirtSummary.textContent='Skirting';skirtPanel.append(skirtSummary);const skirtBody=document.createElement('div');skirtBody.className='grid';skirtPanel.append(skirtBody);submit.parentElement.before(skirtPanel);
  function renderSkirting(){
    skirtBody.replaceChildren();
    const includeLabel=document.createElement('label'),include=document.createElement('input');include.type='checkbox';include.checked=!!cfg.skirting.enabled;include.style.width='auto';includeLabel.append(include,document.createTextNode(' Include skirting'));include.onchange=()=>{cfg.skirting.enabled=include.checked;sync();renderSkirting();};
    const drawLabel=document.createElement('label'),draw=document.createElement('input');draw.type='checkbox';draw.checked=!!cfg.skirting.drawn;draw.style.width='auto';drawLabel.append(draw,document.createTextNode(' Draw skirting'));draw.onchange=()=>{cfg.skirting.drawn=draw.checked;sync();};skirtBody.append(includeLabel,drawLabel);
    if(document.getElementById('wall_type').value==='Internal Only'){
      const label=document.createElement('label');label.textContent='Skirting sides';const sides=document.createElement('select');sides.setAttribute('aria-label','Skirting sides');
      ['Both','Inside','Outside'].forEach(value=>sides.add(new Option(value,value)));sides.value=cfg.skirting.sides||'Both';sides.onchange=()=>{cfg.skirting.sides=sides.value;sync();};label.append(sides);skirtBody.append(label);
    }
    const profile=document.createElement('label');profile.textContent='Profile';const profileName=document.createElement('span');profileName.textContent=cfg.skirting.profile||'Square edge';const choose=document.createElement('button');choose.type='button';choose.textContent='Choose';choose.onclick=()=>sketchup.choose_wall_material(JSON.stringify({id:'skirting',target:'wall.skirting'}));profile.append(profileName,choose);skirtBody.append(profile);
    [['height_mm','Height (mm)'],['thickness_mm','Thickness (mm)']].forEach(([key,title])=>{const label=document.createElement('label');label.textContent=title;const input=document.createElement('input');input.type='number';input.min=0.1;input.step='any';input.value=cfg.skirting[key]||'';input.placeholder='Enter size';input.oninput=()=>{cfg.skirting[key]=Number(input.value);sync();};label.append(input);skirtBody.append(label);});
    const note=document.createElement('small');note.textContent='Inside external walls · choose either or both sides of internal walls · selected profile and size';skirtBody.append(note);
  }
  renderSkirting();
  const anchorLabel=document.createElement('label');anchorLabel.textContent='Keep fixed when build-up changes';
  const anchor=document.createElement('select');anchor.setAttribute('aria-label','Wall construction anchor');anchor.add(new Option('Existing outside face','outer'));anchor.add(new Option('Existing outer frame face','frame'));anchor.value=cfg.anchor;anchor.onchange=()=>{cfg.anchor=anchor.value;sync();};anchorLabel.append(anchor);section.prepend(anchorLabel);
  let pendingPreset=null, awaitingProfile=false;
  const visitedTypes=new Set([document.getElementById('wall_type').value]);
  const defaultFor=type=>{
    if(cfg.defaults_editor)return null;
    const slot=/internal/i.test(type)?'internal_wall':/cladd/i.test(type)?'clad_wall':'brick_wall';
    const spec=(cfg.construction_defaults||{})[slot]?.specification;
    return spec?.fields?.wall_type===type?spec:null;
  };
  const materialSources={finish:'external_material',lining:'internal_lining',frame:'framing_material'};
  function sourceFor(layer){return document.getElementById(layer.role==='masonry' ? (layer.id==='masonry_0'?'external_material':'internal_masonry') : materialSources[layer.role]);}
  function productDepth(layer,record){
    if(!record || layer.role==='frame')return;
    const amount=Number(record.thickness)*(record.dimension_units==='in'?25.4:1);
    if(!record.dimensions_not_applicable?.thickness&&Number.isFinite(amount)&&amount>0)layer.thickness_mm=amount;
  }
  function applyNewMasonryDepths(){
    if(!cfg.us_residential||!cfg.new_wall)return;
    cfg.layers.filter(layer=>layer.role==='masonry').forEach(layer=>{
      productDepth(layer,cfg.material_dimensions?.[sourceFor(layer)?.value]);
    });
  }
  function units(){return typeof wallUnits!=='undefined' ? wallUnits : null;}
  function assembly(){
    const core=cfg.layers.filter(row=>row.core).map(row=>row.id),frame=core.includes('frame')?'frame':core[0];
    const positions={outside_finish:'before:'+core[0],outside_face_of_frame:'before:'+frame,within_frame:'after:frame',inside_face_of_frame:'after:'+frame,inside_lining:'after:'+core.at(-1)};
    cfg.layer_stack=ordered?SBGOrderedLayers.recipe(core,cfg.layers,{id:frame,face:'start'},positions):null;
    return {layer_stack:cfg.layer_stack,layers:cfg.layers,components:cfg.components,skirting:cfg.skirting,anchor:cfg.anchor};
  }
  function sync(){hidden.value=JSON.stringify(assembly());hidden.disabled=hidden.value===baseline;}
  function refreshUnits(){units()?.refresh();}
  function syncCoreFields(){
    const cavity=document.getElementById('external_cavity_mm');
    const frame=document.getElementById('framing_material');
    cfg.layers.forEach(layer=>{
      if(!layer.core)return;
      if(layer.id==='cavity' && cfg.layers.some(r=>r.id==='frame') && cavity) layer.thickness_mm=Number(cavity.value);
      if(layer.id==='frame' && frame){
        const actual=Number(cfg.material_dimensions?.[frame.value]?.section_depth_mm);
        const match=frame.value.match(/(\d+(?:\.\d+)?)\s*[x×]\s*(\d+(?:\.\d+)?)/i);
        if(actual>0)layer.thickness_mm=actual;
        else if(match)layer.thickness_mm=Number(match[1]);
      }
    });
    sync();
  }
  function render(){
    orderedBox.replaceChildren();SBGOrderedLayers.mode(orderedBox,ordered,value=>{ordered=value;if(value)SBGOrderedLayers.prepare(cfg.layers);render();});
    rows.replaceChildren();addedRows.replaceChildren();
    cfg.layers.forEach((layer,index)=>{
      const row=document.createElement('div');row.className='wall-layer-row';
      const enabled=document.createElement('input');enabled.type='checkbox';enabled.checked=layer.enabled!==false;
      if(layer.omitted_by_ceiling_fit)enabled.disabled=true;
      const label=document.createElement('div');const titles={finish:'External finish',frame:'Framing',lining:'Internal lining',membrane:'Sarking / membrane',insulation:'Wall insulation',cavity:'Cavity',masonry:layer.id==='masonry_0'?'External masonry':'Internal masonry'};label.textContent=titles[layer.role]||layer.name||'Layer';const thumb=document.createElement('img');thumb.alt='';const materialName=document.createElement('small');
      enabled.onchange=()=>{layer.enabled=enabled.checked;sync();};
      const material=document.createElement('select');material.setAttribute('aria-label','Material for '+label.textContent);
      const source=sourceFor(layer);
      const unresolved=source&&layer.role==='masonry'&&(cfg.unresolved_masonry_material_ids||[]).includes(layer.material_id)&&!explicitMaterials.has(source.id);
      if(source){[...source.options].forEach(o=>material.add(new Option(o.textContent,o.value)));material.value=source.value;
        material.onchange=()=>{source.value=material.value;source.dispatchEvent(new Event('change',{bubbles:true}));syncCoreFields();render();};
      }else{material.add(new Option(layer.material_name||(layer.representation==='drawn'?'Choose material':'Recorded specification'),layer.material_id||''));material.disabled=true;}
      const layerUnit=cfg.imperial_layer_dimensions?'in':'mm';
      const thickness=document.createElement('input');thickness.type=layerUnit==='in'?'text':'number';thickness.min=0;thickness.step='any';
      thickness.value=layerUnit==='in'?window.SBGMeasurementUnits.formatInches(layer.thickness_mm||0):window.SBGMeasurementUnits.compactNumber(layer.thickness_mm||0);
      let shownThickness=thickness.value;
      thickness.setAttribute('aria-label','Thickness '+layerUnit+' for '+label.textContent);
      const fixed=false;
      thickness.disabled=!!fixed;
      thickness.onchange=()=>{
        if(thickness.value===shownThickness)return;
        try{const amount=layerUnit==='in'?window.SBGMeasurementUnits.parseLength(thickness.value,'imperial'):Number(thickness.value);if(!Number.isFinite(amount)||amount<0)throw Error('Enter a non-negative thickness.');layer.thickness_mm=amount;if(layerUnit==='in')thickness.value=window.SBGMeasurementUnits.formatInches(amount);shownThickness=thickness.value;thickness.setCustomValidity?.('');}catch(error){thickness.setCustomValidity?.(error.message);thickness.reportValidity?.();return;}
        if(layer.id==='cavity'){const field=document.getElementById('external_cavity_mm');field.value=layer.thickness_mm;refreshUnits();}
        if(layer.id==='frame'){status.textContent='Choose the framing section to set framing depth.';syncCoreFields();render();return;}
        sync();
      };
      if(layer.id==='frame')thickness.disabled=true;
      const position=document.createElement('select');position.setAttribute('aria-label','Placement for '+label.textContent);
      if(layer.core){position.add(new Option((layer.position||'outside_to_inside').replaceAll('_',' '),layer.position||'outside_to_inside'));position.disabled=true;}
      else{['outside_finish','outside_face_of_frame','within_frame','inside_face_of_frame','inside_lining'].forEach(v=>position.add(new Option(v.replaceAll('_',' '),v)));if(ordered)cfg.layers.filter(r=>r.core).forEach(r=>position.add(new Option('Before '+r.name,'before:'+r.id)));if(layer.position && ![...position.options].some(o=>o.value===layer.position))position.add(new Option(layer.position.replaceAll('_',' '),layer.position));position.value=layer.position||'outside_face_of_frame';position.onchange=()=>{layer.position=position.value;sync();};}
      const browse=document.createElement('button');browse.type='button';browse.textContent='Choose';browse.setAttribute('aria-label','Choose material from library');
      const targets={finish:document.getElementById('wall_type').value==='Cladding'?'wall.external.cladding':'wall.external.brick',lining:'wall.internal.lining',frame:'wall.framing',masonry:cfg.us_residential?'wall.solid':'wall.external.brick',insulation:'wall.insulation',membrane:'wall.membrane'};
      browse.disabled=layer.role==='cavity';browse.onclick=()=>sketchup.choose_wall_material(JSON.stringify({id:layer.id,target:targets[layer.role]||null}));
      const currentName=unresolved?(layer.material_name||'Saved brick material')+' — unavailable; choose replacement':source?source.value:(layer.material_name||(layer.representation==='drawn'?'Choose material':'Recorded specification'));materialName.textContent=layer.role==='cavity'?'Air space':currentName;label.append(materialName);
      const preview=unresolved?null:(cfg.material_previews||{})[source?source.value:layer.material_id]||layer.preview_image;if(preview)thumb.src=preview;
      const sizeLabel=document.createElement('label');sizeLabel.className='layer-thickness';sizeLabel.textContent='Thickness ('+layerUnit+')';sizeLabel.append(thickness);
      const representation=document.createElement('label');representation.className='layer-representation';const draw=document.createElement('input');draw.type='checkbox';draw.checked=layer.representation==='drawn';draw.disabled=layer.role==='cavity'||(ordered&&layer.physical===false);draw.style.width='auto';draw.onchange=()=>{layer.representation=draw.checked?'drawn':'recorded';render();};representation.append(draw,document.createTextNode(' Draw'));
      row.append(enabled,thumb,label,sizeLabel,representation,browse);
      if(layer.core===false){position.className='layer-position';row.append(position);}

      if(layer.core===false){const text=document.createElement('input');text.value=layer.name||'';text.setAttribute('aria-label','Added layer name');text.oninput=()=>{layer.name=text.value;sync();};
        const note=document.createElement('span');note.textContent=layer.representation==='drawn'?'Generated layer':'Recorded specification only';
        const remove=document.createElement('button');remove.type='button';remove.textContent='Remove layer';remove.onclick=()=>{cfg.layers.splice(index,1);render();};text.className='layer-position';remove.className='layer-remove';row.append(text,remove);if(ordered)SBGOrderedLayers.rowControls(row,cfg.layers,layer,render);}
      (layer.core?rows:addedRows).append(row);
    });
    [...componentBox.querySelectorAll('label')].forEach(e=>e.remove());
    [['lintels','Include lintels'],['wall_ties','Include wall ties'],['flashings','Include flashings']].forEach(([key,text])=>{
      const label=document.createElement('label');label.style.display='block';label.textContent=key==='lintels'?'Include lintels for new openings (individual override available)':text+' (recorded only)';
      const check=document.createElement('input');check.type='checkbox';check.checked=cfg.components[key]===true;check.style.width='auto';
      check.onchange=()=>{cfg.components[key]=check.checked;sync();};label.prepend(check);componentBox.append(label);
    });sync();
  }
  add.onclick=()=>{cfg.layers.push({id:'personal-'+Date.now()+'-'+cfg.layers.length,role:'custom',name:'Additional layer',core:false,enabled:true,thickness_mm:0,position:'outside_finish',representation:'drawn',physical:true});render();};
  save.onclick=()=>{
    if(!name.value.trim()){status.textContent='Enter a name for your personal preset.';name.focus();return;}
    if(awaitingProfile){status.textContent='Wait for the selected construction to load.';return;}
    if(units()&&!units().sync())return;
    syncCoreFields();
    const fields=Object.fromEntries(new FormData(form));delete fields.assembly_payload;
    sketchup.save_wall_preset(JSON.stringify({name:name.value.trim(),fields,assembly:assembly()}));
  };
  window.sbgWallPresets=list=>{const selected=preset.value;preset.replaceChildren();[...document.getElementById('wall_type').options].forEach(o=>preset.add(new Option(o.textContent,'builtin:'+o.value)));(list||[]).forEach(p=>preset.add(new Option(p.name+' · My Presets',p.id)));preset.value=[...preset.options].some(o=>o.value===selected)?selected:'builtin:'+document.getElementById('wall_type').value;window.sbgWallPresetRecords=list||[];};
  function applyPersonal(data){
    Object.entries(data.fields||{}).forEach(([key,value])=>{if(key==='wall_type'||(key==='wall_height_mm'&&!cfg.new_wall&&!cfg.defaults_editor))return;const el=document.getElementById(key);if(el)el.value=value;});
    cfg.finish_draft_fields={masonry_finish_texture_id:data.fields?.masonry_finish_texture_id,internal_masonry_finish_texture_id:data.fields?.internal_masonry_finish_texture_id};
    if(data.assembly){ordered=!!data.assembly.layer_stack;cfg.layer_stack=data.assembly.layer_stack||null;cfg.anchor=data.assembly.anchor||'outer';anchor.value=cfg.anchor;cfg.layers=clone(data.assembly.layers||[]);SBGOrderedLayers.restore(cfg.layers.filter(row=>row.core).map(row=>row.id),cfg.layers,cfg.layer_stack,{['after:'+cfg.layers.filter(row=>row.core).at(-1)?.id]:'inside_lining'});cfg.components=clone(data.assembly.components||{});if(data.assembly.skirting)cfg.skirting=clone(data.assembly.skirting);renderSkirting();}
    refreshUnits();syncCoreFields();render();form.dispatchEvent(new Event('wall-finish-restored'));
  }
  window.restoreWallDraft=data=>{const type=document.getElementById('wall_type');if(data.fields?.wall_type&&type.value!==data.fields.wall_type){pendingPreset=data;type.value=data.fields.wall_type;type.dispatchEvent(new Event('change'));}else applyPersonal(data);};
  preset.onchange=()=>{
    if(preset.value.startsWith('builtin:')){const field=document.getElementById('wall_type');field.value=preset.value.slice(8);field.dispatchEvent(new Event('change'));return;}
    const record=(window.sbgWallPresetRecords||[]).find(p=>p.id===preset.value);if(!record)return;
    const data=record.specification||record, type=document.getElementById('wall_type');
    if(data.fields?.wall_type && type.value!==data.fields.wall_type){pendingPreset=data;type.value=data.fields.wall_type;type.dispatchEvent(new Event('change'));}
    else applyPersonal(data);
  };
  window.receiveWallMaterial=data=>{
    if(data.layer_id==='skirting'){const record=data.record;cfg.skirting.profile_id=record.id;cfg.skirting.profile=record.name;
      const points=record.profile_outline_mm;
      if(points?.length){const xs=points.map(p=>p[0]),ys=points.map(p=>p[1]);cfg.skirting.thickness_mm=Math.max(...xs)-Math.min(...xs);cfg.skirting.height_mm=Math.max(...ys)-Math.min(...ys);}
      else {if(Number(record.height)>0)cfg.skirting.height_mm=Number(record.height);if(Number(record.thickness)>0)cfg.skirting.thickness_mm=Number(record.thickness);}
      renderSkirting();sync();return;}
    const layer=cfg.layers.find(l=>l.id===data.layer_id);if(!layer)return;
    const record=data.record, source=sourceFor(layer), choice=record.choice_label||record.name;
    (cfg.material_dimensions||={})[choice]=record;cfg.material_previews=cfg.material_previews||{};if(record.preview_image)cfg.material_previews[source?choice:record.id]=record.preview_image;
    if(source){explicitMaterials.add(source.id);let option=[...source.options].find(o=>o.value===choice);if(!option){option=new Option(choice,choice);source.add(option);}source.value=choice;source.dispatchEvent(new Event('change',{bubbles:true}));}
    else{layer.material_id=record.id;layer.material_name=record.name;}
    productDepth(layer,record);
    syncCoreFields();render();
  };
  window.receiveWallLayers=data=>{
    cfg.layers=clone(Array.isArray(data)?data:data.layers||[]);ordered=false;cfg.layer_stack=null;
    if(!Array.isArray(data)&&data.components!==undefined)cfg.components=clone(data.components);
    renderSkirting();
    awaitingProfile=false;submit.disabled=false;
    if(pendingPreset){const data=pendingPreset;pendingPreset=null;applyPersonal(data);}else{applyNewMasonryDepths();syncCoreFields();render();}
    status.textContent='Review the selected construction before applying.';
  };
  window.wallLayerError=message=>{awaitingProfile=false;pendingPreset=null;submit.disabled=false;status.textContent=message||'The construction could not be loaded. Choose a construction again before applying.';};
  document.getElementById('wall_type')?.addEventListener('change',()=>{
    const type=document.getElementById('wall_type').value;
    if(!pendingPreset&&!visitedTypes.has(type)){const saved=defaultFor(type);if(saved)pendingPreset=clone(saved);}
    visitedTypes.add(type);
    awaitingProfile=true;submit.disabled=true;status.textContent='Loading selected construction…';sketchup.refresh_wall_layers(type);
  });
  ['external_material','internal_lining','internal_masonry'].forEach(id=>{
    const source=document.getElementById(id);
    source?.addEventListener('change',()=>{const layer=cfg.layers.find(row=>sourceFor(row)===source);if(layer)productDepth(layer,(cfg.material_dimensions||{})[source.value]);syncCoreFields();render();});
  });
  ['external_cavity_mm','framing_material'].forEach(id=>document.getElementById(id)?.addEventListener('change',()=>{syncCoreFields();render();}));
  // Capture before the existing submit listener builds FormData.
  form.addEventListener('submit',event=>{
    if(awaitingProfile){event.preventDefault();event.stopImmediatePropagation();return;}
    if(units()&&!units().sync()){event.preventDefault();event.stopImmediatePropagation();return;}
    // Untouched construction fields must not be resynchronised by a paint edit.
    if(document.getElementById('wall_type').value==='Cladding'&&hidden.disabled&&typeof initialWallValues!=='undefined'){
      const changed=Object.entries(Object.fromEntries(new FormData(form))).filter(([key,value])=>key!=='assembly_payload'&&value!==initialWallValues[key]).map(([key])=>key);
      if(changed.every(key=>['cladding_colour_mode','cladding_colour_hex'].includes(key)))return;
    }
    syncCoreFields();
  },true);
  applyNewMasonryDepths();
  render();
  if(cfg.new_wall){document.querySelector('h2').textContent='Solid Building Group — Choose wall construction';submit.textContent='Use construction → Draw wall';}
  if(cfg.new_wall){
    const saved=defaultFor(document.getElementById('wall_type').value);if(saved)window.restoreWallDraft(clone(saved));
  }
  if(cfg.defaults_editor){
    if(cfg.initial_preset)window.restoreWallDraft(clone(cfg.initial_preset));
    document.querySelector('h2').textContent='Default wall construction';submit.textContent='Save default';
    window.constructionDefaultError=message=>{status.textContent=message;};
    form.addEventListener('submit',event=>{
      event.preventDefault();event.stopImmediatePropagation();
      if(awaitingProfile)return;
      const fields=Object.fromEntries(new FormData(form));delete fields.assembly_payload;
      sketchup.saveConstructionDefaultWall(JSON.stringify({fields,assembly:assembly()}));
    },true);
  }
  sketchup.load_wall_presets();
})();
