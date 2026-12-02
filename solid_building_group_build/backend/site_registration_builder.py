"""Register every architectural trace sheet to one reviewed survey lot."""

from __future__ import annotations

import json
import math
import re
import sys
from pathlib import Path

import numpy as np
import pdfplumber
from PIL import Image


def _dilated_dark(image_path: Path, red_only: bool = False) -> np.ndarray:
    pixels = np.asarray(Image.open(image_path).convert("RGB"))
    luminance = pixels[:, :, 0] * 0.299 + pixels[:, :, 1] * 0.587 + pixels[:, :, 2] * 0.114
    dark = ((pixels[:,:,0] > 150) & (pixels[:,:,1] < 90) & (pixels[:,:,2] < 90)) if red_only else luminance < 115
    result = dark.copy()
    for dy in range(-3, 4):
        for dx in range(-3, 4):
            result |= np.roll(np.roll(dark, dy, axis=0), dx, axis=1)
    return result


def detect_lot_rectangle(image_path: Path, model_width_mm: float, lot_width_mm: float, lot_depth_mm: float, red_only: bool = False) -> dict:
    dark = _dilated_dark(image_path, red_only)
    height, width = dark.shape
    mm_per_pixel = model_width_mm / width
    span_x = int(round(lot_width_mm / mm_per_pixel))
    span_y = int(round(lot_depth_mm / mm_per_pixel))
    if span_x >= width or span_y >= height:
        raise RuntimeError("The lot dimensions exceed the reviewed drawing sheet.")
    horizontal_prefix = np.pad(np.cumsum(dark, axis=1, dtype=np.int32), ((0, 0), (1, 0)))
    vertical_prefix = np.pad(np.cumsum(dark, axis=0, dtype=np.int32), ((1, 0), (0, 0)))
    x_candidates = np.arange(max(20, int(width * 0.05)), min(width - span_x - 20, int(width * 0.42)) + 1, 2)
    y_candidates = range(max(20, int(height * 0.05)), min(height - span_y - 20, int(height * 0.58)) + 1, 2)
    best = None
    for y0 in y_candidates:
        y1 = y0 + span_y
        x1 = x_candidates + span_x
        top = (horizontal_prefix[y0, x1 + 1] - horizontal_prefix[y0, x_candidates]) / (span_x + 1)
        bottom = (horizontal_prefix[y1, x1 + 1] - horizontal_prefix[y1, x_candidates]) / (span_x + 1)
        left = (vertical_prefix[y1 + 1, x_candidates] - vertical_prefix[y0, x_candidates]) / (span_y + 1)
        right = (vertical_prefix[y1 + 1, x1] - vertical_prefix[y0, x1]) / (span_y + 1)
        scores = top + bottom + left + right
        if red_only:
            scores = np.where(np.minimum.reduce([top,bottom,left,right]) >= 0.55, scores, -1)
        index = int(np.argmax(scores))
        row = (float(scores[index]), int(x_candidates[index]), y0, int(x1[index]), y1)
        if best is None or row[0] > best[0]:
            best = row
    if (best is None or best[0] < 3.0) and not red_only:
        return detect_lot_rectangle(image_path, model_width_mm, lot_width_mm, lot_depth_mm, red_only=True)
    if best is None or best[0] < (2.7 if red_only else 3.0):
        raise RuntimeError("The architectural lot boundary was not recovered uniquely enough for registration.")
    score, x0, y0, x1, y1 = best
    measured_width = (x1 - x0) * mm_per_pixel
    measured_depth = (y1 - y0) * mm_per_pixel
    return {
        "x0_px": x0, "y0_px": y0, "x1_px": x1, "y1_px": y1,
        "score": round(score, 6), "mm_per_pixel": mm_per_pixel,
        "width_residual_mm": round(abs(measured_width - lot_width_mm), 3),
        "depth_residual_mm": round(abs(measured_depth - lot_depth_mm), 3),
        "origin_x_mm": round(-x0 * mm_per_pixel, 3),
        "origin_y_mm": round(-(height - y1) * mm_per_pixel, 3),
        "boundary_ink": "red_dashed" if red_only else "dark",
    }


def _rotate(point: tuple[float, float], angle: float) -> tuple[float, float]:
    cosine, sine = math.cos(angle), math.sin(angle)
    return point[0] * cosine - point[1] * sine, point[0] * sine + point[1] * cosine


