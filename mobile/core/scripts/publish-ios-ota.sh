#!/usr/bin/env bash
set -euo pipefail

# Build, Ad Hoc archive/export, and publish Chronicle iOS OTA artifacts over Tailscale HTTPS.
# Run on macOS with Xcode, xcodegen, and Rust iOS targets installed.
#
# Required env / flags:
#   --base-url URL      Publicly trusted HTTPS base URL (e.g. https://<host>.ts.net:9451)
#   --ssh-host HOST     SSH target for rsync upload (unless --no-upload)
#   --team-id ID        Apple Developer Team ID (or set DEVELOPMENT_TEAM env / project.yml)
#   --remote-dir DIR    Remote OTA directory (default: ~/.local/share/chronicle/ios-ota)
#   --notes TEXT        Optional release notes for latest.json and index.html
#   --skip-rust         Skip rebuilding the Rust XCFramework
#   --no-upload         Generate OTA artifacts locally without rsyncing

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$(cd "$CORE_DIR/../ios" && pwd)"
PROJECT_YML="$IOS_DIR/project.yml"

OTA_BASE_URL="${OTA_BASE_URL:-}"
OTA_SSH_HOST="${OTA_SSH_HOST:-}"
OTA_REMOTE_DIR="${OTA_REMOTE_DIR:-.local/share/chronicle/ios-ota}"
OTA_TEAM_ID="${DEVELOPMENT_TEAM:-}"
OTA_NOTES="${OTA_NOTES:-}"
SKIP_RUST=0
NO_UPLOAD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-url) OTA_BASE_URL="$2"; shift 2 ;;
    --ssh-host) OTA_SSH_HOST="$2"; shift 2 ;;
    --team-id) OTA_TEAM_ID="$2"; shift 2 ;;
    --remote-dir) OTA_REMOTE_DIR="$2"; shift 2 ;;
    --notes) OTA_NOTES="$2"; shift 2 ;;
    --skip-rust) SKIP_RUST=1; shift ;;
    --no-upload) NO_UPLOAD=1; shift ;;
    -h|--help)
      sed -n '3,15p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$OTA_BASE_URL" ]]; then
  echo "ERROR: --base-url (or OTA_BASE_URL) is required, e.g. https://<host>.ts.net:9451" >&2
  exit 1
fi
OTA_BASE_URL="${OTA_BASE_URL%/}"

if [[ "$NO_UPLOAD" -eq 0 && -z "$OTA_SSH_HOST" ]]; then
  echo "ERROR: --ssh-host (or OTA_SSH_HOST) is required unless --no-upload is passed" >&2
  exit 1
fi

extract_yml_value() {
  local key="$1"
  awk -F': ' -v k="$key" '$1 ~ "^[[:space:]]*"k"$" { gsub(/"/, "", $2); gsub(/[[:space:]]+$/, "", $2); print $2; exit }' "$PROJECT_YML"
}

VERSION="$(extract_yml_value MARKETING_VERSION)"
BUILD="$(extract_yml_value CURRENT_PROJECT_VERSION)"
TEAM_ID="${OTA_TEAM_ID:-$(extract_yml_value DEVELOPMENT_TEAM)}"
BUNDLE_ID="$(extract_yml_value PRODUCT_BUNDLE_IDENTIFIER)"

if [[ -z "$VERSION" || -z "$BUILD" || -z "$BUNDLE_ID" ]]; then
  echo "ERROR: Could not extract version/bundle metadata from $PROJECT_YML" >&2
  exit 1
fi
if [[ -z "$TEAM_ID" ]]; then
  echo "ERROR: --team-id (or DEVELOPMENT_TEAM env var) is required" >&2
  exit 1
fi

echo "==> Publishing Chronicle iOS OTA: version=$VERSION build=$BUILD bundle=$BUNDLE_ID team=$TEAM_ID"

if [[ "$SKIP_RUST" -eq 0 ]]; then
  "$SCRIPT_DIR/build-ios.sh"
fi

BUILD_ROOT="$IOS_DIR/build/ota"
ARCHIVE_PATH="$BUILD_ROOT/Chronicle.xcarchive"
EXPORT_DIR="$BUILD_ROOT/export"
STAGE_DIR="$BUILD_ROOT/stage"
EXPORT_PLIST="$BUILD_ROOT/ExportOptions.plist"

rm -rf "$BUILD_ROOT"
mkdir -p "$EXPORT_DIR" "$STAGE_DIR"

cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>release-testing</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${TEAM_ID}</string>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>thinning</key>
  <string>&lt;none&gt;</string>
</dict>
</plist>
EOF

cd "$IOS_DIR"

echo "==> Generating Xcode project..."
xcodegen generate

echo "==> Archiving Chronicle (Release)..."
xcodebuild \
  -project Chronicle.xcodeproj \
  -scheme Chronicle \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  -allowProvisioningUpdates \
  "DEVELOPMENT_TEAM=${TEAM_ID}" \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ENABLE_SELF_HOSTED_OTA' \
  archive

