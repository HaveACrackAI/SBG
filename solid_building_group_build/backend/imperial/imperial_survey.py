"""Conservative imperial parcel proposals; no model or terrain mutations."""
import itertools
import math
import re
from statistics import median
from source_measurements import normalized, area_m2, source_unit_for, FACTORS_MM


def _groups(page):
    groups = {'h': [], 'v': []}
    edges = [e for e in page.edges if float(e.get('linewidth') or 0) > 0]
    # Keep actual printed strokes, not fill/text outlines with no line weight.
    for edge in edges:
        x0,x1,y0,y1 = map(float, (edge['x0'],edge['x1'],edge['top'],edge['bottom']))
        dx,dy=x1-x0,y1-y0
        if min(dx,dy) > .25 or max(dx,dy) < 1: continue
        axis='h' if dx>dy else 'v'
        position=(y0+y1)/2 if axis=='h' else (x0+x1)/2
        interval=(x0,x1) if axis=='h' else (y0,y1)
        weight=round(float(edge.get('linewidth') or 0),3)
        group=next((g for g in groups[axis] if abs(g['position']-position)<.65 and abs(g['weight']-weight)<.02),None)
        if group is None:
            group={'position':position,'intervals':[],'weight':weight,'positions':[]};groups[axis].append(group)
        group['intervals'].append(interval)
        group['positions'].append(position)
    for axis in groups:
        retained=[]
        for group in groups[axis]:
            merged=[]
            for a,b in sorted(group['intervals']):
                if merged and a<=merged[-1][1]+.3: merged[-1][1]=max(b,merged[-1][1])
                else: merged.append([a,b])
            group['intervals']=merged
            group['position']=median(group['positions'])
            group['start'],group['end']=merged[0][0],merged[-1][1]
            span=group['end']-group['start']
            if span>=40 and sum(b-a for a,b in merged)/span>=.35:retained.append(group)
        groups[axis]=retained
    return groups


def _supported(group,a,b):
    intervals=group['intervals']; tolerance=max(14,(b-a)*.035)
    if intervals[0][0]>a+tolerance or intervals[-1][1]<b-tolerance:return False
    covered=sum(max(0,min(b,y)-max(a,x)) for x,y in intervals)
    return covered/(b-a)>=.35


def _dimensions(items,width,height,bounds,foot_metres):
    left,top,right,bottom=bounds
    candidates=[]
    for item in items:
        text=normalized(item.get('text',''))
        length_text=re.sub(r"(?<![\d./])(?:[0-2]?\d{1,2}|3[0-5]\d|360)[ \t]*[°º'\"][ \t]*[0-5]?\d[ \t]*'[ \t]*[0-5]?\d(?:\.\d+)?[ \t]*['\"](?![\d./])",' ',text)
        # Length decimals on the edge are separate from integral DMS bearings.
        values=re.findall(r'(?<![\d.])(\d{1,4}\.\d{1,3})(?![\d.])',length_text)
        if not values:continue
        x,y=float(item['x'])*width,float(item['y'])*height
        distances=[(abs(y-top),'h',right-left,left<=x<=right),(abs(y-bottom),'h',right-left,left<=x<=right),
                   (abs(x-left),'v',bottom-top,top<=y<=bottom),(abs(x-right),'v',bottom-top,top<=y<=bottom)]
        distance,axis,span,inside=min(distances)
        if distance>18 or not inside:continue
        for raw in values:
            feet=float(raw)
            if feet<10:continue
            candidates.append({'axis':axis,'length_ft':feet,'span_points':span,'metres_per_point':feet*foot_metres/span,'source_text':text,'distance_points':round(distance,3)})
    return candidates


