#!/bin/bash
#
# verify-app.sh — independent, local final-acceptance helper for QuotaHelm.
#
# Scope
#   * Runs the project's own `swift test` and `scripts/build-app.sh`.
#   * Verifies the built `dist/QuotaHelm.app` bundle: Info.plist names, LSUIElement,
#     arm64 slice, `codesign --verify --strict`, version/identifier metadata.
#   * Optional `--gui`: launches a disposable copy of the app for a 30-second
#     idle screening of a hidden (LSUIElement) app. Samples CPU, RSS and
#     physical footprint separately, passively counts panel-like windows,
#     records the real child-process tree (residency/occupancy), and enforces
#     an offline/no-real-HOME sandbox.
#   * Optional `--import`: generates 1,000 synthetic Codex-style JSONL
#     sessions in a synthetic directory, measures a cold full import and a
#     separate incremental import with the same cache, and checks the row
#     counts. The default path is the project's own UsageCore importer, built
#     as a disposable swiftc harness; an app self-check command can
#     be supplied with --self-check-cmd.
#
# Safety contract
#   * No `open`, Finder, AppleScript, or UI automation is used anywhere.
#     The GUI process is started by executing its Mach-O binary directly.
#   * The GUI/self-check process runs with `env -i` and a throw-away HOME.
#     A sandbox profile denies network, denies real-home reads/writes,
#     cfprefsd, securityd and trustd, and only permits writes under the
#     throw-away sandbox. The app copy also gets a unique CFBundleIdentifier
#     so it cannot address the real app's defaults domain.
#   * `--gui` and `--import` refuse to run if `sandbox-exec` is unavailable.
#     There is deliberately no "unsafe" switch: a process that could read the
#     real user's credentials or config must not be started.
#   * Build/test run only inside this project. No other project is read.
#
# What this script does NOT prove
#   * `LSUIElement` / app type is checked from Info.plist and LaunchServices.
#     A screenshot/Dock inspection is intentionally not performed.
#   * Network denial is enforced by the sandbox, but this script does not
#     audit the app's own code for network calls; it proves the test process
#     made no egress and that egress was blocked.
#   * The 30-second screen is an initial idle screen, not a soak/long-run
#     test. It cannot detect leaks that only appear after minutes/hours.
#   * The disposable import harness exercises UsageCore, the project's importer
#     engine. It does not prove the GUI wiring around that engine.
#   * Keychain isolation is enforced by the sandbox's securityd denial. The
#     app's Keychain service name is fixed in source, so a unique bundle id
#     alone would not namespace the item; the screen does not prove that the
#     real-user key is unreadable if the sandbox policy is weakened.
#   * Performance numbers are specific to this Mac, this macOS build and the
#     current power/thermal state.
#
# Exit codes
#   0  every selected check passed (WARN/SKIP may still be present)
#   1  at least one selected check failed
#   2  a required artifact/entry point was missing or a requested phase was
#      blocked by the environment (reported as BLOCKED)
#
set -u
set -o pipefail
LC_ALL=C
export LC_ALL

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P) || exit 2
PROJECT_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P) || exit 2
APP_BUNDLE_NAME="QuotaHelm.app"
APP_REL="dist/$APP_BUNDLE_NAME"
BUILD_SCRIPT_REL="scripts/build-app.sh"

# ---------- defaults ----------
DO_GUI=0
DO_IMPORT=0
RUN_TESTS=1
RUN_BUILD=1
IDLE_SECONDS=30
WARMUP_SECONDS=10
SESSIONS=1000
INCREMENTAL=10
MAX_IDLE_CPU=0.2
MAX_FOOTPRINT_MB=70
TEST_TIMEOUT=900
BUILD_TIMEOUT=1200
IMPORT_TIMEOUT=300
OUT_DIR=""
CLEAN_SANDBOX=0
SELF_CHECK_CMD="${AICOPILOT_SELF_CHECK_CMD:-}"
APP_PATH_OVERRIDE="${AICOPILOT_APP_PATH:-}"
VERBOSE=0

N_PASS=0
N_FAIL=0
N_WARN=0
N_SKIP=0
N_BLOCK=0
APP_PID=""
TEST_BUNDLE_ID=""
APP_COPY=""
APP_EXEC=""
BUILD_LOG=""
REPORT_DIR=""
SANDBOX=""
FINAL_OUT=""

usage() {
    cat <<'USAGE'
Usage: scripts/verify-app.sh [options]

Default is a fast, non-GUI static acceptance pass:
  swift test + scripts/build-app.sh + dist/QuotaHelm.app + Info.plist names +
  LSUIElement + arm64 + codesign --verify --strict.

Options:
  --gui                 Run the isolated 30-second hidden-panel idle screen.
  --import              Run the 1,000-session cold/incremental import timing.
  --all                 Same as --gui --import plus the default static checks.
  --no-test             Skip `swift test`.
  --no-build            Skip `scripts/build-app.sh`; validate the existing app.
  --sessions N          Synthetic sessions for the first import (default 1000).
  --incremental N       Extra synthetic sessions for the incremental run (default 10).
  --idle-seconds N      GUI idle sample count (default 30; one sample/second).
  --warmup N            Seconds of launch warm-up excluded from idle stats (default 10).
  --max-idle-cpu PCT    Initial idle-CPU budget, percent (default 0.2).
  --max-footprint-mb N  Initial physical-footprint budget, MiB (default 70).
  --out DIR             Copy the report/logs to DIR after the run.
  --cleanup             Remove the temporary sandbox after copying to --out.
                        Ignored unless --out is supplied (evidence is kept).
  --project DIR         Project root (default: parent of this script).
  --app PATH            App bundle to validate (default: dist/QuotaHelm.app).
  --self-check-cmd CMD  Use an app-provided headless import command instead of
                        the disposable UsageCore harness. The command receives:
                        AICOPILOT_VERIFY_PHASE, AICOPILOT_VERIFY_SESSIONS_DIR,
                        AICOPILOT_VERIFY_STATE_DIR, AICOPILOT_VERIFY_JSON_OUT,
                        AICOPILOT_VERIFY_HOME and AICOPILOT_VERIFY=1.
  --verbose             Echo raw command progress.
  -h, --help            This help.

Environment:
  AICOPILOT_APP_PATH, AICOPILOT_SELF_CHECK_CMD are accepted as defaults.

Diagnostics:
  CPU budget is evaluated on total CPU-time delta across the 30 s screen.
  RSS (ps) and physical footprint (footprint phys_footprint) are reported
  separately; only footprint is compared with the 70 MiB initial budget.
USAGE
}

say()  { printf '%s\n' "$*"; }
vlog() { [ "$VERBOSE" = 1 ] && printf '[debug] %s\n' "$*" >&2 || true; }

init_colors() {
    if [ -t 1 ]; then
        C_RED=$(printf '\033[31m'); C_GREEN=$(printf '\033[32m')
        C_YELLOW=$(printf '\033[33m'); C_BLUE=$(printf '\033[34m')
        C_RESET=$(printf '\033[0m')
    else
        C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RESET=""
    fi
}

record() {
    local status="$1" ident="$2" name="$3" detail="$4"
    local clean
    clean=$(printf '%s' "$detail" | tr '\t\n' '  ')
    printf '%s\t%s\t%s\t%s\n' "$status" "$ident" "$name" "$clean" >>"$REPORT_DIR/checks.tsv"
    case "$status" in
        PASS)   N_PASS=$((N_PASS + 1));  printf '%s[PASS]%s  %-24s %s\n' "$C_GREEN" "$C_RESET" "$ident" "$clean" ;;
        FAIL)   N_FAIL=$((N_FAIL + 1));  printf '%s[FAIL]%s  %-24s %s\n' "$C_RED" "$C_RESET" "$ident" "$clean" ;;
        WARN)   N_WARN=$((N_WARN + 1));  printf '%s[WARN]%s  %-24s %s\n' "$C_YELLOW" "$C_RESET" "$ident" "$clean" ;;
        SKIP)   N_SKIP=$((N_SKIP + 1));  printf '%s[SKIP]%s  %-24s %s\n' "$C_BLUE" "$C_RESET" "$ident" "$clean" ;;
        BLOCKED)N_BLOCK=$((N_BLOCK + 1)); printf '%s[BLOCK]%s %-24s %s\n' "$C_RED" "$C_RESET" "$ident" "$clean" ;;
        *)      printf '[%s] %-24s %s\n' "$status" "$ident" "$clean" ;;
    esac
}

have() { command -v "$1" >/dev/null 2>&1; }

now_ms() {
    if [ -x /usr/bin/perl ]; then
        /usr/bin/perl -MTime::HiRes=time -e 'printf "%.0f", time * 1000' 2>/dev/null || \
            echo $(($(date +%s) * 1000))
    else
        echo $(($(date +%s) * 1000))
    fi
}

ms_to_s() {
    awk -v ms="$1" 'BEGIN { printf "%.2f", ms / 1000 }'
}

mb_from_kb() {
    awk -v kb="$1" 'BEGIN { printf "%.2f", kb / 1024 }'
}

cpu_seconds() {
    awk -v t="$1" 'BEGIN {
        n = split(t, a, ":"); s = 0;
        if (n == 3) {
            split(a[3], b, "."); frac = b[2]; d = length(frac);
            f = (d == 3) ? frac / 1000 : (d == 2) ? frac / 100 : (d == 1) ? frac / 10 : 0;
            s = a[1] * 3600 + a[2] * 60 + b[1] + f;
        } else if (n == 2) {
            split(a[2], b, "."); frac = b[2]; d = length(frac);
            f = (d == 3) ? frac / 1000 : (d == 2) ? frac / 100 : (d == 1) ? frac / 10 : 0;
            s = a[1] * 60 + b[1] + f;
        } else {
            split(t, b, "."); frac = b[2]; d = length(frac);
            f = (d == 3) ? frac / 1000 : (d == 2) ? frac / 100 : (d == 1) ? frac / 10 : 0;
            s = b[1] + f;
        }
        printf "%.2f", s;
    }' </dev/null
}

