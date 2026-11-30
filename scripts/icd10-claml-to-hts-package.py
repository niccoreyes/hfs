#!/usr/bin/env python3
"""Package a WHO ICD-10 ClaML ZIP archive as a hierarchical FHIR CodeSystem.

The generated NPM package is stored in the user's cache and imported by the
loopback-only HTS instance started by run.sh.
"""

from __future__ import annotations

import io
import json
import re
import sys
import tarfile
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path


def _preferred_label(cls: ET.Element) -> str:
    for rubric in cls.findall("Rubric"):
        if rubric.get("kind") == "preferred":
            label = rubric.find("Label")
            if label is not None:
                text = " ".join("".join(label.itertext()).split())
                if text:
                    return text
    return ""


def _build_concept_node(
    code: str,
    nodes: dict[str, dict[str, object]],
    children_by_parent: dict[str, list[str]],
) -> dict[str, object]:
    node = dict(nodes[code])
    child_codes = children_by_parent.get(code)
    if child_codes:
        node["concept"] = [
            _build_concept_node(child, nodes, children_by_parent)
            for child in child_codes
        ]
    return node


def main() -> int:
    if len(sys.argv) != 4:
        print(
            "usage: icd10-claml-to-hts-package.py icd10.xml.zip output.tgz VERSION",
            file=sys.stderr,
        )
        return 2

    source = Path(sys.argv[1])
    destination = Path(sys.argv[2])
    version = sys.argv[3]
    if not re.fullmatch(r"[A-Za-z0-9._-]+", version):
        print(f"invalid ICD-10 version: {version}", file=sys.stderr)
        return 2

    code_system_path = destination.with_suffix(".codesystem.json")
    temp_package = destination.with_suffix(".tgz.tmp")

    try:
        with zipfile.ZipFile(source) as archive:
            xml_entries = [
                name
                for name in archive.namelist()
                if name.lower().endswith(".xml") and not Path(name).name.startswith(".")
            ]
            if len(xml_entries) != 1:
                raise ValueError(
                    f"expected one ClaML XML file in {source}, found {xml_entries!r}"
                )

            with archive.open(xml_entries[0]) as zipped_xml:
                root = ET.parse(zipped_xml).getroot()

        title_el = root.find("Title")
        release_date = (
            title_el.get("date") if title_el is not None and title_el.get("date") else version
        )
        title_text = (
            "".join(title_el.itertext()).strip()
            if title_el is not None and "".join(title_el.itertext()).strip()
            else f"WHO ICD-10 ({version})"
        )

        nodes: dict[str, dict[str, object]] = {}
        children_by_parent: dict[str, list[str]] = {}
        root_codes: list[str] = []

        for cls in root.findall("Class"):
            code = (cls.get("code") or "").strip()
            kind = (cls.get("kind") or "").strip()
            if not code:
                raise ValueError("ClaML <Class> missing code attribute")
            if code in nodes:
                raise ValueError(f"duplicate ICD-10 code in ClaML: {code}")

            display = _preferred_label(cls)
            if not display:
                raise ValueError(f"ICD-10 code {code!r} is missing a preferred label")

            concept: dict[str, object] = {"code": code, "display": display}
            if kind:
                concept["property"] = [{"code": "kind", "valueCode": kind}]
            nodes[code] = concept

            supers = [
                (sc.get("code") or "").strip()
                for sc in cls.findall("SuperClass")
                if (sc.get("code") or "").strip()
            ]
            if supers:
                children_by_parent.setdefault(supers[0], []).append(code)
            else:
                root_codes.append(code)

        if not nodes:
            raise ValueError("ClaML archive contained no <Class> elements")

        for parent_code in children_by_parent:
            if parent_code not in nodes:
                raise ValueError(f"SuperClass {parent_code!r} not found in ClaML classes")

        top_concepts = [
            _build_concept_node(code, nodes, children_by_parent) for code in root_codes
        ]

        code_system = {
            "resourceType": "CodeSystem",
            "id": f"icd10-who-{version}",
            "url": "http://hl7.org/fhir/sid/icd-10",
            "version": version,
            "name": f"WHOICD10_{re.sub(r'[^A-Za-z0-9]', '_', version)}",
            "title": title_text,
            "status": "active",
            "experimental": False,
            "date": release_date,
            "publisher": "World Health Organization",
            "description": (
                "WHO International Statistical Classification of Diseases and Related "
                f"Health Problems, 10th Revision ({version}), packaged from ClaML."
            ),
            "copyright": (
                "International Statistical Classification of Diseases and Related Health "
                "Problems, 10th Revision (ICD-10). © World Health Organization."
            ),
            "caseSensitive": True,
            "hierarchyMeaning": "is-a",
            "content": "complete",
            "property": [
                {
                    "code": "kind",
                    "description": "ClaML class kind (chapter, block, or category)",
                    "type": "code",
                }
            ],
            "count": len(nodes),
            "concept": top_concepts,
        }

        destination.parent.mkdir(parents=True, exist_ok=True)
        with code_system_path.open("w", encoding="utf-8", newline="") as out:
            json.dump(code_system, out, ensure_ascii=False, separators=(",", ":"))

        manifest = {
            "name": "icd10.who.r4",
            "version": version,
            "type": "IG",
            "canonical": "http://hl7.org/fhir/sid/icd-10",
            "fhirVersions": ["4.0.1"],
            "dependencies": {"hl7.fhir.r4.core": "4.0.1"},
            "description": (
                "Local FHIR CodeSystem representation of WHO ICD-10 built from ClaML."
            ),
        }
        manifest_bytes = json.dumps(
            manifest, ensure_ascii=False, separators=(",", ":")
        ).encode("utf-8")

        with tarfile.open(temp_package, "w:gz") as package:
            manifest_info = tarfile.TarInfo("package/package.json")
            manifest_info.size = len(manifest_bytes)
            manifest_info.mode = 0o644
            manifest_info.mtime = 0
            package.addfile(manifest_info, io.BytesIO(manifest_bytes))
            package.add(
                str(code_system_path),
                arcname=f"package/CodeSystem-icd10-who-{version}.json",
            )
        temp_package.replace(destination)
        code_system_path.unlink()
        print(f"Prepared WHO ICD-10 {version}: {len(nodes):,} concepts")
    except (OSError, ValueError, ET.ParseError, zipfile.BadZipFile, tarfile.TarError) as exc:
        code_system_path.unlink(missing_ok=True)
        temp_package.unlink(missing_ok=True)
        print(f"WHO ICD-10 import preparation failed: {exc}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
