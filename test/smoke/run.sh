#!/usr/bin/env bash
#
# Check the plugin against a real Zotero release:
#   1. download that Zotero (Linux) and unpack its source (omni.ja)
#   2. run the offline suite, with sql-harness using THAT Zotero's DB schema
#   3. start Zotero in a throwaway profile with the plugin plus a test-only
#      companion (test/smoke/plugin) that presses Accel+O, searches, hits
#      Enter, writes a report and quits
#
#   test/smoke/run.sh [ZOTERO_VERSION]        default: latest release
#
# Env:
#   ZOTERO_BIN   use an installed Zotero instead of downloading one, e.g.
#                /Applications/Zotero.app/Contents/MacOS/zotero (macOS)
#   ZQS_CACHE    where downloads and results go (default: $RUNNER_TEMP or $TMPDIR)
#
# Results: $ZQS_CACHE/report.md (summary), $ZQS_CACHE/smoke.json, $ZQS_CACHE/zotero.log
# Zotero's unpacked source: $ZQS_CACHE/zotero-<version>/source
# Exit status is non-zero if anything failed.

set -euo pipefail
cd "$(dirname "$0")/../.."
REPO="$PWD"

CACHE="${ZQS_CACHE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/zqs-zotero}"
mkdir -p "$CACHE"
REPORT="$CACHE/report.md"
SMOKE_JSON="$CACHE/smoke.json"
LOG="$CACHE/zotero.log"
rm -f "$REPORT" "$SMOKE_JSON" "$LOG"

die() { echo "smoke: $*" >&2; exit 2; }

# Unzip that tolerates omni.ja's non-standard layout (unzip exits 1-2 on it
# even when every file was extracted).
unjar() { unzip -qo "$@" || [[ $? -le 2 ]]; }

# ---- 1. get Zotero ---------------------------------------------------------
if [[ -n "${ZOTERO_BIN:-}" ]]; then
	BIN="$ZOTERO_BIN"
	[[ -x "$BIN" ]] || die "ZOTERO_BIN is not executable: $BIN"
	APPDIR="$(cd "$(dirname "$BIN")/.." && pwd)"
	OMNI="$(find "$APPDIR" -path '*/app/omni.ja' | head -1)"
	VERSION="${1:-$(sed -n 's/^Version=//p' "$(dirname "$OMNI")/application.ini" 2>/dev/null | head -1)}"
	VERSION="${VERSION:-installed}"
else
	[[ "$(uname -s)" == Linux ]] || die "downloading Zotero is Linux-only; set ZOTERO_BIN to an installed Zotero"
	case "$(uname -m)" in
		x86_64) PLATFORM=linux-x86_64 ;;
		aarch64|arm64) PLATFORM=linux-arm64 ;;
		*) die "unsupported architecture $(uname -m)" ;;
	esac
	VERSION="${1:-$(curl -fsSL 'https://www.zotero.org/download/client/version?channel=release' \
		| sed -n "s/.*\"${PLATFORM}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p")}"
	[[ -n "$VERSION" ]] || die "could not determine the latest Zotero version"
	DIR="$CACHE/zotero-$VERSION"
	if [[ ! -x "$DIR/app/zotero" ]]; then
		echo "Downloading Zotero $VERSION ($PLATFORM)"
		mkdir -p "$DIR/app"
		curl -fsSL "https://download.zotero.org/client/release/${VERSION}/Zotero-${VERSION}_${PLATFORM}.tar.xz" \
			| tar -xJ -C "$DIR/app" --strip-components=1
	fi
	BIN="$DIR/app/zotero"
	OMNI="$DIR/app/app/omni.ja"
fi
[[ -f "$OMNI" ]] || die "Zotero's omni.ja not found"

SRC="$CACHE/zotero-$VERSION/source"
if [[ ! -f "$SRC/resource/schema/userdata.sql" ]]; then
	echo "Unpacking Zotero $VERSION source to $SRC"
	mkdir -p "$SRC"
	unjar "$OMNI" -d "$SRC"
fi
echo "Zotero $VERSION: $BIN"

# ---- 2. offline suite against this Zotero's schema --------------------------
offline_ok=1
offline_out="$(ZOTERO_OMNI="$SRC" test/run.sh 2>&1)" || offline_ok=0
echo "$offline_out"

