// User-facing conversions only; hidden source controls retain canonical mm.
(function(global){
  const units={
    scalar(text){const value=String(text).trim();let m=value.match(/^(\d+)\s+(\d+)\/(\d+)$/);if(m){if(!Number(m[3]))throw Error('A fraction needs a non-zero denominator.');return Number(m[1])+Number(m[2])/Number(m[3])}m=value.match(/^(\d+)\/(\d+)$/);if(m){if(!Number(m[2]))throw Error('A fraction needs a non-zero denominator.');return Number(m[1])/Number(m[2])}if(!/^(?:\d+(?:\.\d*)?|\.\d+)$/.test(value))throw Error('Enter a valid measurement.');const result=Number(value);if(!Number.isFinite(result))throw Error('Measurement must be finite.');return result},
    parseLength(text,system='metric'){
      let value=String(text).trim().replace(/[′’]/g,"'").replace(/[″“”]/g,'"').replace(/(?:feet|foot|ft)\b/gi,"'").replace(/(?:inches|inch|in)\b/gi,'"'),sign=1;
      if(value.includes('+')){const total=value.split('+').reduce((sum,term)=>sum+this.parseLength(term,system),0);if(!Number.isFinite(total))throw Error('Measurement must be finite.');return total;}
      if(/^[+-]/.test(value)){if(value[0]==='-')sign=-1;value=value.slice(1).trim()}
      const m=value.match(/^(.*?)\s*(mm|cm|m|"|')$/i);
      if(!m){const total=sign*this.scalar(value)*(system==='imperial'?25.4:1);if(!Number.isFinite(total))throw Error('Measurement must be finite.');return total;}
      const unit=m[2].toLowerCase(),body=m[1].trim();let total;
      if(unit==='"'&&body.includes("'")){const parts=body.split("'");if(parts.length!==2)throw Error('Enter feet followed by inches.');total=this.scalar(parts[0])*304.8+(parts[1].replace(/^\s*-\s*/,'').trim()?this.scalar(parts[1].replace(/^\s*-\s*/,'')):0)*25.4}
      else total=this.scalar(body)*({mm:1,cm:10,m:1000,'"':25.4,"'":304.8}[unit]);
      if(!Number.isFinite(total))throw Error('Measurement must be finite.');return sign*total;
    },
    parseArea(text,system='metric'){const m=String(text).trim().match(/^([+-]?(?:\d+(?:\.\d*)?|\.\d+))\s*(m2|m²|sq\s*m|ft2|ft²|sq\s*ft)?$/i);if(!m)throw Error('Enter a valid area.');const unit=(m[2]||'').toLowerCase().replace(/\s/g,'');const area=Number(m[1])*(unit.startsWith('ft')||unit==='sqft'||(!unit&&system==='imperial') ? .09290304 : 1);if(!Number.isFinite(area))throw Error('Area must be finite.');return area},
    compactNumber(value,precision=2){return String(Number(Number(value).toFixed(precision)))},
    formatInches(value){if(value===null||value===undefined||value==='')return '';const n=Number(value)/25.4;if(!Number.isFinite(n))throw Error('Measurement must be finite.');let ticks=Math.round(Math.abs(n)*64),whole=Math.floor(ticks/64),fraction=ticks%64,denominator=64;while(fraction&&fraction%2===0){fraction/=2;denominator/=2}return (n<0?'-':'')+(whole?String(whole):fraction?'':'0')+(fraction?(whole?' ':'')+fraction+'/'+denominator:'')},
    inputLength(value,system='metric'){return value===null||value===undefined||value===''?'':system==='imperial'?this.formatLength(value,system):this.compactNumber(value)},
    formatLength(value,system='metric'){if(value===null||value===undefined||value==='')return '';if(system!=='imperial')return this.compactNumber(value)+' mm';let n=Number(value),sign=n<0?'-':'',ticks=Math.round(Math.abs(n)/25.4*16),feet=Math.floor(ticks/192),rest=ticks%192,inches=Math.floor(rest/16),fraction=rest%16,denominator=16;while(fraction&&fraction%2===0){fraction/=2;denominator/=2}return sign+feet+"' "+inches+(fraction?' '+fraction+'/'+denominator:'')+'"'},
    inputArea(value,system='metric'){return value===null||value===undefined||value===''?'':this.compactNumber(Number(value)/(system==='imperial'?.09290304:1))},
    enhanceForm(root,system,selectors){
      const controls=[];
      for(const selector of selectors){const original=root.querySelector(selector);if(!original||original.dataset.measurementEnhanced)continue;original.dataset.measurementEnhanced='true';const labelBefore=original.closest('label')||(original.previousElementSibling?.tagName==='LABEL'?original.previousElementSibling:null);const shown=original.cloneNode(false);shown.type='text';shown.id=original.id?original.id+'__units':'';shown.removeAttribute('name');shown.removeAttribute('min');shown.removeAttribute('max');shown.removeAttribute('step');shown.removeAttribute('oninput');shown.removeAttribute('onchange');original.type='hidden';original.insertAdjacentElement('afterend',shown);let baseline,canonicalBaseline;
        const refresh=()=>{shown.disabled=original.disabled;shown.readOnly=original.readOnly;const label=labelBefore;if(label){for(const node of label.childNodes){if(node.nodeType===3)node.textContent=node.textContent.replace(/\(([^)]*?)\bmm\b([^)]*)\)/g,system==='imperial'?'($1feet / inches$2)':'($1mm$2)')}}if(canonicalBaseline===original.value)return;shown.value=units.inputLength(original.value,system);baseline=shown.value;canonicalBaseline=original.value;shown.setCustomValidity('')};
        const sync=(notify=false)=>{if(original.disabled)return true;if(shown.value===baseline){shown.setCustomValidity('');return true}try{original.value=shown.value.trim()===''?'':String(units.parseLength(shown.value,system));baseline=shown.value;canonicalBaseline=original.value;shown.setCustomValidity('');if(notify){original.dispatchEvent(new Event('input',{bubbles:true}));original.dispatchEvent(new Event('change',{bubbles:true}))}return true}catch(error){shown.setCustomValidity(error.message);return false}};
        shown.addEventListener('input',()=>sync(true));shown.addEventListener('change',()=>{if(!sync(true))shown.reportValidity()});
        const label=labelBefore;if(label){for(const node of label.childNodes){if(node.nodeType===3)node.textContent=node.textContent.replace(/\(([^)]*?)\bmm\b([^)]*)\)/g,system==='imperial'?'($1feet / inches$2)':'($1mm$2)')}}refresh();controls.push({shown,refresh,sync});
      }
      return {refresh:()=>controls.forEach(control=>control.refresh()),sync:()=>{for(const control of controls){if(!control.sync()){control.shown.reportValidity();return false}}return true}};
    }
  };
  global.SBGMeasurementUnits=units;
})(window);
