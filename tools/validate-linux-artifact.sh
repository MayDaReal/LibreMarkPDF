#!/usr/bin/env bash
# Build and exercise one exact Linux x86_64 candidate without elevation.

set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
evidence_root=""
python_bin=""
browser_source=""
archive=""
require_offline=0
inspect_only=0
xvfb_pid=""
permission_probe_root=""

usage() {
  echo "Usage: $0 --evidence-root DIR --python PYTHON --browser-source DIR [--archive FILE] [--require-offline] [--inspect-only]"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --evidence-root)
      evidence_root="$2"
      shift 2
      ;;
    --python)
      python_bin="$2"
      shift 2
      ;;
    --browser-source)
      browser_source="$2"
      shift 2
      ;;
    --archive)
      archive="$(realpath -e "$2")"
      shift 2
      ;;
    --require-offline)
      require_offline=1
      shift
      ;;
    --inspect-only)
      inspect_only=1
      shift
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$evidence_root" || -z "$python_bin" || -z "$browser_source" ]]; then
  usage >&2
  exit 2
fi
if [[ "$(uname -s)" != "Linux" || "$(uname -m)" != "x86_64" ]]; then
  echo "This evidence runner requires native Linux x86_64." >&2
  exit 1
fi
if [[ "$(id -u)" == "0" ]]; then
  echo "Run the Linux candidate evidence as an unprivileged user." >&2
  exit 1
fi

