"""Extract one surveyed lot and its own terrain controls, fail-closed."""

from __future__ import annotations

import json
import math
from survey_overlay_vectors import extract_overlay_vectors
import re
from pathlib import Path

import pdfplumber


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


def _dimension_checks(lengths_m):
    """Report recovered dimensions without assuming one project's lot size."""
    ordered = sorted(float(value) for value in lengths_m)
    return {
        "boundary_edge_lengths_m": [round(value, 3) for value in ordered],
        "short_edge_m": round(ordered[0], 3),
        "long_edge_m": round(ordered[-1], 3),
    }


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


def _contour_label_rows(items, width, height):
    rows = []
    for item in items:
        token = str(item.get("text", "")).strip().replace(",", "")
        match = re.fullmatch(r"([0-9]{2})(?:\.([05]))?", token)
        if not match:
            continue
        value = float(match.group(1)) + (0.5 if match.group(2) == "5" else 0.0)
        if 40 <= value <= 100:
            rows.append((value, _word_point(item, width, height)))
    return rows


def _supported_contours(rows, spots):
    """Do not let uncorroborated OCR fragments extrapolate surveyed relief."""
    levels = sorted(value for value, _ in spots)
    if not levels:
        return [], [dict(row, reason="No positioned spot levels corroborate this contour.") for row in rows]
    low, high = levels[0], levels[-1]
    corroborated = sorted({row["rl"] for row in rows if low <= row["rl"] <= high})
    gaps = [round(b - a, 6) for a, b in zip(corroborated, corroborated[1:]) if b > a]
    # Require the same interval twice inside independently measured relief.
    repeated = [gap for gap in set(gaps) if gaps.count(gap) >= 2]
    interval = min(repeated) if repeated else 0.0
    accepted, excluded = [], []
    for row in rows:
        if low - interval <= row["rl"] <= high + interval:
            accepted.append(row)
        else:
            excluded.append(dict(row, reason="Contour label is outside positioned spot levels and the corroborated contour interval; not used or corrected."))
    return accepted, excluded


def _contour_lines(page, items, boundary, metres_per_point, spots=None):
    labels = _contour_label_rows(items, float(page.width), float(page.height))
    if spots is not None:
        supported, _ = _supported_contours([{"rl": value, "label_point": point} for value, point in labels], spots)
        labels = [(row["rl"], row["label_point"]) for row in supported]
    candidates = []
    label_sources = []
    for value, centre in labels:
        item = next(item for item in items if _word_point(item, float(page.width), float(page.height)) == centre)
        box = item.get("box_points")
        if not box and item.get("box") and item.get("x") and item.get("y"):
            raw = item["box"]
            sx = centre[0] / (sum(p[0] for p in raw) / len(raw))
            sy = centre[1] / (sum(p[1] for p in raw) / len(raw))
            box = [(p[0]*sx, p[1]*sy) for p in raw]
        if box and len(box) == 4:
            label_sources.append((value, centre, item, box))
    for index, curve in enumerate(page.curves):
        points = [(float(x), float(y)) for x, y in (curve.get("pts") or [])]
        if len(points) < 3 or _curve_length(points) < 20 or curve.get("fill"):
            continue
        if float(curve.get("linewidth") or 0) > 1.0 or curve.get("stroking_color") not in (0, 0.0, None):
            continue
        clipped = _clip_polyline(points, boundary)
        if len(clipped) < 2 or _curve_length(clipped) < 5:
            continue
        # A contour label interrupts its line: match the text gap's ends,
        # never a nearby minor contour, bearing or fragment of a spot level.
        distances = []
        for value, centre, item, box in label_sources:
            dx, dy = box[1][0]-box[0][0], box[1][1]-box[0][1]
            width = math.hypot(dx, dy)
            if width <= 0:
                continue
            ux, uy = dx/width, dy/width
            height = math.dist(box[0], box[3])
            for end_index, point in enumerate((points[0], points[-1])):
                vx, vy = point[0]-centre[0], point[1]-centre[1]
                along = abs(vx*ux+vy*uy)
                across = abs(-vx*uy+vy*ux)
                gap = abs(along-width/2)
                if gap+across <= min(3.0, height/3):
                    distances.append((gap+across, value, centre, item, end_index))
        if not distances:
            continue
        if len({row[1] for row in distances}) != 1:
            continue
        distance, value, label_point, source_item, _end_index = min(distances, key=lambda row: row[0])
        label_ends = {row[4] for row in distances}
        closed = math.dist(points[0], points[-1]) <= 1.0e-6
        candidates.append({
            "curve_index": index,
            "rl": value,
            "label_point": label_point,
            "association_distance_points": distance,
            "source_text": source_item.get("text", ""),
            "source_box": source_item.get("box"),
            "open_source_ends": [not closed and end not in label_ends and math.dist(clipped[0 if end == 0 else -1], points[0 if end == 0 else -1]) <= 1.0e-6 for end in (0, 1)],
            "points": _sample_polyline(clipped, 1.0 / metres_per_point),
        })
    return candidates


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


