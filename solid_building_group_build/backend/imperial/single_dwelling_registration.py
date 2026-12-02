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
from positioned_dimensions import site_dimension_evidence, attach_document_evidence, site_view_analysis_image
from unit_site_placement import dimension_bounds, structural_samples


def place_reference(area, site, document, parcel=None):
    """Printed endpoint candidates choose translation at the printed scale."""
    source = document.pages[int(area['plan_page'])-1]
    target = document.pages[int(site['page'])-1]
    bounds = dimension_bounds(source, area)
    if parcel and getattr(source,'_sbg_positioned_dimension_items',None) and getattr(target,'_sbg_dimension_view_bounds',None):
        return place_positioned_reference(area,site,document,parcel,bounds)
    ratio = float(area['scale_denominator'])/float(site['scale_denominator'])
    points = structural_samples(area, bounds, source)*ratio
    image = Image.open(site['thumbnail_path']).convert('RGB')
    rgb = np.asarray(image)
    ink = (rgb.max(2)<180) | ((rgb[:,:,2].astype(int)-rgb[:,:,0].astype(int)>35)&(rgb[:,:,0]<200))
    mask = np.asarray(Image.fromarray(ink.astype('uint8')*255).filter(ImageFilter.MaxFilter(3)))>0
    dimensions = site_dimension_evidence(target, site['scale_denominator'])
    ends = np.unique(np.asarray([p for row in dimensions for p in row['endpoints_pdf']]),axis=0)
    if len(ends)<3:
        raise ValueError('The site plan needs identifiable printed setback endpoints.')
    xs = sorted(set(round(v-bound*ratio,3) for v in ends[:,0] for bound in (bounds[0],bounds[2])))
    ys = sorted(set(round(v-bound*ratio,3) for v in ends[:,1] for bound in (bounds[1],bounds[3])))
    walls = Image.open(area['underlay_path']).convert('RGB')
    wall_mask = np.asarray(Image.fromarray((np.asarray(walls).max(2)<85).astype('uint8')*255).filter(ImageFilter.MaxFilter(3)))>0
    crop = area['crop_bbox_points']
    candidates = []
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
            local = (ends-np.array([x,y]))/ratio
            inside = (local[:,0]>=bounds[0]-1)&(local[:,0]<=bounds[2]+1)&(local[:,1]>=bounds[1]-1)&(local[:,1]<=bounds[3]+1)
            ex=np.rint((local[:,0]-crop[0])/(crop[2]-crop[0])*walls.width).astype(int)
            ey=np.rint((local[:,1]-crop[1])/(crop[3]-crop[1])*walls.height).astype(int)
            matched = inside & wall_mask[ey.clip(0,walls.height-1),ex.clip(0,walls.width-1)]
            count,checked=int(matched.sum()),int(inside.sum())
            score=.5*coverage+.5*count/max(1,checked)
            if count>=3 and checked and (np.ptp(ends[matched],axis=0)*float(site['scale_denominator'])*25.4/72>=1000).all():
                candidates.append((score,x,y,coverage,count,checked))
    candidates.sort(reverse=True)
    best = candidates[0] if candidates else None
    if best is None or best[0]<.65:
        raise ValueError('Automatic building placement did not pass the wall and setback checks.')
    factor=float(site['scale_denominator'])*25.4/72
    if any(row[0]>=best[0]-.025 and math.hypot(row[1]-best[1],row[2]-best[2])*factor>100 for row in candidates[1:]):
        raise ValueError('More than one automatic building placement matches the evidence.')
    score,x,y,coverage,count,checked=best
    factor=float(site['scale_denominator'])*25.4/72
    return {'origin_x_mm':(x+crop[0]*ratio)*factor,
        'origin_y_mm':(target.height-y-crop[3]*ratio)*factor,
        'rotation_degrees':0,'site_page':site['page'],'site_width_mm':target.width*factor,
        'method':'automatic_single_drawing_dimensions','source_to_site_pdf':[ratio,0,x,y],
        'outline_support':coverage,'dimension_endpoint_matches':count,'dimension_endpoint_checks':checked}


