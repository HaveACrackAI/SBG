// Keep the existing door controls and submission rules; group component choices.
(() => {
  const form=document.getElementById('doorForm'), grid=form.querySelector('.grid');
  const originalOffset=form.elements.offset_mm.value;
  if(!doorUnits && originalOffset.trim() && Number.isFinite(Number(originalOffset))) form.elements.offset_mm.value=String(Math.round(Number(originalOffset)));
  let offsetEdited=false;
  form.elements.offset_mm.addEventListener('input',()=>offsetEdited=true);
  form.addEventListener('formdata',event=>{if(!doorUnits && !offsetEdited)event.formData.set('offset_mm',originalOffset);});
  const groups=[
    ['Door selection',['door_class','door_type','door_style','label'],'door'],
    ['Leaf panels',['leaf_panel_rows','leaf_panel_columns','leaf_left_stile_mm','leaf_right_stile_mm','leaf_top_rail_mm','leaf_bottom_rail_mm','leaf_mullion_mm','leaf_glass_type']],
    ['Size and operation',['width_mm','height_mm','segment_index','offset_mm','swing_position','panel_count','sliding_direction','cavity_direction','garage_motorised']],
    ['Jamb and frame',['frame_type','jamb_material','frame_finish','frame_width_mm','leaf_thickness_mm','include_door_stop'],'jamb'],
    ['Glazing',['sidelights','left_sidelight_mm','right_sidelight_mm','include_highlight','highlight_height_mm','light_glass_type']],
    ['Architraves and trims',['architrave_sides','internal_architrave_width_mm','internal_architrave_thickness_mm']],
    ['Hardware',['hardware_set'],'hardware'],
    ['Lintel',['has_lintel','lintel_bearing_mm','lintel_recess_mm']]
  ];
  const rows=Array.from(grid.querySelectorAll('.row'));
  groups.forEach(([title,fields,slot],index)=>{
    const panel=document.createElement('details');panel.open=index<2;
    const summary=document.createElement('summary');summary.textContent=title;panel.append(summary);
    const body=document.createElement('div');body.className='component-fields';panel.append(body);
    if(slot){
      const row=document.createElement('div');row.className='component-choice';
      const name=document.createElement('span');name.id=`component_${slot}_name`;name.textContent=doorComponents[slot]?.name||'No library product selected';
      const choose=document.createElement('button');choose.type='button';choose.textContent='Choose';choose.onclick=()=>slot==='hardware'?sketchup.choose_door_hardware(JSON.stringify({door_type:form.elements.door_type.value})):sketchup.choose_door_component(slot);
      const id=document.createElement('input');id.type='hidden';id.name=`${slot}_product_id`;id.value=doorComponents[slot]?.id||'';
      const savedName=document.createElement('input');savedName.type='hidden';savedName.name=`${slot}_product_name`;savedName.value=doorComponents[slot]?.name||'';
      row.append(name,choose,id,savedName);body.append(row);
    }
    fields.forEach(field=>{const input=form.elements[field];const row=input?.closest('.row');if(row)body.append(row);});
    grid.append(panel);
  });
  grid.querySelectorAll(':scope > .section').forEach(el=>el.remove());
  if(rows.some(row=>row.parentElement===grid))throw new Error('Door control not assigned to a section');
  const hardwareMode=document.createElement('input');hardwareMode.type='hidden';hardwareMode.name='hardware_mode';hardwareMode.value=doorTrimSpec.hardware_mode||'Legacy';form.append(hardwareMode);
  const hardwareName=document.getElementById('component_hardware_name'),hardwareId=form.elements.hardware_product_id;
  const refreshHardware=()=>{hardwareName.textContent=hardwareMode.value==='Library'?form.elements.hardware_product_name.value:(hardwareMode.value==='Legacy'?'Existing placeholder hardware - choose a replacement or None':'No hardware selected');};
  const noHardware=()=>{hardwareMode.value='None';hardwareId.value='';form.elements.hardware_product_name.value='';['privacy','stop'].forEach(role=>{const id=form.elements[`hardware_${role}_product_id`];if(id){id.value='';form.elements[`hardware_${role}_product_name`].value='';document.getElementById(`component_hardware_${role}_name`).textContent='None';}});refreshHardware();};
  const none=document.createElement('button');none.type='button';none.textContent='None';none.onclick=noHardware;hardwareName.parentElement.append(none);
  form.elements.hardware_set.closest('.row').style.display='none';refreshHardware();
  ['privacy','stop'].forEach(role=>{
    const slot='hardware_'+role,row=document.createElement('div');row.className='component-choice';
    const label=document.createElement('span');label.textContent=role==='privacy'?'Privacy turn / release':'Door stop';row.append(label);
    const name=document.createElement('span');name.id=`component_${slot}_name`;name.textContent=doorTrimSpec[slot+'_product_name']||'None';row.append(name);
    ['id','name'].forEach(key=>{const input=document.createElement('input');input.type='hidden';input.name=slot+'_product_'+key;input.value=doorTrimSpec[input.name]||'';row.append(input);});
    const choose=document.createElement('button');choose.type='button';choose.textContent='Choose';choose.onclick=()=>{if(hardwareMode.value!=='Library'){alert('Choose a library handle first.');return;}sketchup.choose_door_hardware(JSON.stringify({door_type:form.elements.door_type.value,role}));};
    const clear=document.createElement('button');clear.type='button';clear.textContent='None';clear.onclick=()=>{form.elements[slot+'_product_id'].value='';form.elements[slot+'_product_name'].value='';name.textContent='None';};row.append(choose,clear);hardwareName.parentElement.parentElement.append(row);
  });
  const accessoryVisibility=()=>['privacy','stop'].forEach(role=>{document.getElementById(`component_hardware_${role}_name`).parentElement.hidden=!doorHardwareChoices.some(r=>r.hardware_role===role&&r.allowed_door_types.includes(form.elements.door_type.value));});
  accessoryVisibility();['door_type','door_class'].forEach(key=>form.elements[key].addEventListener('change',()=>setTimeout(accessoryVisibility,0)));
  const hardwareVisibility=()=>hardwareName.closest('details').classList.toggle('hidden',['panel_lift','roller','tilt','square_set'].includes(form.elements.door_type.value));hardwareVisibility();['door_type','door_class'].forEach(key=>form.elements[key].addEventListener('change',()=>setTimeout(hardwareVisibility,0)));
  ['door_type','door_class'].forEach(key=>form.elements[key].addEventListener('change',()=>setTimeout(()=>{if(hardwareMode.value==='Library'){const record=doorHardwareChoices.find(r=>r.id===hardwareId.value);if(!record?.allowed_door_types.includes(form.elements.door_type.value))noHardware();}},0)));
  ['door_type','door_class'].forEach(key=>form.elements[key].addEventListener('change',()=>setTimeout(()=>{['privacy','stop'].forEach(role=>{const slot='hardware_'+role,id=form.elements[slot+'_product_id'];if(id.value){const record=doorHardwareChoices.find(r=>r.id===id.value);if(!record?.allowed_door_types.includes(form.elements.door_type.value)){id.value='';form.elements[slot+'_product_name'].value='';document.getElementById(`component_${slot}_name`).textContent='None';}}});},0)));
  SBGOpeningColours(form,doorTrimSpec,[['frame','Frame / aluminium surround'],['jamb','Timber jamb / reveal'],['leaf','Door leaf paint'],['garage','Garage door panel colour']],slot=>sketchup.choose_door_colour(slot));
  const receiveTrim=SBGOpeningTrimChoices(form,doorTrimSpec,slot=>sketchup.choose_door_component(slot),()=>doorUnits);
  window.receiveDoorComponent=(slot,record)=>{
    if(receiveTrim(slot,record))return;
    if(slot==='hardware')hardwareMode.value='Library';
    form.elements[`${slot}_product_id`].value=record.id;
    form.elements[`${slot}_product_name`].value=record.name;
    document.getElementById(`component_${slot}_name`).textContent=record.name;
    if(slot==='hardware')refreshHardware();
  };
})();
