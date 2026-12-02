(() => {
 const company=document.getElementById('company');if(!company)return;
 const card=document.createElement('div');card.className='card';
 const title=document.createElement('h2');title.textContent='Construction Defaults';
 const note=document.createElement('p');note.className='muted';note.textContent='Open a construction tool to view and change its default materials and build-up. Save default keeps the changes for new projects. Existing projects and assemblies keep their settings.';
 const grid=document.createElement('div');grid.className='grid';grid.id='constructionDefaultFields';
 const toolbar=document.createElement('div');toolbar.className='toolbar';
 const status=document.createElement('div');status.className='status';status.setAttribute('role','status');
 let current={};
 const use=document.createElement('button');use.className='action';use.textContent='Use these defaults in this project';
 use.onclick=()=>sketchup.useConstructionDefaults(JSON.stringify(Object.fromEntries(Object.entries(current).map(([slot,record])=>[slot,record.id]))));toolbar.append(use);
 window.constructionDefaultsStatus=(message,error=false)=>{status.textContent=message;status.style.color=error?'#a12f27':'';};
 window.receiveConstructionDefaults=data=>{
  current=Object.fromEntries(Object.entries(data.company).filter(([slot])=>Object.hasOwn(data.slots,slot)));grid.replaceChildren();
  for(const [slot,info] of Object.entries(data.slots)){
   const entry=document.createElement('div');
   const button=document.createElement('button');button.className='action';button.dataset.defaultSlot=slot;button.textContent='Edit '+info.label.toLowerCase()+' default';
   button.onclick=()=>sketchup.editConstructionDefault(slot);
   const summary=document.createElement('p');summary.className='muted';summary.textContent=current[slot]?.name||'Not configured — open the tool to set your default.';
   entry.append(button,summary);grid.append(entry);
  }
 };
 card.append(title,note,grid,toolbar,status);company.append(card);
 sketchup.loadConstructionDefaults();
})();