def recover_boundary(page,items,text,target_area_m2=None,scale_evidence=None):
    """Return a verified axis-aligned parcel only with independent scale/area proof.

    APN identifies the document, never its title-block position. This limited
    fallback refuses irregular, rotated, or ambiguous parcels for later review.
    """
    identity=re.findall(r'\bAPN\s*[:#]?\s*([0-9]+(?:[- ]+[0-9]+){1,4})',text,re.I)
    result={'status':'review_required','reason':'No uniquely calibrated parcel boundary was recovered.',
            'parcel_identity':{'kind':'APN','value':identity[0].strip()} if len(set(identity))==1 else None}
    datum=re.findall(r'(?:NAVD\s*88|NGVD\s*29)(?=\b|datum)',text,re.I)
    result['vertical_datum']=re.sub(r'\s+','',datum[0]).upper() if len({re.sub(r'\s+','',x).upper() for x in datum})==1 else None
    source_unit=source_unit_for(text,'dimensions',measurement_system='imperial',survey=True)
    if source_unit not in ('ft','usft'):return result
    foot_metres=FACTORS_MM[source_unit]/1000
    if target_area_m2 is None:
        areas=[area_m2(m.group().rstrip("."),source_unit) for m in re.finditer(r'[0-9][0-9,]*(?:\.\d+)?\s*(?:SQ\.?\s*FT\.?|SQUARE\s+FEET|SF|FT[²2])',text,re.I)]
        if len({round(a,4) for a in areas})==1:target_area_m2=areas[0]
    if not target_area_m2:return result
    groups=_groups(page);candidates=[]
    combinations=math.comb(len(groups['v']),2)*math.comb(len(groups['h']),2)
    if combinations>100000:
        result['reason']='Survey has too many competing line groups for bounded parcel association.'
        return result
    for l,r in itertools.combinations(groups['v'],2):
        left,right=sorted((l['position'],r['position']))
        if right-left<40:continue
        for t,b in itertools.combinations(groups['h'],2):
            top,bottom=sorted((t['position'],b['position']))
            if bottom-top<40:continue
            if not all((_supported(l,top,bottom),_supported(r,top,bottom),_supported(t,left,right),_supported(b,left,right))):continue
            # The four sides must share a printed stroke style.
            if max(g['weight'] for g in (l,r,t,b))-min(g['weight'] for g in (l,r,t,b))>.03:continue
            bounds=(left,top,right,bottom);dimensions=_dimensions(items,float(page.width),float(page.height),bounds,foot_metres)
            ratios=[d['metres_per_point'] for d in dimensions]
            graphic=None
            if scale_evidence and scale_evidence.get('method')=='printed_graphic_bar_ticks':
                graphic=float(scale_evidence['scale_denominator'])*.0254/72
            scales=[graphic] if graphic else ratios
            for scale in scales:
                supported=[d for d in dimensions if abs(d['metres_per_point']/scale-1)<=.015]
                if not graphic and {d['axis'] for d in supported}!={'h','v'}:continue
                independent_sides={d['axis'] for d in supported}=={'h','v'}
                if independent_sides:
                    calibrated=median(d['metres_per_point'] for d in supported)
                    if graphic and abs(calibrated/graphic-1)>.015:continue
                    scale=calibrated
                # Graphic scale is independent, but still require a printed side witness.
                if graphic and not supported:continue
                physical_area=(right-left)*(bottom-top)*scale*scale
                if abs(physical_area-target_area_m2)>max(1,target_area_m2*.0075):continue
                proposal={'boundary_pdf':[[left,top],[right,top],[right,bottom],[left,bottom]],'metres_per_point':scale,
                          'area_m2':physical_area,'printed_area_m2':target_area_m2,'calibration_evidence':supported,
                          'scale_evidence':({'method':'independent_printed_horizontal_and_vertical_sides','graphic_bar_crosscheck':scale_evidence} if independent_sides else scale_evidence),
                          'scale_denominator':scale*72/.0254}
                if not any(max(abs(a-b) for a,b in zip(bounds,c['_bounds']))<1 for c in candidates):
                    proposal['_bounds']=bounds;candidates.append(proposal)
    if len(candidates)!=1:
        result['reason']=f'Parcel calibration remained ambiguous ({len(candidates)} independently checked candidates).';return result
    proposal=candidates[0];proposal.pop('_bounds');result.update(proposal,status='verified',reason='',boundary_method='independently_calibrated_dashed_parcel_rectangle')
    return result
