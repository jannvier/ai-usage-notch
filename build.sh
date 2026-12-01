#!/bin/zsh
# NotchIsland.app 만들기
#   ./build.sh          → 빌드 후 /Applications에 설치하고 실행
#   ./build.sh release  → 빌드 후 배포용 build/NotchIsland.zip 만 만들기 (설치 안 함)
set -e
cd "$(dirname "$0")"

APP="NotchIsland"
VERSION="0.1.0"
BUNDLE="build/$APP.app"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

# 1) 애플 실리콘(arm64)용으로 컴파일 (리퀴드 글래스 때문에 macOS 26 이상)
swiftc -parse-as-library -O -target arm64-apple-macos26.0 NotchIsland.swift -o "$BUNDLE/Contents/MacOS/$APP"

# 2) 앱 정보 파일 (LSUIElement = 독 아이콘 없이 백그라운드 앱)
cat > "$BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>Notch Island</string>
  <key>CFBundleIdentifier</key><string>local.demo.notchisland</string>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

# 3) 임시 서명 (애플 실리콘은 서명이 없으면 실행이 안 됨. 애플 공증은 안 된 상태)
codesign --force --deep --sign - "$BUNDLE"

if [[ "$1" == "release" ]]; then
  rm -f "build/$APP.zip"
  ditto -c -k --keepParent "$BUNDLE" "build/$APP.zip"
  echo "배포용 파일: build/$APP.zip"
  exit 0
fi

# 4) 설치하고 실행 (이미 켜져 있으면 끄고 다시)
pkill -x "$APP" 2>/dev/null || true
rm -rf "/Applications/$APP.app"
cp -R "$BUNDLE" /Applications/
open "/Applications/$APP.app"
echo "설치 완료: /Applications/$APP.app"
