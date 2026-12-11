#!/bin/bash
# Assemble ToastMonitor.app from the SwiftPM release build.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Xcode 27's default SwiftPM build engine currently writes the deployment
# target into LC_BUILD_VERSION's SDK field. AppKit interprets that as a legacy
# SDK link and deliberately serves compatibility controls. The native engine
# preserves the SwiftPM deployment target (macOS 13 since Ventura support)
# while correctly recording the Xcode 27 SDK, which enables system Liquid
# Glass on macOS 26/27. Lowering the deployment target does not change that:
# glass adoption follows the recorded SDK, not the minimum OS.
SWIFT_BUILD=(swift build --build-system native)
# These rewrite DWARF (and #filePath, if the compiler honors the flag). They
# do not rewrite the OSO / object-file notes ld embeds when SwiftPM passes -g
# even on -c release; those are stripped just before signing, below.
SWIFT_BUILD+=(-Xswiftc -file-prefix-map -Xswiftc "$ROOT=.")
SWIFT_BUILD+=(-Xswiftc -debug-prefix-map -Xswiftc "$ROOT=.")
SWIFT_BUILD+=(-Xcc -ffile-prefix-map="$ROOT=.")
SWIFT_BUILD+=(-Xcc -fdebug-prefix-map="$ROOT=.")
BUILD_ROOT="${TM_BUILD_PATH:-$ROOT/.build}"
if [[ -n "${TM_BUILD_PATH:-}" ]]; then SWIFT_BUILD+=(--scratch-path "$BUILD_ROOT"); fi
if [[ -n "${TM_CACHE_PATH:-}" ]]; then SWIFT_BUILD+=(--cache-path "$TM_CACHE_PATH"); fi
# TM_ARCHS ("arm64", "arm64 x86_64", ...) overrides the host architecture so
# releases can ship a universal binary. Defaults to the build machine.
# A single multi-arch `swift build` records the deployment target as every
# slice's SDK (the same legacy-link trap as above), so each architecture is
# built on its own and the slices are merged with lipo afterwards.
read -r -a ARCHS <<< "${TM_ARCHS:-}"
if (( ${#ARCHS[@]} > 1 )); then
    BIN="$BUILD_ROOT/universal-release/ToastMonitor"
else
    if (( ${#ARCHS[@]} == 1 )); then SWIFT_BUILD+=(--arch "${ARCHS[0]}"); fi
    BIN="$("${SWIFT_BUILD[@]}" -c release --show-bin-path)/ToastMonitor"
fi
APP="${TM_APP_PATH:-$ROOT/dist/ToastMonitor.app}"
INSTALL_APP="${TM_INSTALL_PATH:-/Applications/ToastMonitor.app}"
SKIP_INSTALL="${TM_SKIP_INSTALL:-0}"

# A release's marketing version is sourced from the tag (v1.0, v1.2.3, ...).
# CI may inject TM_VERSION after checking out an exact tag.  Untagged source
# remains explicitly a development build at 1.0; commit hashes never become a
# user-facing CFBundleShortVersionString.
# Only an exact tag hit (HEAD == vX.Y.Z) or an explicit TM_VERSION is a
# release build. `git describe --abbrev=0` would return the NEAREST REACHABLE
# tag for untagged commits, making dev builds masquerade as the last release
# (and silently disabling update checks via a fake current version).
TAG_VERSION="$(git describe --tags --match 'v[0-9]*' --exact-match 2>/dev/null || true)"
RAW_VERSION="${TM_VERSION:-${TAG_VERSION#v}}"
VERSION="${RAW_VERSION#v}"
if [[ -z "$VERSION" ]]; then VERSION="1.0"; fi
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "error: TM_VERSION/tag must be semantic numeric version (for example 1.0 or 1.2.3): $VERSION" >&2
    exit 1
fi
BUILD_VERSION="${TM_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || true)}"
if [[ -z "$BUILD_VERSION" || ! "$BUILD_VERSION" =~ ^[0-9]+$ || "$BUILD_VERSION" == "0" ]]; then
    BUILD_VERSION="1"
fi
VERSION_SOURCE="${TM_VERSION_SOURCE:-${TAG_VERSION:-development}}"

# The 1.0 fallback above is deliberate, but it is a trap immediately after a
# release: the tag sits on the release commit while HEAD is the "Publish
# update manifest" commit that follows it, so a plain build on main quietly
# installs 1.0 over a 1.9.x install. The in-app updater then sees the
# published release as newer and offers it — one click from replacing the
# build you just made. Never change the version to compensate; just say so.
# Silent in CI, where nothing is installed and the version is irrelevant.
if [[ -z "$TAG_VERSION" && -z "${TM_VERSION:-}" && "${CI:-}" != "true" ]]; then
    NEAREST_TAG="$(git describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null || true)"
    if [[ -n "$NEAREST_TAG" ]]; then
        AHEAD="$(git rev-list --count "$NEAREST_TAG..HEAD" 2>/dev/null || echo '?')"
        # Anything changed since the tag other than the published manifest.
        NON_MANIFEST="$(git diff --name-only "$NEAREST_TAG..HEAD" 2>/dev/null \
            | grep -v '^\(docs/\)\?appcast\.json$' || true)"
        echo "warning: HEAD is $AHEAD commit(s) past $NEAREST_TAG — development build $VERSION" >&2
        if [[ -z "$NON_MANIFEST" ]]; then
            echo "         (HEAD only publishes ${NEAREST_TAG}'s update manifest; the code is ${NEAREST_TAG}'s)" >&2
        fi
        if [[ "$SKIP_INSTALL" != "1" ]]; then
            echo "         Installing this reports $VERSION, below the published ${NEAREST_TAG#v}, so the" >&2
            echo "         in-app updater will offer that release and one click reverts this build." >&2
        fi
        echo "         For a real version: git checkout $NEAREST_TAG && ./scripts/build-app.sh" >&2
        echo "         (or tag this commit, or set TM_VERSION explicitly)" >&2
    fi
fi

echo "== building (if needed) =="
if (( ${#ARCHS[@]} > 1 )); then
    SLICES=()
    for arch in "${ARCHS[@]}"; do
        "${SWIFT_BUILD[@]}" --arch "$arch" -c release
        SLICES+=("$("${SWIFT_BUILD[@]}" --arch "$arch" -c release --show-bin-path)/ToastMonitor")
    done
    mkdir -p "$(dirname "$BIN")"
    lipo -create -output "$BIN" "${SLICES[@]}"
else
    "${SWIFT_BUILD[@]}" -c release
fi

# AppKit serves compatibility (pre-Liquid Glass) controls to any slice linked
# below SDK 26, so check the lowest SDK across slices, not the highest.
SDK_VERSION="$(vtool -show-build "$BIN" | awk '/^[[:space:]]*sdk / { print $2 }' | sort -n | head -1)"
SDK_MAJOR="${SDK_VERSION%%.*}"
if [[ -z "$SDK_VERSION" || ! "$SDK_MAJOR" =~ ^[0-9]+$ || "$SDK_MAJOR" -lt 26 ]]; then
    echo "error: release binary is linked as SDK ${SDK_VERSION:-unknown}; macOS 26+ UI requires SDK 26 or newer" >&2
    exit 1
fi
echo "linked SDK: $SDK_VERSION"

echo "== assembling bundle =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>ToastMonitor</string>
    <key>CFBundleDisplayName</key><string>ToastMonitor</string>
    <key>CFBundleIdentifier</key><string>com.toast.toastmonitor</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleExecutable</key><string>ToastMonitor</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>When you click Connect from Browser, ToastMonitor reads only the active DeepSeek Platform tab's session to query your account balance and billed usage.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <!-- Local networking is permitted for explicitly configured private
             feeds; clients still validate the URL before making a request. -->
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
    <key>NSHumanReadableCopyright</key><string>© 2026 Toast</string>
</dict>
</plist>
PLIST

# Replace only the numeric bundle fields after validating the source above.
echo "version: $VERSION (build $BUILD_VERSION; source $VERSION_SOURCE)"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$APP/Contents/Info.plist"

cp "$BIN" "$APP/Contents/MacOS/ToastMonitor"

echo "== installing supplied icon =="
ICON_SOURCE="${TM_ICON_PATH:-}"
if [[ -z "$ICON_SOURCE" ]]; then
    for candidate in \
        "$ROOT/artifacts/ToastMonitor.icns" \
        "$ROOT/artifacts/ToastMonitor-Icon/ToastMonitor.icns"; do
        if [[ -f "$candidate" ]]; then ICON_SOURCE="$candidate"; break; fi
    done
fi
if [[ -z "$ICON_SOURCE" || ! -f "$ICON_SOURCE" ]]; then
    echo "error: supplied artifacts/ToastMonitor.icns is missing" >&2
    exit 1
fi
cp "$ICON_SOURCE" "$APP/Contents/Resources/AppIcon.icns"
echo "icon: $ICON_SOURCE"

# SwiftPM's release configuration still compiles with -g. ld then writes OSO
# records that name every .swift file and the absolute .build object path.
# -file-prefix-map/-debug-prefix-map remap DWARF but leave those notes alone;
# this project also has no #file/#filePath literals in Sources. strip -S
# drops the OSO notes. It must run before codesign.
echo "== stripping debug symbols =="
xcrun strip -S "$APP/Contents/MacOS/ToastMonitor"

echo "== checking for leaked build paths =="
"$ROOT/scripts/assert-no-build-paths.sh" "$APP" "$ROOT"

echo "== code signing =="
if [[ "${TM_ALLOW_UNSIGNED:-0}" == "1" ]]; then
    # Explicit opt-in for a release shipped with no signing identity. An
    # ad-hoc signature is still applied: arm64 refuses to execute an unsigned
    # Mach-O, and a bundle whose executable carries only the linker's
    # signature fails `codesign -v`. The costs here are real and intended —
    # there is no TeamIdentifier, so the login-keychain items that trust this
    # app's stable Team ID re-prompt after every update, and Gatekeeper
    # requires a right-click Open because the bundle is not notarized.
    echo "signing identity: none (TM_ALLOW_UNSIGNED=1 — ad-hoc signature)"
    codesign --force --options runtime --entitlements "$ROOT/scripts/ToastMonitor.entitlements" --timestamp=none --sign - "$APP"
else
    # A locked login keychain would block codesign on an invisible password
    # sheet. Fail fast with guidance instead; the one-time authorization also
    # unlocks the keychain, so after `scripts/authorize-local-keychain.sh` has
    # been run once, rebuilds stay silent.
    KEYCHAIN="${TM_KEYCHAIN_PATH:-$HOME/Library/Keychains/login.keychain-db}"
    if [[ ! -f "$KEYCHAIN" ]]; then
        echo "error: keychain not found: $KEYCHAIN" >&2
        exit 1
    fi
    if ! security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1; then
        echo "error: keychain is locked: $KEYCHAIN" >&2
        echo "       run ./scripts/authorize-local-keychain.sh once to unlock and authorize rebuilds" >&2
        exit 1
    fi
    # Unlocking a keychain with a password on the command line leaks that secret
    # to process observers. Release tooling must unlock/select the keychain before
    # invoking this script.
    SIGNING_IDENTITY="${TM_SIGNING_IDENTITY:-}"
    if [[ -z "$SIGNING_IDENTITY" ]]; then
        AVAILABLE_IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
        # Prefer a stable Apple Development Team identity. ToastMonitor's three
        # login-keychain items authorize this Team ID, so rebuilt binaries remain
        # trusted even though their CDHash changes. A self-signed identity has no
        # Team ID and falls back to a per-build CDHash, causing one password sheet
        # per credential after every install.
        while IFS= read -r identity_line; do
            if [[ "$identity_line" == *'"Apple Development:'* ]]; then
                SIGNING_IDENTITY="${identity_line#*\"}"
                SIGNING_IDENTITY="${SIGNING_IDENTITY%%\"*}"
                break
            fi
        done <<< "$AVAILABLE_IDENTITIES"
        if [[ -z "$SIGNING_IDENTITY" && "$AVAILABLE_IDENTITIES" == *'"Spotoast Local Dev"'* ]]; then
            SIGNING_IDENTITY="Spotoast Local Dev"
        fi
    fi
    if [[ -z "$SIGNING_IDENTITY" ]]; then
        echo "error: no stable signing identity found; refusing ad-hoc signing" >&2
        echo "       set TM_ALLOW_UNSIGNED=1 to release without an identity" >&2
        echo "       otherwise set TM_SIGNING_IDENTITY to a Developer ID identity" >&2
        exit 1
    fi
    echo "signing identity: $SIGNING_IDENTITY"
    TIMESTAMP_FLAG=(--timestamp)
    if [[ "${TM_CODESIGN_TIMESTAMP:-}" == "none" ]]; then
        TIMESTAMP_FLAG=(--timestamp=none)
    fi
    codesign --force --options runtime --entitlements "$ROOT/scripts/ToastMonitor.entitlements" "${TIMESTAMP_FLAG[@]}" --sign "$SIGNING_IDENTITY" "$APP"
fi

echo "== installing locally =="
if [[ "${CI:-}" == "true" ]]; then
    echo "skipping install (CI environment)"
elif [[ "$SKIP_INSTALL" == "1" ]]; then
    echo "skipping install (TM_SKIP_INSTALL=1)"
else
    TARGET_EXECUTABLE="$INSTALL_APP/Contents/MacOS/ToastMonitor"
    RUNNING_PIDS=()
    while read -r pid command; do
        if [[ "$command" == "$TARGET_EXECUTABLE" ]]; then
            RUNNING_PIDS+=("$pid")
        fi
    done < <(ps -axo pid=,comm=)
    if [[ "${#RUNNING_PIDS[@]}" -gt 0 ]]; then
        echo "ToastMonitor is running; quitting before install"
        kill "${RUNNING_PIDS[@]}" || true
        # SIGTERM returns before the target bundle's process is actually gone.
        for _ in 1 2 3 4 5; do
            STILL_RUNNING=0
            for pid in "${RUNNING_PIDS[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then STILL_RUNNING=1; fi
            done
            [[ "$STILL_RUNNING" == "0" ]] && break
            sleep 1
        done
        if [[ "$STILL_RUNNING" == "1" ]]; then
            echo "ToastMonitor did not quit on SIGTERM; escalating to SIGKILL"
            kill -9 "${RUNNING_PIDS[@]}" 2>/dev/null || true
            for _ in 1 2; do
                STILL_RUNNING=0
                for pid in "${RUNNING_PIDS[@]}"; do
                    if kill -0 "$pid" 2>/dev/null; then STILL_RUNNING=1; fi
                done
                [[ "$STILL_RUNNING" == "0" ]] && break
                sleep 1
            done
            if [[ "$STILL_RUNNING" == "1" ]]; then
                echo "error: running ToastMonitor process did not exit; refusing to remove $INSTALL_APP" >&2
                exit 1
            fi
        fi
    fi
    mkdir -p "$(dirname "$INSTALL_APP")"
    rm -rf "$INSTALL_APP"
    ditto "$APP" "$INSTALL_APP"
    echo "installed: $INSTALL_APP"
    # Always open the new build: a local install is for trying it, and an app
    # that happened to be closed at install time used to stay closed.
    echo "opening ToastMonitor"
    open "$INSTALL_APP"
fi

echo "== done: $APP =="
