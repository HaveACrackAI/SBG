"""Source drawing strokes for review, isolated from model geometry and metric import."""
import json
import math
from pathlib import Path
import subprocess
from collections import Counter
from statistics import median
from types import SimpleNamespace

from .survey_overlay_vectors import extract_overlay_vectors
from .raster_survey_vectors import recover_pdf
from .linework_recognition import classify_stroke, load_reference


RELEVANT_ROLES = frozenset({'floor_plan', 'site_plan', 'survey', 'roof_plan',
                            'slab_plan', 'elevations', 'sections'})


def meaningful_native(segments, width, height):
    """A border or a small title alone does not establish drawing linework.

    This selects an extraction path only. It does not validate walls, boundaries,
    scale, or architectural meaning; every original native stroke is retained.
    """
    interior = [pair for pair in segments if math.dist(*pair) >= 2 and
                .05 * width < sum(p[0] for p in pair) / 2 < .95 * width and
                .05 * height < sum(p[1] for p in pair) / 2 < .95 * height]
    if len(interior) < 3:
        return False
    xs = [point[0] for pair in interior for point in pair]
    ys = [point[1] for pair in interior for point in pair]
    return (max(xs) - min(xs) >= width * .2 and
            max(ys) - min(ys) >= height * .2 and
            sum(math.dist(*pair) for pair in interior) >= math.hypot(width, height) * .25)


def collect_linework(pdf_path, page_number, page, output_dir, role):
    """Persist selected-page evidence in PDF top-left points; never create geometry.

    Returns None for irrelevant sheets. Raster recovery is only attempted when
    native interior drawing support is absent, retaining partial native evidence.
    An unavailable fallback is reported without blocking the document reader.
    """
    if role not in RELEVANT_ROLES:
        return None
    pdf_path, output_dir = Path(pdf_path), Path(output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    width, height = float(page.width), float(page.height)
    segments = extract_overlay_vectors(page, (0, 0, width, height))
    reference=load_reference()
    widths=[obj['linewidth'] for obj in page.lines+page.curves+page.rects
            if obj.get('stroke') and isinstance(obj.get('linewidth'),(int,float)) and obj['linewidth']>0]
    width_reference=median(widths) if widths else None
    objects = []
    visible_objects={'line':[],'curve':[],'rect':[]}
    for kind, entries in (('line', page.lines), ('curve', page.curves), ('rect', page.rects)):
        for obj in entries:
            if obj.get('stroke'):
                style=classify_stroke(obj,width_reference,reference)
                if style['visible']:visible_objects[kind].append(obj)
                objects.append({'kind': kind, **{key: obj.get(key) for key in
                                ('path', 'pts', 'linewidth', 'dash', 'stroke', 'fill',
                                 'stroking_color', 'non_stroking_color','stroking_alpha','stroke_opacity') if key in obj},
                                'recognized_pattern':style['pattern'],'width_class':style['width_class'],
                                'visible':style['visible']})
    recognition={'reference_kind':reference['kind'],'semantic_status':'unclassified_source_strokes',
                 'patterns':dict(Counter(obj['recognized_pattern'] for obj in objects))}
    visible_segments=(segments if sum(map(len,visible_objects.values()))==len(objects) else
                      extract_overlay_vectors(SimpleNamespace(lines=visible_objects['line'],curves=visible_objects['curve'],
                                                              rects=visible_objects['rect']),(0,0,width,height)))
    signature = {'pdf_path': str(pdf_path), 'page': int(page_number)}
    if pdf_path.is_file():
        stat = pdf_path.stat()
        signature.update(size=stat.st_size, modified_ns=stat.st_mtime_ns)
    native = {'source': signature, 'method': 'native_pdf_strokes',
              'coordinate_system': 'pdf_top_left_points', 'page_points': [width, height],
              'segments': segments, 'objects': objects, 'recognition':recognition,'status': 'review_required'}
    native_path = output_dir / f'page-{page_number:02d}.native-linework.json'
    native_path.write_text(json.dumps(native), encoding='utf-8')
    result = {'status': 'review_required', 'source': signature,
              'coordinate_system': 'pdf_top_left_points', 'page_points': [width, height],
              'native_path': str(native_path), 'native_segment_count': len(segments),
              'native_object_count': len(objects), 'method': 'native_pdf_strokes',
              'visible_native_segment_count':len(visible_segments),
              'recognition':recognition,
              'limitations': ['Source strokes include annotations and other features; classify and review before use.']}
    if meaningful_native(visible_segments, width, height):
        return result
    result['fallback_reason'] = 'Native strokes do not establish interior drawing linework.'
    image_path = output_dir / f'page-{page_number:02d}.linework-source.png'
    raster_path = output_dir / f'page-{page_number:02d}.raster-linework.json'
    try:
        raster = recover_pdf(pdf_path, page_number, image_path, raster_path)
        if raster.get('coordinate_system') != 'pdf_top_left_points':
            raise ValueError('Raster line evidence returned an unsupported coordinate system.')
        if list(raster.get('page_points', [])) != [width, height]:
            raise ValueError('Raster line evidence returned different source page dimensions.')
        result.update(method='raster_line_segment_detection', raster_path=str(raster_path),
                      raster_segment_count=len(raster.get('segments', [])),
                      raster_style={'pattern':'unknown','reason':'Image-derived segments do not retain original CAD dash, colour or width attributes.'})
        if not raster.get('segments'):
            result.update(status='evidence_unavailable', reason='No drawing strokes were recovered.')
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
        result.update(status='evidence_unavailable', reason=str(error))
    return result
