"""Evidence-backed, offline AI review of an existing drawing packet.

The connected assistant supplies the review; this module does not contact an AI
provider or change the original packet or model.
"""
import argparse
import copy
import hashlib
import json
import math
from pathlib import Path
import re


PROJECT_FIELDS = {"project_name", "client_name", "street_address", "suburb",
                  "postcode", "lot", "deposited_plan"}
AREA_FIELDS = {"area_including_access_m2", "area_excluding_access_m2"}


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def read(path):
    return json.loads(Path(path).read_text(encoding="utf-8-sig"))


def write_new(path, value):
    with Path(path).open("x", encoding="utf-8") as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2, allow_nan=False)
        stream.write("\n")


def allowed(path):
    parts = path.split("/")[1:]
    if len(parts) == 2 and parts[0] == "project_fields":
        return parts[1] in PROJECT_FIELDS
    if len(parts) == 2 and parts[0] == "site_evidence":
        return parts[1] in AREA_FIELDS
    return bool(re.fullmatch(
        r"/(levels|plan_areas)/\d+/plan_evidence/rooms/\d+/(name|floor_finish)", path))


def parent(packet, path):
    if not allowed(path):
        raise ValueError(f"Unsupported review field: {path}")
    parts = path.split("/")[1:]
    node = packet
    for key in parts[:-1]:
        node = node[int(key)] if isinstance(node, list) else node[key]
    return node, parts[-1]


def evidence_ok(packet, evidence):
    pages = {row["page"] for row in packet.get("pages", [])}
    if not isinstance(evidence, list) or not evidence:
        raise ValueError("A drawing page and visible source text are required")
    for row in evidence:
        if type(row.get("page")) is not int or row["page"] not in pages:
            raise ValueError("Evidence refers to an unavailable drawing page")
        quote = row.get("quote")
        if not isinstance(quote, str) or not quote.strip() or len(quote) > 1500:
            raise ValueError("Evidence needs a short source quotation")


def source_info(packet):
    path = Path(packet["source"]["pdf_path"])
    return {"path": str(path), "sha256": digest(path)}


def prepare(packet_path):
    packet = read(packet_path)
    return {"schema": 1, "baseline_sha256": digest(packet_path),
            "source": source_info(packet), "dwelling_mode": packet.get("dwelling_mode"),
            "packet": packet, "changes": [], "issues": []}


def apply_review(packet_path, review):
    baseline = read(packet_path)
    if review.get("schema") != 1 or review.get("baseline_sha256") != digest(packet_path):
        raise ValueError("Review does not match this baseline packet")
    if review.get("source") != source_info(baseline):
        raise ValueError("Source drawing has changed since review")
    candidate = copy.deepcopy(baseline)
    accepted, deferred, seen = [], [], set()
    for change in review.get("changes", []):
        path = change["path"]
        if path in seen:
            raise ValueError("Duplicate correction for the same field")
        seen.add(path)
        evidence_ok(baseline, change.get("evidence"))
        target, key = parent(candidate, path)
        if "before" not in change or target.get(key) != change["before"]:
            raise ValueError("Correction's original value does not match")
        value = change.get("value")
        if path.startswith("/site_evidence/"):
            if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
                raise ValueError("Site area must be a positive finite number")
        elif value is not None and (not isinstance(value, str) or len(value) > 500):
            raise ValueError("Reviewed label must be text or null")
        confidence = change.get("confidence")
        if type(confidence) not in (int, float) or not 0 <= confidence <= 1:
            raise ValueError("Confidence must be between zero and one")
        if not isinstance(change.get("reason"), str) or not change["reason"].strip():
            raise ValueError("Each correction needs a reason")
        if path.startswith(("/levels/", "/plan_areas/")) and baseline.get("dwelling_mode") == "multi":
            area = baseline[path.split("/")[1]][int(path.split("/")[2])]
            context = change.get("context", {})
            if not area.get("unit_id") or context.get("unit_id") != area["unit_id"] or context.get("level_id") != area.get("level_id"):
                raise ValueError("Room correction needs the matching unit and floor")
        if confidence < 0.9:
            deferred.append(change)
        else:
            target[key] = value
            accepted.append(change)
    issues = review.get("issues", [])
    if not isinstance(issues, list):
        raise ValueError("Issues must be a list")
    for issue in issues:
        if not isinstance(issue.get("description"), str) or not issue["description"].strip():
            raise ValueError("Each unresolved issue needs a description")
        evidence_ok(baseline, issue.get("evidence"))
    candidate["status"] = "review_required"
    candidate["ai_assistance"] = {"schema": 1, "mode": "connected_assistant_review",
        "baseline_sha256": review["baseline_sha256"], "source": review["source"],
        "corrections": accepted, "deferred": deferred, "issues": issues,
        "validation": "Structure and provenance checked; human drawing review required"}
    # A candidate must never masquerade as the original packet location.
    candidate.pop("packet_path", None)
    return candidate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "apply"))
    parser.add_argument("packet", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--review", type=Path)
    args = parser.parse_args()
    if args.output.resolve() == args.packet.resolve():
        parser.error("Output must be separate from the baseline")
    if args.action == "apply" and not args.review:
        parser.error("A connected assistant review file is required")
    result = prepare(args.packet) if args.action == "prepare" else apply_review(args.packet, read(args.review))
    write_new(args.output, result)


if __name__ == "__main__":
    main()
