"""Positioned OCR dimension labels checked against native vector extension lines."""
from __future__ import annotations
import json
from pathlib import Path
import re
from drawing_packet_builder import site_dimension_evidence as vector_dimensions
from source_measurements import length_mm, normalized
from ocr_targets import document_fingerprint


def attach_document_evidence(document, packet):
    source=Path(packet['source']['pdf_path'])
    if not source.is_file():return
    fingerprint=document_fingerprint(source)
    path=Path(packet.get('packet_path','')).parent/'document-text-cache.json'
    if not path.is_file():return
    try:
        cache=json.loads(path.read_text(encoding='utf-8'))
    except (OSError,json.JSONDecodeError):
        return
    if cache.get('fingerprint')!=fingerprint:return
    for page,items in zip(document.pages,cache.get('items',[])):
        page._sbg_positioned_dimension_items=list(items)
        view=proposed_site_view(page,items)
        if view:page._sbg_dimension_view_bounds=view
    for info in packet.get('pages',[]):
        proof=info.get('source_scale_evidence',{})
        if info.get('role')=='site_plan' and proof.get('status')=='verified' and any(row.get('method')=='printed_graphic_bar_ticks' and row.get('tick_values_feet') for row in proof.get('evidence',[])):
            target=document.pages[int(info['page'])-1]
            target._sbg_positioned_dimension_unit='ft'
            request_path=path.parent/f"scale-page-{info['page']}"/'graphic-scale-ocr-request.json'
            if request_path.is_file():
                target._sbg_dimension_exclusions=[row['bounds'] for row in json.loads(request_path.read_text(encoding='utf-8')) if row.get('bounds')]
            if not site_dimension_evidence(target,info['scale_denominator']):
                target._sbg_positioned_dimension_items+=rotated_site_rail_items(source,target,int(info['page']),path.parent,fingerprint)
    # Only unread vertical dimension rails are retried, using original vector
    # spans and a floor's already verified horizontal references.
    for level in packet.get('levels',[]):
        number=int(level.get('plan_page',0))
        if not 1<=number<=len(document.pages):continue
        page=document.pages[number-1];scale=level.get('scale_denominator')
        if not scale:continue
        rows=site_dimension_evidence(page,scale)
        horizontal=[row for row in rows if abs(row['endpoints_pdf'][0][1]-row['endpoints_pdf'][1][1])<.1]
        vertical=[row for row in rows if abs(row['endpoints_pdf'][0][0]-row['endpoints_pdf'][1][0])<.1]
        if horizontal and not vertical:
            page._sbg_positioned_dimension_items+=rotated_rail_items(source,page,number,horizontal,path.parent,fingerprint)


def raw_segments(page):
    segments=[]
    for line in page.lines:
        points=line.get('pts')
        if points and len(points)>=2:
            segments.append((*points[0],*points[-1]))
        else:
            segments.append((line['x0'],line['top'],line['x1'],line['bottom']))
    for curve in page.curves:
        points=curve.get('pts',[])
        segments.extend((*a,*b) for a,b in zip(points,points[1:]))
    return segments


def axis_segments(page):
    horizontal,vertical=set(),set()
    for x0,y0,x1,y1 in raw_segments(page):
        if abs(y1-y0)<.1 and abs(x1-x0)>=3:
            horizontal.add((round((y0+y1)/2,3),round(min(x0,x1),3),round(max(x0,x1),3)))
        elif abs(x1-x0)<.1 and abs(y1-y0)>=3:
            vertical.add((round((x0+x1)/2,3),round(min(y0,y1),3),round(max(y0,y1),3)))
    return sorted(horizontal),sorted(vertical)


