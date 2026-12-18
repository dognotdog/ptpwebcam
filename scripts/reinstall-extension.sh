#!/bin/bash
# Rebuild and install PtpWebcamApp.  Opening the new app triggers the
# OSSystemExtensionRequest upgrade path — the same mechanism used in
# AppStore distribution.  The app also handles PtpCameraAgent via launchd.
#
# Usage: ./scripts/reinstall-extension.sh [--reset] [--restart] [version_number]
#   --reset    Wipe the extensions database (forces re-approval in System Settings)
#   --restart  Skip build; just kill the app and reopen it to force extension restart
#   version    Explicit build number (CFBundleVersion); default is one above the
#              highest build already installed. The dotted marketing version
#              (e.g. 2.0.2) comes from the Xcode project and is never changed.
#
# The build goes to build/Debug and is then copied to /Applications, because
# macOS only activates a system extension from an app in /Applications (unless
# SIP is off and developer mode is on). The previous app is kept in build/backup.

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$PROJECT_DIR/PTP Webcam.xcodeproj"
# Bundle ID — used by systemextensionsctl list / activation tracking.
# Apple's sysextd locates the embedded extension by scanning for a wrapper
# directory named "<EXT_BUNDLE_ID>.systemextension" inside the host app's
# Contents/Library/SystemExtensions/, so the Xcode target's PRODUCT_NAME
# also equals this string. The binary inside Contents/MacOS/ follows the
# same convention, hence EXT_BIN tracks too.
EXT_BUNDLE_ID="org.ptpwebcam.PtpWebcamApp.CameraExtension"
EXT_PRODUCT_NAME="$EXT_BUNDLE_ID"
EXT_BIN="$EXT_BUNDLE_ID"
INSTALL_PATH="/Applications/PTP Webcam.app"
BUILT_APP="$PROJECT_DIR/build/Debug/PTP Webcam.app"
STAGING_DIR="$PROJECT_DIR/build/staging"
BACKUP_DIR="$PROJECT_DIR/build/backup"
EXT_PLIST_SUBPATH="Contents/Library/SystemExtensions/$EXT_PRODUCT_NAME.systemextension/Contents/Info.plist"
TEAM_ID="ZYF8X9Z6M2"

RESET=false
RESTART_ONLY=false
VERSION=""

for arg in "$@"; do
    case "$arg" in
        --reset)   RESET=true ;;
        --restart) RESTART_ONLY=true ;;
        *)         VERSION="$arg" ;;
    esac
done

# ── Version helpers ───────────────────────────────────────────────────

# Reads `systemextensionsctl list` lines on stdin and prints the build number
# of each entry for our extension: "... <bundle id> (2.0.2/259) ..." → 259.
ext_build_numbers() {
    sed -nE "s|.*[[:space:]]$EXT_BUNDLE_ID \([^()/]+/([0-9]+)\).*|\1|p"
}

