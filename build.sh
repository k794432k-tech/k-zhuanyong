#!/bin/bash
# 在 macOS（装有 Xcode）上运行：生成未签名的 ElementViewer.ipa
# 用法：bash build.sh
set -euo pipefail
cd "$(dirname "$0")"

command -v xcodegen >/dev/null || { echo "请先安装 XcodeGen：brew install xcodegen"; exit 1; }

rm -rf build
xcodegen generate

xcodebuild \
  -project ElementViewer.xcodeproj \
  -scheme ElementViewer \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
[ -d "$APP" ] || { echo "没有找到 .app"; exit 1; }

mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qry ElementViewer.ipa Payload)
rm -rf build/Payload

echo "完成：$(pwd)/build/ElementViewer.ipa"
