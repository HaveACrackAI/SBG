"""Document-driven native text and targeted OCR for the SBG Metric Reader."""
import json,re,subprocess,time
from pathlib import Path
import pypdfium2 as pdfium
from ocr_targets import sideways_title_jobs,document_fingerprint
from gap_regions import native_evidence,gap_regions,merge_items,BAD


def native_font_fallback(text, page):
    """Keep a second valid native font mapping before asking OCR to replace it."""
    if text_quality(text)['usable']:return None
    alternative=page.extract_text() or ''
    if not text_quality(alternative)['usable']:return None
    items=[]
    for word in page.extract_words():
        if not word['text'].strip() or BAD.search(word['text']):continue
        l,t,r,b=(float(word[key]) for key in ('x0','top','x1','bottom'))
        if r<=l or b<=t:continue
        points=[[l,t],[r,t],[r,b],[l,b]]
        items.append({'text':word['text'],'confidence':1.0,'box_points':points,'box':points,
                      'x':(l+r)/2/page.width,'y':(t+b)/2/page.height,'source':'native'})
    return {'text':alternative,'items':items} if items else None

# Preserve the printed supplemental identifier; never collapse a revised/phase
# sheet onto its base sheet (NCS UDS1 examples A-102-R1 / -X1 / -A1).
SHEET_ID = r"(?<![A-Z0-9])[A-Z]{1,3}-?\d{1,3}(?:[.\-]\d{1,3})?[A-Z]?(?:-[A-Z0-9]{1,3})?(?![A-Z0-9]|-[A-Z0-9])"
ROLE_PATTERNS = [('window_schedule',r'WINDOW.*SCHEDULE'),('door_schedule',r'DOOR.*SCHEDULE'),('survey',r'TOPOGRAPHIC|BOUNDARY.*SURVEY|DETAIL.*SURVEY|CONTOUR.*PLAN'),('site_plan',r'SITE.*PLAN'),('roof_plan',r'ROOF.*PLAN'),('floor_plan',r'(?:FLOOR|LEVEL \d+|LOWER|UPPER|GROUND).*PLAN|PLAN.*LEVEL \d+'),('elevations',r'ELEVATIONS?'),('sections',r'SECTIONS?')]

def text_quality(text):
    bad=len(re.findall(r'\(cid:\d+\)|[\x00-\x08\x0b\x0c\x0e-\x1f\ufffd]',text))
    return {'characters':len(text),'bad_glyphs':bad,'usable':len(re.sub(r'\s','',text))>=60 and bad/max(1,len(text))<0.005}

def index_entries(text):
    entries={}
    for line in text.splitlines():
        match=re.match(r'^\s*('+SHEET_ID+r')\s+(.{4,150})$',line,re.I)
        if match:
            title=match[2].strip()
            role=next((r for r,p in ROLE_PATTERNS if re.search(p,title,re.I)),None)
            entries[match[1].upper()]={'title':title,'role':role}
    return entries

def role_from_title(text):
    text=text.replace('\r\n','\n').replace('\r','\n')
    # Prefer actual short title lines rather than incidental mentions in notes.
    text=re.sub(r'(WINDOW[^\n]{0,35}DOOR|DOOR[^\n]{0,35}WINDOW)[ \t]*\n[ \t]*SCHEDULE',r'\1 SCHEDULE',text,flags=re.I)
    for line in sorted(reversed(text.splitlines()),key=lambda value:len(value.split())>6):
        if re.match(r'^\s*(?:SEE|NOTE|ALL|REFER TO)\b',line,re.I):continue
        if len(line)>110 or re.match(r'^\s*[A-Z0-9][.)]\s',line) or line.rstrip().endswith(';'): continue
        # A prose reference is not a view title. Keep long uppercase title-block
        # lines, but reject sentence fragments listing examples of drawings.
        letters=[c for c in line if c.isalpha()]
        if len(line.split())>10 and letters and sum(c.isupper() for c in letters)/len(letters)<.8: continue
        if re.search(r'\be\.g\.|\b(?:such as|shall|must|please|refer to)\b',line,re.I): continue
        for role,pattern in ROLE_PATTERNS:
            if re.search(pattern,line,re.I):
                if role in {'window_schedule','door_schedule'} and (len(line.split())>8 or re.search(r'\b(?:ALL|ALIGNED|SHALL|GENERAL|SEE|PER)\b',line,re.I)):continue
                return role,line.strip()
    return 'supporting',''

