#!/bin/bash
# Sign an update manifest (appcast.json) with the release Ed25519 private key.
#
# Usage:
#   ./scripts/sign-update-manifest.sh <version> <arm64.zip> <universal.zip> [output]
#   ./scripts/sign-update-manifest.sh <version> <artifact.zip> [download_url] [output]
#
# The download URL defaults to the tag-pinned GitHub release asset name so a
# freshly uploaded release just works:
#   https://github.com/Toast1zz/ToastMonitor/releases/download/v<version>/<basename>
#
# The first form writes an architecture-aware manifest. It keeps the
# universal artifact in the legacy `download_url` fields so older clients can
# bootstrap; newer clients select the signed `artifacts` entry for their
# running architecture. The second form remains supported for old/single-
# artifact releases.
#
# Output defaults to appcast.json in the repository root; pass an explicit
# fourth argument in the architecture-aware form (e.g. dist/release/appcast.json)
# or fourth argument after a custom URL in the legacy form.
# The private key lives at ~/.config/toastmonitor/update-key.pem (0600, never
# committed). It travels to the signer as an argv argument — never via an
# environment variable, which `ps e` would expose to same-uid observers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:?usage: sign-update-manifest.sh <version> <artifact.zip> [download_url] [output]}"
ARCHIVE="${2:?missing artifact zip}"
KEY="$HOME/.config/toastmonitor/update-key.pem"
[[ -f "$KEY" ]] || { echo "update key not found: $KEY" >&2; exit 1; }
KEY_MODE="$(stat -f '%Lp' "$KEY")"
[[ "$KEY_MODE" == "600" ]] || { echo "update key must have 0600 permissions (got $KEY_MODE): $KEY" >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "invalid version: $VERSION" >&2; exit 1; }
[[ -f "$ARCHIVE" ]] || { echo "artifact not found: $ARCHIVE" >&2; exit 1; }

