"""Shared AI evidence/report policy; never changes importer geometry or calibration."""
import copy
from pathlib import Path

def capabilities():
    return Path(__file__).with_name('AI_REVIEW_CAPABILITIES.md').read_text(encoding='utf-8')


def unresolved_evidence(packets):
    survey=packets.get('survey') or {};terrain=survey.get('terrain_evidence') or {}
    registration=(packets.get('architectural') or {}).get('site_registration') or {}
    issues=[]
    def add(requirement,reason):issues.append({'requirement':requirement,'reason':reason,'source':'host_packet_checks'})
    pages=survey.get('pages',[])
    checks=terrain.get('registration_checks') or {}
    calibrated=terrain.get('status')=='packet_locked' and bool(checks.get('printed_side_calibration') or terrain.get('parcel_calibration_evidence'))
    scales=[p.get('scale_denominator') for p in pages]+([terrain.get('scale_denominator')] if calibrated else [])
    if pages and not any(isinstance(value,(int,float)) and value>0 for value in scales):
        add('survey_scale','Survey scale/calibration is unresolved; printed evidence must be reread and independently checked.')
    site=survey.get('site_evidence') or {}
    areas=[site.get('printed_area_m2'),terrain.get('printed_area_m2')]
    if calibrated and isinstance(checks.get('area_residual_m2'),(int,float)):areas.append(terrain.get('site_area_m2'))
    if pages and not any(isinstance(value,(int,float)) and value>0 for value in areas):
        add('survey_area','No verified printed parcel area is recorded; a computed polygon area alone does not establish printed evidence.')
    datum=terrain.get('vertical_datum') or (survey.get('source_units') or {}).get('vertical_datum_labels')
    if pages and (not datum or str(datum).lower() in ('unknown','unspecified')):
        add('survey_datum','Survey vertical datum is not identified from source evidence; do not infer it from country or units.')
    if terrain.get('status')!='packet_locked':add('survey_boundary',terrain.get('reason') or 'Survey parcel/terrain has not passed host verification.')
    if registration.get('status')!='packet_locked':add('registration',registration.get('reason') or 'Survey-to-building registration is unresolved; preserve confirmed floor alignments.')
    return issues


def augment_report(report,packets):
    report=copy.deepcopy(report)
    rows=report.setdefault('unresolved',[])
    for issue in unresolved_evidence(packets):
        if not any(isinstance(row,dict) and row.get('requirement')==issue['requirement'] and row.get('source')=='host_packet_checks' for row in rows):rows.append(issue)
    report['host_evidence_checks']=unresolved_evidence(packets)
    if report['host_evidence_checks']:
        report['packet_geometry_ready']=False
        report['summary']=str(report.get('summary','')).rstrip()+' Host evidence still unresolved: '+', '.join(row['requirement'] for row in report['host_evidence_checks'])+'.'
    return report


def add_survey_crops(packets,images,sources,root):
    """Attach bounded source crops around printed metadata, not guessed values."""
    images=list(images);sources=copy.deepcopy(sources);root=Path(root)
    if not sources.get('survey'):return images,sources
    import pdfplumber
    import pypdfium2 as pdfium
    packet=packets.get('survey',{})
    if not packet.get('source',{}).get('pdf_path'):return images,sources
    with pdfplumber.open(packet['source']['pdf_path']) as textdoc, pdfium.PdfDocument(packet['source']['pdf_path']) as doc:
        for row in sources.get('survey',[]):
            number=row['page'];page=textdoc.pages[number-1];w,h=page.width,page.height
            terrain=packet.get('terrain_evidence') or {}
            recovery=(terrain.get('survey_metadata_recovery') or {}) if terrain.get('source_page')==number or len(sources['survey'])==1 else {}
            for bounds,path in zip(recovery.get('regions',[]),recovery.get('crop_paths',[])):
                if Path(path).is_file() and len(bounds)==4 and 0<=bounds[0]<bounds[2]<=w and 0<=bounds[1]<bounds[3]<=h:
                    images.append(str(path));row.setdefault('detail_crops',[]).append({'image_order':len(images),
                        'full_page_normalized_bounds':[bounds[0]/w,bounds[1]/h,bounds[2]/w,bounds[3]/h],
                        'purpose':'host survey metadata reread','dpi':600})
            words=page.extract_words();anchors=[word for word in words if any(term in word['text'].upper() for term in ('SCALE','AREA','DATUM','NAVD','NGVD','AHD'))]
            boxes=[]
            guidance=terrain.get('recovery_guidance') or {}
            requested=guidance.get('regions',[]) if isinstance(guidance,dict) else []
            if len(requested)>4:raise ValueError('At most four targeted survey crop requests are supported')
            import math
            for region in requested:
                if region.get('page')!=number:continue
                box=region.get('bounds_pdf_points')
                if not isinstance(box,list) or len(box)!=4 or any(isinstance(v,bool) or not isinstance(v,(int,float)) or not math.isfinite(v) for v in box):raise ValueError('Source crop bounds must be finite PDF coordinates')
                l,t,r,b=box
                if not(0<=l<r<=w and 0<=t<b<=h) or (r-l)*(b-t)>w*h*.35:raise ValueError('Source crop request is outside page or too broad')
                if (r-l)*(b-t)*(600/72)**2>12_000_000:raise ValueError('Source crop exceeds the 12-million-pixel reread limit; request a smaller printed region')
                boxes.append(box)
            for word in anchors:
                box=[max(0,word['x0']-80),max(0,word['top']-18),min(w,word['x1']+130),min(h,word['bottom']+30)]
                if not any(abs(box[0]-b[0])<15 and abs(box[1]-b[1])<15 for b in boxes):boxes.append(box)
                if len(boxes)==6:break
            # No printed anchor means no invented metadata location. AI can request
            # explicit bounded regions for a subsequent source reread.
            if not boxes:continue
            source=doc[number-1]
            for index,box in enumerate(boxes):
                l,t,r,b=box;bitmap=source.render(scale=600/72,crop=(l,h-b,w-r,t));image=bitmap.to_pil()
                path=root/f'survey-{number}-metadata-{index}.png';image.save(path);image.close();bitmap.close()
                images.append(str(path));row.setdefault('detail_crops',[]).append({'image_order':len(images),'full_page_normalized_bounds':[box[0]/w,box[1]/h,box[2]/w,box[3]/h],'purpose':'printed scale, area or datum reread; no inferred values','dpi':600})
            source.close()
    return images,sources
