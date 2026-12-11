#!/usr/bin/env bash
set -euo pipefail

# Run HFS + HTS with PH Core 0.2.1 R4, its pinned NPM dependency closure,
# local LOINC (native ZIP import plus a supplement package for answer lists,
# parts and groups), and the local SNOMED GPS release. HFS loads PH Core profiles and
# referenced extension definitions, and activates the PH Core Practitioner
# identifier override. The GPS CodeSystem is flat: membership/display only.
#
# Profile registries are process-local, so this runner loads definitions into
# this HFS process before reporting ready. Default databases: ./fhir.db and
# ./data/hts.db. Local terminology ZIPs are not copied into the repository.
#
# Standalone servers also start by default. Set HFS_RUN_SOF_SERVER=false or
# HFS_RUN_FHIRPATH_SERVER=false to skip one. SOF_SERVER_HOST/SOF_SERVER_PORT
# default to 127.0.0.1:8081, and FHIRPATH_SERVER_HOST/FHIRPATH_SERVER_PORT
# default to 127.0.0.1:3000. Both use the local HTS for terminology.

readonly PH_CORE_VERSION="0.2.1"
readonly PH_CORE_NAME="fhir.ph.core.r4"
readonly PH_CORE_URL="https://github.com/UPM-NTHC/ph-core/releases/download/0.2.1/package.r4.tgz"
readonly PH_CORE_SHA256="c9d239dbf8ec55e7f3e2234cd7d02ee294605f8bc5cba8377b00871c65f1f069"
readonly PH_CORE_SP_ID="practitioner-identifier"
readonly PH_CORE_SP_URL="https://fhir.doh.gov.ph/phcore/SearchParameter/practitioner-identifier"
readonly PH_CORE_SP_EXPRESSION="Practitioner.identifier | Practitioner.qualification.identifier"

# Direct and transitive dependencies from the pinned package manifests.
readonly EXT_R4_53_NAME="hl7.fhir.uv.extensions.r4"
readonly EXT_R4_53_VERSION="5.3.0"
readonly EXT_R4_53_URL="https://packages.fhir.org/hl7.fhir.uv.extensions.r4/5.3.0"
readonly EXT_R4_53_SHA256="dfbc3ac95df91ed845cc6b60920d2875f679361fa0e16f227cee93c4a9ab2104"
readonly THO_R4_74_NAME="hl7.terminology.r4"
readonly THO_R4_74_VERSION="7.4.0"
readonly THO_R4_74_URL="https://packages.fhir.org/hl7.terminology.r4/7.4.0"
readonly THO_R4_74_SHA256="1dc558c204f5ee1f2b96ab9a8cd83d0811475b08a4e06a7c2bcea55d1ab116ed"
readonly THO_R4_71_NAME="hl7.terminology.r4"
readonly THO_R4_71_VERSION="7.1.0"
readonly THO_R4_71_URL="https://packages.fhir.org/hl7.terminology.r4/7.1.0"
readonly THO_R4_71_SHA256="1cb0cd5601972925fcd04f2c175d9cc63a9ecd9346a91a6e735f1a865dc5fba1"
readonly EXT_R4_52_NAME="hl7.fhir.uv.extensions.r4"
readonly EXT_R4_52_VERSION="5.2.0"
readonly EXT_R4_52_URL="https://packages.fhir.org/hl7.fhir.uv.extensions.r4/5.2.0"
readonly EXT_R4_52_SHA256="b406e75575f05676559d0759770c5939d023ee72fb2ef38e0b3259328487720a"
readonly R4_VERSION="4.0.1"
readonly EXPECTED_PH_CORE_SD_COUNT=35
readonly EXPECTED_EXTENSION_SD_COUNT=18
readonly SNOMED_GPS_VERSION="20260101"
readonly ICD10_VERSION="2019"
readonly LOINC_VERSION="2.83"

readonly -a EXTENSION_PROFILE_IDS=(
  elementdefinition-bestpractice
  elementdefinition-bestpractice-explanation
  elementdefinition-bindingName
  elementdefinition-isCommonBinding
  elementdefinition-maxValueSet
  elementdefinition-suppress
  elementdefinition-translatable
  obligation
  structuredefinition-display-hint
  structuredefinition-fhir-type
  structuredefinition-fmm
  structuredefinition-hierarchy
  structuredefinition-standards-status
  structuredefinition-standards-status-reason
  structuredefinition-type-characteristics
  structuredefinition-wg
  targetConstraint
  version-specific-use
)

CHECK_ONLY=false
if [[ "${1:-}" == "--check-only" ]]; then
  CHECK_ONLY=true
  shift
fi
if [[ "$#" -gt 0 ]]; then
  printf 'Unexpected argument: %s\nUsage: %s [--check-only]\n' "$1" "$0" >&2
  exit 2
fi

BUILD_PROFILE="${HFS_BUILD_PROFILE:-debug}"
for tool in awk curl env grep jq lsof python3 shasum tar unzip cp ln; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf 'Required command not found: %s\n' "$tool" >&2
    exit 1
  }
done
if [[ "$BUILD_PROFILE" != prebuilt ]]; then
  command -v cargo >/dev/null 2>&1 || {
    printf 'Required command not found: cargo (or set HFS_BUILD_PROFILE=prebuilt).\n' >&2
    exit 1
  }
fi
if command -v lockf >/dev/null 2>&1; then
  RUNNER_LOCK_BACKEND=lockf
elif command -v flock >/dev/null 2>&1; then
  RUNNER_LOCK_BACKEND=flock
else
  printf 'Required command not found: lockf or flock.\n' >&2
  exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