# ---- 3. live smoke test inside Zotero ---------------------------------------
# build.sh also regenerates updates.json, which belongs to the release
# (its hash must match the published .xpi). Never leave it changed.
cp updates.json "$CACHE/updates.json.orig"
trap 'cp "$CACHE/updates.json.orig" "$REPO/updates.json"' EXIT
./build.sh >/dev/null
cp "$CACHE/updates.json.orig" updates.json
XPI="$(ls build/*.xpi | head -1)"

PROFILE="$(mktemp -d "$CACHE/profile.XXXXXX")"
mkdir -p "$PROFILE/extensions" "$PROFILE/data"
cp "$XPI" "$PROFILE/extensions/quick-switcher@zotero-search.app.xpi"
(cd test/smoke/plugin && zip -q -r -X "$PROFILE/extensions/zqs-smoke@zotero-search.app.xpi" .)
cat > "$PROFILE/user.js" <<EOF
user_pref("extensions.autoDisableScopes", 0);
user_pref("extensions.enabledScopes", 15);
user_pref("extensions.update.enabled", false);
user_pref("app.update.enabled", false);
user_pref("app.update.auto", false);
user_pref("extensions.zotero.dataDir", "$PROFILE/data");
user_pref("extensions.zotero.useDataDir", true);
user_pref("extensions.zotero.firstRun2", false);
user_pref("extensions.zotero.firstRunGuidance", false);
user_pref("extensions.zotero.sync.autoSync", false);
user_pref("extensions.zotero.automaticScraperUpdates", false);
user_pref("extensions.zotero.httpServer.enabled", false);
EOF

RUN=("$BIN" -profile "$PROFILE" -datadir "$PROFILE/data" -no-remote -ZoteroDebugText)
if [[ "$(uname -s)" == Linux && -z "${DISPLAY:-}" ]]; then
	command -v xvfb-run >/dev/null || die "no DISPLAY and xvfb-run is not installed"
	RUN=(xvfb-run -a "${RUN[@]}")
fi

echo "Starting Zotero with the plugin (log: $LOG)"
ZQS_SMOKE_OUT="$SMOKE_JSON" "${RUN[@]}" >"$LOG" 2>&1 &
pid=$!
for _ in $(seq 1 240); do
	kill -0 "$pid" 2>/dev/null || break
	sleep 1
done
if kill -0 "$pid" 2>/dev/null; then
	echo "Zotero still running after 240 s; killing it"
	pkill -P "$pid" 2>/dev/null || true
	kill "$pid" 2>/dev/null || true
fi
wait "$pid" 2>/dev/null || true
rm -rf "$PROFILE"

# ---- report -------------------------------------------------------------------
smoke_ok=0
{
	echo "### Quick Switcher vs Zotero $VERSION"
	echo
	echo "**Offline suite** (sql-harness against Zotero $VERSION's schema): $([[ $offline_ok == 1 ]] && echo passed || echo FAILED)"
	echo
	echo '```'
	echo "$offline_out" | grep -E 'passed|FAIL|WARN|ERROR|SKIP' | head -40
	echo '```'
	echo
	if [[ -s "$SMOKE_JSON" ]]; then
		if node -e 'process.exit(JSON.parse(require("fs").readFileSync(process.argv[1])).passed ? 0 : 1)' "$SMOKE_JSON"; then
			smoke_ok=1
		fi
		echo "**Live test inside Zotero $VERSION**: $([[ $smoke_ok == 1 ]] && echo passed || echo FAILED)"
		echo
		node -e '
			const r = JSON.parse(require("fs").readFileSync(process.argv[1]));
			for (const s of r.steps) {
				const d = s.detail ? ` — ${s.detail.replace(/\s+/g, " ").slice(0, 300)}` : "";
				console.log(`- ${s.ok ? "✅" : "❌"} ${s.name}${d}`);
			}' "$SMOKE_JSON"
	else
		echo "**Live test inside Zotero $VERSION**: FAILED — no report was written (Zotero did not start, or the plugins never loaded)."
		echo
		echo '<details><summary>Last 60 lines of the Zotero log</summary>'
		echo
		echo '```'
		tail -60 "$LOG"
		echo '```'
		echo '</details>'
	fi
} >"$REPORT"

echo
cat "$REPORT"
[[ $offline_ok == 1 && $smoke_ok == 1 ]]
