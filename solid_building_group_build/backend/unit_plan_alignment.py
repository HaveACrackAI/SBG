"""Use rough corner hints to resolve exact vector wall corners at fixed scale."""
from __future__ import annotations
import itertools
import json
import math
import sys
from pathlib import Path
import pdfplumber

_reader_backend=str(Path(__file__).resolve().parent)
if _reader_backend not in sys.path:sys.path.append(_reader_backend)
from shared_linework.alignment_corners import wall_corners


def resolve_pairs(source_corners, target_corners, source_hints, target_hints, source_mm, target_mm):
    # Rough clicks constrain the local search. Dimension correspondence decides
    # the pair, rather than treating a cursor position as a construction point.
    pools=[sorted(points,key=lambda p:math.dist(p,hint))[:8]
           for points,hint in [(source_corners,source_hints[0]),(source_corners,source_hints[1]),
                               (target_corners,target_hints[0]),(target_corners,target_hints[1])]]
    best=None
    for a,b,c,d in itertools.product(*pools):
        source_length=math.dist(a,b)*source_mm;target_length=math.dist(c,d)*target_mm
        if min(source_length,target_length)<1000:
            continue
        residual=abs(source_length-target_length)
        if residual>5:
            continue
        angle=math.atan2(d[1]-c[1],d[0]-c[0])-math.atan2(b[1]-a[1],b[0]-a[0])
        # PDFs of these orthogonal plans retain exact wall directions. A rough
        # user hint chooses the quarter turn; it must not introduce skew.
        quarter=round(angle/(math.pi/2))*(math.pi/2)
        if abs(math.atan2(math.sin(angle-quarter),math.cos(angle-quarter)))>math.radians(.05):
            continue
        rough=sum(math.dist(point,hint)*scale for point,hint,scale in
                  zip((a,b,c,d),source_hints+target_hints,(source_mm,source_mm,target_mm,target_mm)))
        score=rough+residual*10
        row=(score,a,b,c,d,quarter,residual)
        if best is None or score<best[0]:best=row
    if best is None:
        raise ValueError('No matching vector wall-corner pair was found near the guide. Choose two widely separated external corners; alignment remains unconfirmed.')
    if best[0]>6000:
        raise ValueError('The nearest matching wall corners are too far from the rough guide. Alignment remains unconfirmed.')
    _,a,b,c,d,angle,residual=best
    ratio=source_mm/target_mm;cos=math.cos(angle)*ratio;sin=math.sin(angle)*ratio
    return {'source':[a,b],'target':[c,d],'c':cos,'s':sin,
            'x':c[0]-cos*a[0]+sin*a[1],'y':c[1]-sin*a[0]-cos*a[1],
            'angle':angle,'length_residual_mm':residual}

def prepare_single(packet):
    if packet.get('dwelling_mode') == 'multi':
        raise ValueError('Use the existing unit alignment for multiple dwellings.')
    sites = [p for p in packet['pages'] if p.get('role') == 'site_plan']
    site = next((p for p in sites if p.get('title','').strip().lower() == 'site plan'), None)
    if site is None and len(sites) == 1:
        site = sites[0]
    if site is None:
        raise ValueError('Confirm which imported page is the site plan before alignment.')
    areas = packet.setdefault('plan_areas', [])
    with pdfplumber.open(packet['source']['pdf_path']) as document:
        for level in packet.get('levels', []):
            if any(a.get('level_id') == level['id'] for a in areas):
                continue
            page_number = level.get('plan_page')
            if not page_number or not level.get('underlay_path') or not level.get('scale_denominator'):
                raise ValueError('Each level needs its imported scaled floor plan before alignment.')
            page = document.pages[int(page_number)-1]
            areas.append({'id':'single-plan-'+level['id'], 'unit_id':'dwelling_1',
                'unit_name':'Dwelling', 'level_id':level['id'], 'level_name':level['name'],
                'plan_page':page_number, 'alignment_site_page':site['page'],
                'crop_bbox_points':[0,0,page.width,page.height],
                'scale_denominator':level['scale_denominator'],
                'model_width_mm':level['model_width_mm'], 'underlay_path':level['underlay_path'],
                'origin_x_mm':0,'origin_y_mm':0,'alignment_state':'requires_registration'})
        target = document.pages[int(site['page'])-1]
        site['sheet_width_points'],site['sheet_height_points'] = target.width,target.height
    packet['single_plan_alignment_required'] = True
    return packet


