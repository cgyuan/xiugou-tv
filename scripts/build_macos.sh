#!/usr/bin/env bash
# 修狗TV - macOS Release 打包脚本（对应 scripts/build_windows.ps1）
#
# 产物（dist/ 下）：
#   xiugou-tv-macos-<arch>-v<version>.dmg        拖拽安装镜像（默认）
#   xiugou-tv-macos-<arch>-v<version>.zip        便携压缩包（默认）
#
# 打包内容 = Runner.app + 内嵌 companion/dist + 内嵌精简 JRE，目标机器无需装 Java：
#   xiugou_tv.app/Contents/Resources/xiugou-runtime/companion/dist/companion-service.jar
#   xiugou_tv.app/Contents/Resources/xiugou-runtime/companion/dist/lib-unidbg/*.jar
#   xiugou_tv.app/Contents/Resources/xiugou-runtime/runtime/jre/bin/java
# 为什么不是 Contents/MacOS：Xcode 的 CodeSign 阶段会把该目录下每个文件当嵌套代码，
# 遇到 jar 直接失败（见 scripts/sync_macos_bundle.sh 注释）。
#
# 用法：
#   ./scripts/build_macos.sh                       # ad-hoc 签名（本机/内测可用）
#   ./scripts/build_macos.sh --identity "Developer ID Application: NAME (TEAMID)"
#   ./scripts/build_macos.sh --skip-jre            # 复用已有 runtime/jre
#   ./scripts/build_macos.sh --force-jre           # 强制重建 runtime/jre
#   ./scripts/build_macos.sh --no-dmg --no-zip     # 只出 .app
#   ./scripts/build_macos.sh --smoke               # 打包后启动 app 验证 companion 能起来
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_ROOT"

VERSION="$(sed -n 's/^version:[[:space:]]*//p' pubspec.yaml | head -1 | cut -d+ -f1)"
ARCH="$(uname -m)"
APP_NAME="xiugou_tv"
APP="$PROJECT_ROOT/build/macos/Build/Products/Release/${APP_NAME}.app"
DIST_DIR="$PROJECT_ROOT/dist"
JRE_DIR="$PROJECT_ROOT/runtime/jre"
JRE_ENTITLEMENTS="$PROJECT_ROOT/macos/jre-runtime.entitlements"
APP_ENTITLEMENTS="$PROJECT_ROOT/macos/Runner/Release.entitlements"

IDENTITY="-"
SKIP_JRE=0
FORCE_JRE=0
REBUILD_COMPANION=0
MAKE_DMG=1
MAKE_ZIP=1
SMOKE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --identity) IDENTITY="${2:?--identity 需要值}"; shift 2 ;;
    --skip-jre) SKIP_JRE=1; shift ;;
    --force-jre) FORCE_JRE=1; shift ;;
    --rebuild-companion) REBUILD_COMPANION=1; shift ;;
    --no-dmg) MAKE_DMG=0; shift ;;
    --no-zip) MAKE_ZIP=0; shift ;;
    --smoke) SMOKE=1; shift ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "未知参数: $1（--help 看用法）" >&2; exit 2 ;;
  esac
done

