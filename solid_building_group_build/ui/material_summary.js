/* Model quantities only. Estimator references do not invoke its pricing rules. */
(function(root) {
  'use strict';
  const sub=(a,b)=>a.map((v,i)=>v-b[i]);
  const cross=(a,b)=>[a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]];
  const dot=(a,b)=>a.reduce((s,v,i)=>s+v*b[i],0);
  const finite=n=>typeof n==='number'&&Number.isFinite(n)&&n>=0;
  const unit=u=>({each:'ea',m:'lm','m²':'m2','m³':'m3'}[u]||u);
  function productGroupKey(row){
    const spec=JSON.parse(row.specification),name=row.material.replace(/^SBG?\s+/i,'').trim().toLowerCase();
    const role=row.quantity_code==='door'?spec.door_type:row.quantity_code==='window'?spec.window_type:row.quantity_code==='framing.wall_run'?'wall_run':'';
    const finish=row.quantity_code==='window'?[spec.colour,spec.finish,spec.frame_finish,spec.glazing,spec.glass_type].join('|'):spec.colour||spec.finish||'';
    return JSON.stringify([row.category,row.product_key||row.material_id||name,row.unit,role,finish]);
  }
  function classification(c,material) {
    const text=[c.tag,c.entity_role,c.role,c.name].join(' ').toLowerCase();
    if(c.entity_kind==='driveway')return ['Slabs and Footings','concrete','m3'];
    if (/lintel/.test(text)) return ['Steel','lintel','lm'];
    if (c.entity_role==='brick_window_sill') return ['Brickwork','brick_sill','lm'];
    if (c.entity_role==='fence_run'||/SB_FENCE/i.test(c.tag||'')) return ['Fencing','fence','lm'];
    if (/door_hardware|hardware_component|door_stop|jamb_stop/.test(text)) return ['Door hardware','hardware','ea'];
    if (/door_leaf|door_panel|door_jamb/.test(text)) return ['Doors & windows','door_part','ea'];
    if (/SB_WINDOW_GLASS/i.test(c.tag||'')) return ['Windows','window_glazing','m2'];
    if (/SB_WINDOW_(FRAMES|SASHES)/i.test(c.tag||'')) return ['Windows','window_frame','lm'];
    const targets=material?.sbg_targets||[],category=material?.category||'';
    if (/SB_ROOF_(FASCIA|GUTTER|BARGE|RIDGE|VALLEY)|flashing|capping/i.test([c.tag,c.name].join(' '))) return ['Roofing','roof_edge','lm'];
    if (/SB_ROOF_COVERING|roof covering/i.test([c.tag,c.name].join(' '))) return ['Roofing','roof_covering','m2'];
    if (/^(compound_roof|skillion_roof|boxed_patio_roof)$/.test(c.entity_kind||'')) return ['Roofing','roof_covering','m2'];
    if(targets.includes('wall.external.brick')||['Masonry','Brickwork / Block Walls','Solid Walls','Solid Wall'].includes(category))return ['Masonry','masonry','m2'];
    if(targets.includes('wall.external.cladding'))return ['Cladding','cladding','m2'];
    if(targets.includes('wall.internal.lining')||targets.includes('ceiling.lining'))return ['Internal Finishes','lining','m2'];
    if(targets.includes('wall.membrane')||targets.includes('roof.membrane'))return ['Insulation / Sarking','sarking','m2'];
    if (/pod/.test(text)) return ['Concrete & pods','pods','ea'];
    if (/skirting/.test(text)) return ['Skirting & trims','skirting','lm'];
    if (/architrave|external_trim/.test(text)) return ['Skirting & trims','architrave','lm'];
    if (/cornice|moulding|molding/.test(text)) return ['Skirting & trims','cornice','lm'];
    if (/sarking|membrane/.test(text)) return ['Sarking & insulation','sarking','m2'];
    if (/insulation|blanket/.test(text)) return ['Sarking & insulation','insulation','m2'];
    if (/masonry|brick|blockwork/.test(text)) return ['Masonry','masonry','m2'];
    if (/cladding|external_finish/.test(text)) return ['Cladding & finishes','cladding','m2'];
    if (/plaster|lining|ceilings|eaves/.test(text)) return ['Linings & ceilings','lining','m2'];
    if (/concrete|slab_(topping|ribs|edge_beams|strip_footings)/.test(text)) return ['Concrete & pods','concrete','m3'];
    if (/framing|headers|stud|joist|bearer|batten|nogging|blocking|plate|trimmer/.test(text)) return ['Framing','framing','lm'];
    if (/fascia|gutter|flashing|capping/.test(text)) return ['Roofing','roof_edge','lm'];
    if (/roof|sheet|deck|floor_finish|tile/.test(text)) return ['Roofing & flooring','surface','m2'];
    if (['lm','m2','m3','ea'].includes(unit(material?.uom))) return [category||'Other model materials','other',unit(material.uom)];
    return ['Other model materials','other',null];
  }
  function metrics(triangles,closed) {
    let signed=0,area=0;const buckets=new Map(),faces=[],vertices=[];
    const origin=triangles[0]?.points?.[0]||[0,0,0];
    for(const tri of triangles){
      const p=tri.points;
      if(!Array.isArray(p)||p.length!==3||p.some(v=>!Array.isArray(v)||v.length!==3||v.some(n=>!Number.isFinite(n))))throw Error('Invalid model geometry. Refresh the report.');
      const a=sub(p[0],origin),b=sub(p[1],origin),c=sub(p[2],origin),normal=cross(sub(b,a),sub(c,a));
      const twice=Math.hypot(...normal);if(twice===0)continue;
      faces.push({normal:normal.map(n=>n/twice),points:p});vertices.push(...p);
      area+=twice/2;signed+=dot(a,cross(b,c))/6;
      const sign=normal.find(n=>Math.abs(n)>1e-8)<0?-1:1;
      const key=normal.map(n=>Math.round(n/twice*sign*1000)).join(',');
      const bucket=buckets.get(key)||{area:0,normal:normal.map(n=>n/twice*sign)};
      bucket.area+=twice/2;buckets.set(key,bucket);
    }
    const volume=closed&&Math.abs(signed)>1e-9?Math.abs(signed)/1e9:null;
    const directions=new Set(faces.map(f=>f.normal.map(n=>Math.round(n*1000)).join(',')));
    const bothSides=faces.some(f=>directions.has(f.normal.map(n=>Math.round(-n*1000)).join(',')));
    let sheetArea=closed||bothSides?null:area/1e6;
    if(closed&&buckets.size){
      const dominant=[...buckets.values()].sort((a,b)=>b.area-a.area)[0],axis=dominant.normal;
      const projections=vertices.map(p=>dot(sub(p,origin),axis)),low=projections.reduce((a,b)=>Math.min(a,b),Infinity),high=projections.reduce((a,b)=>Math.max(a,b),-Infinity);
      const orthogonal=faces.every(f=>Math.abs(dot(f.normal,axis))<1e-6||Math.abs(Math.abs(dot(f.normal,axis))-1)<1e-6);
      const caps=faces.every(f=>Math.abs(dot(f.normal,axis))<1e-6||f.points.every(p=>Math.abs(dot(sub(p,origin),axis)-low)<.001||Math.abs(dot(sub(p,origin),axis)-high)<.001));
      const candidate=dominant.area/2/1e6;
      if(volume!==null&&orthogonal&&caps&&Math.abs(candidate*(high-low)/1000-volume)<Math.max(1e-9,volume*1e-6))sheetArea=candidate;
    }
    return {volume,area:sheetArea};
  }
  function memberDimensions(triangles,closed) {
    if(!closed||!triangles?.length)return null;
    const axes=[];
    for(const {points:p}of triangles){const n=cross(sub(p[1],p[0]),sub(p[2],p[0])),size=Math.hypot(...n);if(size<1e-8)continue;const axis=n.map(x=>x/size);
      if(!axes.some(a=>Math.abs(dot(a,axis))>1-1e-7))axes.push(axis);}
    if(axes.length!==3||axes.some((a,i)=>axes.some((b,j)=>i!==j&&Math.abs(dot(a,b))>1e-7)))return null;
    const points=triangles.flatMap(t=>t.points),origin=points[0];
    const ranges=axes.map(a=>{const projections=points.map(p=>dot(sub(p,origin),a));return {projections,low:Math.min(...projections),high:Math.max(...projections)};});
    if(ranges.some(r=>r.projections.some(v=>Math.min(Math.abs(v-r.low),Math.abs(v-r.high))>.001)))return null;
    // Some generated boxes have reversed faces. Prove all six cap areas
    // instead of depending on their winding for signed volume.
    for(let i=0;i<3;i++){
      const caps=[0,0],expected=ranges.filter((_,j)=>j!==i).reduce((n,r)=>n*(r.high-r.low),1);
      for(const {points:p} of triangles){const n=cross(sub(p[1],p[0]),sub(p[2],p[0])),size=Math.hypot(...n);if(size<1e-8||Math.abs(dot(n,axes[i]))/size<1-1e-7)continue;caps[Math.abs(dot(sub(p[0],origin),axes[i])-ranges[i].low)<.001?0:1]+=size/2;}
      if(caps.some(area=>Math.abs(area-expected)>Math.max(.001,expected*1e-6)))return null;
    }
    const sizes=ranges.map(r=>r.high-r.low).sort((a,b)=>b-a);
    return {length_mm:sizes[0],width_mm:sizes[1],thickness_mm:sizes[2]};
  }
  function trianglePieces(triangles) {
    const owners=new Map(),parents=triangles.map((_,i)=>i),find=i=>parents[i]===i?i:(parents[i]=find(parents[i]));
    triangles.forEach((t,i)=>t.points.forEach(p=>{const key=p.map(n=>Math.round(n*1000)).join(',');if(owners.has(key))parents[find(i)]=find(owners.get(key));else owners.set(key,i);}));
    const pieces=new Map();triangles.forEach((t,i)=>{const key=find(i);if(!pieces.has(key))pieces.set(key,[]);pieces.get(key).push(t);});
    return [...pieces.values()];
  }
  function separateMembers(triangles) {
    return trianglePieces(triangles).map(piece=>{
      const edges=new Map();for(const t of piece)for(let i=0;i<3;i++){const a=t.points[i].map(n=>Math.round(n*1000)).join(','),b=t.points[(i+1)%3].map(n=>Math.round(n*1000)).join(',');const key=[a,b].sort().join('|');edges.set(key,(edges.get(key)||0)+1);}
      return memberDimensions(piece,[...edges.values()].every(count=>count===2));
    });
  }
  function extrusionLength(triangles,closed){
    if(!closed||!triangles.length||trianglePieces(triangles).length!==1)return null;
    const points=triangles.flatMap(t=>t.points),origin=points[0],faces=[],axes=[];
    for(const {points:p}of triangles){const normal=cross(sub(p[1],p[0]),sub(p[2],p[0])),size=Math.hypot(...normal);if(size<1e-8)continue;const n=normal.map(v=>v/size);faces.push({points:p,normal:n,area:size/2});if(!axes.some(a=>Math.abs(dot(a,n))>1-1e-7))axes.push(n);}
    const lengths=[];
    for(const axis of axes){
      const values=points.map(p=>dot(sub(p,origin),axis)),low=Math.min(...values),high=Math.max(...values),length=high-low;
      if(length<=0||values.some(v=>Math.min(Math.abs(v-low),Math.abs(v-high))>.001))continue;
      if(faces.some(f=>Math.abs(dot(f.normal,axis))>1e-6&&Math.abs(dot(f.normal,axis))<1-1e-6))continue;
      const caps=[0,0];for(const f of faces)if(Math.abs(dot(f.normal,axis))>1-1e-6)caps[Math.abs(dot(sub(f.points[0],origin),axis)-low)<.001?0:1]+=f.area;
      if(Math.min(...caps)<=0||Math.abs(caps[0]-caps[1])>Math.max(.001,Math.max(...caps)*1e-6))continue;
      const crossSpan=Math.max(...points.map(p=>{const v=sub(p,origin),along=dot(v,axis);return Math.hypot(...v.map((n,i)=>n-axis[i]*along));}));
      if(length+0.001<crossSpan)continue;
      lengths.push(length);
    }
    return lengths.length?Math.max(...lengths):null;
  }
  function thinPanelArea(triangles,closed) {
    if(!closed||!triangles.length)return null;
    const points=triangles.flatMap(t=>t.points),origin=points[0],centre=[0,1,2].map(i=>points.reduce((n,p)=>n+p[i],0)/points.length),faces=[],axes=[];
    for(const {points:p}of triangles){let n=cross(sub(p[1],p[0]),sub(p[2],p[0])),size=Math.hypot(...n);if(size<1e-8)continue;n=n.map(v=>v/size);if(dot(n,sub(p[0],centre))<0)n=n.map(v=>-v);
      if(points.some(v=>dot(n,sub(v,p[0]))>.001))return null;
      faces.push({points:p,normal:n,area:size/2});let axis=axes.find(a=>Math.abs(dot(a.normal,n))>1-1e-7);if(!axis){axis={normal:n,area:0};axes.push(axis);}axis.area+=size/2;}
    const axis=axes.sort((a,b)=>b.area-a.area)[0]?.normal;if(!axis)return null;
    const projections=points.map(p=>dot(sub(p,origin),axis)),low=Math.min(...projections),high=Math.max(...projections),depth=high-low;
    if(depth<=0||projections.some(v=>Math.min(Math.abs(v-low),Math.abs(v-high))>.001))return null;
    const areas=[0,0];for(const f of faces)if(Math.abs(dot(f.normal,axis))>1-1e-7){const d=dot(sub(f.points[0],origin),axis);areas[Math.abs(d-low)<.001?0:1]+=f.area;}
    if(Math.min(...areas)<=0||Math.max(...areas)/Math.min(...areas)>1.05||depth*depth>Math.min(...areas)*.04)return null;
    return Math.max(...areas)/1e6;
  }
  function price(row,material) {
    const currency=typeof material?.currency==='string'?material.currency.trim():'';
    if(!currency||!finite(material?.cost)||row.quantity===null)return null;
    const from=unit(material.uom),to=row.unit;
    let factor=from===to?1:null;
    if(from==='ft'&&to==='lm')factor=1/.3048;
    if(from==='ft2'&&to==='m2')factor=1/.09290304;
    if(from==='thousand'&&to==='ea')factor=.001;
    if(factor===null)return null;
    return {rate:material.cost*factor,currency,total:row.quantity*material.cost*factor};
  }
  function build(snapshot) {
    if(snapshot.schema_version!==1)throw Error('Unsupported Material Summary snapshot.');
    const library=new Map((snapshot.materials||[]).map(r=>[r.id,r])),groups=new Map(),hardware=new Set(),warnings=[...(snapshot.warnings||[])];
    const windowMaterials=new Map();
    for(const part of snapshot.parts||[])if(part.context?.opening_type==='window'){
      const owner=part.context.opening_source_path;if(!owner)continue;
      if(!windowMaterials.has(owner))windowMaterials.set(owner,new Set());
      for(const triangle of part.triangles||[])if(triangle.material_name)windowMaterials.get(owner).add(triangle.material_name);
    }
    for(const part of snapshot.parts||[]){const r=part.context?.component_record;if(r?.id)library.set(r.id,r);}
    const present=new Set();
    for(const part of snapshot.parts||[])for(const triangle of part.triangles||[]){
      const id=triangle.material_id||part.context?.material_id||part.context?.product_id;
      if(!id)continue;const path=(part.context?.source_path||'').split('/');
      for(let i=1;i<=path.length;i++)present.add(path.slice(0,i).join('/')+':'+id);
    }
    function add(c,materialId,name,category,key,uom,quantity,basis,extra={}){
      if(quantity!==null&&!finite(quantity))throw Error('Invalid model quantity.');
      const material=library.get(materialId),product=extra.display_name||material?.name||name||c.product_name||c.name||'Unspecified model material';
      const familyAliases={'Masonry':'Brickwork','Brickwork / Block Walls':'Brickwork','Metal Sheeting':'Roofing','Framing':'Framing / Structural Timbers','Engineering Timber':'Posts and Timbers','Internal Finishes':'Sheet linings','Insulation':'Insulation / Sarking','Slabs & Footings':'Slabs and Footings','Solid Wall':'Solid Walls','Skirting profiles':'Architraves / Skirtings Profiles'};
      const fallback={masonry:'Brickwork',cladding:'Cladding',lining:'Sheet linings',framing:'Framing / Structural Timbers',skirting:'Architraves / Skirtings Profiles',architrave:'Architraves / Skirtings Profiles',cornice:'Ceiling Moldings',sarking:'Insulation / Sarking',insulation:'Insulation / Sarking',concrete:'Slabs and Footings',pods:'Slabs and Footings',roof_edge:'Roofing'};
      category=['lintel','fence','door_part','hardware','roof_covering','roof_edge','brick_sill','library.component','component.run_length'].includes(key)?category:familyAliases[material?.category]||material?.category||fallback[key]||category;
      const section=key==='hardware_product'||key==='hardware'?'Hardware':key==='door_part'?'Jambs and leaves':key==='door'?'Door assemblies':key==='window'?'':key==='window_glazing'?'Glazing':key==='window_frame'?'Frames':'';
      if(['door','door_part','hardware_product','hardware'].includes(key))category='Doors';
      if(['window','window_frame','window_glazing'].includes(key))category='Windows';
      for(const k of ['length_mm','width_mm','height_mm','thickness_mm','depth_mm','stud_depth_mm','stud_width_mm'])if(finite(c[k]))c[k]=Math.round(c[k]*1000)/1000;
      const specification=JSON.stringify(Object.fromEntries(['thickness_mm','width_mm','height_mm','depth_mm','coverage_area_m2','leaf_width_mm','component_width_mm','wall_height_mm','stud_depth_mm','stud_width_mm','lining','type','door_type','window_type','frame_type','glazing','glass_type','hardware_function','profile_name','roof_colour_id','fascia_colour_id','gutter_colour_id','frame_finish','colour','finish','top_profile','top_profile_pitch_degrees','top_profile_points_mm'].filter(k=>c[k]!==undefined).map(k=>[k,c[k]])));
      const id=JSON.stringify([category,key,materialId||product,uom,c.unit_id||'',c.level_id||'',specification,basis,extra.terrain_sources||null]);
      let row=groups.get(id);
      if(!row){row={category,quantity_code:key,material_id:materialId||'',material:product,specification,
        dwelling:c.unit_id||'',level:c.level_id||'',unit:uom,quantity:quantity===null?null:0,basis,section,
        source_paths:[],quantity_status:quantity===null?'review_required':'modelled',...extra};groups.set(id,row);}
      if(extra.item_count){row.item_count=(row.items?row.item_count:0)+extra.item_count;}
      row.source_paths.push(c.source_path);
      row.items=row.items||[];
      row.items.push({source_path:c.source_path,item_name:c.name||product,host_reference:c.opening_mark||c.label||c.assembly_name||'',quantity,...(extra.item_count?{item_count:extra.item_count}:{}),room:c.room_name||c.zone_name||'',level:c.level_id||'',dwelling:c.unit_id||'',dimensions:Object.fromEntries(['length_mm','width_mm','height_mm','thickness_mm','depth_mm','coverage_area_m2','leaf_width_mm','component_width_mm','wall_height_mm','stud_depth_mm','stud_width_mm'].filter(k=>finite(c[k])).map(k=>[k,c[k]]))});
      if(extra.component_definition_guid){row.component_definition_guids=row.component_definition_guids||[];if(!row.component_definition_guids.includes(extra.component_definition_guid))row.component_definition_guids.push(extra.component_definition_guid);}
      row.quantity=row.quantity===null||quantity===null?null:row.quantity+quantity;
      if(row.quantity===null)row.quantity_status='review_required';
    }
    for(const part of snapshot.parts||[]){
      const c={...part.context},kind=c.entity_kind,role=c.entity_role;
      if(kind==='opening_reveal'){add(c,'','Square-set opening reveal','Sheet linings','opening.reveal','lm',part.run_length_mm/1000,'Recorded opening reveal run: two jambs and head; separate from ceiling junctions',{quantity_status:'recorded_dimensions_unverified'});continue;}
      if(kind==='ceiling_junction'){if(part.run_length_mm>0)add(c,'','Square-set ceiling junction','Ceiling Moldings','ceiling.square_set','lm',part.run_length_mm/1000,'Ceiling edges coincident with wall-side runs at ceiling height; open edges excluded');continue;}
      if(kind==='stair_assembly'){add(c,'','Timber staircase','Stairs','stair.assembly','ea',1,'One modelled staircase; treads and risers retained as component details',{section:'Stair assemblies'});continue;}
      if(kind==='balustrade_run'&&finite(part.run_length_mm)){add(c,'',c.name,'Balustrades','balustrade.run','lm',part.run_length_mm/1000,'Saved balustrade path measured in model coordinates');continue;}
      if(kind==='driveway_area'){add(c,'',c.name+' — '+(c.finish||'Concrete'),'Slabs and Footings','driveway.area','m2',part.surface_area_m2,'Measured graded concrete top surface; plan coverage retained separately');continue;}
      if(part.rim_dimensions){add({...c,...part.rim_dimensions},c.material_id,part.triangles?.[0]?.material_name||c.name,'Framing / Structural Timbers','framing','lm',part.rim_dimensions.length_mm/1000,'Measured long-point cut length of a closed mitred LVL rim; section measured from parallel side faces');continue;}
      if(kind==='floor_area'){add(c,'','Floor area','Floors','floor.area','m2',finite(part.floor_area_m2)?part.floor_area_m2:null,'Saved floor footprint area with recorded stair openings deducted',{section:'Floor areas',quantity_issue:'Floor outline needs checking'});continue;}
      if(part.garden_bed){const bed=part.garden_bed;
        add({...c,coverage_area_m2:bed.area_m2,depth_mm:bed.fill_depth_mm},'',bed.fill||'Garden fill','Landscaping','landscape.fill','m3',finite(bed.fill_depth_mm)&&finite(bed.area_m2)?bed.area_m2*bed.fill_depth_mm/1000:null,
          'Recorded bed footprint times recorded fill depth; edging height is not a fill-depth measurement', {section:'Garden beds',quantity_issue:'Fill depth not recorded'});
        add({...c,length_mm:bed.perimeter_mm,height_mm:bed.height_mm,thickness_mm:bed.thickness_mm},'',bed.edging||'Garden edging','Landscaping','landscape.edging','lm',finite(bed.perimeter_mm)?bed.perimeter_mm/1000:null,'Modelled garden-bed perimeter',{section:'Garden beds',quantity_issue:'Garden outline needs checking'});continue;
      }
      if(kind==='landscape_item'){add(c,c.product_id,c.name,'Landscaping','landscape.plant','ea',1,'One placed landscape plant',{section:'Plants'});continue;}
      if(finite(part.gutter_length_mm)){
        add({...c,length_mm:part.gutter_length_mm},'',part.gutter_profile||'Gutter','Roofing','roof.gutter','lm',part.gutter_length_mm/1000,'Saved gutter run path; shell and slots not counted separately');
        if(finite(part.stop_end_count)&&part.stop_end_count>0)add(c,'','Gutter stop ends','Roofing','roof.gutter_stop','ea',part.stop_end_count,'Recorded stop ends belonging to measured gutter run');continue;
      }
      const measured=memberDimensions(part.triangles,part.closed);
      if(measured){Object.assign(c,measured);if(/FRAMING|HEADERS|JOIST|RAFTER|BATTEN|TIMBER|PLATE|TRUSS/i.test(c.tag||'')){delete c.height_mm;delete c.wall_height_mm;delete c.stud_depth_mm;delete c.stud_width_mm;}}
      if(/^SB_STAIR_(TREADS|RISERS|STRINGERS)$/.test(c.tag||'')&&part.triangles?.length){
        const label={SB_STAIR_TREADS:'Timber tread',SB_STAIR_RISERS:'Timber riser',SB_STAIR_STRINGERS:'Timber stringer'}[c.tag];
        add(c,'',label,'Stairs','stair.component','ea',1,'One modelled stair component',{section:'Stair components',product_key:c.tag});continue;
      }
      if(role==='masonry_lintel'){
        c.product_id='';c.material_id='';delete c.frame_finish;delete c.door_type;
        // A lintel spans the opening plus its two recorded end bearings.
        if(!finite(c.length_mm)&&finite(part.context.width_mm)&&finite(part.context.bearing_mm))c.length_mm=part.context.width_mm+2*part.context.bearing_mm;
      }
      for(const record of part.recorded_layers||[]){
        if(present.has(c.source_path+':'+record.material_id))continue;
        const rc={...c,...record},[category,key,uom]=classification(rc,library.get(record.material_id));
        add(rc,record.material_id,record.material_name||record.name,category,key,uom||'review',null,
          'Recorded assembly material; not drawn or separately quantified');
      }
      if(part.trim_members?.length){
        for(const member of part.trim_members){
          if(!finite(member.length_mm))throw Error('Invalid recorded trim member length.');
          add({...c,...member,name:(c.name||'Architrave')+' · '+member.name},c.product_id,c.product_name,'Architraves / Skirtings Profiles','architrave','lm',member.length_mm/1000,
            'Recorded trim cut list from saved opening/trim dimensions; drawn member completeness not yet reconciled', {quantity_status:'recorded_dimensions_unverified'});
        }
        continue;
      }
      if(['door','window'].includes(kind)){
        const names={cavity:'Cavity sliding door',stacker_sliding:'Stacker sliding door',sliding:'Sliding door',panel_lift:'Panel-lift garage door',square_set:'Square-set opening',swing:'Swing door'};
        const type=kind==='door'?c.door_type:c.window_type;
        const description=names[type]||type?.replaceAll('_',' ')||c.product_name||(kind==='door'?'Door':'Window');
        add(c,c[kind+'_product_id'],description,'Doors & windows',kind,'ea',1,'One modelled opening assembly',kind==='window'?{assembly_materials:[...(windowMaterials.get(c.source_path)||[])]}:{});
      }
      if(role==='fence_run'){
        add(c,c.component_record?.id,c.component_definition||c.name,'Fencing','fence','lm',finite(c.length_mm)?c.length_mm/1000:null,'Modelled fence path length in plan; panel height and width are recorded settings');continue;
      }
      if(kind==='library_component'){
        const record=c.component_record,name=c.component_definition||c.name,category=record?.category||'Fixtures & library components';
        const joinery=['Robes','Linen','Pantries','Joinery','Cabinets'].includes(category)||['Kitchen','Laundries','Laundry'].includes(category)&&/bench|cabinet|island/i.test(name||'');
        const pc=['Bathtubs','Baths','Basins','Vanities','Showers','Toilets','Sinks','Taps','Appliances','Ovens','Cooktops','Fridges','Dishwashers','Washing Machines'].includes(category)||/\b(fridge|oven|cooktop|dishwasher|washing machine|laundry tub|sink|tap|basin)\b/i.test(name||'');
        const landscape=/landscap|plants|trees/i.test(category);
        const family=pc&&!joinery?'PC Items':landscape?'Landscaping':category;
        add(c,record?.id||c.product_id||c.material_id,name,family,joinery?'component.run_length':'library.component',joinery?'lm':'ea',joinery?(finite(c.component_width_mm)?c.component_width_mm/1000:null):1,
          joinery?c.component_width_basis||'Placed joinery; run width needs measurement':'One placed library component; no unmodelled accessories inferred',
          {component_definition_guid:c.component_definition_guid,...(joinery?{item_count:1}:{}),...(pc&&!joinery||landscape?{section:category}:{})});
        continue;
      }
      if(role==='door_hardware'||role==='hardware_component'){
        const id=c.hardware_product_id||c.product_name||c.name,owner=c.opening_source_path||c.source_path;
        if(!id){warnings.push('A hardware product has no usable identity.');continue;}
        const identity=owner+':'+id;
        if(!hardware.has(identity)){add(c,c.hardware_product_id,library.get(id)?.name||c.product_name||c.name,'Door hardware','hardware_product','ea',1,'One recorded hardware product/set per opening, paired display parts counted once');hardware.add(identity);}
        continue;
      }
      if(role==='hardware_component'||/hardware_component/.test(c.role||''))continue;
      if(kind==='cut_fill_plan')continue;
      if(c.opening_type==='window'&&/SB_WINDOW_(FRAMES|GLASS|SASHES|HARDWARE)/i.test(c.tag||''))continue;
      if(!part.triangles?.length)continue;
      const byMaterial=new Map();
      for(const tri of part.triangles){const id=tri.material_id||c.material_id||'';const name=tri.material_name||c.product_name||c.name;
        const k=JSON.stringify([id,name]);if(!byMaterial.has(k))byMaterial.set(k,{id,name,triangles:[]});byMaterial.get(k).triangles.push(tri);}
      const closed=part.closed===true;
      // A solid split among materials cannot allocate its enclosed volume safely.
      for(const value of byMaterial.values()){
        const [category,key,uom]=classification(c,library.get(value.id));
        const full=byMaterial.size===1,measure=metrics(value.triangles,closed&&full);
        let quantity=null,basis='Material present; quantity basis needs review';
        if(uom==='ea'){quantity=full?1:null;basis='Modelled component count, not purchase packs';}
        if(uom==='m3'){quantity=closed&&full?measure.volume:null;basis='Closed modelled solid volume; no waste';}
        if(uom==='m2'){quantity=full&&finite(part.surface_area_m2)?part.surface_area_m2:closed&&!full?null:measure.area;basis=quantity===null?'Face area needs review for this geometry':finite(part.surface_area_m2)?'Modelled wall face area, openings deducted':closed?'Planar model face area, openings deducted':'Modelled single-skin face area';}
        if(uom==='m2'&&quantity===null&&full&&['cladding','lining'].includes(key)){quantity=thinPanelArea(value.triangles,closed);if(quantity!==null)basis='Larger face of a closed convex thin modelled panel; mitred edges retained';}
        if(uom==='lm'){quantity=full&&measured?measured.length_mm/1000:full&&part.unit_scale===true&&['masonry_lintel','brick_window_sill'].includes(role)&&finite(c.length_mm)?c.length_mm/1000:full&&part.unit_scale===true&&finite(part.recorded?.length_mm)?part.recorded.length_mm/1000:null;basis=measured?'Measured modelled member length':role==='masonry_lintel'?'Opening width plus two recorded bearings':role==='brick_window_sill'?'Recorded sill span matching opening width':'Recorded member length';}
        if(uom==='lm'&&quantity===null&&full&&key==='roof_edge'){const length=extrusionLength(value.triangles,closed);if(length!==null){quantity=length/1000;basis='Measured straight profile extrusion between matching end caps';c.length_mm=length;}}
        if(uom==='lm'&&(!full||!measured)&&role!=='masonry_lintel'&&key!=='roof_edge'){
          const members=separateMembers(value.triangles);
          if(members.length&&members.every(Boolean)){
            for(const dimensions of members)add({...c,...dimensions},value.id,value.name,category,key,uom,dimensions.length_mm/1000,'Measured individual modelled member length');
            continue;
          }
        }
        const components=c.costing_components||c.internal_masonry_costing_components;
        const edgeKind=/GUTTER/.test(c.tag||'')?'Gutter':/FASCIA/.test(c.tag||'')?'Fascia':/VALLEY/.test(c.tag||'')?'Valley flashing':/RIDGE/.test(c.tag||'')?'Ridge capping':'Barge capping';
        const edgeName=c.profile||(/fascia|gutter|flashing|capping/i.test(value.name||'')?value.name:edgeKind);
        const edge=key==='roof_edge'?{display_name:edgeName,product_key:edgeKind+'|'+edgeName.toLowerCase()}:{};
        const renderedBoard=key==='cladding'&&/\bBoxed patio Rendered cladding\b/i.test(value.name||'');
        add(c,value.id,renderedBoard?'Blueboard — boxed patio':value.name,category,key,uom||'review',quantity,basis,
          {...edge,...(Array.isArray(components)&&key==='masonry'?{recorded_costing_components:components.map(r=>({material_id:r.material_id,role:r.role,unit:r.unit,quantity_basis:r.quantity_basis}))}:{})});
        if(renderedBoard)add(c,'','Render finish — boxed patio','Cladding','cladding.render','m2',quantity,'Render coverage follows the same modelled boxed-patio board faces; finish confirmed by project owner');
        if(key==='masonry'&&uom==='m2'){
          const record=library.get(value.id),length=record?.unit_length_mm,height=record?.unit_height_mm,joint=record?.mortar_joint_mm;
          if([length,height,joint].every(finite)&&length>0&&height>0&&quantity!==null)
            add(c,value.id,value.name,category,'masonry_equivalent_count','ea',quantity*1e6/((length+joint)*(height+joint)),
              'Equivalent units from modelled face area and recorded unit/module dimensions; not individual brick geometry');
        }
      }
    }
    for(const run of snapshot.wall_runs||[]){
      const points=run.endpoints_mm,valid=Array.isArray(points)&&points.length===2&&points.every(p=>Array.isArray(p)&&p.length===3&&p.every(Number.isFinite));
      const length=valid?Math.hypot(...sub(points[1],points[0]))/1000:null;
      const dimensionsReady=run.dimension_status!=='transformed_review_required'&&finite(run.height_mm)&&run.height_mm>0&&finite(run.frame_depth_mm)&&run.frame_depth_mm>0;
      add({...run.context,wall_height_mm:run.height_mm,stud_depth_mm:run.frame_depth_mm},'',`${run.frame_type||'Unknown'} wall frame run`,'Framing / Structural Timbers','framing.wall_run','lm',length,
        dimensionsReady?'Modelled wall centreline run, not individual timber lengths; retain recorded height/profile for Estimator':'Wall run length only; transformed or missing height/section needs review',
        {wall_height_mm:finite(run.height_mm)?run.height_mm:null,frame_depth_mm:run.frame_depth_mm,frame_type:run.frame_type,top_profile:run.top_profile,
          top_profile_points_mm:run.top_profile_points_mm,top_profile_pitch_degrees:run.top_profile_pitch_degrees,
          recorded_wall_height_mm:run.recorded_wall_height_mm,recorded_frame_depth_mm:run.recorded_frame_depth_mm,
          dimension_status:dimensionsReady?'model_record':'review_required'});
    }
    const earthSources=new Set();
    for(const earth of snapshot.earthworks||[]){
      const source=earth.existing_pid&&earth.proposed_pid?JSON.stringify([earth.existing_pid,earth.proposed_pid]):earth.context?.source_path;
      if(earthSources.has(source)){warnings.push('Duplicate saved terrain comparison omitted; refresh cut/fill before using excavation quantities.');continue;}
      earthSources.add(source);
      for(const key of ['cut','fill']){
      const q=earth.totals_m3?.[key];if(finite(q))add(earth.context,'',key==='cut'?'Terrain cut':'Terrain fill','Earthworks','earthworks.'+key,'m3',q,
        'Saved terrain comparison; refresh cut/fill after terrain changes; excludes bulking and compaction', {quantity_status:'saved_unverified_current',terrain_sources:{existing_pid:earth.existing_pid,proposed_pid:earth.proposed_pid}});
    }}
    const rows=[...groups.values()].sort((a,b)=>a.category.localeCompare(b.category)||a.material.localeCompare(b.material));
    for(const row of rows){row.price=price(row,library.get(row.material_id));row.source_paths=[...new Set(row.source_paths)];}
    return {schema_version:1,model_name:snapshot.model_name,generated_at:snapshot.generated_at,rows,warnings,
      note:'Modelled materials only. Unknown quantities are not zero. Component and assembly rows are not additive purchase quantities.'};
  }
  function filter(rows,category='',search=''){
    const text=search.trim().toLowerCase();return rows.filter(r=>(!category||r.category===category)&&(!text||[r.material,r.material_id,r.specification,r.level,...(r.items||[]).flatMap(i=>[i.room,i.host_reference,i.item_name])].join(' ').toLowerCase().includes(text)));
  }
  function totals(rows){const result=new Map();for(const r of rows)if(r.price)result.set(r.price.currency,(result.get(r.price.currency)||0)+r.price.total);return Object.fromEntries(result);}
  function subtotals(rows){const groups=new Map();for(const r of rows){const basis=r.section|| (r.quantity_status==='recorded_dimensions_unverified'?'Recorded trim cut list':r.quantity_code.startsWith('earthworks.')?r.material:r.quantity_code==='framing.wall_run'?'Wall runs':r.quantity_code==='framing'?'Individual timber members':r.quantity_code==='component.overall_width'?'Stored component widths':r.quantity_code==='masonry_equivalent_count'?'Equivalent masonry units':'Model quantities');const id=JSON.stringify([r.category,r.unit,basis,r.quantity_status==='saved_unverified_current'?'saved':'modelled']);
    const g=groups.get(id)||{category:r.category,unit:r.unit,basis,quantity:0,reviewRows:0};if(r.quantity===null)g.reviewRows++;else g.quantity+=r.quantity;groups.set(id,g);}return [...groups.values()];}
  function csv(rows){const fields=['category','material','material_id','item_name','host_reference','room','dwelling','level','length_mm','height_mm','width_mm','leaf_width_mm','thickness_mm','quantity','unit','unit_rate','currency','quantity_status','basis','source_path','item_count','coverage_area_m2'];
    const cell=v=>{let s=Array.isArray(v)?v.join(' | '):v&&typeof v==='object'?JSON.stringify(v):String(v??'');if(/^[\t\r\n]/.test(s)||/^[=+\-@]/.test(s.trimStart()))s="'"+s;return '"'+s.replaceAll('"','""')+'"';};
    return [fields,...rows.flatMap(r=>(r.items?.length?r.items:[{quantity:r.quantity,source_path:r.source_paths?.join(' | ')}]).map(item=>{const value={...r,...item,...item.dimensions,unit_rate:r.price?.rate,currency:r.price?.currency};return fields.map(f=>value[f]);}))].map(r=>r.map(cell).join(',')).join('\r\n');}
  const api={build,filter,totals,subtotals,csv,metrics,price,productGroupKey};
  if(typeof module!=='undefined'&&module.exports)module.exports=api;
  root.MaterialSummary=api;
})(typeof window==='undefined'?globalThis:window);
