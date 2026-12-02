"""Conservative external-envelope proposals from vector floor plans.

The output is a review overlay, never a finished NatHERS wall. It deliberately
uses only large enclosed room regions and closes a labelled garage opening
locally, so verandas, porches, handrails and dimensions are not promoted into
the thermal envelope.
"""

from __future__ import annotations

from collections import deque
import math

import numpy as np
from PIL import Image, ImageFilter


BLACK = {"(0.0, 0.0, 0.0)", "0"}
ROOM_WORDS = {
    "LOUNGE", "BED", "BEDROOM", "BATH", "ENSUITE", "WIR", "ROBE",
    "KITCHEN", "DINING", "FAMILY", "L'DRY", "LAUNDRY", "GARAGE",
    "STUDY", "OFFICE", "HALL", "ENTRY",
}
OUTDOOR_WORDS = {"PATIO", "PORCH", "VERANDA", "VERANDAH", "ALFRESCO", "POS"}


def _flood_outside(mask: np.ndarray) -> np.ndarray:
    height, width = mask.shape
    outside = np.zeros_like(mask)
    queue: deque[tuple[int, int]] = deque()
    for x in range(width):
        for y in (0, height - 1):
            if not mask[y, x] and not outside[y, x]:
                outside[y, x] = True
                queue.append((y, x))
    for y in range(height):
        for x in (0, width - 1):
            if not mask[y, x] and not outside[y, x]:
                outside[y, x] = True
                queue.append((y, x))
    while queue:
        y, x = queue.popleft()
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ny, nx = y + dy, x + dx
            if 0 <= ny < height and 0 <= nx < width and not mask[ny, nx] and not outside[ny, nx]:
                outside[ny, nx] = True
                queue.append((ny, nx))
    return outside


def _components(mask: np.ndarray) -> list[list[tuple[int, int]]]:
    unseen = mask.copy()
    height, width = mask.shape
    result = []
    for y in range(height):
        for x in range(width):
            if not unseen[y, x]:
                continue
            unseen[y, x] = False
            queue = deque([(y, x)])
            points = []
            while queue:
                cy, cx = queue.popleft()
                points.append((cy, cx))
                for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                    ny, nx = cy + dy, cx + dx
                    if 0 <= ny < height and 0 <= nx < width and unseen[ny, nx]:
                        unseen[ny, nx] = False
                        queue.append((ny, nx))
            result.append(points)
    return result


def _boundary(mask: np.ndarray) -> list[tuple[int, int]]:
    height, width = mask.shape
    edges: dict[tuple[int, int], list[tuple[int, int]]] = {}

    def add(start, finish):
        edges.setdefault(start, []).append(finish)

    ys, xs = np.where(mask)
    for y, x in zip(ys, xs):
        if y == 0 or not mask[y - 1, x]: add((x, y), (x + 1, y))
        if x == width - 1 or not mask[y, x + 1]: add((x + 1, y), (x + 1, y + 1))
        if y == height - 1 or not mask[y + 1, x]: add((x + 1, y + 1), (x, y + 1))
        if x == 0 or not mask[y, x - 1]: add((x, y + 1), (x, y))
    loops = []
    while edges:
        start = next(iter(edges))
        current = start
        loop = [start]
        while True:
            choices = edges.get(current)
            if not choices:
                break
            current = choices.pop()
            if not choices:
                del edges[loop[-1]]
            if current == start:
                break
            loop.append(current)
        loops.append(loop)

    def area(points):
        return abs(sum(points[i][0] * points[(i + 1) % len(points)][1] - points[(i + 1) % len(points)][0] * points[i][1] for i in range(len(points))))

    loop = max(loops, key=area)
    simple = []
    for point in loop:
        if len(simple) < 2:
            simple.append(point)
        elif (simple[-2][0] == simple[-1][0] == point[0]) or (simple[-2][1] == simple[-1][1] == point[1]):
            simple[-1] = point
        else:
            simple.append(point)
    if simple and simple[0] != simple[-1]:
        simple.append(simple[0])
    return simple


