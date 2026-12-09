#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="DiskGuard"
BUNDLE_ID="com.tomdimino.diskguard"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
MODULE_CACHE="${ROOT_DIR}/.build/module-cache"
ICONSET_DIR="${ROOT_DIR}/.build/AppIcon.iconset"
SIGN_IDENTITY="${DISKGUARD_SIGN_IDENTITY:--}"

mkdir -p "${MODULE_CACHE}"

echo "Building ${APP_NAME} (release)..."
cd "${ROOT_DIR}"
CLANG_MODULE_CACHE_PATH="${MODULE_CACHE}" \
SWIFTPM_MODULECACHE_OVERRIDE="${MODULE_CACHE}" \
TMPDIR="/tmp" \
  swift build -c release \
  --disable-sandbox \
  --cache-path "${ROOT_DIR}/.build/pm-cache" \
  --config-path "${ROOT_DIR}/.build/pm-config" \
  --security-path "${ROOT_DIR}/.build/pm-sec"

BIN_PATH="${ROOT_DIR}/.build/release/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: release binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}" "${ICONSET_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

echo "Generating AppIcon.icns..."
swift -module-cache-path "${MODULE_CACHE}" "${ROOT_DIR}/scripts/generate-icon.swift" "${RESOURCES_DIR}/AppIcon.icns"

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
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
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>DiskGuard inspects download metadata (WhereFroms) to identify the origin of large (>100 MB) writes.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>DiskGuard inspects file sizes on Desktop to identify the destination of large (>100 MB) writes.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>DiskGuard inspects file sizes in Documents to identify the destination of large (>100 MB) writes.</string>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
EOF

echo "Signing ${APP_BUNDLE} with identity '${SIGN_IDENTITY}'..."
codesign --force --sign "${SIGN_IDENTITY}" "${MACOS_DIR}/${APP_NAME}"
codesign --force --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"

echo "Built: ${APP_BUNDLE}"
echo "Launch with: open \"${APP_BUNDLE}\""
