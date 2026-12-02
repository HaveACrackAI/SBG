/* Library colours feed the existing finish field; custom colours remain available. */
(() => {
  const fields=['masonry_finish_colour_hex','internal_masonry_finish_colour_hex','cladding_colour_hex'];
  const mode=document.getElementById('cladding_colour_mode'),cladding=document.getElementById('cladding_colour_hex');
  function toggleCladding(){
    if(!mode||!cladding)return;
    const active=document.getElementById('wall_type')?.value==='Cladding';
    mode.parentElement.classList.toggle('hidden',!active);
    cladding.parentElement.classList.toggle('hidden',!active||mode.value!=='Painted');
    mode.disabled=!active;cladding.disabled=!active||mode.value!=='Painted';
  }
  mode?.addEventListener('change',toggleCladding);
  document.getElementById('wall_type')?.addEventListener('change',toggleCladding);
  document.getElementById('wallForm')?.addEventListener('wall-finish-restored',toggleCladding);
  toggleCladding();
  fields.forEach(id=>{
    const field=document.getElementById(id);if(!field||document.getElementById(id+'_library'))return;
    const choose=document.createElement('button');choose.id=id+'_library';choose.type='button';choose.textContent='Choose from Colours';
    choose.onclick=()=>sketchup.choose_wall_finish_colour(id);
    const name=document.createElement('small');name.id=id+'_colour_name';name.textContent='Or choose a custom colour using the colour swatch.';
    field.after(choose,name);
    field.addEventListener('input',()=>name.textContent='Custom colour');
  });
  window.receiveWallFinishColour=choice=>{
    if(!fields.includes(choice.field)||!/^#[0-9a-f]{6}$/i.test(choice.hex))return;
    const field=document.getElementById(choice.field);if(!field)return;
    field.value=choice.hex;field.dispatchEvent(new Event('input',{bubbles:true}));field.dispatchEvent(new Event('change',{bubbles:true}));
    document.getElementById(choice.field+'_colour_name').textContent=choice.name;
  };
})();