def propose(page, scale_denominator: float, origin_x_mm: float = 0.0, origin_y_mm: float = 0.0) -> dict | None:
    words = page.extract_words()
    room_words = [word for word in words if word["text"].upper().strip("0123456789.-") in ROOM_WORDS]
    if not room_words:
        return None
    xmin = max(0.0, min(float(w["x0"]) for w in room_words) - 90.0)
    xmax = min(float(page.width), max(float(w["x1"]) for w in room_words) + 110.0)
    ymin = max(0.0, min(float(w["top"]) for w in room_words) - 90.0)
    ymax = min(float(page.height), max(float(w["bottom"]) for w in room_words) + 120.0)
    density = 2
    width = int((xmax - xmin) * density) + 1
    height = int((ymax - ymin) * density) + 1
    mask = np.zeros((height, width), dtype=bool)
    horizontal, vertical = [], []

    def add_line(x0, y0, x1, y1, line_width):
        if max(x0, x1) < xmin or min(x0, x1) > xmax or max(y0, y1) < ymin or min(y0, y1) > ymax:
            return
        if abs(y1 - y0) < 0.3 and abs(x1 - x0) > 2:
            horizontal.append((y0, min(x0, x1), max(x0, x1), line_width))
        elif abs(x1 - x0) < 0.3 and abs(y1 - y0) > 2:
            vertical.append((x0, min(y0, y1), max(y0, y1), line_width))

    for item in page.lines:
        if float(item.get("linewidth") or 0) >= 0.2 and str(item.get("stroking_color")) in BLACK:
            add_line(float(item["x0"]), float(item["top"]), float(item["x1"]), float(item["bottom"]), float(item.get("linewidth") or 0))
    for item in page.rects:
        if float(item.get("linewidth") or 0) < 0.2 or str(item.get("stroking_color")) not in BLACK:
            continue
        x0, x1, y0, y1 = float(item["x0"]), float(item["x1"]), float(item["top"]), float(item["bottom"])
        for values in ((x0, y0, x1, y0), (x1, y0, x1, y1), (x1, y1, x0, y1), (x0, y1, x0, y0)):
            add_line(*values, float(item.get("linewidth") or 0))
    for item in page.curves:
        if float(item.get("linewidth") or 0) < 0.2 or str(item.get("stroking_color")) not in BLACK:
            continue
        points = [(float(x), float(y)) for x, y in item.get("pts", [])]
        for start, finish in zip(points, points[1:]):
            add_line(start[0], start[1], finish[0], finish[1], float(item.get("linewidth") or 0))

    def draw_segments(items, axis):
        groups = {}
        for item in items:
            groups.setdefault(round(item[0] * 2) / 2, []).append(item)
        for coordinate, segments in groups.items():
            intervals = sorted((item[1], item[2]) for item in segments)
            merged = []
            for start, finish in intervals:
                if merged and start - merged[-1][1] <= 100:
                    merged[-1][1] = max(merged[-1][1], finish)
                else:
                    merged.append([start, finish])
            for start, finish in merged:
                if axis == "h":
                    y = round((coordinate - ymin) * density)
                    a, b = round((start - xmin) * density), round((finish - xmin) * density)
                    mask[max(0, y - 4):min(height, y + 5), max(0, a):min(width, b + 1)] = True
                else:
                    x = round((coordinate - xmin) * density)
                    a, b = round((start - ymin) * density), round((finish - ymin) * density)
                    mask[max(0, a):min(height, b + 1), max(0, x - 4):min(width, x + 5)] = True

    draw_segments(horizontal, "h")
    draw_segments(vertical, "v")
    outside = _flood_outside(mask)
    components = _components((~mask) & (~outside))
    selected = np.zeros_like(mask)
    component_ids = np.full(mask.shape, -1, dtype=int)
    for component_id, component in enumerate(components):
        ys = [point[0] for point in component]
        xs = [point[1] for point in component]
        component_ids[ys, xs] = component_id
    outdoor_anchors = []
    for word in words:
        cleaned = word["text"].upper().strip(".,:;()")
        if cleaned in OUTDOOR_WORDS:
            outdoor_anchors.append(((float(word["x0"]) + float(word["x1"])) / 2, (float(word["top"]) + float(word["bottom"])) / 2))
    # PRIVATE OPEN SPACE is commonly printed as three words rather than POS.
    for private in [word for word in words if word["text"].upper() == "PRIVATE"]:
        same_line = [word for word in words if abs(float(word["top"]) - float(private["top"])) <= 4.0 and float(private["x0"]) - 5 <= float(word["x0"]) <= float(private["x0"]) + 120]
        joined = " ".join(word["text"].upper() for word in sorted(same_line, key=lambda item: float(item["x0"])))
        if "PRIVATE OPEN SPACE" in joined:
            outdoor_anchors.append(((min(float(word["x0"]) for word in same_line) + max(float(word["x1"]) for word in same_line)) / 2, (float(private["top"]) + float(private["bottom"])) / 2))
    excluded_components = set()
    for anchor_x, anchor_y in outdoor_anchors:
        pixel_x = round((anchor_x - xmin) * density)
        pixel_y = round((anchor_y - ymin) * density)
        if 0 <= pixel_x < width and 0 <= pixel_y < height and component_ids[pixel_y, pixel_x] >= 0:
            excluded_components.add(int(component_ids[pixel_y, pixel_x]))
    # Large enclosed spaces are room candidates. Tiny joinery and annotation
    # boxes are ignored; the later fill joins rooms across internal walls.
    for component_id, component in enumerate(components):
        if len(component) > 1500 and component_id not in excluded_components:
            ys = [point[0] for point in component]
            xs = [point[1] for point in component]
            selected[ys, xs] = True
    selected = np.array(Image.fromarray((selected * 255).astype("uint8")).filter(ImageFilter.MaxFilter(21))) > 0

    # A garage door is intentionally a large break in the wall. Infer the
    # local garage rectangle from the nearest wall coordinates, without
    # increasing the global gap tolerance that would absorb outdoor areas.
    for word in room_words:
        if word["text"].upper() != "GARAGE":
            continue
        cx = (float(word["x0"]) + float(word["x1"])) / 2
        cy = (float(word["top"]) + float(word["bottom"])) / 2
        spans = {}
        for coordinate, start, finish, _line_width in vertical:
            key = round(coordinate * 2) / 2
            current = spans.setdefault(key, [start, finish])
            current[0] = min(current[0], start)
            current[1] = max(current[1], finish)
        lefts = [x for x, span in spans.items() if x < cx and cx - x < 120 and span[0] < cy - 50 and span[1] > cy + 50]
        rights = [x for x, span in spans.items() if x > cx and x - cx < 120 and span[0] < cy - 50 and span[1] > cy + 50]
        if not lefts or not rights:
            continue
        left, right = max(lefts), max(rights)
        tops = [item[0] for item in horizontal if item[0] < cy and cy - item[0] < 120 and item[1] < right and item[2] > left]
        bottoms = [item[0] for item in horizontal if item[0] > cy and item[0] - cy < 140 and item[1] < right and item[2] > left]
        if not tops or not bottoms:
            continue
        top, bottom = max(tops), max(bottoms)
        x0, x1 = round((left - xmin) * density), round((right - xmin) * density)
        y0, y1 = round((top - ymin) * density), round((bottom - ymin) * density)
        selected[max(0, y0):min(height, y1 + 1), max(0, x0):min(width, x1 + 1)] = True

    selected = np.array(Image.fromarray((selected * 255).astype("uint8")).filter(ImageFilter.MaxFilter(21))) > 0
    outside_selected = _flood_outside(selected)
    selected = ~outside_selected
    boundary_pdf = [(x / density + xmin, y / density + ymin) for x, y in _boundary(selected)] if selected.any() else []
    points_to_mm = float(scale_denominator) * 25.4 / 72.0
    if boundary_pdf:
        boundary_x = [point[0] for point in boundary_pdf]
        boundary_y = [point[1] for point in boundary_pdf]
        width_mm = (max(boundary_x) - min(boundary_x)) * points_to_mm
        height_mm = (max(boundary_y) - min(boundary_y)) * points_to_mm
        contained_rooms = sum(
            min(boundary_x) <= (float(word["x0"]) + float(word["x1"])) / 2 <= max(boundary_x)
            and min(boundary_y) <= (float(word["top"]) + float(word["bottom"])) / 2 <= max(boundary_y)
            for word in room_words
        )
        required_rooms = min(len(room_words), max(2, math.ceil(len(room_words) * 0.5)))
        boundary_valid = min(width_mm, height_mm) >= 2500.0 and contained_rooms >= required_rooms
    else:
        boundary_valid = False
    if boundary_valid:
        method = "enclosed_room_union"
        confidence = 0.75
    else:
        # Some Revit exports leave tiny breaks at every external opening, so
        # no enclosed room union survives.  The interaction still needs a
        # useful editable start shape and the real wall-axis snap guides.
        # Start with the nearest heavy wall rectangle outside the room labels;
        # the user then adds/moves corners before accepting the SBG envelope.
        # Match the proven NatHERS handoff: a safe oversized rectangle is
        # better than blocking or guessing when external linework is broken.
        # The evidence crop is already padded well beyond every recovered room,
        # so its bounds are the deliberate user-adjustable starting rectangle.
        left, right, top, bottom = xmin, xmax, ymin, ymax
        boundary_pdf = [(left, top), (right, top), (right, bottom), (left, bottom), (left, top)]
        method = "editable_outer_room_rectangle"
        confidence = 0.55
    # The room union follows the clear internal air edge. Snap each side out
    # to the outermost nearby heavy wall line so the proposal represents the
    # physical external face rather than the inside plaster face.
    centre_x = sum(point[0] for point in boundary_pdf) / len(boundary_pdf)
    centre_y = sum(point[1] for point in boundary_pdf) / len(boundary_pdf)
    vertical_coordinates = sorted({item[0] for item in vertical})
    horizontal_coordinates = sorted({item[0] for item in horizontal})
    path = []
    for pdf_x, pdf_y in boundary_pdf:
        nearby_x = [value for value in vertical_coordinates if abs(value - pdf_x) <= 8.0]
        nearby_y = [value for value in horizontal_coordinates if abs(value - pdf_y) <= 8.0]
        if nearby_x:
            pdf_x = min(nearby_x) if pdf_x < centre_x else max(nearby_x)
        if nearby_y:
            pdf_y = min(nearby_y) if pdf_y < centre_y else max(nearby_y)
        path.append([
            round(pdf_x * points_to_mm + float(origin_x_mm), 3),
            round((float(page.height) - pdf_y) * points_to_mm + float(origin_y_mm), 3),
        ])
    snap_x = sorted({round(value * points_to_mm + float(origin_x_mm), 3) for value in vertical_coordinates if xmin <= value <= xmax})
    snap_y = sorted({round((float(page.height) - value) * points_to_mm + float(origin_y_mm), 3) for value in horizontal_coordinates if ymin <= value <= ymax})
    return {
        "path_mm": path,
        "snap_x_mm": snap_x,
        "snap_y_mm": snap_y,
        "method": method,
        "confidence": confidence,
        "review_state": "unreviewed",
    }