run_with_timeout() {
    # run_with_timeout TIMEOUT_SECONDS LOGFILE COMMAND [ARG...]
    local timeout_s="$1" log="$2"
    shift 2
    if [ -x /usr/bin/python3 ]; then
        /usr/bin/python3 -c '
import os, signal, subprocess, sys
timeout = float(sys.argv[1]); log = sys.argv[2]; cmd = sys.argv[3:]
try:
    with open(log, "wb") as f:
        p = subprocess.Popen(cmd, stdout=f, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            rc = p.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            try: os.killpg(p.pid, signal.SIGTERM)
            except OSError: pass
            try:
                rc = p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                try: os.killpg(p.pid, signal.SIGKILL)
                except OSError: pass
                rc = 124
        sys.exit(rc)
except Exception as exc:
    with open(log, "ab") as f:
        f.write(("runner error: %r\n" % (exc,)).encode())
    sys.exit(125)
' "$timeout_s" "$log" "$@"
    else
        # Bash 3.2 fallback: no process-group timeout; still bounded at command level.
        "$@" >"$log" 2>&1
    fi
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --gui) DO_GUI=1 ;;
            --import) DO_IMPORT=1 ;;
            --all) DO_GUI=1; DO_IMPORT=1 ;;
            --no-test) RUN_TESTS=0 ;;
            --no-build) RUN_BUILD=0 ;;
            --sessions) shift; [ $# -gt 0 ] || { say "missing --sessions value"; exit 2; }; SESSIONS="$1" ;;
            --incremental) shift; [ $# -gt 0 ] || { say "missing --incremental value"; exit 2; }; INCREMENTAL="$1" ;;
            --idle-seconds) shift; [ $# -gt 0 ] || { say "missing --idle-seconds value"; exit 2; }; IDLE_SECONDS="$1" ;;
            --warmup) shift; [ $# -gt 0 ] || { say "missing --warmup value"; exit 2; }; WARMUP_SECONDS="$1" ;;
            --max-idle-cpu) shift; [ $# -gt 0 ] || { say "missing --max-idle-cpu value"; exit 2; }; MAX_IDLE_CPU="$1" ;;
            --max-footprint-mb) shift; [ $# -gt 0 ] || { say "missing --max-footprint-mb value"; exit 2; }; MAX_FOOTPRINT_MB="$1" ;;
            --out) shift; [ $# -gt 0 ] || { say "missing --out value"; exit 2; }; OUT_DIR="$1" ;;
            --cleanup) CLEAN_SANDBOX=1 ;;
            --project) shift; [ $# -gt 0 ] || { say "missing --project value"; exit 2; }; PROJECT_ROOT=$(cd "$1" && pwd -P) || exit 2 ;;
            --app) shift; [ $# -gt 0 ] || { say "missing --app value"; exit 2; }; APP_PATH_OVERRIDE="$1" ;;
            --self-check-cmd) shift; [ $# -gt 0 ] || { say "missing --self-check-cmd value"; exit 2; }; SELF_CHECK_CMD="$1" ;;
            --verbose) VERBOSE=1 ;;
            -h|--help) usage; exit 0 ;;
            *) say "unknown option: $1"; usage; exit 2 ;;
        esac
        shift
    done
    case "$SESSIONS" in *[!0-9]*|"") say "--sessions must be an integer"; exit 2 ;; esac
    case "$INCREMENTAL" in *[!0-9]*|"") say "--incremental must be an integer"; exit 2 ;; esac
    case "$IDLE_SECONDS" in *[!0-9]*|"") say "--idle-seconds must be an integer"; exit 2 ;; esac
    case "$WARMUP_SECONDS" in *[!0-9]*|"") say "--warmup must be an integer"; exit 2 ;; esac
    if [ "$SESSIONS" -lt 1 ] || [ "$INCREMENTAL" -lt 0 ]; then say "session counts out of range"; exit 2; fi
    if [ "$IDLE_SECONDS" -lt 1 ]; then say "--idle-seconds must be >= 1"; exit 2; fi
}

init_paths() {
    SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/aicopilot-verify.XXXXXX") || {
        say "fatal: cannot create a temporary sandbox under ${TMPDIR:-/tmp}"
        exit 2
    }
    SANDBOX=$(cd "$SANDBOX" && pwd -P) || exit 2
    REPORT_DIR="$SANDBOX/report"
    mkdir -p "$REPORT_DIR/logs" "$REPORT_DIR/metrics" "$SANDBOX/home" "$SANDBOX/tmp" "$SANDBOX/data" "$SANDBOX/bin"
    : >"$REPORT_DIR/checks.tsv"
    APP_PATH="$PROJECT_ROOT/$APP_REL"
    [ -n "$APP_PATH_OVERRIDE" ] && APP_PATH="$APP_PATH_OVERRIDE"
    BUILD_LOG="$REPORT_DIR/logs/build-app.log"
}

cleanup() {
    local rc=$?
    if [ -n "${APP_PID:-}" ] && kill -0 "$APP_PID" 2>/dev/null; then
        stop_app_tree
    fi
    if [ -n "${TEST_BUNDLE_ID:-}" ]; then
        cleanup_test_prefs
    fi
    trap - EXIT INT TERM
    exit "$rc"
}

cleanup_test_prefs() {
    [ -n "$TEST_BUNDLE_ID" ] || return 0
    defaults delete "$TEST_BUNDLE_ID" >/dev/null 2>&1 || true
    rm -f "${REAL_HOME:-$HOME}/Library/Preferences/$TEST_BUNDLE_ID.plist" 2>/dev/null || true
    rm -rf "${REAL_HOME:-$HOME}/Library/Saved Application State/$TEST_BUNDLE_ID.savedState" 2>/dev/null || true
    rm -rf "${REAL_HOME:-$HOME}/Library/Caches/$TEST_BUNDLE_ID" 2>/dev/null || true
}

print_header() {
    say "QuotaHelm — local final acceptance helper"
    say "Project: $PROJECT_ROOT"
    say "Host:    $(uname -m), macOS $(sw_vers -productVersion 2>/dev/null || echo '?') ($(sw_vers -buildVersion 2>/dev/null || echo '?'))"
    say "Sandbox: $SANDBOX"
    if [ "$DO_GUI" = 1 ]; then say "Mode:    static + isolated GUI ${IDLE_SECONDS} s screen"; fi
    if [ "$DO_IMPORT" = 1 ]; then say "Mode:    static + synthetic import timing"; fi
    [ "$DO_GUI" = 0 ] && [ "$DO_IMPORT" = 0 ] && say "Mode:    static only (no GUI launched)"
    say ""
}

check_environment() {
    record PASS env.macos "macOS host" "$(sw_vers -productVersion 2>/dev/null || echo unknown)"
    if [ "$(uname -m)" = "arm64" ]; then
        record PASS env.arch "host architecture" "arm64 (native slice/perf target)"
    else
        record WARN env.arch "host architecture" "$(uname -m) (arm64 app/perf numbers are not native on this host)"
    fi
    local missing=""
    for tool in codesign plutil lipo ps lsof awk sed grep mktemp ditto; do
        have "$tool" || missing="$missing $tool"
    done
    if [ -n "$missing" ]; then
        record BLOCKED env.tools "required terminal tools" "missing:$missing"
    else
        record PASS env.tools "required terminal tools" "codesign plutil lipo ps lsof awk sed grep mktemp ditto"
    fi
    if have swift; then
        record PASS env.swift "Swift toolchain" "$(swift --version 2>&1 | head -1)"
    else
        record BLOCKED env.swift "Swift toolchain" "swift not found on PATH"
    fi
    if have sandbox-exec; then
        record PASS env.sandbox "sandbox-exec available" "$(command -v sandbox-exec)"
    else
        record BLOCKED env.sandbox "sandbox-exec available" "strict isolation for GUI/import is unavailable"
    fi
    if have footprint; then
        record PASS env.footprint "footprint tool" "$(command -v footprint) (phys_footprint)"
    else
        record WARN env.footprint "footprint tool" "footprint not found; footprint budget cannot be evaluated (RSS alone is not the budget metric)"
    fi
    if [ -x /usr/bin/python3 ]; then
        record PASS env.python "built-in python3" "/usr/bin/python3 (timeout/fixture helper; no packages installed)"
    else
        record WARN env.python "built-in python3" "not found; bash timeout fallback will be used"
    fi
    if have sqlite3; then
        record PASS env.sqlite "sqlite3" "$(command -v sqlite3) (row-count verification)"
    else
        record WARN env.sqlite "sqlite3" "not found; import timings remain but record/checkpoint counts cannot be verified"
    fi
}

swiftpm_manifest_works() {
    local probe="$SANDBOX/manifest-probe"
    rm -rf "$probe"
    mkdir -p "$probe/Sources/T"
    cat >"$probe/Package.swift" <<'EOF'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "ManifestProbe", targets: [.executableTarget(name: "T", path: "Sources/T")])
EOF
    echo 'print("probe")' >"$probe/Sources/T/main.swift"
    local swift_bin
    swift_bin=$(command -v swift 2>/dev/null || true)
    [ -n "$swift_bin" ] || return 1
    ( cd "$probe" && HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        "$swift_bin" package dump-package ) \
        >"$REPORT_DIR/logs/swiftpm-manifest-probe.log" 2>&1
}

check_package_and_tests() {
    if [ -f "$PROJECT_ROOT/Package.swift" ]; then
        record PASS source.package "Package.swift" "present"
    else
        record BLOCKED source.package "Package.swift" "missing at $PROJECT_ROOT/Package.swift"
        return
    fi

    if [ "$RUN_TESTS" = 0 ]; then
        record SKIP test.swift "swift test" "skipped by --no-test"
        return
    fi
    local test_sources
    test_sources=$(find "$PROJECT_ROOT/Tests" -type f -name '*.swift' 2>/dev/null | head -1)
    if [ -z "$test_sources" ]; then
        record SKIP test.swift "swift test" "no Swift test sources under Tests/; no test evidence"
        return
    fi

    # Do not misreport a broken SwiftPM manifest library as a project test
    # failure. Probe a trivial package outside the project first.
    if ! swiftpm_manifest_works; then
        record BLOCKED test.swift "swift test" "SwiftPM cannot compile/link even a trivial Package.swift manifest on this host (undefined PackageDescription symbols / invalid manifest); toolchain problem, not a project test failure; tests were not run; see logs/swiftpm-manifest-probe.log"
        return
    fi

    local start end rc summary duration
    start=$(now_ms)
    ( cd "$PROJECT_ROOT" && run_with_timeout "$TEST_TIMEOUT" "$REPORT_DIR/logs/swift-test.log" swift test )
    rc=$?
    end=$(now_ms)
    duration=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.1f", (b-a)/1000 }')
    summary=$(grep -E 'Executed [0-9]+ test' "$REPORT_DIR/logs/swift-test.log" 2>/dev/null | tail -1)
    if [ "$rc" -eq 0 ]; then
        record PASS test.swift "swift test" "${summary:-exit 0; summary not parsed} (${duration}s)"
    elif [ "$rc" -eq 124 ]; then
        record FAIL test.swift "swift test" "timeout after ${TEST_TIMEOUT}s"
    else
        record FAIL test.swift "swift test" "exit $rc (${duration}s); see logs/swift-test.log"
    fi
}

