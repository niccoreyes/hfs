#!/usr/bin/env python3
"""Package the LOINC content that HTS's native ZIP importer leaves out.

HTS's built-in LOINC importer (`hts import --format loinc`, also used by the
bootstrap directory) reads only `LoincTable/Loinc.csv`, the component
hierarchy, and the linguistic variants. That leaves every LA answer code, every
LL answer list, the LP parts outside the hierarchy, and the LG groups unknown to
`$validate-code`.

This script reads the same LOINC release ZIP and writes a FHIR NPM package with:

* `CodeSystem` resources for `http://loinc.org` that carry only the codes the
  native importer does not load (LA, LL, LP, LG). HTS upserts concepts per code
  into the existing LOINC CodeSystem row, so these add to the native load and do
  not replace it. Codes the native importer already loads are left out, so
  their hierarchy edges and translations are not touched.
* One `ValueSet` per locally enumerated answer list at
  `http://loinc.org/vs/<LL id>`, with the answers in LOINC sequence order.
  Externally defined answer lists (ExtDefinedYN = Y) get no ValueSet, because
  their membership lives in another code system.

The package manifest declares `canonical: http://loinc.org`, which gives these
resources the same owner rank as the native LOINC import, so HTS accepts them on
the same CodeSystem row. The CodeSystem carries no `version`, matching the row
the native importer writes for a flat LOINC ZIP.

Usage: loinc-to-hts-package.py <Loinc_x.yy.zip> <destination.tgz> <version>
"""

from __future__ import annotations

import csv
import io
import json
import re
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

LOINC_URL = "http://loinc.org"
PACKAGE_NAME = "loinc.supplement.local"
CONCEPTS_PER_FILE = 10_000

LOINC_TABLE = "LoincTable/Loinc.csv"
HIERARCHY = "AccessoryFiles/ComponentHierarchyBySystem/ComponentHierarchyBySystem.csv"
ANSWER_LIST = "AccessoryFiles/AnswerFile/AnswerList.csv"
PART = "AccessoryFiles/PartFile/Part.csv"
PART_SNAPSHOT = "AccessoryFiles/ChangeSnapshot/PartChangeSnapshot.csv"
GROUP = "AccessoryFiles/GroupFile/Group.csv"
PARENT_GROUP = "AccessoryFiles/GroupFile/ParentGroup.csv"

# LOINC status values that HTS should report as inactive.
INACTIVE_STATUSES = {"DEPRECATED", "INACTIVE"}


def _rows(archive: zipfile.ZipFile, name: str):
    """Yield the rows of one CSV in the archive as dicts."""
    with archive.open(name) as raw:
        text = io.TextIOWrapper(raw, encoding="utf-8-sig", newline="")
        yield from csv.DictReader(text)


def _require(archive: zipfile.ZipFile, names: list[str]) -> None:
    present = set(archive.namelist())
    missing = [name for name in names if name not in present]
    if missing:
        raise ValueError(f"LOINC archive lacks {', '.join(missing)}")


def _concept(code: str, display: str, properties: list[dict[str, object]]) -> dict[str, object]:
    concept: dict[str, object] = {"code": code}
    if display:
        concept["display"] = display
    if properties:
        concept["property"] = properties
    return concept


def _status_properties(status: str) -> list[dict[str, object]]:
    status = status.strip().upper()
    if not status:
        return []
    properties: list[dict[str, object]] = [{"code": "STATUS", "valueString": status}]
    if status in INACTIVE_STATUSES:
        properties.append({"code": "inactive", "valueBoolean": True})
    return properties


def _native_codes(archive: zipfile.ZipFile) -> set[str]:
    """Codes HTS's native LOINC importer already loads from this archive."""
    codes = {row["LOINC_NUM"].strip() for row in _rows(archive, LOINC_TABLE)}
    for row in _rows(archive, HIERARCHY):
        for column in ("CODE", "IMMEDIATE_PARENT"):
            code = (row.get(column) or "").strip()
            if code:
                codes.add(code)
    codes.discard("")
    return codes


def _sequence(value: str) -> tuple[int, str]:
    value = value.strip()
    return (int(value), "") if value.isdigit() else (sys.maxsize, value)


def _value_set_name(list_id: str) -> str:
    return "LOINCAnswerList" + re.sub(r"[^A-Za-z0-9]", "_", list_id)


