"""Build a review-required SBG drawing packet from a vector PDF.

This first version intentionally handles deterministic document evidence only:
page classification, plan levels, scale, project defaults, window schedule and
rendered plan underlays. Geometry generation is a later, separately reviewed
stage.
"""

from __future__ import annotations

import json
import math
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

import pdfplumber
from pypdf import PdfReader

# Existing metric parsers remain the source of schedule/level/terrain semantics.
sys.path.append(str(Path(__file__).resolve().parent.parent))
from document_reader import read_document, TextPage, text_quality, recover_parcel_words
from drawing_linework import collect_linework
from drawing_label_rules import room_label, numbered_metric_rows
from external_footprint import propose as propose_external_footprint
from survey_terrain_extractor import extract_survey_terrain
from title_block_client import client_from_pdf


def pdf_layer_names(reader):
    properties = reader.trailer['/Root'].get('/OCProperties')
    if properties is None:
        return []
    properties = properties.get_object()
    groups = properties.get('/OCGs', [])
    return [str(group.get_object().get('/Name', '')) for group in groups]


FLOOR_LEVEL_LABEL = r"(?:LOWER(?:\s+LEVEL)?|GROUND(?:\s+LEVEL)?|FIRST(?:\s+LEVEL)?|SECOND(?:\s+LEVEL)?|UPPER(?:\s+LEVEL)?|LEVEL\s+\d+)"
FLOOR_PLAN_PATTERN = re.compile(rf"\b(?:{FLOOR_LEVEL_LABEL}\s+)?FLOOR PLAN\b", re.I)


PAGE_ROLES = [
    ("survey", re.compile(r"\b(?:DETAIL(?:ED)?\s*)?SURVEY\b|\bCONTOUR\s+PLAN\b|\bPLAN\s+OF\s+DETAIL\s+AND\s+LEVELS\b", re.I)),
    ("site_plan", re.compile(r"\bSITE PLAN\b", re.I)),
    ("slab_plan", re.compile(r"\bSLAB PLAN\b", re.I)),
    ("roof_plan", re.compile(r"\bROOF PLAN\b", re.I)),
    ("floor_plan", FLOOR_PLAN_PATTERN),
    ("elevations", re.compile(r"\bELEVATIONS?\b", re.I)),
    ("sections", re.compile(r"\bSECTIONS?\b", re.I)),
    ("window_schedule", re.compile(r"\bWINDOW\s*&\s*GLASS DOOR SCHEDULE\b", re.I)),
    ("services_plan", re.compile(r"\bCEILING/LIGHTING", re.I)),
]

REVIEW_DETECTIONS = [
    ("survey", re.compile(r"\b(?:DETAIL(?:ED)?\s*)?SURVEY\b|\bCONTOUR\s+PLAN\b|\bPLAN\s+OF\s+DETAIL\s+AND\s+LEVELS\b", re.I)),
    ("site_plan", re.compile(r"\bSITE\s+PLAN\b", re.I)),
    ("floor_plan", FLOOR_PLAN_PATTERN),
    ("roof_plan", re.compile(r"\bROOF\s+PLAN\b", re.I)),
    ("elevations", re.compile(r"\bELEVATIONS?\b", re.I)),
    ("window_schedule", re.compile(r"WINDOW(?:\s*&\s*GLASS\s+DOOR)?\s+SCHEDULE", re.I)),
    ("door_schedule", re.compile(r"DOOR\s*SCHEDULE", re.I)),
]


def clean_text(text: str) -> str:
    return text.replace("\x00", " ").replace("�", " ")


UNIT_NUMBERS = {word: index for index, word in enumerate(
    ("one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"), 1)}
UNIT_VALUE = r"(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten)"
UNIT_PLAN_LABEL = re.compile(
    rf"\b(?P<floor>{FLOOR_LEVEL_LABEL})(?:\s+FLOOR)?(?:\s+PLAN)?\s+"
    rf"(?:UNIT\s*|U\s*)(?P<unit>{UNIT_VALUE})\b", re.I)


def unit_plan_areas(page, page_number: int) -> list[dict]:
    """Read labelled plan regions; never infer unit identity from page order."""
    text = page.extract_text() or ''
    if re.search(r'\bFSR\s+CALCULATION', text, re.I) and not re.search(r'\bFLOOR\s+PLANS?\b', text, re.I):
        return []  # Area-calculation diagrams are not construction Trace plans.
    labels = page.search(UNIT_PLAN_LABEL) or []
    scales = page.search(r'\bSCALE\s*1\s*[:/]\s*(\d+)\b', regex=True, case=False) or []
    areas = []
    for label in labels:
        centre_x = (label['x0'] + label['x1']) / 2
        nearby_scale = next((scale for scale in scales
            if 0 <= scale['top'] - label['bottom'] <= 35
            and abs((scale['x0'] + scale['x1']) / 2 - centre_x) < 100), None)
        if nearby_scale is None:
            continue  # Index entries and elevation RL labels are not plan regions.
        match = UNIT_PLAN_LABEL.search(label["text"])
        if not match:
            continue
        raw_unit = match.group("unit").lower()
        unit = int(raw_unit) if raw_unit.isdigit() else UNIT_NUMBERS[raw_unit]
        level_id, level_name, _, _ = level_from_title(match.group("floor"), {}, {})
        areas.append({
            "id": f"page-{page_number}-unit-{unit}-{level_id}",
            "unit_id": f"unit-{unit}", "unit_name": f"Unit {unit}",
            "level_id": level_id, "level_name": level_name,
            "plan_page": page_number, "source_label": label["text"],
            "scale_denominator": int(re.search(r'[:/]\s*(\d+)', nearby_scale['text']).group(1)),
            "label_bbox_points": [label[key] for key in ("x0", "top", "x1", "bottom")],
            "review_state": "unreviewed", "alignment_state": "requires_registration",
        })
    # Repeated unit/floor labels can indicate several views, so retain them
    # for review rather than silently deduplicating by floor or unit alone.
    if len(areas) > 1:
        centres = [(a["label_bbox_points"][0] + a["label_bbox_points"][2]) / 2 for a in areas]
        tops = [a["label_bbox_points"][1] for a in areas]
        if max(tops) - min(tops) < 20 and len(set(round(x, 1) for x in centres)) == len(areas):
            ordered = sorted(zip(centres, areas), key=lambda pair: pair[0])
            cuts = [0.0] + [(a[0] + b[0]) / 2 for a, b in zip(ordered, ordered[1:])] + [float(page.width)]
            for index, (_, area) in enumerate(ordered):
                area["crop_bbox_points"] = [cuts[index], 0.0, cuts[index + 1], float(page.height)]
                area["crop_state"] = "candidate_requires_review"
        else:
            for area in areas:
                area["crop_state"] = "manual_region_required"
    elif areas:
        areas[0]["crop_bbox_points"] = [0.0, 0.0, float(page.width), float(page.height)]
        areas[0]["crop_state"] = "candidate_requires_review"
    for area in areas:
        bbox = area.get('crop_bbox_points')
        if bbox:
            labels = page.crop(tuple(bbox)).search(r'\bRL\s*(\d{4,6}(?:\.\d+)?)\b', regex=True, case=False) or []
            area['floor_rl_candidates_mm'] = sorted({float(re.search(r'\d{4,6}(?:\.\d+)?', label['text']).group()) for label in labels})
    return areas


def site_dimension_evidence(page, scale):
    """Retain dimension values with checked extension-line endpoints."""
    if not scale or scale <= 0:
        return []
    factor = scale * 25.4 / 72
    rows = []
    lines = page.lines
    for label in page.search(r'\b\d{3,5}\b') or []:
        text = label['text']
        chars = label.get('chars', [])
        if chars and (chars[0].get('matrix', (1,0,0,1,0,0))[0] < 0 or chars[0].get('matrix', (1,0,0,1,0,0))[1] > 0):
            text = text[::-1]
        value = int(text)
        if not 300 <= value <= 30000:
            continue
        cx, cy = (label['x0']+label['x1'])/2, (label['top']+label['bottom'])/2
        candidates = []
        for line in lines:
            horizontal = abs(line['bottom']-line['top']) < 0.1
            vertical = abs(line['x1']-line['x0']) < 0.1
            if not (horizontal or vertical):
                continue
            lo, hi = (line['x0'],line['x1']) if horizontal else (line['top'],line['bottom'])
            fixed = line['top'] if horizontal else line['x0']
            centre, distance = (cx,abs(cy-fixed)) if horizontal else (cy,abs(cx-fixed))
            if not lo <= centre <= hi or distance > 12:
                continue
            crossings = set()
            for other in lines:
                if horizontal and abs(other['x1']-other['x0']) < .1 and other['top']-.1 <= fixed <= other['bottom']+.1:
                    crossing = other['x0']
                elif vertical and abs(other['bottom']-other['top']) < .1 and other['x0']-.1 <= fixed <= other['x1']+.1:
                    crossing = other['top']
                else:
                    continue
                if lo <= crossing <= hi:
                    crossings.add(round(crossing,3))
            crossings = sorted(crossings)
            for i,a in enumerate(crossings):
                for b in crossings[i+1:]:
                    residual = abs((b-a)*factor-value)
                    if a <= centre <= b and residual <= max(12,value*.005):
                        endpoints = [[a,fixed],[b,fixed]] if horizontal else [[fixed,a],[fixed,b]]
                        candidates.append((residual+distance, residual, endpoints))
        if candidates:
            _,residual,endpoints = min(candidates)
            rows.append({'value_mm':value,'label_bbox_points':[label[k] for k in ('x0','top','x1','bottom')],
                         'endpoints_pdf':endpoints,'span_residual_mm':round(residual,3),'review_state':'candidate'})
    return rows


def collect_site_dimensions(document, pages):
    rows = []
    for page in pages:
        scale = page.get('scale_denominator')
        if page.get('role') != 'site_plan' or not scale:
            continue
        for dimension in site_dimension_evidence(document.pages[int(page['page'])-1], scale):
            rows.append(dict(dimension, source_page=page['page'], scale_denominator=scale))
    return rows


def indexed_page_roles(texts: list[str]) -> dict[int, dict]:
    """Use the drawing index as the fast, authoritative page map when present."""
    cover = re.sub(r"\s+", " ", "\n".join(texts[:2]))
    matches = list(re.finditer(r"([A-Z])(\d{2})\s+(.+?)(?=[A-Z]\d{2}\s+|\bFOR\s*:|\Z)", cover, re.I))
    result: dict[int, dict] = {}
    role_patterns = [
        ("site_plan", r"\bSITE\s+PLAN\b"),
        ("floor_plan", r"\bFLOOR\s+PLAN\b"),
        ("elevations", r"\bELEVATIONS?\b"),
        ("roof_plan", r"\bROOF\s+PLAN\b"),
        ("sections", r"\bSECTIONS?\b"),
        ("window_schedule", r"\bWINDOW(?:\s*&\s*GLASS\s+DOOR)?\s+SCHEDULE\b"),
        ("door_schedule", r"\bDOOR\s+SCHEDULE\b"),
        ("survey", r"\b(?:DETAIL(?:ED)?\s*)?SURVEY\b|\bCONTOUR\s+PLAN\b"),
    ]
    for match in matches:
        page_number = int(match.group(2)) + 1
        if not 1 <= page_number <= len(texts):
            continue
        title = re.sub(r"\s+", " ", match.group(3)).strip(" -")
        role = next((name for name, pattern in role_patterns if re.search(pattern, title, re.I)), None)
        if role:
            result[page_number] = {"role": role, "title": title}
    return result


