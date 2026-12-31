#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

INSTALL_TO_APPLICATIONS=false
LAUNCH_AFTER_BUILD=false

for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL_TO_APPLICATIONS=true
            ;;
        --open)
            LAUNCH_AFTER_BUILD=true
            ;;
    esac
done

cd "${PROJECT_DIR}"

echo "==> Building OMLauncherApp (release)..."
swift build -c release --product OMLauncherApp

BIN_PATH="$(swift build -c release --show-bin-path)/OMLauncherApp"
APP_DIR="${PROJECT_DIR}/dist/OM Launcher.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/OMLauncherApp"
chmod +x "${MACOS_DIR}/OMLauncherApp"

echo "==> Generating macOS AppIcon.icns..."
TMP_ICON_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/oml-icon.XXXXXX")"
ICONSET_DIR="${TMP_ICON_ROOT}/AppIcon.iconset"
trap 'rm -rf "${TMP_ICON_ROOT}"' EXIT

"${BIN_PATH}" --export-iconset "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"

cat > "${CONTENTS_DIR}/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>OM Launcher</string>
    <key>CFBundleExecutable</key>
    <string>OMLauncherApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.mongodb.om-launcher</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OM Launcher</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "==> Ad-hoc signing OM Launcher.app for macOS Keychain stability..."
codesign --force --deep --sign - "${APP_DIR}"
touch "${APP_DIR}"

echo "==> Built macOS app bundle at: ${APP_DIR}"

TARGET_APP="${APP_DIR}"
if [[ "${INSTALL_TO_APPLICATIONS}" == "true" ]]; then
    DEST_APP="/Applications/OM Launcher.app"
    echo "==> Installing to ${DEST_APP}..."
    rm -rf "${DEST_APP}"
    ditto "${APP_DIR}" "${DEST_APP}"
    touch "${DEST_APP}"
    TARGET_APP="${DEST_APP}"
    echo "==> Installed standalone app at: ${DEST_APP} (launchable from Spotlight, Finder, or Dock)"
fi

if [[ "${LAUNCH_AFTER_BUILD}" == "true" ]]; then
    echo "==> Launching ${TARGET_APP} via macOS LaunchServices (independent of Terminal)..."
    open "${TARGET_APP}"
fi