def build(source: Path, version: str) -> tuple[list[dict[str, object]], list[dict[str, object]], dict[str, int]]:
    with zipfile.ZipFile(source) as archive:
        _require(archive, [LOINC_TABLE, HIERARCHY, ANSWER_LIST, PART, GROUP, PARENT_GROUP])
        native = _native_codes(archive)

        answers: dict[str, str] = {}
        lists: dict[str, dict[str, object]] = {}
        for row in _rows(archive, ANSWER_LIST):
            list_id = row["AnswerListId"].strip()
            if not list_id:
                continue
            entry = lists.setdefault(
                list_id,
                {
                    "name": row["AnswerListName"].strip(),
                    "oid": row["AnswerListOID"].strip(),
                    "external": row["ExtDefinedYN"].strip().upper() == "Y",
                    "external_system": row["ExtDefinedAnswerListCodeSystem"].strip(),
                    "external_link": row["ExtDefinedAnswerListLink"].strip(),
                    "answers": [],
                },
            )
            answer = row["AnswerStringId"].strip()
            if not answer:
                continue
            display = row["DisplayText"].strip()
            if display and not answers.get(answer):
                answers[answer] = display
            else:
                answers.setdefault(answer, display)
            entry["answers"].append((_sequence(row["SequenceNumber"]), answer))

        parts: dict[str, tuple[str, str, str]] = {}
        for row in _rows(archive, PART):
            code = row["PartNumber"].strip()
            display = row["PartDisplayName"].strip() or row["PartName"].strip()
            parts[code] = (display, row["PartTypeName"].strip(), row["Status"].strip())

        # Retired parts that the release no longer lists in Part.csv.
        snapshot: dict[str, dict[str, str]] = {}
        if PART_SNAPSHOT in archive.namelist():
            for row in _rows(archive, PART_SNAPSHOT):
                code = row["PartNumber"].strip()
                if code and code not in parts:
                    snapshot.setdefault(code, {})[row["PROPERTY"].strip()] = row["ValueCurrent"].strip()

        groups: dict[str, tuple[str, str, str]] = {}
        for row in _rows(archive, PARENT_GROUP):
            groups[row["ParentGroupId"].strip()] = (row["ParentGroup"].strip(), row["Status"].strip(), "")
        for row in _rows(archive, GROUP):
            groups[row["GroupId"].strip()] = (
                row["Group"].strip(),
                row["Status"].strip(),
                row["ParentGroupId"].strip(),
            )

    concepts: list[dict[str, object]] = []
    counts = {"LA": 0, "LL": 0, "LP": 0, "LG": 0, "skipped_native": 0}

    def add(kind: str, concept: dict[str, object]) -> None:
        if concept["code"] in native:
            counts["skipped_native"] += 1
            return
        concepts.append(concept)
        counts[kind] += 1

    for code in sorted(answers):
        add("LA", _concept(code, answers[code], [{"code": "CLASSTYPE", "valueString": "LA"}]))

    for list_id in sorted(lists):
        entry = lists[list_id]
        properties: list[dict[str, object]] = []
        if entry["oid"]:
            properties.append({"code": "answer-list-oid", "valueString": entry["oid"]})
        properties.append({"code": "externally-defined", "valueBoolean": entry["external"]})
        if entry["external_system"]:
            properties.append({"code": "external-code-system", "valueString": entry["external_system"]})
        if entry["external_link"]:
            properties.append({"code": "external-link", "valueString": entry["external_link"]})
        add("LL", _concept(list_id, entry["name"], properties))

    for code in sorted(parts):
        display, part_type, status = parts[code]
        properties = [{"code": "PartTypeName", "valueString": part_type}] if part_type else []
        add("LP", _concept(code, display, properties + _status_properties(status)))
    for code in sorted(snapshot):
        values = snapshot[code]
        display = values.get("PartDisplayName") or values.get("PartName") or ""
        add("LP", _concept(code, display, _status_properties(values.get("STATUS", ""))))

    for code in sorted(groups):
        display, status, parent = groups[code]
        properties = [{"code": "parent", "valueCode": parent}] if parent else []
        add("LG", _concept(code, display, properties + _status_properties(status)))

    value_sets: list[dict[str, object]] = []
    for list_id in sorted(lists):
        entry = lists[list_id]
        if entry["external"] or not entry["answers"]:
            continue
        ordered: list[str] = []
        seen: set[str] = set()
        for _, answer in sorted(entry["answers"], key=lambda item: item[0]):
            if answer not in seen:
                seen.add(answer)
                ordered.append(answer)
        value_set: dict[str, object] = {
            "resourceType": "ValueSet",
            "id": list_id,
            "url": f"{LOINC_URL}/vs/{list_id}",
            "version": version,
            "name": _value_set_name(list_id),
            "title": entry["name"] or list_id,
            "status": "active",
            "publisher": "Regenstrief Institute, Inc.",
            "description": f"LOINC answer list {list_id}, built from LOINC {version} AnswerList.csv.",
            "compose": {
                "include": [
                    {
                        "system": LOINC_URL,
                        "concept": [
                            {"code": answer, "display": answers[answer]}
                            if answers.get(answer)
                            else {"code": answer}
                            for answer in ordered
                        ],
                    }
                ]
            },
        }
        if entry["oid"]:
            value_set["identifier"] = [{"system": "urn:ietf:rfc:3986", "value": f"urn:oid:{entry['oid']}"}]
        value_sets.append(value_set)

    counts["ValueSets"] = len(value_sets)
    counts["external_lists"] = sum(1 for entry in lists.values() if entry["external"])
    return concepts, value_sets, counts


