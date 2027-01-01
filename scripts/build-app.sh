#!/usr/bin/env bash
set -euo pipefail

# Build, bundle, and ad-hoc sign GithubRunner.app locally.
# No paid Apple Developer account, Developer ID certificate, Team ID,
# Provisioning Profile, or entitlements are required.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

APP_NAME="GithubRunner"
PRODUCT_NAME="GithubRunnerApp"
BUNDLE_ID="com.amintacccp.github-runner"
RAW_VERSION="${1:-1.0.0}"
VERSION="${RAW_VERSION#v}"
BUILD_NUMBER="${2:-${BUILD_NUMBER:-1}}"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"

if [[ -z "${VERSION}" ]]; then
    echo "Error: version must not be empty." >&2
    exit 1
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: scripts/build-app.sh must be run on macOS." >&2
    exit 1
fi

echo "==> Building ${PRODUCT_NAME} (release)..."
swift build -c release --product "${PRODUCT_NAME}"

BIN_DIR="$(swift build -c release --show-bin-path)"
EXECUTABLE_PATH="${BIN_DIR}/${PRODUCT_NAME}"

if [[ ! -f "${EXECUTABLE_PATH}" ]]; then
    echo "Error: built executable not found at ${EXECUTABLE_PATH}" >&2
    exit 1
fi

APP_ICON_SOURCE="${ROOT_DIR}/Resources/AppIcon.icns"

if [[ ! -f "${APP_ICON_SOURCE}" ]]; then
    echo "Error: app icon not found at ${APP_ICON_SOURCE}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${EXECUTABLE_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${APP_ICON_SOURCE}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>GithubRunner runs local macOS CI workflows—such as DMG packaging scripts—that may automate Finder or other macOS apps via AppleScript.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Applying ad-hoc signature (no Apple Developer certificate required)..."
codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

echo ""
echo "Successfully built and ad-hoc signed: ${APP_BUNDLE}"
echo "Launch with:  open ${APP_BUNDLE}"
echo "Install with: cp -R ${APP_BUNDLE} /Applications/"