LOINC_ZIP="${HFS_PH_CORE_LOINC_ZIP:-$REPO_ROOT/Loinc_2.83.zip}"
SNOMED_GPS_ZIP="${HFS_PH_CORE_SNOMED_GPS_ZIP:-$REPO_ROOT/SnomedINTL_GPSRelease_PRODUCTION_20260101T120000Z.zip}"
ICD10_ZIP="${HFS_PH_CORE_ICD10_ZIP:-$REPO_ROOT/icd102019en.xml.zip}"
if [[ -n "${XDG_CACHE_HOME:-}" ]]; then
  CACHE_ROOT="$XDG_CACHE_HOME"
elif [[ "$(uname -s)" == "Darwin" ]]; then
  CACHE_ROOT="${HOME:?HOME is not set}/Library/Caches"
else
  CACHE_ROOT="${HOME:?HOME is not set}/.cache"
fi
PH_CORE_CACHE_DIR="${HFS_PH_CORE_CACHE_DIR:-$CACHE_ROOT/hfs/ph-core/$PH_CORE_VERSION}"
PACKAGE_CACHE_DIR="$PH_CORE_CACHE_DIR/packages"
HTS_BOOTSTRAP_DIR="${HFS_PH_CORE_HTS_BOOTSTRAP_DIR:-$PH_CORE_CACHE_DIR/hts-bootstrap}"
HTS_DATABASE_URL="${HTS_DATABASE_URL:-./data/hts.db}"

# Hold a native OS lock for the whole runner lifetime. Unlike a PID file, the
# lock is released automatically on exit. Keep it in this process so signals
# sent to the runner PID reach the shell that owns the server children.
#
# A new launch replaces a running instance: it sends TERM to the old runner,
# whose cleanup stops its servers and releases the databases, then takes the
# lock. Set HFS_PH_CORE_REPLACE_RUNNING=false to refuse instead. --check-only
# never stops a running instance.
REPLACE_RUNNING="${HFS_PH_CORE_REPLACE_RUNNING:-true}"
REPLACE_TIMEOUT_SECS="${HFS_PH_CORE_REPLACE_TIMEOUT_SECS:-60}"
RUNNER_LOCK_FILE="$PH_CORE_CACHE_DIR/run-hfs-with-ph-core.lock"
RUNNER_PID_FILE="$RUNNER_LOCK_FILE.pid"
mkdir -p "$PH_CORE_CACHE_DIR"
exec 9>>"$RUNNER_LOCK_FILE"

try_runner_lock() {
  if [[ "$RUNNER_LOCK_BACKEND" == lockf ]]; then
    lockf -t "$1" 9
  else
    flock -w "$1" -E 75 9
  fi
}

pid_matches_mode() {
  local mode="$1" pid="$2" command executable
  command="$(ps -o command= -p "$pid" 2>/dev/null || true)"
  [[ -n "$command" ]] || return 1
  executable="${command%% *}"
  case "$mode" in
    runner) [[ "$command" == *scripts/run.sh* ]] ;;
    hts) [[ "${executable##*/}" == hts ]] ;;
    *) return 1 ;;
  esac
}

