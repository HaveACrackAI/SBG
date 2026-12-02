"""Extract one surveyed lot and its own terrain controls, fail-closed."""

from __future__ import annotations

import json
import math
from survey_overlay_vectors import extract_overlay_vectors
import re
from pathlib import Path

import pdfplumber
from source_measurements import length_mm, scale_ratio, source_unit_note, source_metadata, FACTORS_MM, AREA_PATTERN, area_m2 as source_area_m2


def _local_level_outliers(spots, metres_per_point):
    """Exclude only isolated extreme readings supported by five nearby levels."""
    accepted, excluded = [], []
    for index, (level, point) in enumerate(spots):
        neighbours = sorted(
            (math.dist(point, other_point) * metres_per_point, other_level)
            for other_index, (other_level, other_point) in enumerate(spots)
            if other_index != index
        )[:5]
        if len(neighbours) == 5:
            levels = [value for _, value in neighbours]
            # Conservative: coherent neighbours, >10 m discrepancy and >2:1 slope.
            gap = max(min(levels) - level, level - max(levels))
            if max(levels) - min(levels) <= 5 and gap > max(10, 2 * neighbours[-1][0]):
                excluded.append((level, point))
                continue
        accepted.append((level, point))
    return accepted, excluded


def _area(points):
    return abs(sum(points[i][0] * points[(i + 1) % len(points)][1] - points[(i + 1) % len(points)][0] * points[i][1] for i in range(len(points))) / 2)


def _hull(points):
    unique = sorted(set((round(x, 4), round(y, 4)) for x, y in points))
    if len(unique) < 3:
        return []
    def cross(origin, left, right):
        return (left[0] - origin[0]) * (right[1] - origin[1]) - (left[1] - origin[1]) * (right[0] - origin[0])
    lower = []
    for point in unique:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], point) <= 0:
            lower.pop()
        lower.append(point)
    upper = []
    for point in reversed(unique):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], point) <= 0:
            upper.pop()
        upper.append(point)
    return lower[:-1] + upper[:-1]


def _inside(point, polygon):
    x, y = point
    result = False
    previous = len(polygon) - 1
    for current in range(len(polygon)):
        xi, yi = polygon[current]
        xj, yj = polygon[previous]
        if (yi > y) != (yj > y) and x < (xj - xi) * (y - yi) / ((yj - yi) or 1.0e-12) + xi:
            result = not result
        previous = current
    return result


def _word_point(item, width, height):
    # RapidOCR stores normalized image coordinates from the top-left, matching
    # pdfplumber curve ``pts``. Do not mix those with pdfplumber's separate
    # bottom-origin ``y0``/``y1`` convenience fields.
    return float(item.get("x", -1)) * width, float(item.get("y", -1)) * height


def _edge_lengths(polygon):
    return [math.dist(polygon[index], polygon[(index + 1) % len(polygon)]) for index in range(len(polygon))]


def _point_segment_distance(point, start, finish):
    dx, dy = finish[0] - start[0], finish[1] - start[1]
    denominator = dx * dx + dy * dy
    if denominator <= 1.0e-12:
        return math.dist(point, start)
    ratio = max(0.0, min(1.0, ((point[0] - start[0]) * dx + (point[1] - start[1]) * dy) / denominator))
    closest = start[0] + ratio * dx, start[1] + ratio * dy
    return math.dist(point, closest)


