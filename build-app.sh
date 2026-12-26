#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h}"
APP_NAME="TaskbarPreview"
cd "$PROJECT_DIR"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ { id=$2; n++ } END { if (n==1) print id }')
fi
if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]]; then
    echo 'Specify one valid Apple Development certificate using SIGN_IDENTITY.' >&2
    exit 1
fi

swift build --configuration release
STAGE=$(mktemp -d "$PROJECT_DIR/.build/sign.XXXXXXXX")
DEST="$PROJECT_DIR/$APP_NAME.app"
APP_BUNDLE="$STAGE/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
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

codesign --force --sign "$SIGN_IDENTITY" --identifier "com.local.TaskbarPreview" "$APP_BUNDLE"
codesign --verify --strict --deep -R='anchor apple generic' "$APP_BUNDLE"
if [[ -e "$DEST" ]]; then
    mv "$DEST" "$STAGE/previous.app"
fi
if ! mv "$APP_BUNDLE" "$DEST"; then
    if [[ -e "$STAGE/previous.app" ]]; then mv "$STAGE/previous.app" "$DEST"; fi
    exit 1
fi
echo "Built and signed: $DEST"
