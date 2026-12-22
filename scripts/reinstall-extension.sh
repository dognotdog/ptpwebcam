#!/bin/bash
# Rebuild and install PtpWebcamApp.  Opening the new app triggers the
# OSSystemExtensionRequest upgrade path — the same mechanism used in
# AppStore distribution.  The app also handles PtpCameraAgent via launchd.
#
# Usage: ./scripts/reinstall-extension.sh [--reset] [--restart] [version_number]
#   --reset    Wipe the extensions database (forces re-approval in System Settings)
#   --restart  Skip build; restart the app and the agent, then report whether
#              the extension is running and which build it is. The running
#              extension itself can't be stopped from here (see below).
#   version    Explicit build number (CFBundleVersion); default is one above the
#              highest build already registered or installed. An explicit number
#              must be higher than that: macOS only replaces the extension on a
#              version change, and an older build must not go over a newer one.
#              The dotted marketing version (e.g. 2.0.2) comes from the Xcode
#              project and is never changed.
#
# The extension runs as _cmiodalassistants, so this script can't stop it.
# Only a replacement (installing a higher build) or a reboot ends it. Whether
# it runs, and which build, is read from its heartbeat and instance slots
# (kDarwinExtensionHeartbeatSlot, kDarwinExtensionInstanceSlot) with notifyutil.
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