def read_document(pdf, output_dir, ocr_python):
    started=time.perf_counter(); document=pdfium.PdfDocument(str(pdf)); raw=[]; sizes=[]; native=[]; damaged=[]
    for page in document:
        textpage=page.get_textpage(); raw.append(textpage.get_text_range()); sizes.append(page.get_size()); good,bad=native_evidence(textpage,*sizes[-1],rotation=page.get_rotation(),origin=page.get_bbox()[:2]);native.append(good);damaged.append(bad); textpage.close(); page.close()
    import pdfplumber
    with pdfplumber.open(str(pdf)) as positioned_document:
        for index,text in enumerate(raw):
            page=positioned_document.pages[index]
            if abs(page.width-sizes[index][0])>1 or abs(page.height-sizes[index][1])>1:continue
            alternative=native_font_fallback(text,page)
            if alternative:
                raw[index]=alternative['text'];native[index]=alternative['items'];damaged[index]=[]
    timings={'embedded_seconds':round(time.perf_counter()-started,3)}
    qualities=[text_quality(t) for t in raw]; entries=index_entries('\n'.join(t for t,q in zip(raw[:2],qualities[:2]) if q['usable']))
    fingerprint=document_fingerprint(pdf)
    cache=output_dir/'document-text-cache.json'
    if cache.is_file():
        value=json.loads(cache.read_text(encoding='utf-8'))
        # Title evidence belongs to this fingerprint, not leftover OCR files.
        title_rows=value.get('title_rows')
        if (value.get('fingerprint')==fingerprint and value.get('region_schema')=='metric-native-font-v1'
                and isinstance(title_rows,list) and all(isinstance(row,dict)
                and type(row.get('page')) is int and 1<=row['page']<=len(raw)
                and isinstance(row.get('text'),str) for row in title_rows)):
            roles,selected=resolve_roles(raw,qualities,title_rows,entries)
            if set(selected).issubset(set(value.get('detection_pages',[]))):
                value['roles']=roles;value['cache_reused']=True;document.close();return value
    jobs=[]; image_dir=output_dir/'ocr-inputs'; image_dir.mkdir(exist_ok=True)
    # Only damaged pages need title-strip recovery. Never OCR an entire readable set.
    for i,q in enumerate(qualities):
        if q['usable']: continue
        page=document[i]; w,h=sizes[i]; bitmap=page.render(scale=120/72); image=bitmap.to_pil()
        for name,bounds in [('corner',(.78,.72,1,1))]:
            x0,y0,x1,y1=bounds; path=image_dir/f'title-{i+1}-{name}.png'
            image.crop((int(x0*image.width),int(y0*image.height),int(x1*image.width),int(y1*image.height))).save(path)
            jobs.append({'page':i+1,'path':str(path),'bounds':[x0*w,y0*h,x1*w,y1*h],'sheet_size':[w,h],'stage':'title'})
        page.close()
    title_start=time.perf_counter(); recovered=_run_ocr(jobs,output_dir,ocr_python,'titles') if jobs else []
    # A corner is only a cheap first pass, never a universal layout assumption.
    # Retry the remaining bottom strip for sheets without an observed indexed ID/title.
    fallback=[]
    for i,q in enumerate(qualities):
        if q['usable']:continue
        first=' '.join(r['text'] for r in recovered if r['page']==i+1)
        ids=re.findall(SHEET_ID,first,re.I)
        if any(s.upper() in entries for s in ids) or role_from_title(first)[0]!='supporting':continue
        page=document[i];w,h=sizes[i];image=page.render(scale=120/72).to_pil();path=image_dir/f'title-{i+1}-fallback.png'
        image.crop((0,int(.72*image.height),int(.78*image.width),image.height)).save(path)
        fallback.append({'page':i+1,'path':str(path),'bounds':[0,.72*h,.78*w,h],'sheet_size':[w,h],'stage':'title-fallback'});page.close()
    if fallback:recovered+=_run_ocr(fallback,output_dir,ocr_python,'title-fallback')
    timings['title_ocr_seconds']=round(time.perf_counter()-title_start,3)
    title_texts=['' for t in raw]
    for row in recovered: title_texts[row['page']-1]+='\n'+row['text']
    roles,selected=resolve_roles(raw,qualities,recovered,entries)
    unresolved=[i+1 for i,q in enumerate(qualities) if not q['usable'] and roles[i+1]['role']=='supporting'
                and not any(s.upper() in entries for s in roles[i+1]['observed_sheet_ids'])]
    sideways=sideways_title_jobs(document,sizes,unresolved,image_dir)
    if sideways:
        recovered+=_run_ocr(sideways,output_dir,ocr_python,'title-sideways')
        roles,selected=resolve_roles(raw,qualities,recovered,entries)
    full_jobs=[]
    for i,q in enumerate(qualities):
        info=roles[i+1]
        if q['usable'] or info['role']!='supporting' or any(s.upper() in entries for s in info['observed_sheet_ids']):continue
        page=document[i];w,h=sizes[i];path=image_dir/f'title-{i+1}-full.png';page.render(scale=90/72).to_pil().save(path);page.close()
        full_jobs.append({'page':i+1,'path':str(path),'bounds':[0,0,w,h],'sheet_size':[w,h],'stage':'title-full-fallback','mode':'detect'})
    if full_jobs:
        detected=_run_ocr(full_jobs,output_dir,ocr_python,'title-full-detect')
        title_gaps=_region_jobs(document,sizes,detected,native,damaged,image_dir,'title-gap',150)
        recovered+=_run_ocr(title_gaps,output_dir,ocr_python,'title-full') if title_gaps else []
        roles,selected=resolve_roles(raw,qualities,recovered,entries)
    # Detect on eligible views first; recognize only text not covered by native evidence.
    detection_pages=[number for number,info in roles.items() if info['role'] in {'floor_plan','site_plan','survey','window_schedule','door_schedule','elevations','sections'}]
    detection_jobs=[]
    for number in detection_pages:
        page=document[number-1];w,h=sizes[number-1];path=image_dir/f'detect-{number}.png'
        page.render(scale=150/72).to_pil().save(path);page.close()
        detection_jobs.append({'page':number,'path':str(path),'bounds':[0,0,w,h],'sheet_size':[w,h],'stage':'detail-detection','mode':'detect'})
    detail_start=time.perf_counter()
    detected=_run_ocr(detection_jobs,output_dir,ocr_python,'detail-detection') if detection_jobs else []
    detail_jobs=_region_jobs(document,sizes,detected,native,damaged,image_dir,'gap',300)
    detailed=_run_ocr(detail_jobs,output_dir,ocr_python,'details') if detail_jobs else []
    timings['detail_ocr_seconds']=round(time.perf_counter()-detail_start,3)
    recovered_items=[[] for _ in raw]
    for row in recovered+detailed:
        index=row['page']-1
        recovered_items[index]=merge_items(recovered_items[index],row['items'])
    items=[merge_items(n,r) for n,r in zip(native,recovered_items)]
    texts=[(raw[i] if qualities[i]['usable'] else '\n'.join(item['text'] for item in native[i]))+'\n'+'\n'.join(item['text'] for item in recovered_items[i]) for i in range(len(raw))]
    value={'fingerprint':fingerprint,'region_schema':'metric-native-font-v1','texts':texts,'raw_texts':raw,'quality':qualities,
           'items':items,'native_items':native,'recovered_items':recovered_items,'title_rows':recovered,'roles':roles,'sizes':sizes,'timings':timings,
           'detection_pages':detection_pages,'ocr_regions':[{'page':job['page'],'bounds':job['bounds']} for job in detail_jobs],
           'detailed_ocr_pages':sorted({job['page'] for job in detail_jobs})}
    cache.write_text(json.dumps(value,ensure_ascii=True),encoding='utf-8'); document.close(); return value