check_build() {
    local build_script="$PROJECT_ROOT/$BUILD_SCRIPT_REL"
    if [ ! -f "$build_script" ]; then
        record BLOCKED build.script "scripts/build-app.sh" "missing at $build_script"
        return
    fi
    record PASS build.script "scripts/build-app.sh" "present"
    if [ "$RUN_BUILD" = 0 ]; then
        record SKIP build.run "scripts/build-app.sh" "skipped by --no-build; existing bundle provenance unverified"
        return
    fi
    local start end rc duration cmd_hint
    start=$(now_ms)
    ( cd "$PROJECT_ROOT" && run_with_timeout "$BUILD_TIMEOUT" "$BUILD_LOG" bash "$BUILD_SCRIPT_REL" )
    rc=$?
    end=$(now_ms)
    duration=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.1f", (b-a)/1000 }')
    if [ "$rc" -eq 0 ]; then
        local built_line
        built_line=$(grep -m1 -E 'Built: .*QuotaHelm\.app|Executable: .*AICopilot' "$BUILD_LOG" 2>/dev/null | sed 's/[[:space:]]\+/ /g' | cut -c1-240)
        record PASS build.run "scripts/build-app.sh" "exit 0 (${duration}s)${built_line:+; $built_line}"
    elif [ "$rc" -eq 124 ]; then
        record FAIL build.run "scripts/build-app.sh" "timeout after ${BUILD_TIMEOUT}s"
    else
        local why
        why=$(grep -m1 -E "error:|Undefined symbols|PackageDescription|failed" "$BUILD_LOG" 2>/dev/null | tr '\t' ' ' | cut -c1-220)
        record FAIL build.run "scripts/build-app.sh" "exit $rc (${duration}s); ${why:-see logs/build-app.log}"
    fi
    if [ "$rc" -ne 0 ]; then
        record WARN build.release "Release configuration" "build/app script exited $rc; release configuration is not evidenced by a successful build"
        return
    fi
    if grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$BUILD_LOG" 2>/dev/null ||
       grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$build_script" 2>/dev/null; then
        record PASS build.release "Release configuration" "build log/script contains release configuration"
    else
        record WARN build.release "Release configuration" "could not confirm a Release build from build script/log; performance screen requires Release"
    fi
}

check_bundle() {
    if [ ! -d "$APP_PATH" ]; then
        record BLOCKED bundle.exists "dist/QuotaHelm.app" "missing at $APP_PATH; run scripts/build-app.sh"
        return 1
    fi
    record PASS bundle.exists "dist/QuotaHelm.app" "$APP_PATH"

    local plist="$APP_PATH/Contents/Info.plist"
    if [ ! -f "$plist" ]; then
        record FAIL bundle.plist "Info.plist" "missing at $plist"
        return 1
    fi
    if plutil -lint "$plist" >/dev/null 2>&1; then
        record PASS bundle.plist-lint "Info.plist lint" "valid"
    else
        record FAIL bundle.plist-lint "Info.plist lint" "plutil -lint failed"
    fi

    local exec_name bundle_name display_name identifier package_type min_system lsuielement background
    exec_name=$(plutil -extract CFBundleExecutable raw -o - "$plist" 2>/dev/null || true)
    bundle_name=$(plutil -extract CFBundleName raw -o - "$plist" 2>/dev/null || true)
    display_name=$(plutil -extract CFBundleDisplayName raw -o - "$plist" 2>/dev/null || true)
    identifier=$(plutil -extract CFBundleIdentifier raw -o - "$plist" 2>/dev/null || true)
    package_type=$(plutil -extract CFBundlePackageType raw -o - "$plist" 2>/dev/null || true)
    min_system=$(plutil -extract LSMinimumSystemVersion raw -o - "$plist" 2>/dev/null || true)
    lsuielement=$(plutil -extract LSUIElement raw -o - "$plist" 2>/dev/null || true)
    background=$(plutil -extract LSBackgroundOnly raw -o - "$plist" 2>/dev/null || true)

    if [ "$bundle_name" = "QuotaHelm" ]; then
        record PASS bundle.name "CFBundleName" "$bundle_name"
    else
        record FAIL bundle.name "CFBundleName" "${bundle_name:-missing} (expected QuotaHelm)"
    fi
    if [ "$display_name" = "QuotaHelm" ]; then
        record PASS bundle.display-name "CFBundleDisplayName" "$display_name"
    else
        record FAIL bundle.display-name "CFBundleDisplayName" "${display_name:-missing} (expected QuotaHelm)"
    fi

    if [ -n "$exec_name" ] && [ -x "$APP_PATH/Contents/MacOS/$exec_name" ]; then
        APP_EXEC="$APP_PATH/Contents/MacOS/$exec_name"
        record PASS bundle.executable "CFBundleExecutable" "$exec_name (executable)"
    else
        record FAIL bundle.executable "CFBundleExecutable" "missing or not executable: ${exec_name:-<unset>}"
        return 1
    fi
    if [ -n "$identifier" ]; then
        record PASS bundle.identifier "CFBundleIdentifier" "$identifier"
    else
        record FAIL bundle.identifier "CFBundleIdentifier" "missing"
    fi
    if [ "$package_type" = "APPL" ]; then
        record PASS bundle.type "CFBundlePackageType" "APPL"
    else
        record WARN bundle.type "CFBundlePackageType" "${package_type:-missing} (expected APPL)"
    fi
    if [ -n "$min_system" ]; then
        record PASS bundle.min-system "LSMinimumSystemVersion" "$min_system"
    else
        record WARN bundle.min-system "LSMinimumSystemVersion" "missing"
    fi

    case "$(printf '%s' "$lsuielement" | tr '[:upper:]' '[:lower:]')" in
        true|1|yes) record PASS bundle.lsuielement "LSUIElement" "true (no Dock icon; menu-bar app)" ;;
        *)          record FAIL bundle.lsuielement "LSUIElement" "${lsuielement:-missing} (expected true)" ;;
    esac
    case "$(printf '%s' "$background" | tr '[:upper:]' '[:lower:]')" in
        true|1|yes) record FAIL bundle.background "LSBackgroundOnly" "true (background-only apps cannot own a menu-bar status item)" ;;
        *)          record PASS bundle.background "LSBackgroundOnly" "${background:-false/unset}" ;;
    esac

    local archs
    archs=$(lipo -archs "$APP_EXEC" 2>/dev/null || true)
    [ -z "$archs" ] && archs=$(file "$APP_EXEC" 2>/dev/null | sed 's/.*: //')
    if [ "$(uname -m)" = "arm64" ]; then
        case " $archs " in
            *" arm64 "*|*" arm64e "*|*" arm64e.x1 "*)
                record PASS bundle.arch "Mach-O architecture" "$archs (native arm64/arm64e on arm64 host)" ;;
            *)
                record FAIL bundle.arch "Mach-O architecture" "$archs (no native arm64 slice on arm64 host)" ;;
        esac
    else
        record WARN bundle.arch "Mach-O architecture" "$archs (host is $(uname -m))"
    fi

    if codesign --verify --strict --verbose=2 "$APP_PATH" >"$REPORT_DIR/logs/codesign-strict.log" 2>&1; then
        record PASS sign.strict "codesign --verify --strict" "valid on disk and satisfies designated requirement"
    else
        local strict_why
        strict_why=$(grep -m1 -E "Disallowed xattr|invalid attached data|resource fork|code object is not signed|not signed" "$REPORT_DIR/logs/codesign-strict.log" 2>/dev/null | tr '\t' ' ' | cut -c1-220)
        record FAIL sign.strict "codesign --verify --strict" "failed: ${strict_why:-see logs/codesign-strict.log}"
    fi
    if codesign --verify --deep --strict "$APP_PATH" >"$REPORT_DIR/logs/codesign-deep.log" 2>&1; then
        record PASS sign.deep "codesign --verify --deep --strict" "nested code verified"
    else
        record WARN sign.deep "codesign --verify --deep --strict" "nested-code check failed (strict bundle check may still pass); see log"
    fi

    codesign -dv --verbose=4 "$APP_PATH" >"$REPORT_DIR/logs/codesign-info.log" 2>&1 || true
    local sig authority team cdidentifier
    sig=$(awk -F= '/^Signature=/{print $2}' "$REPORT_DIR/logs/codesign-info.log" | head -1)
    authority=$(awk -F= '/^Authority=/{print $2}' "$REPORT_DIR/logs/codesign-info.log" | head -1)
    team=$(awk -F= '/^TeamIdentifier=/{print $2}' "$REPORT_DIR/logs/codesign-info.log" | head -1)
    cdidentifier=$(awk -F= '/^Identifier=/{print $2}' "$REPORT_DIR/logs/codesign-info.log" | head -1)
    if [ -n "$identifier" ] && [ -n "$cdidentifier" ] && [ "$identifier" != "$cdidentifier" ]; then
        record WARN sign.identifier "codesign identifier" "Info.plist=$identifier, code=$cdidentifier"
    fi
    if [ "$sig" = "adhoc" ]; then
        record PASS sign.identity "codesign identity" "ad-hoc ($authority${cdidentifier:+; id=$cdidentifier}) — integrity checked, not a Developer ID/notarized distribution signature"
    elif [ -n "$authority" ]; then
        record PASS sign.identity "codesign identity" "$authority${team:+; team=$team}"
    else
        record WARN sign.identity "codesign identity" "no Authority/Signature metadata parsed"
    fi

    if spctl --assess --type execute --verbose=4 "$APP_PATH" >"$REPORT_DIR/logs/spctl.log" 2>&1; then
        record PASS gatekeeper.spctl "Gatekeeper assessment" "spctl accepted"
    else
        record WARN gatekeeper.spctl "Gatekeeper assessment" "spctl did not accept (ad-hoc/not notarized builds are expected here); not part of strict signature requirement"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# GUI safety/isolation helpers
# ---------------------------------------------------------------------------

write_sandbox_profile() {
    local profile="$SANDBOX/profile.sb"
    cat >"$profile" <<PROFILE
(version 1)
(allow default)
(deny network*)
(deny mach-lookup (global-name "com.apple.cfprefsd.agent"))
(deny mach-lookup (global-name "com.apple.cfprefsd.daemon"))
(deny mach-lookup (global-name "com.apple.securityd"))
(deny mach-lookup (global-name "com.apple.trustd"))
(deny file-write*)
(allow file-write* (subpath "$SANDBOX") (literal "/dev/null"))
(deny file-read* (subpath "$REAL_HOME"))
(allow file-read* (subpath "$SANDBOX") (subpath "$PROJECT_ROOT"))
PROFILE
    printf '%s\n' "$profile"
}

write_fake_clis() {
    local names="codex antigravity gemini opencode cc-switch"
    local name
    for name in $names; do
        cat >"$SANDBOX/bin/$name" <<'SHIM'
#!/bin/sh
printf '%s %s\n' "$(date +%s)" "$*" >> "${AICOPILOT_VERIFY_BIN_LOG:-/dev/null}" 2>/dev/null || true
sleep 0.2
exit 1
SHIM
        chmod 0700 "$SANDBOX/bin/$name"
    done
}

