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