def _boundary_angle(image_path):
    pixels = np.asarray(Image.open(image_path).convert('RGB'))
    mask = (pixels[:,:,0]>150)&(pixels[:,:,1]<90)&(pixels[:,:,2]<90)
    y,x = np.nonzero(mask)
    if len(x)<100:
        return None
    points = np.column_stack((x,y))
    rng = np.random.default_rng(0)
    sample = points[rng.choice(len(points),min(5000,len(points)),replace=False)]
    best = None
    for _ in range(600):
        a,b = sample[rng.choice(len(sample),2,replace=False)]
        vector = b-a
        length = np.linalg.norm(vector)
        if length<pixels.shape[1]*.2:
            continue
        unit = vector/length
        offsets = sample-a
        near = np.abs(offsets[:,0]*unit[1]-offsets[:,1]*unit[0])<1.5
        line = sample[near]
        if len(line)<20:
            continue
        span = np.ptp(line@unit)
        score = span*len(line)
        if best is None or score>best[0]:
            best = (score,line)
    if best is None:
        return None
    line = best[1]-best[1].mean(axis=0)
    _,_,axes = np.linalg.svd(line,full_matrices=False)
    dx,dy = axes[0]
    return math.degrees(math.atan2(-dy,dx)) % 180


def site_lot_labels(page, site, pdf_path, lot_number):
    """Find the survey's lot number on the drawing itself, including raster text."""
    if not lot_number:
        return None
    lot = re.compile(rf'(?:LOT\s*)?{re.escape(str(lot_number))}', re.I)
    points = [((w['x0']+w['x1'])/(2*page.width),(w['top']+w['bottom'])/(2*page.height))
              for w in page.extract_words() if lot.fullmatch(w['text'].strip())]
    cache_path=Path(site['thumbnail_path']).parent.parent/'document-text-cache.json'
    if cache_path.is_file():
        from metric_reader.ocr_targets import document_fingerprint
        try:
            cache=json.loads(cache_path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            cache={}
        if cache.get('fingerprint')==document_fingerprint(Path(pdf_path)):
            rows=cache.get('recovered_items',[])
            for word in rows[int(site['page'])-1] if len(rows)>=int(site['page']) else []:
                if lot.fullmatch(word.get('text','').strip()) and word.get('confidence',0)>=.8:
                    x,y=word.get('x'),word.get('y')
                    if isinstance(x,(int,float)) and isinstance(y,(int,float)) and 0<x<1 and 0<y<1:
                        points.append((x,y))
    if not points:
        raise RuntimeError(f'Lot {lot_number} could not be located on the architectural site plan.')
    return points


def detect_survey_shape(image_path: Path, model_width_mm: float, evidence: dict, allow_arbitrary_rotation=False, lot_labels=None, require_unique=False, frontage_direction=None) -> dict:
    """Match the surveyed polygon against dashed red architectural boundaries."""
    boundary = [(float(p['x'])*1000, float(p['y'])*1000) for p in evidence['lot_boundary_m']]
    longest = max(range(len(boundary)), key=lambda i: math.dist(boundary[i],boundary[(i+1)%len(boundary)]))
    a,b = boundary[longest],boundary[(longest+1)%len(boundary)]
    angle = -math.atan2(b[1]-a[1],b[0]-a[0])
    aligned = [_rotate(p,angle) for p in boundary]
    frontage_vector = None
    frontage_index = (evidence.get('street_frontage') or {}).get('boundary_edge_index')
    if frontage_direction is not None and isinstance(frontage_index, int) and 0 <= frontage_index < len(aligned):
        a, b = aligned[frontage_index], aligned[(frontage_index+1)%len(aligned)]
        centre = tuple(sum(p[i] for p in aligned)/len(aligned) for i in range(2))
        frontage_vector = tuple((a[i]+b[i])/2-centre[i] for i in range(2))
    dark = _dilated_dark(image_path,True)
    height,width = dark.shape
    scale = model_width_mm/width
    best = None
    plausible=[]
    observed_angle = _boundary_angle(image_path) if allow_arbitrary_rotation else None
    turns = [0,90,180,270]
    if observed_angle is not None:
        turns.extend([observed_angle,observed_angle+180])
    for turn in turns:
        if frontage_vector is not None:
            facing = _rotate(frontage_vector,math.radians(turn))
            if sum(a*b for a,b in zip(facing,frontage_direction)) <= math.hypot(*facing)*0.7:
                continue
        points = [_rotate(p,math.radians(turn)) for p in aligned]
        min_x,min_y = min(p[0] for p in points),min(p[1] for p in points)
        max_x,max_y = max(p[0] for p in points),max(p[1] for p in points)
        points = [((x-min_x)/scale,(max_y-y)/scale) for x,y in points]
        span_x,span_y = int(round((max_x-min_x)/scale)),int(round((max_y-min_y)/scale))
        if span_x>=width or span_y>=height:
            continue
        xs,ys = np.meshgrid(np.arange(20,width-span_x-20,2),np.arange(20,height-span_y-20,2))
        xs,ys = xs.ravel(),ys.ravel()
        if lot_labels is not None:
            valid=np.zeros(len(xs),dtype=bool)
            for lx,ly in lot_labels:
                px,py=lx*width-xs,ly*height-ys
                inside=np.zeros(len(xs),dtype=bool)
                for (ax,ay),(bx,by) in zip(points,points[1:]+points[:1]):
                    if ay!=by:
                        inside ^= ((ay>py)!=(by>py)) & (px<(bx-ax)*(py-ay)/(by-ay)+ax)
                valid |= inside
            xs,ys=xs[valid],ys[valid]
            if not len(xs):
                continue
        scores=[]
        for start,finish in zip(points,points[1:]+points[:1]):
            n=max(3,int(math.dist(start,finish)/3))
            sx=np.rint(np.linspace(start[0],finish[0],n)).astype(int)
            sy=np.rint(np.linspace(start[1],finish[1],n)).astype(int)
            score=np.zeros(len(xs))
            for dx,dy in zip(sx,sy):
                score+=dark[ys+dy,xs+dx]
            scores.append(score/n)
        values=np.mean(scores,axis=0)
        values=np.where(np.minimum.reduce(scores)>=0.45,values,-1)
        if require_unique or lot_labels is not None:
            plausible.extend((int(xs[i]),int(ys[i]),span_x,span_y) for i in np.flatnonzero(values>=.65))
        if len(values):
            i=int(np.argmax(values))
            if best is None or values[i]>best[0]:
                best=(float(values[i]),int(xs[i]),int(ys[i]),span_x,span_y,turn)
    if best is None or best[0]<0.65:
        if lot_labels is not None:
            return detect_survey_shape(image_path,model_width_mm,evidence,allow_arbitrary_rotation,require_unique=True,frontage_direction=frontage_direction)
        raise RuntimeError('The surveyed polygon did not match the architectural boundary sufficiently for registration.')
    score,x,y,sx,sy,turn=best
    for cx,cy,cw,ch in plausible:
        overlap=max(0,min(x+sx,cx+cw)-max(x,cx))*max(0,min(y+sy,cy+ch)-max(y,cy))
        if overlap<.5*min(sx*sy,cw*ch):
            raise RuntimeError(f"More than one site boundary matches Lot {evidence.get('lot_number') or 'on the survey'}. Verify the correct boundary.")
    rotated = [_rotate(p,math.radians(turn)) for p in aligned]
    offset_x = x*scale - min(p[0] for p in rotated)
    offset_y = (height-y)*scale - max(p[1] for p in rotated)
    radians = -math.radians(turn)
    c,s = math.cos(radians),math.sin(radians)
    min_x,min_y = min(p[0] for p in aligned),min(p[1] for p in aligned)
    affine = [c,s,-s,c,-c*offset_x+s*offset_y-min_x,-s*offset_x-c*offset_y-min_y]
    return {'x0_px':x,'y0_px':y,'x1_px':x+sx,'y1_px':y+sy,'score':round(score*4,6),
            'mm_per_pixel':scale,'origin_x_mm':round(-x*scale,3),'origin_y_mm':round(-(height-y-sy)*scale,3),
            'boundary_method':'survey_polygon_matched_to_red_dashed_boundary','template_rotation_degrees':turn,
            'site_to_model_affine':affine}


def register_single_title_boundary(architectural, survey):
    """Register a full-lot sheet, then carry its frame to the accepted site sheet."""
    boundary = boundary_for_unit_placement(survey,architectural)
    areas = architectural.get('plan_areas',[])
    target_pages = {a.get('site_alignment',{}).get('site_page') or a.get('alignment_site_page') for a in areas}
    target_pages.discard(None)
    if not target_pages:
        candidates = [p for p in architectural['pages'] if p.get('role')=='site_plan' and p.get('scale_denominator')]
        detailed = [p for p in candidates if str(p.get('title','')).strip().lower()=='site plan']
        if len(detailed)==1:target_pages={int(detailed[0]['page'])}
        elif len(candidates)==1:target_pages={int(candidates[0]['page'])}
    if len(target_pages)!=1:
        raise RuntimeError('The building overlays need one identified site sheet.')
    target = int(next(iter(target_pages)))
    dimensions = architectural.get('site_evidence',{}).get('placement_dimensions',[])
    with pdfplumber.open(architectural['source']['pdf_path']) as document:
        pages = sorted((p for p in architectural['pages'] if p.get('role')=='site_plan' and p.get('scale_denominator')),key=lambda p:p['page']!=target)
        errors = []
        for site in pages:
            number = int(site['page'])
            page = document.pages[number-1]
            factor = float(site['scale_denominator'])*25.4/72
            try:
                labels=site_lot_labels(page,site,architectural['source']['pdf_path'],boundary.get('lot_number'))
                registration = detect_survey_shape(Path(site['thumbnail_path']),float(page.width)*factor,boundary,allow_arbitrary_rotation=True,lot_labels=labels,require_unique=True)
                affine = registration['site_to_model_affine']
                if number!=target:
                    target_site = next(p for p in pages if int(p['page'])==target)
                    ratio = float(target_site['scale_denominator'])/float(site['scale_denominator'])
                    references = [[],[]]
                    for left in dimensions:
                        if left.get('source_page')!=target:
                            continue
                        matches = [r for r in dimensions if r.get('source_page')==number and r['value_mm']==left['value_mm']]
                        for right in matches:
                            offsets = [[b[i]-ratio*a[i] for i in (0,1)] for a,b in zip(left['endpoints_pdf'],right['endpoints_pdf'])]
                            # A dimension constrains its measured axis; its offset
                            # dimension-line position on the other axis is arbitrary.
                            start,end = left['endpoints_pdf']
                            axis = 0 if abs(end[0]-start[0])>abs(end[1]-start[1]) else 1
                            if abs(offsets[0][axis]-offsets[1][axis])*factor<=10:
                                references[axis].extend(row[axis] for row in offsets)
                    offsets = []
                    for values in references:
                        if len(values)<2:
                            raise RuntimeError('Both site-sheet axes need matching printed dimensions.')
                        anchor = max(values,key=lambda p:sum(abs(p-q)*factor<=10 for q in values))
                        consistent = [v for v in values if abs(v-anchor)*factor<=10]
                        if len(consistent)<2:
                            raise RuntimeError('The common site-sheet dimensions disagree.')
                        offsets.append(sum(consistent)/len(consistent))
                    ox,oy = offsets
                    dx = ox*factor
                    dy = (float(page.height)-ratio*float(document.pages[target-1].height)-oy)*factor
                    a,b,c,d,tx,ty = affine
                    affine = [a,b,c,d,tx+a*dx+c*dy,ty+b*dx+d*dy]
                return {'status':'packet_locked','method':'survey_title_polygon_shared_site_frame',
                        'site_to_model_affine':affine,'site_plan':registration,
                        'registered_site_page':target,'boundary_source_page':number,
                        'survey_source':boundary['source_pdf'],
                        'area_residual_m2':boundary['area_residual_m2']}
            except RuntimeError as error:
                errors.append(str(error))
    raise RuntimeError('Survey title registration failed: '+'; '.join(errors))


def boundary_for_unit_placement(survey, architectural):
    """Boundary registration does not require a finished terrain surface."""
    from survey_terrain_extractor import _target_boundary, _area
    candidate = survey.get('terrain_evidence',{}).get('title_boundary_candidate')
    if candidate and architectural.get('dwelling_mode')!='multi' and not architectural.get('plan_area_registration_required'):
        from ai_packet_geometry import boundary_traverse
        checked = boundary_traverse(candidate['source_edges'],candidate['printed_area_m2'])
        if not checked['arithmetic_passed']:
            raise RuntimeError('The title boundary fails closure or area checks.')
        return {'lot_boundary_m':[{'x':x,'y':y} for x,y in checked['points_m']],
                'lot_number':str(architectural.get('project_fields',{}).get('lot') or ''),
                'source_pdf':survey['source']['pdf_path'],
                'boundary_method':'source_linked_title_bearings_and_distances',
                'area_residual_m2':checked['area_residual_m2']}
    lot = str(architectural.get('project_fields', {}).get('lot') or '')
    with pdfplumber.open(survey['source']['pdf_path']) as document:
        page = document.pages[0]
        text = page.extract_text() or ''
        cached_items = None
        if not text.strip():
            cache_path = Path(survey.get('packet_path') or sys.argv[2]).parent / 'ocr-pages-cache.json'
            cache = json.loads(cache_path.read_text(encoding='utf-8'))
            source = Path(survey['source']['pdf_path'])
            if cache.get('source',{}).get('size') != source.stat().st_size or cache.get('source',{}).get('modified_ns') != source.stat().st_mtime_ns:
                raise RuntimeError('The survey text cache does not match the current PDF.')
            text = cache['texts'][0]
            cached_items = cache['items_by_page'][0]
        scale_match = re.search(r'1\s*:\s*([0-9]{2,4})(?=\s*A1\b|\b)',text,re.I)
        if not scale_match:
            raise RuntimeError('The survey printed scale needs review.')
        scale = float(scale_match.group(1))
        items = cached_items or [{'text':w['text'],'x':(w['x0']+w['x1'])/2/page.width,
                  'y':(w['top']+w['bottom'])/2/page.height} for w in page.extract_words()]
        area_match = re.search(r'\b([0-9]{3,5}(?:\.[0-9]+)?)\s*m[²2]',text,re.I)
        if not area_match:
            with pdfplumber.open(architectural['source']['pdf_path']) as plans:
                area_match = re.search(r'SITE\s+AREA\s*=\s*([0-9]{3,5}(?:\.[0-9]+)?)',plans.pages[0].extract_text() or '',re.I)
        if not lot or not area_match:
            raise RuntimeError('The survey lot identity and printed area need review.')
        target_area = float(area_match.group(1))
        factor = scale*.0254/72
        boundary,method = _target_boundary(page,items,lot,target_area,factor)
        if len(boundary)<3 or abs(_area(boundary)*factor**2-target_area)>1:
            raise RuntimeError('The surveyed lot boundary and printed area do not agree.')
        return {'lot_boundary_m':[{'x':x*factor,'y':(page.height-y)*factor} for x,y in boundary],
                'lot_number':lot,'source_pdf':survey['source']['pdf_path'],
                'boundary_method':method,'area_residual_m2':abs(_area(boundary)*factor**2-target_area)}


def _segment_distance(point: tuple[float, float], start: tuple[float, float], finish: tuple[float, float]) -> float:
    dx, dy = finish[0] - start[0], finish[1] - start[1]
    denominator = dx * dx + dy * dy
    if denominator <= 1.0e-12:
        return math.dist(point, start)
    ratio = max(0.0, min(1.0, ((point[0] - start[0]) * dx + (point[1] - start[1]) * dy) / denominator))
    closest = start[0] + ratio * dx, start[1] + ratio * dy
    return math.dist(point, closest)


def _survey_frontage_side(evidence: dict) -> str:
    boundary = [(float(row["x"]), float(row["y"])) for row in evidence.get("lot_boundary_m") or []]
    frontage = (evidence.get("street_frontage") or {}).get("point_m") or {}
    if len(boundary) < 3 or "x" not in frontage or "y" not in frontage:
        raise RuntimeError("The survey street frontage evidence is incomplete.")
    longest = max(
        range(len(boundary)),
        key=lambda index: math.dist(boundary[index], boundary[(index + 1) % len(boundary)]),
    )
    start, finish = boundary[longest], boundary[(longest + 1) % len(boundary)]
    angle = -math.atan2(finish[1] - start[1], finish[0] - start[0])
    rotated = [_rotate(point, angle) for point in boundary]
    min_x, max_x = min(point[0] for point in rotated), max(point[0] for point in rotated)
    min_y, max_y = min(point[1] for point in rotated), max(point[1] for point in rotated)
    point = _rotate((float(frontage["x"]), float(frontage["y"])), angle)
    distances = {
        "left": _segment_distance(point, (min_x, min_y), (min_x, max_y)),
        "right": _segment_distance(point, (max_x, min_y), (max_x, max_y)),
        "bottom": _segment_distance(point, (min_x, min_y), (max_x, min_y)),
        "top": _segment_distance(point, (min_x, max_y), (max_x, max_y)),
    }
    return min(distances, key=distances.get)


def _ground_frontage_side(architectural: dict, ground_level: dict, registration: dict, page) -> tuple[str, str]:
    schedules = [
        row for row in architectural.get("door_schedule") or []
        if re.search(r"GARAGE|PANEL|ROLLER", str(row.get("description") or ""), re.I)
    ]
    if not schedules:
        raise RuntimeError("The ground-floor garage door was not recovered from the schedule.")
    garage = max(schedules, key=lambda row: float(row.get("opening_width_mm") or 0.0))
    callout = next(
        (row for row in (ground_level.get("plan_evidence") or {}).get("door_callouts") or []
         if row.get("schedule_mark") == garage.get("mark") and len(row.get("source_bbox") or []) == 4),
        None,
    )
    if callout is None:
        raise RuntimeError("The scheduled garage door was not positioned on the ground plan.")
    image_width, image_height = Image.open(ground_level["underlay_path"]).size
    x0, top, x1, bottom = (float(value) for value in callout["source_bbox"])
    x = ((x0 + x1) / 2.0) / float(page.width) * image_width
    y = ((top + bottom) / 2.0) / float(page.height) * image_height
    if callout.get("upright") is False:
        sides = {"left": abs(x - registration["x0_px"]), "right": abs(x - registration["x1_px"])}
    else:
        sides = {"top": abs(y - registration["y0_px"]), "bottom": abs(y - registration["y1_px"])}
    return min(sides, key=sides.get), str(garage.get("mark") or "")


def _rotation_degrees(source_side: str, target_side: str) -> int:
    vectors = {"right": 0, "top": 90, "left": 180, "bottom": 270}
    return (vectors[target_side] - vectors[source_side]) % 360


def _register_level_evidence(level: dict, registration: dict, rotation_degrees: int, centre: list[float]) -> None:
    """Carry the same sheet transform into every downstream trace anchor."""
    if level.get("coordinates_registration_status") == "locked":
        return
    dx = float(registration["origin_x_mm"]) - float(level.get("origin_x_mm") or 0.0)
    dy = float(registration["origin_y_mm"]) - float(level.get("origin_y_mm") or 0.0)
    angle = math.radians(rotation_degrees)

    def point(values):
        x, y = float(values[0]) + dx, float(values[1]) + dy
        local = _rotate((x - centre[0], y - centre[1]), angle)
        return [round(local[0] + centre[0], 3), round(local[1] + centre[1], 3)]

    proposal = level.get("external_footprint_proposal") or {}
    if proposal:
        proposal["path_mm"] = [point(value) for value in proposal.get("path_mm") or []]
        old_x = [float(value) + dx for value in proposal.get("snap_x_mm") or []]
        old_y = [float(value) + dy for value in proposal.get("snap_y_mm") or []]
        if rotation_degrees % 180 == 0:
            proposal["snap_x_mm"] = sorted({point((value, centre[1]))[0] for value in old_x})
            proposal["snap_y_mm"] = sorted({point((centre[0], value))[1] for value in old_y})
        else:
            proposal["snap_x_mm"] = sorted({point((centre[0], value))[0] for value in old_y})
            proposal["snap_y_mm"] = sorted({point((value, centre[1]))[1] for value in old_x})
        proposal["registration_status"] = "locked"
    evidence = level.get("plan_evidence") or {}
    for room in evidence.get("rooms") or []:
        if len(room.get("centre_mm") or []) == 2:
            room["centre_mm"] = point(room["centre_mm"])
    for key in ("opening_callouts", "door_callouts", "external_door_candidates"):
        for item in evidence.get(key) or []:
            if len(item.get("anchor_mm") or []) == 2:
                item["anchor_mm"] = point(item["anchor_mm"])
    level["coordinates_registration_status"] = "locked"


def main() -> int:
    if len(sys.argv) != 4:
        raise SystemExit("usage: site_registration_builder.py ARCH_PACKET.json SURVEY_PACKET.json OUTPUT.json")
    architectural_path = Path(sys.argv[1]).resolve()
    survey_path = Path(sys.argv[2]).resolve()
    output_path = Path(sys.argv[3]).resolve()
    architectural = json.loads(architectural_path.read_text(encoding="utf-8"))
    survey = json.loads(survey_path.read_text(encoding="utf-8"))
    evidence = survey.get("terrain_evidence") or {}
    if architectural.get('single_plan_alignment_required') and evidence.get('title_boundary_candidate'):
        architectural['site_registration'] = register_single_title_boundary(architectural,survey)
        output_path.write_text(json.dumps(architectural,indent=2),encoding='utf-8')
        print(json.dumps({'packet_path':str(output_path),'registered_site_frame':True}))
        return 0
    if architectural.get('plan_area_registration_required'):
        boundary = boundary_for_unit_placement(survey, architectural)
        site = next(p for p in architectural['pages'] if p['role']=='site_plan')
        with pdfplumber.open(architectural['source']['pdf_path']) as document:
            width = document.pages[int(site['page'])-1].width * float(site['scale_denominator']) * 25.4/72
        registration = detect_survey_shape(Path(site['thumbnail_path']),width,boundary)
        architectural['site_registration'] = {'status':'packet_locked',
            'method':'survey_polygon_shared_unit_frame','site_plan':registration,
            'site_to_model_affine':registration['site_to_model_affine'],
            'survey_source':boundary['source_pdf'],'area_residual_m2':boundary['area_residual_m2'],
            'unit_alignment_review_required':True}
        output_path.write_text(json.dumps(architectural,indent=2),encoding='utf-8')
        print(json.dumps({'packet_path':str(output_path),'registered_site_frame':True}))
        return 0
    if evidence.get("status") != "packet_locked":
        raise RuntimeError("The survey lot is not locked for site registration.")
    dimensions = sorted(float(value) * 1000 for value in evidence.get("lot_dimensions_m") or [])
    if len(dimensions) != 2:
        raise RuntimeError("The reviewed survey lot dimensions are missing.")
    lot_depth_mm, lot_width_mm = dimensions
    lot_number = str(evidence.get("lot_number") or "")

    source_pdf = Path(architectural["source"]["pdf_path"])
    site_page = next((page for page in architectural.get("pages", []) if page.get("role") == "site_plan"), None)
    if not site_page:
        raise RuntimeError("The architectural site plan is missing.")
    with pdfplumber.open(str(source_pdf)) as document:
        page = document.pages[int(site_page["page"]) - 1]
        site_text = page.extract_text() or ""
        if lot_number and lot_number not in re.sub(r"\s+", "", site_text):
            raise RuntimeError(f"The architectural site plan does not identify Lot {lot_number}.")
        sheet_width_mm = float(page.width) * 25.4 / 72.0
    site_scale = float(site_page.get("scale_denominator") or 0)
    if site_scale <= 0:
        raise RuntimeError("The architectural site plan scale is missing.")
    site_registration = detect_lot_rectangle(
        Path(site_page["thumbnail_path"]), sheet_width_mm * site_scale, lot_width_mm, lot_depth_mm,
    )

    if architectural.get('plan_area_registration_required'):
        # Unit crops are matched visually to this one site frame. Register
        # the site frame once; do not search for a whole lot in every crop.
        street = re.sub(r'^\d+\s+', '', str(architectural.get('project_fields', {}).get('street_address') or ''))
        with pdfplumber.open(str(source_pdf)) as document:
            source_page = document.pages[int(site_page['page'])-1]
            labels = source_page.search(re.escape(street), case=False) if street else []
            image_width, image_height = Image.open(site_page['thumbnail_path']).size
            candidates = []
            for label in labels:
                x = (label['x0']+label['x1'])/2/source_page.width*image_width
                y = (label['top']+label['bottom'])/2/source_page.height*image_height
                x0,y0,x1,y1 = (site_registration[k] for k in ('x0_px','y0_px','x1_px','y1_px'))
                sides = {'left':_segment_distance((x,y),(x0,y0),(x0,y1)),
                         'right':_segment_distance((x,y),(x1,y0),(x1,y1)),
                         'top':_segment_distance((x,y),(x0,y0),(x1,y0)),
                         'bottom':_segment_distance((x,y),(x0,y1),(x1,y1))}
                side = min(sides, key=sides.get)
                candidates.append((sides[side],side))
        if not candidates:
            raise RuntimeError('The site-plan street label needs review before unit alignment can be registered.')
        candidates.sort()
        source_side = candidates[0][1]
        target_side = _survey_frontage_side(evidence)
        rotation = _rotation_degrees(source_side,target_side)
        architectural['site_registration'] = {'status':'packet_locked',
            'method':'unit_crops_share_registered_site_frame','site_plan':site_registration,
            'rotation_degrees':rotation,'rotation_centre_mm':[lot_width_mm/2,lot_depth_mm/2],
            'survey_frontage_side':target_side,'site_plan_frontage_side':source_side,
            'survey_source':evidence.get('source_pdf'),'unit_alignment_review_required':True}
        output_path.write_text(json.dumps(architectural,indent=2),encoding='utf-8')
        print(json.dumps({'packet_path':str(output_path),'registered_site_frame':True}))
        return

    levels = architectural.get("levels") or []
    ground_level = next((level for level in levels if "ground" in str(level.get("id") or "").lower()), None)
    if ground_level is None:
        raise RuntimeError("The ground-floor trace plan is missing.")
    level_checks = []
    registrations = {}
    for level in levels:
        try:
            registration = detect_lot_rectangle(Path(level['underlay_path']),float(level['model_width_mm']),lot_width_mm,lot_depth_mm)
        except RuntimeError:
            registration = detect_survey_shape(Path(level['underlay_path']),float(level['model_width_mm']),evidence)
        registrations[str(level.get('id'))] = registration
    with pdfplumber.open(str(source_pdf)) as document:
        ground_page = document.pages[int(ground_level["plan_page"]) - 1]
        plan_frontage_side, garage_mark = _ground_frontage_side(
            architectural, ground_level, registrations[str(ground_level.get("id"))], ground_page,
        )
    survey_frontage_side = _survey_frontage_side(evidence)
    rotation_degrees = _rotation_degrees(plan_frontage_side, survey_frontage_side)
    rotation_centre_mm = [round(lot_width_mm / 2.0, 3), round(lot_depth_mm / 2.0, 3)]

    for level in levels:
        registration = registrations[str(level.get("id"))]
        _register_level_evidence(level, registration, rotation_degrees, rotation_centre_mm)
        level["origin_x_mm"] = registration["origin_x_mm"]
        level["origin_y_mm"] = registration["origin_y_mm"]
        level["rotation_degrees"] = rotation_degrees
        level["rotation_centre_mm"] = rotation_centre_mm
        level["registration"] = {
            "method": "shared_survey_lot_boundary",
            "review_state": "locked",
            "rotation_degrees": rotation_degrees,
            "rotation_centre_mm": rotation_centre_mm,
            **registration,
        }
        level_checks.append({"level_id": level.get("id"), **registration})

    architectural["site_registration"] = {
        "status": "packet_locked",
        "method": "one_shared_survey_lot_transform",
        "lot_number": lot_number,
        "survey_source": evidence.get("source_pdf"),
        "survey_boundary_method": evidence.get("boundary_method"),
        "lot_width_mm": lot_width_mm,
        "lot_depth_mm": lot_depth_mm,
        "rotation_degrees": rotation_degrees,
        "rotation_centre_mm": rotation_centre_mm,
        "survey_frontage_side": survey_frontage_side,
        "ground_plan_frontage_side": plan_frontage_side,
        "garage_door_mark": garage_mark,
        "site_plan": site_registration,
        "levels": level_checks,
        "checks": {
            "survey_area_residual_m2": evidence.get("registration_checks", {}).get("area_residual_m2"),
            "site_plan_boundary_score": site_registration["score"],
            "registered_level_count": len(level_checks),
            "independent_nudges": 0,
            "shared_rotation_count": 1,
        },
    }
    architectural_path.write_text(json.dumps(architectural, indent=2), encoding="utf-8")
    output_path.write_text(json.dumps(architectural, indent=2), encoding="utf-8")
    print(output_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