def sheet_title_text(text: str) -> str:
    # Vector PDFs can concatenate title-block values and neighbouring labels:
    # "100Floor Plan2102024", "DateSCALE1 : 100", "Floor PlanDoor Schedule".
    # Restore boundaries only around known sheet titles/scale labels here.
    text = re.sub(r"\bSCALE\s*:\s*", "SCALE ", text, flags=re.I)
    text = re.sub(r"(LOWER|UPPER|GROUND|FIRST|SECOND)\s*LEVEL\s*FLOOR\s*PLAN", r"\1 Level Floor Plan", text, flags=re.I)
    text = re.sub(rf"(?<=\d)(?=(?:{FLOOR_LEVEL_LABEL}\s+)?FLOOR\s+PLAN)", " ", text, flags=re.I)
    text = re.sub(r"(FLOOR\s+PLAN)(?=\d|DOOR\s+SCHEDULE|AREA\s+SCHEDULE)", r"\1 ", text, flags=re.I)
    text = re.sub(r"(?<=\d)(?=(?:OVERALL\s+)?SITE\s+PLAN)", " ", text, flags=re.I)
    text = re.sub(r"(SITE\s+PLAN)(?=\d)", r"\1 ", text, flags=re.I)
    return re.sub(r"(?<=[A-Z])(?=SCALE\s*1\s*[:/])", " ", text, flags=re.I)


def classify(text: str) -> str:
    floor_text = sheet_title_text(text).upper()
    upper = floor_text
    has_scale = bool(re.search(r"\bSCALE\s*1\s*[:/]\s*\d+", upper))
    # OCR title blocks commonly contain a single view title followed by its
    # printed scale. Treat that as stronger evidence than a drawing index,
    # which lists titles without the adjacent scale declaration.
    if re.search(r"\bFLOOR\s+PLAN\b", floor_text) and re.search(r"\bSCALE\s*1\s*[:/]\s*\d+", floor_text):
        return "floor_plan"
    if re.search(r"\bSITE\s+PLAN\b", upper) and has_scale:
        return "site_plan"
    if re.search(r"\bROOF\s+PLAN\b", upper) and has_scale:
        return "roof_plan"
    if re.search(r"\bELEVATIONS?\b", upper) and has_scale:
        return "elevations"
    if re.search(r"\bSECTIONS?\b", upper) and has_scale:
        return "sections"
    if re.search(r"\b(?:DETAIL(?:ED)?\s*)?SURVEY\b|\bCONTOUR\s+PLAN\b|\bPLAN\s+OF\s+DETAIL\s+AND\s+LEVELS\b", upper) and has_scale:
        return "survey"
    # Drawing schedules mention every sheet title. A real sheet repeats its own
    # title in the title block and view label, while the cover only lists it.
    if upper.count("PRESENTATION 3D") >= 2:
        return "presentation"
    repeated = [
        ("site_plan", "SITE PLAN"),
        ("slab_plan", "SLAB PLAN"),
        ("window_schedule", "WINDOW & GLASS DOOR SCHEDULE"),
    ]
    for role, marker in repeated:
        if upper.count(marker) >= 2:
            return role
    floor_titles = [re.sub(r"\s+", " ", value).strip() for value in FLOOR_PLAN_PATTERN.findall(upper)]
    if any(floor_titles.count(title) >= 2 for title in set(floor_titles)):
        return "floor_plan"
    return "supporting"


REVIEW_ROLE_ORDER = ["survey", "site_plan", "floor_plan", "roof_plan", "window_schedule", "door_schedule", "elevations", "sections"]


def load_page_overrides(path: Path | None) -> dict[str, list[str]]:
    if path is None or not path.is_file():
        return {}
    values = json.loads(path.read_text(encoding="utf-8"))
    overrides: dict[str, list[str]] = {}
    for page, raw_roles in dict(values).items():
        roles = [str(role) for role in list(raw_roles or []) if str(role) in REVIEW_ROLE_ORDER]
        overrides[str(int(page))] = list(dict.fromkeys(roles))
    return overrides


def apply_page_override(page_info: dict, selected_roles: list[str]) -> None:
    page_info["detections"] = selected_roles
    page_info["review_state"] = "user_assigned"
    if not selected_roles:
        page_info["role"] = "supporting"
    else:
        page_info["role"] = next((role for role in REVIEW_ROLE_ORDER if role in selected_roles), "supporting")
    page_info["title"] = page_title(page_info.get("text", ""), page_info["role"], page_info["page"])


def page_title(text: str, role: str, number: int) -> str:
    text = sheet_title_text(text)
    patterns = {
        "survey": r"\b(?:DETAIL(?:ED)?\s*)?SURVEY\b|\bCONTOUR\s+PLAN\b|\bPLAN\s+OF\s+DETAIL\s+AND\s+LEVELS\b",
        "floor_plan": FLOOR_PLAN_PATTERN.pattern,
        "site_plan": r"\bSITE PLAN\b",
        "slab_plan": r"\bSLAB PLAN\b",
        "roof_plan": r"\bROOF PLAN\b",
        "window_schedule": r"\bWINDOW\s*&\s*GLASS DOOR SCHEDULE\b",
        "elevations": r"\bELEVATIONS?[^\n]*",
        "sections": r"\bSECTIONS?[^\n]*",
        "services_plan": r"\bCEILING/LIGHTING[^\n]*",
    }
    match = re.search(patterns.get(role, r"$^"), text, re.I)
    return re.sub(r"\s+", " ", match.group(0)).strip().title() if match else f"Page {number}"


def scale_denominator(text: str) -> int | None:
    text=sheet_title_text(text)
    explicit={int(value) for value in re.findall(r'\bSCALE\s*:?\s*1\s*:\s*(\d{1,4})\b',text,re.I)}
    if explicit:return next(iter(explicit)) if len(explicit)==1 else None
    values=set()
    for match in re.finditer(r'(?<![\d.])1\s*:\s*(\d{1,4})\b',text):
        context=text[max(0,match.start()-20):match.end()+20]
        if re.search(r'\b(?:RAMP|GRADIENT|SLOPE|FALL|GRADE)\b',context,re.I):continue
        values.add(int(match[1]))
    return next(iter(values)) if len(values)==1 else None


def display_width_mm(page) -> float:
    width = float(page.mediabox.width)
    height = float(page.mediabox.height)
    if int(page.get("/Rotate", 0) or 0) % 180:
        width, height = height, width
    return round(width * 25.4 / 72.0, 2)


def find_pdftoppm() -> Path:
    home = Path.home()
    candidates = [home / ".cache/codex-runtimes/codex-primary-runtime/dependencies/native/poppler/Library/bin/pdftoppm.exe"]
    candidates += list(home.glob(".cache/codex-runtimes/*/dependencies/native/poppler/Library/bin/pdftoppm.exe"))
    candidates += list(home.glob(".cache/codex-runtimes/*/dependencies/poppler/**/pdftoppm.exe"))
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise RuntimeError("The local PDF renderer is unavailable.")


def find_ocr_python() -> Path | None:
    home = Path.home()
    candidates = [
        home / "Documents/Local AI/SBG Runtime/OCR/Scripts/python.exe",
    ]
    candidates += list(home.glob("Documents/Local AI/**/rapidocr*/Scripts/python.exe"))
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return None


def ocr_pdf_pages(pdf: Path, page_count: int, page_numbers: list[int] | None = None, dpi: int = 200) -> tuple[list[str], list[list[dict]]] | None:
    """Read visually when a PDF's embedded font map returns scrambled text."""
    python = find_ocr_python()
    helper = Path(__file__).with_name("ocr_pdf_pages.py")
    if python is None or not helper.is_file():
        return None

    with tempfile.TemporaryDirectory(prefix="sbg-nathers-ocr-") as folder:
        folder_path = Path(folder)
        images: list[Path] = []
        selected = page_numbers or list(range(1, page_count + 1))
        for page_number in selected:
            image = folder_path / f"page-{page_number:02d}.png"
            render_page(pdf, page_number, image, dpi=dpi)
            images.append(image)
        output = folder_path / "ocr.json"
        subprocess.run(
            [str(python), str(helper), str(output), *map(str, images)],
            check=True,
            capture_output=True,
            creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0),
        )
        values = json.loads(output.read_text(encoding="utf-8"))
        texts: list[str] = [""] * page_count
        items_by_page: list[list[dict]] = [[] for _ in range(page_count)]
        for page_number, value in zip(selected, values):
            if isinstance(value, dict):
                texts[page_number - 1] = str(value.get("text") or "")
                items_by_page[page_number - 1] = list(value.get("items") or [])
            else:
                # Backward compatibility with packets produced by the earlier
                # text-only OCR helper.
                texts[page_number - 1] = str(value or "")
        return texts, items_by_page


def cached_ocr_pdf_pages(pdf: Path, page_count: int, output_dir: Path, page_numbers: list[int] | None = None, dpi: int = 200) -> tuple[list[str], list[list[dict]]] | None:
    cache_path = output_dir / "ocr-pages-cache.json"
    selected = page_numbers or list(range(1, page_count + 1))
    source = {"path": str(pdf), "size": pdf.stat().st_size, "modified_ns": pdf.stat().st_mtime_ns, "pages": page_count, "ocr_pages": selected, "ocr_schema": 3, "dpi": dpi}
    if cache_path.is_file():
        try:
            cached = json.loads(cache_path.read_text(encoding="utf-8"))
            if cached.get("source") == source:
                return list(cached.get("texts") or []), list(cached.get("items_by_page") or [])
        except (OSError, json.JSONDecodeError, TypeError):
            pass

    result = ocr_pdf_pages(pdf, page_count, selected, dpi=dpi)
    if result:
        texts, items_by_page = result
        cache_path.write_text(
            json.dumps({"source": source, "texts": texts, "items_by_page": items_by_page}),
            encoding="utf-8",
        )
    return result


def render_page(pdf: Path, page_number: int, destination: Path, dpi: int = 150, crop=None) -> None:
    renderer = find_pdftoppm()
    prefix = destination.with_suffix("")
    crop_args = []
    if crop:
        x0, y0, x1, y1 = crop
        crop_args = ['-x', str(round(x0 * dpi / 72)), '-y', str(round(y0 * dpi / 72)),
                     '-W', str(round((x1 - x0) * dpi / 72)), '-H', str(round((y1 - y0) * dpi / 72))]
    subprocess.run(
        [str(renderer), "-f", str(page_number), "-l", str(page_number), "-singlefile", "-png", "-r", str(dpi), *crop_args, str(pdf), str(prefix)],
        check=True,
        capture_output=True,
        creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0),
    )