echo "==> Exporting Ad Hoc (release-testing) IPA..."
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -exportPath "$EXPORT_DIR" \
  -allowProvisioningUpdates

IPA_SRC="$EXPORT_DIR/Chronicle.ipa"
if [[ ! -f "$IPA_SRC" ]]; then
  echo "ERROR: Expected exported IPA at $IPA_SRC" >&2
  exit 1
fi

IPA_NAME="Chronicle-${VERSION}-${BUILD}.ipa"
cp "$IPA_SRC" "$STAGE_DIR/$IPA_NAME"

IPA_URL="${OTA_BASE_URL}/${IPA_NAME}"
MANIFEST_URL="${OTA_BASE_URL}/manifest.plist?v=${VERSION}-${BUILD}"
PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

cat > "$STAGE_DIR/manifest.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key>
          <string>software-package</string>
          <key>url</key>
          <string>${IPA_URL}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key>
        <string>${BUNDLE_ID}</string>
        <key>bundle-version</key>
        <string>${VERSION}</string>
        <key>kind</key>
        <string>software</string>
        <key>title</key>
        <string>Chronicle</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
EOF

python3 - "$STAGE_DIR" "$VERSION" "$BUILD" "$MANIFEST_URL" "$IPA_URL" "$PUBLISHED_AT" "$OTA_NOTES" <<'PY'
import html
import json
import pathlib
import sys
import urllib.parse

stage_dir = pathlib.Path(sys.argv[1])
version, build, manifest_url, ipa_url, published_at, notes = sys.argv[2:8]

latest = {
    "version": version,
    "build": build,
    "manifest_url": manifest_url,
    "ipa_url": ipa_url,
    "published_at": published_at,
}
if notes:
    latest["notes"] = notes

(stage_dir / "latest.json").write_text(json.dumps(latest, indent=2) + "\n", encoding="utf-8")

itms_url = "itms-services://?action=download-manifest&url=" + urllib.parse.quote(manifest_url, safe="")
notes_html = f'<p class="notes">{html.escape(notes)}</p>' if notes else ""

index_html = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Chronicle iOS {html.escape(version)} ({html.escape(build)})</title>
  <style>
    body {{
      font-family: -apple-system, BlinkMacSystemFont, sans-serif;
      background: #f6f2eb;
      color: #1f1b16;
      margin: 0;
      padding: 32px 20px;
    }}
    .card {{
      max-width: 440px;
      margin: 0 auto;
      background: #fffdf9;
      border-radius: 18px;
      padding: 24px;
      box-shadow: 0 6px 24px rgba(0, 0, 0, 0.08);
    }}
    h1 {{ margin: 0 0 6px; font-size: 24px; }}
    .meta {{ color: #6b6258; font-size: 14px; margin: 0 0 18px; }}
    .notes {{ font-size: 14px; line-height: 1.45; margin: 0 0 18px; }}
    .btn {{
      display: block;
      text-align: center;
      background: #b85c28;
      color: #fff;
      text-decoration: none;
      font-weight: 600;
      padding: 14px 18px;
      border-radius: 999px;
      font-size: 16px;
    }}
    .hint {{ color: #6b6258; font-size: 12px; margin-top: 14px; line-height: 1.4; }}
  </style>
</head>
<body>
  <main class="card">
    <h1>Chronicle for iOS</h1>
    <p class="meta">Version {html.escape(version)} (build {html.escape(build)}) &middot; {html.escape(published_at)}</p>
    {notes_html}
    <a class="btn" href="{html.escape(itms_url, quote=True)}">Install Chronicle {html.escape(version)} ({html.escape(build)})</a>
    <p class="hint">Open this page in Safari on your iPhone while connected to Tailscale. Tap Install, then confirm the iOS prompt.</p>
  </main>
</body>
</html>
"""
(stage_dir / "index.html").write_text(index_html, encoding="utf-8")
PY

echo "==> Staged OTA artifacts in $STAGE_DIR:"
ls -lh "$STAGE_DIR"

if [[ "$NO_UPLOAD" -eq 0 ]]; then
  echo "==> Uploading OTA artifacts to ${OTA_SSH_HOST}:${OTA_REMOTE_DIR}/..."
  ssh "$OTA_SSH_HOST" "mkdir -p '$OTA_REMOTE_DIR'"
  rsync -av --chmod=D755,F644 "$STAGE_DIR/" "${OTA_SSH_HOST}:${OTA_REMOTE_DIR}/"
  echo "==> Published!"
  echo "    Install page: ${OTA_BASE_URL}/"
  echo "    Manifest:     ${MANIFEST_URL}"
  echo "    Latest JSON:  ${OTA_BASE_URL}/latest.json"
fi
