# Securing WHO ICD-10 and ICD-11 Distributions

HTS currently includes an importer for **ICD-10-CM** (the US clinical modification, in `crates/hts/src/import/icd10_cm.rs`), not **WHO ICD-10** (`http://hl7.org/fhir/sid/icd-10`) or **WHO ICD-11** (`http://id.who.int/icd/release/11/mms`). This note documents how the local WHO ICD-10 archive was obtained and how WHO ICD-10 and ICD-11 distributions are sourced.

> **Copyright and repository hygiene:** WHO holds copyright on ICD-10 and ICD-11. Do not commit downloaded archives to git or bake them into container images. `/icd102019en.xml.zip` is listed in `.gitignore` and `docker/ph-core/Dockerfile.dockerignore` alongside `/Loinc_2.83.zip` and `/SnomedINTL_GPSRelease_PRODUCTION_20260101T120000Z.zip`.

---

## WHO ICD-10 (2019 ClaML)

### Local archive

- **Local path:** `/icd102019en.xml.zip` (repository root, gitignored)
- **Source index:** <https://icdcdn.who.int/icd10/index.html>
- **Download URL:** <https://icdcdn.who.int/icd10/claml/icd102019en.xml.zip>
- **Format:** ClaML 2.0.0 XML (`icd102019en.xml`, 9,575,324 bytes uncompressed)
- **Metadata in XML:**
  - `<Identifier authority="WHO" uid="icd10_20210322"/>`
  - `<Title date="2020-03-22" name="ICD-10-EN" version="2019-covid-expanded">`
  - Class kinds: `chapter`, `block`, `category`
- **SHA-256:** `344c571aa9aed3b9ad1c80261b7828c45cfb5fc0b1a5da64aecef354dff5b3d9`

### How it was secured

No WHO login or API token was required on the WHO CDN index. The archive was downloaded directly over HTTPS and verified:

```bash
curl -fSL -o icd102019en.xml.zip https://icdcdn.who.int/icd10/claml/icd102019en.xml.zip
shasum -a 256 icd102019en.xml.zip
unzip -l icd102019en.xml.zip
```

### Startup integration

`scripts/run.sh` (and `compose.yaml` via `HFS_PH_CORE_ICD10_ZIP`) packages `/icd102019en.xml.zip` into a cached FHIR R4 NPM package (`icd10.who.r4`, `icd10-who-r4-2019.tgz`) using `scripts/icd10-claml-to-hts-package.py` and stages it into `HTS_BOOTSTRAP_DIR` so HTS imports `http://hl7.org/fhir/sid/icd-10` on startup.

### Other WHO ICD-10 releases

- Older English ClaML releases (`2016`, `2015`, `2014`, `2010`, `2008`) are published under the same CDN directory as `https://icdcdn.who.int/icd10/claml/icd1020XXen.xml.zip`.
- `meta/icd102019enMeta.zip` on the same index provides flat text files without hierarchy; ClaML is preferred for building a FHIR `CodeSystem` with parent–child relationships.
- Confirm which edition a target IG (such as PH Core / PhilHealth) expects before importing.

---

## WHO ICD-11 (MMS Linearization)

WHO ICD-11 (`http://id.who.int/icd/release/11/mms`, CC BY-ND 3.0 IGO) is available from three official channels:

1. **Local Docker container (`whoicd/icd-api`) — best for bulk export/import:**
   WHO's offline copy of the ICD API. Requires no OAuth client credentials and has no rate limits, making it suitable for walking the MMS tree offline to generate a `CodeSystem` bundle.
2. **WHO ICD API (`https://icd.who.int/icdapi`):**
   Requires free registration for an OAuth2 client ID and secret (token endpoint: `https://icdaccessmanagement.who.int/connect/token`). Better suited for online lookups than bulk tree traversal.
3. **Browser downloads (`icd.who.int/browse/...` → Info / Downloads):**
   Provides **ClaML** (full structure, shareable with a WHO ICD-10 ClaML importer) and **SimpleTabulation** (spreadsheet with code, title, depth, and chapter).

### Local extraction (2026-01, English)

