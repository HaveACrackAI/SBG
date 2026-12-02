"""Explicit drawing-source units, independent of a project's display choice."""
from __future__ import annotations

from fractions import Fraction
import math
import re

NUMBER = r"(?:\d+\s+\d+/\d+|\d+/\d+|\d+(?:\.\d+)?|\.\d+)"
UNIT = r"(?:mm|cm|metres?|meters?|m|inches|inch|in|feet|foot|ft|['\"])"
EXPLICIT_LENGTH = rf"[+-]?{NUMBER}\s*(?:feet|foot|ft|')(?:\s*-?\s*{NUMBER}\s*(?:inches|inch|in|\"))?|[+-]?{NUMBER}\s*(?:mm|cm|metres?|meters?|m|inches|inch|in|\")"
LENGTH_PATTERN = rf"(?:{EXPLICIT_LENGTH})"
FACTORS_MM = {'mm': 1, 'cm': 10, 'm': 1000, 'in': 25.4, 'ft': 304.8, 'usft': 1200000 / 3937}
AREA_PATTERN = r"[0-9][0-9,]*(?:\.\d+)?\s*(?:m[²2]|sq\.?\s*m|sqm|ft[²2]|sq\.?\s*ft|square\s+feet|sf)\b"


def normalized(text):
    value = str(text).translate(str.maketrans({'′': "'", '’': "'", '″': '"', '“': '"', '”': '"'}))
    for glyph, fraction in {'¼': '1/4', '½': '1/2', '¾': '3/4', '⅛': '1/8', '⅜': '3/8', '⅝': '5/8', '⅞': '7/8'}.items():
        value = re.sub(rf"(?<=\d){glyph}", ' ' + fraction, value).replace(glyph, fraction)
    return value


def unit_name(text):
    value = str(text).strip().lower()
    if value in ('usft', 'us survey feet', 'u.s. survey feet'):
        return 'usft'
    return {'millimeters': 'mm', 'millimetres': 'mm', 'centimeters': 'cm', 'centimetres': 'cm',
            'meter': 'm', 'meters': 'm', 'metre': 'm', 'metres': 'm',
            'inch': 'in', 'inches': 'in', '"': 'in', 'feet': 'ft', 'foot': 'ft', "'": 'ft'}.get(value, value)


def _number(value):
    parts = str(value).strip().split()
    result = sum(Fraction(part) for part in parts)
    return float(result)


def length_mm(text, default_unit=None):
    """Return canonical mm; bare values require explicit source-unit metadata."""
    value = normalized(text).strip()
    sign = -1 if value.startswith('-') else 1
    value = value.lstrip('+-').strip()
    mixed = re.fullmatch(rf"({NUMBER})\s*(?:feet|foot|ft|')\s*-?\s*({NUMBER})\s*(?:inches|inch|in|\")", value, re.I)
    if mixed:
        foot_mm = FACTORS_MM['usft'] if default_unit == 'usft' else 304.8
        result = _number(mixed[1]) * foot_mm + _number(mixed[2]) * 25.4
    else:
        match = re.fullmatch(rf"({NUMBER})\s*({UNIT})?", value, re.I)
        if not match or (not match[2] and not default_unit):
            raise ValueError('A source length needs explicit units or an unambiguous source-unit note.')
        unit = unit_name(match[2] or default_unit)
        if unit == 'ft' and default_unit == 'usft':
            unit = 'usft'
        if unit not in FACTORS_MM:
            raise ValueError('Unsupported source length unit.')
        result = _number(match[1]) * FACTORS_MM[unit]
    if not math.isfinite(result):
        raise ValueError('Source length must be finite.')
    return sign * result


def _source_notes(text, kind):
    subject = r'(?:elevations?|levels?|R\.?L\.?s?)' if kind == 'levels' else r'dimensions?'
    pattern = rf"\b(?:all\s+)?{subject}\s+(?:are\s+)?(?:given\s+)?(?:in|units?\s*[:=])\s+(u\.?s\.?\s+survey\s+feet|feet\s+and\s+inches|millimetres|millimeters|metres|meters|inches|feet|mm|cm|ft|in|m)\b"
    notes = []
    for match in re.finditer(pattern, str(text), re.I):
        raw = re.sub(r'\s+', ' ', match[1].lower())
        unit = 'usft' if 'survey' in raw else ('mixed' if raw == 'feet and inches' else unit_name(raw))
        notes.append((unit, match.group(0)))
    if kind == 'dimensions':
        height = re.search(r'\b(?:HEIGHT|H)\s*\(\s*(mm|cm|m|inches|in|feet|ft)\s*\)', str(text), re.I)
        width = re.search(r'\b(?:WIDTH|W)\s*\(\s*(mm|cm|m|inches|in|feet|ft)\s*\)', str(text), re.I)
        if height and width:
            for heading in (height, width):
                notes.append((unit_name(heading[1]), heading.group(0)))
    return notes


