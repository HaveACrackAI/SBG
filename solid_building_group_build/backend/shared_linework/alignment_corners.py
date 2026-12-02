"""Visible source corner candidates; guides and unchanged scale checks decide alignment."""
import math
from .linework_recognition import classify_stroke,load_reference

def wall_corners(page, bounds=None):
    corners=set()
    reference=load_reference()
    for line in page.edges:
        if not classify_stroke(line,library=reference)['geometry_candidate']:
            continue
        native_points=line.get('pts')
        # Sorted bounding boxes reverse descending diagonals; retain real endpoints.
        points=([tuple(map(float,p)) for p in native_points] if native_points and len(native_points)==2 else
                [(float(line['x0']),float(line['top'])),(float(line['x1']),float(line['bottom']))])
        if math.dist(*points)<5:
            continue
        for point in points:
            if bounds and not(bounds[0]<=point[0]<=bounds[2] and bounds[1]<=point[1]<=bounds[3]):
                continue
            corners.add(tuple(round(v,4) for v in point))
    return sorted(corners)