def _region_jobs(document,sizes,detected,native,damaged,image_dir,prefix,dpi):
    jobs=[]
    for row in detected:
        number=row['page'];w,h=sizes[number-1]
        regions=gap_regions(row['items'],native[number-1],damaged[number-1],[0,0,w,h])
        if not regions:continue
        page=document[number-1];image=page.render(scale=dpi/72).to_pil();page.close()
        for index,box in enumerate(regions):
            path=image_dir/f'{prefix}-{number}-{index}.png';image.crop(tuple(round(v*dpi/72) for v in box)).save(path)
            angles=(90,270) if box[3]-box[1]>(box[2]-box[0])*1.5 else (0,)
            for angle in angles:
                jobs.append({'page':number,'path':str(path),'bounds':box,'sheet_size':[w,h],'stage':prefix,'mode':'recognize','rotation_degrees':angle})
    return jobs

def _run_ocr(jobs,root,python,name):
    if not python: raise RuntimeError('Damaged PDF text needs the existing local OCR runtime.')
    request=root/f'{name}-ocr-request.json'; result=root/f'{name}-ocr-result.json'; request.write_text(json.dumps(jobs),encoding='utf-8')
    subprocess.run([str(python),str(Path(__file__).with_name('document_ocr.py')),str(request),str(result)],check=True,capture_output=True,timeout=600,creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0))
    return json.loads(result.read_text(encoding='utf-8'))