def refine(packet,area_id,guide):
    area=next(a for a in packet['plan_areas'] if a['id']==area_id)
    if packet.get('plan_area_registration_required'):
        from unit_site_placement import propose_unit
        area['rough_alignment_guide'] = guide
        with pdfplumber.open(packet['source']['pdf_path']) as document:
            return propose_unit(packet, area['unit_id'], document)
    site=next(p for p in packet['pages'] if p['role']=='site_plan' and
              (not area.get('alignment_site_page') or p['page']==area['alignment_site_page']))
    crop=area['crop_bbox_points'];sw,sh=map(float,guide['source_image_size']);tw,th=map(float,guide['site_image_size'])
    if not all(math.isfinite(v) and v>0 for v in (sw,sh,tw,th)):
        raise ValueError('The drawing preview sizes are invalid.')
    with pdfplumber.open(packet['source']['pdf_path']) as pdf:
        source_page=pdf.pages[int(area['plan_page'])-1];target_page=pdf.pages[int(site['page'])-1]
        source_hints=[(crop[0]+x/sw*(crop[2]-crop[0]),crop[1]+y/sh*(crop[3]-crop[1])) for x,y in guide['source_points']]
        target_hints=[(x/tw*target_page.width,y/th*target_page.height) for x,y in guide['target_points']]
        sm=float(area['scale_denominator'])*25.4/72;tm=float(site['scale_denominator'])*25.4/72
        method='vector_wall_corner_pair'
        try:
            result=resolve_pairs(wall_corners(source_page,crop),wall_corners(target_page),source_hints,target_hints,sm,tm)
        except ValueError:
            if not packet.get('single_plan_alignment_required'):
                raise
            from unit_site_placement import propose_unit
            area['rough_alignment_guide'] = guide
            try:
                return propose_unit(packet, area['unit_id'], pdf, area_id=area_id)
            except ValueError:
                if not target_page.images:
                    raise
                a,b=source_hints
                c,d=target_hints
                dx,dy=b[0]-a[0],b[1]-a[1]
                ux,uy=d[0]-c[0],d[1]-c[1]
                length=math.hypot(dx,dy)*sm
                angle=math.atan2(uy,ux)-math.atan2(dy,dx)
                turn=round(angle/(math.pi/2))
                quarter=turn*math.pi/2
                ratio=sm/tm
                co,si=round(math.cos(quarter))*ratio,round(math.sin(quarter))*ratio
                error=math.hypot(ux-co*dx+si*dy,uy-si*dx-co*dy)*tm
                if turn%4==0 or length<1000 or error>min(500,length*.05):
                    raise
                method='manual_scaled_corner_pair'
                # Centre the mismatch between the two clicks without changing scale.
                sx,sy=(a[0]+b[0])/2,(a[1]+b[1])/2
                tx,ty=(c[0]+d[0])/2,(c[1]+d[1])/2
                result={'x':tx-co*sx+si*sy,'y':ty-si*sx-co*sy,
                    'c':co,'s':si,'angle':quarter,'length_residual_mm':error,'source':source_hints,'target':target_hints}
        x=result['x']+result['c']*crop[0]-result['s']*crop[3]
        y=result['y']+result['s']*crop[0]+result['c']*crop[3]
        area['rough_alignment_guide']=guide
        area['site_alignment']={'origin_x_mm':x*tm,'origin_y_mm':(target_page.height-y)*tm,
            'rotation_degrees':-result['angle']*180/math.pi,'site_page':site['page'],
            'method':method,'length_residual_mm':round(result['length_residual_mm'],3),
            'source_points_pdf':result['source'],'target_points_pdf':result['target'],
            'site_width_mm':target_page.width*tm}
        area['alignment_state']='refined_requires_review'
    return packet

if __name__=='__main__':
    request=json.load(sys.stdin)
    try:
        result=prepare_single(request['packet']) if request.get('prepare_single') else refine(request['packet'],request['area_id'],request['guide'])
    except ValueError as error:
        result={'error':str(error)}
    if request.get('result_path'):
        Path(request['result_path']).write_text(json.dumps(result),encoding='utf-8')
    else:
        print(json.dumps(result))