# The highest build number that is registered or in /Applications (0 if none).
# Terminated entries count too: they stay registered until the next reboot,
# so their numbers must not be reused. Reads `systemextensionsctl list` output
# from SYSEXT_LIST if set (for testing), otherwise runs it.
highest_build_number() {
    local highest
    highest=$(
        {
            if [[ -n "${SYSEXT_LIST:-}" ]]; then
                printf '%s\n' "$SYSEXT_LIST" | ext_build_numbers || true
            else
                systemextensionsctl list 2>&1 | ext_build_numbers || true
            fi
            /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
                "$INSTALL_PATH/$EXT_PLIST_SUBPATH" 2>/dev/null || true
        } | sed -nE '/^[0-9]+$/p' | sort -n | tail -1
    )
    echo $(( 10#${highest:-0} ))
}

next_build_number() {
    echo $(( $(highest_build_number) + 1 ))
}

# Checks an explicit build number: digits only, and higher than every build
# registered or installed. Prints the reason and returns 1 if not.
check_explicit_version() {
    local v="$1" highest
    if [[ ! "$v" =~ ^[0-9]+$ ]]; then
        echo "ERROR: build number '$v' is not a number."
        return 1
    fi
    highest=$(highest_build_number)
    if (( 10#$v <= highest )); then
        echo "ERROR: build $v is not higher than $highest, the highest build registered"
        echo "       or installed. macOS would not replace the running extension, and an"
        echo "       older build must not go over a newer one. Use $((highest + 1)) or"
        echo "       leave the number out."
        return 1
    fi
}

# ── Extension state from its Darwin notify slots ──────────────────────

# Prints "<heartbeat age in s> <build> <start epoch s>" from the extension's
# heartbeat and instance slots; "none" for a part that isn't set. Builds
# before the instance slot existed leave build and start at "none".
ext_slot_state() {
    local hb inst now age=none build=none start=none
    hb=$(notifyutil -g org.ptpwebcam.darwin.extheartbeat 2>/dev/null | awk '{print $2}')
    inst=$(notifyutil -g org.ptpwebcam.darwin.extinstance 2>/dev/null | awk '{print $2}')
    now=$(date +%s)
    if [[ "$hb" =~ ^[0-9]+$ ]] && (( hb > 0 )); then age=$(( now - hb )); fi
    if [[ "$inst" =~ ^[0-9]+$ ]] && (( inst > 0 )); then
        build=$(( inst & 0xFFFFFFFF ))
        start=$(( inst >> 32 ))
    fi
    echo "$age $build $start"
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

# ── Shared helper: wait for the extension's heartbeat ─────────────────

# Waits up to 20 s for a fresh heartbeat (at most 5 s old; it is written every
# 2 s) from build $1. With $2 (epoch seconds), the process must also have
# started at or after that time, i.e. be a new one. Prints the state seen.
wait_for_ext_process() {
    local expected_ver="$1" since="${2:-}"
    local age build start i

    # Asking for the camera list makes macOS start an idle extension.
    if command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -hide_banner -f avfoundation -list_devices true -i "" >/dev/null 2>&1 || true
    fi

    echo -n "    Waiting for a heartbeat from build $expected_ver"
    for i in $(seq 1 20); do
        read -r age build start < <(ext_slot_state)
        if [[ "$age" != none ]] && (( age <= 5 )) && [[ "$build" == "$expected_ver" ]] \
           && { [[ -z "$since" ]] || { [[ "$start" != none ]] && (( start >= since )); }; }; then
            echo ""
            echo "    Extension running: build $build, started $(date -r "$start" +%H:%M:%S), heartbeat ${age} s old."
            return 0
        fi
        echo -n "."
        sleep 1
    done
    echo ""
    echo "    Last seen: heartbeat age ${age} s, build ${build}, start ${start}."
    return 1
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
    echo "=== PTP Webcam Restart (no build) ==="
    # Read version from the app bundle (not systemextensionsctl, which may lag after a reset).
    CURRENT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" \
        "$INSTALL_PATH/$EXT_PLIST_SUBPATH" 2>/dev/null || echo "?")
    echo "    Installed extension build: $CURRENT_VER"

    echo "[1/2] Quitting PTP Webcam and stopping the agent (launchd starts it again)..."
    killall "PTP Webcam" 2>/dev/null || true
    pkill -x PtpWebcamAgent 2>/dev/null || true
    echo "    The extension is not restarted: it runs as _cmiodalassistants and"
    echo "    can't be stopped from here. Only installing a higher build or a"
    echo "    reboot replaces it."
    sleep 1

    echo "[2/2] Reopening the app..."
    open "$INSTALL_PATH"
    sleep 1

    if wait_for_ext_process "$CURRENT_VER"; then
        echo "✅ Extension build $CURRENT_VER is running."
        exit 0
    fi
    read -r AGE BUILD START < <(ext_slot_state)
    if [[ "$AGE" != none ]] && (( AGE <= 5 )); then
        echo "⚠️  An extension is running, but it reports build $BUILD, not the installed $CURRENT_VER."
    else
        echo "❌ The extension is not running (no fresh heartbeat)."
        echo "   If systemextensionsctl shows it 'activated enabled', install again with the"
        echo "   next build number (run this script without --restart), or reboot."
    fi
    show_ext_logs
    exit 1
fi

# ── Normal path: auto-increment version ───────────────────────────────

if [[ -z "$VERSION" ]]; then
    VERSION=$(next_build_number)
else
    check_explicit_version "$VERSION" || exit 1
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
# The running extension is not stopped here (it can't be, see the top of
# this file): sysextd replaces it when the new app is opened.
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
OPENED_AT=$(date +%s)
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
    # The new process must have started after the app was opened.
    if wait_for_ext_process "$VERSION" "$OPENED_AT"; then
        EXT_RUNNING=true
    fi
fi

# ── Status ────────────────────────────────────────────────────────────
echo ""
echo "Extension status:"
systemextensionsctl list 2>&1 | grep "$EXT_BUNDLE_ID" | grep -v terminated || true
echo ""

if $EXT_RUNNING; then
    echo "✅ Extension build $VERSION is running."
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
    echo "❌ Extension build $VERSION is activated but its process did not start."
    echo "   Known causes: launchd refused to start it while the old one was still"
    echo "   shutting down (seen at the 261 install, 21 Dec 2026), or it crashed at"
    echo "   init. The app retries this itself; if it stays down, the known way out"
    echo "   is to install again with the next build number (run this script again"
    echo "   without a number), or to reboot."
    show_ext_logs
fi

echo ""
echo "Verify:"
echo "  ffmpeg -hide_banner -f avfoundation -list_devices true -i \"\""
echo "  log show --last 30s --predicate 'subsystem == \"org.ptpwebcam.PtpWebcamApp.CameraExtension\"' --style compact"
