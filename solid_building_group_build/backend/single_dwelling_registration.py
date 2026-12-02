"""Automatic single-building placement; no unit-facing interaction."""
from __future__ import annotations
import copy
import json
import math
import sys
from pathlib import Path
import numpy as np
import pdfplumber
from PIL import Image, ImageFilter
from drawing_packet_builder import site_dimension_evidence
from unit_site_placement import dimension_bounds, structural_samples


def place_reference(area, site, document):
    """Keep a verified original placement; rotations are recovery only."""
    try:
        return _place_reference(area, site, document, (0,))
    except ValueError as original_error:
        try:
            return _place_reference(area, site, document, (1, 2, 3))
        except ValueError as rotation_error:
            raise ValueError(f'Original placement: {original_error} Rotation fallback: {rotation_error}') from rotation_error


def _place_reference(area, site, document, turns):
    """Printed endpoint candidates choose translation at the printed scale."""
    source = document.pages[int(area['plan_page'])-1]
    target = document.pages[int(site['page'])-1]
    bounds = dimension_bounds(source, area)
    ratio = float(area['scale_denominator'])/float(site['scale_denominator'])
    samples = structural_samples(area, bounds)
    corners = np.array([[bounds[0], bounds[1]], [bounds[2], bounds[3]]])
    image = Image.open(site['thumbnail_path']).convert('RGB')
    rgb = np.asarray(image)
    ink = (rgb.max(2)<180) | ((rgb[:,:,2].astype(int)-rgb[:,:,0].astype(int)>35)&(rgb[:,:,0]<200))
    mask = np.asarray(Image.fromarray(ink.astype('uint8')*255).filter(ImageFilter.MaxFilter(3)))>0
    dimensions = site_dimension_evidence(target, site['scale_denominator'])
    ends = np.unique(np.asarray([p for row in dimensions for p in row['endpoints_pdf']]),axis=0)
    if len(ends)<3:
        raise ValueError('The site plan needs identifiable printed setback endpoints.')
    walls = Image.open(area['underlay_path']).convert('RGB')
    wall_mask = np.asarray(Image.fromarray((np.asarray(walls).max(2)<85).astype('uint8')*255).filter(ImageFilter.MaxFilter(3)))>0
    crop = area['crop_bbox_points']
    candidates = []
    # PDF coordinates increase down the sheet.
    rotations = (np.array([[1,0],[0,1]]), np.array([[0,-1],[1,0]]),
                 np.array([[-1,0],[0,-1]]), np.array([[0,1],[-1,0]]))
    for turn in turns:
        rotation = rotations[turn]
        points = samples @ rotation.T * ratio
        rotated_bounds = corners @ rotation.T * ratio
        xs = sorted(set(round(v-bound,3) for v in ends[:,0] for bound in rotated_bounds[:,0]))
        ys = sorted(set(round(v-bound,3) for v in ends[:,1] for bound in rotated_bounds[:,1]))
        for x in xs:
            px = np.rint((points[:,0]+x)/target.width*image.width).astype(int)
            if (px.min()<0 or px.max()>=image.width):
                continue
            for y in ys:
                py = np.rint((points[:,1]+y)/target.height*image.height).astype(int)
                if py.min()<0 or py.max()>=image.height:
                    continue
                coverage = float(mask[py,px].mean())
                if coverage<.65:
                    continue
                local = (ends-np.array([x,y])) @ rotation / ratio
                inside = (local[:,0]>=bounds[0]-1)&(local[:,0]<=bounds[2]+1)&(local[:,1]>=bounds[1]-1)&(local[:,1]<=bounds[3]+1)
                ex=np.rint((local[:,0]-crop[0])/(crop[2]-crop[0])*walls.width).astype(int)
                ey=np.rint((local[:,1]-crop[1])/(crop[3]-crop[1])*walls.height).astype(int)
                matched = inside & wall_mask[ey.clip(0,walls.height-1),ex.clip(0,walls.width-1)]
                count,checked=int(matched.sum()),int(inside.sum())
                score=.5*coverage+.5*count/max(1,checked)
                if count>=3 and checked and (np.ptp(ends[matched],axis=0)*float(site['scale_denominator'])*25.4/72>=1000).all():
                    candidates.append((score,x,y,coverage,count,checked,turn))
    candidates.sort(reverse=True)
    best = candidates[0] if candidates else None
    if best is None or best[0]<.65:
        raise ValueError('Automatic building placement did not pass the wall and setback checks.')
    factor=float(site['scale_denominator'])*25.4/72
    if any(row[0]>=best[0]-.025 and (row[6]!=best[6] or math.hypot(row[1]-best[1],row[2]-best[2])*factor>100) for row in candidates[1:]):
        raise ValueError('More than one automatic building placement matches the evidence.')
    _,x,y,coverage,count,checked,turn=best
    rotation=rotations[turn]
    anchor=np.array([crop[0],crop[3]]) @ rotation.T * ratio + np.array([x,y])
    return {'origin_x_mm':float(anchor[0])*factor,
        'origin_y_mm':(target.height-float(anchor[1]))*factor,
        'rotation_degrees':-90*turn,'site_page':site['page'],'site_width_mm':target.width*factor,
        'method':'automatic_single_drawing_dimensions','source_to_site_pdf':[ratio*int(rotation[0,0]),ratio*int(rotation[1,0]),x,y],
        'outline_support':coverage,'dimension_endpoint_matches':count,'dimension_endpoint_checks':checked}