prepare_app_copy() {
    local src="$APP_PATH"
    APP_COPY="$SANDBOX/app/$APP_BUNDLE_NAME"
    mkdir -p "$SANDBOX/app"
    if ! ditto "$src" "$APP_COPY" >"$REPORT_DIR/logs/ditto-app.log" 2>&1; then
        record BLOCKED gui.copy "isolated app copy" "ditto failed; see logs/ditto-app.log"
        return 1
    fi
    # Finder/file-provider metadata (e.g. com.apple.FinderInfo) is not part of
    # the signature and can be re-added by the environment after a build. Strip
    # it from the disposable copy only; the real dist bundle's strict check is
    # reported separately and is never repaired here.
    xattr -cr "$APP_COPY" >/dev/null 2>&1 || true
    TEST_BUNDLE_ID="com.aicopilot.verify.$(uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' || echo "$$")"
    if ! plutil -replace CFBundleIdentifier -string "$TEST_BUNDLE_ID" "$APP_COPY/Contents/Info.plist" 2>"$REPORT_DIR/logs/plist-copy.log"; then
        record BLOCKED gui.copy-id "unique test bundle id" "could not rewrite CFBundleIdentifier"
        return 1
    fi
    if ! codesign --force --sign - "$APP_COPY" >"$REPORT_DIR/logs/codesign-copy.log" 2>&1; then
        record BLOCKED gui.copy-sign "re-sign isolated copy" "ad-hoc re-sign failed; see logs/codesign-copy.log"
        return 1
    fi
    if ! codesign --verify --strict "$APP_COPY" >>"$REPORT_DIR/logs/codesign-copy.log" 2>&1; then
        record BLOCKED gui.copy-sign "re-sign isolated copy" "strict verification of the copy failed"
        return 1
    fi
    APP_EXEC="$APP_COPY/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$APP_COPY/Contents/Info.plist")"
    if [ ! -x "$APP_EXEC" ]; then
        record BLOCKED gui.copy-exec "isolated app executable" "not executable after copy"
        return 1
    fi
    record PASS gui.copy "isolated app copy" "unique bundle id $TEST_BUNDLE_ID; ad-hoc re-signed copy under sandbox"
    return 0
}

compile_window_probe() {
    WINDOW_PROBE="$SANDBOX/tools/windowprobe"
    mkdir -p "$SANDBOX/tools"
    local swiftc_bin
    swiftc_bin=$(command -v swiftc 2>/dev/null || true)
    if [ -z "$swiftc_bin" ]; then
        record WARN gui.window-tool "window observer" "swiftc not found; panel-hidden check will be unavailable"
        return 1
    fi
    cat >"$SANDBOX/tools/windowprobe.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
var total = 0
var panel = 0
for window in list {
    guard let owner = window[kCGWindowOwnerPID as String] as? Int, owner == pid else { continue }
    total += 1
    let layer = window[kCGWindowLayer as String] as? Int ?? 0
    let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let width = bounds["Width"] as? Double ?? 0
    let height = bounds["Height"] as? Double ?? 0
    if layer <= 8 && width >= 120 && height >= 80 { panel += 1 }
}
print("total=\(total) panel=\(panel)")
SWIFT
    if env -i HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        "$swiftc_bin" -O -module-cache-path "$SANDBOX/tools/modulecache" \
        -o "$WINDOW_PROBE" "$SANDBOX/tools/windowprobe.swift" >"$REPORT_DIR/logs/windowprobe-build.log" 2>&1; then
        record PASS gui.window-tool "window observer" "compiled disposable CoreGraphics counter (metadata only; no titles, no UI control)"
        return 0
    fi
    record WARN gui.window-tool "window observer" "compile failed; see logs/windowprobe-build.log"
    return 1
}

probe_windows() {
    # sets PROBE_TOTAL and PROBE_PANEL
    PROBE_TOTAL=""
    PROBE_PANEL=""
    [ -x "${WINDOW_PROBE:-}" ] || return 1
    local out
    out=$("$WINDOW_PROBE" "$1" 2>/dev/null || true)
    PROBE_TOTAL=$(printf '%s' "$out" | sed -E -n 's/.*total=([0-9]+).*/\1/p')
    PROBE_PANEL=$(printf '%s' "$out" | sed -E -n 's/.*panel=([0-9]+).*/\1/p')
    [ -n "$PROBE_TOTAL" ] && [ -n "$PROBE_PANEL" ]
}

tree_rows() {
    # tree_rows ROOT_PID -> pid<TAB>ppid<TAB>rss_kb<TAB>pcpu<TAB>cputime<TAB>command
    ps -axo pid=,ppid=,pcpu=,rss=,time=,command= | awk -v root="$1" '
    {
        n++; pid[n] = $1; parent[n] = $2; pcpu[n] = $3; rss[n] = $4; ctime[n] = $5;
        cmd = $6; for (i = 7; i <= NF; i++) cmd = cmd " " $i;
        command[n] = cmd;
    }
    END {
        tree[root] = 1;
        for (iter = 0; iter < n; iter++) {
            changed = 0;
            for (i = 1; i <= n; i++) {
                if (!(pid[i] in tree) && (parent[i] in tree)) { tree[pid[i]] = 1; changed = 1 }
            }
            if (!changed) break;
        }
        for (i = 1; i <= n; i++) {
            if (pid[i] in tree) {
                printf "%s\t%s\t%s\t%s\t%s\t%s\n", pid[i], parent[i], rss[i], pcpu[i], ctime[i], command[i]
            }
        }
    }'
}

is_loopback_endpoint() {
    case "$1" in
        *"->127.0.0.1:"*|*"->localhost:"*|*"->[::1]:"*|*"->[::ffff:127.0.0.1]:"*) return 0 ;;
        *) return 1 ;;
    esac
}

check_network_sockets() {
    local pids="$1" log="$2" line
    [ -n "$pids" ] || return 0
    : >"$log"
    lsof -nP -a -p "$pids" -iTCP -iUDP >>"$log" 2>/dev/null || true
    local external="" loopback=""
    while IFS= read -r line; do
        case "$line" in
            COMMAND*|"") continue ;;
        esac
        case "$line" in
            *"->"*)
                if is_loopback_endpoint "$line"; then loopback="$loopback$line"$'\n'; else external="$external$line"$'\n'; fi
                ;;
            *LISTEN*) loopback="$loopback$line"$'\n' ;;
        esac
    done <"$log"
    NET_EXTERNAL_COUNT=$(printf '%s' "$external" | grep -c . 2>/dev/null || true)
    NET_LOOPBACK_COUNT=$(printf '%s' "$loopback" | grep -c . 2>/dev/null || true)
    [ -n "$NET_EXTERNAL_COUNT" ] || NET_EXTERNAL_COUNT=0
    [ -n "$NET_LOOPBACK_COUNT" ] || NET_LOOPBACK_COUNT=0
}

check_real_home_opens() {
    local pids="$1" log="$2" count
    [ -n "$pids" ] || return 0
    : >"$log"
    lsof -n -a -p "$pids" 2>/dev/null | grep -F "$REAL_HOME" >"$log" || true
    count=$(grep -c . "$log" 2>/dev/null || true)
    [ -n "$count" ] || count=0
    REAL_HOME_OPEN_COUNT=$count
}

launch_app_isolated() {
    local profile launch_log
    profile=$(write_sandbox_profile)
    launch_log="$REPORT_DIR/logs/gui-app.log"
    : >"$launch_log"
    write_fake_clis
    ( cd "$SANDBOX/home" || exit 1
      exec 0</dev/null
      # Close inherited descriptors from the harness/agent. Without this, the
      # app can inherit open logs/credentials/proxy sockets from the caller.
      for ((fd = 3; fd <= 200; fd++)); do
          eval "exec $fd>&-" 2>/dev/null || true
      done
      exec env -i \
        HOME="$SANDBOX/home" \
        CFFIXED_USER_HOME="$SANDBOX/home" \
        TMPDIR="$SANDBOX/tmp" \
        PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        USER="$(id -un)" LOGNAME="$(id -un)" \
        SHELL="/bin/sh" \
        LANG="en_US.UTF-8" LC_ALL="en_US.UTF-8" TERM="dumb" NO_COLOR=1 NSUnbufferedIO=YES \
        http_proxy="http://127.0.0.1:9" https_proxy="http://127.0.0.1:9" ALL_PROXY="http://127.0.0.1:9" \
        AICOPILOT_VERIFY=1 AICOPILOT_VERIFY_MODE="gui-baseline" AICOPILOT_DEMO=1 \
        AICOPILOT_VERIFY_BIN_LOG="$REPORT_DIR/logs/fake-cli-invocations.log" \
        CODEX_HOME="$SANDBOX/fake-codex" \
        /usr/bin/sandbox-exec -f "$profile" "$APP_EXEC" ) >>"$launch_log" 2>&1 &
    APP_PID=$!
    vlog "launched app pid=$APP_PID under $profile"
}

wait_for_launch() {
    local deadline info
    deadline=$(( $(date +%s) + 15 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if ! kill -0 "$APP_PID" 2>/dev/null || [ "$(ps -p "$APP_PID" -o stat= 2>/dev/null | tr -d ' ')" = "Z" ]; then
            wait "$APP_PID" 2>/dev/null
            local rc=$?
            APP_PID=""
            record FAIL gui.launch "GUI launch" "app exited during launch (status $rc); see logs/gui-app.log"
            return 1
        fi
        info=$(lsappinfo info -pid "$APP_PID" 2>/dev/null || true)
        if printf '%s' "$info" | grep -q 'type='; then
            LAUNCH_MS=$(( $(now_ms) - LAUNCH_T0 ))
            record PASS gui.launch "GUI launch" "process alive and registered with LaunchServices in ${LAUNCH_MS}ms (direct exec, no open/Finder)"
            printf '%s\n' "$info" >"$REPORT_DIR/logs/lsappinfo.log"
            return 0
        fi
        sleep 0.2
    done
    LAUNCH_MS=$(( $(now_ms) - LAUNCH_T0 ))
    record WARN gui.launch "GUI launch" "process alive but no LaunchServices type after 15s (headful state uncertain)"
    return 0
}

check_app_type() {
    local info type_value
    info=$(lsappinfo info -pid "$APP_PID" 2>/dev/null || true)
    [ -n "$info" ] && printf '%s\n' "$info" >"$REPORT_DIR/logs/lsappinfo.log"
    type_value=$(printf '%s' "$info" | sed -E -n 's/.*type="([^"]*)".*/\1/p' | head -1)
    case "$type_value" in
        UIElement) record PASS gui.app-type "LaunchServices ApplicationType" "UIElement (LSUIElement; no Dock tile expected)" ;;
        Foreground) record FAIL gui.app-type "LaunchServices ApplicationType" "Foreground (would own a Dock tile; not a hidden menu-bar app)" ;;
        BackgroundOnly) record FAIL gui.app-type "LaunchServices ApplicationType" "BackgroundOnly" ;;
        *) record WARN gui.app-type "LaunchServices ApplicationType" "not observed (${type_value:-no type})" ;;
    esac
}

