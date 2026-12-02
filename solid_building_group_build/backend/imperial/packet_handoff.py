"""Project Setup conversion to the existing approved Trace packet contract."""
import copy
import hashlib
import json
import math
from pathlib import Path


def restore_source_architecture(packet, reset_review=False):
    """Undo only the packet handoff before recalculating a single-dwelling guide."""
    handoff=packet.get('approved_trace_handoff') or {}
    if handoff.get('version') != 2:
        return packet
    result=copy.deepcopy(packet)
    archived=result.get('project_setup_alignment_evidence') or []
    areas=result.get('plan_areas') or copy.deepcopy(archived)
    for level in result.get('levels',[]):
        matches=[area for area in archived if area.get('level_id')==level['id']]
        current=[area for area in areas if area.get('level_id')==level['id']]
        if len(matches)!=1 or len(current)!=1 or level.get('coordinates_registration_status')!='locked':
            raise ValueError('The previous source floor frame is missing; repeat alignment was not applied')
        original,area=matches[0],current[0]
        if original.get('plan_page') != level.get('plan_page'):
            raise ValueError('The previous source floor page has changed; repeat alignment was not applied')
        if original.get('underlay_path') != level.get('underlay_path') or not math.isfinite(float(original.get('model_width_mm') or 0)) or float(original.get('model_width_mm') or 0)<=0 or abs(float(original['model_width_mm'])-float(level.get('model_width_mm') or 0))>.001:
            raise ValueError('The previous source floor image or scale has changed; repeat alignment was not applied')
        x,y=float(level['origin_x_mm']),float(level['origin_y_mm'])
        ox,oy=float(original.get('origin_x_mm') or 0),float(original.get('origin_y_mm') or 0)
        angle=math.radians(float(level['rotation_degrees']))
        if not all(math.isfinite(v) for v in (x,y,ox,oy,angle)) or abs(angle/(math.pi/2)-round(angle/(math.pi/2)))>1e-6:
            raise ValueError('The previous floor frame is invalid; repeat alignment was not applied')
        co,si=math.cos(angle),math.sin(angle)
        def source(point):
            dx,dy=float(point[0])-x,float(point[1])-y
            return [ox+co*dx+si*dy,oy-si*dx+co*dy]
        proposal=level.get('external_footprint_proposal') or {}
        if proposal:
            proposal['path_mm']=[source(point) for point in proposal.get('path_mm',[])]
            xs,ys=proposal.get('snap_x_mm',[]),proposal.get('snap_y_mm',[])
            quarter=round(angle/(math.pi/2))%4
            proposal['snap_x_mm']=[source([v,y])[0] for v in xs] if quarter%2==0 else [source([x,v])[0] for v in ys]
            proposal['snap_y_mm']=[source([x,v])[1] for v in ys] if quarter%2==0 else [source([v,y])[1] for v in xs]
            proposal.pop('registration_status',None)
        evidence=level.get('plan_evidence') or {}
        for field,key in [('rooms','centre_mm'),('opening_callouts','anchor_mm'),('door_callouts','anchor_mm'),('external_door_candidates','anchor_mm')]:
            for row in evidence.get(field,[]):
                if len(row.get(key,[]))==2:row[key]=source(row[key])
        level.update(origin_x_mm=ox,origin_y_mm=oy,rotation_degrees=float(original.get('rotation_degrees') or 0))
        level.pop('coordinates_registration_status',None)
        level.pop('rotation_centre_mm',None)
        area.update(origin_x_mm=ox,origin_y_mm=oy)
        if evidence:area['plan_evidence']=copy.deepcopy(evidence)
        if reset_review:
            area['alignment_state']='requires_registration'
            area.pop('site_alignment',None)
    result['plan_areas']=areas
    result['single_plan_alignment_required']=True
    result.pop('approved_trace_handoff',None)
    result.pop('project_setup_alignment_evidence',None)
    result['site_registration']={'status':'review_required','reason':'Review the updated building overlay before survey registration.'}
    return result


