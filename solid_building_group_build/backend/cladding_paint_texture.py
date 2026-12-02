"""Cached display derivative: retain cladding relief without HLS hue shifts."""
import argparse
import hashlib
import json
from pathlib import Path
import re
from PIL import Image, ImageOps

VERSION = 'relief-v1'


def prepare(source, colour, cache):
    source, cache = Path(source), Path(cache)
    if not re.fullmatch(r'#[0-9a-fA-F]{6}', colour):
        raise ValueError('Choose a valid cladding paint colour.')
    colour = colour.lower()
    data = source.read_bytes()
    key = hashlib.sha256(data + colour.encode() + VERSION.encode()).hexdigest()
    destination = cache / (key + '.png')
    if destination.is_file():
        return str(destination)
    with Image.open(source) as original:
        rgba = original.convert('RGBA')
        shade = ImageOps.grayscale(rgba)
        histogram = shade.histogram()
        target = sum(histogram) * .95
        total, white = 0, 255
        for value, count in enumerate(histogram):
            total += count
            if total >= target:
                white = max(value, 1)
                break
        rgb = [int(colour[i:i + 2], 16) for i in (1, 3, 5)]
        channels = [shade.point([round(channel * min(value / white, 1)) for value in range(256)]) for channel in rgb]
        painted = Image.merge('RGBA', (*channels, rgba.getchannel('A')))
        cache.mkdir(parents=True, exist_ok=True)
        # Never overwrite the supplier source; all derivatives use content keys.
        painted.save(destination, format='PNG', compress_level=1)
    return str(destination)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--response-file', required=True)
    args = parser.parse_args()
    try:
        import sys
        request = json.load(sys.stdin)
        response = {'ok': True, 'path': prepare(request['source'], request['colour'], request['cache'])}
    except Exception as error:
        response = {'ok': False, 'error': str(error)}
    Path(args.response_file).write_text(json.dumps(response), encoding='utf-8')
    return 0 if response['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