def _street_frontage(items, width, height, boundary, metres_per_point):
    """Return the surveyed street point and its nearest lot edge.

    Survey OCR often drops the first letter of a rotated road name, so accept
    the stable suffixes as well as complete road-type words. The closest match
    to the verified lot wins, which excludes title-block addresses.
    """
    road_word = re.compile(r"(?:STREET|TREET|ROAD|PARADE|CRESCENT|CRES|AVENUE|LANE|DRIVE)", re.I)
    candidates = []
    items = list(items)
    # Overlapping OCR tiles can split a road-type label (PARA / RADE).
    # Join only recognised words whose positioned boxes touch or overlap.
    for left in list(items):
        a = str(left.get("text", "")).strip().upper()
        if not 3 <= len(a) <= 8 or not left.get("box"):
            continue
        for right in list(items):
            b = str(right.get("text", "")).strip().upper()
            if left is right or not 3 <= len(b) <= 8 or not right.get("box"):
                continue
            joined = [a + b[n:] for n in range(1, min(len(a), len(b))) if a.endswith(b[:n])]
            word = next((v for v in joined if re.fullmatch(road_word, v)), None)
            source_width = sum(p[0] for p in left["box"]) / len(left["box"]) / max(left["x"], 1e-9)
            if word and min(math.dist(p, q) for p in left["box"] for q in right["box"]) * width / source_width < 30:
                items.append({"text": word, "confidence": min(left.get("confidence",0),right.get("confidence",0)), "x": (left["x"]+right["x"])/2, "y": (left["y"]+right["y"])/2})
    for item in items:
        text = str(item.get("text", "")).strip()
        if not road_word.search(text) or float(item.get("confidence") or 0.0) < 0.80:
            continue
        point = _word_point(item, width, height)
        distances = [
            _point_segment_distance(point, boundary[index], boundary[(index + 1) % len(boundary)])
            for index in range(len(boundary))
        ]
        edge_index = min(range(len(distances)), key=distances.__getitem__)
        candidates.append((distances[edge_index], edge_index, point, text))
    if not candidates:
        return None
    distance, edge_index, point, text = min(candidates, key=lambda row: row[0])
    # A road label should be near the lot, not in a distant notes/title area.
    if distance * metres_per_point > 12.0:
        return None
    return {
        "text": text,
        "boundary_edge_index": edge_index,
        "point_m": {
            "x": point[0] * metres_per_point,
            "y": (height - point[1]) * metres_per_point,
        },
        "distance_to_boundary_m": round(distance * metres_per_point, 3),
        "method": "nearest_survey_road_label_to_verified_lot",
    }


def _segment_intersection(left_start, left_end, right_start, right_end):
    x1, y1 = left_start
    x2, y2 = left_end
    x3, y3 = right_start
    x4, y4 = right_end
    denominator = (x1 - x2) * (y3 - y4) - (y1 - y2) * (x3 - x4)
    if abs(denominator) < 1.0e-9:
        return None
    t = ((x1 - x3) * (y3 - y4) - (y1 - y3) * (x3 - x4)) / denominator
    u = -((x1 - x2) * (y1 - y3) - (y1 - y2) * (x1 - x3)) / denominator
    if -1.0e-9 <= t <= 1.0 + 1.0e-9 and -1.0e-9 <= u <= 1.0 + 1.0e-9:
        return x1 + t * (x2 - x1), y1 + t * (y2 - y1)
    return None


def _clip_polyline(points, polygon):
    clipped = []
    for start, finish in zip(points, points[1:]):
        candidates = []
        if _inside(start, polygon):
            candidates.append((0.0, start))
        for index, edge_start in enumerate(polygon):
            edge_finish = polygon[(index + 1) % len(polygon)]
            hit = _segment_intersection(start, finish, edge_start, edge_finish)
            if hit is not None:
                length = math.dist(start, finish)
                candidates.append((math.dist(start, hit) / (length or 1.0), hit))
        if _inside(finish, polygon):
            candidates.append((1.0, finish))
        for _position, point in sorted(candidates):
            if not clipped or math.dist(clipped[-1], point) > 1.0e-6:
                clipped.append(point)
    return clipped


def _sample_polyline(points, maximum_step):
    if len(points) < 2:
        return points
    sampled = [points[0]]
    for start, finish in zip(points, points[1:]):
        length = math.dist(start, finish)
        steps = max(1, int(math.ceil(length / maximum_step)))
        for step in range(1, steps + 1):
            ratio = step / steps
            sampled.append((start[0] + (finish[0] - start[0]) * ratio, start[1] + (finish[1] - start[1]) * ratio))
    return sampled


