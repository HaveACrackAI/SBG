// Independent products; canonical dimensions remain millimetres in both UIs.
window.SBGOpeningTrimChoices = (form, spec, choose, units) => {
  const sides=form.elements.architrave_sides;
  const panel=sides.closest('details').querySelector('.component-fields');
  for(const side of ['internal','external']) {
    const prefix=`${side}_architrave`, row=document.createElement('div');
    row.className='component-choice';row.id=`row_${prefix}_product`;row.dataset.trimSide=side;
    const label=document.createElement('label');label.textContent=side==='internal'?'Internal trim product':'External trim product';label.style.flex='1';
    let product=form.elements[`${prefix}_product`];
    if(product)product.closest('label').remove();
    product=document.createElement('input');product.name=`${prefix}_product`;product.readOnly=true;
    product.value=spec[`${prefix}_product_name`]||spec[`${prefix}_product`]||'Standard trim';label.append(product);
    const id=document.createElement('input');id.type='hidden';id.name=`${prefix}_product_id`;id.value=spec[id.name]||'';
    const name=document.createElement('input');name.type='hidden';name.name=`${prefix}_product_name`;name.value=spec[name.name]||'';
    const button=document.createElement('button');button.type='button';button.textContent='Choose';button.onclick=()=>choose(prefix);
    row.append(label,button,id,name);panel.append(row);
    for(const [dimension,fallback] of [['width',70],['thickness',side==='internal'?18:19]]) {
      const key=`${prefix}_${dimension}_mm`;
      let input=form.elements[key];
      if(!input) {
        const field=document.createElement('label');field.className='row';field.textContent=`${side==='internal'?'Internal':'External'} trim ${dimension} (mm)`;
        input=document.createElement('input');input.type='number';input.name=key;input.value=spec[key]??fallback;field.append(input);panel.append(field);
      }
      const field=input.closest('label,.row');field.dataset.trimSide=side;panel.append(field);
    }
  }
  const extraUnits=units()?SBGMeasurementUnits.enhanceForm(form,'imperial',['[name=external_architrave_width_mm]','[name=external_architrave_thickness_mm]']):null;
  const update=()=>panel.querySelectorAll('[data-trim-side]').forEach(row=>{
    const visible=sides.value==='both'||(sides.value==='internal'&&row.dataset.trimSide==='internal');
    row.classList.toggle('hidden',!visible);
    row.querySelectorAll('button').forEach(button=>button.disabled=!visible);
  });
  sides.addEventListener('change',update);update();
  return (slot,record)=>{
    if(!['internal_architrave','external_architrave'].includes(slot))return false;
    for(const key of ['id','name'])form.elements[`${slot}_product_${key}`].value=record[key];
    form.elements[`${slot}_product`].value=record.name;
    for(const dimension of ['width','thickness']) {
      const input=form.elements[`${slot}_${dimension}_mm`];
      if(Number(record[`${dimension}_mm`])>0){input.value=record[`${dimension}_mm`];input.dispatchEvent(new Event('input',{bubbles:true}));}
    }
    units()?.refresh();extraUnits?.refresh();return true;
  };
};