def _code_system(concepts: list[dict[str, object]]) -> dict[str, object]:
    # Same id, name and title as HTS's native LOINC import, so a fresh
    # `resource_json` written by either import describes the same system.
    return {
        "resourceType": "CodeSystem",
        "id": "loinc",
        "url": LOINC_URL,
        "name": "LOINC",
        "title": "Logical Observation Identifiers Names and Codes (LOINC)",
        "status": "active",
        "publisher": "Regenstrief Institute, Inc.",
        "caseSensitive": False,
        "content": "complete",
        "property": [
            {"code": "STATUS", "type": "string", "description": "LOINC status"},
            {"code": "CLASSTYPE", "type": "string", "description": "LOINC code kind"},
            {"code": "PartTypeName", "type": "string", "description": "LOINC part type"},
            {"code": "answer-list-oid", "type": "string", "description": "Answer list OID"},
            {"code": "externally-defined", "type": "boolean", "description": "Answer list membership is defined outside LOINC"},
            {"code": "external-code-system", "type": "string", "description": "Code system of an externally defined answer list"},
            {"code": "external-link", "type": "string", "description": "Reference for an externally defined answer list"},
            {"code": "parent", "type": "code", "description": "Parent group"},
            {
                "code": "inactive",
                "uri": "http://hl7.org/fhir/concept-properties#inactive",
                "type": "boolean",
                "description": "LOINC status is DEPRECATED or INACTIVE",
            },
        ],
        "concept": concepts,
    }


def _add_json(package: tarfile.TarFile, arcname: str, resource: dict[str, object]) -> None:
    data = json.dumps(resource, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    info = tarfile.TarInfo(arcname)
    info.size = len(data)
    info.mode = 0o644
    info.mtime = 0
    package.addfile(info, io.BytesIO(data))


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    source, destination, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
    destination.parent.mkdir(parents=True, exist_ok=True)
    temp_fd, temp_name = tempfile.mkstemp(dir=destination.parent, suffix=".tgz.tmp")
    temp_package = Path(temp_name)
    try:
        concepts, value_sets, counts = build(source, version)
        manifest = {
            "name": PACKAGE_NAME,
            "version": version,
            "type": "IG",
            "canonical": LOINC_URL,
            "fhirVersions": ["4.0.1"],
            "dependencies": {"hl7.fhir.r4.core": "4.0.1"},
            "description": (
                "LOINC answer codes, answer lists, parts and groups that the native "
                "HTS LOINC importer does not load, plus answer-list ValueSets."
            ),
        }
        with open(temp_fd, "wb") as raw, tarfile.open(fileobj=raw, mode="w:gz") as package:
            _add_json(package, "package/package.json", manifest)
            for index in range(0, len(concepts), CONCEPTS_PER_FILE):
                chunk = concepts[index : index + CONCEPTS_PER_FILE]
                part = index // CONCEPTS_PER_FILE + 1
                _add_json(package, f"package/CodeSystem-loinc-supplement-{part:02d}.json", _code_system(chunk))
            for value_set in value_sets:
                _add_json(package, f"package/ValueSet-{value_set['id']}.json", value_set)
        temp_package.replace(destination)
        print(
            f"Prepared LOINC {version} supplement: {counts['LA']:,} LA, {counts['LL']:,} LL, "
            f"{counts['LP']:,} LP, {counts['LG']:,} LG concepts "
            f"({counts['skipped_native']:,} already loaded natively), "
            f"{counts['ValueSets']:,} answer-list ValueSets "
            f"({counts['external_lists']:,} externally defined lists without one)"
        )
    except (OSError, ValueError, KeyError, csv.Error, zipfile.BadZipFile, tarfile.TarError) as exc:
        temp_package.unlink(missing_ok=True)
        print(f"LOINC supplement preparation failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