def shared_floor_offset(reference, other, document):
    """Use wall overlap to select corresponding printed dimension endpoints."""
    import numpy as np
    from PIL import Image, ImageFilter
    from drawing_packet_builder import site_dimension_evidence
    masks = []
    for area in (reference, other):
        page = document.pages[int(area['plan_page']) - 1]
        dimensions = site_dimension_evidence(page, area['scale_denominator'])
        if not dimensions:
            raise ValueError('Shared floor placement needs printed dimension references.')
        # Keep the drawing, excluding schedules and title blocks.
        from unit_site_placement import dimension_bounds
        bounds = dimension_bounds(page, area)
        image = Image.open(area['underlay_path']).convert('RGB')
        pixels = np.asarray(image)
        ink = np.asarray(Image.fromarray(((pixels.max(2) < 85) * 255).astype('uint8')).filter(ImageFilter.MinFilter(3))) > 0
        crop = area['crop_bbox_points']
        x = crop[0] + np.arange(image.width) / image.width * (crop[2] - crop[0])
        y = crop[1] + np.arange(image.height) / image.height * (crop[3] - crop[1])
        ink &= (x[None, :] >= bounds[0]) & (x[None, :] <= bounds[2]) & (y[:, None] >= bounds[1]) & (y[:, None] <= bounds[3])
        mm = float(area['scale_denominator']) * 25.4 / 72
        masks.append(np.asarray(Image.fromarray(ink.astype('uint8') * 255).resize(
            (round((crop[2]-crop[0])*mm/40), round((crop[3]-crop[1])*mm/40)))) > 100)
    a, b = masks
    shape = (a.shape[0]+b.shape[0]-1, a.shape[1]+b.shape[1]-1)
    scores = np.fft.irfft2(np.fft.rfft2(a, shape)*np.fft.rfft2(b[::-1, ::-1], shape), shape)
    iy, ix = np.unravel_index(scores.argmax(), scores.shape)
    peak = float(scores[iy, ix])
    if peak < 0.25*min(a.sum(), b.sum()):
        raise ValueError('The floor plans do not have enough shared wall evidence.')
    alternatives = scores.copy()
    alternatives[max(0,iy-8):iy+9, max(0,ix-8):ix+9] = 0
    if float(alternatives.max()) > peak*0.95:
        raise ValueError('The shared floor alignment is ambiguous.')
    coarse = [(ix-b.shape[1]+1)*40, (iy-b.shape[0]+1)*40]
    dims = [site_dimension_evidence(document.pages[int(area['plan_page'])-1], area['scale_denominator']) for area in (reference, other)]
    offset = []
    for axis in (0, 1):
        choices = []
        for first in dims[0]:
            for second in dims[1]:
                if first['value_mm'] != second['value_mm'] or first['value_mm'] < 1000:
                    continue
                p, q = first['endpoints_pdf'], second['endpoints_pdf']
                if abs(p[1][axis]-p[0][axis]) < 1 or abs(q[1][axis]-q[0][axis]) < 1:
                    continue
                pm, qm = [float(area['scale_denominator'])*25.4/72 for area in (reference, other)]
                values = [p[i][axis]*pm-q[i][axis]*qm for i in (0,1)]
                delta = sum(values)/2
                if abs(values[0]-values[1]) <= 5 and abs(delta-coarse[axis]) <= 60:
                    choices.append(delta)
        if not choices or max(choices)-min(choices) > 10:
            raise ValueError('Shared floor dimension endpoints could not be resolved uniquely.')
        delta = float(np.median(choices))
        # Account for independently cropped plan images.
        ref_crop, other_crop = reference['crop_bbox_points'], other['crop_bbox_points']
        delta += other_crop[axis]*qm-ref_crop[axis]*pm
        offset.append(delta)
    return offset



