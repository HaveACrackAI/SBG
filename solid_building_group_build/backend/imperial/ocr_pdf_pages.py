"""OCR rendered PDF pages using the SBG-owned local OCR runtime."""

from __future__ import annotations

import json
import sys
import tempfile
from pathlib import Path

from PIL import Image
from rapidocr_onnxruntime import RapidOCR


def _orientation_score(items: list, angle: int) -> tuple[float, int]:
    text = " ".join(str(item[1]) for item in items).upper()
    keywords = sum(text.count(token) for token in ("LOT", "VACANT", "STREET", "SCALE", "SURVEY", "A1", "A3"))
    confidence = sum(float(item[2]) for item in items) / max(1, len(items))
    return keywords * 20 + len(items) + confidence * 10, -angle


def _source_point(x: float, y: float, angle: int, width: int, height: int) -> tuple[float, float]:
    if angle == 90:
        return width - y, x
    if angle == 180:
        return width - x, height - y
    if angle == 270:
        return y, height - x
    return x, y


def _ocr_page(engine: RapidOCR, path: Path) -> dict:
    image = Image.open(path).convert("RGB")
    width, height = image.size
    trials = []
    with tempfile.TemporaryDirectory(prefix="sbg-ocr-orientation-") as folder:
        root = Path(folder)
        for angle in (0, 90, 180, 270):
            rotated = image.rotate(angle, expand=True)
            candidate = root / f"rotation-{angle}.png"
            rotated.save(candidate)
            result, _elapsed = engine(str(candidate))
            items = result or []
            trials.append((_orientation_score(items, angle), angle, rotated, items))
        _score, angle, oriented, _items = max(trials, key=lambda row: row[0])

        oriented_width, oriented_height = oriented.size
        collected = []
        for row in range(4):
            for column in range(4):
                x0 = max(0, int(column * oriented_width / 4) - 60)
                y0 = max(0, int(row * oriented_height / 4) - 60)
                x1 = min(oriented_width, int((column + 1) * oriented_width / 4) + 60)
                y1 = min(oriented_height, int((row + 1) * oriented_height / 4) + 60)
                tile = root / f"tile-{row}-{column}.png"
                oriented.crop((x0, y0, x1, y1)).save(tile)
                result, _elapsed = engine(str(tile))
                for box, token, confidence in result or []:
                    source_box = []
                    for point in box:
                        source_x, source_y = _source_point(float(point[0]) + x0, float(point[1]) + y0, angle, width, height)
                        source_box.append([source_x, source_y])
                    centre_x = sum(point[0] for point in source_box) / len(source_box)
                    centre_y = sum(point[1] for point in source_box) / len(source_box)
                    item = {
                        "box": source_box,
                        "text": str(token),
                        "confidence": float(confidence),
                        "x": centre_x / width,
                        "y": centre_y / height,
                    }
                    if not any(
                        previous["text"] == item["text"]
                        and abs(previous["x"] - item["x"]) < 0.002
                        and abs(previous["y"] - item["y"]) < 0.002
                        for previous in collected
                    ):
                        collected.append(item)
    return {
        "text": "\n".join(item["text"] for item in collected if item["confidence"] >= 0.72),
        "items": collected,
        "rotation_degrees": angle,
        "source_width": width,
        "source_height": height,
    }


def main() -> None:
    if len(sys.argv) < 3:
        raise SystemExit("usage: ocr_pdf_pages.py OUTPUT.json PAGE.png [PAGE.png ...]")
    output = Path(sys.argv[1]).resolve()
    # Keep inference pools bounded: unrestricted pools compete on every small crop.
    engine = RapidOCR(intra_op_num_threads=2, inter_op_num_threads=1)
    pages = [_ocr_page(engine, Path(raw_path).resolve()) for raw_path in sys.argv[2:]]
    output.write_text(json.dumps(pages, ensure_ascii=True), encoding="utf-8")


if __name__ == "__main__":
    main()
