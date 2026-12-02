"""Source-page preparation and independent arithmetic for AI geometry proposals."""
import math
import json
from pathlib import Path


def extracted_dimensions(packet):
    import pdfplumber
    from drawing_packet_builder import collect_site_dimensions
    with pdfplumber.open(packet['source']['pdf_path']) as document:
        return collect_site_dimensions(document, packet.get('pages', []))


def refresh_callouts(packet):
    import pdfplumber
    from drawing_packet_builder import plan_evidence, unit_plan_evidence
    with pdfplumber.open(packet['source']['pdf_path']) as document:
        for level in packet.get('levels',[]):
            if not level.get('plan_page'):
                continue
            evidence = plan_evidence(document.pages[int(level['plan_page'])-1],level,
                                     packet.get('window_schedule',[]),packet.get('door_schedule',[]))
            for key in ('opening_callouts','door_callouts'):
                level.setdefault('plan_evidence',{})[key] = evidence[key]
        for area in packet.get('plan_areas',[]):
            evidence = unit_plan_evidence(document.pages[int(area['plan_page'])-1],area,
                                          packet.get('window_schedule',[]),packet.get('door_schedule',[]))
            for key in ('opening_callouts','door_callouts'):
                area.setdefault('plan_evidence',{})[key] = evidence[key]
    return packet