mkdir -p "$evidence_root"
evidence_root="$(realpath "$evidence_root")"
repo_root="$(realpath "$repo_root")"
browser_source="$(realpath "$browser_source")"
if [[ "$python_bin" != /* ]]; then
  # Keep the virtualenv symlink intact; resolving it would discard its site
  # packages and run the underlying pyenv interpreter as a global Python.
  python_bin="$(realpath -s "$repo_root/$python_bin")"
fi
case "$evidence_root/" in
  "$repo_root/dist/"*) ;;
  "$repo_root/"*)
    echo "Evidence root must be outside the repository or under dist/." >&2
    exit 1
    ;;
esac
if [[ -n "$archive" && -n "$(find "$evidence_root" -mindepth 1 -print -quit)" ]]; then
  echo "Archive validation requires an empty evidence directory." >&2
  exit 1
fi

logs="$evidence_root/logs"
artifacts="$evidence_root/artifacts"
runtime="$evidence_root/runtime"
work="$evidence_root/build-work"
external_parent="$evidence_root/candidate external"
rm -rf "$artifacts" "$runtime" "$work" "$external_parent" \
  "$evidence_root/canonical-actual" "$evidence_root/canonical-diff" \
  "$evidence_root/canonical-report.json"
mkdir -p "$logs" "$artifacts" "$runtime" "$work"
transcript="$logs/linux-validation-transcript.txt"
exec 3>&1 4>&2
exec > >(tee -a "$transcript") 2>&1
transcript_pid="$!"

cleanup() {
  if [[ -n "$xvfb_pid" ]] && kill -0 "$xvfb_pid" 2>/dev/null; then
    kill "$xvfb_pid" 2>/dev/null || true
    wait "$xvfb_pid" 2>/dev/null || true
  fi
  if [[ -n "$permission_probe_root" ]]; then
    chmod 700 "$permission_probe_root" 2>/dev/null || true
    rm -rf -- "$permission_probe_root"
  fi
}
trap cleanup EXIT

run() {
  echo "> $*"
  set +e
  "$@"
  local code=$?
  set -e
  echo "exit=$code"
  if [[ $code -ne 0 ]]; then
    return "$code"
  fi
}

network_state() {
  local output="$1"
  : > "$output"
  for state in /sys/class/net/*/operstate; do
    [[ -e "$state" ]] || continue
    local interface
    interface="$(basename "$(dirname "$state")")"
    [[ "$interface" == "lo" ]] && continue
    printf '%s %s\n' "$interface" "$(cat "$state")" >> "$output"
  done
}

assert_offline() {
  local state_file="$1"
  if [[ $require_offline -eq 1 ]] && grep -Eq ' (up|unknown)$' "$state_file"; then
    echo "Physical network interfaces are not all down:" >&2
    cat "$state_file" >&2
    return 1
  fi
}

cd "$repo_root"
git status --short --branch | tee "$logs/git-status-before.txt"
git status --porcelain=v1 --untracked-files=all \
  > "$logs/git-porcelain-before.txt"
if [[ -s "$logs/git-porcelain-before.txt" ]]; then
  echo "The native candidate checkout must be clean before building." >&2
  exit 1
fi
git rev-parse HEAD | tee "$logs/commit.txt"
git log -1 --show-signature | tee "$logs/git-signature.txt"

{
  uname -a
  uname -m
  getconf GNU_LIBC_VERSION
  ldd --version | sed -n '1p'
  cat /etc/os-release
} > "$logs/linux-environment.txt"
cat "$logs/linux-environment.txt"
{
  echo "appimagetool=$(command -v appimagetool || true)"
  echo "fusermount=$(command -v fusermount || true)"
  echo "fusermount3=$(command -v fusermount3 || true)"
  if [[ -e /dev/fuse ]]; then
    stat -c 'dev_fuse=%A %a %U:%G' /dev/fuse
  else
    echo "dev_fuse=absent"
  fi
  sysctl kernel.unprivileged_userns_clone 2>&1 || true
} > "$logs/fuse-sandbox-host.txt"
cat "$logs/fuse-sandbox-host.txt"
network_state "$logs/network-before.txt"
assert_offline "$logs/network-before.txt"

if [[ $inspect_only -eq 1 ]]; then
  echo "Host inspection complete; no build or runtime action requested."
  exit 0
fi

run "$python_bin" --version
run "$python_bin" -c \
  'import sys, sysconfig; raise SystemExit(not (sys.implementation.name == "cpython" and sys.version_info[:2] == (3, 14) and not sysconfig.get_config_var("Py_GIL_DISABLED")))'
run "$python_bin" tools/verify_locked_environment.py \
  --lock requirements/locks/linux-x86_64-py314.txt
run "$python_bin" -m pip check
"$python_bin" -m pip freeze --all | sort > "$logs/python-freeze.txt"
run "$python_bin" -m libremark_pdf --version
run env PLAYWRIGHT_BROWSERS_PATH="$browser_source" \
  "$python_bin" -m libremark_pdf doctor --json

{
  sha256sum requirements/locks/linux-x86_64-py314.txt
  sha256sum style.css tests/fixtures/canonical/manifest.json
  sha256sum tests/goldens/canonical/expected.json
  find fonts icons tests/fixtures/themes/community-blue -type f -print0 |
    sort -z | xargs -0 sha256sum
} > "$logs/source-input-hashes.sha256"

run env PLAYWRIGHT_BROWSERS_PATH="$browser_source" COVERAGE_FILE="$work/.coverage" \
  "$python_bin" tools/run_tests.py all --coverage
run env COVERAGE_FILE="$work/.coverage" "$python_bin" -m coverage report

if [[ -z "$archive" ]]; then
  run env \
    LIBREMARK_PDF_PYTHON="$python_bin" \
    LIBREMARK_PDF_BROWSER_SOURCE="$browser_source" \
    LIBREMARK_PDF_DISTPATH="$artifacts" \
    LIBREMARK_PDF_WORKPATH="$work" \
    ./tools/build-linux-artifact.sh
  archive="$artifacts/LibreMarkPDF-linux-x86_64-candidate.tar.gz"
  run "$python_bin" -m tools.release_candidate record linux-x86_64 "$archive"
fi

run "$python_bin" -m tools.release_candidate extract linux-x86_64 "$archive" "$external_parent"
candidate="$external_parent/LibreMarkPDF"
for manual in MANUAL_EN.pdf MANUEL_FR.pdf; do
  if [[ ! -s "$candidate/_internal/docs/$manual" ]]; then
    echo "Packaged localized manual is missing or empty: $manual" >&2
    exit 1
  fi
done
if [[ -e "$candidate/_internal/browsers/.links" ]]; then
  echo "Playwright source-link metadata must not enter the candidate." >&2
  exit 1
fi
if [[ -n "$(find "$candidate" -iname 'ffmpeg-*' -print -quit)" ]]; then
  echo "The standalone Playwright FFmpeg payload must not enter the candidate." >&2
  exit 1
fi
external_candidate="$candidate"
cli="$external_candidate/LibreMarkPDF-cli"
gui="$external_candidate/LibreMarkPDF"
debug_gui="$external_candidate/LibreMarkPDF-debug"
empty_home="$runtime/empty-home"
empty_path="$runtime/empty-path"
mkdir -p "$empty_home" "$empty_path"
if find "$empty_home" -mindepth 1 -print -quit | grep -q .; then
  echo "The isolated home was not empty before candidate execution." >&2
  exit 1
fi

run_cli_case() {
  local name="$1"
  local expected_exit="$2"
  shift 2
  local stdout_file="$logs/$name.stdout.json"
  local stderr_file="$logs/$name.stderr.txt"
  set +e
  env -i HOME="$empty_home" XDG_CACHE_HOME="$empty_home/.cache" \
    XDG_CONFIG_HOME="$empty_home/.config" PATH="$empty_path" LANG=C.UTF-8 \
    "$cli" "$@" > "$stdout_file" 2> "$stderr_file"
  local code=$?
  set -e
  echo "CLI $name exit=$code expected=$expected_exit"
  if [[ $code -ne $expected_exit ]]; then
    return 1
  fi
  if [[ -s "$stderr_file" ]]; then
    echo "CLI $name emitted unexpected stderr." >&2
    return 1
  fi
  "$python_bin" -m json.tool "$stdout_file" >/dev/null
}

source_dir="$runtime/source"
output_dir="$runtime/output"
mkdir -p "$source_dir" "$output_dir"
cp tests/fixtures/canonical/resources/blue-square.svg "$source_dir/blue-square.svg"
printf '# Linux candidate\n\nUnicode path: épreuve.\n\n![Blue](blue-square.svg)\n' \
  > "$source_dir/épreuve test.md"
printf '# Batch continuation\n' > "$source_dir/good.md"
run_cli_case doctor 0 doctor --json
success_started_ns="$(date +%s%N)"
run_cli_case success 0 convert "$source_dir/épreuve test.md" \
  --output "$output_dir/résultat final.pdf" --date 2026-07-14 --json
success_milliseconds="$(( ($(date +%s%N) - success_started_ns) / 1000000 ))"
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); raise SystemExit(0 if data.get("status") == "ok" and pathlib.Path(sys.argv[2]).is_file() else 1)' \
  "$logs/success.stdout.json" "$output_dir/résultat final.pdf"