class TextPage:
    """Keep original vector geometry while replacing only damaged extracted text."""
    def __init__(self,page,text,items,preserve_native=False): self.page,self.text,self.items,self.preserve_native=page,text,items,preserve_native
    def __getattr__(self,key): return getattr(self.page,key)
    def extract_text(self,*args,**kwargs):
        if self.preserve_native and kwargs.get('layout'):
            return self.page.extract_text(*args,**kwargs)
        return self.text
    def extract_words(self,*args,**kwargs):
        if not self.items:return self.page.extract_words(*args,**kwargs)
        words=[]
        if self.preserve_native:
            native=self.page.extract_words(*args,**kwargs)
            words.extend(word for word in native if word['text'].strip() and not BAD.search(word['text']))
        for item in self.items:
            points=item['box_points']; x0=min(p[0] for p in points);x1=max(p[0] for p in points);top=min(p[1] for p in points);bottom=max(p[1] for p in points)
            tokens=item['text'].split(); count=max(1,len(item['text']))
            position=0
            for token in tokens:
                start=item['text'].find(token,position); end=start+len(token);position=end
                words.append({'text':token,'x0':x0+(x1-x0)*start/count,'x1':x0+(x1-x0)*end/count,'top':top,'bottom':bottom,'upright':True})
        unique=[]
        for word in words:
            if not any(w['text']==word['text'] and abs(w['x0']-word['x0'])<2 and abs(w['top']-word['top'])<2 for w in unique):unique.append(word)
        return unique
    def crop(self,bounds,*args,**kwargs):
        x0,top,x1,bottom=bounds
        selected=[item for item in self.items if x0<sum(p[0] for p in item['box_points'])/4<x1 and top<sum(p[1] for p in item['box_points'])/4<bottom]
        cropped=self.page.crop(bounds,*args,**kwargs)
        native_text=(cropped.extract_text() or '') if self.preserve_native else ''
        text='\n'.join([native_text]+[i['text'] for i in selected if not self.preserve_native or i.get('source')!='native'])
        return TextPage(cropped,text,selected,preserve_native=self.preserve_native)
    def search(self,pattern,regex=True,case=True,**kwargs):
        if not self.items:return self.page.search(pattern,regex=regex,case=case,**kwargs)
        flags=0 if case else re.I; found=[]
        if self.preserve_native:
            found=[row for row in self.page.search(pattern,regex=regex,case=case,**kwargs) if not BAD.search(row['text'])]
        for item in self.items:
            match=re.search(pattern if regex else re.escape(pattern),item['text'],flags)
            if match:
                pts=item['box_points'];found.append({'text':match[0],'x0':min(p[0] for p in pts),'x1':max(p[0] for p in pts),'top':min(p[1] for p in pts),'bottom':max(p[1] for p in pts)})
        unique=[]
        for row in found:
            if not any(r['text']==row['text'] and abs(r['x0']-row['x0'])<2 and abs(r['top']-row['top'])<2 for r in unique):unique.append(row)
        return unique

def _opening_header_pairs(items):
    def label(item):return re.sub(r'\s*\([^)]*\)','',item['text']).strip().upper()
    widths=[i for i in items if label(i)=='WIDTH']
    heights=[]
    for item in items:
        if label(item)!='HEIGHT':continue
        # A stacked SILL / HEAD HEIGHT is metadata, not opening height.
        modifiers=[x for x in items if re.fullmatch(r'(?:SILL|HEAD|HEADER)',label(x)) and abs(x['x']-item['x'])<.018 and 0<=item['y']-x['y']<.035]
        if not modifiers:heights.append(item)
    pairs=[]
    for width in widths:
        choices=[h for h in heights if abs(h['y']-width['y'])<.025 and abs(h['x']-width['x'])>.005
                 and not any(min(h['x'],width['x'])<w['x']<max(h['x'],width['x']) and abs(w['y']-width['y'])<.025 for w in widths if w is not width)]
        choices.sort(key=lambda h:abs(h['x']-width['x']))
        if not choices:continue
        if len(choices)>1 and abs(abs(choices[0]['x']-width['x'])-abs(choices[1]['x']-width['x']))<.002:continue
        height=choices[0]
        competing=[w for w in widths if abs(w['y']-height['y'])<.025 and abs(w['x']-height['x'])<=abs(width['x']-height['x'])+.002]
        if len(competing)!=1:continue
        pairs.append((width,height))
    return pairs