def place_positioned_reference(area,site,document,parcel,bounds):
    """Use wall axes and interior setback ends, never parcel ends as walls."""
    from positioned_dimensions import raw_segments
    source=document.pages[int(area['plan_page'])-1];target=document.pages[int(site['page'])-1]
    ratio=float(area['scale_denominator'])/float(site['scale_denominator'])
    factor=float(site['scale_denominator'])*25.4/72
    floor_rows=site_dimension_evidence(source,area['scale_denominator'])
    source_x=sorted({round(point[0],3) for row in floor_rows if abs(row['endpoints_pdf'][1][1]-row['endpoints_pdf'][0][1])<.1 for point in row['endpoints_pdf'] if bounds[0]-.1<=point[0]<=bounds[2]+.1})
    source_y=sorted({round(point[1],3) for row in floor_rows if abs(row['endpoints_pdf'][1][0]-row['endpoints_pdf'][0][0])<.1 for point in row['endpoints_pdf'] if bounds[1]-.1<=point[1]<=bounds[3]+.1})
    thumbnail=Image.open(site['thumbnail_path']);pixels_per_point=thumbnail.width/target.width
    x0,y0,x1,y1=[parcel[key]/pixels_per_point for key in ('x0_px','y0_px','x1_px','y1_px')]
    uncertainty=5/pixels_per_point # existing 3-pixel dilation plus 2-pixel search step
    rows=site_dimension_evidence(target,site['scale_denominator'])
    interior_y=[]
    for row in rows:
        p,q=row['endpoints_pdf']
        if abs(p[1]-q[1])<=abs(p[0]-q[0]):continue
        touching=[min(abs(point[1]-y0),abs(point[1]-y1))<=uncertainty for point in (p,q)]
        if sum(touching)==1:interior_y.append((q if touching[0] else p)[1])
    interior_y=sorted(set(round(value,3) for value in interior_y))
    if not interior_y:raise ValueError('No printed setback identifies a wall reference independently of the parcel edge.')
    target_x=sorted({round((a+c)/2,3) for a,b,c,d in raw_segments(target) if abs(d-b)*factor>=1000 and abs(c-a)<.1 and x0+uncertainty<(a+c)/2<x1-uncertainty and min(b,d)<y1 and max(b,d)>y0})
    xs=sorted({round(tx-sx*ratio,3) for tx in target_x for sx in source_x})
    ys=sorted({round(ty-sy*ratio,3) for ty in interior_y for sy in source_y})
    image=target.to_image(resolution=600).original.convert('RGB')
    ink=np.asarray(image).max(2)<85
    thick=Image.fromarray(ink.astype('uint8')*255).filter(ImageFilter.MinFilter(3)).filter(ImageFilter.MaxFilter(3))
    mask=np.asarray(thick)>0
    points=structural_samples(area,bounds,source,resolution=600)*ratio
    tolerance=max(12,(bounds[2]-bounds[0])*float(area['scale_denominator'])*25.4/72*.005)/factor
    candidates=[]
    for x in xs:
        if bounds[0]*ratio+x<=x0+uncertainty or bounds[2]*ratio+x>=x1-uncertainty:continue
        mapped_x=np.asarray(source_x)*ratio+x
        xmatches=sum(bool(np.min(np.abs(np.asarray(target_x)-value))<=tolerance) for value in mapped_x)
        if xmatches<2:continue
        px=np.rint((points[:,0]+x)/target.width*image.width).astype(int)
        if px.min()<0 or px.max()>=image.width:continue
        for y in ys:
            ymin,ymax=bounds[1]*ratio+y,bounds[3]*ratio+y
            # Positive setbacks cannot place the floor at/outside a parcel edge.
            if ymin<=y0+uncertainty or ymax>=y1-uncertainty:continue
            ymatches=sum(bool(np.min(np.abs(np.asarray(source_y)*ratio+y-value))<=tolerance) for value in interior_y)
            if not ymatches:continue
            py=np.rint((points[:,1]+y)/target.height*image.height).astype(int)
            if py.min()<0 or py.max()>=image.height:continue
            coverage=float(mask[py,px].mean())
            if coverage>=.65:candidates.append((coverage,x,y,xmatches,ymatches))
    candidates.sort(reverse=True)
    if not candidates:raise ValueError('The proposed building does not pass independent thick-wall and setback-axis checks.')
    best=candidates[0]
    if any(row[0]>=best[0]-.025 and math.hypot(row[1]-best[1],row[2]-best[2])*factor>100 for row in candidates[1:]):
        raise ValueError('More than one proposed-building wall alignment matches the printed references.')
    coverage,x,y,xmatches,ymatches=best;crop=area['crop_bbox_points']
    return {'origin_x_mm':(x+crop[0]*ratio)*factor,'origin_y_mm':(target.height-y-crop[3]*ratio)*factor,
            'rotation_degrees':0,'site_page':site['page'],'site_width_mm':target.width*factor,
            'method':'automatic_single_positioned_dimensions','source_to_site_pdf':[ratio,0,x,y],
            'outline_support':coverage,'dimension_endpoint_matches':xmatches+ymatches,
            'dimension_endpoint_checks':len(source_x)+len(interior_y),'wall_axis_matches':xmatches,
            'interior_setback_axis_matches':ymatches,'parcel_endpoints_excluded':True}


