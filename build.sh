#!/bin/bash
# 在 macOS（装有 Xcode）上运行：生成未签名的 ElementViewer.ipa
# 用法：bash build.sh
set -euo pipefail
cd "$(dirname "$0")"

command -v xcodegen >/dev/null || { echo "请先安装 XcodeGen：brew install xcodegen"; exit 1; }

rm -rf build
mkdir -p build
xcodegen generate

set +e
xcodebuild \
  -project ElementViewer.xcodeproj \
  -scheme ElementViewer \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  -clonedSourcePackagesDirPath build/SourcePackages \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build 2>&1 | tee build/xcodebuild.log
rc=${PIPESTATUS[0]}
set -e
if [ $rc -ne 0 ]; then
  # 在 GitHub Actions 里把编译错误汇总成一条注释，方便查看
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    msg=$(grep -E "(error|fatal error):" build/xcodebuild.log | grep -v "^Command " | sort -u | head -80 | sed ':a;N;$!ba;s/%/%25/g;s/\r/%0D/g;s/\n/%0A/g')
    echo "::error title=xcodebuild::$msg"
  fi
  exit $rc
fi

APP=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
[ -d "$APP" ] || { echo "没有找到 .app"; exit 1; }

mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qry ElementViewer.ipa Payload)
rm -rf build/Payload

echo "完成：$(pwd)/build/ElementViewer.ipa"