def schedule_rows(items,kind,page_number,default_unit=None):
    from source_measurements import length_mm, normalized
    headers=_opening_header_pairs(items)
    result=[]
    for width,height in headers:
        wx,hx=width['x'],height['x']; gap=abs(wx-hx)
        if gap<.005:continue
        columns=sorted([(wx,'width'),(hx,'height')]); header_y=max(width['y'],height['y'])
        neighbours=[pair for pair in headers if pair!=(width,height) and abs(max(pair[0]['y'],pair[1]['y'])-header_y)<.025]
        previous=[max(a['x'],b['x']) for a,b in neighbours if max(a['x'],b['x'])<min(wx,hx)]
        following=[min(a['x'],b['x']) for a,b in neighbours if min(a['x'],b['x'])>max(wx,hx)]
        left_bound=(max(previous)+min(wx,hx))/2 if previous else 0
        right_bound=(min(following)+max(wx,hx))/2 if following else 1
        next_headers=[max(a['y'],b['y']) for a,b in headers if max(a['y'],b['y'])>header_y+.025 and left_bound<min(a['x'],b['x'])<right_bound]
        end_y=min(next_headers) if next_headers else 1
        candidates=[x for x in items if header_y+.003<x['y']<end_y and left_bound<=x['x']<right_bound]
        mark_headers=[x for x in items if abs(x['y']-header_y)<.025 and left_bound<=x['x']<right_bound and re.fullmatch(r'MARK|NUMBER|NO\.?|TAG|ID',x['text'],re.I)]
        mark_candidates=[x for x in candidates if (mark_headers or x['x']<min(wx,hx)-gap*.55) and re.fullmatch(r'(?:[A-Z]{1,3}|(?:[A-Z]+[-.]?)?\d+[A-Z0-9]*(?:[.\-][A-Z0-9]+)?)',x['text'],re.I)]
        if not mark_candidates:continue
        mark_x=min(mark_headers,key=lambda x:abs(x['x']-min(wx,hx)))['x'] if mark_headers else min(x['x'] for x in mark_candidates)
        anchors=sorted([x for x in mark_candidates if abs(x['x']-mark_x)<max(.008,gap*.25)],key=lambda x:x['y'])
        distinct=[]
        for anchor in anchors:
            if not distinct or abs(anchor['y']-distinct[-1]['y'])>.003:distinct.append(anchor)
        for row_index,mark_item in enumerate(distinct):
            low=(distinct[row_index-1]['y']+mark_item['y'])/2 if row_index else max(header_y+.003,mark_item['y']-((distinct[1]['y']-mark_item['y'])/2 if len(distinct)>1 else .02))
            high=(mark_item['y']+distinct[row_index+1]['y'])/2 if row_index+1<len(distinct) else min(end_y,mark_item['y']+((mark_item['y']-distinct[-2]['y'])/2 if len(distinct)>1 else .02))
            row=[x for x in candidates if low<=x['y']<high]
            dimensions={}
            for centre,key in columns:
                cell=[x for x in row if abs(x['x']-centre)<gap*.43]
                if not cell:continue
                text=' '.join(x['text'] for x in sorted(cell,key=lambda x:x['x']))
                try: dimensions[key]=length_mm(normalized(text),default_unit)
                except ValueError:pass
            if len(dimensions)!=2 or min(dimensions.values())<=0:continue
            left=sorted([x for x in row if x['x']<min(wx,hx)-gap*.55],key=lambda x:x['x'])
            marks=[x for x in left if re.fullmatch(r'(?:[A-Z]{1,3}|(?:[A-Z]+[-.]?)?\d+[A-Z0-9]*(?:[.\-][A-Z0-9]+)?)',x['text'],re.I)]
            mark=mark_item['text']; type_mark=next((x['text'] for x in marks if x is not mark_item and re.match('[A-Z]',x['text'],re.I)),None)
            source=' '.join(x['text'] for x in row)
            record={'name':mark,'mark':mark,'opening_kind':kind.lower(),'opening_width_mm':round(dimensions['width'],3),'opening_height_mm':round(dimensions['height'],3),'source_pages':[page_number],'source_text':source,'review_state':'unreviewed','source_type_mark':type_mark,'dimension_basis':'unspecified'}
            if any(re.search(r'NET\s*FRAME',x['text'],re.I) for x in items):record['dimension_basis']='net_frame'
            elif any(re.search(r'ROUGH\s*OPENING',x['text'],re.I) for x in items):record['dimension_basis']='rough_opening'
            if kind.lower()=='window':record.update(level=None,room=None,operation='Schedule type',model=type_mark,count=1,head_height_mm=None,frame=None,glazing=None)
            else:record['description']=source
            if not any(x['mark']==mark for x in result):result.append(record)
    return merge_schedule_rows(result,combined_schedule_rows(items,kind,page_number,default_unit),kind)