def _curve_length(points):
    return sum(math.dist(points[index], points[index + 1]) for index in range(len(points) - 1))


def _contour_label_rows(items, width, height, source_unit=None):
    rows = []
    for item in items:
        token = str(item.get("text", "")).strip().replace(",", "")
        match = re.fullmatch(r"([0-9]{1,5})(?:\.([05]))?" if source_unit else r"([0-9]{2})(?:\.([05]))?", token)
        if not match:
            explicit = _source_spot_level(token, source_unit) if re.search(r"(?:ft|feet|foot|mm|cm|m|['\"])$", token, re.I) else None
            if explicit is not None:
                rows.append((explicit, _word_point(item, width, height)))
            continue
        value = float(match.group(1)) + (0.5 if match.group(2) == "5" else 0.0)
        if source_unit:
            value = length_mm(str(value), source_unit) / 1000
        if source_unit or 40 <= value <= 100:
            rows.append((value, _word_point(item, width, height)))
    return rows


def _contour_lines(page, items, boundary, metres_per_point, source_unit=None):
    labels = _contour_label_rows(items, float(page.width), float(page.height), source_unit)
    candidates = []
    for index, curve in enumerate(page.curves):
        points = [(float(x), float(y)) for x, y in (curve.get("pts") or [])]
        if len(points) < 8 or _curve_length(points) < 200:
            continue
        if float(curve.get("linewidth") or 0) > 1.0 or curve.get("stroking_color") not in (0, 0.0, None):
            continue
        clipped = _clip_polyline(points, boundary)
        if len(clipped) < 2 or _curve_length(clipped) < 5:
            continue
        distances = [
            (min(math.dist(label_point, point) for point in points), value, label_point)
            for value, label_point in labels
        ]
        if not distances:
            continue
        distance, value, label_point = min(distances)
        if distance > 15:
            continue
        candidates.append({
            "curve_index": index,
            "rl": value,
            "label_point": label_point,
            "points": _sample_polyline(clipped, 1.0 / metres_per_point),
        })
    unique = {}
    for row in candidates:
        previous = unique.get(row["rl"])
        if previous is None or _curve_length(row["points"]) > _curve_length(previous["points"]):
            unique[row["rl"]] = row
    return [unique[value] for value in sorted(unique)]


def _adjacent_rectangles(rectangle, short_length):
    lengths = _edge_lengths(rectangle)
    longest = max(lengths)
    candidates = []
    for index, length in enumerate(lengths):
        if abs(length - longest) > longest * 0.02:
            continue
        start = rectangle[index]
        finish = rectangle[(index + 1) % len(rectangle)]
        dx, dy = (finish[0] - start[0]) / length, (finish[1] - start[1]) / length
        for sign in (-1.0, 1.0):
            offset = (-dy * short_length * sign, dx * short_length * sign)
            candidates.append([start, finish, (finish[0] + offset[0], finish[1] + offset[1]), (start[0] + offset[0], start[1] + offset[1])])
    return candidates


def _number(text, decimal_places):
    match = re.search(rf"(?<![0-9])([0-9]{{2}}\.[0-9]{{{decimal_places}}})(?![0-9])", text.replace(",", ""))
    return float(match.group(1)) if match else None


def _source_spot_level(token, source_unit=None):
    """Explicit suffixes win; legacy unannotated RLs retain metre semantics."""
    value = str(token).strip().strip('()')
    value = re.sub(r'^[x×]\s*(?=[+-]?\d)', '', value, flags=re.I)
    value = re.sub(r'\s*(?:FS|FL|TC|FG|EG)\s*$', '', value, flags=re.I).strip(' -')
    try:
        if re.search(r"(?:ft|feet|foot|mm|cm|m|['\"])$", value, re.I):
            return length_mm(value, source_unit) / 1000
        if source_unit:
            return length_mm(value, source_unit) / 1000 if re.fullmatch(r"[+-]?\d+\.\d{1,3}", value) else None
    except (ValueError, ZeroDivisionError):
        return None
    legacy = _number(value, 2)
    return legacy if legacy is not None and 0 <= legacy <= 100 else None