def prepare_sources(packets, selected, root):
    import pdfplumber
    import pypdfium2 as pdfium
    import hashlib
    signature = []
    for kind,packet in packets.items():
        source = Path(packet['source']['pdf_path'])
        ocr = Path(packet.get('packet_path') or source).parent/'ocr-pages-cache.json'
        signature.append([kind,str(source),hashlib.sha256(source.read_bytes()).hexdigest(),
                          [{'page':p['page'],'role':p.get('role')} for p in selected[kind]],
                          hashlib.sha256(ocr.read_bytes()).hexdigest() if ocr.exists() else None])
    key = hashlib.sha256(json.dumps([2,signature],sort_keys=True).encode()).hexdigest()
    cache_file = root.parent/'source-evidence-cache'/f'{key}.json'
    if cache_file.exists():
        cached = json.loads(cache_file.read_text(encoding='utf-8'))
        required = cached['images']+[row['raster_vectors_path'] for rows in cached['sources'].values()
                                     for row in rows if row.get('raster_vectors_path')]
        if all(Path(path).is_file() for path in required):
            return cached['images'],cached['sources']
    images, evidence = [], {}
    for kind, packet in packets.items():
        path = packet['source']['pdf_path']
        document = pdfium.PdfDocument(path)
        try:
            with pdfplumber.open(path) as text_document:
                evidence[kind] = []
                for entry in selected[kind]:
                    number = int(entry['page'])
                    page = document[number - 1]
                    text = text_document.pages[number - 1]
                    bitmap = page.render(scale=3 if kind == 'survey' else 2)
                    image = bitmap.to_pil()
                    target = root / f'{kind}-source-{number}.png'
                    image.save(target)
                    images.append(str(target))
                    row = {'page': number, 'page_points': [text.width, text.height],
                           'image_pixels': list(image.size), 'rotation': text.rotation,
                           'word_columns':['text','x0','top','x1','bottom'],
                           'words': [[word['text'], *[round(word[k],2) for k in ('x0','top','x1','bottom')]]
                                     for word in text.extract_words()],
                           'line_columns':['x0','top','x1','bottom'],
                           'lines': [[round(line[k],2) for k in ('x0','top','x1','bottom')]
                                     for line in text.lines] if kind == 'survey' or entry.get('role') in ('site_plan','floor_plan','roof_plan') else [],
                           'vectors_supplied':kind == 'survey' or entry.get('role') in ('site_plan','floor_plan','roof_plan'),
                           'image_order': len(images)}
                    row['native_line_count'] = len(text.lines)
                    if kind == 'survey' and packet.get('packet_path'):
                        cache_path = Path(packet['packet_path']).parent / 'ocr-pages-cache.json'
                        if cache_path.exists():
                            cache = json.loads(cache_path.read_text(encoding='utf-8'))
                            stat = Path(path).stat()
                            if cache.get('source',{}).get('size')!=stat.st_size or cache.get('source',{}).get('modified_ns')!=stat.st_mtime_ns:
                                raise ValueError('Survey text cache does not match its PDF')
                            positioned = cache.get('items_by_page',[])
                            items = positioned[number-1] if isinstance(positioned,list) and len(positioned)>=number else []
                            row['title_bearing_distance_edges'] = title_edges_from_ocr(items)
                    if row['vectors_supplied'] and (text.lines or text.curves or text.rects):
                        from survey_overlay_vectors import extract_overlay_vectors
                        native = extract_overlay_vectors(text,(0,0,text.width,text.height))
                        row['lines'] = [[round(v,3) for point in segment for v in point]
                                        for segment in native if math.dist(*segment)>=5]
                        row['native_outline_segments'] = len(row['lines'])
                    if kind == 'survey' and not text.lines and not text.curves:
                        from raster_survey_vectors import recover
                        raster = recover(target,[text.width,text.height],root/f'survey-{number}-raster-vectors.json',path,number)
                        row['lines'] = [[round(v,3) for point in segment for v in point]
                                        for segment in raster['segments'] if math.dist(*segment)>=10]
                        row['raster_recovery'] = {'method':raster['method'],
                            'total_segments':len(raster['segments']),'supplied_long_segments':len(row['lines']),
                            'status':'review_required','note':'Detected image strokes; identify parcel and terrain features before use.'}
                        row['raster_vectors_path'] = str(root/f'survey-{number}-raster-vectors.json')
                        row['vectors_supplied'] = bool(row['lines'])
                    # Overlapping quadrants retain readable raster detail at model image limits.
                    if kind == 'survey':
                        width, height = image.size
                        row['detail_crops'] = []
                        for i, bounds in enumerate(((0,0,.55,.55),(.45,0,1,.55),
                                                     (0,.45,.55,1),(.45,.45,1,1))):
                            box = tuple(round(v * (width if n % 2 == 0 else height))
                                        for n, v in enumerate(bounds))
                            crop_path = root / f'{kind}-source-{number}-detail-{i}.png'
                            image.crop(box).save(crop_path)
                            images.append(str(crop_path))
                            row['detail_crops'].append({'image_order':len(images),
                                                        'full_page_normalized_bounds':bounds})
                    evidence[kind].append(row)
                    image.close()
                    bitmap.close()
                    page.close()
        finally:
            document.close()
    cache_file.parent.mkdir(parents=True,exist_ok=True)
    temporary = cache_file.with_suffix('.'+root.name+'.tmp')
    temporary.write_text(json.dumps({'images':images,'sources':evidence}),encoding='utf-8')
    temporary.replace(cache_file)
    return images, evidence


def metric_points(proposal, sources):
    kind, page_number = proposal['packet'], proposal['page']
    page = next(p for p in sources[kind] if p['page'] == page_number)
    width, height = page['page_points']
    points = proposal['vertices_normalized']
    if len(points) < 2 or any(len(p) != 2 or any(type(v) not in (int,float)
            or not math.isfinite(v) or not 0 <= v <= 1 for v in p) for p in points):
        raise ValueError('Geometry points must be finite full-page normalized coordinates')
    calibration = proposal['calibration']
    # Require a labelled dimension, rather than assuming which paper-size scale applies.
    a, b = calibration['endpoints_normalized']
    if any(len(p) != 2 or any(type(v) not in (int,float) or not math.isfinite(v)
            or not 0 <= v <= 1 for v in p) for p in (a,b)):
        raise ValueError('Invalid calibration endpoints')
    length = calibration['length_m']
    if type(length) not in (int,float) or not math.isfinite(length) or length <= 0 or not calibration.get('evidence'):
        raise ValueError('Calibration needs a positive printed length and evidence')
    span = math.hypot((b[0]-a[0])*width, (b[1]-a[1])*height)
    if span <= 0:
        raise ValueError('Calibration endpoints coincide')
    factor = length / span
    return [[x*width*factor, -y*height*factor] for x,y in points], factor