def graphic_scale_evidence(pdf,page_number,items,output_dir,ocr_python):
    """Calibrate a reduced PDF only from at least three consistent printed bar ticks."""
    labels=[x for x in items if re.search(r'GRAPHIC\s*SCALE',x['text'],re.I)]
    if len(labels)!=1:return None
    item=labels[0];points=item['box_points']
    with pdfium.PdfDocument(str(pdf)) as document:
        page=document[page_number-1];w,h=page.get_size()
        bounds=[max(0,min(p[0] for p in points)-90),max(0,min(p[1] for p in points)-5),min(w,max(p[0] for p in points)+90),min(h,max(p[1] for p in points)+42)]
        image=page.render(scale=500/72).to_pil();path=output_dir/'graphic-scale-crop.png';image.crop(tuple(round(x*500/72) for x in bounds)).save(path);page.close()
    result=_run_ocr([{'page':page_number,'path':str(path),'bounds':bounds,'sheet_size':[w,h],'stage':'graphic-scale'}],output_dir,ocr_python,'graphic-scale')
    rows=result[0]['items']
    if not any(re.search(r'FEET|\bFT\b',r['text'],re.I) for r in items):return None
    ticks=[(float(x['text']),x['x']*w,x['y']*h) for x in rows if re.fullmatch(r'\d+(?:\.\d+)?',x['text'])]
    groups=[]
    for tick in sorted(ticks,key=lambda x:x[2]):
        if not groups or abs(tick[2]-groups[-1][0][2])>3:groups.append([tick])
        else:groups[-1].append(tick)
    for group in groups:
        ordered=sorted(group,key=lambda x:x[1]);zero=next((i for i,x in enumerate(ordered) if x[0]==0),None)
        if zero is not None:ordered=ordered[zero:]
        else:
            starts=[i for i in range(len(ordered)-2) if all(b[0]>a[0] for a,b in zip(ordered[i:],ordered[i+1:]))]
            if not starts:continue
            ordered=ordered[starts[0]:]
        if len(ordered)<3 or any(b[0]<=a[0] for a,b in zip(ordered,ordered[1:])):continue
        rates=[(b[0]-a[0])/(b[1]-a[1]) for a,b in zip(ordered,ordered[1:])]
        average=sum(rates)/len(rates)
        if max(abs(r-average)/average for r in rates)>.035:continue
        return {'scale_denominator':average*304.8*72/25.4,'method':'printed_graphic_bar_ticks','source_page':page_number,'tick_values_feet':[x[0] for x in ordered],'tick_positions_points':[round(x[1],4) for x in ordered],'max_relative_residual':max(abs(r-average)/average for r in rates)}
    return None



def combined_schedule_rows(items,kind,page_number,default_unit=None):
    from source_measurements import LENGTH_PATTERN,length_mm,normalized
    headers=[x for x in items if re.search(r'WIDTH\s*[Xx×]\s*HEIGHT|HEIGHT\s*[Xx×]\s*WIDTH',x['text'],re.I)]
    rows=[]
    for header in headers:
        reverse=bool(re.search(r'HEIGHT\s*[Xx×]\s*WIDTH',header['text'],re.I))
        for item in items:
            if item['y']<=header['y']+.005 or abs(item['x']-header['x'])>.12:continue
            text=normalized(item['text']).replace('`',"'")
            match=re.search(r'('+LENGTH_PATTERN+r')\s*[Xx×]\s*('+LENGTH_PATTERN+r')',text,re.I)
            if not match or re.match(r"[0-9/\-'\"]",text[match.end():].lstrip()):continue
            try:a,b=length_mm(match[1],default_unit),length_mm(match[2],default_unit)
            except ValueError:continue
            width,height=(b,a) if reverse else (a,b)
            if min(width,height)<=0:continue
            marks=[x for x in items if x['x']<header['x']-.008 and abs(x['y']-item['y'])<.005 and re.fullmatch(r'[A-Z]{1,4}|[A-Z]*\d+(?:[.\-][A-Z0-9]+)?',x['text'],re.I)]
            if len(marks)!=1:continue
            mark=marks[0]['text'];basis='per_leaf' if re.search(r'\bPR\.?',text,re.I) else 'unspecified'
            row={'name':mark,'mark':mark,'opening_width_mm':round(width,3),'opening_height_mm':round(height,3),'source_pages':[page_number],'source_text':item['text'],'source_type_mark':None,'dimension_basis':basis,'review_state':'unreviewed'}
            if kind.lower()=='window':row.update(level=None,room=None,operation=None,model=None,count=1,head_height_mm=None,frame=None,glazing=None)
            else:row['description']=item['text']
            if not any(x['mark']==mark for x in rows):rows.append(row)
    return rows

def merge_schedule_rows(existing,recovered,kind):
    """Merge the same explicit unit/instance only; keep contradictory evidence visible."""
    rows=list(existing);identity='name' if kind.lower()=='window' else 'mark'
    for candidate in recovered:
        key=(candidate.get('unit_id'),candidate.get(identity))
        found=next((r for r in rows if (r.get('unit_id'),r.get(identity))==key),None)
        if found is None:rows.append(candidate);continue
        if any(found.get(field)!=candidate.get(field) for field in ('opening_width_mm','opening_height_mm')):
            found['review_state']='conflicting_duplicate';found.setdefault('conflicts',[]).append(candidate)
        else:
            found['source_pages']=sorted(set(found.get('source_pages',[])+candidate.get('source_pages',[])))
            for field,value in candidate.items():
                if found.get(field) is None and value is not None:found[field]=value
    return rows