def source_unit_note(text, kind='dimensions'):
    """A level note does not inherit an unrelated dimension or UI preference."""
    found = {unit for unit, _ in _source_notes(text, kind)}
    return found.pop() if len(found) == 1 else None


def source_metadata(text, dimension_override=None, level_override=None, measurement_system=None, survey=False):
    """Keep source evidence separate from display settings and country names."""
    result = {'dimensions': {}, 'levels': {}}
    if measurement_system not in (None, 'metric', 'imperial'):
        raise ValueError('Choose metric or imperial project measurements.')
    value = normalized(text)
    # Survey OCR can turn a degree mark into a quote. Complete DMS bearings
    # are angular evidence, not feet/inches; leave the original text intact.
    bearing = r"(?<![\d./])(?:[0-2]?\d{1,2}|3[0-5]\d|360)[ \t]*[°º'\"][ \t]*[0-5]?\d[ \t]*'[ \t]*[0-5]?\d(?:\.\d+)?[ \t]*['\"](?![\d./])"
    length_evidence_text = re.sub(bearing, lambda match: ' ' * len(match.group(0)), value)
    imperial_evidence = [match.group(0) for match in re.finditer(rf"(?:{NUMBER}\s*(?:feet\b|foot\b|ft\b|')|{NUMBER}\s*(?:inches\b|inch\b|in\b|\"))", length_evidence_text, re.I)]
    imperial_evidence += [match.group(0) for match in re.finditer(r'\b(?:HEIGHT|WIDTH|H|W)\s*\(\s*(?:inches|in|feet|ft|ft-in)\s*\)', value, re.I)]
    ratio_only = bool(re.search(r"1\s*:\s*\d{2,4}\b", value)) and not imperial_evidence
    for kind, override in [('dimensions', dimension_override), ('levels', level_override)]:
        notes = _source_notes(text, kind)
        found = {unit for unit, _ in notes}
        detected = next(iter(found)) if len(found) == 1 else None
        selected = unit_name(override) if override else detected
        allowed = (*FACTORS_MM, 'mixed', None) if kind == 'dimensions' else (*FACTORS_MM, None)
        if selected not in allowed:
            raise ValueError('Unsupported explicit source-unit override.')
        status = 'confirmed_override' if override else ('conflicting_notes' if len(found) > 1 else ('explicit_note' if detected else ('needs_confirmation' if imperial_evidence else ('legacy_assumed_mm' if kind == 'dimensions' and ratio_only else 'not_declared'))))
        if not override and not detected and len(found) <= 1 and measurement_system:
            if measurement_system == 'metric' and imperial_evidence:
                selected, status = None, 'needs_confirmation'
            else:
                selected = ('ft' if measurement_system == 'imperial' else 'm') if survey or kind == 'levels' else ('in' if measurement_system == 'imperial' else 'mm')
                status = 'project_default'
        if status == 'legacy_assumed_mm':
            selected = 'mm'
        result[kind] = {'unit': selected, 'status': status, 'confidence': 1.0 if override or detected else None, 'evidence': [note for _, note in notes]}
        if status == 'needs_confirmation':
            result[kind]['evidence'] = imperial_evidence
            if kind == 'dimensions':
                result[kind]['unresolved_numeric_rows'] = [line.strip() for line in value.splitlines() if re.match(r'^\s*[WD]?\d{1,3}\s+(?:(?:U|Unit)\s*\d+\s+)?\d+(?:\.\d+)?\s+\d+(?:\.\d+)?\b', line, re.I)]
    datum = re.findall(r'(NAVD\s*88|NGVD\s*29|\bAHD\b)|\b(?:vertical\s+)?datum\s*[:=]?\s*(arbitrary|assumed|local)\b', str(text), re.I)
    datum = [re.sub(r'\s+','',a or b).upper() for a,b in datum]
    if datum:
        result['vertical_datum_labels'] = sorted(set(datum))
    return result


def source_unit_for(text, kind='dimensions', override=None, measurement_system=None, survey=False):
    metadata = source_metadata(text, override if kind == 'dimensions' else None, override if kind == 'levels' else None, measurement_system, survey)
    return metadata[kind]['unit']


