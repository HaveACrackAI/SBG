"""Recover explicit client labels from positioned PDF text, not project numbers."""
import re
import pdfplumber


def client_name(text):
    pattern = r"(?im)(?:(?<!\w)(?:FOR|CLIENT(?:[ \t]+NAME)?)[ \t]*:|^[ \t]*(?:FOR|CLIENT(?:[ \t]+NAME)?)[ \t]*(?=\s))\s*([^\n]+)"
    for match in re.finditer(pattern, text):
        value = re.split(r"\s{2,}|\b(?:Drawn by|Sheet Size|Project No|Date|Drawing No|Revision)\b", match[1], maxsplit=1, flags=re.I)[0].strip()
        if not re.search(r"[A-Za-z]", value) or re.match(r"(?:Project|Cover Sheet|Information|Construction|Scales|Approval|Tender)\b", value, re.I):
            continue
        return value
    return None


def client_from_pdf(pdf):
    try:
        with pdfplumber.open(str(pdf)) as document:
            for page in document.pages:
                value = client_name(page.extract_text() or '')
                if value:
                    return value
    except (OSError, ValueError):
        pass
    return None
