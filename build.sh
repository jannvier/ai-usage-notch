#!/bin/zsh
# NotchIsland.app 만들기
#   ./build.sh          → 빌드 후 /Applications에 설치하고 실행
#   ./build.sh release  → 빌드 후 배포용 build/NotchIsland.zip 만 만들기 (설치 안 함)
set -e
cd "$(dirname "$0")"

APP="NotchIsland"
VERSION="0.5.8"
BUNDLE="build/$APP.app"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

# 1) 애플 실리콘(arm64)용으로 컴파일 (리퀴드 글래스 때문에 macOS 26 이상)
clang -c -O2 -fobjc-arc -fobjc-arc-exceptions -target arm64-apple-macos26.0 SafeBridge.m -o build/SafeBridge.o
swiftc -parse-as-library -O -target arm64-apple-macos26.0 -import-objc-header SafeBridge.h NotchIsland.swift build/SafeBridge.o -o "$BUNDLE/Contents/MacOS/$APP"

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
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>NSAppleEventsUsageDescription</key><string>Chrome에서 재생 중인 YouTube Music 곡 정보를 보여주고 재생 버튼을 누르기 위해 필요해요.</string>
  <key>NSDesktopFolderUsageDescription</key><string>켜 둔 Obsidian 카드에 노트 연결 그림을 그리려고 보관함의 노트 파일을 읽어요.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>켜 둔 Obsidian 카드에 노트 연결 그림을 그리려고 보관함의 노트 파일을 읽어요.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>근처 아이폰·아이패드·헤드폰의 배터리 남은 양을 노치에 보여주기 위해 필요해요.</string>
</dict>
</plist>
EOF

# 앱 아이콘: design/AppIcon.icon (애플 Icon Composer 형식)을 컴파일
#  → macOS 26이 회색 틀에 가두지 않고, 리퀴드 글래스 효과를 직접 입혀줌
#  Xcode가 없으면 예전 방식(.icns)으로 대체
if xcrun --find actool >/dev/null 2>&1; then
  # actool은 상대 경로를 아이콘 폴더 기준으로 해석해서 절대 경로로 넘김
  xcrun actool "$PWD/design/AppIcon.icon" --compile "$PWD/$BUNDLE/Contents/Resources" --platform macosx \
    --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$PWD/build/icon-partial.plist" >/dev/null
else
  cp design/AppIcon.icns "$BUNDLE/Contents/Resources/AppIcon.icns"
fi

# 노치 알림 훅 스크립트 (Claude Code · Codex · Antigravity 훅이 이 파일을 부름)
cp hooks/notch-hook.sh "$BUNDLE/Contents/Resources/notch-hook.sh"
chmod +x "$BUNDLE/Contents/Resources/notch-hook.sh"

# 3) 임시 서명 (애플 실리콘은 서명이 없으면 실행이 안 됨. 애플 공증은 안 된 상태)
#    -r: "번들 ID가 같으면 같은 앱"이라는 조건을 붙인다. 이게 없으면 맥이 파일 지문(cdhash)으로 앱을 알아봐서
#        새로 빌드·업데이트할 때마다 블루투스 같은 허용을 다시 묻는다 (실험으로 확인)
codesign --force --deep --sign - -r="designated => identifier \"local.demo.notchisland\"" "$BUNDLE"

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
