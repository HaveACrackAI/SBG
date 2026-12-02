"""Extract original stroked PDF survey graphics into reusable clipped line vectors."""
import math

def extract_overlay_vectors(page, clip):
    def clip_segment(start, end):
        dx, dy = end[0] - start[0], end[1] - start[1]
        low, high = 0.0, 1.0
        for p, q in (
            (-dx, start[0] - clip[0]),
            (dx, clip[2] - start[0]),
            (-dy, start[1] - clip[1]),
            (dy, clip[3] - start[1]),
        ):
            if abs(p) < 1.0e-12:
                if q < 0:
                    return None
            elif p < 0:
                low = max(low, q / p)
            else:
                high = min(high, q / p)
        if low >= high:
            return None
        return [
            [start[0] + low * dx, start[1] + low * dy],
            [start[0] + high * dx, start[1] + high * dy],
        ]


    segments = []
    for obj in page.lines + page.curves + page.rects:
        if not obj.get("stroke"):
            continue
        raw = []
        current = start = None
        for command in obj["path"]:
            operation = command[0]
            if operation == "m":
                current = start = command[1]
            elif operation == "l":
                raw.append((current, command[1]))
                current = command[1]
            elif operation == "c":
                a = current
                b, c, d = command[1:]
                steps = max(4, min(32, math.ceil((math.dist(a, b) + math.dist(b, c) + math.dist(c, d)) / 2)))
                for number in range(1, steps + 1):
                    t = number / steps
                    s = 1 - t
                    point = [s**3 * a[k] + 3 * s * s * t * b[k] + 3 * s * t * t * c[k] + t**3 * d[k] for k in (0, 1)]
                    raw.append((current, point))
                    current = point
            elif operation == "h" and current != start:
                raw.append((current, start))
                current = start

        pattern, phase = obj.get("dash") or ([], 0)
        pattern = [float(value) for value in pattern]
        if len(pattern) % 2:
            pattern *= 2
        index = 0
        if pattern and min(pattern) > 0:
            phase %= sum(pattern)
            while phase >= pattern[index]:
                phase -= pattern[index]
                index = (index + 1) % len(pattern)
            remaining = pattern[index] - phase
        else:
            pattern = []

        for start_point, end_point in raw:
            length = math.dist(start_point, end_point)
            if length < 1.0e-8:
                continue
            position = 0.0
            while position < length - 1.0e-8:
                size = min(remaining, length - position) if pattern else length
                if not pattern or index % 2 == 0:
                    pair = clip_segment(
                        [start_point[k] + (end_point[k] - start_point[k]) * position / length for k in (0, 1)],
                        [start_point[k] + (end_point[k] - start_point[k]) * (position + size) / length for k in (0, 1)],
                    )
                    if pair and math.dist(*pair) > 0.005:
                        segments.append(pair)
                position += size
                if pattern:
                    remaining -= size
                    if remaining < 1.0e-8:
                        index = (index + 1) % len(pattern)
                        remaining = pattern[index]


    return segments
