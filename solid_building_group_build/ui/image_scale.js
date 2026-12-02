/* Calibrate a front-on material map from a known distance; stock sizes stay separate. */
'use strict';
window.materialImageRepeat = (width, height, points, distance) => {
  const pixels = Math.hypot((points[1].x-points[0].x)*width, (points[1].y-points[0].y)*height);
  if (![width,height,distance,pixels].every(Number.isFinite) || Math.min(width,height,distance)<=0 || pixels<1)
    throw new Error('Mark two different points and enter a positive distance.');
  return {width:width*distance/pixels,height:height*distance/pixels};
};
(() => {
  const form=document.getElementById('form'), preview=document.getElementById('preview');
  const panel=document.createElement('fieldset');panel.hidden=true;
  panel.innerHTML='<legend>Image scale</legend><p>Use a front-on texture image. Choose plain colour, a complete sheet, or mark a known distance between grooves, board edges or brick joints.</p><label>Image type<select id="scaleMode"><option value="">Choose image type</option><option value="plain">Plain colour — no pattern scale</option><option value="measure">Pattern — measure two points</option><option value="sheet">One complete sheet</option></select></label><div id="scaleMeasure" hidden><p>Click two points on the image, then enter the real distance between them.</p><canvas id="scaleCanvas" style="max-width:100%;height:auto;cursor:crosshair;border:1px solid #aebdc5" aria-label="Mark two measurement points on the material image"></canvas><button type="button" id="scaleReset">Clear points</button><label>Known distance<input id="scaleDistance" type="number" min="0.001" step="any"></label></div><div id="scaleSheet" class="fields" hidden><label>Image covers sheet width<input id="scaleSheetWidth" type="number" min="0.001" step="any"></label><label>Image covers sheet height<input id="scaleSheetHeight" type="number" min="0.001" step="any"></label></div><label id="scaleUnitLabel" hidden>Measurement units<select id="scaleUnit"><option value="mm">Millimetres</option><option value="in">Inches</option></select></label><p><button id="scaleApply" type="button" hidden>Apply image scale</button></p><p id="scaleResult" role="status"></p>';
  document.getElementById('image').parentElement.after(panel);
  const button=document.createElement('button');button.type='button';button.textContent='Set image scale';
  document.getElementById('image').after(button);
  const el=id=>document.getElementById(id),canvas=el('scaleCanvas'),ctx=canvas.getContext('2d');
  let image=null,points=[],required=false,applied=false,cursor={x:.5,y:.5};
  canvas.tabIndex=0;canvas.setAttribute('aria-label','Image measurement. Use arrow keys to move the marker, then Enter to mark each point. Hold Shift for larger steps.');
  const clearRepeats=()=>{['width','height'].forEach(axis=>{form.elements['texture_repeat_'+axis].value='';delete editing['texture_'+axis];delete editing['texture_repeat_'+axis];});delete editing.image_calibration;};
  function draw(){if(!image)return;ctx.clearRect(0,0,canvas.width,canvas.height);ctx.drawImage(image,0,0,canvas.width,canvas.height);ctx.strokeStyle='#ec1845';ctx.fillStyle='#ec1845';ctx.lineWidth=2;points.forEach((p,i)=>{const x=p.x*canvas.width,y=p.y*canvas.height;ctx.beginPath();ctx.arc(x,y,5,0,Math.PI*2);ctx.stroke();ctx.fillText(String(i+1),x+8,y+12);});if(points.length===2){ctx.beginPath();ctx.moveTo(points[0].x*canvas.width,points[0].y*canvas.height);ctx.lineTo(points[1].x*canvas.width,points[1].y*canvas.height);ctx.stroke();}if(document.activeElement===canvas){const x=cursor.x*canvas.width,y=cursor.y*canvas.height;ctx.strokeRect(x-4,y-4,8,8);}}
  function invalidate(){applied=false;el('scaleResult').textContent='Apply the scale after entering your measurement.';}
  function load(){image=null;points=[];const next=new Image();next.onload=()=>{if(next.src!==preview.src)return;image=next;canvas.width=Math.min(900,next.naturalWidth);canvas.height=Math.round(canvas.width*next.naturalHeight/next.naturalWidth);draw();};next.onerror=()=>{el('scaleResult').textContent='The image could not be opened for measurement.';};next.src=preview.src;}
  button.onclick=()=>{if(!editing.image_path){el('imageStatus').textContent='Choose an image first.';return;}panel.hidden=false;load();};
  canvas.onclick=event=>{if(!image)return;const box=canvas.getBoundingClientRect();if(points.length===2)points=[];points.push({x:Math.max(0,Math.min(1,(event.clientX-box.left)/box.width)),y:Math.max(0,Math.min(1,(event.clientY-box.top)/box.height))});invalidate();draw();};
  canvas.onfocus=draw;canvas.onblur=draw;
  canvas.onkeydown=event=>{if(!image)return;const step=(event.shiftKey?10:1)/canvas.width;const moves={ArrowLeft:[-step,0],ArrowRight:[step,0],ArrowUp:[0,-step],ArrowDown:[0,step]};if(moves[event.key]){event.preventDefault();const [x,y]=moves[event.key];cursor={x:Math.max(0,Math.min(1,cursor.x+x)),y:Math.max(0,Math.min(1,cursor.y+y))};draw();}else if(event.key==='Enter'||event.key===' '){event.preventDefault();if(points.length===2)points=[];points.push({...cursor});invalidate();draw();}};
  el('scaleReset').onclick=()=>{points=[];invalidate();draw();};
  el('scaleMode').onchange=()=>{invalidate();const mode=el('scaleMode').value;el('scaleMeasure').hidden=mode!=='measure';el('scaleSheet').hidden=mode!=='sheet';el('scaleUnitLabel').hidden=!['measure','sheet'].includes(mode);el('scaleApply').hidden=!mode;};
  ['scaleDistance','scaleSheetWidth','scaleSheetHeight','scaleUnit'].forEach(id=>el(id).addEventListener('input',invalidate));
  el('scaleApply').onclick=()=>{try{
    const mode=el('scaleMode').value,unit=el('scaleUnit').value;
    if(mode==='plain'){clearRepeats();editing.image_calibration={mode:'plain'};}
    else {
      let repeat;
      if(mode==='measure'){
        if(!image||points.length!==2)throw new Error('Mark two points on the image first.');
        repeat=window.materialImageRepeat(image.naturalWidth,image.naturalHeight,points,Number(el('scaleDistance').value));
      } else if(mode==='sheet') {
        repeat={width:Number(el('scaleSheetWidth').value),height:Number(el('scaleSheetHeight').value)};
        if(!Object.values(repeat).every(v=>Number.isFinite(v)&&v>0))throw new Error('Enter the width and height covered by this image.');
      } else throw new Error('Choose an image type.');
      form.elements.texture_repeat_width.value=Number(repeat.width.toPrecision(10));
      form.elements.texture_repeat_height.value=Number(repeat.height.toPrecision(10));
      form.elements.texture_repeat_units.value=unit;
      editing.image_calibration={mode,units:unit,repeat_width:repeat.width,repeat_height:repeat.height,
        ...(mode==='measure'?{points:points.map(p=>({...p})),distance:Number(el('scaleDistance').value),pixel_width:image.naturalWidth,pixel_height:image.naturalHeight}:{})};
    }
    applied=true;el('scaleResult').textContent=mode==='plain'?'Plain colour selected.':`Image repeat: ${Number(form.elements.texture_repeat_width.value).toFixed(2)} × ${Number(form.elements.texture_repeat_height.value).toFixed(2)} ${unit}.`;
  }catch(error){applied=false;el('scaleResult').textContent=error.message;}};
  window.materialImageScale={
    reset(){panel.hidden=true;points=[];image=null;required=false;applied=false;el('scaleMode').value='';['scaleDistance','scaleSheetWidth','scaleSheetHeight'].forEach(id=>el(id).value='');el('scaleUnit').value='mm';el('scaleResult').textContent='';el('scaleMeasure').hidden=true;el('scaleSheet').hidden=true;el('scaleUnitLabel').hidden=true;el('scaleApply').hidden=true;ctx.clearRect(0,0,canvas.width,canvas.height);},
    imported(){this.reset();clearRepeats();required=true;panel.hidden=false;load();},
    validate(){if((required||!panel.hidden)&&!applied){el('scaleResult').textContent='Choose the image type and apply its scale before saving.';panel.scrollIntoView({block:'nearest'});return false;}return true;}
  };
})();