The local source is WHO's `whoicd/icd-api` container. The image used here is pinned to `whoicd/icd-api@sha256:1b77eb6dc43e0c65a12e9e9340ad178493c93488e728d0d936507cc57ada1b7c`. ICD-11 is licensed under CC BY-ND 3.0 IGO; the extraction and transformed resources are for local use, not distribution. Starting the image with `acceptLicense=true` accepts the image's licence terms. Review those terms before running it. Only run this command if the container is not already running:

```bash
docker run -d --name who-icd11 -p 127.0.0.1:8091:80 \
  -e acceptLicense=true -e include=2026-01_en \
  -e fhirSupport=true -e saveAnalytics=false \
  whoicd/icd-api@sha256:1b77eb6dc43e0c65a12e9e9340ad178493c93488e728d0d936507cc57ada1b7c
# Wait until the API responds; initialization can take several minutes.
until curl -fsS -o /dev/null -H 'API-Version: v2' -H 'Accept-Language: en' \
  -H 'Accept: application/json' http://127.0.0.1:8091/icd/release/11/2026-01/mms; do sleep 5; done
python3 scripts/icd11-extract-ndjson.py --package
```

The Python 3 standard-library extractor caches raw entity responses, resumes by URI and uses at most eight concurrent requests. `--release`, `--language`, `--base-url`, and `--output` are configurable; the container must include the corresponding release and language. Its default output is `~/.cache/hfs/icd11/2026-01_en/`, outside the repository. It produces `CodeSystem.ndjson`, `ValueSet.ndjson`, `reconciliation.json`, cached raw entities and, with `--package`, `icd11-mms-local.tgz`. Do not commit or distribute these outputs. A failed or inconsistent crawl emits a `fragment` CodeSystem and exits nonzero; inspect the report and rerun to retry missing responses. `complete` means the reachable tree and retrieved ValueSets reconciled, not that an independent WHO inventory verified every published entity.

The CodeSystem uses WHO's MMS canonical and release. Uncoded grouping nodes receive stable local `urn:who-icd11:...` codes, and every concept retains its WHO entity URI and parent/child properties. The WHO ValueSets are stored unmodified. Their release-specific compose system and URI-valued filters differ from the generated CodeSystem's canonical and short codes, so importing the originals does not establish that HTS can expand them correctly. Do not assume that import success proves ValueSet expansion works.

For local testing only, after extraction, `python3 scripts/icd11-extract-ndjson.py --adapt-valuesets` creates separate ValueSet derivatives with `https://hfs.local/icd11/` canonicals and translated filter references, plus a separate bootstrap package. It skips definitions without a compose and leaves WHO originals unchanged. These are local derivatives of CC BY-ND 3.0 IGO content: do not distribute them. Successful expansion alone does not establish equivalence to WHO; compare complete code sets before use. `scripts/run.sh` picks up the local original and adapted packages when present in `~/.cache/hfs/icd11/2026-01_en/` (or `HFS_ICD11_CACHE_DIR`) and skips missing packages with a note.

An observed 2026-01 crawl retrieved 37,212 entities including the root, or 37,211 concepts: 35,692 coded and 1,519 uncoded. There were 2,532 `/other` and 2,842 `/unspecified` residual nodes, and no multi-parent nodes or inconsistent child/parent edges. The X chapter contained 17,753 nodes, including 17,160 coded and 593 uncoded nodes. There were no missing parents, duplicate codes or failed requests. These are observed local API counts, not independent WHO published totals.

The FHIR CapabilityStatement advertises ValueSet read and search. Paginated `/fhir/ValueSet` returned 25,354 results across the installed MMS and ICF classifications, including 23,041 MMS postcoordination ValueSets; all 23,041 references found on crawled MMS entities matched those results. This establishes agreement for the installed API, not completeness across other releases or classifications. `/mms/codeinfo` returned 404, search returned query matches, and a whole-system FHIR `$expand` request failed with 400; no independent bulk count was established. The Foundation root also exposes child links: sampling the ICD branch through five levels found 14,130 distinct URIs, with 10,982 newly discovered at the last sampled level. It was not fully crawled, so its total size is unknown.