def printed_scale_evidence(items):
    from source_measurements import scale_ratio
    candidates=[]
    for item in items:
        raw=item['text']
        if '=' not in raw or not re.search(r'[\"″]',raw):continue
        cleaned=re.sub(r'(?<![A-Z])[Il](?=[/\'\"])','1',raw)
        cleaned=re.sub(r"(?<=-)O(?=[\"″])",'0',cleaned)
        value=scale_ratio(cleaned)
        if value is not None:candidates.append({'raw_text':raw,'recognized_text':cleaned,'scale_denominator':value})
    unique={round(x['scale_denominator'],6) for x in candidates}
    return {'status':'verified' if len(unique)==1 else ('conflicting_view_scales' if unique else 'unresolved'),'scale_denominator':next(iter(unique)) if len(unique)==1 else None,'evidence':candidates}


def resolve_roles(raw,qualities,recovered,entries):
    title_texts=['' for _ in raw]
    for row in recovered:title_texts[row['page']-1]+='\n'+row['text']
    roles={}; selected=[]
    for i,(text,q) in enumerate(zip(raw,qualities)):
        title=text if q['usable'] else title_texts[i]
        observed=set(re.findall(r'(?<![A-Z0-9])('+SHEET_ID+r')(?![A-Z0-9])',title,re.I))
        matches=[entries[s.upper()] for s in observed if s.upper() in entries]
        located=[]
        for row in recovered:
            if row['page']!=i+1:continue
            for item in row['items']:
                for sid in re.findall(SHEET_ID,item['text'],re.I):
                    if sid.upper() in entries:located.append((2*item['x']+item['y'],entries[sid.upper()]))
        if located:matches=[max(located,key=lambda value:value[0])[1]]
        role,title_name=role_from_title(title)
        if len(matches)==1: role,title_name=matches[0]['role'] or 'supporting',matches[0]['title']
        # An index is metadata, never itself a plan solely because it lists plans.
        if sum(bool(entry['role']) for entry in index_entries(text).values())>=4: role='supporting'; title_name='Drawing index'
        roles[i+1]={'role':role,'title':title_name,'observed_sheet_ids':sorted(observed)}
        if (not q['usable'] or len(text)<2000) and role in {'floor_plan','site_plan','survey','window_schedule','door_schedule','elevations','sections'}: selected.append(i+1)
    return roles,selected


def recover_parcel_words(pdf,page_number,boundary,output_dir,ocr_python):
    """Re-read only a verified parcel when its small spot levels remain unreadable."""
    output_dir.mkdir(parents=True,exist_ok=True)
    stamp={'source':str(pdf.resolve()),'size':pdf.stat().st_size,'mtime':pdf.stat().st_mtime_ns,'page':page_number,'boundary':boundary,'dpi':600}
    cache=output_dir/'parcel-words.json'
    if cache.is_file():
        value=json.loads(cache.read_text(encoding='utf-8'))
        if value.get('source')==stamp:return value['items']
    with pdfium.PdfDocument(str(pdf)) as document:
        page=document[page_number-1];w,h=page.get_size();image=page.render(scale=600/72).to_pil();jobs=[]
        x0=max(0,min(p[0] for p in boundary)-7);x1=min(w,max(p[0] for p in boundary)+7)
        y0=max(0,min(p[1] for p in boundary)-7);y1=min(h,max(p[1] for p in boundary)+7)
        for row in range(3):
            for column in range(2):
                bounds=[max(x0,x0+column*(x1-x0)/2-4),max(y0,y0+row*(y1-y0)/3-4),min(x1,x0+(column+1)*(x1-x0)/2+4),min(y1,y0+(row+1)*(y1-y0)/3+4)]
                path=output_dir/f'parcel-{row}-{column}.png';image.crop(tuple(round(v*600/72) for v in bounds)).save(path)
                jobs.append({'page':page_number,'path':str(path),'bounds':bounds,'sheet_size':[w,h],'stage':'parcel-levels'})
        page.close()
    result=_run_ocr(jobs,output_dir,ocr_python,'parcel-levels');items=[]
    for row in result:
        for item in row['items']:
            if not any(p['text']==item['text'] and abs(p['x']-item['x'])<.002 and abs(p['y']-item['y'])<.002 for p in items):items.append(item)
    cache.write_text(json.dumps({'source':stamp,'items':items}),encoding='utf-8');return items

