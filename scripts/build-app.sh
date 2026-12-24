#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
app="$PWD/dist/XmediaHub.app"
identity=${XMEDIAHUB_SIGN_IDENTITY:-}
previous=""
if [[ -f "$app/Contents/MacOS/XMediaHub" ]]; then
  previous=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p' || true)
fi
if [[ -z "$identity" ]]; then
  # An ad hoc designated requirement is bound to the current binary's hash.
  # Prefer a local development identity, without storing certificate information.
  identities=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2}')
  if [[ "$identities" == *$'\n'* ]]; then
    echo '找到多个开发签名。请用 XMEDIAHUB_SIGN_IDENTITY 指定证书。' >&2
    exit 1
  fi
  identity=${identities:--}
  if [[ "$identity" == "-" && -n "$previous" ]]; then
    echo '找不到可沿用的开发签名，已保留原应用。请检查钥匙串或指定 XMEDIAHUB_SIGN_IDENTITY。' >&2
    exit 1
  fi
fi
if [[ "$identity" == "-" ]]; then
  echo '使用临时签名，更新应用后 macOS 可能再次询问网络宗卷权限。' >&2
fi
swift build -c release
destination="$app"
mkdir -p "$PWD/dist"
staging=$(mktemp -d "$PWD/dist/.build-app.XXXXXXXX")
cleanup_app_staging() {
  # If interrupted between the two renames, put the verified previous app back.
  if [[ -e "$staging/previous.app" && ! -e "$destination" ]]; then
    mv "$staging/previous.app" "$destination" || { echo "旧版本保留在 $staging" >&2; return 1; }
  fi
  rm -rf -- "$staging"
}
trap cleanup_app_staging EXIT
app="$staging/XmediaHub.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/XMediaHub "$app/Contents/MacOS/XMediaHub"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.xmediahub.mac</string>
<key>CFBundleName</key><string>XmediaHub</string>
<key>CFBundleDisplayName</key><string>XmediaHub</string>
<key>CFBundleExecutable</key><string>XMediaHub</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.0.0</string>
<key>CFBundleVersion</key><string>4</string>
<key>XmediaHubReleaseStage</key><string>Demo · Agent Workspace</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>连接您配置的局域网素材与 AI 服务。</string>
<key>NSNetworkVolumesUsageDescription</key><string>只读访问您选择的 NAS 素材，并播放已生成的预览。</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
mkdir -p .build/AppIcon.iconset
swift scripts/make-icon.swift .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
# No private runtime configuration or credentials are included in the app.
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
if [[ -n "$previous" && -z "${XMEDIAHUB_SIGN_IDENTITY:-}" ]]; then
  codesign --verify --strict -R="$previous" "$app" || {
    echo '新签名与当前应用不匹配，已保留原应用。需要切换签名时请显式指定 XMEDIAHUB_SIGN_IDENTITY。' >&2
    exit 1
  }
fi
if [[ -e "$destination" ]]; then
  mv "$destination" "$staging/previous.app"
fi
mv "$app" "$destination"
echo "$destination"
