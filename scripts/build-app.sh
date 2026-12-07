#!/bin/bash
# 建置拾音：swift build → 组成 build/Shiyin.app → 签名（自签证书、ad-hoc，或 Developer ID）。
# 用法：scripts/build-app.sh [--install | --debug]
#   SHIYIN_DEVELOPER_ID=1  用 Developer ID 签（Hardened Runtime、时间戳、entitlements，design §112.2）；找不到身分就失败。
#                          要连到 Apple 的时间戳服务器，平常的本机建置不用开。签名文件夹有 Developer ID 的描述档时嵌进去、加 iCloud 的权限
#   SHIYIN_ICLOUD=1        测 iCloud 同步的版本（design §124.5）：用登录钥匙串的 Apple Development 身分签、嵌这台 Mac 的开发描述档，
#                          iCloud 用 Development 环境。平常的 DEBUG 是 ad-hoc，没有 iCloud
#   --install  先正常退出 ~/Applications/Shiyin.app，再替换安装
#   --debug    建置 DEBUG 版（含验证用控制通道，见 scripts/dev/shiyinctl.swift），不能和 --install 一起用
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BUNDLE_ID="com.weiwei.shiyin"
# 建置暂存和 .app 都不放项目文件夹：桌面有 iCloud 同步，除了会上传几百 MB，
# iCloud 加在文件上的延伸属性也会让 codesign 失败。项目里的 build 是指过去的快捷方式。
# 好几个工作同时建置时用 SHIYIN_SCRATCH 分开（例如 ~/Library/Caches/ShiyinBuild-<分支>），不会结束别人的测试版
SCRATCH="${SHIYIN_SCRATCH:-$HOME/Library/Caches/ShiyinBuild}"
APP="$SCRATCH/app/Shiyin.app"
CONFIG="release"
[ "${1:-}" = "--debug" ] && CONFIG="debug"

# --disable-keychain：下载 whisper.cpp 的 XCFramework 时不要去钥匙串找 GitHub 帐密
swift build -c "$CONFIG" --arch arm64 --disable-keychain --scratch-path "$SCRATCH"
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --disable-keychain --scratch-path "$SCRATCH" --show-bin-path)"

# 重建前先结束从这个路径启动的拾音：不然 LaunchServices 会把重建后的 bundle 当成另一个 app，
# 两个程序共用同一个数据库、同时跑工作。10 秒内没结束（例如卡在结束确认）就强制结束：
# 录音下次打开会自动复原，工作会重新排队。不影响 ~/Applications 里安装的那一份。
if pgrep -f "$APP/Contents/MacOS/Shiyin" >/dev/null; then
  pkill -TERM -f "$APP/Contents/MacOS/Shiyin" || true
  for _ in $(seq 1 20); do pgrep -f "$APP/Contents/MacOS/Shiyin" >/dev/null || break; sleep 0.5; done
  pkill -KILL -f "$APP/Contents/MacOS/Shiyin" || true
