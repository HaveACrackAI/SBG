/* An opt-in physical recipe; legacy specifications keep their original meaning. */
window.SBGOrderedLayers = {
  feedback: new WeakMap(),
  lastMove: new WeakMap(),
  prepare(rows) {
    rows.filter(row=>!row.core).forEach(row=>{row.physical ??= row.representation==='drawn';});
  },
  restore(core, rows, recipe, positions) {
    if(!recipe)return;
    rows.filter(row=>!row.core&&row.physical!==false&&!row.position?.startsWith('within_')).forEach(row=>{
      const index=recipe.order.indexOf(row.id);
      if(index<0)throw Error('Saved physical layer is missing from its order.');
      const next=recipe.order.slice(index+1).find(id=>core.includes(id));
      const anchor=next?'before:'+next:'after:'+core.at(-1);
      row.position=positions[anchor]||anchor;
    });
    const additions=rows.filter(row=>!row.core).sort((a,b)=>recipe.order.indexOf(a.id)-recipe.order.indexOf(b.id));
    rows.splice(0,rows.length,...rows.filter(row=>row.core),...additions);
  },
  recipe(core, rows, datum, positions) {
    const before={},after={};core.forEach(id=>{before[id]=[];after[id]=[];});
    rows.filter(row=>!row.core && row.physical!==false).forEach(row=>{
      const placement=positions[row.position]||row.position;
      const [side,id]=placement.split(':');
      if(!['before','after'].includes(side)||!core.includes(id))throw Error('Choose a physical layer position.');
      (side==='before'?before:after)[id].push(row.id);
    });
    return {version:1,order:core.flatMap(id=>[...before[id],id,...after[id]]),datum};
  },
  ensureStyle() {
    if(!document.getElementById('sbg-ordered-controls-style')){
      const style=document.createElement('style');style.id='sbg-ordered-controls-style';
      style.textContent=`
        .sbg-ordered-mode{display:inline-flex;flex-direction:row;align-items:center;font-size:14px;gap:8px;font-weight:600;white-space:nowrap;margin:12px 0 0}
        .sbg-ordered-mode input[type=checkbox]{width:auto;min-width:0;margin:0}
        .sbg-ordered-note{font-size:13px;line-height:1.5;color:#526875;margin:8px 0 14px}
        .sbg-order-controls{grid-column:1/-1;display:flex;flex-wrap:wrap;align-items:center;gap:10px 24px;padding:12px 0;margin-top:6px;border-top:1px solid #d8e1e7}
        .sbg-order-controls .sbg-physical-choice{display:inline-flex;flex-direction:row;align-items:center;font-size:14px;margin:0;gap:7px;white-space:nowrap;flex:0 0 auto}
        .sbg-order-controls input[type=checkbox]{width:auto;margin:0;flex:0 0 auto}
        .sbg-order-controls .sbg-order-buttons{display:inline-flex;gap:8px;padding-left:20px;border-left:1px solid #bdcbd4}
        .sbg-order-controls .sbg-order-buttons button{min-width:82px;padding:7px 12px;border:1px solid #1279a9;border-radius:4px;background:#fff;color:#17658c;cursor:pointer;font:inherit}
        .sbg-order-controls .sbg-order-buttons button:disabled{background:#edf1f4;color:#73818b;border-color:#cbd5dc;cursor:default;opacity:1}
        .sbg-order-controls .sbg-order-buttons button.sbg-last-move{background:#1688bf;color:white;border-color:#1279a9}
        .sbg-order-controls .sbg-order-buttons button:active:not(:disabled){transform:translateY(1px);box-shadow:inset 0 2px 4px #0004}
        .sbg-order-controls .sbg-order-buttons button:focus-visible{outline:3px solid #78c4ea;outline-offset:2px}
        .sbg-order-controls .sbg-order-feedback{flex:1 0 100%;font-size:12px;color:#526875;margin:0}
      `;
      document.head.append(style);
    }
  },
  mode(container, active, change) {
    this.ensureStyle();
    const label=document.createElement('label'),input=document.createElement('input');
    label.className='sbg-ordered-mode';
    input.type='checkbox';input.checked=active;input.onchange=()=>change(input.checked);
    label.append(input,document.createTextNode(' Ordered physical build-up'));
    const note=document.createElement('p');note.className='sbg-ordered-note';note.textContent='Included physical layers reserve their thickness even with Draw off. Specification-only rows do not. Enabling this converts existing drawn additions; review their positions.';
    container.append(label,note);
  },
  rowControls(container, rows, row, changed) {
    this.ensureStyle();
    const controls=document.createElement('div');controls.className='sbg-order-controls';
    const label=document.createElement('label'),input=document.createElement('input');
    label.className='sbg-physical-choice';
    input.type='checkbox';input.checked=row.physical!==false;
    input.onchange=()=>{row.physical=input.checked;if(!input.checked)row.representation='recorded';this.feedback.set(row,input.checked?'Physical layer enabled.':'Specification only — no physical thickness allowance.');changed();};
    label.append(input,document.createTextNode(' Physical layer'));controls.append(label);
    const buttons=document.createElement('div');buttons.className='sbg-order-buttons';
    const others=rows.map((item,i)=>({item,i})).filter(x=>!x.item.core&&x.item.position===row.position);
    [-1,1].forEach(direction=>{
      const button=document.createElement('button');button.type='button';button.textContent=direction<0?'Earlier':'Later';
      const index=rows.indexOf(row);
      const adjacent=others[others.findIndex(x=>x.item===row)+direction];button.disabled=!adjacent;
      if(this.lastMove.get(row)===direction)button.className='sbg-last-move';
      button.setAttribute('aria-pressed',String(this.lastMove.get(row)===direction));
      button.title=adjacent?'Move '+(direction<0?'before ':'after ')+(adjacent.item.name||'the adjacent added layer'):'No '+(direction<0?'earlier':'later')+' added layer at this position';
      button.onclick=()=>{if(!adjacent)return;this.lastMove.set(row,direction);[rows[index],rows[adjacent.i]]=[rows[adjacent.i],rows[index]];this.feedback.set(row,'Moved '+(row.name||'layer')+' '+(direction<0?'earlier':'later')+'.');changed();};buttons.append(button);
    });
    controls.append(buttons);
    const status=document.createElement('p');status.className='sbg-order-feedback';status.setAttribute('role','status');status.setAttribute('aria-live','polite');
    status.textContent=this.feedback.get(row)||(others.length<2?'Only one added layer at this position.':'Earlier and Later reorder added layers at the same position.');
    controls.append(status);container.append(controls);
  }
};