def render_review_thumbnails(pdf: Path, page_count: int, destination: Path) -> list[Path]:
    """Render the review strip in one Poppler run and reuse it for page-role edits."""
    destination.mkdir(parents=True, exist_ok=True)
    paths = [destination / f"page-{number:02d}.png" for number in range(1, page_count + 1)]
    cache_path = destination / "render-cache.json"
    source = {"path": str(pdf), "size": pdf.stat().st_size, "modified_ns": pdf.stat().st_mtime_ns, "pages": page_count, "dpi": 90}
    if cache_path.is_file() and all(path.is_file() for path in paths):
        try:
            if json.loads(cache_path.read_text(encoding="utf-8")) == source:
                return paths
        except (OSError, json.JSONDecodeError):
            pass
    with tempfile.TemporaryDirectory(prefix="sbg-review-pages-") as folder:
        prefix = Path(folder) / "page"
        subprocess.run(
            [str(find_pdftoppm()), "-png", "-r", "90", str(pdf), str(prefix)],
            check=True,
            capture_output=True,
            creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0),
        )
        rendered = sorted(Path(folder).glob("page-*.png"), key=lambda path: int(path.stem.rsplit("-", 1)[-1]))
        if len(rendered) != page_count:
            raise RuntimeError("The drawing review pages could not be rendered.")
        for source_path, destination_path in zip(rendered, paths):
            shutil.copyfile(source_path, destination_path)
    cache_path.write_text(json.dumps(source), encoding="utf-8")
    return paths


def canonical_level_label(label: str) -> str:
    upper = re.sub(r"\s+", " ", label.upper()).strip()
    if upper.startswith(("LOWER", "GROUND")):
        return "GROUND"
    if upper.startswith("FIRST") or upper == "LEVEL 1":
        return "FIRST"
    if upper.startswith("SECOND") or upper == "LEVEL 2":
        return "SECOND"
    if upper.startswith("UPPER"):
        return "UPPER"
    return upper