step() { printf '\n\033[36m[%s]\033[0m %s\n' "$1" "$2"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m    ! %s\033[0m\n' "$*"; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 1. 工具链
step 1/8 "检查工具链"
command -v flutter >/dev/null || die "找不到 flutter"
command -v xcodebuild >/dev/null || die "找不到 xcodebuild（先装 Xcode 命令行工具）"
info "flutter: $(flutter --version 2>/dev/null | head -1)"
info "版本号: $VERSION  架构: $ARCH"

# 内嵌 JRE 必须与 companion-service.jar 的 class 版本匹配：jar 用哪个 JDK 编，
# JRE 就用同一个 JDK 裁。两者都在这里解析，后面共用。
# 下限必须是 21：CompanionProcessManager.minimumJavaMajorVersion 对探测到的
# JRE 做了 >= 21 的闸门，用 JDK 17 裁出来的 JRE 会被运行期直接判为「未找到」，
# 产物在用户机器上就退化成「需要内置的 Java 运行环境，但没有找到」。
JDK_HOME=""
if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/jlink" ]; then
  JDK_HOME="$JAVA_HOME"
elif /usr/libexec/java_home -v 21+ >/dev/null 2>&1; then
  JDK_HOME="$(/usr/libexec/java_home -v 21+)"
fi
[ -n "$JDK_HOME" ] && [ -x "$JDK_HOME/bin/jlink" ] \
  || die "找不到带 jlink 的 JDK 21+（装 JDK 21 或设 JAVA_HOME）"
JDK_MAJOR="$("$JDK_HOME/bin/java" -version 2>&1 | sed -n 's/.*version "\([0-9]*\).*/\1/p' | head -1)"
[ "${JDK_MAJOR:-0}" -ge 21 ] \
  || die "JDK 版本过低（${JDK_MAJOR:-unknown}）：内嵌 JRE 必须 >= 21，否则运行期会判定为缺失"
info "JDK: $JDK_HOME"
"$JDK_HOME/bin/java" -version 2>&1 | sed 's/^/    /'

# ------------------------------------------------------------ 2. Companion
step 2/8 "构建 companion-service.jar"
JAR="$PROJECT_ROOT/companion/dist/companion-service.jar"
if [ "$REBUILD_COMPANION" -eq 1 ] || [ ! -f "$JAR" ]; then
  JAVA_HOME="$JDK_HOME" "$PROJECT_ROOT/companion/build.sh"
else
  info "复用已有 ${JAR}（--rebuild-companion 可强制重建）"
fi
[ -s "$JAR" ] || die "companion-service.jar 缺失或为空"
# 依赖必须与主 jar 同级：AndroidBridge 找 BouncyCastle，GuardPayloadProvisioner 找 lib-unidbg
[ -n "$(ls -A "$PROJECT_ROOT/companion/dist"/*.jar 2>/dev/null | grep -v 'companion-service.jar' || true)" ] \
  || die "companion/dist 缺少运行时依赖（bcprov）"
[ -n "$(ls -A "$PROJECT_ROOT/companion/dist/lib-unidbg" 2>/dev/null || true)" ] \
  || die "companion/dist/lib-unidbg 为空：加固站源会静默退回 SpiderNull"

# ------------------------------------------------------------------ 3. JRE
step 3/8 "裁剪内嵌 JRE（jlink）"
JRE_JAVA="$JRE_DIR/bin/java"
if [ "$SKIP_JRE" -eq 1 ] && [ -x "$JRE_JAVA" ]; then
  info "跳过（--skip-jre），复用 $JRE_DIR"
else
  if [ "$FORCE_JRE" -eq 0 ] && [ -x "$JRE_JAVA" ]; then
    info "已有 ${JRE_DIR}，复用（--force-jre 可强制重建）"
  else
    # 模块清单与 scripts/create_minimal_jre.ps1 保持一致，逐项都有失败先例：
    #   jdk.crypto.ec  → ECDHE 握手，缺了所有 https 站点空响应
    #   jdk.charsets   → GBK 页面解码
    #   java.management→ unidbg AbstractEmulator <clinit> 用 ManagementFactory
    #   jdk.zipfs      → dex2jar 走 zip filesystem 写产物，缺了就退回壳 jar（Guard 站全空）
    MODULES="java.base,java.desktop,java.logging,java.management,java.naming,java.net.http,java.sql,java.xml,jdk.crypto.ec,jdk.charsets,jdk.httpserver,jdk.unsupported,jdk.zipfs"
    COMPRESS="--compress=2"
    if "$JDK_HOME/bin/jlink" --help 2>/dev/null | grep -q -- '--compress=zip'; then
      COMPRESS="--compress=zip-6"   # JDK 21+ 的新写法，--compress=2 已废弃
    fi
    rm -rf "$JRE_DIR"
    mkdir -p "$(dirname "$JRE_DIR")"
    "$JDK_HOME/bin/jlink" --no-header-files --no-man-pages "$COMPRESS" --strip-debug \
      --add-modules "$MODULES" --output "$JRE_DIR"
    info "jlink 完成：$(du -sh "$JRE_DIR" | cut -f1)"
  fi
fi
[ -x "$JRE_JAVA" ] || die "内嵌 JRE 不可执行: $JRE_JAVA"
# 架构必须与 app 一致，否则只在 Rosetta 下「看起来」能跑
JRE_ARCH="$(file -b "$JRE_JAVA" | grep -oE 'x86_64|arm64|i386' | head -1)"
info "内嵌 java 架构: ${JRE_ARCH:-unknown}（主机 ${ARCH}）"

# ------------------------------------------------------------ 4. Flutter
step 4/8 "flutter build macos --release"
flutter build macos --release

# ------------------------------------------------------- 5. 同步运行时
step 5/8 "把 companion/dist 与 JRE 同步进 bundle"
[ -d "$APP" ] || die "构建产物不存在: $APP"
BUNDLE_APP="$APP/Contents/Resources/xiugou-runtime"
mkdir -p "$BUNDLE_APP/companion" "$BUNDLE_APP/runtime"
rsync -a --delete "$PROJECT_ROOT/companion/dist/" "$BUNDLE_APP/companion/dist/"
rsync -a --delete "$JRE_DIR/" "$BUNDLE_APP/runtime/jre/"
info "companion/dist: $(du -sh "$BUNDLE_APP/companion/dist" | cut -f1)"
info "runtime/jre:    $(du -sh "$BUNDLE_APP/runtime/jre" | cut -f1)"

# ---------------------------------------------------------------- 6. 签名
step 6/8 "签名（identity: ${IDENTITY}）"
SIGN_OPTS=(--force --deep)
if [ "$IDENTITY" != "-" ]; then
  # 正式分发必须开 Hardened Runtime（notarization 前置），JVM 需要 JIT 相关豁免
  SIGN_OPTS+=(--options runtime --timestamp)
else
  warn "使用 ad-hoc 签名：本机可运行，拷到别的机器会被 Gatekeeper 拦（见最后提示）"
fi
# jlink 产物是普通目录（没有 Contents/Info.plist），整体 codesign 会报
# "bundle format unrecognized"；必须逐个签里面的 Mach-O（bin/java、bin/keytool、
# lib/**/*.dylib 共 20+ 个）。签名后再重签 app 顶层，才会重新生成
# _CodeSignature/CodeResources，把这些文件纳入封存。
signed=0
while IFS= read -r -d '' f; do
  file -b "$f" | grep -q 'Mach-O' || continue
  codesign "${SIGN_OPTS[@]}" --entitlements "$JRE_ENTITLEMENTS" --sign "$IDENTITY" "$f"
  signed=$((signed + 1))
done < <(find "$BUNDLE_APP/runtime/jre" -type f \( -name '*.dylib' -o -perm -u+x \) -print0)
info "已签名 JRE 内 Mach-O: ${signed} 个"
codesign "${SIGN_OPTS[@]}" --entitlements "$APP_ENTITLEMENTS" --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -3
info "签名校验通过"

# ---------------------------------------------------------------- 7. 打包
step 7/8 "生成分发包"
mkdir -p "$DIST_DIR"
NAME="xiugou-tv-macos-${ARCH}-v${VERSION}"
STAGE="$PROJECT_ROOT/build/macos/package-stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
ditto "$APP" "$STAGE/${APP_NAME}.app"
ln -s /Applications "$STAGE/Applications"

if [ "$MAKE_DMG" -eq 1 ]; then
  DMG="$DIST_DIR/${NAME}.dmg"
  rm -f "$DMG"
  hdiutil create -quiet -volname "XiugouTV" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
  info "DMG: $DMG ($(du -sh "$DMG" | cut -f1))"
fi
if [ "$MAKE_ZIP" -eq 1 ]; then
  ZIP="$DIST_DIR/${NAME}.zip"
  rm -f "$ZIP"
  # ditto 而非 zip：保留签名元数据与扩展属性，否则解压后签名失效
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  info "ZIP: $ZIP ($(du -sh "$ZIP" | cut -f1))"
fi
rm -rf "$STAGE"

# ------------------------------------------------------------ 8. 冒烟验证
step 8/8 "冒烟验证"
if [ "$IDENTITY" = "-" ]; then
  spctl -a -vv "$APP" 2>&1 | sed 's/^/    /' || true
  warn "ad-hoc 包在别的机器上首次打开：右键 → 打开，或 xattr -dr com.apple.quarantine /Applications/xiugou_tv.app"
fi
if [ "$SMOKE" -eq 1 ]; then
  LOG="/tmp/xg-macos-release-smoke.log"
  info "启动 app（日志 ${LOG}），等待 companion 就绪…"
  "$APP/Contents/MacOS/$APP_NAME" >"$LOG" 2>&1 &
  APP_PID=$!
  OK=0
  for _ in $(seq 1 40); do
    sleep 2
    if pgrep -f "companion/dist/companion-service.jar" >/dev/null 2>&1; then OK=1; break; fi
  done
  if [ "$OK" -eq 1 ]; then
    PORT="$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | grep -i java | sed -n 's/.*:\([0-9][0-9]*\) (LISTEN).*/\1/p' | head -1)"
    info "companion 已拉起${PORT:+，端口 $PORT}"
    if [ -n "$PORT" ]; then
      curl -s -m 5 "http://127.0.0.1:$PORT/health" | sed 's/^/    /' || true
    fi
  else
    warn "40s 内未见 companion 进程，检查 $LOG"
  fi
  kill "$APP_PID" 2>/dev/null || true
  sleep 3
  pkill -f "companion/dist/companion-service.jar" 2>/dev/null || true
  [ "$OK" -eq 1 ] || exit 1
else
  info "跳过（--smoke 可在打包后自启验证 companion）"
fi

printf '\n\033[32m打包完成\033[0m  version=%s arch=%s\n' "$VERSION" "$ARCH"
ls -1 "$DIST_DIR" | sed 's/^/    /'