def register(architectural, survey):
    if architectural.get('dwelling_mode')!='single' or architectural.get('plan_area_registration_required'):
        raise ValueError('This reader is only for single dwellings.')
    packet=copy.deepcopy(architectural)
    terrain=survey.get('terrain_evidence') or {}
    if terrain.get('status')!='packet_locked':
        raise ValueError(terrain.get('reason') or 'The surveyed lot needs verification.')
    sites=[page for page in packet['pages'] if page.get('role')=='site_plan' and page.get('scale_denominator')]
    site=next((page for page in sites if page.get('title','').strip().lower()=='site plan'),None)
    if site is None and len(sites)==1:
        site=sites[0]
    if site is None:
        raise ValueError('The architectural site sheet could not be selected uniquely.')
    from unit_plan_alignment import prepare_single
    prepare_single(packet)
    areas=packet['plan_areas']
    garage_marks={str(row['mark']) for row in packet.get('door_schedule',[]) if any(word in str(row.get('description','')).upper() for word in ('GARAGE','PANEL','ROLLER'))}
    garage_levels=[level['id'] for level in packet['levels'] if any(str(row.get('schedule_mark')) in garage_marks for row in level.get('plan_evidence',{}).get('door_callouts',[]))]
    reference=next((area for area in areas if area['level_id'] in garage_levels),areas[0])
    with pdfplumber.open(packet['source']['pdf_path']) as document:
        width=document.pages[int(site['page'])-1].width*float(site['scale_denominator'])*25.4/72
        reviewed={}
        for area in areas:
            alignment=area.get('site_alignment') or {}
            if area.get('alignment_state')!='confirmed' or alignment.get('method') not in (
                'vector_wall_corner_pair', 'printed_dimensions_with_raster_outline_review', 'manual_scaled_corner_pair'
            ):
                continue
            values=[float(alignment[key]) for key in ('origin_x_mm','origin_y_mm','rotation_degrees','site_width_mm')]
            if not all(math.isfinite(v) for v in values) or alignment.get('site_page')!=site['page'] or abs(values[3]-width)>1:
                raise ValueError('The reviewed building placement does not match the current site sheet.')
            reviewed[area['id']]=alignment
        alignment=reviewed.get(reference['id']) or place_reference(reference,site,document)
        reference['site_alignment']=alignment
        reference['alignment_state']='confirmed'
        reference.pop('rough_alignment_guide',None)
        for area in areas:
            if area is reference or area['id'] in reviewed:
                continue
            try:
                dx,dy=shared_floor_offset(reference,area,document)
            except ValueError:
                # A separately drawn floor can instead prove its placement
                # against the same site's printed endpoints and wall outlines.
                independent=place_reference(area,site,document)
                area['site_alignment']=dict(independent,method='automatic_single_shared_site_dimensions')
                area['alignment_state']='confirmed'
                area.pop('rough_alignment_guide',None)
                continue
            rm=float(reference['scale_denominator'])*25.4/72;om=float(area['scale_denominator'])*25.4/72
            dy=(reference['crop_bbox_points'][3]-reference['crop_bbox_points'][1])*rm-(area['crop_bbox_points'][3]-area['crop_bbox_points'][1])*om-dy
            angle=math.radians(alignment['rotation_degrees'])
            dx,dy=dx*math.cos(angle)-dy*math.sin(angle),dx*math.sin(angle)+dy*math.cos(angle)
            area['site_alignment']=dict(alignment,origin_x_mm=alignment['origin_x_mm']+dx,
                origin_y_mm=alignment['origin_y_mm']+dy,method='automatic_single_shared_dimensions')
            area['alignment_state']='confirmed'
            area.pop('rough_alignment_guide',None)
        from site_registration_builder import detect_survey_shape, site_lot_labels
        labels=site_lot_labels(document.pages[int(site['page'])-1],site,packet['source']['pdf_path'],terrain.get('lot_number'))
        frontage_direction = reviewed_garage_direction(packet, reference, alignment, garage_marks)
        registration=detect_survey_shape(Path(site['thumbnail_path']),width,terrain,allow_arbitrary_rotation=True,lot_labels=labels,require_unique=True,frontage_direction=frontage_direction)
    packet['site_registration']={'status':'packet_locked','method':'survey_title_polygon_shared_site_frame',
        'site_plan':registration,'site_to_model_affine':registration['site_to_model_affine'],
        'survey_source':terrain['source_pdf'],'registered_site_page':site['page'],
        'area_residual_m2':terrain.get('registration_checks',{}).get('area_residual_m2')}
    return packet


