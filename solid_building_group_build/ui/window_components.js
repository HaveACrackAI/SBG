(() => {
  const groups=[
    ['Window selection',['window_type','label','range'],'window'],
    ['Size and placement',['width_mm','height_mm','sill_mm','header_height_mm']],
    ['Panel arrangement',[]],
    ['Frame and finish',['frame_type','frame_finish','frame_width_mm','frame_depth_mm','recess_mm'],'frame'],
    ['Glazing',['glass_type'],'glass'],
    ['Sill',['include_sill','sill_depth_mm','sill_thickness_mm','sill_pitch_degrees']],
    ['Architraves and trims',['architrave_sides','internal_architrave_width_mm','internal_architrave_thickness_mm','external_architrave_product','external_architrave_width_mm','external_architrave_thickness_mm']],
    ['Hardware',['include_winder'],'hardware'],
    ['Lintel and structural header',['has_lintel','header_depth_mm','header_thickness_mm','header_bearing_mm']]
  ];
  const oldPanels=[...form.children].filter(e=>e.matches('h3,.grid,section,details'));
  const arrangement=document.getElementById('arrangement');
  groups.forEach(([title,keys,slot],index)=>{
    const panel=document.createElement('details');panel.open=index<2;
    const summary=document.createElement('summary');summary.textContent=title;panel.append(summary);
    const body=document.createElement('div');body.className='component-fields';panel.append(body);
    if(title==='Panel arrangement'){
      const heading=arrangement.querySelector('h3');if(heading)heading.remove();
      body.append(arrangement);
    }
    if(slot){
      const row=document.createElement('div');row.className='component-choice';
      const name=document.createElement('span');name.id=`component_${slot}_name`;name.textContent=s[`${slot}_product_name`]||'No library product selected';
      const choose=document.createElement('button');choose.type='button';choose.textContent='Choose';choose.onclick=()=>sketchup.choose_window_component(slot);
      row.append(name,choose);
      ['id','name'].forEach(key=>{const input=document.createElement('input');input.type='hidden';input.name=`${slot}_product_${key}`;input.value=s[input.name]||'';row.append(input)});
      body.append(row);
    }
    keys.forEach(key=>{const row=document.getElementById('row_'+key);if(row)body.append(row)});
    form.insertBefore(panel,document.getElementById('error'));
  });
  oldPanels.forEach(el=>{if(el.parentElement===form)el.remove()});
  const originalNumbers={};
  Object.keys(data.numbers).forEach(key=>{
    if(windowUnits)return;
    const input=form.elements[key];if(!input||!input.value.trim())return;
    const original=input.value,number=Number(original);if(!Number.isFinite(number))return;
    const shown=key.endsWith('_mm')?String(Math.round(number)):String(Math.round(number*100)/100);
    input.value=shown;input.step='any';originalNumbers[key]={original,shown,edited:false};
    input.addEventListener('input',()=>originalNumbers[key].edited=true);
  });
  form.addEventListener('formdata',event=>{
    Object.entries(originalNumbers).forEach(([key,value])=>{
      if(!value.edited && form.elements[key].value===value.shown && event.formData.has(key))event.formData.set(key,value.original);
    });
  });
  SBGOpeningColours(form,s,[['frame','Window frame colour']],slot=>sketchup.choose_window_colour(slot));
  const receiveTrim=SBGOpeningTrimChoices(form,s,slot=>sketchup.choose_window_component(slot),()=>windowUnits);
  window.receiveWindowComponent=(slot,record)=>{
    if(receiveTrim(slot,record))return;
    form.elements[`${slot}_product_id`].value=record.id;
    form.elements[`${slot}_product_name`].value=record.name;
    document.getElementById(`component_${slot}_name`).textContent=record.name;
  };
})();