start_baseline() {
    local i root_row rss cputime cpu_now elapsed
    BASELINE_START_TS=$(date +%s)
    BASELINE_START_CPU=$(ps -p "$APP_PID" -o time= 2>/dev/null | tr -d ' ')
    SAMPLES_TAKEN=0
    MAX_PANEL_WINDOWS=0
    MAX_TOTAL_WINDOWS=0
    PREV_CPU=""
    PREV_TS=""
    printf 't\tts\trss_kb\tcpu_pct\n' >"$REPORT_DIR/metrics/root-series.tsv"
    printf 'ts\tpid\tppid\trss_kb\tpcpu\tcputime\tcommand\n' >"$REPORT_DIR/metrics/process-samples.tsv"
    printf 't\tts\trss_kb\tfootprint_mb\tfootprint_peak_mb\n' >"$REPORT_DIR/metrics/memory-series.tsv"
    : >"$REPORT_DIR/logs/network-observations.log"
    : >"$REPORT_DIR/logs/real-home-opens.log"

    while [ "$SAMPLES_TAKEN" -lt "$IDLE_SECONDS" ]; do
        local ts t rows
        ts=$(date +%s)
        t=$((ts - BASELINE_START_TS))
        # One sample per wall-clock second, counted by successful samples (not
        # by loop iterations). Never count the same timestamp twice.
        if [ -n "$PREV_TS" ] && [ "$ts" -le "$PREV_TS" ]; then
            sleep 1
            continue
        fi
        if ! kill -0 "$APP_PID" 2>/dev/null; then
            wait "$APP_PID" 2>/dev/null
            BASELINE_EXIT=$?
            APP_PID=""
            record FAIL gui.app-alive "process stayed resident" "app exited after t=${t}s during the ${IDLE_SECONDS}s screen (status $BASELINE_EXIT)"
            break
        fi
        rows=$(tree_rows "$APP_PID")
        if [ -z "$rows" ]; then
            sleep 1
            continue
        fi
        SAMPLES_TAKEN=$((SAMPLES_TAKEN + 1))
        printf '%s\n' "$rows" | awk -v ts="$ts" -F'\t' '{print ts"\t"$0}' >>"$REPORT_DIR/metrics/process-samples.tsv"
        root_row=$(printf '%s\n' "$rows" | awk -F'\t' -v r="$APP_PID" '$1 == r {print; exit}')
        rss=$(printf '%s' "$root_row" | cut -f3)
        cputime=$(printf '%s' "$root_row" | cut -f5)
        cpu_now=$(cpu_seconds "$cputime")
        local cpu_pct="-1"
        if [ -n "$PREV_CPU" ] && [ "$ts" -gt "$PREV_TS" ]; then
            cpu_pct=$(awk -v a="$cpu_now" -v b="$PREV_CPU" -v w=$((ts - PREV_TS)) \
                'BEGIN { v = (a-b)/w*100; if (v < 0) v = 0; printf "%.3f", v }')
        fi
        PREV_CPU="$cpu_now"; PREV_TS="$ts"
        printf '%s\t%s\t%s\t%s\n' "$t" "$ts" "$rss" "$cpu_pct" >>"$REPORT_DIR/metrics/root-series.tsv"

        local fp_mb="NA" fp_peak="NA" fp_raw fp_peak_raw fp_unit
        if [ -x /usr/bin/footprint ]; then
            fp_raw=$(footprint -f bytes -p "$APP_PID" 2>/dev/null | awk '/phys_footprint:/{print $2, $3; exit}')
            if [ -n "$fp_raw" ]; then
                fp_mb=$(printf '%s' "$fp_raw" | awk '{v=$1; u=$2; if (u=="KB") v/=1024; else if (u=="GB") v*=1024; else if (u=="B" || u=="bytes" || u=="") v/=1048576; printf "%.2f", v}')
                fp_peak_raw=$(footprint -f bytes -p "$APP_PID" 2>/dev/null | awk '/phys_footprint_peak:/{print $2, $3; exit}')
                if [ -n "$fp_peak_raw" ]; then
                    fp_peak=$(printf '%s' "$fp_peak_raw" | awk '{v=$1; u=$2; if (u=="KB") v/=1024; else if (u=="GB") v*=1024; else if (u=="B" || u=="bytes" || u=="") v/=1048576; printf "%.2f", v}')
                fi
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$t" "$ts" "$rss" "$fp_mb" "$fp_peak" >>"$REPORT_DIR/metrics/memory-series.tsv"

        if [ $((SAMPLES_TAKEN % 5)) -eq 0 ]; then
            if probe_windows "$APP_PID"; then
                MAX_TOTAL_WINDOWS=$(awk -v a="$MAX_TOTAL_WINDOWS" -v b="$PROBE_TOTAL" 'BEGIN { print (b > a) ? b : a }')
                MAX_PANEL_WINDOWS=$(awk -v a="$MAX_PANEL_WINDOWS" -v b="$PROBE_PANEL" 'BEGIN { print (b > a) ? b : a }')
                printf 't=%s total=%s panel=%s\n' "$t" "$PROBE_TOTAL" "$PROBE_PANEL" >>"$REPORT_DIR/logs/window-observations.log"
            fi
            local pids
            pids=$(printf '%s\n' "$rows" | cut -f1 | paste -sd, -)
            check_network_sockets "$pids" "$REPORT_DIR/logs/lsof-tcp.log"
            printf 't=%s external=%s loopback/listen=%s\n' "$t" "$NET_EXTERNAL_COUNT" "$NET_LOOPBACK_COUNT" >>"$REPORT_DIR/logs/network-observations.log"
            check_real_home_opens "$pids" "$REPORT_DIR/logs/real-home-opens.raw"
            printf 't=%s real_home_open_lines=%s\n' "$t" "$REAL_HOME_OPEN_COUNT" >>"$REPORT_DIR/logs/real-home-opens.log"
        fi

        local now
        now=$(date +%s)
        [ "$now" -le "$ts" ] && sleep 1
    done
    BASELINE_END_TS=$(date +%s)
    if [ -n "$APP_PID" ]; then
        BASELINE_END_CPU=$(ps -p "$APP_PID" -o time= 2>/dev/null | tr -d ' ')
    else
        BASELINE_END_CPU=""
    fi
}

summarize_children() {
    local total="$1"
    awk -F'\t' -v root="$APP_PID" -v total="$total" '
    NR == 1 { next }
    {
        pid=$2; ppid=$3; rss=$4; pcpu=$5; cmd=$7;
        if (pid == root) next;
        if (!(pid in seen)) { seen[pid]=1; first[pid]=$1; command[pid]=cmd; parent[pid]=ppid; }
        last[pid]=$1; count[pid]++; if (rss > maxrss[pid]) maxrss[pid]=rss; if (pcpu > maxpcpu[pid]) maxpcpu[pid]=pcpu;
    }
    END {
        for (p in seen) {
            presence = (total > 0) ? (count[p] / total * 100) : 0;
            printf "%s\t%d\t%d\t%d\t%d\t%.2f\t%.1f\t%s\n", p, parent[p], count[p], total, maxrss[p], presence, maxpcpu[p], command[p];
        }
    }' "$REPORT_DIR/metrics/process-samples.tsv" | sort -t"$(printf '\t')" -k5,5nr >"$REPORT_DIR/metrics/children.tsv"
    CHILD_UNIQUE=$(wc -l <"$REPORT_DIR/metrics/children.tsv" | tr -d ' ')
    [ -n "$CHILD_UNIQUE" ] || CHILD_UNIQUE=0
    CHILD_PERSISTENT=$(awk -F'\t' '$6 >= 90 {n++} END {print n+0}' "$REPORT_DIR/metrics/children.tsv")
    CHILD_MAX_CONCURRENT=$(awk -F'\t' -v root="$APP_PID" 'NR>1 && $2 != root {c[$1]++} END {m=0; for (t in c) if (c[t]>m) m=c[t]; print m+0}' "$REPORT_DIR/metrics/process-samples.tsv")
    CHILD_ORPHANS=0
}