def title_edges_from_ocr(items):
    """Pair positioned title bearings with adjacent printed metre distances."""
    import re
    edges = []
    for item in items:
        token = str(item.get('text','')).strip()
        match = re.match(r'^(\d{1,3})[°º]?(\d{2})[\'′](\d{2})["″°]?(.*)$', token)
        if not match:
            continue
        degrees, minutes, seconds = map(int,match.groups()[:3])
        if degrees >= 360 or minutes >= 60 or seconds >= 60:
            continue
        attached = match.group(4).strip()
        candidates = [item] if re.fullmatch(r'\d+\.\d{3}',attached) else [row for row in items
            if re.fullmatch(r'\d+\.\d{3}',str(row.get('text','')).strip())
            and math.hypot(row['x']-item['x'],row['y']-item['y']) < .015]
        if not candidates:
            continue
        distance_row = min(candidates,key=lambda row:math.hypot(row['x']-item['x'],row['y']-item['y']))
        distance = float(attached if distance_row is item else distance_row['text'])
        edges.append({'bearing_degrees':degrees+minutes/60+seconds/3600,'distance_m':distance,
                      'label_normalized':[item['x'],item['y']],
                      'evidence':{'bearing_text':token,'distance_text':str(distance_row['text'])}})
    return edges


def boundary_traverse(edges, printed_area):
    """Calculate an unadjusted title traverse; never force a survey to close."""
    if len(edges) < 3:
        raise ValueError('Boundary traverse needs at least three source-linked edges')
    points = [[0.0, 0.0]]
    for edge in edges:
        bearing, distance = edge['bearing_degrees'], edge['distance_m']
        if not edge.get('evidence') or any(type(v) not in (int, float) or not math.isfinite(v) for v in (bearing, distance)) or not 0 <= bearing < 360 or distance <= 0:
            raise ValueError('Invalid boundary bearing, distance or source evidence')
        angle = math.radians(bearing)
        points.append([points[-1][0] + distance * math.sin(angle),
                       points[-1][1] + distance * math.cos(angle)])
    area = abs(sum(a[0]*b[1]-b[0]*a[1] for a,b in zip(points, points[1:]+points[:1]))) / 2
    closure = math.dist(points[0], points[-1])
    if type(printed_area) not in (int,float) or not math.isfinite(printed_area) or printed_area <= 0:
        raise ValueError('A positive printed parcel area is required')
    return {'points_m':points[:-1], 'closure_m':closure, 'area_m2':area,
            'printed_area_m2':printed_area,
            'area_residual_m2':abs(area-printed_area),
            'arithmetic_passed':closure <= .02 and abs(area-printed_area) <= 1,
            'status':'review_required', 'source_edges':edges,
            'coordinate_system':'local_east_north_metres',
            'limitations':['Title traverse still requires source-edge association and sheet registration.']}