def ffl_values(all_text: str) -> dict[str, float]:
    values: dict[str, float] = {}
    for label, metres in re.findall(r"\b(LOWER|GROUND|FIRST|SECOND|UPPER|STEPPED|LEVEL\s+\d+)\s+(?:FLOOR\s+)?F\.F\.L\.\s*(-?\d+(?:\.\d+)?)\s*m", all_text, re.I):
        values[canonical_level_label(label)] = float(metres) * 1000.0
    # Many residential sets use survey RLs instead of an explicit F.F.L.
    # label, for example "Ground Level RL 54.972" and "Level 1 RL 57.822".
    for label, metres in re.findall(
        r"\b(GROUND|LOWER|FIRST|SECOND|UPPER|LEVEL\s+\d+)\s+(?:FLOOR\s+)?(?:LEVEL\s+)?RL\s*(-?\d+(?:\.\d+)?)",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    for label, metres in re.findall(
        r"\b(GROUND\s+LEVEL|LOWER\s+LEVEL|FIRST\s+LEVEL|SECOND\s+LEVEL|UPPER\s+LEVEL|LEVEL\s+\d+)\s+(-?\d+(?:\.\d+)?)\s*m\s+RL\b",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    # Revit title text commonly extracts without spaces, for example
    # "RLGround Level54.800 m" and "RLLevel 157.870 m".
    for label, metres in re.findall(
        r"RL\s*(GROUND\s+LEVEL|LOWER\s+LEVEL|FIRST\s+LEVEL|SECOND\s+LEVEL|UPPER\s+LEVEL|LEVEL\s+[1-4])\s*(-?\d+(?:\.\d+)?)\s*m",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    return values


def fcl_values(all_text: str) -> dict[str, float]:
    values: dict[str, float] = {}
    for label, metres in re.findall(r"\b(LOWER|GROUND|FIRST|SECOND|UPPER|STEPPED|LEVEL\s+\d+)\s+(?:FLOOR\s+)?F\.C\.L\.\s*(-?\d+(?:\.\d+)?)\s*m", all_text, re.I):
        values[canonical_level_label(label)] = float(metres) * 1000.0
    for label, metres in re.findall(
        r"\b(GROUND|LOWER|FIRST|SECOND|UPPER|LEVEL\s+\d+)\s+(?:FLOOR\s+)?(?:LEVEL\s+)?CEILING\s+RL\s*(-?\d+(?:\.\d+)?)",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    for label, metres in re.findall(
        r"\b(GROUND\s+LEVEL|LOWER\s+LEVEL|FIRST\s+LEVEL|SECOND\s+LEVEL|UPPER\s+LEVEL|LEVEL\s+\d+)\s+CEILING\s+(-?\d+(?:\.\d+)?)\s*m\s+RL\b",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    for label, metres in re.findall(
        r"RL\s*(GROUND\s+LEVEL|LOWER\s+LEVEL|FIRST\s+LEVEL|SECOND\s+LEVEL|UPPER\s+LEVEL|LEVEL\s+[1-4])\s+CEILING\s*(-?\d+(?:\.\d+)?)\s*m",
        all_text,
        re.I,
    ):
        values.setdefault(canonical_level_label(label), float(metres) * 1000.0)
    return values


def level_from_title(title: str, ffl: dict[str, float], fcl: dict[str, float]) -> tuple[str, str, float, float]:
    upper = title.upper()
    title_label = re.search(FLOOR_LEVEL_LABEL, upper, re.I)
    label = canonical_level_label(title_label.group(0)) if title_label else "GROUND"
    name = re.sub(r"(?:^|\s+)FLOOR\s+PLAN\b", "", title, flags=re.I).strip().title()
    name = label.title() if not name else name
    datum = ffl.get(label, 0.0)
    wall_height = max(1.0, fcl.get(label, datum + 2400.0) - datum)
    identifier = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "level"
    return identifier, name, datum, wall_height


def _clockwise_from_page_up(box: list[list[float]]) -> float | None:
    if len(box) < 2:
        return None
    dx = float(box[1][0]) - float(box[0][0])
    dy = float(box[1][1]) - float(box[0][1])
    if math.hypot(dx, dy) < 4.0:
        return None
    return math.degrees(math.atan2(dx, -dy)) % 360.0


def _angle_gap(first: float, second: float) -> float:
    return abs((first - second + 180.0) % 360.0 - 180.0)


def _survey_bearing(value: str) -> dict | None:
    compact = re.sub(r"\s+", "", value.upper()).replace("º", "°")
    match = re.fullmatch(r"(\d{1,3})[°O](\d{2})(\d{2})", compact)
    if not match:
        match = re.fullmatch(r"(\d{1,3})[°O](\d{1,2})['’′]?(\d{1,2})(?:[\"″])?", compact)
    if not match:
        return None
    degrees, minutes, seconds = map(int, match.groups())
    if degrees > 359 or minutes > 59 or seconds > 59:
        return None
    return {
        "text": value,
        "degrees": degrees,
        "minutes": minutes,
        "seconds": seconds,
        "decimal_degrees": degrees + minutes / 60.0 + seconds / 3600.0,
    }


def north_from_plan_ocr(items: list[dict]) -> dict | None:
    """Calculate plan north from a survey bearing and cross-check its NORTH axis."""
    north_axes: list[float] = []
    for item in items:
        if re.fullmatch(r"\s*NORTH\s*", str(item.get("text") or ""), re.I):
            direction = _clockwise_from_page_up(list(item.get("box") or []))
            if direction is not None:
                # OCR boxes reveal the north-axis angle but do not reliably
                # reveal which end carries the arrowhead.
                north_axes.extend([direction, (direction + 180.0) % 360.0])

    bearing_matches: list[dict] = []
    for item in items:
        bearing = _survey_bearing(str(item.get("text") or ""))
        line_direction = _clockwise_from_page_up(list(item.get("box") or []))
        if bearing is None or line_direction is None:
            continue
        for reversed_direction, page_direction in ((False, line_direction), (True, (line_direction + 180.0) % 360.0)):
            candidate = (page_direction - bearing["decimal_degrees"]) % 360.0
            arrow_gap = min((_angle_gap(candidate, axis) for axis in north_axes), default=180.0)
            bearing_matches.append({
                "offset": candidate,
                "arrow_gap": arrow_gap,
                "bearing": bearing,
                "boundary_text_direction_degrees": line_direction,
                "boundary_page_direction_degrees": page_direction,
                "boundary_reversed": reversed_direction,
                "ocr_confidence": float(item.get("confidence") or 0.0),
            })

    if bearing_matches:
        # Prefer agreement with the printed north axis, then the higher OCR
        # confidence. A remaining 180-degree ambiguity is presented to the
        # user through the editable bearing panel rather than hidden.
        best = min(
            bearing_matches,
            key=lambda match: (
                round(match["arrow_gap"], 3),
                min(match["offset"], 360.0 - match["offset"]),
                -match["ocr_confidence"],
            ),
        )
        return {
            "degrees_clockwise_from_page_up": round(best["offset"], 1),
            "source": "survey_bearing",
            "confidence": round(min(0.99, 0.70 + best["ocr_confidence"] * 0.25), 2),
            "review_state": "auto_detected_review_required",
            "selected_bearing": best["bearing"],
            "boundary_text_direction_degrees": round(best["boundary_text_direction_degrees"], 3),
            "boundary_page_direction_degrees": round(best["boundary_page_direction_degrees"], 3),
            "boundary_reversed": best["boundary_reversed"],
            "north_arrow_axis_gap_degrees": round(best["arrow_gap"], 1) if north_axes else None,
        }

    if north_axes:
        marker = min(north_axes, key=lambda value: min(value, 360.0 - value))
        return {
            "degrees_clockwise_from_page_up": round(marker, 1),
            "source": "north_arrow_axis_only",
            "confidence": 0.60,
            "review_state": "manual_bearing_required",
        }
    return None


def project_fields(text: str, pdf: Path, north_offset_degrees: float | None = None) -> dict:
    design = re.search(r"DESIGN TYPE:\s*(?:PK\s*BM\s*)?([^\n]+)", text, re.I)
    plan_set = re.search(r"\bPlan set\s+([A-Za-z0-9_-]+)", text, re.I)
    is_house = bool(re.search(r"\bHOUSE\b", design.group(1), re.I)) if design else True
    project_title = re.search(r"\bProject\s*:\s*([^\n]+)", text, re.I)
    project_name = re.sub(r"\s+", " ", project_title.group(1)).strip() if project_title else ""
    project_name = re.split(r"\s+At\s+(?:Lot\b|No\.?\b)", project_name, maxsplit=1, flags=re.I)[0].strip()
    if not project_name or "DESCRIPTIONDATE" in re.sub(r"\s+", "", project_name.upper()) or project_name.upper().startswith("COVER SHEET"):
        heading = re.search(r"\b(PROPOSED\s+(?:NEW\s+)?(?:RESIDENCE|DWELLING|HOUSE))\b", text, re.I)
        project_name = re.sub(r"\s+", " ", heading.group(1)).strip().title() if heading else ""
    client = re.search(r"(?<!\w)(?:FOR|CLIENT)\s*:[ \t]*([^\n]+)", text, re.I)
    client_name = re.split(r"\s{2,}|\b(?:Drawn by|Sheet Size|Project No|Date)\b", client.group(1), maxsplit=1, flags=re.I)[0].strip() if client else None
    if client_name and re.match(r"Project\s*:", client_name, re.I):
        # Embedded title text may concatenate the label with the entire block.
        named_client = re.search(
            r"(?<![A-Z])((?:Mr|Mrs|Ms|Dr)\.?\s+(?:&\s*(?:Mr|Mrs|Ms|Dr)\.?\s+)?"
            r"[A-Z][A-Za-z'\-]*(?:[ \t]+[A-Z][A-Za-z'\-]*){0,4})(?=\s*SCALE(?=\b|\d))",
            client_name,
        )
        client_name = named_client.group(1).strip() if named_client else None
    if client_name and client_name.upper() in {"INFORMATION", "CONSTRUCTION", "SCALES:"}:
        client_name = None
    if not client_name or not re.search(r"[A-Za-z]", client_name):
        client_name = client_from_pdf(pdf)
    fields = {
        "project_name": project_name or (f"Plan Set {plan_set.group(1)}" if plan_set else pdf.stem),
        "client_name": client_name,
        "building_type": "Detached house" if is_house else "",
        "ncc_class": "1a" if is_house else "",
        "north_offset_degrees": north_offset_degrees,
        "default_window_frame_type": "aluminium" if re.search(r"ALUMINIUM FRAME", text, re.I) else None,
        "default_window_frame_finish": "Powdercoat medium" if re.search(r"POWDERCOATED ALUMINIUM", text, re.I) else None,
        "default_window_glazing_layers": "Single glazed" if re.search(r"SINGLE GLAZED", text, re.I) else None,
        "default_window_glass_type": "Low-E" if re.search(r"LOW E", text, re.I) else None,
        "default_window_solar_gain": "High" if re.search(r"HIGH SOLAR GAIN", text, re.I) else None,
    }
    address = re.search(
        r"\b(?:LOT\s*)?(\d{1,5})\s*([A-Z][A-Z '\-]*?)(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)\s*\n?\s*([A-Z][A-Z ]*?)\s*(VIC|NSW|QLD|SA|WA|TAS|NT|ACT)\s*(\d{4})\b",
        text,
        re.I,
    )
    if address:
        lot_or_number, street, street_type, suburb, state, postcode = address.groups()
        prefix = "Lot " if re.search(r"\bLOT\s*" + re.escape(lot_or_number), address.group(0), re.I) else ""
        fields.update({
            "street_address": f"{prefix}{lot_or_number} {street.strip()} {street_type}".title(),
            "suburb": suburb.strip().title(),
            "state": state.upper(),
            "postcode": postcode,
        })
    else:
        plan_address = re.search(r"\bAT\s*:\s*(\d+\s+[A-Z][A-Z '\-]*?\b(?:PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE))[^\n]*\n\s*([A-Z][A-Z ]*?)\s+LOT\s+\d+", text, re.I)
        if plan_address:
            fields.update(street_address=plan_address.group(1).strip().title(), suburb=plan_address.group(2).strip().title())
        property_address = re.search(
            r"Property\s+Add(?:ress|ross)\s+(\d{1,5})\s*([A-Z][A-Z '\-]*?)\s*"
            r"(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)\s*,?\s*"
            r"([A-Z][A-Z ]*?)\s*(VIC|NSW|QLD|SA|WA|TAS|NT|ACT)\.?\s*(\d{4})",
            text,
            re.I,
        )
        if property_address:
            number, street, street_type, suburb, state, postcode = property_address.groups()
            fields.update({
                "street_address": f"{number} {street.strip()} {street_type}".title(),
                "suburb": re.sub(r"\s+", " ", suburb).strip().title(),
                "state": state.upper(),
                "postcode": postcode,
            })
        # Residential title blocks often split the street number from the
        # street and omit state/postcode. Prefer the complete printed address
        # over a filename or a lone suburb token.
        address_line = re.search(
            r"\b(\d{1,5})[ \t]+([A-Z][A-Z '\-]*?)[ \t]+"
            r"(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)"
            r"\s*[,\n]\s*([A-Z][A-Z ]{2,})",
            text,
            re.I,
        )
        if not address_line:
            street_line = re.search(
                r"\b([A-Z][A-Z '\-]*?)[ \t]+"
                r"(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)"
                r"\s*[,\n]\s*([A-Z][A-Z ]{2,})",
                text,
                re.I,
            )
            if street_line:
                preceding = text[max(0, street_line.start() - 280):street_line.start()]
                printed_numbers = re.findall(r"\bNo\.?\s*(\d{1,5})\b", preceding, re.I)
                if printed_numbers:
                    address_line = (printed_numbers[-1], *street_line.groups())
        if address_line and "street_address" not in fields:
            number, street, street_type, suburb = address_line if isinstance(address_line, tuple) else address_line.groups()
            suburb = re.split(r"\n|\b(?:Project|Drawn|Date|Sheet|Scale)\b", suburb, maxsplit=1, flags=re.I)[0]
            fields.update({
                "street_address": f"{number} {street.strip()} {street_type}".title(),
                "suburb": re.sub(r"\s+", " ", suburb).strip(" ,").title(),
            })
        if "street_address" not in fields:
            title_address = re.search(
                r"PROPOSED\s+(?:NEW\s+)?(?:RESIDENCE|DWELLING|HOUSE)\s+AT\s*:\s*No\.?\s*(\d+)\s*"
                r"LOT\s*\d+\s*,?\s*DP\s*\d+\s*([A-Z][A-Z '\-]*?)"
                r"(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)\s*,?\s*([A-Z]+)",
                text,
                re.I | re.S,
            )
            if title_address:
                number, street, street_type, suburb = title_address.groups()
                fields.update({
                    "street_address": f"{number} {street.strip()} {street_type}".title(),
                    "suburb": suburb.title(),
                })
    if not fields.get('street_address'):
        # Title blocks can put No. 40 after the lot/DP, then print the street
        # and suburb together on the next line, with no comma or postcode.
        split_address = re.search(
            r"\bNo\.?[ \t]*(\d{1,5})[ \t]*\n[ \t]*"
            r"([A-Z][A-Z '\-]*?)[ \t]+"
            r"(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)"
            r"[ \t]+([A-Z][A-Z '\-]*?)(?=[ \t]{2,}|\n|$)", text, re.I)
        if split_address:
            number, street, street_type, suburb = split_address.groups()
            fields.update(street_address=f'{number} {street.strip()} {street_type}'.title(),
                          suburb=suburb.strip().title())
    if not fields.get('street_address'):
        compact_address = re.search(
            r"\bLOT\s*\d+\s*,?\s*DP\s*\d+\s*No\.?\s*(\d{1,5})\s*"
            r"([A-Z][A-Z '\-]*?)(PLACE|STREET|ROAD|AVENUE|DRIVE|COURT|CRESCENT|WAY|PARADE|LANE|CLOSE|TERRACE)"
            r"\s*,\s*([A-Z][A-Z '\-]*?)(?=\d|\n|$)", text, re.I)
        if compact_address:
            number, street, street_type, suburb = compact_address.groups()
            fields.update(street_address=f'{number} {street.strip()} {street_type}'.title(),
                          suburb=suburb.strip().title())
    lot_dp = re.search(r"\bLOT\s*(\d+)\s*,?\s*DP\s*(\d+)\b", text, re.I)
    if lot_dp:
        fields["lot"] = lot_dp.group(1)
        fields["deposited_plan"] = lot_dp.group(2)
    # SBG names every job from its street address. Drawing titles such as
    # "Proposed Residence" describe the work, not the project identity.
    if fields.get("street_address"):
        fields["project_name"] = fields["street_address"]
    return {key: re.sub(r"\s+", " ", value).strip() if isinstance(value, str) else value for key, value in fields.items()}


def basix_evidence(text: str, site_text: str) -> dict:
    """Capture BASIX-relevant drawing facts once for later report reuse."""
    evidence: dict[str, object] = {}
    site_area = re.search(r"\bAREA\s+(\d+(?:\.\d+)?)\s*m", site_text, re.I)
    if not site_area:
        site_area = re.search(r"\bLOT\s+\d+\s+(\d+(?:\.\d+)?)\s*(?:SQ\.?\s*M|M[²2])", site_text, re.I)
    footprint = re.search(r"BUILDING FOOTPRINT\s+(\d+(?:\.\d+)?)\s*sqm", site_text, re.I)
    bedrooms = re.search(r"DESIGN TYPE:[^\n]*?\b(\d+)\s*BEDROOM", text, re.I)
    landscape = re.search(r"(?:LANDSCAPE|LANDSCAPED)\s+AREA\s+(\d+(?:\.\d+)?)\s*(?:m|sqm)", text, re.I)
    tank = re.search(r"(?:RAINWATER\s+TANK[^\n\d]{0,30}(\d[\d,]*)\s*L|(?:MIN(?:IMUM)?\s*)?(\d[\d,]*)\s*L(?:ITRE)?S?[^\n]{0,30}RAINWATER\s+TANK)", text, re.I)
    if site_area:
        evidence["site_area_m2"] = float(site_area.group(1))
    if footprint:
        evidence["building_footprint_m2"] = float(footprint.group(1))
    if bedrooms:
        evidence["bedrooms"] = int(bedrooms.group(1))
    if landscape:
        evidence["landscaped_area_m2"] = float(landscape.group(1))
    if tank:
        evidence["rainwater_tank_l"] = int((tank.group(1) or tank.group(2)).replace(",", ""))
    if re.search(r"SOLAR\s+(?:HOT WATER|HWS)", text, re.I):
        evidence["hot_water_system"] = "Solar hot water with gas boost" if re.search(r"GAS\s+BOOST", text, re.I) else "Solar hot water"
    if re.search(r"DUCTED\s+GAS\s+HEATER", text, re.I):
        evidence["heating_system"] = "Ducted gas heating"
    if re.search(r"SPLIT\s+A/C", text, re.I):
        evidence["cooling_system"] = "Split-system air conditioning"
    if re.search(r"EXHAUST\s+FAN", text, re.I):
        evidence["ventilation"] = "Mechanical exhaust fans shown on drawings"
    if re.search(r"GAS\s+(?:COOKTOP|EXTERNAL GAS POINT)", text, re.I):
        evidence["cooking_fuel"] = "Gas"
    if re.search(r"LED\s+DOWNLIGHT", text, re.I):
        evidence["lighting"] = "LED downlights"
    if re.search(r"SOLAR\s+PV\s+PANELS", text, re.I):
        evidence["solar_pv_present"] = True
    if re.search(r"BATTERY\s+STORAGE", text, re.I):
        evidence["battery_present"] = True
    evidence["review_state"] = "unreviewed"
    return evidence


def schedule_table_sections(document, heading: str, stop_heading: str | None = None) -> list[tuple[int, str]]:
    """Extract a printed schedule by its heading and column headers.

    Reading the table geometrically avoids OCR's tendency to return an entire
    column before the next column. It also works when a schedule shares a page
    with the floor plan.
    """
    sections: list[tuple[int, str]] = []
    wanted = re.sub(r"\s+", " ", heading.upper()).strip()
    stop = re.sub(r"\s+", " ", stop_heading.upper()).strip() if stop_heading else None
    for page_number, page in enumerate(document.pages, start=1):
        words = page.extract_words(use_text_flow=False, keep_blank_chars=False)
        lines: list[list[dict]] = []
        for word in sorted(words, key=lambda item: (float(item["top"]), float(item["x0"]))):
            line = next((row for row in lines if abs(float(row[0]["top"]) - float(word["top"])) <= 3.0), None)
            if line is None:
                line = []
                lines.append(line)
            line.append(word)
            line.sort(key=lambda item: float(item["x0"]))
        labelled = [(row, re.sub(r"\s+", " ", " ".join(item["text"] for item in row).upper()).strip()) for row in lines]
        heading_row = next((row for row, label in labelled if wanted in label), None)
        if not heading_row:
            continue
        heading_top = min(float(item["top"]) for item in heading_row)
        header_row = next(
            (row for row, label in labelled if heading_top <= float(row[0]["top"]) <= heading_top + 80.0 and all(token in label for token in ("MARK", "HEIGHT", "WIDTH"))),
            None,
        )
        if not header_row:
            continue
        marks = [item for item in header_row if item["text"].strip().upper() == "MARK"]
        mark_word = marks[0] if marks else None
        right = float(page.width) - 3.0
        if len(marks)>1:
            heading_word = next((item for item in heading_row if item["text"].strip().upper()==wanted.split()[0]),None)
            if heading_word:
                heading_x=float(heading_word["x0"])
                mark_word=next((item for item in reversed(marks) if float(item["x0"])<=heading_x),marks[0])
                following=[float(item["x0"]) for item in marks if float(item["x0"])>float(mark_word["x0"])]
                if following:
                    right=min(following)-6.0
        x0 = max(0.0, float(mark_word["x0"] if mark_word else min(float(item["x0"]) for item in header_row)) - 6.0)
        bottom = float(page.height)
        if stop:
            stop_row = next(
                (row for row, label in labelled if float(row[0]["top"]) > heading_top and stop in label),
                None,
            )
            if stop_row:
                bottom = min(float(item["top"]) for item in stop_row) - 3.0
        crop = page.crop((x0, max(0.0, heading_top - 4.0), right, bottom))
        extracted = crop.extract_text(x_tolerance=2, y_tolerance=3) or ""
        if extracted:
            sections.append((page_number, extracted))
    return sections


def unit_schedule_rows(page_texts, document, kind):
    if document is None:
        return [], set()
    rows, parsed_pages = [], set()
    heading_pattern = rf'\b{kind} Schedule\s+(?:Unit\s*|U\s*)({UNIT_VALUE})\b'
    row_pattern = re.compile(rf'^\s*(\d{{1,3}})\s+(?:U\s*|Unit\s*)({UNIT_VALUE})\s+(\d{{3,4}})\s+(\d{{3,4}})\s+(.+?)\s*$', re.I)
    for page_number, _ in page_texts:
        page = document.pages[page_number - 1]
        headings = page.search(heading_pattern, regex=True, case=False) or []
        for heading in headings:
            centre = (heading['x0'] + heading['x1']) / 2
            borders = [edge['x0'] for edge in page.edges if abs(edge['x0'] - edge['x1']) < 0.5
                       and edge['top'] <= heading['top'] + 10 <= edge['bottom']]
            left = max((x for x in borders if x < heading['x0']), default=max(0, heading['x0'] - 30))
            right = min((x for x in borders if x > heading['x1']), default=min(page.width, heading['x1'] + 30))
            bottom = min((other['top'] for other in headings if other['top'] > heading['bottom']
                          and abs((other['x0'] + other['x1']) / 2 - centre) < 50), default=page.height)
            section = page.crop((left, heading['top'], right, bottom)).extract_text() or ''
            for line in section.splitlines():
                match = row_pattern.match(line)
                if not match:
                    continue
                mark, raw_unit, height, width, detail = match.groups()
                unit = int(raw_unit) if raw_unit.isdigit() else UNIT_NUMBERS[raw_unit.lower()]
                row = {'unit_id': f'unit-{unit}', 'unit_name': f'Unit {unit}',
                       'opening_height_mm': int(height), 'opening_width_mm': int(width),
                       'source_pages': [page_number], 'review_state': 'unreviewed'}
                if kind == 'Window':
                    row.update(name=f'W{int(mark)} U{unit}', level=None, room=None,
                               operation='Schedule model', model=detail.strip().upper(), count=1,
                               head_height_mm=None, frame=None, glazing=None,
                               review_state='head_height_required')
                else:
                    row.update(mark=f'D{int(mark)} U{unit}', description=detail.strip())
                rows.append(row)
                parsed_pages.add(page_number)
    return rows, parsed_pages


def window_schedule(page_texts: list[tuple[int, str]], document=None, multi_dwelling=False) -> list[dict]:
    from headed_schedules import opening_rows
    headed, headed_pages = opening_rows(page_texts, document, 'Window') if not multi_dwelling else ([], set())
    if headed_pages:
        return headed + window_schedule([(n, t) for n, t in page_texts if n not in headed_pages], document)
    if not multi_dwelling and document is not None:
        active_pages={number for number,_ in page_texts}
        sections=[row for row in schedule_table_sections(document,'Window Schedule','Door Schedule') if row[0] in active_pages]
        numbered,owned=numbered_metric_rows(sections,'Window')
        if owned:
            return numbered + window_schedule([(n,t) for n,t in page_texts if n not in owned],document)
    unit_rows, unit_pages = unit_schedule_rows(page_texts, document, 'Window') if multi_dwelling else ([], set())
    if unit_pages:
        return unit_rows + window_schedule([(n, t) for n, t in page_texts if n not in unit_pages])
    # The schedule's vector text is regular enough to recover one audited row
    # per opening. Wrapped material notes are intentionally normalised.
    pattern = re.compile(
        r"(?P<name>\d{4}(?:DH|FG)?|\d{4}\s+SGD)\s+"
        r"(?P<level>LOWER F\.F\.L\.|STEPPED F\.F\.L\.|FIRST FLOOR\s+F\.F\.L\.)\s+"
        r"(?P<room>[A-Z0-9 '\-/]+?)\s+"
        r"(?P<operation>SINGLE SLIDE|DOUBLE HUNG|SLIDING GLASS DOOR|FIXED GLASS)\s+"
        r"(?P<count>\d+)\s+(?P<height>\d+)\s+(?P<width>\d+)\s+(?P<head>\d+)\s+"
        r"POWDERCOATED ALUMINIUM FRAME\s+SINGLE GLAZED HIGH SOLAR GAIN LOW E GLASS",
        re.I,
    )
    candidates = []
    if document is not None:
        for page_number, _text in page_texts:
            layout = document.pages[page_number - 1].extract_text(layout=True, x_density=7.25, y_density=13) or ""
            start = layout.lower().find("window schedule")
            stop = layout.lower().find("door schedule", start + 1) if start >= 0 else -1
            if start < 0:
                continue
            section = layout[start:stop if stop >= 0 else None]
            for mark, height, width, model in re.findall(
                r"(?m)(?<!\d)(\d{1,3})\s+(\d{3,4})\s+(\d{3,4})\s+([A-Za-z][A-Za-z0-9.]+)",
                section,
            ):
                candidates.append({
                    "name": f"W{int(mark)}", "level": None, "room": None,
                    "operation": "Schedule model", "model": model.upper(), "count": 1,
                    "opening_height_mm": int(height), "opening_width_mm": int(width),
                    "head_height_mm": None, "frame": None, "glazing": None,
                    "source_pages": [page_number], "review_state": "head_height_required",
                })
    geometric_sections = schedule_table_sections(document, "Window Schedule", "Door Schedule") if document is not None else []
    geometric_sections = [(number,section) for number,section in geometric_sections if number in {n for n,_ in page_texts}]
    geometric_pages = {page_number for page_number, _section in geometric_sections}
    if geometric_sections:
        for page_number, section in geometric_sections:
            for match in re.finditer(
                r"(?m)^\s*(?P<mark>\d{1,3})\s+(?P<height>\d{3,4})\s+(?P<width>\d{3,4})\s+(?P<model>[A-Za-z0-9][A-Za-z0-9._-]*)\s*$",
                section,
            ):
                candidates.append({
                    "name": f"W{match.group('mark')}", "level": None, "room": None,
                    "operation": "Schedule model", "model": match.group("model").upper(), "count": 1,
                    "opening_height_mm": int(match.group("height")),
                    "opening_width_mm": int(match.group("width")), "head_height_mm": None,
                    "frame": None, "glazing": None, "source_pages": [page_number],
                    "review_state": "head_height_required",
                })
    for page_number, text in page_texts:
        # Always keep the text parser as a fallback. Some combined window and
        # glass-door schedules are detected geometrically but use a different
        # column layout, so the geometric pass can legitimately return zero
        # rows while the regular vector text remains complete.
        for match in pattern.finditer(re.sub(r"\s+", " ", text)):
            values = match.groupdict()
            candidates.append({
                "name": re.sub(r"\s+", " ", values["name"].upper()).strip(),
                "level": re.sub(r"\s+", " ", values["level"]).strip(),
                "room": re.sub(r"\s+", " ", values["room"]).strip().title(),
                "operation": values["operation"].title(),
                "count": int(values["count"]),
                "opening_height_mm": int(values["height"]),
                "opening_width_mm": int(values["width"]),
                "head_height_mm": int(values["head"]),
                "frame": "Powdercoated aluminium",
                "glazing": "Single glazed high solar gain Low-E",
                "source_pages": [page_number],
                "review_state": "unreviewed",
            })

        # Revit-style schedules are often repeated in full on multiple plan
        # sheets. Limit parsing to the Window Schedule block, then merge exact
        # duplicates below instead of counting the repeated table twice.
        for section in re.findall(r"Window Schedule(.*?)(?=Door Schedule|\Z)", text, re.I | re.S):
            for match in re.finditer(
                r"(?m)^\s*(?P<mark>\d{1,3})\s+(?P<height>\d{3,4})\s+(?P<width>\d{3,4})\s+(?P<model>[A-Za-z][A-Za-z0-9._-]*)\s*$",
                section,
            ):
                candidates.append({
                    "name": f"W{match.group('mark')}",
                    "level": None,
                    "room": None,
                    "operation": "Schedule model",
                    "model": match.group("model").upper(),
                    "count": 1,
                    "opening_height_mm": int(match.group("height")),
                    "opening_width_mm": int(match.group("width")),
                    "head_height_mm": None,
                    "frame": None,
                    "glazing": None,
                    "source_pages": [page_number],
                    "review_state": "head_height_required",
                })
            compact = re.sub(r"\s+", " ", section)
            for match in re.finditer(r"(?<!\d)(?P<mark>\d{1,3})\s+(?P<height>\d{3,4})\s+(?P<width>\d{3,4})\s+(?P<model>[A-Za-z0-9][A-Za-z0-9._-]*)", compact):
                candidates.append({
                    "name": f"W{match.group('mark')}", "level": None, "room": None,
                    "operation": "Schedule model", "model": match.group("model").upper(), "count": 1,
                    "opening_height_mm": int(match.group("height")),
                    "opening_width_mm": int(match.group("width")), "head_height_mm": None,
                    "frame": None, "glazing": None, "source_pages": [page_number],
                    "review_state": "head_height_required",
                })

    rows_by_name: dict[str, dict] = {}
    for candidate in candidates:
        name = candidate["name"]
        existing = rows_by_name.get(name)
        if not existing:
            rows_by_name[name] = candidate
            continue
        comparable = ("opening_height_mm", "opening_width_mm", "model", "operation", "count")
        if all(existing.get(key) == candidate.get(key) for key in comparable):
            existing["source_pages"] = sorted(set(existing.get("source_pages", []) + candidate.get("source_pages", [])))
        else:
            existing["review_state"] = "conflicting_duplicate"
            existing.setdefault("conflicts", []).append(candidate)
    return list(rows_by_name.values())


def door_schedule(page_texts: list[tuple[int, str]], document=None, multi_dwelling=False) -> list[dict]:
    """Recover Revit-style door schedule rows and merge repeated tables."""
    from headed_schedules import opening_rows
    headed, headed_pages = opening_rows(page_texts, document, 'Door') if not multi_dwelling else ([], set())
    if headed_pages:
        return headed + door_schedule([(n, t) for n, t in page_texts if n not in headed_pages], document)
    unit_rows, unit_pages = unit_schedule_rows(page_texts, document, 'Door') if multi_dwelling else ([], set())
    if unit_pages:
        return unit_rows + door_schedule([(n, t) for n, t in page_texts if n not in unit_pages])
    pattern = re.compile(
        r"(?<!\d)(?P<mark>\d{1,2})\s+(?P<height>\d{3,4})\s+"
        r"(?P<width>\d{3,4})\s+(?P<description>.*?)"
        r"(?=(?:\s+\d{1,2}\s+\d{3,4}\s+\d{3,4}\s+)|(?:\s+Grand total)|$)",
        re.I,
    )
    candidates = []
    geometric_sections = schedule_table_sections(document, "Door Schedule") if document is not None else []
    geometric_pages = {page_number for page_number, _section in geometric_sections}
    for page_number, section in geometric_sections:
        section = re.split(r"\bGrand total\s*:\s*\d+", section, maxsplit=1, flags=re.I)[0]
        for match in pattern.finditer(re.sub(r"\s+", " ", section).strip()):
            values = match.groupdict()
            candidates.append({
                "mark": f"D{int(values['mark'])}",
                "opening_height_mm": int(values["height"]),
                "opening_width_mm": int(values["width"]),
                "description": re.sub(r"\s+", " ", values["description"]).strip(),
                "source_pages": [page_number], "review_state": "unreviewed",
            })
    for page_number, text in page_texts:
        if page_number in geometric_pages:
            continue
        for section in re.findall(r"Door Schedule(.*?)(?:Grand total\s*:\s*\d+|\Z)", text, re.I | re.S):
            compact = re.sub(r"\s+", " ", section).strip()
            for match in pattern.finditer(compact):
                values = match.groupdict()
                description = re.sub(r"\s+", " ", values["description"]).strip()
                candidates.append({
                    "mark": f"D{int(values['mark'])}",
                    "opening_height_mm": int(values["height"]),
                    "opening_width_mm": int(values["width"]),
                    "description": description,
                    "source_pages": [page_number],
                    "review_state": "unreviewed",
                })

    rows_by_mark: dict[str, dict] = {}
    for candidate in candidates:
        mark = candidate["mark"]
        existing = rows_by_mark.get(mark)
        if not existing:
            rows_by_mark[mark] = candidate
            continue
        signature = (candidate["opening_height_mm"], candidate["opening_width_mm"], re.sub(r"\s+", " ", candidate["description"].upper()).strip())
        existing_signature = (existing["opening_height_mm"], existing["opening_width_mm"], re.sub(r"\s+", " ", existing["description"].upper()).strip())
        if existing_signature == signature:
            existing["source_pages"] = sorted(set(existing["source_pages"] + candidate["source_pages"]))
        else:
            existing["review_state"] = "conflicting_duplicate"
            existing.setdefault("conflicts", []).append(candidate)
    return list(rows_by_mark.values())


FINISH_NAMES = {
    "TILE": "Tiles", "TILES": "Tiles", "CARPET": "Carpet",
    "CONC": "Concrete", "CONC.": "Concrete", "CONCRETE": "Concrete",
    "TIMBER": "Timber", "VINYL": "Vinyl",
}


def _model_point(page, level: dict, x: float, top: float) -> list[float]:
    points_to_mm = float(level["scale_denominator"]) * 25.4 / 72.0
    return [
        round(float(x) * points_to_mm + float(level.get("origin_x_mm", 0.0)), 3),
        round((float(page.height) - float(top)) * points_to_mm + float(level.get("origin_y_mm", 0.0)), 3),
    ]


def _word_centre(word: dict) -> tuple[float, float]:
    return (
        (float(word["x0"]) + float(word["x1"])) / 2.0,
        (float(word["top"]) + float(word["bottom"])) / 2.0,
    )


def unit_plan_evidence(page, area: dict, schedule_rows: list[dict], door_rows: list[dict]) -> dict:
    """Reuse the normal opening reader within one unit's floor region."""
    crop = area['crop_bbox_points']
    region = page.crop(tuple(crop))
    unit = area['unit_id']
    windows = [dict(row, name=re.sub(r'\s+U\d+$', '', row['name'])) for row in schedule_rows if row.get('unit_id') == unit]
    doors = [dict(row, mark=re.sub(r'\s+U\d+$', '', row['mark'])) for row in door_rows if row.get('unit_id') == unit]
    factor = float(area['scale_denominator']) * 25.4 / 72
    level = dict(area, origin_x_mm=-crop[0]*factor, origin_y_mm=crop[1]*factor)
    evidence = plan_evidence(region, level, windows, doors)
    suffix = ' U' + unit.rsplit('-', 1)[-1]
    for callout in evidence['opening_callouts']:
        callout['schedule_code'] += suffix
    for callout in evidence['door_callouts']:
        callout['schedule_mark'] += suffix
    evidence['coordinate_system'] = 'unit_underlay_local_mm'
    return evidence


def plan_evidence(page, level: dict, schedule_rows: list[dict], door_rows: list[dict]) -> dict:
    """Capture reusable plan labels and opening anchors in model coordinates.

    The packet is the durable handoff. The PDF is read once here; downstream
    wall, opening and zone stages consume these coordinates without reopening
    the drawing set.
    """
    words = page.extract_words(use_text_flow=False, keep_blank_chars=False)
    finishes = [word for word in words if word["text"].upper().strip(" ,;:()") in FINISH_NAMES]
    rooms = []

    for index, word in enumerate(words):
        name, members = room_label(words, index)
        if not name:
            continue

        x0 = min(float(item["x0"]) for item in members)
        x1 = max(float(item["x1"]) for item in members)
        top = min(float(item["top"]) for item in members)
        bottom = max(float(item["bottom"]) for item in members)
        centre_x, centre_top = (x0 + x1) / 2.0, (top + bottom) / 2.0
        finish = None
        if finishes:
            nearest = min(
                finishes,
                key=lambda item: abs(_word_centre(item)[0] - centre_x) + 2.0 * abs(_word_centre(item)[1] - centre_top),
            )
            fx, fy = _word_centre(nearest)
            if abs(fx - centre_x) <= 75.0 and abs(fy - centre_top) <= 32.0:
                finish = FINISH_NAMES[nearest["text"].upper().strip(" ,;:()")]
        rooms.append({
            "name": name,
            "floor_finish": finish,
            "centre_mm": _model_point(page, level, centre_x, centre_top),
            "source_bbox": [round(x0, 3), round(top, 3), round(x1, 3), round(bottom, 3)],
            "review_state": "unreviewed",
        })

    # Keep only the most central occurrence when a title block or note repeats
    # a room name. Plan labels cluster around the confirmed footprint.
    footprint = list(level.get("external_footprint_proposal", {}).get("path_mm", []))
    if footprint:
        xs = [float(point[0]) for point in footprint]
        ys = [float(point[1]) for point in footprint]
        bounds = (min(xs) - 1500.0, min(ys) - 1500.0, max(xs) + 1500.0, max(ys) + 1500.0)
        rooms = [room for room in rooms if bounds[0] <= room["centre_mm"][0] <= bounds[2] and bounds[1] <= room["centre_mm"][1] <= bounds[3]]
    unique_rooms = []
    for room in rooms:
        if any(existing["name"] == room["name"] and sum((a - b) ** 2 for a, b in zip(existing["centre_mm"], room["centre_mm"])) < 250.0 ** 2 for existing in unique_rooms):
            continue
        unique_rooms.append(room)

    schedule_codes = {re.sub(r"[^A-Z0-9]", "", row["name"].upper()) for row in schedule_rows}
    callouts = []
    for word in words:
        raw = word["text"].upper().strip(" ,;:()")
        normal = re.sub(r"[^A-Z0-9]", "", raw)
        if not normal:
            continue
        matches = []
        for code in schedule_codes:
            number = code[:4]
            variants = {code, number, code[::-1], number[::-1]}
            if normal in variants or normal.endswith(code) or normal.endswith(number):
                matches.append(code)
        if not matches:
            continue
        x, top = _word_centre(word)
        centre = _model_point(page, level, x, top)
        quantity = 1
        quantity_match = re.match(r"(\d+)X", normal)
        if quantity_match:
            quantity = int(quantity_match.group(1))
        for code in matches:
            callouts.append({
                "schedule_code": code,
                "raw_text": word["text"],
                "quantity": quantity,
                "anchor_mm": centre,
                "upright": bool(word.get("upright", True)),
                "review_state": "unreviewed",
            })

    unique_callouts = []
    for callout in callouts:
        if any(
            existing["schedule_code"] == callout["schedule_code"]
            and sum((a - b) ** 2 for a, b in zip(existing["anchor_mm"], callout["anchor_mm"])) < 150.0 ** 2
            for existing in unique_callouts
        ):
            continue
        unique_callouts.append(callout)

    door_marks = {row["mark"] for row in door_rows}
    door_callouts = []
    for index, word in enumerate(words):
        if word["text"].upper().strip(" ,;:()") != "D":
            continue

        upright = bool(word.get("upright", True))
        if upright:
            digits = [
                other for other in words
                if re.fullmatch(r"\d", other["text"])
                and abs(float(other["top"]) - float(word["top"])) <= 2.5
                and 0.0 <= float(other["x0"]) - float(word["x1"]) <= 15.0
            ]
            digits.sort(key=lambda item: float(item["x0"]))
        else:
            digits = [
                other for other in words
                if re.fullmatch(r"\d", other["text"])
                and abs(float(other["x0"]) - float(word["x0"])) <= 3.5
                and 0.0 <= float(word["top"]) - float(other["top"]) <= 22.0
            ]
            digits.sort(key=lambda item: float(item["top"]), reverse=True)
        if not digits:
            continue

        mark = "D" + "".join(item["text"] for item in digits[:2])
        if mark not in door_marks:
            continue
        members = [word] + digits[:2]
        centre_x = (min(float(item["x0"]) for item in members) + max(float(item["x1"]) for item in members)) / 2.0
        centre_top = (min(float(item["top"]) for item in members) + max(float(item["bottom"]) for item in members)) / 2.0
        door_callouts.append({
            "schedule_mark": mark,
            "raw_text": " ".join(item["text"] for item in members),
            "anchor_mm": _model_point(page, level, centre_x, centre_top),
            "source_bbox": [
                round(min(float(item["x0"]) for item in members), 3),
                round(min(float(item["top"]) for item in members), 3),
                round(max(float(item["x1"]) for item in members), 3),
                round(max(float(item["bottom"]) for item in members), 3),
            ],
            "upright": upright,
            "review_state": "unreviewed",
        })

    unique_door_callouts = []
    for callout in door_callouts:
        if any(
            existing["schedule_mark"] == callout["schedule_mark"]
            and sum((a - b) ** 2 for a, b in zip(existing["anchor_mm"], callout["anchor_mm"])) < 150.0 ** 2
            for existing in unique_door_callouts
        ):
            continue
        unique_door_callouts.append(callout)

    def nearest_perimeter(point: list[float]) -> tuple[float, int, float] | None:
        if len(footprint) < 2:
            return None
        best = None
        x, y = point
        for index, (start, finish) in enumerate(zip(footprint, footprint[1:])):
            ax, ay = map(float, start)
            bx, by = map(float, finish)
            dx, dy = bx - ax, by - ay
            denominator = dx * dx + dy * dy
            if denominator <= 0.001:
                continue
            parameter = max(0.0, min(1.0, ((x - ax) * dx + (y - ay) * dy) / denominator))
            distance = ((x - (ax + parameter * dx)) ** 2 + (y - (ay + parameter * dy)) ** 2) ** 0.5
            candidate = (distance, index, parameter)
            best = candidate if best is None or candidate[0] < best[0] else best
        return best

    door_candidates = []
    for word in words:
        token = word["text"].upper().strip(" ,;:()")
        if token not in {"720", "770", "820", "870", "920"}:
            continue
        x, top = _word_centre(word)
        anchor = _model_point(page, level, x, top)
        host = nearest_perimeter(anchor)
        if not host or host[0] > 800.0:
            continue
        door_candidates.append({
            "candidate_type": "external_hinged",
            "raw_text": word["text"],
            "width_mm": float(token),
            "height_mm": 2100.0,
            "anchor_mm": anchor,
            "host_hint": {"path_index": host[1], "centre_t": round(host[2], 6)},
            "review_state": "unreviewed",
        })

    garage_rooms = [
        room
        for room in unique_rooms
        if re.sub(r"[^A-Z0-9]", "", room["name"].upper()) == "GARAGE"
    ]
    for room in garage_rooms:
        host = nearest_perimeter(room["centre_mm"])
        if not host:
            continue
        door_candidates.append({
            "candidate_type": "garage_door",
            "raw_text": "Garage plan opening",
            "width_mm": None,
            "height_mm": None,
            "anchor_mm": room["centre_mm"],
            "host_hint": {"path_index": host[1], "centre_t": round(host[2], 6)},
            "review_state": "dimensions_required",
        })

    return {
        "rooms": unique_rooms,
        "opening_callouts": unique_callouts,
        "door_callouts": unique_door_callouts,
        "external_door_candidates": door_candidates,
        "review_state": "unreviewed",
    }


def horizontal_wall_lines(page, min_length: float = 60.0) -> list[dict]:
    lines = []
    for item in page.lines:
        x0, x1 = sorted((float(item["x0"]), float(item["x1"])))
        top, bottom = sorted((float(item["top"]), float(item["bottom"])))
        length = x1 - x0
        colour = str(item.get("stroking_color"))
        if abs(bottom - top) > 0.2 or length < min_length:
            continue
        if float(item.get("linewidth") or 0.0) < 0.9:
            continue
        if colour not in {"(0.0, 0.0, 0.0)", "0"}:
            continue
        lines.append({"x0": x0, "x1": x1, "top": top, "length": length})
    return lines


def first_floor_over_label(page) -> dict | None:
    words = page.extract_words()
    for index, word in enumerate(words):
        if word["text"].upper() != "LINE":
            continue
        nearby = words[index : index + 8]
        joined = " ".join(item["text"].upper() for item in nearby)
        if "FIRST" in joined and "FLOOR" in joined and "OVER" in joined:
            return {
                "x0": min(float(item["x0"]) for item in nearby),
                "x1": max(float(item["x1"]) for item in nearby),
                "top": min(float(item["top"]) for item in nearby),
                "bottom": max(float(item["bottom"]) for item in nearby),
            }
    return None


def automatic_registration(pdf: Path, levels: list[dict]) -> None:
    """Register an upper plan to a labelled projected outline below it.

    The method is geometric rather than OCR scaling: the reference plan's
    labelled "line of first floor over" top wall is matched to the dominant
    upper external wall. Results remain review-required.
    """
    if len(levels) < 2:
        return
    with pdfplumber.open(str(pdf)) as document:
        reference = min(levels, key=lambda item: float(item["datum_mm"]))
        reference_page = document.pages[int(reference["plan_page"]) - 1]
        label = first_floor_over_label(reference_page)
        if not label:
            return
        reference_lines = horizontal_wall_lines(reference_page)
        above = [
            line for line in reference_lines
            if 10.0 <= label["top"] - line["top"] <= 45.0
            and line["x0"] <= label["x1"]
            and line["x1"] >= label["x0"]
        ]
        if not above:
            return
        target_y = max(line["top"] for line in above)
        same_wall = [line for line in reference_lines if abs(line["top"] - target_y) <= 3.0]
        reference_anchor_x = min(line["x0"] for line in same_wall)

        for level in levels:
            if level is reference:
                level["origin_x_mm"] = 0.0
                level["origin_y_mm"] = 0.0
                level["registration"] = {"method": "reference_level", "review_state": "unreviewed"}
                continue
            upper_page = document.pages[int(level["plan_page"]) - 1]
            upper_lines = horizontal_wall_lines(upper_page, min_length=100.0)
            central = [
                line for line in upper_lines
                if 180.0 < line["top"] < 600.0 and 200.0 < line["x0"] < 900.0
            ]
            if not central:
                continue
            upper_anchor = max(central, key=lambda line: line["length"])
            points_to_mm = float(level["scale_denominator"]) * 25.4 / 72.0
            delta_x = (reference_anchor_x - upper_anchor["x0"]) * points_to_mm
            delta_y = -(target_y - upper_anchor["top"]) * points_to_mm
            level["origin_x_mm"] = round(delta_x, 3)
            level["origin_y_mm"] = round(delta_y, 3)
            level["registration"] = {
                "method": "projected_floor_outline",
                "reference_level_id": reference["id"],
                "reference_label": "Line of first floor over",
                "confidence": 0.98,
                "review_state": "unreviewed",
            }


def main() -> int:
    if len(sys.argv) < 3:
        raise SystemExit("usage: drawing_packet_builder.py DRAWINGS.pdf OUTPUT_DIR [PAGE_OVERRIDES.json] [--project-lot=NUMBER] [--project-area-m2=AREA]")
    pdf = Path(sys.argv[1]).resolve()
    output_dir = Path(sys.argv[2]).resolve()
    extra = sys.argv[3:]
    dwelling_mode = next((value.split('=', 1)[1] for value in extra if value.startswith('--dwelling-mode=')), 'single')
    if dwelling_mode not in {'single', 'multi'}:
        raise ValueError('Choose single or multi dwelling mode.')
    target_lot = next((value.split("=", 1)[1] for value in extra if value.startswith("--project-lot=")), "")
    target_area_value = next((value.split("=", 1)[1] for value in extra if value.startswith("--project-area-m2=")), "")
    target_area = float(target_area_value) if target_area_value else None
    override_value = next((value for value in extra if not value.startswith('--')), None)
    page_overrides = load_page_overrides(Path(override_value).resolve() if override_value else None)
    output_dir.mkdir(parents=True, exist_ok=True)

    reader = PdfReader(str(pdf))
    pages = []
    texts = []
    recovery=read_document(pdf,output_dir,find_ocr_python())
    recovery['roles']={int(key):value for key,value in recovery['roles'].items()}
    # Preserve proven native extraction on readable metric sheets; add missing OCR text.
    embedded_texts=[clean_text(page.extract_text() or '') for page in reader.pages]
    embedded_usable=[text_quality(text)['usable'] for text in embedded_texts]
    indexed=indexed_page_roles(embedded_texts)
    ocr_texts=['\n'.join(item['text'] for item in rows) for rows in recovery['recovered_items']]
    ocr_items=recovery['items']
    ocr_result=any(recovery['recovered_items'])
    for index, page in enumerate(reader.pages, start=1):
        embedded = embedded_texts[index - 1]
        ocr = ocr_texts[index - 1]
        text = '\n'.join(value for value in (embedded,ocr) if value) if embedded_usable[index-1] else recovery['texts'][index-1]
        texts.append(text)
        expected = indexed.get(index)
        role = expected["role"] if expected else classify(text)
        detected_role=recovery['roles'].get(index,{}).get('role')
        if role=='supporting' and detected_role in {'site_plan','floor_plan','survey','window_schedule','door_schedule','elevations','sections','roof_plan'}:
            role=detected_role
        detections = [name for name, pattern in REVIEW_DETECTIONS if pattern.search(text)]
        if re.search(r'\b(?:WINDOW\s*(?:AND|&)\s*DOOR|DOOR\s*(?:AND|&)\s*WINDOW)\s+SCHEDULE',text,re.I):detections=list(dict.fromkeys(detections+['window_schedule','door_schedule']))
        if role == "supporting" and len(reader.pages) == 1 and "survey" in detections:
            role = "survey"
        if role in REVIEW_ROLE_ORDER and role not in detections:
            detections.append(role)
        page_info = {
            "page": index,
            "role": role,
            "title": expected["title"] if expected else page_title(text, role, index),
            "detections": detections,
            "scale_denominator": scale_denominator(text),
            "confidence": 1.0 if role != "supporting" else 0.5,
            "review_state": "unreviewed",
            "text": text,
        }
        if str(index) in page_overrides:
            apply_page_override(page_info, page_overrides[str(index)])
        if dwelling_mode == 'multi':
            page_info['sheet_width_points'] = float(page.mediabox.height if int(page.get('/Rotate', 0) or 0) % 180 else page.mediabox.width)
            page_info['sheet_height_points'] = float(page.mediabox.width if int(page.get('/Rotate', 0) or 0) % 180 else page.mediabox.height)
        pages.append(page_info)

    all_text = "\n".join(texts)
    page_texts = list(enumerate(texts, start=1))
    window_page_texts = [(number, text) for number, text in page_texts if "window_schedule" in pages[number - 1]["detections"]]
    door_page_texts = [(number, text) for number, text in page_texts if "door_schedule" in pages[number - 1]["detections"]]
    plan_areas = []
    with pdfplumber.open(str(pdf)) as schedule_document:
        for number,page in enumerate(schedule_document.pages):
            if recovery['recovered_items'][number]:
                schedule_document.pages[number]=TextPage(page,texts[number],recovery['items'][number],preserve_native=embedded_usable[number])
        schedule_rows = window_schedule(window_page_texts, schedule_document, multi_dwelling=dwelling_mode == 'multi')
        door_rows = door_schedule(door_page_texts, schedule_document, multi_dwelling=dwelling_mode == 'multi')
        for page_info, source_page in zip(pages, schedule_document.pages):
            areas = unit_plan_areas(source_page, page_info['page']) if dwelling_mode == 'multi' else []
            if areas and str(page_info['page']) not in page_overrides:
                page_info['role'] = 'floor_plan'
                page_info['detections'] = list(dict.fromkeys(page_info['detections'] + ['floor_plan']))
            if page_info['role'] == 'floor_plan' and areas:
                page_info['plan_areas'] = areas
                plan_areas.extend(areas)
    ffl = ffl_values(all_text)
    fcl = fcl_values(all_text)
    levels = []
    plans_dir = output_dir / "plan-underlays"
    plans_dir.mkdir(parents=True, exist_ok=True)
    thumbnails_dir = output_dir / "review-thumbnails"
    thumbnails = render_review_thumbnails(pdf, len(pages), thumbnails_dir)
    for page_info, thumbnail in zip(pages, thumbnails):
        page_info["thumbnail_path"] = str(thumbnail)
    for area in plan_areas:
        crop = area.get('crop_bbox_points')
        if not crop:
            continue
        image = plans_dir / (area['id'] + '.png')
        render_page(pdf, area['plan_page'], image, crop=crop)
        area['underlay_path'] = str(image)
        area['model_width_mm'] = round((crop[2] - crop[0]) * 25.4 / 72 * area['scale_denominator'], 3)
        area['origin_x_mm'] = 0
        area['origin_y_mm'] = 0
    survey_index = next((index for index, page in enumerate(pages) if "survey" in page["detections"]), None)
    terrain_evidence = None
    if survey_index is not None and ocr_items[survey_index]:
        terrain_evidence = extract_survey_terrain(
            pdf,
            survey_index + 1,
            texts[survey_index],
            ocr_items[survey_index],
            thumbnails[survey_index],
            target_lot,
            target_area,
            single_dwelling=dwelling_mode == 'single',
            recover_contour_words=lambda boundary: recover_parcel_words(
                pdf, survey_index + 1, boundary, output_dir / 'survey-contour-recovery', find_ocr_python()),
        )
    for page_info, page in zip(pages, reader.pages):
        if page_info["role"] != "floor_plan":
            continue
        if len(page_info.get('plan_areas', [])) > 1:
            # A mixed-floor sheet is not one usable Trace underlay. Preserve
            # its labelled regions for review until registration is completed.
            continue
        # Explicit reference-only alternatives remain available for review, not automatic trace levels.
        if str(page_info['page']) not in page_overrides and re.search(r'\bALTERNATIVE\s+(?:CONCEPT\s+)?DESIGN\b',texts[page_info['page']-1],re.I) and re.search(r'\bREFERENCE\s+ONLY\b',texts[page_info['page']-1],re.I):
            page_info['reference_only']=True
            continue
        scale = page_info['scale_denominator']
        level_id, name, datum, wall_height = level_from_title(page_info["title"], ffl, fcl)
        image = plans_dir / f"page-{page_info['page']:02d}-{level_id}.png"
        render_page(pdf, page_info["page"], image)
        levels.append({
            "id": level_id,
            "name": name,
            "datum_mm": datum,
            "default_wall_height_mm": wall_height,
            "default_ceiling_height_mm": wall_height,
            "plan_page": page_info["page"],
            "scale_denominator": scale,
            "sheet_width_mm": display_width_mm(page),
            "model_width_mm": round(display_width_mm(page) * scale, 2) if scale else 0,
            "underlay_path": str(image),
            "confidence": 1.0,
            "review_state": "unreviewed",
        })

    # Survey reduced levels are useful evidence, but SketchUp geometry needs a
    # local datum. Preserve each printed RL and make the lowest detected plan
    # level zero, retaining the correct storey-to-storey differences.
    detected_datums = [float(level["datum_mm"]) for level in levels if float(level["datum_mm"]) != 0.0]
    datum_origin = min(detected_datums) if detected_datums else 0.0
    if datum_origin:
        for level in levels:
            level["source_rl_mm"] = level["datum_mm"]
            level["datum_mm"] = round(float(level["datum_mm"]) - datum_origin, 3)

    if all(level["scale_denominator"] for level in levels):automatic_registration(pdf, levels)

    # Envelope proposals remain separate from physical walls. They are stored
    # as review overlays so the user can inspect, edit or reject them before
    # any SBG construction is created.
    with pdfplumber.open(str(pdf)) as document:
        for area in plan_areas:
            area['plan_evidence'] = unit_plan_evidence(document.pages[int(area['plan_page']) - 1], area, schedule_rows, door_rows)
        for level in levels:
            page = document.pages[int(level["plan_page"]) - 1]
            number=int(level['plan_page'])-1
            if recovery['recovered_items'][number]:page=TextPage(page,texts[number],recovery['items'][number],preserve_native=embedded_usable[number])
            proposal = propose_external_footprint(
                page,
                level["scale_denominator"],
                level.get("origin_x_mm", 0.0),
                level.get("origin_y_mm", 0.0),
            ) if level["scale_denominator"] else None
            if proposal:
                level["external_footprint_proposal"] = proposal
            level["plan_evidence"] = plan_evidence(page, level, schedule_rows, door_rows) if level["scale_denominator"] else {"status":"requires_scale_review"}

    with pdfplumber.open(str(pdf)) as line_document:
        for info in pages:
            evidence=collect_linework(pdf,info['page'],line_document.pages[info['page']-1],output_dir/'drawing-linework',info['role'])
            if evidence is not None:info['linework_evidence']=evidence

    site_text = "\n".join(text for text, page in zip(texts, pages) if page["role"] == "site_plan")
    site_page_index = next((page["page"] - 1 for page in pages if page["role"] == "site_plan"), None)
    north_evidence = north_from_plan_ocr(ocr_items[site_page_index]) if site_page_index is not None else None
    with pdfplumber.open(pdf) as source_document:
        placement_dimensions = collect_site_dimensions(source_document, pages)
    for page_info in pages:
        page_info.pop("text", None)
    packet = {
        "format": "SBG reviewed drawing packet",
        "import_engine": {"id":"metric","version":"reader-1"},
        "packet_version": 2,
        "dwelling_mode": dwelling_mode,
        "created_at": datetime.now(timezone.utc).isoformat(),
        "source": {
            "pdf_path": str(pdf),
            "page_count": len(reader.pages),
            "size": pdf.stat().st_size,
            "modified_ns": pdf.stat().st_mtime_ns,
            "type": "vector_pdf",
            "text_mode": "targeted_ocr" if ocr_result else "embedded",
            "reader": "SBG Metric Reader",
            "pdf_layers": pdf_layer_names(reader),
            "reader_evidence": {"ocr_regions":recovery["ocr_regions"],"timings":recovery["timings"],"native_text_quality":recovery["quality"]},
        },
        "status": "review_required",
        "required_review": [f"Confirm the printed scale for floor plan page {level['plan_page']}." for level in levels if not level["scale_denominator"]],
        "pages": pages,
        "page_overrides": page_overrides,
        "project_fields": {
            key: value
            for key, value in project_fields(
                "\n".join(page.extract_text(extraction_mode="layout") or "" for page in reader.pages) if not ocr_result else all_text,
                pdf,
                north_evidence["degrees_clockwise_from_page_up"] if north_evidence else None,
            ).items()
            if value is not None
        },
        "levels": levels,
        "plan_areas": plan_areas,
        "units": sorted({area['unit_id'] for area in plan_areas}),
        "plan_area_registration_required": any(len(page.get('plan_areas', [])) > 1 for page in pages),
        "window_schedule": schedule_rows,
        "door_schedule": door_rows,
        "site_evidence": {
            "page": next((page["page"] for page in pages if page["role"] == "site_plan"), None),
            "neighbour_fences_detected": len(re.findall(r"1800 HIGH NEIGHBOUR FENCE", all_text, re.I)),
            "basix": basix_evidence(all_text, site_text),
            "review_state": "unreviewed",
            "north": north_evidence,
            "placement_dimensions": placement_dimensions,
        },
        "terrain_evidence": terrain_evidence,
        "draft_scope": ["levels", "plan_underlays", "external_walls", "external_openings", "roofs", "boundaries", "fences", "neighbouring_buildings"],
        "excluded_scope": ["internal_walls", "thermal_zones"],
    }
    from symbol_evidence import enrich_symbols
    enrich_symbols(packet, pdf, output_dir, find_ocr_python())
    packet_path = output_dir / "sbg-drawing-packet.json"
    if packet_path.is_file():
        try:
            previous = json.loads(packet_path.read_text(encoding="utf-8"))
            if previous.get("source", {}).get("pdf_path") == str(pdf):
                previous_levels = {item.get("id"): item for item in previous.get("levels", [])}
                for level in packet["levels"]:
                    old = previous_levels.get(level.get("id"), {})
                    old_proposal = old.get("external_footprint_proposal", {})
                    if old_proposal.get("review_state") in {"edited", "confirmed"}:
                        level["external_footprint_proposal"] = old_proposal
        except (OSError, json.JSONDecodeError):
            pass
    packet_path.write_text(json.dumps(packet, indent=2), encoding="utf-8")
    print(json.dumps({"packet_path": str(packet_path), "levels": len(levels), "windows": len(packet["window_schedule"])}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