def _title_bearing(text):
    match = re.search(r"\b(61)\s*[^0-9]{0,3}\s*(28)\s*[^0-9]{0,3}\s*(45)\s*[\"”']?", text)
    if not match:
        return None
    degrees, minutes, seconds = (float(value) for value in match.groups())
    return degrees + minutes / 60.0 + seconds / 3600.0


def _target_boundary(page, items, target_lot, target_area_m2, metres_per_point, *, expand_polylines=False):
    width, height = float(page.width), float(page.height)
    lot_points = [_word_point(item, width, height) for item in items if str(item.get("text", "")).strip() == target_lot]
    if len(lot_points) != 1:
        return [], f"Lot {target_lot} was not positioned uniquely on the survey."
    lot_point = lot_points[0]
    # Survey lots may have unequal sides and a segmented curved frontage.
    # Recover closed chains of boundary-weight strokes, retaining every vertex.
    nodes = []
    graph = {}
    def node(point):
        for i, existing in enumerate(nodes):
            if math.dist(point, existing) <= 1:
                return i
        nodes.append(point)
        return len(nodes) - 1
    for stroke in list(page.lines) + list(page.curves):
        points = [(float(x), float(y)) for x, y in stroke.get("pts", [])]
        if len(points) < 2 or float(stroke.get("linewidth") or 0) < 1.5:
            continue
        if sum(math.dist(a, b) for a, b in zip(points, points[1:])) < 50:
            continue
        paths = [[a,b] for a,b in zip(points,points[1:])] if expand_polylines else [points]
        for path in paths:
            a, b = node(path[0]), node(path[-1])
            if a == b:
                continue
            graph.setdefault(a, []).append((b, path))
            graph.setdefault(b, []).append((a, list(reversed(path))))
    candidates = {}
    def walk(start, current, visited, polygon):
        for next_node, points in graph.get(current, []):
            if next_node == start and len(visited) >= 3:
                shape = polygon + points[:-1]
                area = _area(shape) * metres_per_point ** 2
                if abs(area-target_area_m2) <= max(1.0, target_area_m2*0.005) and _inside(lot_point, shape):
                    candidates[tuple(sorted(visited))] = shape
            elif next_node not in visited and len(visited) < 12:
                walk(start, next_node, visited + [next_node], polygon + points[:-1])
    for start in graph:
        walk(start, start, [start], [])
    if len(candidates) == 1:
        return next(iter(candidates.values())), "closed_survey_boundary_strokes_containing_lot_label"
    if len(candidates) > 1:
        return [], f"Lot {target_lot} has multiple area-matched closed boundaries."
    triangles = []
    for curve in page.curves:
        points = [(float(x), float(y)) for x, y in (curve.get("pts") or [])]
        if len(points) == 4 and math.dist(points[0], points[-1]) <= 1:
            points = points[:-1]
        if len(points) == 3 and float(curve.get("linewidth") or 0) >= 1.5:
            triangles.append(points)
    rectangles = []
    for index, first in enumerate(triangles):
        for second in triangles[index + 1:]:
            shared = sum(any(math.dist(left, right) <= 2 for right in second) for left in first)
            if shared != 2:
                continue
            polygon = _hull(first + second)
            if len(polygon) != 4:
                continue
            area_m2 = _area(polygon) * metres_per_point * metres_per_point
            lengths_m = sorted(length * metres_per_point for length in _edge_lengths(polygon))
            if abs(area_m2 - target_area_m2) <= max(1.0, target_area_m2 * 0.005) and abs(lengths_m[0] - lengths_m[1]) <= 0.05 and abs(lengths_m[2] - lengths_m[3]) <= 0.05:
                rectangles.append(polygon)
    direct = [polygon for polygon in rectangles if _inside(lot_point, polygon)]
    if len(direct) == 1:
        return direct[0], "closed_survey_vector_rectangle_containing_lot_label"
    adjacent = []
    for rectangle in rectangles:
        adjacent.extend(candidate for candidate in _adjacent_rectangles(rectangle, min(_edge_lengths(rectangle))) if _inside(lot_point, candidate))
    unique = []
    for polygon in adjacent:
        centre = (sum(point[0] for point in polygon) / 4, sum(point[1] for point in polygon) / 4)
        if not any(math.dist(centre, previous[0]) <= 2 for previous in unique):
            unique.append((centre, polygon))
    if len(unique) == 1:
        return unique[0][1], "dimensioned_adjacent_survey_rectangle_containing_lot_label"
    return [], f"Lot {target_lot} boundary was not unique ({len(unique)} candidates)."