# One above the highest build number that is registered or in /Applications.
# Terminated entries count too: they stay registered until the next reboot,
# so their numbers must not be reused.
next_build_number() {
    local highest
    highest=$(
        {
            systemextensionsctl list 2>&1 | ext_build_numbers || true
            /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
                "$INSTALL_PATH/$EXT_PLIST_SUBPATH" 2>/dev/null || true
        } | sed -nE '/^[0-9]+$/p' | sort -n | tail -1
    )
    echo $(( 10#${highest:-0} + 1 ))
}

# ── Install helper: back up the installed app, put the new build in place ─

# Deletes nothing: the old app moves to build/backup, and a failed attempt
# leaves its copy in build/staging.
install_built_app() {
    local stamp staged backup=""
    stamp=$(date +%Y%m%d-%H%M%S)-$$
    staged="$STAGING_DIR/PTP Webcam $stamp.app"
    # Copy first, so a failed copy leaves the installed app alone.
    mkdir -p "$STAGING_DIR" "$BACKUP_DIR" || return 1
    ditto "$BUILT_APP" "$staged" || return 1
    if [[ -e "$INSTALL_PATH" ]]; then
        backup="$BACKUP_DIR/PTP Webcam $stamp.app"
        mv "$INSTALL_PATH" "$backup" || return 1
        echo "    Previous app backed up to: $backup"
    fi
    if ! mv "$staged" "$INSTALL_PATH"; then
        if [[ -n "$backup" ]]; then
            mv "$backup" "$INSTALL_PATH" && echo "    Install failed; previous app restored."
        fi
        return 1
    fi
}

# ── Shared helper: trigger CMIO enumeration + wait for process ────────

wait_for_ext_process() {
    local expected_ver="$1"
    # Start streaming extension logs BEFORE triggering launch, so we don't miss
    # the "extension started" line that fires immediately on startup.
    local log_file
    log_file=$(mktemp /tmp/ptpwebcam-ext-log.XXXXXX)
    /usr/bin/log stream \
        --predicate 'subsystem == "org.ptpwebcam.PtpWebcamApp.CameraExtension"' \
        --style compact > "$log_file" 2>&1 &
    local log_pid=$!
    sleep 0.5   # let log stream attach before we trigger launch

    # Also check if it already logged (quick restart may have fired before we attached).
    if /usr/bin/log show --last 5s \
            --predicate 'subsystem == "org.ptpwebcam.PtpWebcamApp.CameraExtension"' \
            --style compact 2>/dev/null | grep -q "PtpWebcam extension started build=$expected_ver"; then
        echo "    (already running — found in recent log history)"
        kill "$log_pid" 2>/dev/null; wait "$log_pid" 2>/dev/null
        /usr/bin/log show --last 5s \
            --predicate 'subsystem == "org.ptpwebcam.PtpWebcamApp.CameraExtension"' \
            --style compact 2>/dev/null | grep "PtpWebcam extension" | head -6
        rm -f "$log_file"
        return 0
    fi

    # Trigger CMIO device enumeration — this makes macOS launch the extension.
    echo "    Triggering CMIO device scan (starts extension process)..."
    ffmpeg -hide_banner -f avfoundation -list_devices true -i "" 2>/dev/null | \
        grep -E "ptpwebcam|PTP|Webcam|NIKON|Canon|Sony" || true

    echo -n "    Waiting for 'extension started build=$expected_ver' in log"
    local found=false
    for i in $(seq 1 20); do
        if grep -q "PtpWebcam extension started build=$expected_ver" "$log_file" 2>/dev/null; then
            found=true
            break
        fi
        echo -n "."
        sleep 1
    done
    echo ""

    kill "$log_pid" 2>/dev/null
    wait "$log_pid" 2>/dev/null

    if $found; then
        grep "PtpWebcam extension\|IOKit:\|Added device" "$log_file" | head -8
        rm -f "$log_file"
        return 0
    else
        echo "    No startup log seen for build=$expected_ver.  Raw output:"
        grep "PtpWebcam" "$log_file" | head -10
        rm -f "$log_file"
        return 1
    fi
}

show_ext_logs() {
    echo ""
    echo "=== Recent extension logs (last 30s) ==="
    log show --last 30s \
        --predicate 'subsystem == "org.ptpwebcam.PtpWebcamApp.CameraExtension"' \
        --style compact 2>/dev/null | tail -30 || true
    echo ""
    echo "=== Sandbox/crash hints ==="
    log show --last 60s \
        --predicate 'process == "sandboxd" OR (eventMessage CONTAINS "org.ptpwebcam")' \
        --style compact 2>/dev/null | tail -20 || true
}

# ── --restart path: skip build, just restart app + extension ─────────

if $RESTART_ONLY; then
    echo "=== PTP Webcam Extension Restart (no build) ==="
    # Read version from the app bundle (not systemextensionsctl, which may lag after a reset).
    CURRENT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
        "$INSTALL_PATH/Contents/Library/SystemExtensions/$EXT_PRODUCT_NAME.systemextension/Contents/Info.plist" \
        2>/dev/null || echo "?")
    echo "    App bundle version: $CURRENT_VER"

    echo "[1/2] Stopping PTP Webcam and extension..."
    killall "PTP Webcam" 2>/dev/null || true
    # Also kill the extension process if it's running — CMIO will restart it
    pkill -f "$EXT_BIN" 2>/dev/null || true
    sleep 1

    echo "[2/2] Reopening app (triggers extension re-launch)..."
    open "$INSTALL_PATH"
    sleep 1

    if wait_for_ext_process "$CURRENT_VER"; then
        EXT_PID=$(pgrep -f "$EXT_BIN" 2>/dev/null | head -1 || echo "?")
        echo "✅ Extension v$CURRENT_VER started and logged (PID ${EXT_PID:-?})."
    else
        echo "❌ Extension did not log startup — likely crashed or not launched."
        show_ext_logs
    fi
    exit 0
fi

# ── Normal path: auto-increment version ───────────────────────────────

if [[ -z "$VERSION" ]]; then
    VERSION=$(next_build_number)
fi

echo "=== PTP Webcam Extension Reinstall ==="
echo "    Project:  $PROJECT_DIR"
echo "    Version:  $VERSION"

# ── 1. Optional reset ─────────────────────────────────────────────────
TERMINATED_COUNT=$(systemextensionsctl list 2>&1 | grep "$EXT_BUNDLE_ID" | grep -c "terminated waiting to uninstall" || true)

if $RESET; then
    echo "[1/5] Resetting system extensions database (will require re-approval)..."
    sudo -n systemextensionsctl reset 2>&1 || { echo "    (sudo needed — run: sudo systemextensionsctl reset)"; }
elif [[ "$TERMINATED_COUNT" -gt 4 ]]; then
    # Never reset automatically: it wipes every app's system extensions, not just ours.
    echo "[1/5] ⚠️  $TERMINATED_COUNT terminated entries found. Reboot to clear them."
    echo "      (Last resort: --reset, which removes all apps' system extensions and needs re-approval.)"
else
    echo "[1/5] $TERMINATED_COUNT terminated entries — no reset needed."
fi

# ── 2. Stop the running app (so it can be replaced) ───────────
echo "[2/5] Stopping PTP Webcam..."
killall "PTP Webcam" 2>/dev/null || true
killall PtpWebcamAgent 2>/dev/null || true
# Legacy names from before the v68 rename — kill so they don't conflict with
# the freshly-built bundles when we open the new one below.
killall PtpWebcamApp    2>/dev/null || true
killall PtpCameraAgent  2>/dev/null || true
# Remove the legacy bundle so /Applications doesn't accumulate two copies
# of the same app under the old + new name. Safe because we just killed it.
rm -rf "/Applications/PtpWebcamApp.app" 2>/dev/null || true
pkill -f "$EXT_BIN" 2>/dev/null || true
sleep 0.3

# ── 3. Build ──────────────────────────────────────────────────────────
echo "[3/5] Building (CURRENT_PROJECT_VERSION=$VERSION)..."
BUILD_OK=true
BUILD_OUTPUT=$(xcodebuild \
    -project "$PROJECT" \
    -target PtpWebcamApp \
    -configuration Debug \
    build \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CURRENT_PROJECT_VERSION="$VERSION" \
    DEPLOYMENT_LOCATION=NO \
    SYMROOT="$PROJECT_DIR/build" \
    2>&1) || BUILD_OK=false

if $BUILD_OK; then
    echo "    Build succeeded."
else
    # Show the errors, or the end of the log if no line is marked as one.
    echo "$BUILD_OUTPUT" | grep -E 'error:' || echo "$BUILD_OUTPUT" | tail -30
    echo "ERROR: Build failed. Nothing was installed."
    echo "       PTP Webcam was stopped in step 2. To reopen the installed version:"
    echo "       open \"$INSTALL_PATH\""
    exit 1
fi

# Verify the built extension has the expected version before installing it
BUILT_EXT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
    "$BUILT_APP/$EXT_PLIST_SUBPATH" 2>/dev/null || echo "?")
