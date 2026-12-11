#!/usr/bin/env python3
"""Extract locally licensed WHO ICD-11 data; never distribute the output."""

from __future__ import annotations

import argparse
import concurrent.futures
import copy
import hashlib
import io
import json
import re
import sys
import tarfile
import time
import urllib.parse
import urllib.request
from pathlib import Path


def adapt_valuesets(out: Path, release: str) -> None:
    """Create local derivatives from existing extraction; never modify WHO originals."""
    cs = json.loads((out / 'CodeSystem.ndjson').read_text(encoding='utf-8'))
    uri_to_code = {p['valueString']: c['code'] for c in cs['concept']
                   for p in c.get('property', []) if p['code'] == 'entity'}
    root = f'http://id.who.int/icd/release/11/{release}/mms'
    derivatives = []
    skipped = 0
    for line in (out / 'ValueSet.ndjson').read_text(encoding='utf-8').splitlines():
        original = json.loads(line)
        vs = copy.deepcopy(original)
        if not vs.get('compose'):
            skipped += 1
            continue
        vs['id'] = 'local-' + vs['id']
        vs['url'] = 'https://hfs.local/icd11/' + release + original['url'][len(root):]
        vs['description'] = ('Local-only derivative of ' + original['url'] +
                             '. Do not distribute; WHO ICD-11 is CC BY-ND 3.0 IGO.')
        vs['copyright'] = 'WHO ICD-11, CC BY-ND 3.0 IGO; local derivative, not for distribution.'
        for include in vs['compose'].get('include', []):
            if include.get('system') != root:
                raise ValueError(f"unexpected system in {original['url']}")
            include['system'] = cs['url']
            for f in include.get('filter', []):
                if (f.get('property'), f.get('op')) != ('concept', 'is-a'):
                    raise ValueError(f"unexpected filter in {original['url']}: {f}")
                f['value'] = uri_to_code[f['value']]
        derivatives.append(vs)
    with (out / 'ValueSet-local-adapted.ndjson').open('w', encoding='utf-8') as f:
        for vs in derivatives:
            f.write(json.dumps(vs, ensure_ascii=False, separators=(',', ':')) + '\n')
    with tarfile.open(out / 'icd11-mms-local-adapted-valuesets.tgz', 'w:gz') as tar:
        def add(name, obj):
            data = json.dumps(obj, ensure_ascii=False, separators=(',', ':')).encode()
            info = tarfile.TarInfo('package/' + name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
        add('package.json', {'name': 'icd11.who.mms.local.adapted', 'version': release, 'fhirVersions': ['4.0.1']})
        for i, vs in enumerate(derivatives):
            add(f'ValueSet-{i}.json', vs)
    print(f'Created {len(derivatives)} local-only ValueSets; skipped {skipped} without compose.')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base-url', default='http://127.0.0.1:8091')
    parser.add_argument('--release', default='2026-01')
    parser.add_argument('--language', default='en')
    parser.add_argument('--output', type=Path, default=Path.home() / '.cache' / 'hfs' / 'icd11')
    parser.add_argument('--workers', type=int, default=8, choices=range(1, 9))
    parser.add_argument('--package', action='store_true', help='also create a local FHIR NPM package')
    parser.add_argument('--adapt-valuesets', action='store_true', help='create local-only adapted ValueSets from existing extracted NDJSON; do not distribute')
    args = parser.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9-]+', args.release) or not re.fullmatch(r'[A-Za-z0-9-]+', args.language):
        parser.error('release and language may only contain letters, digits and hyphens')
    base = args.base_url.rstrip('/')
    parsed = urllib.parse.urlsplit(base)
    if parsed.hostname not in ('localhost', '127.0.0.1', '::1') or parsed.scheme != 'http':
        parser.error('base URL must be a loopback HTTP server')
    out = args.output.expanduser().resolve() / (args.release + '_' + args.language)
    repo = Path(__file__).resolve().parent.parent
    if out.is_relative_to(repo):
        parser.error('output must be outside the repository')
    if args.adapt_valuesets:
        adapt_valuesets(out, args.release)
        return 0
    cache = out / 'entities'
    cache.mkdir(parents=True, exist_ok=True)
    root = f'http://id.who.int/icd/release/11/{args.release}/mms'
    headers = {'Accept': 'application/json', 'API-Version': 'v2', 'Accept-Language': args.language}
    failures = {}

    def request(url):
        parts = urllib.parse.urlsplit(url)
        if parts.hostname not in ('id.who.int', 'localhost', '127.0.0.1', '::1'):
            raise ValueError(f'unexpected WHO link: {url}')
        local = base + parts.path + (('?' + parts.query) if parts.query else '')
        for attempt in range(3):
            try:
                with urllib.request.urlopen(urllib.request.Request(local, headers=headers), timeout=30) as response:
                    return json.load(response)
            except Exception:
                if attempt == 2:
                    raise
                time.sleep(0.25 * (attempt + 1))

    def entity(uri):
        path = cache / (hashlib.sha256(uri.encode()).hexdigest() + '.json')
        if path.exists():
            with path.open(encoding='utf-8') as f:
                obj = json.load(f)
        else:
            obj = request(uri)
            if obj.get('@id') != uri:
                raise ValueError(f'wrong entity returned for {uri}: {obj.get("@id")}')
            tmp = path.with_suffix('.tmp')
            tmp.write_text(json.dumps(obj, ensure_ascii=False), encoding='utf-8')
            tmp.replace(path)
        return obj

    entities, seen, queue = {}, {root}, [root]
    start = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        active = {}
        while queue or active:
            while queue and len(active) < args.workers:
                uri = queue.pop()
                active[pool.submit(entity, uri)] = uri
            done, _ = concurrent.futures.wait(active, return_when=concurrent.futures.FIRST_COMPLETED)
            for future in done:
                uri = active.pop(future)
                try:
                    obj = future.result()
                    entities[uri] = obj
                    for child in obj.get('child', []):
                        if not child.startswith(root + '/'):
                            raise ValueError(f'unexpected child URI {child}')
                        if child not in seen:
                            seen.add(child)
                            queue.append(child)
                except Exception as e:
                    failures[uri] = str(e)
                if len(entities) % 2000 == 0:
                    print(f'entities={len(entities)} queued={len(queue)} failures={len(failures)}', file=sys.stderr, flush=True)

    # WHO search offers all installed classifications; retain only this MMS release.
    valuesets, total, offset, search_ids = {}, None, 0, set()
    while True:
        try:
            page = request(f'{base}/fhir/ValueSet?_count=1000&_getpagesoffset={offset}')
            total = page['total']
            entries = page.get('entry', [])
            for entry in entries:
                vs = entry['resource']
                if vs.get('id') in search_ids:
                    raise ValueError(f'duplicate ValueSet search id: {vs.get("id")}')
                search_ids.add(vs.get('id'))
                url = vs.get('url', '')
                if url.startswith(root + '/') and '/postcoordinationScale/' in url:
                    valuesets[url] = vs
            offset += len(entries)
            if offset >= total:
                break
            if not entries:
                raise ValueError('empty ValueSet page before reported total')
        except Exception as e:
            failures['ValueSet search offset ' + str(offset)] = str(e)
            break

    nodes = {u: v for u, v in entities.items() if u != root}
    codes = {u: (v.get('code') or ('urn:who-icd11:' + u[len(root)+1:].replace('/', ':'))) for u, v in nodes.items()}
    duplicates = {}
    reverse = {}
    for uri, code in codes.items():
        if code in reverse:
            duplicates.setdefault(code, [reverse[code]]).append(uri)
        reverse[code] = uri
    missing = sorted({p for v in nodes.values() for p in v.get('parent', []) if p != root and p not in nodes})
    child_edges = {(u, c) for u, v in entities.items() for c in v.get('child', [])}
    parent_edges = {(p, u) for u, v in nodes.items() for p in v.get('parent', [])}
    edge_mismatches = sorted(child_edges ^ parent_edges)
    refs = {s['@id'] for v in nodes.values() for s in v.get('postcoordinationScale', []) if '@id' in s}
    missing_vs = sorted(refs - valuesets.keys())
    concepts = []
    for uri, obj in sorted(nodes.items()):
        props = [{'code': 'entity', 'valueString': uri}]
        props += [{'code': 'parent', 'valueCode': codes[p]} for p in obj.get('parent', []) if p in codes]
        props += [{'code': 'child', 'valueCode': codes[c]} for c in obj.get('child', []) if c in codes]
        concept = {'code': codes[uri], 'display': obj.get('title', {}).get('@value', ''), 'property': props}
        if obj.get('definition', {}).get('@value'):
            concept['definition'] = obj['definition']['@value']
        names = set()
        for term in obj.get('indexTerm', []) + obj.get('inclusion', []):
            if term.get('foundationReference') and term['foundationReference'] != obj.get('source'):
                continue
            label = term.get('label', {})
            value = label.get('@value')
            if value and value != concept['display']:
                names.add((label.get('@language', args.language), value))
        if names:
            # HTS chooses the first matching language designation for display.
            concept['designation'] = [{'language': args.language, 'value': concept['display']}] + [{'language': lang, 'value': value} for lang, value in sorted(names)]
        concepts.append(concept)
    complete = not (failures or missing or duplicates or missing_vs or edge_mismatches or root not in entities)
    cs = {'resourceType': 'CodeSystem', 'id': 'who-icd11-mms-' + args.release, 'url': 'http://id.who.int/icd/release/11/mms', 'version': args.release, 'language': args.language, 'status': 'active', 'publisher': 'World Health Organization', 'copyright': 'WHO ICD-11, CC BY-ND 3.0 IGO; local use only.', 'caseSensitive': True, 'hierarchyMeaning': 'grouped-by', 'content': 'complete' if complete else 'fragment', 'count': len(concepts), 'property': [{'code': 'entity', 'type': 'string'}, {'code': 'parent', 'type': 'code'}, {'code': 'child', 'type': 'code'}], 'concept': concepts}
    report = {'release': args.release, 'language': args.language, 'entities_including_root': len(entities), 'concepts': len(nodes), 'coded': sum(bool(v.get('code')) for v in nodes.values()), 'uncoded': sum(not v.get('code') for v in nodes.values()), 'residual_other': sum(u.endswith('/other') for u in nodes), 'residual_unspecified': sum(u.endswith('/unspecified') for u in nodes), 'x_codes': sum(v.get('code', '').startswith('X') for v in nodes.values()), 'multi_parent_nodes': sum(len(v.get('parent', [])) > 1 for v in nodes.values()), 'parent_edges': sum(len(v.get('parent', [])) for v in nodes.values()), 'missing_parents': missing, 'edge_mismatches': edge_mismatches, 'duplicate_codes': duplicates, 'failures': failures, 'valueset_search_total': total, 'valueset_search_returned': offset, 'mms_postcoordination_valuesets': len(valuesets), 'referenced_postcoordination_valuesets': len(refs), 'missing_referenced_valuesets': missing_vs, 'content': cs['content'], 'elapsed_seconds': round(time.monotonic()-start, 1)}
    for name, resources in [('CodeSystem', [cs]), ('ValueSet', [valuesets[k] for k in sorted(valuesets)])]:
        with (out / (name + '.ndjson')).open('w', encoding='utf-8') as f:
            for resource in resources:
                f.write(json.dumps(resource, ensure_ascii=False, separators=(',', ':')) + '\n')
    (out / 'reconciliation.json').write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')
    if args.package:
        with tarfile.open(out / 'icd11-mms-local.tgz', 'w:gz') as tar:
            def add(name, obj):
                data = json.dumps(obj, ensure_ascii=False, separators=(',', ':')).encode()
                info = tarfile.TarInfo('package/' + name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
            add('package.json', {'name': 'icd11.who.mms.local', 'version': args.release, 'fhirVersions': ['4.0.1']})
            add('CodeSystem-icd11.json', cs)
            for i, vs in enumerate(valuesets.values()):
                add(f'ValueSet-{i}.json', vs)
    print(json.dumps(report, indent=2, ensure_ascii=False))
    print(f'Output: {out}', file=sys.stderr)
    return 0 if complete else 1


if __name__ == '__main__':
    sys.exit(main())
