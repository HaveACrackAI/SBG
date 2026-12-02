"""Checks for a complete connected-assistant drawing review, before setup.

AI identifies source evidence and proposes recovery hints. These checks report
what is still missing; they never mark an unverified survey as packet_locked.
"""
import math
import re


COMPONENTS = ("project", "rooms", "openings", "levels", "survey_boundary",
              "terrain_controls", "building_alignment", "construction_notes")


def survey_attempt(boundary, page_points, scale, printed_area, ocr_items, reference_rl):
    if len(boundary) < 3 or len(page_points) != 2:
        raise ValueError("A survey boundary proposal and page size are required")
    numbers = [scale, printed_area, reference_rl, *page_points,
               *(v for point in boundary for v in point)]
    if not all(type(v) in (float, int) and math.isfinite(v) for v in numbers):
        raise ValueError("Survey evidence must be finite")
    if scale <= 0 or printed_area <= 0 or min(page_points) <= 0:
        raise ValueError("Survey scale, area and page dimensions must be positive")
    if any(len(p) != 2 or not all(0 <= v <= 1 for v in p) for p in boundary):
        raise ValueError("Boundary coordinates must be normalized source-image points")
    width, height = page_points
    metres_per_point = .0254 / 72 * scale
    points = [(x * width * metres_per_point, y * height * metres_per_point)
              for x, y in boundary]
    area = abs(sum(a[0]*b[1]-b[0]*a[1]
                   for a, b in zip(points, points[1:]+points[:1]))) / 2
    residual = abs(area - printed_area)
    controls = []
    for item in ocr_items:
        text = item.get("text", "").strip()
        # Candidate RLs are checked against the drawing's FFL, not a fixed
        # 0..100 m range that excludes legitimate high-altitude projects.
        if not re.fullmatch(r"\d{1,4}\.\d{1,3}", text):
            continue
        value = float(text)
        if abs(value-reference_rl) > 30 or item.get("confidence", 0) < .9:
            continue
        x, y = item.get("x"), item.get("y")
        if type(x) not in (float, int) or type(y) not in (float, int) or not (0 <= x <= 1 and 0 <= y <= 1):
            continue
        controls.append({"rl": value, "label_position_normalized": [x, y],
                         "source_text": text, "status": "spot_marker_association_required"})
    boundary_ok = residual <= 1
    return {"status": "review_required", "method": "ai_raster_boundary_proposal",
            "boundary_normalized": boundary, "scale_denominator": scale,
            "measured_area_m2": round(area, 3), "printed_area_m2": printed_area,
            "area_residual_m2": round(residual, 3), "area_check_passed": boundary_ok,
            "terrain_control_candidates": controls,
            "blockers": (["Verify boundary strokes and dimensions"] if boundary_ok else
                         ["Boundary proposal does not match printed lot area"])
                        + ["Associate RL labels with actual spot markers and exclude neighbouring lots"],
            "fallback": "Select the subject boundary on the survey; alignment alone cannot recover it"}


def room_evidence(words, page_points, model_width_mm, minimum_size, maximum_size):
    """Recover AI-identified room-label typography, retaining source boxes."""
    aliases = {"ENS": "Ensuite", "BATH": "Bathroom", "L'DRY": "Laundry",
               "WIR": "WIR", "WIP": "WIP", "ALFRESCO": "Alfresco", "PATIO": "Patio",
               "KITCHEN": "Kitchen", "DINING": "Dining", "LIVING": "Living",
               "LOUNGE": "Lounge", "STUDY": "Study", "ENTRY": "Entry",
               "GARAGE": "Garage", "COURTYARD": "Courtyard"}
    width, height = page_points
    if min(width, height, model_width_mm) <= 0 or not minimum_size <= maximum_size:
        raise ValueError("Invalid room-label source scale or typography")
    selected = [w for w in words if minimum_size <= w.get("size", 0) <= maximum_size and w.get("upright")]
    results = []
    for word in selected:
        raw = word["text"].upper()
        name = aliases.get(raw)
        box = [word["x0"], word["top"], word["x1"], word["bottom"]]
        if raw == "BEDROOM":
            suffix = [w for w in selected if w["text"].isdigit() and
                      abs(w["top"]-word["top"]) < 2 and 0 <= w["x0"]-word["x1"] < 15]
            if len(suffix) == 1:
                name = "Bedroom " + suffix[0]["text"]
                box[2] = suffix[0]["x1"]
        if raw == "HOME":
            suffix = [w for w in selected if w["text"].upper() == "THEATRE" and
                      0 < w["top"]-word["top"] < 20 and abs(w["x0"]-word["x0"]) < 15]
            if len(suffix) == 1:
                name = "Home Theatre"
                box = [min(box[0], suffix[0]["x0"]), box[1],
                       max(box[2], suffix[0]["x1"]), suffix[0]["bottom"]]
        if name:
            factor = model_width_mm / width
            results.append({"name": name, "floor_finish": None,
                "centre_mm": [(box[0]+box[2])/2*factor, (height-(box[1]+box[3])/2)*factor],
                "source_bbox": box, "source_text": raw, "review_state": "ai_source_review_required"})
    return results


def completion_report(component_results):
    if set(component_results) != set(COMPONENTS):
        raise ValueError("The full AI review must attempt every required component")
    for key, row in component_results.items():
        if row.get("status") not in ("verified", "review_required", "blocked") or not row.get("evidence"):
            raise ValueError(f"Component {key} needs a result and source evidence")
    unresolved = [key for key, row in component_results.items() if row["status"] != "verified"]
    return {"components": component_results, "ready_for_setup": not unresolved,
            "unresolved": unresolved, "next_action": "Review highlighted source evidence and use targeted guides for failed geometry" if unresolved else "Run normal intake readiness validation before setup"}
