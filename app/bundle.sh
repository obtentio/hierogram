#!/bin/zsh
# Assemble Hierogram.app from the SwiftPM release build.
set -e
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$PWD/../.scratch/clang-cache}"
swift build --disable-sandbox --cache-path ../.scratch/spm-cache -debug-info-format none -c release --product Hierogram
swift build --disable-sandbox --cache-path ../.scratch/spm-cache -debug-info-format none -c release --product hierogram-cutout
BIN=".build/release/Hierogram"
APP="Hierogram.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Hierogram"
cp .build/release/hierogram-cutout "$APP/Contents/MacOS/"
cp -R "QuickActions/Remove Background.workflow" "$APP/Contents/Resources/"
cp -R ".build/release/Hierogram_Hierogram.bundle" "$APP/Contents/Resources/"
# App icon: Icon/AppIcon.icon (Icon Composer format)
xcrun actool Icon/AppIcon.icon --compile "$APP/Contents/Resources" --app-icon AppIcon --platform macosx --minimum-deployment-target 14.0 --output-partial-info-plist ../.scratch/icon-partial.plist >/dev/null
if [ -d "Models" ] && [ -n "$(ls -A Models 2>/dev/null)" ]; then
    mkdir -p "$APP/Contents/Resources/Models"
    cp -R Models/* "$APP/Contents/Resources/Models/"
fi
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Hierogram</string>
    <key>CFBundleDisplayName</key><string>Hierogram</string>
    <key>CFBundleIdentifier</key><string>works.loomco.hierogram</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleExecutable</key><string>Hierogram</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Image</string>
            <key>LSItemContentTypes</key><array><string>public.image</string></array>
            <key>CFBundleTypeRole</key><string>Viewer</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>Hierogram Recipe</string>
            <key>LSItemContentTypes</key><array><string>public.json</string></array>
            <key>CFBundleTypeRole</key><string>Viewer</string>
        </dict>
    </array>
</dict>
</plist>
PLIST
codesign --sign - --force "$APP/Contents/MacOS/hierogram-cutout"
codesign --sign - --force "$APP"
codesign --verify --verbose=1 "$APP" 2>&1 | tail -1
echo "built: $APP"