def reviewed_garage_direction(packet, reference, alignment, garage_marks):
    if alignment.get('method') != 'manual_scaled_corner_pair':
        return None
    level = next(level for level in packet['levels'] if level['id'] == reference['level_id'])
    footprint = level.get('external_footprint_proposal', {}).get('path_mm') or []
    garages = [
        row for row in level.get('plan_evidence', {}).get('door_callouts', [])
        if str(row.get('schedule_mark')) in garage_marks and len(row.get('anchor_mm') or []) == 2
    ]
    if not footprint or len(garages) != 1 or 'upright' not in garages[0]:
        return None
    garage = garages[0]
    axis = 0 if garage['upright'] is False else 1
    low = min(point[axis] for point in footprint)
    high = max(point[axis] for point in footprint)
    position = garage['anchor_mm'][axis]
    if high <= low or min(abs(position-low), abs(position-high)) > (high-low)*0.15:
        return None
    direction = -1 if position < (low+high)/2 else 1
    angle = math.radians(float(alignment['rotation_degrees']) + axis*90)
    return direction*math.cos(angle), direction*math.sin(angle)


def main():
    architectural,survey,output=map(Path,sys.argv[1:])
    packet=json.loads(architectural.read_text(encoding='utf-8'))
    # Preserve the original successful automatic Ground-floor path first.
    if not packet.get('single_plan_alignment_required') and any('ground' in str(level.get('id','')).lower() for level in packet.get('levels',[])):
        from site_registration_builder import main as original_registration
        try:
            return original_registration()
        except RuntimeError:
            pass
    result=register(packet,json.loads(survey.read_text(encoding='utf-8')))
    output.write_text(json.dumps(result,indent=2),encoding='utf-8')


if __name__=='__main__':
    main()