def _extract_survey_terrain(pdf_path: Path, page_number: int, text: str, items: list[dict], overlay_path: Path, target_lot: str = "", target_area_m2: float | None = None, *, single_dwelling=False, source_level_unit=None, source_dimension_unit=None, measurement_system=None, source_scale_denominator=None, ocr_python=None) -> dict:
    with pdfplumber.open(str(pdf_path)) as document:
        page = document.pages[page_number - 1]
        width, height = float(page.width), float(page.height)
        if not page.lines and not page.curves:
            from raster_survey_vectors import recover_pdf
            vector_path = overlay_path.with_suffix('.raster-vectors.json')
            raster = recover_pdf(pdf_path,page_number,overlay_path.with_suffix('.raster.png'),vector_path)
            return {'status':'review_required','reason':'Raster survey lines recovered; parcel and level association require verification.',
                    'source_pdf':str(pdf_path),'source_page':page_number,
                    'overlay_vectors_path':str(vector_path),'overlay_format':'raster_derived_vectors',
                    'raster_vector_count':len(raster['segments']),
                    'raster_recovery':{'method':raster['method'],'page_points':[width,height],
                                       'coordinate_system':raster['coordinate_system']}}
        scale_match = re.search(r"1\s*:\s*([0-9]{2,4})(?=\s*A1\b)", text, re.IGNORECASE)
        if not scale_match:
            scale_match = re.search(r"1\s*:\s*([0-9]{2,4})\b", text, re.IGNORECASE)
        scale = source_scale_denominator or (int(scale_match.group(1)) if scale_match else scale_ratio(text, source_dimension_unit))
        # Independent printed side/graphic calibration may recover a reduced sheet.
        from imperial_survey import recover_boundary
        early_parcel=recover_boundary(page,items,text,target_area_m2=target_area_m2) if hasattr(page,'edges') else {'status':'review_required'}
        if not scale and early_parcel.get('status')=='verified':scale=early_parcel['metres_per_point']*72/.0254
        if not scale:
            return {"status": "review_required", "reason": "The survey scale was not detected."}
        source_units = source_metadata(text, dimension_override=source_dimension_unit, level_override=source_level_unit, measurement_system=measurement_system, survey=True)
        level_unit = source_units['levels']['unit']
        legacy_metric = measurement_system == 'metric' and source_level_unit is None and source_unit_note(text, 'levels') is None
        control_unit = None if legacy_metric else level_unit
        if source_units['levels']['status'] in ('conflicting_notes', 'needs_confirmation'):
            return {"status": "review_required", "reason": "Survey elevation units need an explicit source-unit choice before bare levels can be used.", "source_units": source_units}
        metres_per_point = 0.0254 / 72.0 * scale
        area_values = [float(value) for value in re.findall(r"\b([0-9]{3,5}(?:\.[0-9]+)?)\s*(?:m[²2]|sq\.?\s*m)\b", text, re.IGNORECASE)]
        area_values += [source_area_m2(match.group(0), source_dimension_unit or source_unit_note(text, 'dimensions')) for match in re.finditer(AREA_PATTERN, text, re.I) if re.search(r'ft|feet|sf', match.group(0), re.I)]
        target_area = float(target_area_m2 or 0.0)
        if not target_area and len(set(area_values)) == 1:
            target_area = area_values[0]
        if not target_area:
            # OCR can read the small square-metre suffix as a lone r. The
            # recovered boundary must still close to this candidate below.
            candidates = re.findall(r"(?m)^\s*([0-9]{3,5}(?:\.[0-9]+)?)r\s*$", text)
            if len(set(candidates)) == 1:
                target_area = float(candidates[0])
        from imperial_survey import recover_boundary
        parcel = recover_boundary(page,items,text,target_area_m2=target_area or None) if hasattr(page,'edges') else {'status':'review_required'}
        verified_parcel = parcel.get('status') == 'verified'
        if verified_parcel:
            metres_per_point=parcel['metres_per_point']
            scale=metres_per_point*72/.0254
            target_area=parcel['printed_area_m2']
        if (not target_lot or not target_area) and not verified_parcel:
            return {"status": "review_required", "reason": parcel.get("reason") or "The project lot number and surveyed site area are required before terrain creation.", "source_parcel_evidence": parcel}
        if verified_parcel:
            boundary,boundary_method=parcel['boundary_pdf'],'source_identifier_independent_dimension_boundary'
        else:
            boundary, boundary_method = _target_boundary(page, items, target_lot, target_area, metres_per_point, expand_polylines=single_dwelling)
        if len(boundary) < 3:
            return {"status": "review_required", "reason": boundary_method}
        lengths_m = sorted(length * metres_per_point for length in _edge_lengths(boundary))
        area_m2 = _area(boundary) * metres_per_point * metres_per_point
        if abs(area_m2 - target_area) > 1.0:
            return {"status": "review_required", "reason": "The recovered lot does not close to the surveyed area."}
        if verified_parcel and ocr_python:
            from document_reader import recover_parcel_words
            extra_items=recover_parcel_words(pdf_path,page_number,boundary,overlay_path.parent/'parcel-level-recovery',ocr_python)
            items=list(items)+extra_items
        building_masks=[]
        if verified_parcel:
            captions=[_word_point(item,width,height) for item in items if re.search(r'\bHOUSE\b|\bGARAGE\b|\bBUILDING\b',str(item.get('text','')),re.I)]
            for caption in captions:
                if not _inside(caption,boundary):continue
                shapes=[]
                for curve in page.curves:
                    points=curve.get('pts',[])
                    if len(points)>=4 and math.dist(points[0],points[-1])<1 and 20<_area(points)<_area(boundary)*.7 and _inside(caption,points) and all(_inside(point,boundary) for point in points):shapes.append(points)
                if shapes:building_masks.append(min(shapes,key=_area))
        numeric = []
        all_rls = []
        unverified_levels=[]
        for item in items:
            token = str(item.get("text", "")).strip()
            position = _word_point(item, width, height)
            spot_value = _source_spot_level(token, control_unit)
            if spot_value is not None:
                if verified_parcel:
                    if any(_inside(position,shape) for shape in building_masks):
                        unverified_levels.append({'text':token,'reason':'Inside a closed source building footprint containing a printed building caption.'});continue
                    if not re.search(r'^[x×+]\s*\d|(?:FS|FL|TC|FG|EG)\s*$',token,re.I):
                        unverified_levels.append({'text':token,'reason':'No explicit ground spot mark or ground-level suffix was recovered.'});continue
                # Roof, finished-floor, wall-top and tree/pipe dimensions are not ground controls.
                nonground=re.compile(r'\b(?:RIDGE|EAVE|ROOF|FF|F\.?F\.?L\.?|TW|TOP\s+OF\s+WALL|DRIP|INV|INVERT)\b',re.I)
                if nonground.search(token):continue
                if any(nonground.search(str(other.get('text',''))) and math.dist(position,_word_point(other,width,height))<7 for other in items if other is not item):continue
                if any(math.dist(position,other_position)<1.5 and abs(spot_value-other_value)<.002 for other_value,other_position in numeric):continue
                all_rls.append(spot_value)
                if _inside(position, boundary):
                    numeric.append((spot_value, position))
        spots, excluded_spots = _local_level_outliers(numeric, metres_per_point)
        excluded_values = {value for value, _ in excluded_spots}
        all_rls = [value for value in all_rls if value not in excluded_values]
        if len(spots) < 3:
            return {"status": "review_required", "reason": "Fewer than three consistent positioned spot levels were recovered inside the project lot."}
        def sheet_point(point):
            # SketchUp images use a bottom-left insertion plane. Detection is
            # performed in PDF top-left coordinates, so convert every emitted
            # survey coordinate once here.
            return point[0] * metres_per_point, (height - point[1]) * metres_per_point

        spot_levels = [{"x": sheet_point(point)[0], "y": sheet_point(point)[1], "rl": value, "method": "positioned_survey_spot_level"} for value, point in spots]
        recovered_contours = _contour_lines(page, items, boundary, metres_per_point, control_unit)
        if _area(_hull([position for _, position in spots])) * metres_per_point ** 2 < 1.0:
            return {"status": "review_required", "reason": "The positioned survey levels do not span a usable terrain area."}
        contour_lines = []
        contour_levels = []
        for row in recovered_contours:
            points_m = [{"x": sheet_point((x, y))[0], "y": sheet_point((x, y))[1]} for x, y in row["points"]]
            contour_lines.append({
                "rl": row["rl"], "points": points_m,
                "method": "survey_vector_contour_clipped_to_lot",
            })
            contour_levels.extend({
                "x": point["x"], "y": point["y"], "rl": row["rl"],
                "method": "sampled_survey_vector_contour",
            } for point in points_m)
        boundary_m = [{"x": sheet_point((x, y))[0], "y": sheet_point((x, y))[1]} for x, y in boundary]
        frontage = _street_frontage(items, width, height, boundary, metres_per_point)
        if frontage is None:
            return {"status": "review_required", "reason": "The street frontage was not recovered uniquely from the survey."}
        # Use controls inside the selected lot, not unrelated sheet numbers.
        below_original_range = any(value < 40 for value, _position in spots)
        datum = math.ceil(min(value for value, _position in spots))
        bearing = _title_bearing(text)
        # A title bearing is optional metadata; registration uses the actual
        # surveyed boundary and street frontage, not a project-specific bearing.
        margin = max(60.0, max(_edge_lengths(boundary)) * 0.15)
        xs, ys = zip(*boundary)
        clip = (max(0.0, min(xs)-margin), max(0.0, min(ys)-margin),
                min(width, max(xs)+margin), min(height, max(ys)+margin))
        segments = extract_overlay_vectors(page, clip)
        if not segments:
            return {"status": "review_required", "reason": "The survey drawing has no recoverable vector strokes."}
        vector_path = overlay_path.with_suffix(".vectors.json")
        vector_path.write_text(json.dumps({"source": str(pdf_path), "page": page_number,
            "page_points": [width, height], "clip_points": clip, "segments": segments}), encoding="utf-8")
        longest = max(range(len(boundary)), key=lambda i: math.dist(boundary[i], boundary[(i+1)%len(boundary)]))
        a, b = boundary[longest], boundary[(longest+1)%len(boundary)]
        angle = -math.atan2(b[1]-a[1], b[0]-a[0])
        aligned = [(x*math.cos(angle)-y*math.sin(angle), x*math.sin(angle)+y*math.cos(angle)) for x,y in boundary]
        dimensions = sorted((max(p[axis] for p in aligned)-min(p[axis] for p in aligned))*metres_per_point for axis in (0,1))
        return {
            "status": "packet_locked", "reason": "", "schema_version": 3,
            "overlay_vectors_path": str(vector_path), "overlay_format": "native_pdf_vectors",
            "coordinate_system": "survey_sheet_bottom_left_metres",
            "source_pdf": str(pdf_path), "source_page": page_number,
            "source_units": source_units,
            "vertical_datum": parcel.get("vertical_datum") if verified_parcel else (source_units.get("vertical_datum_labels", [None])[0] if len(source_units.get("vertical_datum_labels", [])) <= 1 else None),
            "lot_number": target_lot, "parcel_identity": parcel.get("parcel_identity") if verified_parcel else None, "parcel_calibration_evidence": parcel.get("calibration_evidence") if verified_parcel else None, "site_area_m2": round(area_m2, 3),
            "lot_dimensions_m": [round(value, 3) for value in dimensions],
            "boundary_method": boundary_method, "scale_denominator": scale,
            "printed_area_m2": parcel.get("printed_area_m2") if verified_parcel else target_area,
            "verified_scale_evidence": {"status":"verified","scale_denominator":scale,"method":"independent_printed_sides","calibration_evidence":parcel.get("calibration_evidence",[])} if verified_parcel else None,
            "page_width_m": width * metres_per_point, "page_height_m": height * metres_per_point,
            "overlay_path": str(overlay_path), "lot_boundary_m": boundary_m,
            "street_frontage": frontage,
            "spot_levels": spot_levels, "unverified_level_candidates": unverified_levels, "source_building_footprints_pdf": building_masks, "contour_lines": contour_lines, "contour_controls": contour_levels,
            "excluded_spot_levels": [{"rl": value, "x": sheet_point(point)[0], "y": sheet_point(point)[1], "reason": "Isolated extreme level inconsistent with five nearby survey levels; not used or corrected."} for value, point in excluded_spots],
            "terrain_points": list(spot_levels) + contour_levels,
            "model_z_zero_rl_m": float(datum), "survey_title_bearing_degrees": bearing,
            "terrain_control_basis": "positioned_spot_levels_and_available_vector_contours",
            "registration_checks": {
                "lot_label": target_lot, "area_residual_m2": round(abs(area_m2 - target_area), 6),
                "printed_side_calibration": parcel.get("calibration_evidence") if verified_parcel else None,
                "positioned_spot_count": len(spot_levels),
                "survey_contour_line_count": len(contour_lines),
                "survey_contour_sample_count": len(contour_levels),
            },
        }