# Stop PIDs only if they are a run.sh runner (mode runner: a shell whose
# arguments include scripts/run.sh) or an hts server binary (mode hts: the
# executable itself is named hts), then wait for them to exit. Never this
# runner or its own subshells. A stopped (Ctrl-Z) process is resumed so it
# can handle TERM.
stop_matching_pids() {
  local mode="$1" label="$2" pid targets="" deadline
  shift 2
  for pid in "$@"; do
    [[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" ]] || continue
    [[ "$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')" != "$$" ]] || continue
    pid_matches_mode "$mode" "$pid" || continue
    [[ " $targets " == *" $pid "* ]] && continue
    targets="$targets $pid"
  done
  [[ -n "$targets" ]] || return 1
  printf 'Stopping running %s (PID%s) to replace it...\n' "$label" "$targets" >&2
  for pid in $targets; do
    # Re-check right before signalling, in case the PID exited and was reused.
    pid_matches_mode "$mode" "$pid" || continue
    kill -CONT "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  deadline=$((SECONDS + 10#$REPLACE_TIMEOUT_SECS))
  for pid in $targets; do
    while kill -0 "$pid" 2>/dev/null; do
      (( SECONDS < deadline )) || {
        printf '%s (PID %s) did not stop within %ss; stop it by hand.\n' "$label" "$pid" "$REPLACE_TIMEOUT_SECS" >&2
        exit 1
      }
      sleep 1
    done
  done
  return 0
}

LOCK_STATUS=0
try_runner_lock 0 || LOCK_STATUS=$?
if [[ "$LOCK_STATUS" -eq 75 && "$REPLACE_RUNNING" == true && "$CHECK_ONLY" != true ]]; then
  OLD_RUNNER_PIDS=""
  [[ ! -f "$RUNNER_PID_FILE" ]] || IFS= read -r OLD_RUNNER_PIDS < "$RUNNER_PID_FILE" || true
  # Instances started before the PID file existed: find the lock holders.
  # Close this runner's copy of the lock descriptor in the subshell first.
  OLD_RUNNER_PIDS="$OLD_RUNNER_PIDS $(exec 9>&-; lsof -t "$RUNNER_LOCK_FILE" 2>/dev/null | tr '\n' ' ' || true)"
  # shellcheck disable=SC2086 # word splitting intended
  stop_matching_pids runner 'run.sh instance' $OLD_RUNNER_PIDS || true
  LOCK_STATUS=0
  try_runner_lock "$REPLACE_TIMEOUT_SECS" || LOCK_STATUS=$?
fi
if [[ "$LOCK_STATUS" -eq 75 ]]; then
  printf 'Another run.sh instance holds the runner lock; refusing to start a duplicate.\n' >&2
  exit 1
fi
[[ "$LOCK_STATUS" -eq 0 ]] || exit "$LOCK_STATUS"
printf '%s\n' "$$" > "$RUNNER_PID_FILE"

READY_FILE="${HFS_PH_CORE_READY_FILE:-}"
if [[ -n "$READY_FILE" ]]; then
  rm -f "$READY_FILE"
fi

# Older runner instances predate the runner lock. Also catch a SQLite HTS
# process that has opened the configured database but has not bound its port.
# A leftover hts server is stopped and replaced; any other program holding the
# database is never killed.
if [[ "$CHECK_ONLY" != true && "$HTS_DATABASE_URL" != *://* ]]; then
  case "$HTS_DATABASE_URL" in
    /*) HTS_DATABASE_PATH="$HTS_DATABASE_URL" ;;
    *) HTS_DATABASE_PATH="$REPO_ROOT/$HTS_DATABASE_URL" ;;
  esac
  hts_database_pids() {
    [[ -e "$HTS_DATABASE_PATH" ]] || return 0
    lsof -t "$HTS_DATABASE_PATH" 2>/dev/null | sort -u | tr '\n' ' ' || true
  }
  HTS_DATABASE_PIDS="$(hts_database_pids)"
  if [[ -n "${HTS_DATABASE_PIDS// /}" && "$REPLACE_RUNNING" == true ]]; then
    # shellcheck disable=SC2086 # word splitting intended
    stop_matching_pids hts 'HTS server' $HTS_DATABASE_PIDS || true
    HTS_DATABASE_PIDS="$(hts_database_pids)"
  fi
  if [[ -n "${HTS_DATABASE_PIDS// /}" ]]; then
    printf 'HTS database is already open by PID(s) %s: %s\n' \
      "${HTS_DATABASE_PIDS% }" "$HTS_DATABASE_PATH" >&2
    printf 'Refusing to start a duplicate HTS server.\n' >&2
    exit 1
  fi
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hfs-ph-core.XXXXXX")"
HFS_PID=""
HTS_PID=""
SOF_PID=""
FHIRPATH_PID=""
WAIT_PID=""
HTS_READY_TIMEOUT_SECS="${HFS_PH_CORE_HTS_READY_TIMEOUT_SECS:-900}"

stop_child() {
  local pid="$1"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    # A job-control stop leaves SQLite open; resume the child so it can handle
    # TERM and release its database handles during runner cleanup.
    kill -CONT "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  trap - EXIT
  trap '' INT TERM TSTP
  if [[ -n "$WAIT_PID" ]]; then
    kill -TERM -- "-$WAIT_PID" 2>/dev/null || true
    wait "$WAIT_PID" 2>/dev/null || true
  fi
  stop_child "$FHIRPATH_PID"
  stop_child "$SOF_PID"
  stop_child "$HFS_PID"
  stop_child "$HTS_PID"
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 148' TSTP

run_interruptibly() {
  local status=0
  # Keep blocking commands out of the terminal's foreground process group.
  # A trapped signal can interrupt Bash's wait even when the command is busy.
  set -m
  "$@" 9>&- &
  WAIT_PID=$!
  set +m
  wait "$WAIT_PID" || status=$?
  WAIT_PID=""
  return "$status"
}

mkdir -p "$PACKAGE_CACHE_DIR" "$HTS_BOOTSTRAP_DIR"
for zip_path in "$LOINC_ZIP" "$SNOMED_GPS_ZIP" "$ICD10_ZIP"; do
  [[ -f "$zip_path" ]] || { printf 'Terminology archive not found: %s\n' "$zip_path" >&2; exit 1; }
  unzip -tqq "$zip_path" || { printf 'Invalid ZIP archive: %s\n' "$zip_path" >&2; exit 1; }
done
loinc_entries="$(unzip -Z1 "$LOINC_ZIP")"
for loinc_entry in \
  LoincTable/Loinc.csv \
  AccessoryFiles/ComponentHierarchyBySystem/ComponentHierarchyBySystem.csv \
  AccessoryFiles/AnswerFile/AnswerList.csv AccessoryFiles/PartFile/Part.csv \
  AccessoryFiles/GroupFile/{Group,ParentGroup}.csv; do
  grep -Fx "$loinc_entry" <<<"$loinc_entries" >/dev/null || {
    printf 'LOINC archive lacks %s in %s\n' "$loinc_entry" "$LOINC_ZIP" >&2
    exit 1
  }
done
unzip -Z1 "$SNOMED_GPS_ZIP" \
  | grep -Fx "SnomedINTL_GPSRelease_PRODUCTION_${SNOMED_GPS_VERSION}T120000Z.txt" >/dev/null || {
    printf 'SNOMED GPS archive lacks its expected %s TSV.\n' "$SNOMED_GPS_VERSION" >&2
    exit 1
  }
unzip -Z1 "$ICD10_ZIP" | grep -E '\.xml$' >/dev/null || {
  printf 'WHO ICD-10 archive lacks a ClaML .xml file: %s\n' "$ICD10_ZIP" >&2
  exit 1
}

download_verified() {
  local filename="$1" url="$2" expected_sha256="$3"
  local destination="$PACKAGE_CACHE_DIR/$filename" actual_sha256
  if [[ -f "$destination" ]] \
    && [[ "$(shasum -a 256 "$destination" | awk '{print $1}')" == "$expected_sha256" ]]; then
    printf 'Using cached, verified %s.\n' "$filename" >&2
  else
    printf 'Downloading %s...\n' "$filename" >&2
    if ! curl --fail --location --silent --show-error \
      --output "$destination.tmp" "$url"; then
      rm -f "$destination.tmp"
      printf 'Download failed for %s.\n' "$filename" >&2
      return 1
    fi
    actual_sha256="$(shasum -a 256 "$destination.tmp" | awk '{print $1}')"
    if [[ "$actual_sha256" != "$expected_sha256" ]]; then
      rm -f "$destination.tmp"
      printf 'SHA-256 mismatch for %s.\n' "$filename" >&2
      return 1
    fi
    mv "$destination.tmp" "$destination"
  fi
  printf '%s\n' "$destination"
}

verify_package() {
  local path="$1" expected_name="$2" expected_version="$3"
  tar -xOf "$path" package/package.json | jq --exit-status \
    --arg name "$expected_name" --arg version "$expected_version" \
    --arg fhir_version "$R4_VERSION" \
    '(.name == $name) and (.version == $version) and (.fhirVersions | index($fhir_version) != null)' \
    >/dev/null || {
      printf 'Package manifest mismatch in %s (expected %s#%s, FHIR %s).\n' \
        "$path" "$expected_name" "$expected_version" "$R4_VERSION" >&2
      return 1
    }
}

PH_CORE_PACKAGE="$(download_verified package.r4.tgz "$PH_CORE_URL" "$PH_CORE_SHA256")"
EXT_R4_53_PACKAGE="$(download_verified "$EXT_R4_53_NAME-$EXT_R4_53_VERSION.tgz" "$EXT_R4_53_URL" "$EXT_R4_53_SHA256")"
THO_R4_74_PACKAGE="$(download_verified "$THO_R4_74_NAME-$THO_R4_74_VERSION.tgz" "$THO_R4_74_URL" "$THO_R4_74_SHA256")"
THO_R4_71_PACKAGE="$(download_verified "$THO_R4_71_NAME-$THO_R4_71_VERSION.tgz" "$THO_R4_71_URL" "$THO_R4_71_SHA256")"
EXT_R4_52_PACKAGE="$(download_verified "$EXT_R4_52_NAME-$EXT_R4_52_VERSION.tgz" "$EXT_R4_52_URL" "$EXT_R4_52_SHA256")"

verify_package "$PH_CORE_PACKAGE" "$PH_CORE_NAME" "$PH_CORE_VERSION"
verify_package "$EXT_R4_53_PACKAGE" "$EXT_R4_53_NAME" "$EXT_R4_53_VERSION"
verify_package "$THO_R4_74_PACKAGE" "$THO_R4_74_NAME" "$THO_R4_74_VERSION"
verify_package "$THO_R4_71_PACKAGE" "$THO_R4_71_NAME" "$THO_R4_71_VERSION"
verify_package "$EXT_R4_52_PACKAGE" "$EXT_R4_52_NAME" "$EXT_R4_52_VERSION"
tar -xOf "$PH_CORE_PACKAGE" package/package.json | jq --exit-status \
  '.dependencies["hl7.fhir.r4.core"] == "4.0.1" and .dependencies["hl7.terminology.r4"] == "7.4.0" and .dependencies["hl7.fhir.uv.extensions.r4"] == "5.3.0"' >/dev/null
tar -xOf "$EXT_R4_53_PACKAGE" package/package.json | jq --exit-status \
  '.dependencies["hl7.fhir.r4.core"] == "4.0.1" and .dependencies["hl7.terminology.r4"] == "7.1.0"' >/dev/null
tar -xOf "$THO_R4_71_PACKAGE" package/package.json | jq --exit-status \
  '.dependencies["hl7.fhir.r4.core"] == "4.0.1" and .dependencies["hl7.fhir.uv.extensions.r4"] == "5.2.0"' >/dev/null
tar -xOf "$EXT_R4_52_PACKAGE" package/package.json | jq --exit-status \
  '.dependencies["hl7.fhir.r4.core"] == "4.0.1"' >/dev/null
tar -xOf "$THO_R4_74_PACKAGE" package/package.json | jq --exit-status \
  '.dependencies["hl7.fhir.r4.core"] == "4.0.1"' >/dev/null

CORE_R4_PACKAGE="$REPO_ROOT/crates/hts/terminology-data/hl7.fhir.r4.core-4.0.1.tgz"
[[ -f "$CORE_R4_PACKAGE" ]] || { printf 'Bundled R4 core package missing: %s\n' "$CORE_R4_PACKAGE" >&2; exit 1; }
tar -xOf "$CORE_R4_PACKAGE" package/package.json | jq --exit-status \
  --arg name hl7.fhir.r4.core --arg version "$R4_VERSION" \
  '(.name == $name) and (.version == $version)' >/dev/null

# Build and cache a local NPM CodeSystem package from the provided GPS TSV.
SNOMED_GPS_PACKAGE="$PACKAGE_CACHE_DIR/snomed-gps-r4-$SNOMED_GPS_VERSION.tgz"
SNOMED_GPS_MARKER="$PACKAGE_CACHE_DIR/.snomed-gps-$SNOMED_GPS_VERSION.sha256"
SNOMED_GPS_SOURCE_SHA256="$(shasum -a 256 "$SNOMED_GPS_ZIP" | awk '{print $1}')"
CACHED_GPS_SHA256=""
if [[ -f "$SNOMED_GPS_MARKER" ]]; then
  IFS= read -r CACHED_GPS_SHA256 < "$SNOMED_GPS_MARKER" || true
fi
if [[ ! -f "$SNOMED_GPS_PACKAGE" || "$CACHED_GPS_SHA256" != "$SNOMED_GPS_SOURCE_SHA256" ]]; then
  python3 "$SCRIPT_DIR/snomed-gps-to-hts-package.py" \
    "$SNOMED_GPS_ZIP" "$SNOMED_GPS_PACKAGE" "$SNOMED_GPS_VERSION"
  printf '%s\n' "$SNOMED_GPS_SOURCE_SHA256" > "$SNOMED_GPS_MARKER.tmp"
  mv "$SNOMED_GPS_MARKER.tmp" "$SNOMED_GPS_MARKER"
fi
verify_package "$SNOMED_GPS_PACKAGE" snomed.gps.r4 "$SNOMED_GPS_VERSION"

# Build and cache a local NPM CodeSystem package from the WHO ICD-10 ClaML archive.
ICD10_PACKAGE="$PACKAGE_CACHE_DIR/icd10-who-r4-$ICD10_VERSION.tgz"
ICD10_MARKER="$PACKAGE_CACHE_DIR/.icd10-who-$ICD10_VERSION.sha256"
ICD10_SOURCE_SHA256="$(shasum -a 256 "$ICD10_ZIP" | awk '{print $1}')"
CACHED_ICD10_SHA256=""
if [[ -f "$ICD10_MARKER" ]]; then
  IFS= read -r CACHED_ICD10_SHA256 < "$ICD10_MARKER" || true
fi
if [[ ! -f "$ICD10_PACKAGE" || "$CACHED_ICD10_SHA256" != "$ICD10_SOURCE_SHA256" ]]; then
  python3 "$SCRIPT_DIR/icd10-claml-to-hts-package.py" \
    "$ICD10_ZIP" "$ICD10_PACKAGE" "$ICD10_VERSION"
  printf '%s\n' "$ICD10_SOURCE_SHA256" > "$ICD10_MARKER.tmp"
  mv "$ICD10_MARKER.tmp" "$ICD10_MARKER"
fi
verify_package "$ICD10_PACKAGE" icd10.who.r4 "$ICD10_VERSION"

# HTS's native LOINC ZIP import reads only Loinc.csv, the component hierarchy
# and the linguistic variants. Package everything else it leaves out (LA
# answers, LL answer lists, remaining LP parts, LG groups) plus one ValueSet per
# answer list. The package adds codes to the same http://loinc.org CodeSystem.
# The cache key covers both the ZIP and the converter, so editing the script
# rebuilds the package and HTS re-imports it.
LOINC_SUPPLEMENT_PACKAGE="$PACKAGE_CACHE_DIR/loinc-supplement-r4-$LOINC_VERSION.tgz"
LOINC_SUPPLEMENT_MARKER="$PACKAGE_CACHE_DIR/.loinc-supplement-$LOINC_VERSION.sha256"
LOINC_SUPPLEMENT_SOURCE_SHA256="$(cat "$LOINC_ZIP" "$SCRIPT_DIR/loinc-to-hts-package.py" | shasum -a 256 | awk '{print $1}')"
CACHED_LOINC_SUPPLEMENT_SHA256=""
if [[ -f "$LOINC_SUPPLEMENT_MARKER" ]]; then
  IFS= read -r CACHED_LOINC_SUPPLEMENT_SHA256 < "$LOINC_SUPPLEMENT_MARKER" || true
fi
if [[ ! -f "$LOINC_SUPPLEMENT_PACKAGE" || "$CACHED_LOINC_SUPPLEMENT_SHA256" != "$LOINC_SUPPLEMENT_SOURCE_SHA256" ]]; then
  python3 "$SCRIPT_DIR/loinc-to-hts-package.py" \
    "$LOINC_ZIP" "$LOINC_SUPPLEMENT_PACKAGE" "$LOINC_VERSION"
  printf '%s\n' "$LOINC_SUPPLEMENT_SOURCE_SHA256" > "$LOINC_SUPPLEMENT_MARKER.tmp"
  mv "$LOINC_SUPPLEMENT_MARKER.tmp" "$LOINC_SUPPLEMENT_MARKER"
fi
verify_package "$LOINC_SUPPLEMENT_PACKAGE" loinc.supplement.local "$LOINC_VERSION"

# Compose default HTS seeds and the requested terminology files in one stable
# bootstrap directory. HTS hashes files, skipping unchanged inputs on restart.
for package in "$CORE_R4_PACKAGE" "$PH_CORE_PACKAGE" "$EXT_R4_53_PACKAGE" \
  "$THO_R4_74_PACKAGE" "$THO_R4_71_PACKAGE" "$EXT_R4_52_PACKAGE" \
  "$SNOMED_GPS_PACKAGE" "$ICD10_PACKAGE" "$LOINC_SUPPLEMENT_PACKAGE"; do
  cp -f "$package" "$HTS_BOOTSTRAP_DIR/$(basename "$package")"
done
for seed_file in "$REPO_ROOT"/crates/hts/terminology-data/*; do
  [[ -f "$seed_file" ]] || continue
  seed_destination="$HTS_BOOTSTRAP_DIR/$(basename "$seed_file")"
  [[ -e "$seed_destination" ]] || ln -s "$seed_file" "$seed_destination"
done
ln -sf "$LOINC_ZIP" "$HTS_BOOTSTRAP_DIR/$(basename "$LOINC_ZIP")"

PH_CORE_DIR="$WORK_DIR/ph-core"
EXT_R4_DIR="$WORK_DIR/extensions-r4"
mkdir -p "$PH_CORE_DIR" "$EXT_R4_DIR"
tar -xzf "$PH_CORE_PACKAGE" -C "$PH_CORE_DIR"
tar -xzf "$EXT_R4_53_PACKAGE" -C "$EXT_R4_DIR"
PH_CORE_SD_COUNT=0
for sd in "$PH_CORE_DIR"/package/StructureDefinition-*.json; do
  [[ -f "$sd" ]] || continue
  PH_CORE_SD_COUNT=$((PH_CORE_SD_COUNT + 1))
done
[[ "$PH_CORE_SD_COUNT" -eq "$EXPECTED_PH_CORE_SD_COUNT" ]] || {
  printf 'Expected %s PH Core StructureDefinitions, found %s.\n' "$EXPECTED_PH_CORE_SD_COUNT" "$PH_CORE_SD_COUNT" >&2
  exit 1
}
for profile_id in "${EXTENSION_PROFILE_IDS[@]}"; do
  [[ -f "$EXT_R4_DIR/package/StructureDefinition-$profile_id.json" ]] || {
    printf 'Missing referenced extension definition: %s\n' "$profile_id" >&2
    exit 1
  }
done

PH_CORE_SEARCH_PARAMETER="$PH_CORE_DIR/package/SearchParameter-practitioner-identifier.json"
ACTIVE_SEARCH_PARAMETER="$WORK_DIR/SearchParameter-practitioner-identifier-active.json"
jq --exit-status --arg url "$PH_CORE_SP_URL" --arg expr "$PH_CORE_SP_EXPRESSION" \
  '.url == $url and .status == "draft" and .base == ["Practitioner"] and .code == "identifier" and .type == "token" and .expression == $expr' \
  "$PH_CORE_SEARCH_PARAMETER" >/dev/null || {
    printf 'PH Core Practitioner identifier SearchParameter differs from expected draft.\n' >&2
    exit 1
  }
jq '.status = "active"' "$PH_CORE_SEARCH_PARAMETER" > "$ACTIVE_SEARCH_PARAMETER"

if [[ "$CHECK_ONLY" == true ]]; then
  printf 'Checks passed: packages, local LOINC/GPS/ICD-10 archives, %s PH Core SDs, %s extension SDs, active-SP source.\n' \
    "$PH_CORE_SD_COUNT" "${#EXTENSION_PROFILE_IDS[@]}"
  printf 'No servers were started.\n'
  exit 0
fi

SERVER_PORT="${HFS_SERVER_PORT:-8080}"
HTS_PORT="${HTS_SERVER_PORT:-8090}"
HFS_HOST="${HFS_SERVER_HOST:-127.0.0.1}"
HTS_HOST="${HTS_SERVER_HOST:-127.0.0.1}"
BOOTSTRAP_URL="${HFS_BOOTSTRAP_URL:-http://127.0.0.1:${SERVER_PORT}}"
HTS_URL="http://127.0.0.1:${HTS_PORT}"
RUN_SOF_SERVER="${HFS_RUN_SOF_SERVER:-true}"
RUN_FHIRPATH_SERVER="${HFS_RUN_FHIRPATH_SERVER:-true}"
export SOF_SERVER_HOST="${SOF_SERVER_HOST:-127.0.0.1}"
export SOF_SERVER_PORT="${SOF_SERVER_PORT:-8081}"
export FHIRPATH_SERVER_HOST="${FHIRPATH_SERVER_HOST:-127.0.0.1}"
export FHIRPATH_SERVER_PORT="${FHIRPATH_SERVER_PORT:-3000}"

server_url() {
  local host="$1" port="$2"
  case "$host" in
    0.0.0.0) host=127.0.0.1 ;;
    ::) host='[::1]' ;;
    *:*) host="[$host]" ;;
  esac
  printf 'http://%s:%s' "$host" "$port"
}

SERVER_PORTS=("$SERVER_PORT" "$HTS_PORT")
SERVER_BINS=(hfs hts)
CARGO_BUILD_ARGS=(-p helios-hfs --bin hfs -p helios-hts --bin hts)
if [[ "$RUN_SOF_SERVER" == true ]]; then
  SERVER_PORTS+=("$SOF_SERVER_PORT")
  SERVER_BINS+=(sof-server)
  CARGO_BUILD_ARGS+=(-p helios-sof --bin sof-server)
  SOF_URL="$(server_url "$SOF_SERVER_HOST" "$SOF_SERVER_PORT")"
fi
if [[ "$RUN_FHIRPATH_SERVER" == true ]]; then
  SERVER_PORTS+=("$FHIRPATH_SERVER_PORT")
  SERVER_BINS+=(fhirpath-server)
  CARGO_BUILD_ARGS+=(-p helios-fhirpath --bin fhirpath-server)
  FHIRPATH_URL="$(server_url "$FHIRPATH_SERVER_HOST" "$FHIRPATH_SERVER_PORT")"
fi
for port in "${SERVER_PORTS[@]}"; do
  LISTENER_PIDS="$(lsof -nP -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)"
  [[ -z "$LISTENER_PIDS" ]] || { printf 'Port %s already has a listener.\n' "$port" >&2; exit 1; }
done

export HTS_SERVER_HOST="$HTS_HOST"
export HTS_SERVER_PORT="$HTS_PORT"
export HTS_BOOTSTRAP_DIR="$HTS_BOOTSTRAP_DIR"
export HTS_DATABASE_URL
export HFS_SERVER_HOST="$HFS_HOST"
export HFS_SERVER_PORT="$SERVER_PORT"
export HFS_BASE_URL="${HFS_BASE_URL:-http://127.0.0.1:${SERVER_PORT}}"
export HFS_TERMINOLOGY_SERVER="$HTS_URL"
export FHIRPATH_TERMINOLOGY_SERVER="$HTS_URL"
export HFS_VALIDATION_MODE=enforce
export HFS_VALIDATION_META_PROFILES=true
export HFS_VALIDATION_STORED_PROFILES=true
export HFS_VALIDATION_UNKNOWN_PROFILE=error
export HFS_VALIDATION_TERMINOLOGY=remote
export HFS_VALIDATION_TERMINOLOGY_FAIL=closed

# Never keep old build files. Cargo leaves every superseded artifact in
# target/<profile> (one hashed copy per past dependency/feature/code state),
# which grew target/ to 66 GB in two weeks. So: build without incremental
# caches, record every unit the current build uses, then delete every hashed
# deps/build/.fingerprint/examples entry that is not part of this build.
# Anything wrongly removed is simply rebuilt by the next cargo run.
build_and_prune() {
  local profile="$1"; shift
  local profile_dir="$REPO_ROOT/target/$profile"
  local manifest="$WORK_DIR/cargo-build.json" keep="$WORK_DIR/cargo-keep-hashes"
  CARGO_INCREMENTAL=0 cargo build --message-format=json-render-diagnostics "$@" >"$manifest"
  {
    grep -oE -- '-[0-9a-f]{16}' "$manifest" || true
    # Binaries are reported only by their unhashed copy (target/<profile>/hfs);
    # keep the newest hashed original in deps/ that cargo copied it from.
    local exe newest
    for exe in $(sed -nE 's#.*"executable":"[^"]*/([^"/]+)".*#\1#p' "$manifest" | sort -u); do
      newest="$(ls -t "$profile_dir/deps/$exe"-???????????????? 2>/dev/null | head -1 || true)"
      if [[ -n "$newest" ]]; then printf '%s\n' "${newest##*/$exe}"; fi
    done
  } | cut -c2- | sort -u >"$keep"
  [[ -s "$keep" ]] || { printf 'Build manifest listed no artifacts; skipping prune.\n' >&2; return 0; }
  rm -rf "$profile_dir/incremental"
  local sub dirs=()
  for sub in deps build .fingerprint examples; do
    [[ -d "$profile_dir/$sub" ]] && dirs+=("$profile_dir/$sub")
  done
  (( ${#dirs[@]} )) || return 0
  local before after
  before="$(du -sk "$profile_dir" | cut -f1)"
  find "${dirs[@]}" -mindepth 1 -maxdepth 1 \
    | sed -nE 's#^(.*/[^/]*-([0-9a-f]{16})([.][^/]*)?)$#\2 \1#p' \
    | awk 'NR == FNR { keep[$1]; next } !($1 in keep) { sub(/^[^ ]+ /, ""); print }' "$keep" - \
    | tr '\n' '\0' | xargs -0 rm -rf
  after="$(du -sk "$profile_dir" | cut -f1)"
  printf 'Pruned stale build files: target/%s %s MB -> %s MB.\n' "$profile" "$((before / 1024))" "$((after / 1024))"
}

cd "$REPO_ROOT"
case "$BUILD_PROFILE" in
  debug)
    printf 'Building %s (debug)...\n' "${SERVER_BINS[*]}"
    build_and_prune debug "${CARGO_BUILD_ARGS[@]}"
    BIN_DIR="$REPO_ROOT/target/debug"
    ;;
  release)
    printf 'Building %s (release)...\n' "${SERVER_BINS[*]}"
    build_and_prune release --release "${CARGO_BUILD_ARGS[@]}"
    BIN_DIR="$REPO_ROOT/target/release"
    ;;
  prebuilt)
    BIN_DIR="${HFS_BIN_DIR:-/usr/local/bin}"
    for binary in "${SERVER_BINS[@]}"; do
      [[ -x "$BIN_DIR/$binary" ]] || {
        printf 'Prebuilt binary not found or not executable: %s/%s\n' "$BIN_DIR" "$binary" >&2
        exit 1
      }
    done
    ;;
  *) printf 'HFS_BUILD_PROFILE must be debug, release, or prebuilt.\n' >&2; exit 2 ;;
esac

wait_until_ready() {
  local name="$1" pid="$2" health_url="$3" timeout="$4"
  local deadline remaining
  [[ "$timeout" =~ ^[0-9]+$ ]] || { printf '%s readiness timeout must be a nonnegative integer.\n' "$name" >&2; exit 1; }
  deadline=$((SECONDS + 10#$timeout))
  while (( (remaining = deadline - SECONDS) > 0 )); do
    kill -0 "$pid" 2>/dev/null || { printf '%s exited before ready.\n' "$name" >&2; exit 1; }
    if run_interruptibly curl --fail --silent --show-error --max-time "$((remaining < 2 ? remaining : 2))" \
      "$health_url" >/dev/null 2>&1; then
      return 0
    fi
    (( SECONDS < deadline )) || break
    run_interruptibly sleep 1
  done
  printf '%s did not become healthy within %ss.\n' "$name" "$timeout" >&2
  exit 1
}

printf 'Starting HTS on %s:%s; first bootstrap can take several minutes.\n' "$HTS_HOST" "$HTS_PORT"
"$BIN_DIR/hts" 9>&- &
HTS_PID=$!
wait_until_ready HTS "$HTS_PID" "$HTS_URL/health" "$HTS_READY_TIMEOUT_SECS"

verify_loinc() {
  local code
  for code in 8867-4 LA6576-8 LA34079-6 LL1000-0 LP101394-7 LG8749-6; do
    run_interruptibly curl --fail --silent --show-error --max-time 30 --get \
      --data-urlencode 'url=http://loinc.org' --data-urlencode "code=$code" \
      "$HTS_URL/CodeSystem/\$validate-code" \
      | jq --exit-status 'any(.parameter[]?; .name == "result" and .valueBoolean == true)' >/dev/null || {
        printf 'HTS LOINC validation failed for %s.\n' "$code" >&2
        return 1
      }
  done
  run_interruptibly curl --fail --silent --show-error --max-time 30 --get \
    --data-urlencode 'system=http://loinc.org' --data-urlencode 'code=LA6576-8' \
    "$HTS_URL/CodeSystem/\$lookup" \
    | jq --exit-status 'any(.parameter[]?; .name == "display" and .valueString == "Positive")' >/dev/null || {
      printf 'HTS LOINC lookup failed for LA6576-8.\n' >&2
      return 1
    }
  run_interruptibly curl --fail --silent --show-error --max-time 30 --get \
    --data-urlencode 'url=http://loinc.org/vs/LL1000-0' "$HTS_URL/ValueSet/\$expand" \
    | jq --exit-status '[.expansion.contains[]? | select(.system == "http://loinc.org") | .code] == ["LA13825-7", "LA13838-0", "LA13892-7"]' >/dev/null || {
      printf 'HTS LOINC expansion failed for LL1000-0.\n' >&2
      return 1
    }
  printf 'HTS LOINC validation, lookup, and answer-list expansion passed.\n'
}
verify_loinc

printf 'Starting HFS on %s:%s...\n' "$HFS_HOST" "$SERVER_PORT"
"$BIN_DIR/hfs" 9>&- &
HFS_PID=$!
wait_until_ready HFS "$HFS_PID" "$BOOTSTRAP_URL/metadata" 60

if [[ "$RUN_SOF_SERVER" == true ]]; then
  printf 'Starting sof-server on %s:%s...\n' "$SOF_SERVER_HOST" "$SOF_SERVER_PORT"
  "$BIN_DIR/sof-server" 9>&- &
  SOF_PID=$!
  wait_until_ready sof-server "$SOF_PID" "$SOF_URL/health" 60
fi
if [[ "$RUN_FHIRPATH_SERVER" == true ]]; then
  printf 'Starting fhirpath-server on %s:%s...\n' "$FHIRPATH_SERVER_HOST" "$FHIRPATH_SERVER_PORT"
  "$BIN_DIR/fhirpath-server" 9>&- &
  FHIRPATH_PID=$!
  wait_until_ready fhirpath-server "$FHIRPATH_PID" "$FHIRPATH_URL/health" 60
fi

put_resource() {
  local type="$1" id="$2" file="$3" resp="$WORK_DIR/response.json" status
  status="$(curl --silent --show-error --output "$resp" --write-out '%{http_code}' \
    --request PUT "$BOOTSTRAP_URL/$type/$id" --header 'Content-Type: application/fhir+json' \
    --data-binary "@$file")"
  case "$status" in
    200|201) ;;
    *) printf 'PUT %s/%s failed (HTTP %s):\n' "$type" "$id" "$status" >&2; cat "$resp" >&2; return 1 ;;
  esac
  curl --fail --silent --show-error "$BOOTSTRAP_URL/$type/$id" \
    | jq --exit-status --arg id "$id" '.id == $id' >/dev/null
}

register_profiles() {
  local profile_id sd imported_count=0
  local expected_total=$((EXPECTED_PH_CORE_SD_COUNT + EXPECTED_EXTENSION_SD_COUNT))
  printf 'Registering PH Core and referenced extension profiles...\n'
  for profile_id in "${EXTENSION_PROFILE_IDS[@]}"; do
    put_resource StructureDefinition "$profile_id" "$EXT_R4_DIR/package/StructureDefinition-$profile_id.json"
    imported_count=$((imported_count + 1))
  done
  for sd in "$PH_CORE_DIR"/package/StructureDefinition-*.json; do
    [[ -f "$sd" ]] || continue
    profile_id="$(jq --exit-status --raw-output '.id | strings' "$sd")"
    put_resource StructureDefinition "$profile_id" "$sd"
    imported_count=$((imported_count + 1))
  done
  [[ "$imported_count" -eq "$expected_total" ]] || { printf 'Imported %s profiles; expected %s.\n' "$imported_count" "$expected_total" >&2; exit 1; }

  printf 'Activating the PH Core Practitioner identifier SearchParameter...\n'
  put_resource SearchParameter "$PH_CORE_SP_ID" "$ACTIVE_SEARCH_PARAMETER"
  if ! curl --fail --silent --show-error "$BOOTSTRAP_URL/metadata" \
    | jq --exit-status --arg expected_url "$PH_CORE_SP_URL" \
      '[.rest[]?.resource[]? | select(.type == "Practitioner") | .searchParam[]? | select(.name == "identifier" and .definition == $expected_url)] | length == 1' >/dev/null; then
    printf 'CapabilityStatement does not advertise the active PH Core Practitioner identifier override.\n' >&2
    exit 1
  fi
  printf 'Loaded %s PH Core/support profiles; activated the Practitioner.identifier override.\n' "$imported_count"
}
run_interruptibly register_profiles

if [[ -n "$READY_FILE" ]]; then
  : > "$READY_FILE"
fi

printf 'HTS contains LOINC %s (terms, LP parts, LA answers, LL answer lists, LG groups), WHO ICD-10 %s, and the flat SNOMED GPS set (GPS supports membership/display, not hierarchy).\n' "$LOINC_VERSION" "$ICD10_VERSION"
printf 'HFS: %s/ui | HTS: %s/ui/hts\n' "$BOOTSTRAP_URL" "$HTS_URL"
if [[ -n "$SOF_PID" ]]; then
  printf 'sof-server: %s\n' "$SOF_URL"
fi
if [[ -n "$FHIRPATH_PID" ]]; then
  printf 'fhirpath-server: %s\n' "$FHIRPATH_URL"
fi
printf 'Press Ctrl-C (or Ctrl-Z) to stop all servers.\n'

check_server() {
  local name="$1" pid="$2" status=0
  if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" || status=$?
    printf '%s exited (status %s).\n' "$name" "$status" >&2
    exit "$status"
  fi
}

while true; do
  check_server HFS "$HFS_PID"
  check_server HTS "$HTS_PID"
  check_server sof-server "$SOF_PID"
  check_server fhirpath-server "$FHIRPATH_PID"
  run_interruptibly sleep 1
done