def convert(data, output_dir):
    result = copy.deepcopy(data)
    packets = result.get('drawing_packets',{})
    arch,survey = packets.get('architectural') or {},packets.get('survey') or {}
    terrain = survey.get('terrain_evidence') or {}
    matrix = terrain.get('pdf_to_survey_affine')
    if matrix:
        if len(matrix)!=6 or any(not math.isfinite(float(v)) for v in matrix):
            raise ValueError('Invalid source survey calibration')
        source = Path(terrain['overlay_vectors_path'])
        raw = source.read_bytes()
        vectors = json.loads(raw)
        if vectors['source']!=terrain['source_pdf']:
            raise ValueError('Survey vector source does not match its packet')
        width,height = map(float,vectors['page_points'])
        factor = float(terrain['page_width_m'])/width
        if factor<=0:raise ValueError('Survey page calibration is missing')
        a,b,c,d,tx,ty = map(float,matrix)
        def point(p):
            x,y=map(float,p)
            return [(a*x+c*y+tx)/factor,height-(b*x+d*y+ty)/factor]
        converted = copy.deepcopy(vectors)
        converted['segments']=[[point(p) for p in pair] for pair in vectors['segments']]
        converted['coordinate_system']='calibrated_pdf_top_left_points'
        converted['source_vector_sha256']=hashlib.sha256(raw).hexdigest()
        converted['source_pdf_to_survey_affine']=matrix
        converted['recovery_method']='calibrated_raster_vectors_in_approved_overlay_format'
        key=hashlib.sha256(raw+json.dumps([matrix,factor],sort_keys=True).encode()).hexdigest()
        destination=Path(output_dir)/('survey-overlay-'+key[:20]+'.json')
        destination.parent.mkdir(parents=True,exist_ok=True)
        if not destination.exists():destination.write_text(json.dumps(converted,allow_nan=False),encoding='utf-8')
        terrain['source_overlay_vectors_path']=str(source)
        terrain['source_pdf_to_survey_affine']=terrain.pop('pdf_to_survey_affine')
        terrain['overlay_vectors_path']=str(destination)
    if arch.get('plan_area_registration_required') or result.get('project',{}).get('dwelling_mode')=='multi':
        return result
    site=arch.get('site_registration') or {}
    handoff=arch.get('approved_trace_handoff') or {}
    if site.get('method')!='survey_title_polygon_shared_site_frame' or handoff.get('version',0)>=2:
        return result
    areas=arch.get('plan_areas') or arch.get('project_setup_alignment_evidence',[])
    if not areas or any(area.get('alignment_state')!='confirmed' for area in areas):
        raise ValueError('Review the building-to-site overlay before the approved Trace handoff')
    a,b,c,d,tx,ty=map(float,site['site_to_model_affine'])
    if abs(a*d-b*c-1)>1e-6 or abs(math.hypot(a,b)-1)>1e-6 or abs(math.hypot(c,d)-1)>1e-6:
        raise ValueError('The site transform must preserve distance and handedness')
    site_angle=math.atan2(b,a)
    source_areas=copy.deepcopy(areas)
    # The approved tracing tools use model X/Y. Move the site into the building
    # frame at the Project Setup boundary; never rotate the drawing to the site.
    first=next(area for area in areas if area['level_id']==arch['levels'][0]['id'])
    first_alignment=first['site_alignment']
    fx,fy=float(first_alignment['origin_x_mm']),float(first_alignment['origin_y_mm'])
    anchor=[a*fx+c*fy+tx,b*fx+d*fy+ty]
    frame_angle=site_angle+math.radians(float(first_alignment['rotation_degrees']))
    co,si=math.cos(frame_angle),math.sin(frame_angle)
    local_origin=[float(first.get('origin_x_mm') or 0),float(first.get('origin_y_mm') or 0)]
    frame=[co,-si,si,co,local_origin[0]-co*anchor[0]-si*anchor[1],local_origin[1]+si*anchor[0]-co*anchor[1]]
    def building(p):
        x,y=p
        return [frame[0]*x+frame[2]*y+frame[4],frame[1]*x+frame[3]*y+frame[5]]
    for level in arch.get('levels',[]):
        matches=[area for area in areas if area['level_id']==level['id']]
        if len(matches)!=1:raise ValueError('Each single-dwelling floor needs one reviewed plan alignment')
        alignment=matches[0]['site_alignment']
        area=matches[0]
        area_evidence=area.get('plan_evidence')
        if area_evidence and handoff.get('version') != 1:
            # Single-plan area repairs share this source floor's coordinates.
            if area.get('plan_page') != level.get('plan_page'):
                raise ValueError('Repaired plan evidence does not match its source floor page')
            if not area.get('underlay_path') or area['underlay_path'] != level.get('underlay_path'):
                raise ValueError('Repaired plan evidence uses a different source floor frame')
            for key in ('origin_x_mm','origin_y_mm','rotation_degrees','model_width_mm'):
                av,lv=float(area.get(key) or 0),float(level.get(key) or 0)
                if not all(math.isfinite(v) for v in (av,lv)) or abs(av-lv)>.001 or key=='model_width_mm' and min(av,lv)<=0:
                    raise ValueError('Repaired plan evidence uses a different source floor frame')
            level.setdefault('plan_evidence',{}).update(copy.deepcopy(area_evidence))
        x,y=float(alignment['origin_x_mm']),float(alignment['origin_y_mm'])
        origin=[a*x+c*y+tx,b*x+d*y+ty]
        angle=site_angle+math.radians(float(alignment['rotation_degrees']))
        old_origin=[float(matches[0].get('origin_x_mm') or 0),float(matches[0].get('origin_y_mm') or 0)]
        co,si=math.cos(angle),math.sin(angle)
        def world(p):
            if handoff.get('version')==1:
                return building(p)
            x,y=float(p[0])-old_origin[0],float(p[1])-old_origin[1]
            return building([origin[0]+co*x-si*y,origin[1]+si*x+co*y])
        if level.get('coordinates_registration_status')=='locked' and handoff.get('version')!=1:
            raise ValueError('Already registered floor evidence must not be transformed twice')
        new_origin=building(origin)
        new_angle=angle-frame_angle
        if abs(new_angle/(math.pi/2)-round(new_angle/(math.pi/2)))>1e-6:
            raise ValueError('Single-dwelling floors must share the approved orthogonal building axes')
        proposal=level.get('external_footprint_proposal',{})
        if proposal:
            proposal['path_mm']=[world(p) for p in proposal.get('path_mm',[])]
            xs=proposal.pop('source_snap_x_mm',proposal.get('snap_x_mm',[]))
            ys=proposal.pop('source_snap_y_mm',proposal.get('snap_y_mm',[]))
            # Source snap arrays describe the unrotated source floor, even for v1.
            def snap_point(x,y):
                dx,dy=float(x)-old_origin[0],float(y)-old_origin[1]
                return [new_origin[0]+math.cos(new_angle)*dx-math.sin(new_angle)*dy,
                        new_origin[1]+math.sin(new_angle)*dx+math.cos(new_angle)*dy]
            quarter=round(new_angle/(math.pi/2))%4
            proposal['snap_x_mm']=[snap_point(x,old_origin[1])[0] for x in xs] if quarter%2==0 else [snap_point(old_origin[0],y)[0] for y in ys]
            proposal['snap_y_mm']=[snap_point(old_origin[0],y)[1] for y in ys] if quarter%2==0 else [snap_point(x,old_origin[1])[1] for x in xs]
            proposal['registration_status']='locked'
        evidence=level.get('plan_evidence',{})
        for field,key in [('rooms','centre_mm'),('opening_callouts','anchor_mm'),('door_callouts','anchor_mm'),('external_door_candidates','anchor_mm')]:
            for row in evidence.get(field,[]):
                if len(row.get(key,[]))==2:row[key]=world(row[key])
        level.update(origin_x_mm=new_origin[0],origin_y_mm=new_origin[1],rotation_degrees=math.degrees(new_angle),
                     rotation_centre_mm=new_origin,coordinates_registration_status='locked')
        for key in ('unit_id','plan_area_id'):level.pop(key,None)
        target=next((row for row in result.get('levels',[]) if row['id']==level['id']),None)
        if target is not None:
            target.update(origin_x_mm=new_origin[0],origin_y_mm=new_origin[1],underlay_path=level['underlay_path'],model_width_mm=level['model_width_mm'])
    source_affine=copy.deepcopy(site['site_to_model_affine'])
    fa,fb,fc,fd,ftx,fty=frame
    site['site_to_model_affine']=[fa*a+fc*b,fb*a+fd*b,fa*c+fc*d,fb*c+fd*d,*building([tx,ty])]
    a,b,c,d,tx,ty=site['site_to_model_affine']
    site['rotation_degrees']=math.degrees(math.atan2(b,a))
    site['rotation_centre_mm']=[0.0,0.0]
    # Represent R*x+t as R*(x+R^-1*t), the existing packet convention.
    site['site_plan']['origin_x_mm']=a*tx+b*ty
    site['site_plan']['origin_y_mm']=c*tx+d*ty
    arch['project_setup_alignment_evidence']=source_areas
    arch['plan_areas']=[]
    arch.pop('single_plan_alignment_required',None)
    arch['approved_trace_handoff']={'version':2,'source_alignment_method':site['method'],
        'site_to_building_affine_mm':frame,'source_site_to_model_affine':source_affine}
    return result


if __name__=='__main__':
    import sys
    request=json.load(sys.stdin)
    converted=convert(request['data'],request['output_dir'])
    Path(request['result_path']).write_text(json.dumps(converted,allow_nan=False),encoding='utf-8')