def shared_floor_offset(reference, other, document):
    """Use wall overlap to select corresponding printed dimension endpoints."""
    import numpy as np
    from PIL import Image, ImageFilter
    from positioned_dimensions import site_dimension_evidence, attach_document_evidence, site_view_analysis_image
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



def confirmed_site_alignment(area,site,document,expected_plan_page=None):
    """An accepted placement is not an instruction to calculate it again."""
    if area.get('alignment_state')!='confirmed':return None
    alignment=area.get('site_alignment') or {}
    try:
        values=[float(alignment[key]) for key in ('origin_x_mm','origin_y_mm','rotation_degrees','site_width_mm')]
        expected=float(document.pages[int(site['page'])-1].width)*float(site['scale_denominator'])*25.4/72
        source_page=int(area['plan_page'])
        valid=(all(math.isfinite(value) for value in values) and values[3]>0
               and alignment.get('method') and alignment.get('site_page')==site['page']
               and area.get('alignment_site_page',site['page'])==site['page']
               and 1<=source_page<=len(document.pages)
               and (expected_plan_page is None or source_page==int(expected_plan_page))
               and abs(values[3]-expected)<=max(1,expected*.0001))
        for key,page_number in [('source_points_pdf',source_page),('target_points_pdf',int(site['page']))]:
            if key not in alignment:continue
            source=document.pages[page_number-1]
            points=alignment[key]
            valid=valid and len(points)==2 and all(len(point)==2 and all(math.isfinite(float(v)) for v in point) and 0<=point[0]<=source.width and 0<=point[1]<=source.height for point in points)
    except (KeyError,ValueError,TypeError,IndexError):valid=False
    if not valid:raise ValueError('The confirmed floor alignment does not match the current source and architectural site frame; it was not replaced.')
    return alignment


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
    level_pages={level['id']:level.get('plan_page') for level in packet.get('levels',[])}
    garage_marks={str(row['mark']) for row in packet.get('door_schedule',[]) if any(word in str(row.get('description','')).upper() for word in ('GARAGE','PANEL','ROLLER'))}
    garage_levels=[level['id'] for level in packet['levels'] if any(str(row.get('schedule_mark')) in garage_marks for row in level.get('plan_evidence',{}).get('door_callouts',[]))]
    reference=next((area for area in areas if area['level_id'] in garage_levels),areas[0])
    with pdfplumber.open(packet['source']['pdf_path']) as document:
        attach_document_evidence(document,packet)
        from site_registration_builder import detect_survey_shape
        width=document.pages[int(site['page'])-1].width*float(site['scale_denominator'])*25.4/72
        analysis_path=site_view_analysis_image(document.pages[int(site['page'])-1],site)
        ink='red'
        if getattr(document.pages[int(site['page'])-1],'_sbg_dimension_view_bounds',None):
            analysis_pixels=np.asarray(Image.open(analysis_path).convert('RGB'))
            red=(analysis_pixels[:,:,0]>150)&(analysis_pixels[:,:,1]<90)&(analysis_pixels[:,:,2]<90)
            if not red.any():ink='dark'
        registration=detect_survey_shape(analysis_path,width,terrain,allow_arbitrary_rotation=True,boundary_ink=ink)
        alignment=confirmed_site_alignment(reference,site,document,level_pages.get(reference.get('level_id')))
        if alignment is None:
            alignment=place_reference(reference,site,document,parcel=registration)
            reference['site_alignment']=alignment
            reference['alignment_state']='confirmed'
            reference.pop('rough_alignment_guide',None)
        for area in areas:
            if area is reference or confirmed_site_alignment(area,site,document,level_pages.get(area.get('level_id'))) is not None:
                continue
            dx,dy=shared_floor_offset(reference,area,document)
            rm=float(reference['scale_denominator'])*25.4/72;om=float(area['scale_denominator'])*25.4/72
            dy=(reference['crop_bbox_points'][3]-reference['crop_bbox_points'][1])*rm-(area['crop_bbox_points'][3]-area['crop_bbox_points'][1])*om-dy
            area['site_alignment']=dict(alignment,origin_x_mm=alignment['origin_x_mm']+dx,
                origin_y_mm=alignment['origin_y_mm']+dy,method='automatic_single_shared_dimensions')
            area['alignment_state']='confirmed'
            area.pop('rough_alignment_guide',None)
    packet['site_registration']={'status':'packet_locked','method':'survey_title_polygon_shared_site_frame',
        'site_plan':registration,'site_to_model_affine':registration['site_to_model_affine'],
        'survey_source':terrain['source_pdf'],'registered_site_page':site['page'],
        'area_residual_m2':terrain.get('registration_checks',{}).get('area_residual_m2')}
    return packet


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