def site_dimension_evidence(page, scale, source_unit=None, measurement_system=None):
    rows=vector_dimensions(page,scale,source_unit,measurement_system)
    items=getattr(page,'_sbg_positioned_dimension_items',[])
    if not items or not scale:return rows
    factor=float(scale)*25.4/72
    horizontal,vertical=axis_segments(page)
    labels={}
    for item in items:
        text=normalized(item.get('text','')).strip()
        bare_unit=getattr(page,'_sbg_positioned_dimension_unit',None)
        bare=bool(bare_unit and re.fullmatch(r'\d{1,3}(?:\.\d{1,3})?',text))
        if item.get('confidence',0)<.7 or (not bare and not re.fullmatch(r"\d+(?:\.\d+)?\s*(?:'|ft|\")(?:\s*-?\s*\d+(?:\s+\d+/\d+)?\s*\"?)?",text,re.I)):continue
        box=item.get('box_points')
        if not box:continue
        xs,ys=zip(*box);bounds=[min(xs),min(ys),max(xs),max(ys)]
        cx,cy=(bounds[0]+bounds[2])/2,(bounds[1]+bounds[3])/2
        view=getattr(page,'_sbg_dimension_view_bounds',None)
        if view and not (view[0]<cx<view[2] and view[1]<cy<view[3]):continue
        if any(x0<=cx<=x1 and y0<=cy<=y1 for x0,y0,x1,y1 in getattr(page,'_sbg_dimension_exclusions',[])):continue
        key=tuple(round(v) for v in bounds)
        if key not in labels or item['confidence']>labels[key][1]:labels[key]=(text,item['confidence'],bounds)
    for raw,confidence,box in labels.values():
        text=raw
        punctuation=False
        if re.fullmatch(r"\d+'\s*-?\s*\d+(?:\s+\d+/\d+)?",text):
            text+='"';punctuation=True
        try:value=length_mm(text,getattr(page,'_sbg_positioned_dimension_unit',None))
        except (ValueError,ZeroDivisionError):continue
        if not 300<=value<=30000:continue
        cx,cy=(box[0]+box[2])/2,(box[1]+box[3])/2
        candidates=[]
        for axis,lines,crosses in ((0,horizontal,vertical),(1,vertical,horizontal)):
            centre,fixed_centre=(cx,cy) if axis==0 else (cy,cx)
            for fixed,lo,hi in lines:
                if not lo<=centre<=hi or abs(fixed-fixed_centre)>12:continue
                # Restrict orthogonal extension references to this dimension's
                # interval and line crossing; never derive ends from OCR boxes.
                ends=sorted({coordinate for coordinate,a,b in crosses if lo-.1<=coordinate<=hi+.1 and a-.1<=fixed<=b+.1})
                for i,a in enumerate(ends):
                    if a>centre:break
                    for b in ends[i+1:]:
                        if b<centre:continue
                        residual=abs((b-a)*factor-value)
                        if residual<=max(12,value*.005):
                            points=[[a,fixed],[b,fixed]] if axis==0 else [[fixed,a],[fixed,b]]
                            candidates.append((residual+abs(fixed-fixed_centre),residual,points))
        if not candidates and getattr(page,'_sbg_positioned_dimension_unit',None):
            candidates=physical_candidates(page,cx,cy,value,factor)
        if re.fullmatch(r'\d+(?:\.\d+)?',raw):
            # Bare spot levels may resemble setbacks after damaged OCR. Their
            # text must follow the dimension axis as well as match its span.
            text_horizontal=(box[2]-box[0])>=(box[3]-box[1])
            candidates=[row for row in candidates if (abs(row[2][1][0]-row[2][0][0])>=abs(row[2][1][1]-row[2][0][1]))==text_horizontal]
        view=getattr(page,'_sbg_dimension_view_bounds',None)
        if view:candidates=[row for row in candidates if all(view[0]-.1<=x<=view[2]+.1 and view[1]-.1<=y<=view[3]+.1 for x,y in row[2])]
        if not candidates:continue
        candidates.sort()
        best=candidates[0]
        # Competing endpoint spans with essentially equal support stay unresolved.
        if any(abs(row[0]-best[0])<1 and row[2]!=best[2] for row in candidates[1:]):continue
        rows.append({'value_mm':value,'label_bbox_points':box,'endpoints_pdf':best[2],
                     'span_residual_mm':round(best[1],3),'review_state':'candidate',
                     'source':'positioned_ocr_vector_extensions','raw_text':raw,
                     'ocr_punctuation_normalized':punctuation,'ocr_confidence':confidence})
    return rows


