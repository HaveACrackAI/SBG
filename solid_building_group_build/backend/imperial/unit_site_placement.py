"""Propose fixed-scale unit placement from dimension references and visible walls.

The result always needs an overlay review. Cursor hints choose the vicinity and
quarter turn; they never determine drawing scale or become construction points.
"""
from __future__ import annotations
import math
import numpy as np
from PIL import Image, ImageFilter
from positioned_dimensions import site_dimension_evidence, attach_document_evidence


def dimension_bounds(page, area):
    crop = area['crop_bbox_points']
    dimensions = [d for d in site_dimension_evidence(page, area['scale_denominator'])
                  if crop[0] < d['label_bbox_points'][0] < crop[2]]
    horizontal = [d for d in dimensions if d['endpoints_pdf'][0][1] == d['endpoints_pdf'][1][1]]
    vertical = [d for d in dimensions if d['endpoints_pdf'][0][0] == d['endpoints_pdf'][1][0]]
    if not horizontal or not vertical:
        raise ValueError('The unit needs identifiable overall floor dimensions before placement can be calculated.')
    width = max(horizontal, key=lambda d: d['value_mm'])
    ys = [p[1] for d in vertical for p in d['endpoints_pdf']]
    return [width['endpoints_pdf'][0][0], min(ys), width['endpoints_pdf'][1][0], max(ys)]