def recover_title_terrain(shape, raster, items, printed_area, lot_number):
    """Rectify a scanned survey from its title traverse and explicit spot markers."""
    import numpy as np
    import re
    from raster_survey_vectors import refine_ring
    from survey_terrain_extractor import _inside, _area, _hull
    title = boundary_traverse(shape['title_traverse']['source_edges'],printed_area)
    if not title['arithmetic_passed']:
        raise ValueError('The title traverse fails closure or printed-area checks')
    width,height = raster['page_points']
    factor = shape['metres_per_pdf_point']
    local = [(x/factor,-y/factor) for x,y in title['points_m']]
    normals,offsets = [],[]
    for edge,a,b in zip(title['source_edges'],local,local[1:]+local[:1]):
        label = edge.get('label_normalized')
        if not label:
            continue
        length = math.dist(a,b)
        normal = (-(b[1]-a[1])/length,(b[0]-a[0])/length)
        normals.append(normal)
        offsets.append(normal[0]*(label[0]*width-(a[0]+b[0])/2)+normal[1]*(label[1]*height-(a[1]+b[1])/2))
    if len(normals)<3:
        raise ValueError('Positioned title labels are required for scan recovery')
    origin = np.linalg.lstsq(np.array(normals),np.array(offsets),rcond=None)[0]
    target = np.array(title['points_m'])
    candidates = []
    for dx in (-4,0,4):
        for dy in (-4,0,4):
            hints = [[(x+origin[0]+dx)/width,(y+origin[1]+dy)/height] for x,y in local]
            for radius in (4,8,12):
                try:
                    corners = refine_ring(hints,raster['page_points'],raster['segments'],search_distance=radius)
                    source = np.array([[x,y,1] for x,y in corners])
                    fitted = np.linalg.lstsq(source,target,rcond=None)[0]
                    errors = np.linalg.norm(source@fitted-target,axis=1)
                    candidates.append((float(max(errors)),fitted,errors))
                except ValueError:
                    continue
    if not candidates:
        raise ValueError('Printed title labels could not locate supported boundary strokes')
    _,matrix,residuals = min(candidates,key=lambda row:row[0])
    scales = np.linalg.svd(matrix[:2],compute_uv=False)
    if np.linalg.det(matrix[:2])>=0 or scales[0]/scales[-1]>1.02:
        raise ValueError('The survey scan calibration has a reflected or distorted frame')
    # This is scan rectification only. The metric parcel remains the exact title traverse.
    if max(residuals)>.10:
        raise ValueError('The scanned title corners disagree by more than 100 mm: '+str(residuals.tolist()))
    width,height = raster['page_points']
    spots = []
    for row in items:
        text = row.get('text','').strip()
        match = re.fullmatch(r'[×xX]\s*(\d{1,4}\.\d{2})',text)
        if not match or row.get('confidence',0)<.8 or not row.get('box'):
            continue
        box = row['box']
        # Locate the explicit first-character cross, not the centre of its RL label.
        count = len(text.replace(' ',''))
        x = (box[0][0]+box[3][0])/2+(box[1][0]-box[0][0])/(2*count)
        y = (box[0][1]+box[3][1])/2+(box[1][1]-box[0][1])/(2*count)
        image_width = sum(p[0] for p in box)/4/row['x']
        image_height = sum(p[1] for p in box)/4/row['y']
        point = np.array([x/image_width*width,y/image_height*height,1])@matrix
        if _inside(point,title['points_m']):
            spots.append({'x':float(point[0]),'y':float(point[1]),'rl':float(match.group(1)),
                          'method':'explicit_survey_cross_and_rl','source_text':text})
    if len(spots)<3 or _area(_hull([(p['x'],p['y']) for p in spots]))<1:
        raise ValueError('Explicit survey spot markers do not span the selected lot')
    if max(p['rl'] for p in spots)-min(p['rl'] for p in spots)>20:
        raise ValueError('The selected survey spot levels have an inconsistent range')
    return {'status':'packet_locked','schema_version':4,
            'coordinate_system':'survey_sheet_bottom_left_metres',
            'source_pdf':raster['source'],'source_page':raster.get('page',1),
            'lot_number':str(lot_number),'site_area_m2':title['area_m2'],
            'boundary_method':'source_linked_title_bearings_and_distances',
            'title_boundary_candidate':title,
            'lot_boundary_m':[{'x':x,'y':y} for x,y in title['points_m']],
            'spot_levels':spots,'terrain_points':spots,'contour_lines':[],
            'terrain_control_basis':'explicit_cross_markers_and_printed_rls',
            'model_z_zero_rl_m':math.ceil(min(p['rl'] for p in spots)),
            'page_width_m':width*math.hypot(matrix[0,0],matrix[0,1]),
            'overlay_format':'raster_derived_vectors',
            'pdf_to_survey_affine':[float(v) for v in (matrix[0,0],matrix[0,1],matrix[1,0],matrix[1,1],matrix[2,0],matrix[2,1])],
            'registration_checks':{'area_residual_m2':title['area_residual_m2'],
                'title_closure_m':title['closure_m'],'scan_corner_residuals_m':residuals.tolist(),
                'positioned_spot_count':len(spots)}}


