# Local runner: `scripts/run.sh`

`scripts/run.sh` starts a local HFS + HTS stack with PH Core 0.2.1 (R4) and
local terminology (LOINC 2.83, SNOMED GPS, WHO ICD-10 2019). It also starts
`sof-server` and `fhirpath-server` by default.

```bash
./scripts/run.sh               # prepare, build and start everything
./scripts/run.sh --check-only  # run every check, start nothing
```

Keep the diagrams below in step with the script when you change it.

## How the pieces fit

```mermaid
flowchart LR
  subgraph IN["Inputs"]
    Z["Licensed ZIPs in the repo root<br/>LOINC 2.83 · SNOMED GPS · WHO ICD-10"]
    P["FHIR NPM packages<br/>PH Core 0.2.1 · R4 core · extensions · HL7 terminology"]
    S["Built-in HTS seeds<br/>crates/hts/terminology-data"]
  end
  subgraph PREP["Prepared on this machine (cache dir)"]
    C["Package cache<br/>sha256-verified downloads"]
    V["Converted packages<br/>SNOMED GPS · ICD-10 · LOINC supplement"]
    B["HTS bootstrap folder"]
  end
  subgraph RUN["Running servers"]
    HTS["HTS :8090<br/>data/hts.db"]
    HFS["HFS :8080<br/>fhir.db · PH Core profiles"]
    SOF["sof-server :8081"]
    FP["fhirpath-server :3000"]
  end
  P --> C --> B
  Z --> V --> B
  Z -- "LOINC ZIP" --> B
  S --> B
  B --> HTS
  HTS -- "terminology" --> HFS
  HTS -- "terminology" --> FP
```

The cache dir is `~/Library/Caches/hfs/ph-core/0.2.1` on macOS
(`$XDG_CACHE_HOME` or `~/.cache` elsewhere). The script never deletes
`fhir.db` or `data/hts.db`.

## What it does, step by step

```mermaid
flowchart TD
  A(["./scripts/run.sh"]) --> S1
  S1["1 · Check the machine<br/>required tools · take the runner lock"]
  S1 --> R{"Another run.sh<br/>already running?"}
  R -- "yes" --> K["Stop it safely:<br/>TERM the old runner, which stops its servers;<br/>stop a leftover hts holding data/hts.db"]
  K --> S2
  R -- "no" --> S2
  S2["2 · Check licensed ZIPs<br/>present, not corrupt, expected files inside"]
  S2 --> S3["3 · Get FHIR packages<br/>download if not cached · verify sha256, name, version"]
  S3 --> S4["4 · Convert terminology<br/>SNOMED GPS · ICD-10 · LOINC supplement<br/>(only when source or converter changed)"]
  S4 --> S5["5 · Fill the HTS bootstrap folder<br/>packages · seeds · LOINC ZIP"]
  S5 --> S6["6 · Check PH Core contents<br/>35 profiles · 18 extensions · Practitioner identifier SearchParameter"]
  S6 --> CO{"--check-only?"}
  CO -- "yes" --> END1(["Print 'Checks passed' and exit"])
  CO -- "no" --> S7["7 · Build and clean up<br/>ports free · cargo build · prune stale build files"]
  S7 --> S8a["8 · Start HTS<br/>imports new bootstrap files (first run: up to 15 min)"]
  S8a --> S8b["LOINC self-test<br/>validate · lookup · answer-list expand"]
  S8b --> S8c["Start HFS, then sof-server and fhirpath-server"]
  S8c --> S8d["Load 53 PH Core / extension profiles into HFS<br/>activate PH Core Practitioner identifier search"]
  S8d --> S9["9 · Watch<br/>print URLs · check every second that all servers live"]
  S9 --> X{"Ctrl-C / Ctrl-Z,<br/>a server crashes,<br/>or a new run.sh starts"}
  X --> END2(["Stop all servers · release ports and databases"])

  classDef check fill:#dbeafe,stroke:#3b82f6,color:#1e3a8a
  classDef prep fill:#ccfbf1,stroke:#14b8a6,color:#134e4a
  classDef build fill:#ede9fe,stroke:#8b5cf6,color:#4c1d95
  classDef serve fill:#fef3c7,stroke:#f59e0b,color:#78350f
  class S1,S2,R,K check
  class S3,S4,S5,S6,CO prep
  class S7 build
  class S8a,S8b,S8c,S8d,S9,X serve
```

Steps 1–7 take seconds when nothing changed. Slow cases: a rebuild after code
changes (minutes), and HTS importing new bootstrap files (up to 15 minutes the
first time).

## Settings

| Variable | Default | Effect |
|---|---|---|
| `HFS_BUILD_PROFILE` | `debug` | `debug`, `release`, or `prebuilt` (uses `HFS_BIN_DIR`) |
| `HFS_RUN_SOF_SERVER` | `true` | `false` skips sof-server |
| `HFS_RUN_FHIRPATH_SERVER` | `true` | `false` skips fhirpath-server |
| `HFS_PH_CORE_REPLACE_RUNNING` | `true` | `false` refuses to start while another instance runs, instead of replacing it |
| `HFS_PH_CORE_REPLACE_TIMEOUT_SECS` | `60` | how long to wait for the old instance to stop |
| `HFS_PH_CORE_HTS_READY_TIMEOUT_SECS` | `900` | how long to wait for HTS to become ready |
| `HFS_PH_CORE_LOINC_ZIP`, `HFS_PH_CORE_SNOMED_GPS_ZIP`, `HFS_PH_CORE_ICD10_ZIP` | repo root files | terminology archive paths |
| `HFS_SERVER_PORT`, `HTS_SERVER_PORT`, `SOF_SERVER_PORT`, `FHIRPATH_SERVER_PORT` | 8080, 8090, 8081, 3000 | ports |

## Build files

Every build keeps only the files the current build uses. Cargo's leftovers
from older builds and the incremental cache are deleted after each build, so
`target/<profile>` stays near one build's size (about 5 GB for debug).