def level_rows(text, ceiling=False, source_unit=None, measurement_system=None):
    value = normalized(text)
    default = source_unit_for(value, 'levels', source_unit, measurement_system)
    if default == 'mixed':
        default = None
    label = r'(?:LOWER|GROUND|FIRST|SECOND|UPPER|STEPPED|LEVEL\s+\d+)'
    marker = r'(?:CEILING\s+RL|F\.?\s*C\.?\s*L\.?)' if ceiling else r'(?:F\.?\s*F\.?\s*L\.?|RL)'
    length = rf'(?:{LENGTH_PATTERN}|[+-]?{NUMBER})' if default else LENGTH_PATTERN
    pattern = rf'\b(?P<label>{label})\s+(?:FLOOR\s+)?(?:LEVEL\s+)?{marker}\s*(?P<length>{length})(?![\d.])'
    rows = []
    for match in re.finditer(pattern, value, re.I):
        try:
            rows.append((match['label'], length_mm(match['length'], default)))
        except (ValueError, ZeroDivisionError):
            continue
    return rows


def area_m2(text, foot_definition=None):
    value = normalized(text).strip()
    match = re.fullmatch(r"([0-9][0-9,]*(?:\.\d+)?)\s*(m[²2]|sq\.?\s*m|sqm|ft[²2]|sq\.?\s*ft|square\s+feet|sf)", value, re.I)
    if not match:
        raise ValueError('A source area needs explicit square-metre or square-foot units.')
    number = float(match[1].replace(',', ''))
    square_feet = match[2].lower().startswith(('ft', 'sf', 'square')) or bool(re.search(r'ft', match[2], re.I))
    foot_m = FACTORS_MM['usft'] / 1000 if foot_definition == 'usft' else .3048
    return number * foot_m ** 2 if square_feet else number


def scale_ratio(text, foot_definition=None):
    """Physical model/paper ratio, retaining the legacy minimum ratio choice."""
    value = normalized(text)
    ratios = [float(n) for n in re.findall(r"1\s*:\s*(\d{2,4})", value)]
    definition = foot_definition or source_unit_note(value, 'dimensions')
    for match in re.finditer(rf"({LENGTH_PATTERN})\s*=\s*({LENGTH_PATTERN})", value, re.I):
        # OCR can turn a dimension separator into '='; paper scales use inches
        # or small metric units, never a feet-to-feet building dimension.
        if re.search(r"(?:feet|foot|ft|')", match[1], re.I):
            continue
        try:
            paper, model = length_mm(match[1], definition), length_mm(match[2], definition)
            if paper > 0 and model > paper:
                ratios.append(model / paper)
        except (ValueError, ZeroDivisionError):
            continue
    if not ratios:
        return None
    result = min(ratios)
    return int(round(result)) if abs(result - round(result)) < 1e-9 else result


def explicit_schedule_rows(page_texts, kind, source_unit=None, measurement_system=None):
    """Read explicit H/W rows; do not reinterpret compact nominal size codes."""
    rows = []
    for page, original in page_texts:
        text = normalized(original)
        for section in re.findall(rf"\b{kind}\s+Schedule\b(.*?)(?=\b(?:Door|Window)\s+Schedule\b|\Z)", text, re.I | re.S):
            heading=re.search(r'\b(?:MARK|ID|NUMBER)\s+(WIDTH|HEIGHT)\s+(WIDTH|HEIGHT)\b',section,re.I)
            unit = source_unit_for(section if source_unit_note(section, 'dimensions') else text, 'dimensions', source_unit, measurement_system)
            dimensional = LENGTH_PATTERN if unit in (None, 'mixed') else rf"(?:{LENGTH_PATTERN}|{NUMBER})"
            pattern = rf"^\s*(?:{'W' if kind.lower() == 'window' else 'D'})?(?P<mark>\d{{1,3}})\s+(?P<height>{dimensional})\s+(?P<width>{dimensional})\s+(?P<detail>\S.*?)\s*$"
            for match in re.finditer(pattern, section, re.I | re.M):
                raw_height,raw_width=match['height'],match['width']
                if heading and heading[1].upper()=='WIDTH' and heading[2].upper()=='HEIGHT':
                    raw_height,raw_width=raw_width,raw_height
                try:
                    height = length_mm(raw_height, unit)
                    width = length_mm(raw_width, unit)
                except (ValueError, ZeroDivisionError):
                    continue
                if not (0 < height <= 20000 and 0 < width <= 30000):
                    continue
                row = {'opening_height_mm': round(height, 6), 'opening_width_mm': round(width, 6),
                       'source_pages': [page], 'review_state': 'unreviewed',
                       'source_dimensions': {'height': raw_height, 'width': raw_width, 'unit_note': unit}}
                if kind.lower() == 'window':
                    row.update(name='W' + match['mark'], level=None, room=None, operation='Schedule model',
                               model=match['detail'].strip().upper(), count=1, head_height_mm=None,
                               frame=None, glazing=None, review_state='head_height_required')
                else:
                    row.update(mark='D' + match['mark'], description=match['detail'].strip())
                rows.append(row)
    return rows