evaluate_gui_metrics() {
    local total_elapsed cpu_sample_avg cpu_peak cpu_start_s cpu_end_s
    total_elapsed=$((BASELINE_END_TS - BASELINE_START_TS))
    [ "$total_elapsed" -gt 0 ] || total_elapsed=1

    if [ -n "${BASELINE_END_CPU:-}" ] && [ -n "${BASELINE_START_CPU:-}" ]; then
        cpu_start_s=$(cpu_seconds "$BASELINE_START_CPU")
        cpu_end_s=$(cpu_seconds "$BASELINE_END_CPU")
        GUI_CPU_AVG=$(awk -v s="$cpu_start_s" -v e="$cpu_end_s" -v w="$total_elapsed" \
            'BEGIN { v=(e-s)/w*100; if (v<0) v=0; printf "%.3f", v }')
    else
        GUI_CPU_AVG="NA"
    fi
    cpu_sample_avg=$(awk -F'\t' 'NR>1 && $4 != "-1" {s+=$4; n++} END {if (n==0) print "NA"; else printf "%.3f", s/n}' "$REPORT_DIR/metrics/root-series.tsv")
    cpu_peak=$(awk -F'\t' 'NR>1 && $4 != "-1" {if ($4>m) m=$4; has=1} END {if (!has) print "NA"; else printf "%.3f", m}' "$REPORT_DIR/metrics/root-series.tsv")

    local rss_start rss_end rss_growth footprint_avg footprint_peak tree_rss_peak
    rss_start=$(awk -F'\t' 'NR==2 {print $3}' "$REPORT_DIR/metrics/root-series.tsv")
    rss_end=$(awk -F'\t' 'END {print $3}' "$REPORT_DIR/metrics/root-series.tsv")
    GUI_RSS_MAX=$(awk -F'\t' 'NR>1 {if ($3>m) m=$3} END {print m+0}' "$REPORT_DIR/metrics/root-series.tsv")
    rss_growth=$(awk -v a="$rss_start" -v b="$rss_end" 'BEGIN {printf "%.2f", (b-a)/1024}')
    footprint_avg=$(awk -F'\t' 'NR>1 && $4 != "NA" {s+=$4; n++} END {if (n==0) print "NA"; else printf "%.2f", s/n}' "$REPORT_DIR/metrics/memory-series.tsv")
    GUI_FOOTPRINT_MAX=$(awk -F'\t' 'NR>1 && $4 != "NA" {if ($4>m) m=$4} END {if (m=="") print "NA"; else printf "%.2f", m}' "$REPORT_DIR/metrics/memory-series.tsv")
    GUI_FOOTPRINT_PEAK=$(awk -F'\t' 'NR>1 && $5 != "NA" {if ($5>m) m=$5} END {if (m=="") print "NA"; else printf "%.2f", m}' "$REPORT_DIR/metrics/memory-series.tsv")
    tree_rss_peak=$(awk -F'\t' 'NR>1 { key=$1 "\t" $2; if ($4 > rss[key]) rss[key]=$4 } END { for (key in rss) { split(key, a, "\t"); s[a[1]] += rss[key] } for (t in s) if (s[t]>m) m=s[t]; printf "%.2f", m/1024 }' "$REPORT_DIR/metrics/process-samples.tsv")

    if [ "$SAMPLES_TAKEN" -ge "$IDLE_SECONDS" ]; then
        record PASS gui.duration "${IDLE_SECONDS}-second initial screen" "${SAMPLES_TAKEN}/${IDLE_SECONDS} one-second samples after ${WARMUP_SECONDS}s warm-up; this is an initial idle screen, not a soak/long-run measurement"
    else
        record FAIL gui.duration "${IDLE_SECONDS}-second initial screen" "only ${SAMPLES_TAKEN}/${IDLE_SECONDS} samples collected"
    fi

    if [ "$GUI_CPU_AVG" = "NA" ]; then
        record WARN gui.cpu "idle CPU" "no cumulative CPU delta (process exited or time unavailable); sample avg=${cpu_sample_avg}%, peak interval=${cpu_peak}%"
    else
        if awk -v v="$GUI_CPU_AVG" -v m="$MAX_IDLE_CPU" 'BEGIN {exit !(v <= m)}'; then
            record PASS gui.cpu "idle CPU budget" "total CPU average ${GUI_CPU_AVG}% <= ${MAX_IDLE_CPU}% (sample-avg ${cpu_sample_avg}%, peak interval ${cpu_peak}%); root process only"
        else
            record FAIL gui.cpu "idle CPU budget" "total CPU average ${GUI_CPU_AVG}% > ${MAX_IDLE_CPU}% (sample-avg ${cpu_sample_avg}%, peak interval ${cpu_peak}%); root process only"
        fi
    fi

    if [ "$GUI_FOOTPRINT_MAX" = "NA" ]; then
        record WARN gui.footprint "physical footprint budget" "footprint unavailable; RSS max ${GUI_RSS_MAX}KB is reported separately, not used as the footprint budget"
    else
        if awk -v v="$GUI_FOOTPRINT_MAX" -v m="$MAX_FOOTPRINT_MB" 'BEGIN {exit !(v <= m)}'; then
            record PASS gui.footprint "physical footprint budget" "sampled phys_footprint max ${GUI_FOOTPRINT_MAX} MiB <= ${MAX_FOOTPRINT_MB} MiB (avg ${footprint_avg} MiB; footprint peak field ${GUI_FOOTPRINT_PEAK} MiB)"
        else
            record FAIL gui.footprint "physical footprint budget" "sampled phys_footprint max ${GUI_FOOTPRINT_MAX} MiB > ${MAX_FOOTPRINT_MB} MiB (avg ${footprint_avg} MiB; footprint peak field ${GUI_FOOTPRINT_PEAK} MiB)"
        fi
    fi
    record PASS gui.rss "RSS (separate metric)" "RSS max ${GUI_RSS_MAX}KB ($(mb_from_kb "$GUI_RSS_MAX") MiB); start ${rss_start}KB, end ${rss_end}KB, growth ${rss_growth} MiB; RSS is deliberately not substituted for footprint"
    record PASS gui.tree-rss "process-tree RSS" "peak tree RSS ${tree_rss_peak} MiB (root + observed descendants); separate from footprint budget"

    if [ "$MAX_PANEL_WINDOWS" -gt 0 ]; then
        record FAIL gui.panel-hidden "panel hidden during screen" "${MAX_PANEL_WINDOWS} panel-like on-screen window(s) observed (max total windows ${MAX_TOTAL_WINDOWS}); passive CGWindowList metadata only"
    elif [ -x "${WINDOW_PROBE:-}" ]; then
        record PASS gui.panel-hidden "panel hidden during screen" "0 panel-like windows observed across the screen (max total windows ${MAX_TOTAL_WINDOWS}; status-item windows are excluded by layer/size); passive metadata check, no UI control"
    else
        record WARN gui.panel-hidden "panel hidden during screen" "window observer unavailable; panel visibility not verified"
    fi

    record PASS gui.children "child-process monitoring" "${CHILD_UNIQUE} unique descendant(s), ${CHILD_PERSISTENT} persistent (>=90% samples), max concurrent ${CHILD_MAX_CONCURRENT}; see metrics/children.tsv"
    if [ "$CHILD_UNIQUE" -eq 0 ]; then
        record WARN gui.children-detail "child-process evidence" "0 child processes observed in this fresh isolated state; this proves the app stayed idle here, not that it can never spawn a helper"
    fi
    FAKE_CLI_INVOCATIONS=$(grep -c . "$REPORT_DIR/logs/fake-cli-invocations.log" 2>/dev/null || true)
    [ -n "$FAKE_CLI_INVOCATIONS" ] || FAKE_CLI_INVOCATIONS=0
    if [ "$FAKE_CLI_INVOCATIONS" -eq 0 ]; then
        record PASS gui.fake-cli "scoped CLI invocation log" "no fake CLI was invoked during launch/idle; any spawned CLI would be a visible child and is also caught by the PATH shims"
    else
        record WARN gui.fake-cli "scoped CLI invocation log" "${FAKE_CLI_INVOCATIONS} fake CLI invocation line(s) observed; inspect logs/fake-cli-invocations.log and metrics/children.tsv (shims exit 1, no real CLI/config access)"
    fi
    if [ "${REAL_HOME_OPEN_COUNT:-0}" -gt 0 ]; then
        record FAIL gui.isolation "real-HOME isolation" "sampled lsof real-home opens: ${REAL_HOME_OPEN_COUNT}; see logs/real-home-opens.raw; kernel sandbox also denied real-home reads/writes"
    else
        record PASS gui.isolation "real-HOME isolation" "sandbox denied real HOME reads/writes; sampled lsof real-home opens: 0; env -i; unique prefs domain"
    fi
    if [ "${NET_EXTERNAL_COUNT:-0}" -gt 0 ]; then
        record FAIL gui.network "network isolation" "external sockets observed: ${NET_EXTERNAL_COUNT} despite deny network*; see logs/lsof-tcp.log"
    elif [ "${NET_LOOPBACK_COUNT:-0}" -gt 0 ]; then
        record WARN gui.network "network isolation" "sandbox denies network*; loopback/listen sockets observed: ${NET_LOOPBACK_COUNT}; no external egress observed"
    else
        record PASS gui.network "network isolation" "sandbox profile denies network*; external sockets observed: 0, loopback/listen: 0; lsof is corroboration, the kernel deny is the enforcement"
    fi
}

stop_app_tree() {
    [ -n "${APP_PID:-}" ] || return 0
    local pids
    if kill -0 "$APP_PID" 2>/dev/null; then
        pids=$(tree_rows "$APP_PID" | cut -f1 | paste -sd' ' -)
        if [ -n "$pids" ]; then
            # Only descendants observed under our disposable sandbox app root.
            kill -TERM $pids >/dev/null 2>&1 || true
        fi
        local i
        for ((i = 0; i < 25; i++)); do
            kill -0 "$APP_PID" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "$APP_PID" 2>/dev/null; then
            pids=$(tree_rows "$APP_PID" | cut -f1 | paste -sd' ' -)
            [ -n "$pids" ] && kill -KILL $pids >/dev/null 2>&1 || true
        fi
    fi
    wait "$APP_PID" 2>/dev/null
    APP_EXIT_STATUS=$?
    APP_PID=""
    local leftover
    leftover=$(pgrep -f "$APP_EXEC" 2>/dev/null | grep -v $$ | wc -l | tr -d ' ')
    [ -n "$leftover" ] || leftover=0
    if [ "$leftover" -gt 0 ]; then
        record FAIL gui.cleanup "process cleanup" "$leftover process(es) still reference the isolated app path"
    else
        record PASS gui.cleanup "process cleanup" "no process still references the isolated app copy"
    fi
}

run_gui_phase() {
    if [ ! -d "$APP_PATH" ]; then
        record BLOCKED gui.bundle "GUI screen" "app bundle missing; run scripts/build-app.sh"
        return 1
    fi
    local manager
    manager=$(launchctl managername 2>/dev/null || true)
    if [ "$manager" != "Aqua" ]; then
        record BLOCKED gui.session "GUI session" "launchctl managername=${manager:-unknown}; run this from a logged-in Aqua Terminal session"
        return 1
    fi
    if ! grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$BUILD_LOG" 2>/dev/null &&
       ! grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$PROJECT_ROOT/$BUILD_SCRIPT_REL" 2>/dev/null; then
        record BLOCKED gui.release "Release build for performance" "cannot confirm a Release build; run scripts/build-app.sh (Release) before --gui"
        return 1
    fi
    if ! have sandbox-exec; then
        record BLOCKED gui.sandbox "GUI isolation" "sandbox-exec missing; refusing to start a process that could read the real user environment"
        return 1
    fi
    if ! have footprint; then
        record BLOCKED gui.footprint-tool "GUI footprint budget" "footprint CLI missing; footprint budget cannot be evaluated"
        return 1
    fi
    local existing
    existing=$(pgrep -f "$APP_PATH/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$APP_PATH/Contents/Info.plist" 2>/dev/null)" 2>/dev/null | head -1)
    if [ -n "$existing" ]; then
        record BLOCKED gui.existing "existing app instance" "pid $existing is already running from dist; quit it before the isolated copy screen (script will not kill or inspect the user's app)"
        return 1
    fi
    record PASS gui.session "GUI session" "Aqua; direct binary execution (no open/Finder/AppleScript/UI automation)"
    prepare_app_copy || return 1
    compile_window_probe || true
    if [ -x "${WINDOW_PROBE:-}" ]; then
        local finder_pid
        finder_pid=$(pgrep -x Finder 2>/dev/null | head -1)
        if [ -n "$finder_pid" ] && probe_windows "$finder_pid"; then
            if [ "$PROBE_PANEL" -ge 1 ]; then
                record PASS gui.window-tool-sanity "window observer sanity" "Finder pid $finder_pid reports total=$PROBE_TOTAL panel=$PROBE_PANEL (metadata enumeration works)"
            else
                record WARN gui.window-tool-sanity "window observer sanity" "Finder window enumeration returned panel=0; panel-hidden evidence may be unreliable"
            fi
        fi
    fi

    record PASS gui.isolation-setup "GUI isolation setup" "env -i; HOME/CFFIXED_USER_HOME/TMPDIR under sandbox; unique bundle id $TEST_BUNDLE_ID; sandbox denies network, real HOME, cfprefsd/securityd/trustd; no real config"
    write_fake_clis
    LAUNCH_T0=$(now_ms)
    launch_app_isolated
    wait_for_launch || return 1
    check_app_type
    say "Warm-up ${WARMUP_SECONDS}s; then ${IDLE_SECONDS}s idle screen..."
    sleep "$WARMUP_SECONDS"
    if ! kill -0 "$APP_PID" 2>/dev/null; then
        wait "$APP_PID" 2>/dev/null
        local rc=$?
        APP_PID=""
        record FAIL gui.app-alive "process stayed resident" "app exited during warm-up (status $rc)"
        return 1
    fi
    start_baseline
    if [ "$SAMPLES_TAKEN" -eq 0 ]; then
        record FAIL gui.app-alive "process stayed resident" "no samples collected"
        return 1
    fi
    summarize_children "$SAMPLES_TAKEN"
    evaluate_gui_metrics
    stop_app_tree
    write_gui_section
    return 0
}

