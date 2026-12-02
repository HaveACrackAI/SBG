"""Render a reviewed plan crop without changing its printed scale."""
from __future__ import annotations
import json
import math
import re
import sys
import time
from pathlib import Path
import pdfplumber
from drawing_packet_builder import render_page, unit_plan_evidence

def update_crop(packet, area_id, bounds):
    area = next(a for a in packet['plan_areas'] if a['id'] == area_id)
    with pdfplumber.open(packet['source']['pdf_path']) as pdf:
        page = pdf.pages[int(area['plan_page']) - 1]
        width, height = float(page.width), float(page.height)
    source_page = next(p for p in packet['pages'] if p['page'] == area['plan_page'])
    source_page.update(sheet_width_points=width, sheet_height_points=height)
    x0, y0, x1, y1 = map(float, bounds)
    if not all(math.isfinite(v) for v in (x0, y0, x1, y1)) or not (0 <= x0 < x1 <= width and 0 <= y0 < y1 <= height):
        raise ValueError('Draw a crop rectangle within the source sheet.')
    if x1-x0 < 20 or y1-y0 < 20:
        raise ValueError('The crop is too small for a plan area.')
    scale = float(area['scale_denominator'])
    if not math.isfinite(scale) or scale <= 0:
        raise ValueError('Review the plan scale first.')
    directory = Path(packet['packet_path']).parent / 'plan-underlays'
    directory.mkdir(parents=True, exist_ok=True)
    filename = re.sub('[^a-zA-Z0-9_-]', '-', area_id) + '-' + str(time.time_ns()) + '.png'
    image = directory / filename
    render_page(Path(packet['source']['pdf_path']), int(area['plan_page']), image, crop=[x0,y0,x1,y1])
    area.update(crop_bbox_points=[x0,y0,x1,y1], underlay_path=str(image),
                model_width_mm=round((x1-x0)*25.4/72*scale,3),
                crop_state='reviewed', alignment_state='requires_registration')
    with pdfplumber.open(packet['source']['pdf_path']) as pdf:
        area['plan_evidence'] = unit_plan_evidence(pdf.pages[int(area['plan_page'])-1], area,
                                                  packet.get('window_schedule', []), packet.get('door_schedule', []))
    for key in ('site_alignment', 'rotation_degrees', 'rotation_centre_mm'):
        area.pop(key, None)
    return packet

if __name__ == '__main__':
    request = json.load(sys.stdin)
    result = json.dumps(update_crop(request['packet'], request['area_id'], request['bounds']))
    Path(request['result_path']).write_text(result, encoding='utf-8')
    print(result)