run_cli_case missing 1 convert "$source_dir/missing.md" --json
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); raise SystemExit(0 if data.get("error_code") == "INPUT_NOT_FOUND" else 1)' \
  "$logs/missing.stdout.json"
run_cli_case partial-batch 1 convert "$source_dir/good.md" \
  "$source_dir/missing.md" --out-dir "$output_dir/batch" --json
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); results=data.get("results", []); raise SystemExit(0 if len(results) == 2 and results[0].get("status") == "ok" and results[1].get("error_code") == "INPUT_NOT_FOUND" else 1)' \
  "$logs/partial-batch.stdout.json"
run_cli_case source-collision 1 convert "$source_dir/good.md" \
  --output "$source_dir/good.md" --json
duplicate_one="$runtime/duplicate one"
duplicate_two="$runtime/duplicate two"
mkdir -p "$duplicate_one" "$duplicate_two"
cp "$source_dir/good.md" "$duplicate_one/same.md"
cp "$source_dir/good.md" "$duplicate_two/same.md"
run_cli_case collision 1 convert "$duplicate_one/same.md" \
  "$duplicate_two/same.md" --out-dir "$output_dir/collision" --json
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); results=data.get("results", []); raise SystemExit(0 if len(results) == 2 and all(item.get("error_code") == "DUPLICATE_OUTPUT" for item in results) else 1)' \
  "$logs/collision.stdout.json"
theme_package="$runtime/community theme"
cp -a tests/fixtures/themes/community-blue "$theme_package"
run_cli_case theme-install 0 theme install "$theme_package" --json
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); raise SystemExit(0 if data.get("reference") == "community-blue@1" else 1)' \
  "$logs/theme-install.stdout.json"
run_cli_case theme 0 convert "$source_dir/good.md" \
  --output "$output_dir/theme.pdf" --theme community-blue@1 \
  --date 2026-07-14 --json
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); raise SystemExit(0 if data.get("theme") == "community-blue@1" else 1)' \
  "$logs/theme.stdout.json"

