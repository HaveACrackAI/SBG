"""Metric packet source-frame restoration before existing registration."""
import copy, math
from packet_handoff import convert


def canonical_registered_packet(packet, survey, output_dir):
    """Return the existing approved trace format at the importer boundary."""
    if packet.get('dwelling_mode') != 'single' or packet.get('plan_area_registration_required'):
        return packet
    if packet.get('site_registration', {}).get('status') != 'packet_locked' or survey.get('terrain_evidence', {}).get('status') != 'packet_locked':
        return packet
    if packet.get('site_registration', {}).get('method') != 'survey_title_polygon_shared_site_frame':
        return packet
    if survey.get('terrain_evidence', {}).get('pdf_to_survey_affine'):
        raise ValueError('Metric survey calibration needs review before the packet handoff')
    data={'project':{'dwelling_mode':'single'}, 'levels':copy.deepcopy(packet.get('levels',[])),
          'drawing_packets':{'architectural':packet,'survey':survey}}
    converted=convert(data,output_dir)
    if converted['drawing_packets']['survey'] != survey:
        raise ValueError('The metric handoff would change survey evidence')
    return converted['drawing_packets']['architectural']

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