fi
rm -rf "$APP"
mkdir -p "$SCRATCH/app"
[ -L "$ROOT/build" ] || { rm -rf "$ROOT/build"; ln -s "$SCRATCH/app" "$ROOT/build"; }
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN_DIR/Shiyin" "$APP/Contents/MacOS/Shiyin"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# 更新网址（design §12、R10.6）：发布时用 SHIYIN_UPDATE_URL=https://…/shiyin-update.json 带入
if [ -n "${SHIYIN_UPDATE_URL:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :ShiyinUpdateURL ${SHIYIN_UPDATE_URL}" "$APP/Contents/Info.plist"
fi
# 匿名使用统计的网址（design §30.6、R40）：SHIYIN_USAGE_URL=https://… 带入；没带就是不送统计的版本
if [ -n "${SHIYIN_USAGE_URL:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :ShiyinUsageURL ${SHIYIN_USAGE_URL}" "$APP/Contents/Info.plist"
fi
# whisper.cpp 是动态 framework（design §6.2）；SwiftPM 的资源 bundle 放 Resources
ditto "$BIN_DIR/whisper.framework" "$APP/Contents/Frameworks/whisper.framework"
# llama.cpp（Qwen3-ASR，design §32.2）也是动态 framework
ditto "$BIN_DIR/llama.framework" "$APP/Contents/Frameworks/llama.framework"
# 简转繁的字表（design §32.5）
ditto Resources/opencc "$APP/Contents/Resources/opencc"
# 会议语言的语言档（design §41.1），Windows 内嵌同一份
cp Resources/languages.json "$APP/Contents/Resources/languages.json"
# 簡體介面的用語表（design §48.2）：執行時轉不查表的中文
mkdir -p "$APP/Contents/Resources/l10n"
cp Resources/l10n/zh-Hans-terms.tsv "$APP/Contents/Resources/l10n/zh-Hans-terms.tsv"
for bundle in "$BIN_DIR"/*.bundle; do ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"; done
chmod -R u+w "$APP"
if [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
# AccentColor（青瓷绿）要编译成 Assets.car，List 选中色等系统组件才会套用（design §9.3）
xcrun actool Resources/Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --accent-color AccentColor \
  --output-partial-info-plist "$SCRATCH/assets-partial.plist" >/dev/null
# 界面翻译（design §16.1）：翻译表编成各语言的 Localizable.strings；
# app 名称、权限说明、文件类型名称的中文放在 Resources/zh-Hans.lproj/InfoPlist.strings（英文写在 Info.plist）
xcrun xcstringstool compile Resources/Localizable.xcstrings --output-directory "$APP/Contents/Resources" >/dev/null
for lproj in Resources/*.lproj; do ditto "$lproj" "$APP/Contents/Resources/$(basename "$lproj")"; done
mkdir -p "$APP/Contents/Resources/en.lproj"
# 第三方授权（design §12.1、R13.1）：原文放一份；另外包成 Credits.html，系统的「关于拾音」窗口会显示。
# Credits.html 放在各语言的 lproj（最上面是赞助链接，R13.3），Resources 底下不能再有一份，不然系统会先拿那份
cp Resources/ThirdPartyLicenses.txt "$APP/Contents/Resources/ThirdPartyLicenses.txt"
# 拾音自己的授权（AGPL-3.0，design §12.1、R13.4）：全文附在 app 里；「关于拾音」第二行写授权、不提供保证、源代码在哪
cp LICENSE "$APP/Contents/Resources/License.txt"
/usr/bin/python3 -c 'import html, sys
text = html.escape(open(sys.argv[1], encoding="utf-8").read())
kofi = "https://ko-fi.com/weiwei_chang"
repo = "https://github.com/juinwei7/Shiyin"
license = {
    "zh-Hant": f"拾音以 <a href=\"{repo}/blob/main/LICENSE\">GNU AGPL-3.0</a> 授权发布，不提供任何保证；<a href=\"{repo}\">源代码在 GitHub</a>。",
    "zh-Hans": f"拾音以 <a href=\"{repo}/blob/main/LICENSE\">GNU AGPL-3.0</a> 授权发布，不提供任何保证；<a href=\"{repo}\">源代码在 GitHub</a>。",
    "en": f"Shiyin is released under the <a href=\"{repo}/blob/main/LICENSE\">GNU AGPL-3.0</a> and comes with no warranty. <a href=\"{repo}\">The source code is on GitHub</a>.",
}
sponsor = {
    "zh-Hans": f"觉得拾音好用的话，可以<a href=\"{kofi}\">请我喝杯咖啡</a>。",
    "en": f"Enjoying Shiyin? <a href=\"{kofi}\">Buy me a coffee</a>.",
}
for lang, line in sponsor.items():
    with open(f"{sys.argv[2]}/{lang}.lproj/Credits.html", "w", encoding="utf-8") as f:
        f.write(f"<!doctype html><html lang=\"{lang}\"><meta charset=\"utf-8\">"
                f"<p style=\"font: 12px -apple-system; text-align: center\">{line}</p>"
                f"<p style=\"font: 11px -apple-system; text-align: center\">{license[lang]}</p>"
                f"<pre style=\"font: 10px Menlo; white-space: pre-wrap\">{text}</pre>")' \
  Resources/ThirdPartyLicenses.txt "$APP/Contents/Resources"

xattr -cr "$APP"
# 签名（design §12、R10.7）：有已信任的自签证书就用它；没有就用 ad-hoc，
# 并把 designated requirement 指定成只看 bundle identifier，让更新后的 app 仍符合同一个要求
SIGN_DIR="$HOME/Library/Application Support/ShiyinSigning"
SIGN_KC="$SIGN_DIR/shiyin-signing.keychain-db"
IDENTITY=""
# Developer ID（design §112.2）：要明說才用（SHIYIN_DEVELOPER_ID=1）。過渡版還是自簽的，換的那一版才打開；
# 身分是「Developer ID Application: …（Team ID）」，Team ID 對才算
TEAM_ID="YBKD3L94QR"
DEVELOPER_ID=""
if [ -f "$SIGN_KC" ] && [ -f "$SIGN_DIR/password" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/password")" "$SIGN_KC" 2>/dev/null || true
  if [ "${SHIYIN_DEVELOPER_ID:-}" = "1" ]; then
    IDENTITY="$(security find-identity -v -p codesigning "$SIGN_KC" 2>/dev/null | awk -v team="($TEAM_ID)" '/Developer ID Application:/ && index($0, team) {print $2; exit}')"
    DEVELOPER_ID="$IDENTITY"
  else
    IDENTITY="$(security find-identity -v -p codesigning "$SIGN_KC" 2>/dev/null | awk '/Shiyin Self-Signed/ {print $2; exit}')"
  fi
fi
if [ "${SHIYIN_DEVELOPER_ID:-}" = "1" ] && [ -z "$DEVELOPER_ID" ]; then
  echo "SHIYIN_DEVELOPER_ID=1，但簽章的鑰匙圈（${SIGN_KC}）裡找不到 Team ${TEAM_ID} 的 Developer ID Application 身分" >&2
  exit 1
fi
# iCloud 同步（design §124.5）：描述檔嵌進 app、entitlements 加 iCloud 的容器、推播。沒有描述檔就不加（那版不能用 iCloud 同步）
ICLOUD_ENV=""
PROFILE=""
DEV_IDENTITY=""
if [ -n "$DEVELOPER_ID" ] && [ -f "$SIGN_DIR/Shiyin_Mac_Developer_ID.provisionprofile" ]; then
  ICLOUD_ENV="Production"
  PROFILE="$SIGN_DIR/Shiyin_Mac_Developer_ID.provisionprofile"
elif [ -n "$DEVELOPER_ID" ]; then
  echo "注意：簽章資料夾沒有 Developer ID 的描述檔，這一版不能用 iCloud 同步" >&2
elif [ "${SHIYIN_ICLOUD:-}" = "1" ]; then
  DEV_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/ {print $2; exit}')"
  [ -n "$DEV_IDENTITY" ] || { echo "SHIYIN_ICLOUD=1，但登入鑰匙圈裡沒有 Apple Development 的簽章身分" >&2; exit 1; }
  [ -f "$SIGN_DIR/Shiyin_Mac_Development.provisionprofile" ] || { echo "SHIYIN_ICLOUD=1，但簽章資料夾沒有 Shiyin_Mac_Development.provisionprofile" >&2; exit 1; }
  ICLOUD_ENV="Development"
  PROFILE="$SIGN_DIR/Shiyin_Mac_Development.provisionprofile"
  IDENTITY=""   # 不用自簽憑證
fi
ENTITLEMENTS="Resources/Shiyin.entitlements"
if [ -n "$ICLOUD_ENV" ]; then
  APS=$([ "$ICLOUD_ENV" = "Production" ] && echo production || echo development)
  ENTITLEMENTS="$SCRATCH/Shiyin-icloud.entitlements"
  cat > "$ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.device.audio-input</key>
	<true/>
	<key>com.apple.application-identifier</key>
	<string>${TEAM_ID}.${BUNDLE_ID}</string>
	<key>com.apple.developer.team-identifier</key>
	<string>${TEAM_ID}</string>
	<key>com.apple.developer.icloud-container-identifiers</key>
	<array><string>iCloud.com.weiwei.shiyin</string></array>
	<key>com.apple.developer.icloud-services</key>
	<array><string>CloudKit</string></array>
	<key>com.apple.developer.icloud-container-environment</key>
	<string>${ICLOUD_ENV}</string>
	<key>com.apple.developer.aps-environment</key>
	<string>${APS}</string>
</dict>
</plist>
PLIST
  cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
  xattr -c "$APP/Contents/embedded.provisionprofile"   # 從網站下載的有隔離屬性，codesign 不接受
else
  rm -f "$APP/Contents/embedded.provisionprofile"
fi
# codesign 只在钥匙串搜索清单里找签名身分（加了 --keychain 也一样，不然会 no identity found），
# 签名期间暂时加进清单，签完或失败都还原
ORIG_KCS=()
if [ -n "$IDENTITY" ]; then
  while IFS= read -r kc; do ORIG_KCS+=("$kc"); done < <(security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"$//')
  restore_keychains() { security list-keychains -d user -s ${ORIG_KCS[@]+"${ORIG_KCS[@]}"}; }
  trap restore_keychains EXIT
  security list-keychains -d user -s "$SIGN_KC" ${ORIG_KCS[@]+"${ORIG_KCS[@]}"}
fi
sign() {
  if [ -n "$DEV_IDENTITY" ]; then
    codesign --force --sign "$DEV_IDENTITY" --timestamp=none "$@"
  elif [ -n "$DEVELOPER_ID" ]; then
    # 公證的條件：Hardened Runtime、Apple 的時間戳
    codesign --force --sign "$DEVELOPER_ID" --keychain "$SIGN_KC" --options runtime --timestamp "$@"
  elif [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --keychain "$SIGN_KC" --timestamp=none "$@"
  else
    codesign --force --sign - "$@"
  fi
}
sign "$APP/Contents/Frameworks/whisper.framework"
sign "$APP/Contents/Frameworks/llama.framework"
if [ -n "$DEV_IDENTITY" ]; then
  sign --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS" "$APP"
  echo "簽章：Apple Development（iCloud 同步用 Development 環境）"
elif [ -n "$DEVELOPER_ID" ]; then
  # entitlements：麥克風（Hardened Runtime 下收音要它），有描述檔時加 iCloud；框架先簽、app 最後簽
  sign --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS" "$APP"
  restore_keychains
  trap - EXIT
  echo "簽章：Developer ID（Team ${TEAM_ID}，Hardened Runtime${ICLOUD_ENV:+，iCloud ${ICLOUD_ENV}}）"
elif [ -n "$IDENTITY" ]; then
  sign --identifier "$BUNDLE_ID" "$APP"
  restore_keychains
  trap - EXIT
  echo "签名：Shiyin Self-Signed"
else
  sign --identifier "$BUNDLE_ID" -r="designated => identifier \"$BUNDLE_ID\"" "$APP"
  echo "签名：ad-hoc（还没有信任的自签证书；执行 scripts/make-signing-cert.sh --trust 后重建，权限才确定能在更新后保留）"
fi
codesign --verify --strict --deep "$APP"
echo "已建置（${CONFIG}）：${APP}（项目里的 build/Shiyin.app 指向这里）"

if [ "${1:-}" = "--install" ]; then
  INSTALL_APP="$HOME/Applications/Shiyin.app"
  INSTALL_EXECUTABLE="$INSTALL_APP/Contents/MacOS/Shiyin"
  if [ -e "$INSTALL_EXECUTABLE" ]; then
    INSTALL_EXECUTABLE="$(realpath "$INSTALL_EXECUTABLE")"
  fi

  # 隔离测试版也叫 Shiyin。用完整路径查实际运行的可执行文件，忽略命令行参数。
  installed_app_pids() {
    ps -axww -o pid=,comm= | SHIYIN_INSTALL_EXECUTABLE="$INSTALL_EXECUTABLE" awk '
      { pid = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "") }
      $0 == ENVIRON["SHIYIN_INSTALL_EXECUTABLE"] { print pid }
    '
  }

  PIDS="$(installed_app_pids)"
  if [ -n "$PIDS" ]; then
    echo "请求退出已安装的拾音（${INSTALL_APP}）…"
    swift - "$INSTALL_EXECUTABLE" "$PIDS" <<'SWIFT'
import AppKit

let target = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
for candidate in CommandLine.arguments[2].split(separator: "\n") {
    guard let pid = pid_t(candidate), let app = NSRunningApplication(processIdentifier: pid),
          app.executableURL?.resolvingSymlinksInPath().path == target.path else { continue }
    _ = app.terminate()
}
SWIFT
    for _ in $(seq 1 60); do
      sleep 0.5
      PIDS="$(installed_app_pids)"
      [ -n "$PIDS" ] || break
    done
    if [ -n "$PIDS" ]; then
      echo "已安装的拾音仍在运行（${INSTALL_APP}），请在录音和工作结束后退出，再试一次。" >&2
      exit 1
    fi
  fi
  mkdir -p "$(dirname "$INSTALL_APP")"
  rm -rf "$INSTALL_APP"
  cp -R "$APP" "$INSTALL_APP"
  echo "已安装：$INSTALL_APP"
fi