EXPLICIT_OUT="${4:-}"
UNIVERSAL_ARCHIVE=""
if [[ -n "${3:-}" && -f "$3" ]]; then
    UNIVERSAL_ARCHIVE="$3"
    OUT="${EXPLICIT_OUT:-appcast.json}"
    ARM64_URL="https://github.com/Toast1zz/ToastMonitor/releases/download/v$VERSION/$(basename "$ARCHIVE")"
    UNIVERSAL_URL="https://github.com/Toast1zz/ToastMonitor/releases/download/v$VERSION/$(basename "$UNIVERSAL_ARCHIVE")"
    LEGACY_ARCHIVE="$UNIVERSAL_ARCHIVE"
    LEGACY_URL="$UNIVERSAL_URL"
    [[ "$ARM64_URL" != *'"'* && "$ARM64_URL" != *'\'* ]] || { echo "arm64 download URL contains illegal JSON characters" >&2; exit 1; }
else
    OUT="${EXPLICIT_OUT:-appcast.json}"
    if [[ -n "${3:-}" ]]; then
        LEGACY_URL="$3"
    else
    # Fixed per-release URL: `/releases/latest/...` depends on GitHub's latest
    # resolution, which can lag a freshly published release. A tag-pinned URL
    # is stable forever and still redirects to the object store over HTTPS.
    # Note the leading "v": git tags are v1.2.2 while VERSION is 1.2.2.
    #
        LEGACY_URL="https://github.com/Toast1zz/ToastMonitor/releases/download/v$VERSION/$(basename "$ARCHIVE")"
    fi
    LEGACY_ARCHIVE="$ARCHIVE"
fi
[[ "$LEGACY_URL" == https://* ]] || { echo "download URL must be HTTPS" >&2; exit 1; }
[[ "$LEGACY_URL" != *'"'* && "$LEGACY_URL" != *'\'* ]] || { echo "download URL contains illegal JSON characters" >&2; exit 1; }

ARCH_CHECK_DIR="$(mktemp -d)"
INPUT="$(mktemp -t tm-sign-input.XXXXXX)"
trap 'rm -rf "$ARCH_CHECK_DIR" "$INPUT"' EXIT

verify_archive_archs() {
    local zip="$1"
    local label="$2"
    shift 2
    local unpack="$ARCH_CHECK_DIR/$label"
    mkdir -p "$unpack"
    ditto -x -k "$zip" "$unpack"
    local bin="$unpack/ToastMonitor.app/Contents/MacOS/ToastMonitor"
    [[ -f "$bin" ]] || { echo "error: $zip missing ToastMonitor.app binary" >&2; exit 1; }
    local archs
    archs="$(lipo -archs "$bin")"
    for req in "$@"; do
        [[ " $archs " == *" $req "* ]] || {
            echo "error: $zip ($archs) missing required architecture $req" >&2
            exit 1
        }
    done
}

verify_archive_archs "$ARCHIVE" "primary" arm64
if [[ -n "$UNIVERSAL_ARCHIVE" ]]; then
    verify_archive_archs "$UNIVERSAL_ARCHIVE" "universal" arm64 x86_64
fi

SHA256="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
if [[ -n "$UNIVERSAL_ARCHIVE" ]]; then
    [[ -f "$UNIVERSAL_ARCHIVE" ]] || { echo "universal artifact not found: $UNIVERSAL_ARCHIVE" >&2; exit 1; }
    UNIVERSAL_SHA256="$(shasum -a 256 "$UNIVERSAL_ARCHIVE" | awk '{print $1}')"
fi
echo "version:    $VERSION"
echo "artifact:   $ARCHIVE"
echo "sha256:     $SHA256"
echo "download:   $LEGACY_URL"
if [[ -n "$UNIVERSAL_ARCHIVE" ]]; then
    echo "universal:  $UNIVERSAL_ARCHIVE"
    echo "sha256:     $UNIVERSAL_SHA256"
fi
echo "output:     $OUT"

# payload JSON -> base64 -> Ed25519 signature over the base64 text.
# The payload's hex sha256 keeps the app-side hex parser simple.
if [[ -n "$UNIVERSAL_ARCHIVE" ]]; then
    # Keep the legacy fields pointed at universal so v1.5.2-and-earlier
    # clients can cross the bootstrap boundary on both CPU families.
    PAYLOAD=$(python3 -c 'import json, sys; print(json.dumps({
        "version": sys.argv[1],
        "download_url": sys.argv[2],
        "sha256": sys.argv[3],
        "artifacts": {
            "arm64": {"download_url": sys.argv[4], "sha256": sys.argv[5]},
            "x86_64": {"download_url": sys.argv[6], "sha256": sys.argv[7]},
        }
    }, separators=(",", ":")))' "$VERSION" "$LEGACY_URL" "$UNIVERSAL_SHA256" "$ARM64_URL" "$SHA256" "$UNIVERSAL_URL" "$UNIVERSAL_SHA256")
else
    PAYLOAD=$(python3 -c 'import json, sys; print(json.dumps({
        "version": sys.argv[1],
        "download_url": sys.argv[2],
        "sha256": sys.argv[3],
    }, separators=(",", ":")))' "$VERSION" "$LEGACY_URL" "$SHA256")
fi
B64=$(printf '%s' "$PAYLOAD" | base64 | tr -d '\n')

# Scratch 0600 input file created alongside ARCH_CHECK_DIR above.
chmod 600 "$INPUT"
printf '%s' "$B64" > "$INPUT"

# Fail loudly on signing errors (missing swift, invalid key): the empty
# SIGN guard below would otherwise publish an appcast the app rejects.
SIGN="$(swift -e '
import CryptoKit
import Foundation
extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(byte)
            i = j
        }
        self.init(bytes)
    }
}
let keyPath = CommandLine.arguments[1]
let inputPath = CommandLine.arguments[2]
let hex = try! String(contentsOfFile: keyPath, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let rawKey = Data(hex: hex) else {
    fputs("error: update key is not valid hex\n", stderr)
    exit(3)
}
let key = try! Curve25519.Signing.PrivateKey(rawRepresentation: rawKey)
let expectedPubHex = "4381a84e55358fe6a10dbd58be54a10e7b16b7f7d9b2c290e42ea6c5125b1d70"
guard let expectedPub = Data(hex: expectedPubHex),
      key.publicKey.rawRepresentation == expectedPub else {
    fputs("error: update key public representation does not match UpdateManager.publicKey\n", stderr)
    exit(4)
}
let payload = try! String(contentsOfFile: inputPath, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
// Loop-back: verify the signature with the derived public key so a broken
// key or signing path can never emit an appcast the app would reject.
let signature = try key.signature(for: Data(payload.utf8))
guard key.publicKey.isValidSignature(signature, for: Data(payload.utf8)) else {
    exit(2)
}
print(signature.base64EncodedString())
' "$KEY" "$INPUT")"
[[ -n "$SIGN" ]] || { echo "signing failed (swift missing or key invalid)" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
printf '{"payload":"%s","signature":"%s"}\n' "$B64" "$SIGN" > "$OUT"
echo "== $OUT written =="
if [[ -z "$EXPLICIT_OUT" && "$OUT" == "appcast.json" ]]; then
    cp "$OUT" "docs/appcast.json"
    echo "== docs/appcast.json synced =="
fi
python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); print("payload bytes:", len(d["payload"]), "| signature bytes:", len(d["signature"]))' "$OUT"
