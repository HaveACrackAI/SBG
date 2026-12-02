window.SBGOpeningColours=(form,spec,slots,choose)=>{
  const section=document.createElement('details');section.open=true;
  const title=document.createElement('summary');title.textContent='Colours and finishes';section.append(title);
  const fields=document.createElement('div');fields.className='component-fields';section.append(fields);
  const controls={};
  for(const [slot,label] of slots){
    const row=document.createElement('div');row.className='component-choice';row.dataset.colourSlot=slot;
    const text=document.createElement('span');text.textContent=label;
    const name=document.createElement('small');text.append(name);
    const inputs={};
    for(const key of ['mode','hex','id','name']){
      const input=document.createElement('input');input.type='hidden';input.name=`${slot}_colour_${key}`;
      input.value=spec[input.name]||(key==='mode'?'Original':'');inputs[key]=input;row.append(input);
    }
    const swatch=document.createElement('input');swatch.type='color';swatch.setAttribute('aria-label',`${label} custom colour`);swatch.style.cssText='width:42px;height:30px;padding:2px;margin:0';
    const button=document.createElement('button');button.type='button';button.textContent='Choose from Colours';button.onclick=()=>choose(slot);
    const original=document.createElement('button');original.type='button';original.textContent='Original';original.onclick=()=>{inputs.mode.value='Original';inputs.hex.value='';inputs.id.value='';inputs.name.value='';refresh();};
    const refresh=()=>{const painted=inputs.mode.value==='Painted';name.textContent=painted?(inputs.name.value||inputs.hex.value):'Original finish';swatch.value=painted?inputs.hex.value:'#ffffff';swatch.style.opacity=painted?'1':'.45';};
    swatch.oninput=()=>{inputs.mode.value='Painted';inputs.hex.value=swatch.value;inputs.id.value='';inputs.name.value='Custom colour';refresh();};
    row.append(text,swatch,button,original);fields.append(row);controls[slot]={inputs,refresh,row};refresh();
  }
  const anchor=form.querySelector('.actions');anchor.parentElement.insertBefore(section,anchor);
  const update=()=>{
    const garage=['panel_lift','roller','tilt'].includes(form.elements.door_type?.value);
    for(const [slot,control] of Object.entries(controls)){
      let visible=true;
      if(form.elements.door_type){
        if(slot==='garage')visible=garage;
        if(slot==='leaf')visible=!garage && form.elements.door_type.value!=='square_set' && form.elements.door_style?.value!=='aluminium_glazed';
        if(slot==='jamb')visible=!garage&&form.elements.frame_type.value==='timber_jamb'&&form.elements.door_type.value!=='square_set';
        if(slot==='frame')visible=!garage&&(form.elements.frame_type.value==='aluminium_frame'||form.elements.door_style?.value==='aluminium_glazed'||['external_glass_hinged','french','sliding','stacker_sliding','bifold'].includes(form.elements.door_type.value));
      }
      control.row.classList.toggle('hidden',!visible);
    }
  };
  for(const key of ['door_type','door_class','door_style','frame_type'])form.elements[key]?.addEventListener('change',()=>setTimeout(update,0));update();
  window.receiveOpeningColour=(slot,record)=>{
    const control=controls[slot];if(!control)return;
    control.inputs.mode.value='Painted';for(const key of ['hex','id','name'])control.inputs[key].value=record[key]||'';control.refresh();
  };
};
