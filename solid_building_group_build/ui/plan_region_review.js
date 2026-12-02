// Visual review uses drawing pixels; model offsets remain internal.
function planReviewCanvas(image){
  const canvas=document.createElement('canvas');canvas.width=image.naturalWidth;canvas.height=image.naturalHeight;
  canvas.style.cssText='width:100%;height:auto;border:1px solid #789;cursor:crosshair;touch-action:none';return canvas;
}
function planReviewPoint(canvas,event){const r=canvas.getBoundingClientRect();return [(event.clientX-r.left)*canvas.width/r.width,(event.clientY-r.top)*canvas.height/r.height]}
function planReviewViewport(canvas,label){
  const panel=document.createElement('section'),tools=document.createElement('div'),view=document.createElement('div');panel.style.minWidth='0';
  tools.className='toolbar';view.style.cssText='height:55vh;overflow:auto;border:1px solid #789;position:relative';
  const title=document.createElement('strong');title.textContent=label;tools.append(title);let scale=1,drag=null;
  const zoom=(next,x=view.clientWidth/2,y=view.clientHeight/2)=>{const px=(view.scrollLeft+x)/scale,py=(view.scrollTop+y)/scale;scale=Math.max(.02,Math.min(16,next));canvas.style.width=canvas.width*scale+'px';canvas.style.height=canvas.height*scale+'px';view.scrollLeft=px*scale-x;view.scrollTop=py*scale-y};
  for(const [text,action] of [['−',()=>zoom(scale/1.5)],['+',()=>zoom(scale*1.5)],['Fit',()=>{zoom((view.clientWidth-4)/canvas.width,0,0);view.scrollLeft=0;view.scrollTop=0}]]){const button=document.createElement('button');button.type='button';button.className='action';button.textContent=text;button.setAttribute('aria-label',label+' '+(text==='+'?'zoom in':text==='−'?'zoom out':'fit drawing'));button.onclick=action;tools.append(button)}
  view.append(canvas);panel.append(tools,view);
  view.addEventListener('wheel',event=>{event.preventDefault();const r=view.getBoundingClientRect();zoom(scale*(event.deltaY<0?1.2:1/1.2),event.clientX-r.left,event.clientY-r.top)},{passive:false});
  view.onpointerdown=event=>{canvas.reviewPanned=false;if(event.button!==1&&!event.shiftKey)return;event.preventDefault();drag={x:event.clientX,y:event.clientY,left:view.scrollLeft,top:view.scrollTop};canvas.reviewPanned=true;view.setPointerCapture(event.pointerId)};
  view.onpointermove=event=>{if(!drag)return;view.scrollLeft=drag.left-event.clientX+drag.x;view.scrollTop=drag.top-event.clientY+drag.y};
  view.onpointerup=view.onpointercancel=()=>{drag=null};
  requestAnimationFrame(()=>{zoom((view.clientWidth-4)/canvas.width,0,0);view.scrollLeft=0;view.scrollTop=0});return panel;
}
function planReviewImage(path){return new Promise((resolve,reject)=>{const image=new Image();image.onload=()=>resolve(image);image.onerror=()=>reject(new Error('The drawing preview is unavailable.'));image.src=fileUrl(path)})}
function planReviewDialog(title){
  document.getElementById('planVisualReview')?.remove();const box=document.createElement('dialog');box.id='planVisualReview';box.style.cssText='width:94vw;max-width:1350px;max-height:94vh;overflow:auto';
  const heading=document.createElement('h2');heading.textContent=title;box.append(heading);const close=document.createElement('button');close.className='action';close.textContent='Close';close.onclick=()=>box.remove();box.append(close);document.body.append(box);box.showModal();return box;
}
async function editPlanCrop(id){
  const packet=state.drawing_packets.architectural,area=packet.plan_areas.find(a=>a.id===id),page=packet.pages.find(p=>p.page===area.plan_page);
  const box=planReviewDialog('Crop — '+area.unit_name+' '+area.level_name);
  try{
    const image=await planReviewImage(page.thumbnail_path),canvas=planReviewCanvas(image),note=document.createElement('p');note.textContent='Drag a rectangle around this plan. Include the dimensions and notes you need. The printed scale stays unchanged.';box.append(note,canvas);
    const sheetWidth=page.sheet_width_points||Math.max(...packet.plan_areas.filter(a=>a.plan_page===area.plan_page).map(a=>a.crop_bbox_points[2])),sheetHeight=page.sheet_height_points||Math.max(...packet.plan_areas.filter(a=>a.plan_page===area.plan_page).map(a=>a.crop_bbox_points[3]));
    let start=null,bounds=area.crop_bbox_points.map((v,i)=>v*(i%2?canvas.height/sheetHeight:canvas.width/sheetWidth));
    const draw=()=>{const ctx=canvas.getContext('2d');ctx.drawImage(image,0,0);ctx.strokeStyle='#f47714';ctx.lineWidth=5;ctx.strokeRect(bounds[0],bounds[1],bounds[2]-bounds[0],bounds[3]-bounds[1])};draw();
    canvas.onpointerdown=e=>{start=planReviewPoint(canvas,e);canvas.setPointerCapture(e.pointerId)};
    canvas.onpointermove=e=>{if(!start)return;const p=planReviewPoint(canvas,e);bounds=[Math.max(0,Math.min(start[0],p[0])),Math.max(0,Math.min(start[1],p[1])),Math.min(canvas.width,Math.max(start[0],p[0])),Math.min(canvas.height,Math.max(start[1],p[1]))];draw()};
    canvas.onpointerup=()=>{start=null};const apply=document.createElement('button');apply.className='action primary';apply.textContent='Apply crop';apply.onclick=()=>{const points=bounds.map((v,i)=>v*(i%2?sheetHeight/canvas.height:sheetWidth/canvas.width));sketchup.cropPlanArea(id,JSON.stringify(points),payload());box.remove()};box.append(apply);
  }catch(error){box.append(document.createTextNode(error.message))}
}
function planRigidAlignment(source,target,ratio,rough=false){
  const a=[source[1][0]-source[0][0],source[1][1]-source[0][1]],b=[target[1][0]-target[0][0],target[1][1]-target[0][1]];
  const lengthA=Math.hypot(...a),lengthB=Math.hypot(...b);if(lengthA<20||lengthB<20)throw new Error('Pick two distinct corners farther apart.');
  if(!rough&&Math.abs(lengthA*ratio-lengthB)/lengthB>0.02)throw new Error('The selected distances do not match at the printed scales. Check the corners or scale; the drawing has not been stretched.');
  const angle=Math.atan2(b[1],b[0])-Math.atan2(a[1],a[0]),c=Math.cos(angle)*ratio,s=Math.sin(angle)*ratio;
  return {c,s,x:target[0][0]-c*source[0][0]+s*source[0][1],y:target[0][1]-s*source[0][0]-c*source[0][1],angle};
}
async function alignPlanArea(id){
  const packet=state.drawing_packets.architectural,area=packet.plan_areas.find(a=>a.id===id),site=packet.pages.find(p=>p.role==='site_plan'&&(!area.alignment_site_page||p.page===area.alignment_site_page));
  if(!site)return;const box=planReviewDialog('Align — '+area.unit_name+' '+area.level_name);
  try{
    const [planImage,siteImage]=await Promise.all([planReviewImage(area.underlay_path),planReviewImage(site.thumbnail_path)]),left=planReviewCanvas(planImage),right=planReviewCanvas(siteImage),note=document.createElement('p'),grid=document.createElement('div');grid.style.cssText='display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:12px';grid.append(planReviewViewport(left,'Floor plan'),planReviewViewport(right,'Site plan'));box.append(note,grid);
    const source=[],target=[];let transform=null;note.textContent='Scroll to zoom, or use + / −. Shift-drag or middle-drag to pan. Click two known corners on the cropped plan, then the SAME two corners in the SAME order on the site plan.';
    if(packet.single_plan_alignment_required&&area.rough_alignment_guide){const guide=area.rough_alignment_guide;guide.source_points.forEach(p=>source.push([p[0]*left.width/guide.source_image_size[0],p[1]*left.height/guide.source_image_size[1]]));guide.target_points.forEach(p=>target.push([p[0]*right.width/guide.site_image_size[0],p[1]*right.height/guide.site_image_size[1]]));}
    const widthPoints=site.sheet_width_points||Math.max(...packet.plan_areas.map(a=>a.crop_bbox_points[2]));
    const siteWidth=widthPoints*25.4/72*site.scale_denominator,siteMM=siteWidth/right.width,planMM=area.model_width_mm/left.width;
    const markers=(canvas,image,points)=>{const ctx=canvas.getContext('2d');ctx.drawImage(image,0,0);ctx.fillStyle='#eb5010';ctx.font='30px Segoe UI';points.forEach((p,i)=>{ctx.beginPath();ctx.arc(p[0],p[1],7,0,Math.PI*2);ctx.fill();ctx.fillText(String(i+1),p[0]+10,p[1]-10)})};
    const apply=document.createElement('button');apply.className='action primary';apply.textContent='Use rough guide and calculate alignment';apply.disabled=true;box.append(apply);
    const update=()=>{markers(left,planImage,source);markers(right,siteImage,target);if(source.length!==2||target.length!==2)return;try{transform=planRigidAlignment(source,target,planMM/siteMM,true);const ctx=right.getContext('2d');ctx.save();ctx.globalAlpha=.45;ctx.transform(transform.c,transform.s,-transform.s,transform.c,transform.x,transform.y);ctx.drawImage(planImage,0,0);ctx.restore();note.textContent='This is a rough guide only. Calculate alignment to use printed dimensions and check visible wall outlines at the original scale.';apply.disabled=false}catch(error){note.textContent=error.message;apply.disabled=true}};
    left.onclick=e=>{if(left.reviewPanned||e.shiftKey)return;if(source.length===2){source.length=0;target.length=0;apply.disabled=true}source.push(planReviewPoint(left,e));update()};right.onclick=e=>{if(right.reviewPanned||e.shiftKey||source.length!==2)return;if(target.length===2)target.length=0;target.push(planReviewPoint(right,e));update()};
    apply.onclick=()=>{area.alignment_state='requires_registration';const guide={source_points:source,target_points:target,source_image_size:[left.width,left.height],site_image_size:[right.width,right.height],site_page:site.page};sketchup.refinePlanArea(id,JSON.stringify(guide),payload());box.remove()};update();
  }catch(error){box.append(document.createTextNode(error.message))}
}
async function reviewRefinedAlignment(id){
  const packet=state.drawing_packets.architectural,area=packet.plan_areas.find(a=>a.id===id),site=packet.pages.find(p=>p.role==='site_plan'&&(!area.alignment_site_page||p.page===area.alignment_site_page)),alignment=area.site_alignment;
  if(!alignment||!['vector_wall_corner_pair','printed_dimensions_with_raster_outline_review','manual_scaled_corner_pair'].includes(alignment.method))return;
  const box=planReviewDialog('Calculated alignment — '+area.unit_name+' '+area.level_name);
  try{
    const [planImage,siteImage]=await Promise.all([planReviewImage(area.underlay_path),planReviewImage(site.thumbnail_path)]),canvas=planReviewCanvas(siteImage),ctx=canvas.getContext('2d');ctx.drawImage(siteImage,0,0);
    const siteMM=alignment.site_width_mm/canvas.width,ratio=(area.model_width_mm/planImage.width)/siteMM,angle=-alignment.rotation_degrees*Math.PI/180,c=Math.cos(angle)*ratio,s=Math.sin(angle)*ratio;
    const x=alignment.origin_x_mm/siteMM+s*planImage.height,y=canvas.height-alignment.origin_y_mm/siteMM-c*planImage.height;
    ctx.save();ctx.globalAlpha=.45;ctx.transform(c,s,-s,c,x,y);ctx.drawImage(planImage,0,0);ctx.restore();
    const note=document.createElement('p');note.textContent=alignment.method==='manual_scaled_corner_pair'?(`Your two corner pairs differ by ${Math.round(alignment.length_residual_mm)} mm at the printed scales. The overlay keeps the original scale and shares the difference across both corners. Check that the walls and facing agree before accepting.`):'The software calculated placement from printed dimensions and visible outlines at the original scale. Check this unit’s walls and facing direction in the overlay. No model geometry has moved.';box.append(note,planReviewViewport(canvas,'Alignment overlay'));
    const accept=document.createElement('button');accept.className='action primary';accept.textContent='Accept calculated overlay';accept.onclick=()=>{area.alignment_state='confirmed';renderUnitPlans();renderGate();const survey=state.drawing_packets.survey;if(state.project.dwelling_mode==='single'&&(packet.import_engine?.id||'metric')===(survey?.import_engine?.id||'metric')&&survey?.terrain_evidence?.status==='packet_locked'&&packet.plan_areas.every(row=>row.alignment_state==='confirmed'&&row.site_alignment))sketchup.confirmPlanAlignment(id,payload());else sketchup.saveProject(payload(),false);box.remove()};box.append(accept);
  }catch(error){box.append(document.createTextNode(error.message))}
}
