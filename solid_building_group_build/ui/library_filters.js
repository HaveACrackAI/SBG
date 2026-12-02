// Browse-only filters keep the existing material editor and callbacks intact.
document.addEventListener('DOMContentLoaded',()=>{
 const subgroup=document.createElement('select');subgroup.setAttribute('aria-label','Product group');
 const brand=document.createElement('select');brand.setAttribute('aria-label','Manufacturer');
 const state=document.createElement('select');state.setAttribute('aria-label','State availability');
 state.append(new Option('All states',''),...['NSW','VIC','QLD'].map(s=>new Option(s,s)));
 $('search').before(subgroup,brand,state);
 let lastCategory=null;const originalRender=render;
 render=function(){
  const category=$('category').value;
  if(category!==lastCategory){
   lastCategory=category;
   for(const [select,key,label] of [[subgroup,'subgroup','All product groups'],[brand,'brand','All manufacturers']]){
    select.replaceChildren(new Option(label,''),...[...new Set(rows.filter(r=>r.category===category).map(r=>r[key]).filter(Boolean))].sort().map(s=>new Option(s,s)));
   }
   state.value='';
  }
  const all=rows;
  rows=all.filter(r=>(!subgroup.value||r.subgroup===subgroup.value)&&(!brand.value||r.brand===brand.value)&&(!state.value||(r.states||[]).includes(state.value)));
  try{originalRender()}finally{rows=all}
  const profiles=new Set(all.filter(r=>r.profile_preview_path||r.asset_kind==='profile_geometry').map(r=>r.preview_image));
  document.querySelectorAll('#cards img').forEach(image=>{if(profiles.has(image.getAttribute('src'))){image.style.objectFit='contain';image.style.background='white'}});
 };
 [subgroup,brand,state].forEach(element=>element.addEventListener('input',render));
 const originalOpen=open;
 open=function(row){
  const uom=$('form').elements.uom;
  if(row?.uom&&![...uom.options].some(option=>option.value===row.uom))uom.add(new Option(row.uom==='m3'?'Cubic metre':row.uom,row.uom));
  originalOpen(row);
 };
});