def survey_metadata_regions(items,size,*,need_scale,need_area,need_datum):
    """Use observed headings/failed labels, never page-location templates."""
    from gap_regions import bounds
    w,h=size;regions=[]
    groups=[(need_scale,r'\bSCALE\b',30,12,30),(need_area,r'\bNOTES?\b|GROS|DIMENSION|DMENSION',8,8,24),(need_datum,r'BENCHMARK|\bDATUM\b|\bTBM\b',10,8,28)]
    for needed,pattern,margin,top_margin,bottom_margin in groups:
        if not needed:continue
        anchors=[item for item in items if re.search(pattern,item['text'],re.I)]
        if not anchors:continue
        # Restrict a crop to one observed text block; unrelated headings are separate evidence.
        first=max(anchors,key=lambda item:len(item['text']))
        near=[item for item in anchors if abs(item['x']-first['x'])<.16 and abs(item['y']-first['y'])<.12]
        boxes=[bounds(item) for item in near]
        box=[max(0,min(b[0] for b in boxes)-margin),max(0,min(b[1] for b in boxes)-top_margin),min(w,max(b[2] for b in boxes)+30),min(h,max(b[3] for b in boxes)+bottom_margin)]
        if box[2]-box[0]>w*.6 or box[3]-box[1]>h*.3:continue
        if not any(all(abs(a-b)<2 for a,b in zip(box,old)) for old in regions):regions.append(box)
    return regions


def recover_survey_metadata(pdf,page_number,text,items,output_dir,ocr_python,*,need_scale=True,need_area=True,need_datum=True):
    """One bounded high-resolution retry for missing survey metadata; no number repair."""
    import hashlib
    output_dir=Path(output_dir);output_dir.mkdir(parents=True,exist_ok=True)
    with pdfium.PdfDocument(str(pdf)) as document:
        page=document[page_number-1];w,h=page.get_size()
        regions=survey_metadata_regions(items,(w,h),need_scale=need_scale,need_area=need_area,need_datum=need_datum)
        if not regions:return {'items':[],'regions':[],'crop_paths':[],'cache_reused':False}
        stamp={'source_sha256':hashlib.sha256(Path(pdf).read_bytes()).hexdigest(),'page':page_number,'regions':[list(box) for box in regions],'dpi':600,'version':3}
        cache=output_dir/'survey-metadata.json'
        if cache.is_file():
            saved=json.loads(cache.read_text(encoding='utf-8'))
            if saved.get('source')==stamp:return {'items':saved['items'],'regions':saved.get('regions',regions),'crop_paths':[str((output_dir/f'survey-metadata-{i}.png').resolve()) for i in range(len(saved.get('regions',regions)))],'crop_dpi':saved.get('crop_dpi',[600]*len(saved.get('regions',regions))),'cache_reused':True}
        jobs=[];crop_dpi=[600]*len(regions)
        for index,box in enumerate(regions):
            path=output_dir/f'survey-metadata-{index}.png'
            bitmap=page.render(scale=600/72,crop=(box[0],h-box[3],w-box[2],box[1]))
            bitmap.to_pil().save(path);bitmap.close()
            jobs.append({'page':page_number,'path':str(path.resolve()),'bounds':box,'sheet_size':[w,h],'stage':'survey-metadata'})
        page.close()
    rows=_run_ocr(jobs,output_dir,ocr_python,'survey-metadata');recovered=[]
    for row in rows:recovered=merge_items(recovered,row['items'])
    from source_measurements import AREA_PATTERN
    if need_area and not any(re.search(AREA_PATTERN,item['text'],re.I) for item in recovered):
        # The area is a required independent check, not an inferred fit value.
        # Retry only its observed failed sentence at higher resolution.
        from gap_regions import bounds
        anchors=[item for item in items if re.search(r'GROS|\bAREA\b',item['text'],re.I) and bounds(item)[2]-bounds(item)[0]<w*.55 and bounds(item)[3]-bounds(item)[1]<h*.2]
        if anchors:
            from gap_regions import bounds
            anchor=max(anchors,key=lambda item:len(item['text']));l,t,r,b=bounds(anchor)
            box=[max(0,l-8),max(0,t-4),min(w,r+15),min(h,b+4)]
            with pdfium.PdfDocument(str(pdf)) as document:
                page=document[page_number-1];path=output_dir/f'survey-metadata-{len(regions)}.png'
                bitmap=page.render(scale=900/72,crop=(box[0],h-box[3],w-box[2],box[1]));bitmap.to_pil().save(path);bitmap.close();page.close()
            retry=_run_ocr([{'page':page_number,'path':str(path.resolve()),'bounds':box,'sheet_size':[w,h],'stage':'survey-area-retry'}],output_dir,ocr_python,'survey-area-retry')
            regions.append(box);crop_dpi.append(900)
            for row in retry:recovered=merge_items(recovered,row['items'])
    cache.write_text(json.dumps({'source':stamp,'items':recovered,'regions':regions,'crop_dpi':crop_dpi}),encoding='utf-8')
    return {'items':recovered,'regions':regions,'crop_paths':[str((output_dir/f'survey-metadata-{i}.png').resolve()) for i in range(len(regions))],'crop_dpi':crop_dpi,'cache_reused':False}