def rotated_rail_items(source,page,number,dimensions,root,fingerprint):
    horizontal,vertical=axis_segments(page)
    widest=max(dimensions,key=lambda row:row['value_mm'])['endpoints_pdf']
    left,right=sorted(point[0] for point in widest)
    groups=[]
    for fixed,lo,hi in vertical:
        if hi-lo<(right-left)*.5 or not (left-100<fixed<left-5 or right+5<fixed<right+100):continue
        if groups and fixed-groups[-1][-1][0]<8:groups[-1].append((fixed,lo,hi))
        else:groups.append([(fixed,lo,hi)])
    selected=[]
    for side in ('left','right'):
        choices=[group for group in groups if (group[0][0]<left)==(side=='left')]
        if choices:selected.append(min(choices,key=lambda group:min(abs(row[0]-(left if side=='left' else right)) for row in group)))
    bounds=[[max(0,min(row[0] for row in group)-10),max(0,min(row[1] for row in group)-6),min(page.width,max(row[0] for row in group)+10),min(page.height,max(row[2] for row in group)+6)] for group in selected]
    return read_rotated_bounds(source,page,number,bounds,root,fingerprint)


def rotated_site_rail_items(source,page,number,root,fingerprint):
    view=getattr(page,'_sbg_dimension_view_bounds',[0,0,page.width,page.height])
    rails=sorted((min(x0,x1),min(y0,y1),max(y0,y1)) for x0,y0,x1,y1 in raw_segments(page) if page.height*.12<abs(y1-y0)<page.height*.75 and abs(x1-x0)<abs(y1-y0)*.02 and view[0]<min(x0,x1)<view[2])
    groups=[]
    for rail in rails:
        if groups and rail[0]-groups[-1][-1][0]<8:groups[-1].append(rail)
        else:groups.append([rail])
    for item in getattr(page,'_sbg_positioned_dimension_items',[]):
        points=item.get('box_points',[])
        if not points or not re.search(r'\d',item.get('text','')):continue
        xs,ys=zip(*points);x=(min(xs)+max(xs))/2
        if max(ys)-min(ys)>2*(max(xs)-min(xs)) and view[0]<x<view[2]:
            group=next((group for group in groups if abs(group[0][0]-x)<12),None)
            if group is None:groups.append([(x,min(ys),max(ys))])
            else:group.append((x,min(ys),max(ys)))
    bounds=[[max(0,min(row[0] for row in group)-12),max(0,min(row[1] for row in group)-6),min(page.width,max(row[0] for row in group)+12),min(page.height,max(row[2] for row in group)+6)] for group in groups]
    return read_rotated_bounds(source,page,number,bounds,root,fingerprint)


def read_rotated_bounds(source,page,number,bounds,root,fingerprint):
    identity={'fingerprint':fingerprint,'page':number,'bounds':bounds,'rotations':[90,270],'dpi':300}
    cache_path=root/f'positioned-dimension-strips-{number}-cache.json'
    if cache_path.is_file():
        cached=json.loads(cache_path.read_text(encoding='utf-8'))
        if cached.get('source')==identity:return cached['items']
    if not bounds:return []
    import pypdfium2 as pdfium
    from drawing_packet_builder import find_ocr_python
    from document_reader import _run_ocr
    python=find_ocr_python()
    if not python:return []
    document=pdfium.PdfDocument(str(source));native=document[number-1]
    bitmap=native.render(scale=300/72);image=bitmap.to_pil()
    jobs=[]
    for index,box in enumerate(bounds):
        crop_path=root/f'positioned-dimension-strip-{number}-{index}.png'
        image.crop(tuple(round(value*300/72) for value in box)).save(crop_path)
        for angle in (90,270):jobs.append({'page':number,'path':str(crop_path),'bounds':box,'sheet_size':[page.width,page.height],'rotation_degrees':angle,'stage':'dimension-rail'})
    native.close();document.close()
    recovered=_run_ocr(jobs,root,python,f'positioned-dimension-strips-{number}')
    items=[item for row in recovered for item in row['items']]
    cache_path.write_text(json.dumps({'source':identity,'items':items}),encoding='utf-8')
    return items


