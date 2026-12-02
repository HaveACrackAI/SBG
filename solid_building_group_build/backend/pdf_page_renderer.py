"""Render one selected PDF page for the manual SketchUp plan importer."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

from pypdf import PdfReader


def find_pdftoppm() -> Path:
    home = Path.home()
    candidates = [
        home
        / ".cache/codex-runtimes/codex-primary-runtime/dependencies/native/poppler/Library/bin/pdftoppm.exe"
    ]
    candidates += list(
        home.glob(".cache/codex-runtimes/*/dependencies/native/poppler/Library/bin/pdftoppm.exe")
    )
    candidates += list(home.glob(".cache/codex-runtimes/*/dependencies/poppler/**/pdftoppm.exe"))
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise RuntimeError("The local PDF renderer is unavailable.")


def main() -> None:
    if len(sys.argv) not in (4, 5):
        raise SystemExit("usage: pdf_page_renderer.py DRAWINGS.pdf PAGE_NUMBER OUTPUT.png")

    pdf = Path(sys.argv[1]).resolve()
    page_number = int(sys.argv[2])
    output = Path(sys.argv[3]).resolve()
    dpi = int(sys.argv[4]) if len(sys.argv) == 5 else 150
    if not 72 <= dpi <= 400:
        raise ValueError("Preview resolution must be between 72 and 400 DPI.")
    if not pdf.is_file() or pdf.suffix.lower() != ".pdf":
        raise ValueError("Choose an architectural drawing PDF.")

    page_count = len(PdfReader(str(pdf)).pages)
    if page_number < 1 or page_number > page_count:
        raise ValueError(f"Choose a page from 1 to {page_count}.")

    output.parent.mkdir(parents=True, exist_ok=True)
    prefix = output.with_suffix("")
    subprocess.run(
        [
            str(find_pdftoppm()),
            "-f",
            str(page_number),
            "-l",
            str(page_number),
            "-singlefile",
            "-png",
            "-r",
            str(dpi),
            str(pdf),
            str(prefix),
        ],
        check=True,
        capture_output=True,
        creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0),
    )
    if not output.is_file():
        raise RuntimeError("The selected PDF page was not rendered.")


if __name__ == "__main__":
    main()