permission_probe_root="$(
  mktemp -d "${TMPDIR:-/tmp}/libremark-pdf-permission.XXXXXX"
)"
permission_dir="$permission_probe_root/no-write"
mkdir -p "$permission_dir"
chmod 500 "$permission_dir"
if ( : > "$permission_dir/write-probe" ) 2>/dev/null; then
  echo "TMPDIR does not enforce POSIX write permissions: $permission_dir" >&2
  echo "Set TMPDIR to a native Linux filesystem and retry." >&2
  exit 1
fi
set +e
run_cli_case permission 1 convert "$source_dir/good.md" \
  --output "$permission_dir/denied.pdf" --json
permission_exit=$?
set -e
if [[ $permission_exit -ne 0 ]]; then
  echo "Permission-denied candidate case failed to produce the expected contract." >&2
  exit 1
fi
run "$python_bin" -c \
  'import json, pathlib, sys; data=json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")); raise SystemExit(0 if data.get("error_code") in ("OUTPUT_UNAVAILABLE", "OUTPUT_REPLACE_FAILED") else 1)' \
  "$logs/permission.stdout.json"
chmod 700 "$permission_probe_root"
rm -rf -- "$permission_probe_root"
permission_probe_root=""

display_number=$((90 + ($$ % 100)))
display=":$display_number"
Xvfb "$display" -screen 0 1280x900x24 -nolisten tcp > "$logs/xvfb.txt" 2>&1 &
xvfb_pid=$!
sleep 1
if ! kill -0 "$xvfb_pid" 2>/dev/null; then
  echo "Xvfb did not start; GUI smoke evidence is unavailable." >&2
  exit 1
fi
for entry in "$gui" "$debug_gui"; do
  name="$(basename "$entry")"
  set +e
  timeout 5s env -i HOME="$empty_home" XDG_CACHE_HOME="$empty_home/.cache" \
    XDG_CONFIG_HOME="$empty_home/.config" PATH="$empty_path" LANG=C.UTF-8 \
    DISPLAY="$display" "$entry" > "$logs/$name.stdout.txt" \
    2> "$logs/$name.stderr.txt"
  code=$?
  set -e
  echo "GUI smoke $name exit=$code"
  if [[ $code -ne 124 ]]; then
    echo "$name did not remain responsive for the smoke interval." >&2
    exit 1
  fi
done
kill "$xvfb_pid"
wait "$xvfb_pid" 2>/dev/null || true
xvfb_pid=""

run "$python_bin" tools/inspect_linux_artifact.py \
  --artifact-dir "$external_candidate" \
  --output "$logs/linux-artifact-dependencies.json"

candidate_bytes="$(find "$external_candidate" -type f -printf '%s\n' | awk '{ total += $1 } END { print total + 0 }')"
run "$python_bin" -c \
  'import json, pathlib, sys; pathlib.Path(sys.argv[1]).write_text(json.dumps({"candidate_bytes": int(sys.argv[2]), "cli_success_milliseconds": int(sys.argv[3]), "gui_startup_smoke_seconds": 5}, indent=2, sort_keys=True) + "\n", encoding="utf-8")' \
  "$logs/size-performance.json" "$candidate_bytes" "$success_milliseconds"

set +e
env -u PLAYWRIGHT_BROWSERS_PATH "$python_bin" \
  tools/artifact_visual_regression.py \
  --converter "$cli" \
  --manifest tests/fixtures/canonical/manifest.json \
  --expected tests/goldens/canonical/expected.json \
  --actual-dir "$evidence_root/canonical-actual" \
  --report "$evidence_root/canonical-report.json" \
  --diff-dir "$evidence_root/canonical-diff"
canonical_exit=$?
set -e
echo "Canonical comparison exit=$canonical_exit"
echo "$canonical_exit" > "$logs/canonical-exit.txt"

created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
commit="$(git rev-parse HEAD)"
run "$python_bin" tools/generate_windows_sbom.py \
  --lock requirements/locks/linux-x86_64-py314.txt \
  --artifact-dir "$external_candidate" \
  --commit "$commit" \
  --created "$created" \
  --package-name "LibreMark PDF Linux x86_64 portable candidate" \
  --document-name "LibreMark-PDF-Linux-x86_64-${commit:0:12}" \
  --output "$artifacts/LibreMarkPDF-linux-x86_64.spdx.json"

cat > "$evidence_root/manual-linux-gui-review.md" <<'EOF'
# Exact Linux candidate manual GUI review

Status: **not completed**