def extract_survey_terrain(pdf_path, page_number, text, items, overlay_path, target_lot='', target_area_m2=None, **kwargs):
    """Preserve source evidence even when parcel association is not yet verified."""
    recovery=None
    if kwargs.get('ocr_python'):
        metadata=source_metadata(text,dimension_override=kwargs.get('source_dimension_unit'),level_override=kwargs.get('source_level_unit'),measurement_system=kwargs.get('measurement_system'),survey=True)
        missing_scale=not kwargs.get('source_scale_denominator') and not scale_ratio(text,kwargs.get('source_dimension_unit'))
        missing_area=not target_area_m2 and not re.search(AREA_PATTERN,text,re.I)
        missing_datum=not metadata.get('vertical_datum_labels')
        if missing_scale or missing_area or missing_datum:
            from document_reader import recover_survey_metadata
            recovery=recover_survey_metadata(Path(pdf_path),page_number,text,items,Path(overlay_path).parent/'survey-metadata-recovery',kwargs['ocr_python'],need_scale=missing_scale,need_area=missing_area,need_datum=missing_datum)
            if recovery['items']:
                items=list(items)+recovery['items']
                text=text+'\n'+'\n'.join(item['text'] for item in recovery['items'])
    result=_extract_survey_terrain(pdf_path,page_number,text,items,overlay_path,target_lot,target_area_m2,**kwargs)
    if recovery is not None:
        result['survey_metadata_recovery']={'regions':recovery['regions'],'crop_paths':recovery.get('crop_paths',[]),'crop_dpi':recovery.get('crop_dpi',[]),'recovered_item_count':len(recovery['items']),'cache_reused':recovery['cache_reused'],'method':'targeted_source_metadata_reread'}
    metadata=source_metadata(text,dimension_override=kwargs.get('source_dimension_unit'),level_override=kwargs.get('source_level_unit'),measurement_system=kwargs.get('measurement_system'),survey=True)
    result.setdefault('source_units',metadata)
    datums=metadata.get('vertical_datum_labels',[])
    result.setdefault('vertical_datum',datums[0] if len(datums)==1 else None)
    result.setdefault('source_page',page_number)
    return result
