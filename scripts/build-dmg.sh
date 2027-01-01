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

run_with_retry() {
    local description="$1"
    local cleanup_dmg="$2"
    shift 2

    local -a retry_delays=(2 3 5 8)
    local max_attempts=$(( ${#retry_delays[@]} + 1 ))
    local attempt=1
    local status=0
    local delay=0

    while true; do
        if [[ "${cleanup_dmg}" = "true" ]]; then
            rm -f "${DMG_PATH}"
        fi

        if "$@"; then
            return 0
        else
            status=$?
        fi

        if (( attempt >= max_attempts )); then
            if [[ "${cleanup_dmg}" = "true" ]]; then
                rm -f "${DMG_PATH}"
            fi
            echo "Error: ${description} failed after ${max_attempts} attempts (exit code ${status})." >&2
            return "${status}"
        fi

        delay="${retry_delays[$((attempt - 1))]}"
        echo "Warning: ${description} failed on attempt ${attempt}/${max_attempts} (exit code ${status}); retrying in ${delay}s..." >&2
        sleep "${delay}"
        attempt=$((attempt + 1))
    done
}

mkdir -p "${DIST_DIR}"

echo "==> Creating compressed DMG installer at ${DMG_PATH}..."
run_with_retry "hdiutil create" "true" \
    hdiutil create \
    -volname "${APP_NAME}" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}"

echo "==> Verifying DMG image..."
sleep 1
run_with_retry "hdiutil verify" "false" \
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
