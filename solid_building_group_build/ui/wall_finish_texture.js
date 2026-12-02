/* Keep finish kind, library texture and colour independent. */
(() => {
 const cfg=window.sbgWallLibrary||{finish_textures:window.sbgFinishTextureChoices||[]};
 const type=document.getElementById('wall_type');
 if(type)Array.from(type.options).forEach(o=>{if(o.value==='Bagged Brick Veneer')o.textContent='Rendered / Bagged Brick Veneer';});
 const pickers={};
 ['masonry','internal_masonry'].forEach((prefix,index)=>{
  const finish=document.getElementById(prefix+'_finish');if(!finish)return;
  const field=prefix+'_finish_texture_id';
  let select=document.getElementById(field),row;
  if(select){row=select.parentElement;}
  else {
   row=document.createElement('div');row.className='row';row.id=field+'_row';
   const label=document.createElement('label');label.textContent=index?'Face 2 — finish texture':'Finish texture';
   select=document.createElement('select');select.name=select.id=field;
   select.add(new Option('Existing / standard finish texture',''));
   (cfg.finish_textures||[]).forEach(r=>select.add(new Option(r.name,r.id)));
   select.value=cfg.finish_draft_fields?(cfg.finish_draft_fields[field]||''):((cfg.finish_texture_ids||[])[index]||'');
   row.append(label,select);finish.parentElement.after(row);
   if(typeof initialWallValues!=='undefined')initialWallValues[field]=select.value;
  }
  select.style.display='none';
  const image=document.createElement('img');image.alt='';image.style.cssText='width:38px;height:38px;object-fit:cover';
  const name=document.createElement('small');
  const choose=document.createElement('button');choose.type='button';choose.textContent='Choose';choose.id=field+'_choose';
  choose.setAttribute('aria-label',index?'Choose face 2 finish texture from library':'Choose finish texture from library');
  choose.onclick=()=>sketchup.choose_wall_finish_texture(field);
  const standard=document.createElement('button');standard.type='button';standard.textContent='Use standard texture';standard.id=field+'_standard';
  standard.onclick=()=>{select.value='';select.dispatchEvent(new Event('change',{bubbles:true}));};
  row.append(image,name,choose,standard);
  const previews={};
  function update(){
   name.textContent=select.selectedOptions[0]?.textContent||'Existing / standard finish texture';
   const preview=previews[select.value]||(cfg.material_previews||{})[select.value];
   image.style.display=preview?'':'none';if(preview)image.src=preview;
  }
  function toggle(){
   const active=finish.value!=='None'&&!finish.parentElement.classList.contains('hidden');
   row.className=active?'row':'row hidden';select.disabled=!active;update();
  }
  pickers[field]=choice=>{
   if(!Array.from(select.options).some(o=>o.value===choice.id))select.add(new Option(choice.name,choice.id));
   select.value=choice.id;if(choice.preview_image)previews[choice.id]=choice.preview_image;
   select.dispatchEvent(new Event('change',{bubbles:true}));
  };
  select.addEventListener('change',update);finish.addEventListener('change',toggle);type?.addEventListener('change',toggle);
  document.getElementById('wallForm')?.addEventListener('wall-finish-restored',()=>{select.value=cfg.finish_draft_fields?.[field]||'';toggle();});
  toggle();
 });
 window.receiveWallFinishTexture=choice=>pickers[choice.field]?.(choice);
})();
