#!/usr/bin/env bash
set -euo pipefail

# Build, ad-hoc sign, and package GithubRunner.app into a macOS .dmg installer.
# No paid Apple Developer account, Developer ID certificate, Team ID,
# Provisioning Profile, or entitlements are required.
#
# Usage:
#   ./scripts/build-dmg.sh [version] [--skip-app-build] [--checksum]

APP_NAME="GithubRunner"
VERSION="1.0.0"
SKIP_APP_BUILD="false"
WRITE_CHECKSUM="false"

for arg in "$@"; do
    case "${arg}" in
        --skip-app-build)
            SKIP_APP_BUILD="true"
            ;;
        --checksum)
            WRITE_CHECKSUM="true"
            ;;
        -h|--help)
            echo "Usage: $0 [version] [--skip-app-build] [--checksum]"
            exit 0
            ;;
        *)
            VERSION="${arg#v}"
            ;;
    esac
done

if [[ -z "${VERSION}" ]]; then
    echo "Error: version must not be empty." >&2
    exit 1
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: scripts/build-dmg.sh must be run on macOS." >&2
    exit 1
fi

ARCH="$(uname -m)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
DMG_PATH="${DIST_DIR}/${APP_NAME}-${VERSION}-${ARCH}.dmg"

if [[ "${SKIP_APP_BUILD}" != "true" ]] || [[ ! -d "${APP_BUNDLE}" ]]; then
    "${SCRIPT_DIR}/build-app.sh" "${VERSION}"
fi

if [[ ! -d "${APP_BUNDLE}" ]]; then
    echo "Error: expected app bundle not found at ${APP_BUNDLE}" >&2
    exit 1
fi

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-dmg-staging.XXXXXX")"
cleanup() {
    rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

echo "==> Staging DMG contents in ${STAGING_DIR}..."
cp -R "${APP_BUNDLE}" "${STAGING_DIR}/${APP_NAME}.app"
ln -s /Applications "${STAGING_DIR}/Applications"

mkdir -p "${DIST_DIR}"
rm -f "${DMG_PATH}"

echo "==> Creating compressed DMG installer at ${DMG_PATH}..."
hdiutil create \
    -volname "${APP_NAME}" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}"

echo "==> Verifying DMG image..."
hdiutil verify "${DMG_PATH}"

if [[ "${WRITE_CHECKSUM}" = "true" ]]; then
    echo "==> Generating SHA-256 checksum for DMG..."
    (
        cd "${DIST_DIR}"
        shasum -a 256 "$(basename "${DMG_PATH}")" > "$(basename "${DMG_PATH}").sha256"
    )
    echo "SHA-256 checksum written to: ${DMG_PATH}.sha256"
fi

echo ""
echo "Successfully created macOS DMG installer: ${DMG_PATH}"
echo "Open with: open ${DMG_PATH}"