def structural_samples(area, bounds, source_page=None, resolution=300):
    # Analysis may need finer native linework than the compact Trace underlay.
    # Keep the saved underlay and all packet coordinates untouched.
    image = (source_page.crop(area['crop_bbox_points']).to_image(resolution=resolution).original.convert('RGB')
             if source_page is not None else Image.open(area['underlay_path']).convert('RGB'))
    dark = np.asarray(image).max(axis=2) < 85
    thick = np.asarray(Image.fromarray((dark * 255).astype('uint8')).filter(ImageFilter.MinFilter(3))) > 0
    crop = area['crop_bbox_points']
    y, x = np.indices(thick.shape)
    px = crop[0] + x / image.width * (crop[2] - crop[0])
    py = crop[1] + y / image.height * (crop[3] - crop[1])
    thick &= (px >= bounds[0]) & (px <= bounds[2]) & (py >= bounds[1]) & (py <= bounds[3])
    edge = np.zeros_like(thick)
    for row in range(image.height):
        columns = np.flatnonzero(thick[row])
        if len(columns) > 5:
            edge[row, columns[[0, -1]]] = True
    for column in range(image.width):
        rows = np.flatnonzero(thick[:, column])
        if len(rows) > 5:
            edge[rows[[0, -1]], column] = True
    y, x = np.nonzero(edge)
    points = np.column_stack((crop[0] + x / image.width * (crop[2] - crop[0]),
                              crop[1] + y / image.height * (crop[3] - crop[1])))
    if len(points) < 100:
        raise ValueError('Too little wall outline was recovered for a placement proposal.')
    return points[::max(1, len(points) // 600)]


def propose_unit(packet, unit_id, document):
    attach_document_evidence(document,packet)
    areas = [a for a in packet['plan_areas'] if a['unit_id'] == unit_id]
    if not areas or not any(a.get('rough_alignment_guide') for a in areas):
        raise ValueError('Confirm the facing guide for this unit first.')
    areas.sort(key=lambda a: not bool(a.get('rough_alignment_guide')))
    site_page = areas[0].get('alignment_site_page')
    site = next(p for p in packet['pages'] if p['role'] == 'site_plan' and
                (site_page is None or p['page'] == site_page))
    target = document.pages[int(site['page']) - 1]
    image = Image.open(site['thumbnail_path']).convert('RGB')
    pixels = np.asarray(image)
    ink = pixels.max(2) < 100
    if packet.get('single_plan_alignment_required'):
        # Site drawings use blue and grey building outlines; black-only misses them.
        ink = (pixels.max(2) < 180) | ((pixels[:,:,2].astype(int)-pixels[:,:,0].astype(int)>35) & (pixels[:,:,0]<200))
    mask = np.asarray(Image.fromarray((ink * 255).astype('uint8')).filter(ImageFilter.MaxFilter(3))) > 0
    ratio = float(areas[0]['scale_denominator']) / float(site['scale_denominator'])
    rows = []
    for area in areas:
        if float(area['scale_denominator']) / float(site['scale_denominator']) != ratio:
            raise ValueError('Unit floors have different printed scales; their shared references need review.')
        bounds = dimension_bounds(document.pages[int(area['plan_page']) - 1], area)
        guide = area.get('rough_alignment_guide')
        crop = area['crop_bbox_points']
        if not guide:
            local = structural_samples(area, bounds)
            local[:, 0] -= bounds[0]
            wall_image = Image.open(area['underlay_path']).convert('RGB')
            wall_mask = np.asarray(Image.fromarray(((np.asarray(wall_image).max(2) < 85) * 255).astype('uint8')).filter(ImageFilter.MaxFilter(3))) > 0
            rows.append((area, bounds, local * ratio, rows[0][3], wall_mask))
            continue
        source = np.asarray(guide['source_points'], dtype=float).copy()
        source[:, 0] = crop[0] + source[:, 0] / guide['source_image_size'][0] * (crop[2] - crop[0])
        source[:, 1] = crop[1] + source[:, 1] / guide['source_image_size'][1] * (crop[3] - crop[1])
        dest = np.asarray(guide['target_points'], dtype=float).copy()
        dest[:, 0] *= target.width / guide['site_image_size'][0]
        dest[:, 1] *= target.height / guide['site_image_size'][1]
        angle = math.atan2(*(dest[1] - dest[0])[::-1]) - math.atan2(*(source[1] - source[0])[::-1])
        turn = round(angle / (math.pi / 2)) % 4
        # The shared dimensional references below apply to co-oriented plans
        # on one sheet. Never silently force a differently arranged sheet.
        if turn != 0:
            raise ValueError('This facing requires rotated dimension-reference registration; no placement has been accepted.')
        local = structural_samples(area, bounds)
        local[:, 0] -= bounds[0]
        hint = (dest - ratio * (source - np.array([bounds[0], 0]))).mean(0)
        wall_image = Image.open(area['underlay_path']).convert('RGB')
        wall_mask = np.asarray(Image.fromarray(((np.asarray(wall_image).max(2) < 85) * 255).astype('uint8')).filter(ImageFilter.MaxFilter(3))) > 0
        rows.append((area, bounds, local * ratio, hint, wall_mask))
    if len({a['plan_page'] for a in areas}) != 1:
        raise ValueError('These floors are on separate sheets; their shared building references need review.')
    dimensions = site_dimension_evidence(target, site['scale_denominator'])
    if not dimensions:
        raise ValueError('No site dimension endpoints were recovered.')
    ends = np.unique(np.asarray([p for d in dimensions for p in d['endpoints_pdf']]), axis=0)
    hint = np.median([r[3] for r in rows], axis=0)
    # Use printed reference coordinates as candidates, rather than accepting
    # the clicked coordinates or trying to infer scale from their separation.
    xs, ys = [], []
    for _, bounds, _, _, _ in rows:
        for x in (0, (bounds[2] - bounds[0]) * ratio):
            xs.extend(v for v in ends[:, 0] - x if abs(v - hint[0]) < 12)
        for y in (bounds[1], bounds[3]):
            ys.extend(v for v in ends[:, 1] - y * ratio if abs(v - hint[1]) < 12)
    xs, ys = sorted(set(round(v, 3) for v in xs)), sorted(set(round(v, 3) for v in ys))
    if not xs or not ys:
        raise ValueError('The site dimensions do not identify nearby unit reference axes.')
    best = None
    for x in xs:
        for y in ys:
            scores = []
            endpoint_matches = np.zeros(len(ends), dtype=bool)
            endpoint_inside = np.zeros(len(ends), dtype=bool)
            for area, bounds, points, _, wall_mask in rows:
                px = np.rint((points[:, 0] + x) / target.width * image.width).astype(int)
                py = np.rint((points[:, 1] + y) / target.height * image.height).astype(int)
                valid = (px >= 0) & (px < image.width) & (py >= 0) & (py < image.height)
                coverage = (mask[py.clip(0, image.height-1), px.clip(0, image.width-1)] & valid).mean()
                scores.append(float(coverage))
                source = (ends - np.array([x, y])) / ratio
                source[:, 0] += bounds[0]
                inside = (source[:, 0] >= bounds[0]-1) & (source[:, 0] <= bounds[2]+1) & (source[:, 1] >= bounds[1]-1) & (source[:, 1] <= bounds[3]+1)
                crop = area['crop_bbox_points']
                ex = np.rint((source[:, 0]-crop[0])/(crop[2]-crop[0])*wall_mask.shape[1]).astype(int)
                ey = np.rint((source[:, 1]-crop[1])/(crop[3]-crop[1])*wall_mask.shape[0]).astype(int)
                endpoint_inside |= inside
                endpoint_matches |= inside & wall_mask[ey.clip(0,wall_mask.shape[0]-1),ex.clip(0,wall_mask.shape[1]-1)]
            # The site sheet often shows the upper roof over the ground walls.
            # Both floors contribute, while the best visible outline leads.
            dimension_support = endpoint_matches.sum() / max(1, endpoint_inside.sum())
            score = (max(scores) * .7 + min(scores) * .3) * .5 + dimension_support * .5
            if best is None or score > best[0]:
                best = (score, x, y, scores, int(endpoint_matches.sum()), int(endpoint_inside.sum()))
    score, x, y, scores, matched, tested = best
    if score < .65 or matched < 3:
        raise ValueError('The dimension-based placement does not have enough visible outline support for review.')
    factor = float(site['scale_denominator']) * 25.4 / 72
    for (area, bounds, _, _, _), coverage in zip(rows, scores):
        crop = area['crop_bbox_points']
        tx = x - ratio * bounds[0]
        area['site_alignment'] = {
            'origin_x_mm': (tx + crop[0] * ratio) * factor,
            'origin_y_mm': (target.height - y - crop[3] * ratio) * factor,
            'rotation_degrees': 0, 'site_page': site['page'],
            'site_width_mm': target.width * factor,
            'method': 'printed_dimensions_with_raster_outline_review',
            'outline_support': round(coverage, 4),
            'dimension_endpoint_matches': matched,
            'dimension_endpoint_checks': tested,
            'source_to_site_pdf': [ratio, 0, tx, y],
            'source_dimension_bounds_pdf': bounds,
            'site_height_mm': target.height * factor,
            'site_mm_per_pdf_point': factor,
            'review_required': True,
        }
        area['alignment_state'] = 'refined_requires_review'
    return packet