write_gui_section() {
    cat >>"$REPORT_DIR/report.md" <<EOF

## GUI: hidden-panel ${IDLE_SECONDS}-second initial screen

- Isolation: disposable copy (\`$TEST_BUNDLE_ID\`), env -i, HOME/CFFIXED_USER_HOME/TMPDIR in sandbox, sandbox denies network*, real HOME reads/writes, cfprefsd, securityd and trustd. No real app config/credentials were read.
- ${IDLE_SECONDS} s screen starts after ${WARMUP_SECONDS}s warm-up. This is an **initial idle screen**, not a soak or long-run test.
- Work done before the warm-up (cold launch, first draw, LaunchServices/code-signature checks) is **not** included in the idle budget. If a separate cold-start run is available, report its peak as a startup transient, not as the idle screen.
- Root CPU average: ${GUI_CPU_AVG:-see checks}% (budget ${MAX_IDLE_CPU}%); sample average / peak are recorded separately.
- Physical footprint (phys_footprint) max: ${GUI_FOOTPRINT_MAX:-NA} MiB (budget ${MAX_FOOTPRINT_MB} MiB). RSS max: ${GUI_RSS_MAX:-NA} KB (separate diagnostic; not the budget metric).
- Panel-like window max: ${MAX_PANEL_WINDOWS:-NA}; total app windows max: ${MAX_TOTAL_WINDOWS:-NA}. Passive CoreGraphics metadata only, no titles or UI control.
- Children: ${CHILD_UNIQUE:-NA} unique, ${CHILD_PERSISTENT:-NA} persistent; see \`metrics/children.tsv\`.
- Scoped fake CLI invocations: ${FAKE_CLI_INVOCATIONS:-0}.
- Network: sandbox-enforced deny; lsof external sockets ${NET_EXTERNAL_COUNT:-NA}.
- Real-HOME open lines: ${REAL_HOME_OPEN_COUNT:-NA}.

Limitations: the screen is ${IDLE_SECONDS} s only; sandbox denial can change app behavior relative to a normal logged-in run; panel windows are sampled every 5 s, so a very short-lived window could be missed; child processes are sampled once per second, so a sub-second helper could be missed (the fake-CLI log only catches the shimmed CLIs); no screenshot/Dock inspection is performed; menu-bar item presence is inferred from LSUIElement + LaunchServices type, not visually confirmed.
EOF
}

# ---------------------------------------------------------------------------
# Synthetic import
# ---------------------------------------------------------------------------

generate_sessions() {
    # generate_sessions ROOT COUNT ADD_START
    /usr/bin/python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
root, count, add_start = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
base_epoch = 1735689600  # 2025-01-01T00:00:00Z
os.makedirs(root, exist_ok=True)
for index in range(add_start, add_start + count):
    sid = f"synthetic-{index + 1:06d}"
    day = 1 + (index // 200)
    stamp = base_epoch + index * 60
    iso = __import__("datetime").datetime.fromtimestamp(stamp, __import__("datetime").timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
    lines = [
        {"timestamp": iso, "type": "session_meta", "payload": {"session_id": sid, "thread_id": sid, "id": sid, "model_provider": "openai"}},
        {"timestamp": iso, "type": "turn_context", "payload": {"model": "gpt-5.1", "model_provider": "openai"}},
        {"timestamp": iso, "type": "event_msg", "payload": {
            "type": "token_count",
            "info": {
                "model": "gpt-5.1", "provider": "openai",
                "last_token_usage": {"input_tokens": 120 + index % 17, "cached_input_tokens": 40, "output_tokens": 60 + index % 11},
                "total_token_usage": {"input_tokens": 120 + index % 17, "cached_input_tokens": 40, "output_tokens": 60 + index % 11},
            },
            "response_id": f"{sid}-response-1",
        }},
    ]
    # Realistic, parser-irrelevant context lines; keep the fixture non-trivial.
    for turn in range(8):
        lines.append({"timestamp": iso, "type": "event_msg", "payload": {
            "type": "agent_message",
            "message": f"synthetic context line {turn} for {sid} " + ("x" * 180),
        }})
    path = os.path.join(root, str(2025), f"{day:02d}", f"rollout-{sid}.jsonl")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        for line in lines:
            handle.write(json.dumps(line, separators=(",", ":")) + "\n")
    # Stable old mtimes let the incremental run distinguish unchanged files.
    mtime = base_epoch + index
    os.utime(path, (mtime, mtime))
PY
}

fixture_manifest() {
    local root="$1" count="$2" add_start="$3" manifest="$4"
    /usr/bin/python3 - "$root" "$count" "$add_start" "$manifest" <<'PY'
import json, os, sys
root, count, start, manifest = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
files = []
total_bytes = 0
total_lines = 0
for dirpath, _, names in os.walk(root):
    for name in names:
        if name.endswith(".jsonl"):
            path = os.path.join(dirpath, name)
            files.append(path)
            total_bytes += os.path.getsize(path)
            with open(path, "rb") as handle:
                total_lines += sum(1 for _ in handle)
payload = {"sessions": count, "addStart": start, "added": max(0, count - start), "files": len(files), "bytes": total_bytes, "lines": total_lines, "expectedRecords": count}
with open(manifest, "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
print(json.dumps(payload, separators=(",", ":")))
PY
}

build_usage_harness() {
    HARNESS_DIR="$SANDBOX/import-harness"
    mkdir -p "$HARNESS_DIR"
    cat >"$HARNESS_DIR/VerifyImport.swift" <<'SWIFT'
import Foundation

@main
struct VerifyImport {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 3 else {
            fputs("usage: VerifyImport SESSIONS_DIR CACHE_DIR\n", stderr)
            exit(2)
        }
        let fixture = URL(fileURLWithPath: args[1])
        let cache = URL(fileURLWithPath: args[2])
        let store = UsageStore(cacheDirectory: cache)
        do {
            try await store.refresh(locations: [UsageLocation(source: .codex, url: fixture)])
            let summaries = try await store.summaries(since: Date(timeIntervalSince1970: 0))
            let requests = summaries.reduce(0) { $0 + $1.requests }
            print("requests=\(requests) summaries=\(summaries.count)")
        } catch {
            fputs("import error: \(error)\n", stderr)
            exit(1)
        }
    }
}
SWIFT
    local swiftc_bin
    swiftc_bin=$(command -v swiftc 2>/dev/null || true)
    if [ -z "$swiftc_bin" ]; then
        record BLOCKED import.build "UsageCore harness" "swiftc not found"
        return 1
    fi
    local start end rc duration
    start=$(now_ms)
    # Compile the project's actual UsageCore sources plus the disposable async
    # harness as one module. This deliberately does not depend on SwiftPM:
    # this CLT installation's PackageDescription manifest library is broken
    # (undefined PackageDescription.Package initializer), which we report
    # separately for `swift test`/build; the importer engine itself still
    # compiles with swiftc.
    HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp" PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
        "$swiftc_bin" -O -parse-as-library -module-name UsageCore \
        "$PROJECT_ROOT"/Sources/UsageCore/*.swift \
        "$HARNESS_DIR/VerifyImport.swift" \
        -lsqlite3 -o "$HARNESS_DIR/VerifyImport" \
        >"$REPORT_DIR/logs/import-harness-build.log" 2>&1
    rc=$?
    end=$(now_ms)
    duration=$(ms_to_s $((end - start)))
    if [ "$rc" -ne 0 ]; then
        local why
        why=$(grep -m1 -E "error:" "$REPORT_DIR/logs/import-harness-build.log" 2>/dev/null | tr '\t' ' ' | cut -c1-220)
        record FAIL import.build "UsageCore harness" "swiftc compile failed in ${duration}s; ${why:-see logs/import-harness-build.log}"
        return 1
    fi
    HARNESS_BIN="$HARNESS_DIR/VerifyImport"
    if [ ! -x "$HARNESS_BIN" ]; then
        record BLOCKED import.build "UsageCore harness" "built product missing at $HARNESS_BIN"
        return 1
    fi
    record PASS import.build "UsageCore harness" "release (-O) harness compiled directly with swiftc in ${duration}s from Sources/UsageCore; no SwiftPM manifest, no external packages"
    return 0
}

count_usage_rows() {
    local db="$1"
    shift
    if [ -f "$db" ] && have sqlite3; then
        local table count
        for table in "$@"; do
            count=$(sqlite3 "$db" "SELECT COUNT(*) FROM $table;" 2>/dev/null || true)
            if [ -n "$count" ]; then
                echo "$count"
                return 0
            fi
        done
    fi
    echo "NA"
}

run_import_stage() {
    # run_import_stage PHASE FIXTURE ADD_START EXPECTED_NEW
    local phase="$1" fixture="$2" add_start="$3" expected_new="$4"
    local state="$SANDBOX/import/state-$phase"
    local metrics="$REPORT_DIR/metrics/import-$phase.time"
    local stdout_log="$REPORT_DIR/logs/import-$phase.stdout.log"
    local profile start end rc duration requests rows checkpoints maxrss
    mkdir -p "$state"
    profile=$(write_sandbox_profile)
    start=$(now_ms)
    local -a isolated_cmd
    if [ -n "$SELF_CHECK_CMD" ]; then
        isolated_cmd=(
            /usr/bin/time -l -o "$metrics"
            /usr/bin/sandbox-exec -f "$profile"
            env -i HOME="$SANDBOX/home" CFFIXED_USER_HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
                PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                AICOPILOT_VERIFY=1 AICOPILOT_VERIFY_PHASE="$phase"
                AICOPILOT_VERIFY_SESSIONS_DIR="$fixture" AICOPILOT_VERIFY_STATE_DIR="$state"
                AICOPILOT_VERIFY_JSON_OUT="$REPORT_DIR/metrics/import-$phase.json"
                AICOPILOT_VERIFY_HOME="$state"
                /bin/bash -c "$SELF_CHECK_CMD"
        )
    else
        isolated_cmd=(
            /usr/bin/time -l -o "$metrics"
            /usr/bin/sandbox-exec -f "$profile"
            env -i HOME="$SANDBOX/home" CFFIXED_USER_HOME="$SANDBOX/home" TMPDIR="$SANDBOX/tmp"
                PATH="/usr/bin:/bin:/usr/sbin:/sbin" AICOPILOT_VERIFY=1
                "$HARNESS_BIN" "$fixture" "$state"
        )
    fi
    # Close inherited descriptors from the harness/agent before exec. The
    # sandbox already denies writes outside this sandbox, but a leaked fd could
    # still expose the caller's log/network state to the harness.
    run_with_timeout "$IMPORT_TIMEOUT" "$stdout_log" \
        /bin/bash -c '
            exec 0</dev/null
            for ((fd = 3; fd <= 200; fd++)); do
                eval "exec $fd>&-" 2>/dev/null || true
            done
            exec "$@"
        ' _ "${isolated_cmd[@]}"
    rc=$?
    end=$(now_ms)
    duration=$(ms_to_s $((end - start)))
    requests=$(sed -E -n 's/.*requests=([0-9][0-9]*).*/\1/p' "$stdout_log" | tail -1)
    rows=$(count_usage_rows "$state/usage-core.sqlite3" "usage_record_instances" "usage_records")
    checkpoints=$(count_usage_rows "$state/usage-core.sqlite3" "checkpoints")
    maxrss="NA"
    if [ -f "$metrics" ]; then
        maxrss=$(awk '/maximum resident set size/ {printf "%.2f", $1/1048576}' "$metrics")
    fi
    eval "IMPORT_${phase}_DURATION=$duration"
    eval "IMPORT_${phase}_ROWS=$rows"
    eval "IMPORT_${phase}_CHECKPOINTS=$checkpoints"
    eval "IMPORT_${phase}_REQUESTS=${requests:-NA}"
    eval "IMPORT_${phase}_MAXRSS=$maxrss"
    if [ "$rc" -eq 0 ]; then
        record PASS "import.$phase" "import $phase" "exit 0 in ${duration}s; records=$rows checkpoints=$checkpoints harness summaries=${requests:-NA}; max RSS ${maxrss} MiB"
    elif [ "$rc" -eq 124 ]; then
        record FAIL "import.$phase" "import $phase" "timeout after ${IMPORT_TIMEOUT}s"
    else
        record FAIL "import.$phase" "import $phase" "exit $rc in ${duration}s; see logs/import-$phase.stdout.log"
    fi
    if [ "$rows" = "NA" ]; then
        record WARN "import.$phase-counts" "import row counts" "sqlite3/DB unavailable; timing is valid but record counts are unverified"
    elif [ "$phase" = "first" ] && [ "$rows" -ne "$SESSIONS" ]; then
        record FAIL "import.$phase-counts" "import row counts" "records=$rows, expected $SESSIONS"
    elif [ "$phase" = "incremental" ] && [ "$rows" -ne $((SESSIONS + INCREMENTAL)) ]; then
        record FAIL "import.$phase-counts" "import row counts" "records=$rows, expected $((SESSIONS + INCREMENTAL))"
    else
        local expected
        if [ "$phase" = "first" ]; then expected="$SESSIONS"; else expected=$((SESSIONS + INCREMENTAL)); fi
        record PASS "import.$phase-counts" "import row counts" "records=$rows, checkpoints=$checkpoints (expected $expected)"
    fi
}

run_import_phase() {
    if [ ! -f "$PROJECT_ROOT/Package.swift" ] || [ ! -d "$PROJECT_ROOT/Sources/UsageCore" ]; then
        record BLOCKED import.bundle "synthetic import" "UsageCore/Package.swift missing; cannot build the importer harness"
        return 1
    fi
    local fixture="$SANDBOX/import/sessions"
    mkdir -p "$fixture"
    generate_sessions "$fixture" "$SESSIONS" 0
    record PASS import.fixture "synthetic fixture" "$(fixture_manifest "$fixture" "$SESSIONS" 0 "$REPORT_DIR/metrics/fixture-first.json")"
    if [ -z "$SELF_CHECK_CMD" ]; then
        build_usage_harness || return 1
    else
        record PASS import.build "app self-check command" "using --self-check-cmd; app-provided path"
    fi
    run_import_stage first "$fixture" 0 "$SESSIONS"

    generate_sessions "$fixture" "$INCREMENTAL" "$SESSIONS"
    record PASS import.fixture-inc "incremental fixture" "$(fixture_manifest "$fixture" $((SESSIONS + INCREMENTAL)) "$SESSIONS" "$REPORT_DIR/metrics/fixture-incremental.json")"
    run_import_stage incremental "$fixture" "$SESSIONS" "$INCREMENTAL"

    if [ -z "$SELF_CHECK_CMD" ]; then
        record WARN import.app-path "app-level import path" "measured UsageCore engine via a disposable swiftc harness; GUI/app self-check wiring was not exercised (no documented headless import entry point found in this build)"
    fi
    write_import_section
}

write_import_section() {
    local f1 f2
    f1=$(cat "$REPORT_DIR/metrics/fixture-first.json" 2>/dev/null || echo '{}')
    f2=$(cat "$REPORT_DIR/metrics/fixture-incremental.json" 2>/dev/null || echo '{}')
    cat >>"$REPORT_DIR/report.md" <<EOF

## Synthetic ${SESSIONS}-session import (separately timed)

- Fixture: $SESSIONS cold sessions, then $INCREMENTAL additional sessions, Codex-style JSONL. First manifest: $f1. Incremental manifest: $f2.
- Cold import: ${IMPORT_first_DURATION:-NA}s; records=${IMPORT_first_ROWS:-NA}; checkpoints=${IMPORT_first_CHECKPOINTS:-NA}; harness summaries=${IMPORT_first_REQUESTS:-NA}; max RSS ${IMPORT_first_MAXRSS:-NA} MiB.
- Incremental import: ${IMPORT_incremental_DURATION:-NA}s; records=${IMPORT_incremental_ROWS:-NA}; checkpoints=${IMPORT_incremental_CHECKPOINTS:-NA}; harness summaries=${IMPORT_incremental_REQUESTS:-NA}; max RSS ${IMPORT_incremental_MAXRSS:-NA} MiB.
- These are separate wall-clock timings. Cold includes database creation; incremental includes scanning the ${SESSIONS} unchanged files and ${INCREMENTAL} new ones.
- No hard import-duration pass threshold is asserted here; the numbers are the initial budget/diagnostic requested. Row-count assertions are hard.
EOF
}

# ---------------------------------------------------------------------------
# Report + main
# ---------------------------------------------------------------------------

finalize_report() {
    {
        echo ""
        echo "## Check matrix"
        echo ""
        echo "| Status | ID | Check | Detail |"
        echo "|---|---|---|---|"
        awk -F'\t' '{
            d=$4; gsub(/\|/, "\\|", d);
            printf "| %s | %s | %s | %s |\n", $1, $2, $3, d
        }' "$REPORT_DIR/checks.tsv"
        echo ""
        echo "## Scope and limitations"
        echo ""
        echo "- Static evidence: \`swift test\`, the project build script, Info.plist/LSUIElement, arm64 slice, and \`codesign --verify --strict\`."
        echo "- GUI evidence is only a ${IDLE_SECONDS}-second initial idle screen, not a long-run/soak test. It does not prove the absence of leaks that appear later."
        echo "- The GUI process is sandboxed and cannot read the real HOME, preferences, keychain services, or network. Sandbox denial can change app behavior relative to a normal run; this trade-off is intentional."
        echo "- Menu-bar/Dock appearance is checked from LSUIElement + LaunchServices ApplicationType, not from a screenshot. No UI automation is used."
        echo "- Import is measured through UsageCore (the project's importer engine) unless --self-check-cmd supplies an app entry point; the app-level wiring is an explicit gap in the harness path."
        echo "- Keychain isolation relies on the sandbox denying securityd. The app's Keychain service name is fixed in source, so the unique test bundle id does not namespace the keychain item by itself."
        echo "- The companion build script clears FinderInfo from staging and the final app, then retries strict verification. A file provider can still re-stamp metadata after the build; if source strict fails only on that detritus, treat it as metadata, not an invalid signature. The verifier strips it only on the disposable GUI copy and never silently repairs dist."
        echo "- Panel windows are sampled every 5 s; a very short-lived window could be missed. No screenshot or Dock inspection is used."
        echo "- Numbers are specific to this host/macOS/power state."
    } >>"$REPORT_DIR/report.md"
}

print_summary() {
    say ""
    say "Checks: ${N_PASS} PASS, ${N_FAIL} FAIL, ${N_WARN} WARN, ${N_SKIP} SKIP, ${N_BLOCK} BLOCKED"
    if [ "$N_FAIL" -gt 0 ]; then
        say "Status: FAIL"
        SUMMARY_STATUS="FAIL"
    elif [ "$N_BLOCK" -gt 0 ]; then
        say "Status: BLOCKED (required artifacts or an isolated phase are unavailable)"
        SUMMARY_STATUS="BLOCKED"
    elif [ "$N_WARN" -gt 0 ] || [ "$N_SKIP" -gt 0 ]; then
        say "Status: PASS (with WARN/SKIP notes)"
        SUMMARY_STATUS="PASS"
    else
        say "Status: PASS"
        SUMMARY_STATUS="PASS"
    fi
    say "Report: $REPORT_DIR/report.md"
    say "Logs:   $REPORT_DIR/logs"
    say "Sandbox kept for evidence: $SANDBOX"
}

copy_out() {
    [ -n "$OUT_DIR" ] || return 0
    mkdir -p "$OUT_DIR" || {
        record WARN report.out "copy report" "cannot create $OUT_DIR"
        return 1
    }
    if ditto "$REPORT_DIR" "$OUT_DIR" >/dev/null 2>&1; then
        FINAL_OUT="$OUT_DIR"
        say "Copied report to: $FINAL_OUT"
    else
        record WARN report.out "copy report" "ditto to $OUT_DIR failed"
    fi
}

cleanup_sandbox() {
    if [ "$CLEAN_SANDBOX" = 1 ] && [ -n "$FINAL_OUT" ]; then
        rm -rf "$SANDBOX"
        say "Removed temporary sandbox after copying evidence."
    elif [ "$CLEAN_SANDBOX" = 1 ]; then
        say "Sandbox not removed: --cleanup requires --out (evidence kept at $SANDBOX)."
    fi
}

main() {
    parse_args "$@"
    init_colors
    REAL_HOME=$(cd "$HOME" && pwd -P) || REAL_HOME="$HOME"
    init_paths
    trap cleanup EXIT INT TERM
    print_header
    : >"$REPORT_DIR/report.md"
    {
        echo "# QuotaHelm local acceptance"
        echo ""
        echo "- Date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "- Project: \`$PROJECT_ROOT\`"
        echo "- Host: $(uname -m), macOS $(sw_vers -productVersion 2>/dev/null), $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown CPU)"
        echo "- Sandbox: \`$SANDBOX\`"
        local selection="static"
        if [ "$DO_GUI" = 1 ]; then selection="$selection + GUI ${IDLE_SECONDS} s screen"; fi
        if [ "$DO_IMPORT" = 1 ]; then selection="$selection + synthetic ${SESSIONS}-session import"; fi
        echo "- Selection: $selection"
    } >>"$REPORT_DIR/report.md"

    check_environment
    check_package_and_tests
    check_build
    check_bundle
    if [ "$DO_GUI" = 1 ]; then
        if grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$BUILD_LOG" 2>/dev/null ||
           grep -qE -- '-c release|--configuration release|configuration: release|-Ounchecked|-O($|[[:space:]])' "$PROJECT_ROOT/$BUILD_SCRIPT_REL" 2>/dev/null; then
            record PASS build.release-gui "Release app for performance" "Release configuration confirmed from build log/script"
        else
            record WARN build.release-gui "Release app for performance" "performance screen requires an arm64 Release build; confirm records/build-app.log"
        fi
        run_gui_phase || true
    fi
    if [ "$DO_IMPORT" = 1 ]; then
        run_import_phase || true
    fi
    finalize_report
    copy_out || true
    print_summary
    cleanup_sandbox
    case "$SUMMARY_STATUS" in
        FAIL) exit 1 ;;
        BLOCKED) exit 2 ;;
        *) exit 0 ;;
    esac
}

main "$@"