echo "    Extension bundle version in app: $BUILT_EXT_VER"
if [[ "$BUILT_EXT_VER" != "$VERSION" ]]; then
    echo "ERROR: $BUILT_APP has build $BUILT_EXT_VER, expected $VERSION. Not installing."
    exit 1
fi

# Sanity-check: ensure the built binary has our expected startup string
INIT_VER=$(strings "$BUILT_APP/Contents/Library/SystemExtensions/$EXT_PRODUCT_NAME.systemextension/Contents/MacOS/$EXT_PRODUCT_NAME" 2>/dev/null | grep "PtpWebcam extension started" | head -1 || echo "(not found)")
echo "    Binary reports: $INIT_VER"

# ── 4. Install + open app — triggers OSSystemExtensionRequest upgrade ──
echo "[4/5] Installing to $INSTALL_PATH and opening it (triggers extension upgrade + agent restart)..."
install_built_app || { echo "ERROR: Could not install to $INSTALL_PATH."; exit 1; }
open "$INSTALL_PATH"

# Wait for the extension to appear activated at the expected version
echo -n "    Waiting for systemextensionsctl to show v$VERSION activated"
EXT_ACTIVATED=false
for i in $(seq 1 25); do
    ACTIVE_VER=$(systemextensionsctl list 2>&1 \
        | grep "activated enabled" \
        | ext_build_numbers | sort -n | tail -1 || true)
    if [[ "$ACTIVE_VER" == "$VERSION" ]]; then
        EXT_ACTIVATED=true
        break
    fi
    echo -n "."
    sleep 1