def extract_survey_terrain(pdf_path: Path, page_number: int, text: str, items: list[dict], overlay_path: Path, target_lot: str = "", target_area_m2: float | None = None, *, single_dwelling=False, recover_contour_words=None) -> dict:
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
        scale_match = re.search(r"1\s*:\s*([0-9]{2,4})(?=\s*(?:AT\s*)?A1(?:\b|SIZE\b))", text, re.IGNORECASE)
        if not scale_match:
            scale_match = re.search(r"1\s*:\s*([0-9]{2,4})\b", text, re.IGNORECASE)
        if not scale_match:
            return {"status": "review_required", "reason": "The survey A1 scale was not detected."}
        scale = int(scale_match.group(1))
        metres_per_point = 0.0254 / 72.0 * scale
        area_values = [float(value) for value in re.findall(r"\b([0-9]{3,5}(?:\.[0-9]+)?)\s*(?:m[²2]|sq\.?\s*m)\b", text, re.IGNORECASE)]
        target_area = float(target_area_m2 or 0.0)
        if not target_area and len(set(area_values)) == 1:
            target_area = area_values[0]
        if not target_area:
            # OCR can read the small square-metre suffix as a lone r. The
            # recovered boundary must still close to this candidate below.
            candidates = re.findall(r"(?m)^\s*([0-9]{3,5}(?:\.[0-9]+)?)r\s*$", text)
            if len(set(candidates)) == 1:
                target_area = float(candidates[0])
        if not target_lot or not target_area:
            return {"status": "review_required", "reason": "The project lot number and surveyed site area are required before terrain creation."}
        boundary, boundary_method = _target_boundary(page, items, target_lot, target_area, metres_per_point, expand_polylines=single_dwelling)
        if len(boundary) < 3:
            return {"status": "review_required", "reason": boundary_method}
        lengths_m = sorted(length * metres_per_point for length in _edge_lengths(boundary))
        area_m2 = _area(boundary) * metres_per_point * metres_per_point
        if abs(area_m2 - target_area) > 1.0:
            return {"status": "review_required", "reason": "The recovered lot does not close to the surveyed area."}
        numeric = []
        all_rls = []
        for item in items:
            token = str(item.get("text", "")).strip()
            position = _word_point(item, width, height)
            spot_value = _number(token, 2)
            if spot_value is not None and 0 <= spot_value <= 100:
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
        contour_items = items
        if recover_contour_words is not None:
            contour_items = items + recover_contour_words(boundary)
        _, excluded_contours = _supported_contours(
            _contour_lines(page, contour_items, boundary, metres_per_point), spots)
        recovered_contours = _contour_lines(page, contour_items, boundary, metres_per_point, spots)
        if _area(_hull([position for _, position in spots])) * metres_per_point ** 2 < 1.0:
            return {"status": "review_required", "reason": "The positioned survey levels do not span a usable terrain area."}
        contour_lines = []
        contour_levels = []
        for row in recovered_contours:
            points_m = [{"x": sheet_point((x, y))[0], "y": sheet_point((x, y))[1]} for x, y in row["points"]]
            contour_lines.append({
                "rl": row["rl"], "points": points_m,
                "method": "survey_vector_contour_clipped_to_lot",
                "source_curve_index": row["curve_index"],
                "open_source_ends": row["open_source_ends"],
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
            "lot_number": target_lot, "site_area_m2": round(area_m2, 3),
            "lot_dimensions_m": [round(value, 3) for value in dimensions],
            "boundary_method": boundary_method, "scale_denominator": scale,
            "page_width_m": width * metres_per_point, "page_height_m": height * metres_per_point,
            "overlay_path": str(overlay_path), "lot_boundary_m": boundary_m,
            "street_frontage": frontage,
            "spot_levels": spot_levels, "contour_lines": contour_lines, "contour_controls": contour_levels,
            "excluded_spot_levels": [{"rl": value, "x": sheet_point(point)[0], "y": sheet_point(point)[1], "reason": "Isolated extreme level inconsistent with five nearby survey levels; not used or corrected."} for value, point in excluded_spots],
            "excluded_contours": [{key: value for key, value in row.items() if key != "points"} for row in excluded_contours],
            "terrain_points": list(spot_levels) + contour_levels,
            "model_z_zero_rl_m": float(datum), "survey_title_bearing_degrees": bearing,
            "terrain_control_basis": "positioned_spot_levels_and_available_vector_contours",
            "registration_checks": {
                "lot_label": target_lot, "area_residual_m2": round(abs(area_m2 - target_area), 6),
                **_dimension_checks(lengths_m),
                "positioned_spot_count": len(spot_levels),
                "survey_contour_line_count": len(contour_lines),
                "survey_contour_sample_count": len(contour_levels),
            },
        }
