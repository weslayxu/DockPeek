#!/bin/zsh
set -euo pipefail

PROJECT_DIR="/Users/weslayxu/.gemini/antigravity/scratch/TaskbarPreview"
APP_NAME="TaskbarPreview"
APP_BUNDLE="${PROJECT_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

cd "$PROJECT_DIR"
swift build --disable-sandbox --configuration release

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp ".build/release/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

cat > "${CONTENTS_DIR}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>TaskbarPreview</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.TaskbarPreview</string>
    <key>CFBundleName</key>
    <string>TaskbarPreview</string>
    <key>CFBundleDisplayName</key>
    <string>TaskbarPreview</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>用于在悬停 Dock 图标时显示应用窗口的实时动态预览。</string>
</dict>
</plist>
EOF

# Use a stable local signing identity to preserve macOS TCC permissions across rebuilds:
#   SIGN_IDENTITY="Your Apple Development Cert SHA-1" ./build-app.sh
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "com.local.TaskbarPreview" "$APP_BUNDLE"
echo "Built and signed ($SIGN_IDENTITY): $APP_BUNDLE"