done
echo ""

# ── 5. Trigger CMIO + verify the extension PROCESS is running ─────────
echo "[5/5] Verifying extension started (watching logs)..."
EXT_RUNNING=false

if $EXT_ACTIVATED; then
    if wait_for_ext_process "$VERSION"; then
        EXT_RUNNING=true
    fi
fi

# ── Status ────────────────────────────────────────────────────────────
echo ""
echo "Extension status:"
systemextensionsctl list 2>&1 | grep "$EXT_BUNDLE_ID" | grep -v terminated || true
echo ""

if $EXT_RUNNING; then
    EXT_PID=$(pgrep -f "$EXT_BIN" 2>/dev/null | head -1 || echo "?")
    echo "✅ Extension v$VERSION started and logged (PID ${EXT_PID:-?})."
elif ! $EXT_ACTIVATED; then
    STATUS=$(systemextensionsctl list 2>&1 | grep "$EXT_BUNDLE_ID" | grep -v terminated || true)
    STILL_TERMINATED=$(systemextensionsctl list 2>&1 | grep "$EXT_BUNDLE_ID" | grep -c "terminated waiting to uninstall" || true)
    if echo "$STATUS" | grep -q "waiting for user"; then
        echo ">>> Extension needs approval:"
        echo ">>>   System Settings → Privacy & Security → scroll to Security → Allow"
        echo ">>>   (the app shows an alert guiding you there)"
    elif [[ "$STILL_TERMINATED" -gt 0 ]]; then
        echo "⚠️  $STILL_TERMINATED terminated entries remain. Run with --reset:"
        echo "   bash scripts/reinstall-extension.sh --reset"
    else
        echo "⚠️  systemextensionsctl did not show v$VERSION activated after 25s."
    fi
else
    echo "❌ Extension v$VERSION is activated but process did not start."
    echo "   This usually means the extension crashed at init (sandbox violation, bad entitlements, etc.)."
    show_ext_logs
fi

echo ""
echo "Verify:"
echo "  ffmpeg -hide_banner -f avfoundation -list_devices true -i \"\""
echo "  log show --last 30s --predicate 'subsystem == \"org.ptpwebcam.PtpWebcamApp.CameraExtension\"' --style compact"