- [ ] GUI and diagnostic GUI start and remain responsive.
- [ ] EN and FR labels, focus order, shortcuts, contrast, and scaling are usable.
- [ ] Mouse wheel buttons 4/5, preview scrolling, zoom, and stale-result handling work.
- [ ] Batch progress, cancellation, safe close, collisions, and successful open actions work.
- [ ] Drag-and-drop and its browse fallback work.
- [ ] Default and installed community themes render correctly.
- [ ] Empty profile/cache, no Python on PATH, Unicode-and-space paths, and offline execution are confirmed.
- [ ] The language-matching packaged manual PDF opens with supplied styling, headings,
      code, links, Unicode, pagination, selectable text, default footer, no clipping,
      and no remote resource.

Reviewer: ____________________
Distribution/version: ____________________
Desktop environment and display server: ____________________
Display scale(s): ____________________
Evidence screenshots/video paths: ____________________
Result: PASS / FAIL
EOF
printf '\nCandidate commit: %s\nCandidate archive SHA-256: %s\n' \
  "$commit" "$(sha256sum "$archive" | cut -d ' ' -f 1)" >> "$evidence_root/manual-linux-gui-review.md"

network_state "$logs/network-after.txt"
assert_offline "$logs/network-after.txt"
online_before="$(grep -Ec ' (up|unknown)$' "$logs/network-before.txt" || true)"
online_after="$(grep -Ec ' (up|unknown)$' "$logs/network-after.txt" || true)"
run "$python_bin" -c \
  'import json, pathlib, sys; required=bool(int(sys.argv[2])); before=int(sys.argv[3]); after=int(sys.argv[4]); pathlib.Path(sys.argv[1]).write_text(json.dumps({"accepted_offline_evidence": required and before == 0 and after == 0, "physical_interfaces_up_before": before, "physical_interfaces_up_after": after, "require_offline": required}, indent=2, sort_keys=True) + "\n", encoding="utf-8")' \
  "$logs/offline-verdict.json" "$require_offline" "$online_before" "$online_after"
git status --short --branch | tee "$logs/git-status-after.txt"
git status --porcelain=v1 --untracked-files=all \
  > "$logs/git-porcelain-after.txt"
if ! cmp -s "$logs/git-porcelain-before.txt" "$logs/git-porcelain-after.txt"; then
  echo "Candidate execution changed the source checkout state." >&2
  diff -u "$logs/git-porcelain-before.txt" \
    "$logs/git-porcelain-after.txt" >&2 || true
  exit 1
fi

if [[ $canonical_exit -ne 0 ]]; then
  echo "Canonical comparison failed; Linux candidate validation is incomplete." >&2
  exit 1
fi
run "$python_bin" -m tools.release_candidate attest linux-x86_64 "$archive" \
  "$evidence_root/canonical-report.json" "$artifacts/LibreMarkPDF-linux-x86_64.spdx.json" \
  "$evidence_root/validated.json"
echo "Validation checks completed; sealing Linux candidate evidence."
exec 1>&3 2>&4 3>&- 4>&-
wait "$transcript_pid"

find "$evidence_root" -type f \
  ! -name 'LINUX_VALIDATION_MANIFEST.sha256' \
  ! -name 'LINUX_VALIDATION_EVIDENCE.tar.gz' \
  ! -name 'LINUX_VALIDATION_EVIDENCE.tar.gz.sha256' \
  -print0 | sort -z | xargs -0 sha256sum \
  > "$evidence_root/LINUX_VALIDATION_MANIFEST.sha256"
archive_staging="$(dirname "$evidence_root")/.LINUX_VALIDATION_EVIDENCE.tar.gz.tmp"
rm -f "$archive_staging"
tar --exclude='LINUX_VALIDATION_EVIDENCE.tar.gz' \
  --exclude='LINUX_VALIDATION_EVIDENCE.tar.gz.sha256' \
  -C "$evidence_root" -czf "$archive_staging" .
mv "$archive_staging" "$evidence_root/LINUX_VALIDATION_EVIDENCE.tar.gz"
sha256sum "$evidence_root/LINUX_VALIDATION_EVIDENCE.tar.gz" \
  > "$evidence_root/LINUX_VALIDATION_EVIDENCE.tar.gz.sha256"

echo "Linux candidate evidence completed."
echo "Canonical comparison exit: $canonical_exit"
echo "Evidence: $evidence_root"
echo "Manual GUI and remaining distribution-matrix review are still required."