def check_geometry(proposals, sources):
    result = {'status':'review_required', 'shapes':{}, 'alignment':None,
              'limitations':['Arithmetic checks do not verify the AI-picked source strokes.']}
    if proposals.get('boundary_traverse'):
        try:
            result['boundary_traverse'] = boundary_traverse(proposals['boundary_traverse'], proposals['printed_area_m2'])
        except (KeyError,TypeError,ValueError) as error:
            result['boundary_traverse'] = {'status':'rejected','reason':str(error)}
    for name, proposal in proposals.get('shapes', {}).items():
        try:
            points, factor = metric_points(proposal, sources)
            area = abs(sum(a[0]*b[1]-b[0]*a[1]
                           for a,b in zip(points, points[1:]+points[:1]))) / 2
            printed = proposal.get('printed_area_m2')
            if printed is not None and (type(printed) not in (int,float) or not math.isfinite(printed) or printed <= 0):
                raise ValueError('Invalid printed area')
            result['shapes'][name] = {'points_m':points, 'metres_per_pdf_point':factor,
                'area_m2':area, 'area_residual_m2':abs(area-printed) if printed else None,
                'source':proposal, 'status':'review_required'}
            if proposal['packet'] == 'survey':
                source = next(p for p in sources['survey'] if p['page']==proposal['page'])
                edges = source.get('title_bearing_distance_edges',[])
                ordered = []
                for a,b in zip(points,points[1:]+points[:1]):
                    bearing = math.degrees(math.atan2(b[0]-a[0],b[1]-a[1])) % 360
                    matches = [edge for edge in edges if abs((edge['bearing_degrees']-bearing+180)%360-180)<3]
                    if len(matches) != 1:
                        break
                    ordered.append(matches[0])
                if len(ordered)==len(points) and len({id(edge) for edge in ordered})==len(ordered):
                    result['shapes'][name]['title_traverse'] = boundary_traverse(ordered,printed)
        except (KeyError,TypeError,ValueError,StopIteration) as error:
            result['shapes'][name] = {'status':'rejected','reason':str(error)}
    matches = proposals.get('alignment_pairs', [])
    if matches:
        try:
            if len(matches) < 3:
                raise ValueError('Alignment needs two fitting pairs and an independent third check')
            source, target = [], []
            for pair in matches:
                if not pair.get('evidence'):
                    raise ValueError('Alignment pair has no source evidence')
                for side, destination in (('source',source),('target',target)):
                    reference = pair[side]
                    destination.append(result['shapes'][reference['shape']]['points_m'][reference['vertex']])
            a,b = source[:2]; c,d = target[:2]
            if min(math.dist(a,b), math.dist(c,d)) < .01:
                raise ValueError('Alignment reference points coincide')
            angle = math.atan2(d[1]-c[1],d[0]-c[0])-math.atan2(b[1]-a[1],b[0]-a[0])
            co,si = math.cos(angle),math.sin(angle)
            tx,ty = c[0]-co*a[0]+si*a[1],c[1]-si*a[0]-co*a[1]
            residuals = [math.hypot(co*x-si*y+tx-u,si*x+co*y+ty-v)
                         for (x,y),(u,v) in zip(source,target)]
            result['alignment'] = {'matrix':[[co,-si,tx],[si,co,ty],[0,0,1]],
                'units':'metres','residuals_m':residuals,
                'status':'review_required','scale_change_allowed':False}
        except (KeyError,TypeError,ValueError,IndexError) as error:
            result['alignment'] = {'status':'rejected','reason':str(error)}
    return result
