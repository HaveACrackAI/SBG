(function(){
  'use strict';
  let report=null,loading=false;
  const $=id=>document.getElementById(id),format=n=>new Intl.NumberFormat(undefined,{maximumFractionDigits:3}).format(n);
  const columns=[['Family / product','material'],['Quick specification','specification'],['Total quantity','quantity'],['Unit','unit'],['Material cost','price']];
  function status(message,error=false){$('materialStatus').textContent=message;$('materialStatus').classList.toggle('error',error);}
  function visible(){return report?MaterialSummary.filter(report.rows,$('materialCategory').value,$('materialSearch').value):[];}
  function render(){
    const rows=visible(),body=$('materialTable').querySelector('tbody');body.replaceChildren();
    const fragment=document.createDocumentFragment(),families=new Map();
    for(const row of rows){
      let products=families.get(row.category);if(!products){products=new Map();families.set(row.category,products);}
      const identity=MaterialSummary.productGroupKey(row);
      const group=products.get(identity)||{row,rows:[],known:0,missing:0};
      group.rows.push(row);if(row.quantity===null)group.missing++;else group.known+=row.quantity;products.set(identity,group);
    }
    function cell(tr,text,span=1){const td=document.createElement('td');td.colSpan=span;td.textContent=text;td.style.cssText='padding:8px;border-bottom:1px solid #d4dee3;vertical-align:top';tr.appendChild(td);return td;}
    for(const[family,products]of families){
      const heading=document.createElement('tr');heading.style.cssText='background:#e1f1f8;font-weight:600';
      const totals=MaterialSummary.subtotals([...products.values()].flatMap(p=>p.rows)).map(g=>`${format(g.quantity)} ${g.unit}${g.basis==='Model quantities'?'':` (${g.basis})`}${g.reviewRows?' + unavailable items':''}`).join(' · ');
      cell(heading,`${family} · ${totals}`,5);fragment.appendChild(heading);
      let section='',sectionRows=[],sectionOpen=true;
      const ordered=[...products.values()].sort((a,b)=>(a.row.section||'').localeCompare(b.row.section||'')||a.row.material.localeCompare(b.row.material));
      for(const{row,rows:parts,known,missing}of ordered){
        if(row.section&&row.section!==section){
          section=row.section;const children=[];sectionRows=children;sectionOpen=section.endsWith('assemblies');
          const line=document.createElement('tr'),button=document.createElement('button');button.type='button';button.style.cssText='border:0;background:transparent;color:inherit;cursor:pointer;font-weight:600';
          const sectionTotals=MaterialSummary.subtotals(ordered.filter(p=>p.row.section===section).flatMap(p=>p.rows)).map(g=>`${format(g.quantity)} ${g.unit}${g.reviewRows?' + unavailable items':''}`).join(' · ');
          const sectionLabel=section+' · '+sectionTotals;
          button.textContent=(sectionOpen?'▾ ':'▸ ')+sectionLabel;button.setAttribute('aria-expanded',String(sectionOpen));button.onclick=()=>{const open=button.getAttribute('aria-expanded')!=='true';button.setAttribute('aria-expanded',String(open));button.textContent=(open?'▾ ':'▸ ')+sectionLabel;for(const child of children)child.hidden=!open;};
          cell(line,'',5).appendChild(button);line.style.background='#f1f6f8';fragment.appendChild(line);
        }
        const tr=document.createElement('tr'),details=document.createElement('details'),summary=document.createElement('summary');
        if(row.section){tr.hidden=!sectionOpen;sectionRows.push(tr);}
        const itemType=row.quantity_code==='brick_sill'?'Brick window sills':row.quantity_code==='lintel'?'Steel lintels':'';
        summary.textContent=(itemType?itemType+' · ':'')+row.material;summary.style.cursor='pointer';details.appendChild(summary);
        const list=document.createElement('table');list.style.cssText='margin-top:8px;border-collapse:collapse;font-size:12px;white-space:nowrap';
        const header=document.createElement('tr');
        const leafWidth=row.quantity_code==='door';
        const coverage=row.quantity_code==='landscape.fill',itemCount=row.quantity_code==='component.run_length';
        for(const label of ['Item / reference','Room / location','Level','Length (mm)','Height (mm)','Width (mm)',...(leafWidth?['Leaf width (mm)']:[]),...(coverage?['Coverage (m²)']:[]),'Thickness / depth (mm)',...(itemCount?['Count']:[]),'Quantity', 'Unit'])cell(header,label);
        list.appendChild(header);
        for(const part of parts){
          const spec=JSON.parse(part.specification);
          const items=part.items?.length?part.items:[{quantity:part.quantity,level:part.level,dwelling:part.dwelling,dimensions:spec}];
          for(const item of items){const d=item.dimensions||{},line=document.createElement('tr');
            for(const value of [[item.host_reference,item.item_name].filter(Boolean).join(' · ')||'—',item.room||item.host_reference||item.dwelling||'Model item',item.level||'—',d.length_mm,d.height_mm??d.wall_height_mm,d.width_mm??d.component_width_mm,...(leafWidth?[d.leaf_width_mm]:[]),...(coverage?[d.coverage_area_m2]:[]),d.thickness_mm??d.depth_mm??d.stud_depth_mm,...(itemCount?[item.item_count]:[]),item.quantity===null?part.quantity_issue||'Unavailable':item.quantity,part.unit])cell(line,typeof value==='number'?format(value):value??'—');
            list.appendChild(line);
          }
        }
        details.appendChild(list);
        const note=document.createElement('p');note.textContent=[...new Set(parts.map(p=>p.basis))].join(' · ');note.className='muted';details.appendChild(note);
        cell(tr,'').appendChild(details);
        const spec=JSON.parse(row.specification);
        const kinds={masonry:'Wall faces',brick_sill:'Window sills',cladding:'Cladding faces',lining:'Sheet lining',sarking:'Sarking',insulation:'Insulation',lintel:'Masonry lintel',fence:'Fence run','framing.wall_run':'Wall runs'};
        const quick=row.quantity_code==='window'?[spec.frame_type,spec.frame_finish,spec.glazing,spec.glass_type].filter(Boolean).join(' · '):row.quantity_code==='component.run_length'?'Joinery run':row.quantity_code==='framing'&&spec.width_mm&&spec.thickness_mm?`${spec.width_mm} × ${spec.thickness_mm} mm`:
          row.unit==='ea'?[spec.door_type,spec.hardware_function,spec.width_mm&&spec.height_mm?`${spec.width_mm} × ${spec.height_mm} mm`:null].filter(Boolean).join(' · '):kinds[row.quantity_code]||'';
        const recorded=parts.some(p=>p.quantity_status==='recorded_dimensions_unverified');
        cell(tr,quick||'—');cell(tr,missing?(known?`${format(known)} measured · incomplete`:row.quantity_issue||'Unavailable'):format(known)+(recorded?' recorded':''));cell(tr,row.unit);
        const costs=MaterialSummary.totals(parts),cost=Object.entries(costs).map(([currency,total])=>`${currency} ${format(total)}`).join(' / ');
        cell(tr,cost+(cost&&parts.some(p=>!p.price)?' · incomplete':'')||'Unpriced');fragment.appendChild(tr);
      }
    }
    body.appendChild(fragment);
    const priced=rows.filter(r=>r.price).length,totals=MaterialSummary.totals(rows);
    $('materialTotals').textContent=`${rows.length} rows shown · ${priced} priced · ${rows.length-priced} unpriced. `+Object.entries(totals).map(([currency,total])=>`Priced materials subtotal ${currency} ${format(total)}`).join(' · ');
  }
  function request(){
    if(loading)return;loading=true;report=null;$('materialRefresh').disabled=true;$('materialCopy').disabled=true;$('materialData').disabled=true;
    $('materialCopyFallback')?.remove();
    $('materialTable').querySelector('tbody').replaceChildren();$('materialTotals').textContent='';$('materialWarnings').hidden=true;
    status('Reading model materials…');
    if(!window.sketchup?.requestMaterialSummary){window.MaterialSummaryUI.fail('The Material Summary reader is not loaded.');return;}
    sketchup.requestMaterialSummary();
  }
  async function copy(kind){
    if(!report||loading)return;
    const copiedReport=report;
    const rows=visible(),text=kind==='csv'?MaterialSummary.csv(rows):JSON.stringify({...report,rows},null,2);
    try{await navigator.clipboard.writeText(text);if(report!==copiedReport||loading)return;status(`Copied ${rows.length} visible rows${kind==='csv'?' as a table':' with dimensions, locations and source details'}.`);}
    catch(_){if(report!==copiedReport||loading)return;status('Clipboard unavailable. Select and copy the report data below.',true);
      let field=$('materialCopyFallback');if(!field){field=document.createElement('textarea');field.id='materialCopyFallback';field.readOnly=true;$('materials').appendChild(field);}field.value=text;field.focus();field.select();}
  }
  window.MaterialSummaryUI={
    receive(snapshot){
      try{report=MaterialSummary.build(snapshot);loading=false;$('materialRefresh').disabled=false;$('materialCopy').disabled=false;$('materialData').disabled=false;
        const selected=$('materialCategory').value;$('materialCategory').replaceChildren(new Option('All materials',''));
        for(const category of [...new Set(report.rows.map(r=>r.category))].sort())$('materialCategory').add(new Option(category,category));
        if([...$('materialCategory').options].some(o=>o.value===selected))$('materialCategory').value=selected;
        status(`${report.model_name||'Current model'} · ${report.rows.length} material rows · refreshed ${new Date(report.generated_at).toLocaleTimeString()}`);
        $('materialWarnings').textContent=report.warnings.join(' ');$('materialWarnings').hidden=!report.warnings.length;render();
      }catch(error){this.fail(error.message);}
    },
    fail(message){loading=false;report=null;$('materialRefresh').disabled=false;$('materialCopy').disabled=true;$('materialData').disabled=true;$('materialCopyFallback')?.remove();$('materialTable').querySelector('tbody').replaceChildren();$('materialTotals').textContent='';$('materialWarnings').hidden=true;status(message,true);}
  };
  const head=$('materialTable').querySelector('thead'),tr=document.createElement('tr');
  for(const[label]of columns){const th=document.createElement('th');th.textContent=label;th.style.cssText='padding:8px;border-bottom:2px solid #7eaabc';tr.appendChild(th);}head.appendChild(tr);
  $('materialRefresh').onclick=request;$('materialCategory').onchange=render;$('materialSearch').oninput=render;
  $('materialCopy').onclick=()=>copy('csv');$('materialData').onclick=()=>copy('json');$('materialCopy').disabled=true;$('materialData').disabled=true;
  document.querySelector('[data-tab="materials"]').addEventListener('click',()=>{if(!loading)request();});
})();