def physical_candidates(page,cx,cy,value,factor):
    """Retain true intersections for slightly tilted native survey/view axes."""
    import math
    segments=[]
    for x0,y0,x1,y1 in raw_segments(page):
        dx,dy=x1-x0,y1-y0;length=math.hypot(dx,dy)
        if length>=1 and min(abs(dx),abs(dy))<=length*.02:
            segments.append((x0,y0,dx,dy,length))
    result=[]
    for x,y,dx,dy,length in segments:
        if length*factor<value-max(12,value*.005):continue
        centre=((cx-x)*dx+(cy-y)*dy)/(length*length)
        distance=abs((cx-x)*dy-(cy-y)*dx)/length
        if not 0<=centre<=1 or distance>12:continue
        crossings={}
        for qx,qy,sx,sy,slength in segments:
            if abs(dx*sx+dy*sy)/(length*slength)>.03:continue
            denominator=dx*sy-dy*sx
            if abs(denominator)<1e-8:continue
            t=((qx-x)*sy-(qy-y)*sx)/denominator
            u=((qx-x)*dy-(qy-y)*dx)/denominator
            if -.001<=t<=1.001 and -.001<=u<=1.001:
                crossings.setdefault(round(t,5),(t,[x+t*dx,y+t*dy]))
        ordered=sorted(crossings.values())
        for i,(a,first) in enumerate(ordered):
            if a>centre:break
            for b,second in ordered[i+1:]:
                if b<centre:continue
                residual=abs((b-a)*length*factor-value)
                if residual<=max(12,value*.005):result.append((residual+distance,residual,[first,second]))
    return result


def proposed_site_view(page,items):
    # Overlapping OCR tiles may split a printed caption. Join only observed
    # character overlap on the same baseline, retaining the union source box.
    joined=[]
    for first in items:
        a=re.sub('[^A-Z]','',first.get('text','').upper());ab=first.get('box_points')
        if not a or not ab:continue
        for second in items:
            b=re.sub('[^A-Z]','',second.get('text','').upper());bb=second.get('box_points')
            if first is second or not b or not bb:continue
            if abs(sum(p[1] for p in ab)/len(ab)-sum(p[1] for p in bb)/len(bb))>3:continue
            if not min(p[0] for p in ab)<min(p[0] for p in bb)<=max(p[0] for p in ab):continue
            for count in range(min(len(a),len(b)),2,-1):
                if a[-count:]==b[:count]:
                    text=a+b[count:]
                    if text in ('PROPOSESITEPLAN','PROPOSEDSITEPLAN','EXISTINGSITEPLAN'):
                        joined.append({'text':text,'box_points':ab+bb})
                    break
    captions={};caption_boxes={}
    for item in items+joined:
        name=re.sub('[^A-Z]','',item.get('text','').upper())
        if name not in ('PROPOSESITEPLAN','PROPOSEDSITEPLAN','EXISTINGSITEPLAN'):continue
        points=item.get('box_points')
        if not points:continue
        kind='existing' if name=='EXISTINGSITEPLAN' else 'proposed'
        box=(min(p[0] for p in points),min(p[1] for p in points),max(p[0] for p in points),max(p[1] for p in points))
        def same_source(prior):
            intersection=max(0,min(box[2],prior[2])-max(box[0],prior[0]))*max(0,min(box[3],prior[3])-max(box[1],prior[1]))
            smaller=min((box[2]-box[0])*(box[3]-box[1]),(prior[2]-prior[0])*(prior[3]-prior[1]))
            return smaller>0 and intersection/smaller>.65
        if any(same_source(prior) for prior in caption_boxes.get(kind,[])):continue
        caption_boxes.setdefault(kind,[]).append(box)
        captions.setdefault(kind,[]).append(sum(p[0] for p in points)/len(points))
    if len(captions.get('proposed',[]))!=1 or not captions.get('existing'):return None
    centre=captions['proposed'][0]
    dividers=sorted({(x0+x1)/2 for x0,y0,x1,y1 in raw_segments(page) if abs(x1-x0)<.1 and abs(y1-y0)>page.height*.7})
    left=max((x for x in dividers if x<centre),default=None)
    right=min((x for x in dividers if x>centre),default=None)
    if left is None or right is None or any(left<x<right for x in captions['existing']):return None
    return [left,0,right,page.height]


def site_view_analysis_image(page,site):
    bounds=getattr(page,'_sbg_dimension_view_bounds',None)
    if not bounds:return Path(site['thumbnail_path'])
    from PIL import Image
    source=Path(site['thumbnail_path']);image=Image.open(source).convert('RGB')
    box=(round(bounds[0]/page.width*image.width),round(bounds[1]/page.height*image.height),round(bounds[2]/page.width*image.width),round(bounds[3]/page.height*image.height))
    analysis=Image.new('RGB',image.size,'white');analysis.paste(image.crop(box),box[:2])
    output=source.with_name(source.stem+'-proposed-view-analysis.png');analysis.save(output)
    return output
