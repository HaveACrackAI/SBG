"""Advisory source stroke properties; never decide walls or drawing alignment."""
import json
import math
from pathlib import Path


def load_reference(path=None):
    return json.loads(Path(path or Path(__file__).with_name('linework_reference_patterns.json')).read_text(encoding='utf-8'))


def _rgb(colour):
    if colour is None:
        return [0.0, 0.0, 0.0]  # PDF graphics-state default, native objects only.
    values = [colour] if isinstance(colour, (int, float)) else list(colour) if isinstance(colour, (list, tuple)) else []
    if not values or not all(isinstance(x, (int, float)) and math.isfinite(x) for x in values):
        return None
    if any(x < 0 or x > 1 for x in values):
        return None
    if len(values) == 1:
        return values * 3
    if len(values) == 3:
        return values
    if len(values) == 4:
        cyan, magenta, yellow, black = values
        return [1 - min(1, ink + black) for ink in (cyan, magenta, yellow)]
    return None


def _length(obj):
    points = obj.get('pts') or obj.get('points')
    if points:
        return sum(math.dist(a, b) for a, b in zip(points, points[1:]))
    if all(key in obj for key in ('x0', 'x1', 'top', 'bottom')):
        return math.hypot(obj['x1'] - obj['x0'], obj['bottom'] - obj['top'])
    return None


def classify_stroke(obj, width_reference=None, library=None):
    """Describe vector styles, preserving colour; raster styles remain unknown.

    geometry_candidate only means a visible source stroke of sufficient length.
    It does not accept hatch/text/table corners as walls. Existing user guides,
    scale, dimension correspondence and review remain mandatory downstream.
    """
    library = library or load_reference()
    rules = library['advisory_thresholds']
    raster = 'raster' in str(obj.get('source_kind', obj.get('method', ''))).lower()
    original_colour = obj.get('stroking_color')
    rgb = None if raster else _rgb(original_colour)
    opacity = obj.get('stroking_alpha', obj.get('stroke_opacity', 1))
    stroked = obj.get('stroke', not obj.get('fill', False))
    visible = bool(stroked and opacity != 0 and not (rgb and all(x >= 1 - 1e-9 for x in rgb)))
    width = obj.get('linewidth')
    relative = width / width_reference if isinstance(width, (int, float)) and width_reference and width_reference > 0 else None
    width_class = ('unknown' if width is None else 'hairline' if width == 0 else
                   'thin' if relative is not None and relative < rules['thin_width_ratio'] else
                   'heavy' if relative is not None and relative > rules['heavy_width_ratio'] else 'ordinary')
    curved = any(command and command[0] in ('c', 'v', 'y') for command in obj.get('path', []))
    pattern, reason = 'unknown', 'Raster segments do not retain original dash, colour or line-width properties.' if raster else ''
    if not raster:
        dash = obj.get('dash')
        if dash is None or dash == [] or dash == ():
            pattern = 'solid'
        else:
            values = dash[0] if len(dash) == 2 and isinstance(dash[0], (list, tuple)) else dash
            if not values:
                pattern = 'solid'
            elif all(isinstance(x, (int, float)) and math.isfinite(x) and x >= 0 for x in values) and sum(values) > 0:
                values = list(values) * (2 if len(values) % 2 else 1)
                on, off = values[::2], values[1::2]
                longest, shortest = max(on), min(on)
                if longest <= (sum(off) / len(off)) * rules['dot_on_to_gap_ratio']:
                    pattern = 'dot'
                elif shortest < longest * rules['short_to_long_ratio']:
                    pattern = 'dash_dot'
                elif len(on) == 2 and min(off) > 0 and max(off) / min(off) >= rules['paired_gap_ratio']:
                    pattern = 'double_dash'
                else:
                    pattern = 'dash'
            else:
                reason = 'Native dash information is malformed or unsupported.'
    length = _length(obj)
    return {'visible': visible, 'pattern': pattern, 'geometry': 'curve' if curved else 'line',
            'geometry_candidate': bool(visible and length is not None and length >= rules['minimum_candidate_length_points']),
            'length_points': length, 'width_class': 'unknown' if raster else width_class,
            'relative_width': None if raster else relative, 'original_colour': original_colour,
            'colour_rgb': rgb, 'original_dash': obj.get('dash'), 'reason': reason,
            'reference_kind': library['kind'], 'semantic_status': 'unclassified_source_stroke'}
