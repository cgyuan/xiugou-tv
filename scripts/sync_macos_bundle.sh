#!/bin/sh
# 把 JVM 伴随服务的运行时塞进 .app/Contents/Resources/xiugou-runtime。
#
# 两种调用方式：
#   1) Xcode Run Script（"Sync Companion Runtime" build phase）：三个变量由 Xcode 注入。
#   2) 单独运行：本脚本自己兜底默认值，可直接
#        ./scripts/sync_macos_bundle.sh && flutter run -d macOS
#      默认值（与从项目根运行时等价）：
#        SRCROOT="$PWD/macos"
#        TARGET_BUILD_DIR="$PWD/build/macos/Build/Products/Debug"
#        CONTENTS_FOLDER_PATH="xiugou_tv.app/Contents"
#      可用环境变量覆盖其中任意一个，例如同步 Release 产物：
#        TARGET_BUILD_DIR="$PWD/build/macos/Build/Products/Release" \
#          ./scripts/sync_macos_bundle.sh
#
# 为什么必须放进 bundle：
#   Flutter 的 `flutter run -d macos` 用 `open` 启动 app（LaunchServices），
#   app 的 cwd 是 `/`、环境变量也不继承 shell 的 PATH/JAVA_HOME。
#   Dart 侧 CompanionProcessManager 以 `Platform.resolvedExecutable` 的父目录
#   （= .app/Contents/MacOS）为基准找 `companion/dist/companion-service.jar`
#   与 `runtime/jre/bin/java`，所以这两样必须落在该目录下。
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 是否由 Xcode 调用：三个变量同时存在才认定，避免只设了一个就误判。
if [ -n "${SRCROOT:-}" ] && [ -n "${TARGET_BUILD_DIR:-}" ] && \
   [ -n "${CONTENTS_FOLDER_PATH:-}" ]; then
  STANDALONE=0
else
  STANDALONE=1
fi

# 单独运行时用脚本自身位置推导默认值，这样从任何 cwd 调用都成立
# （不依赖 $PWD，避免在子目录里执行时指向错误位置）。
SRCROOT="${SRCROOT:-${DEFAULT_PROJECT_ROOT}/macos}"

PROJECT_ROOT="$(cd "${SRCROOT}/.." && pwd)"

# app 名从 Xcode 配置读取，避免与 PRODUCT_NAME 改动脱节。
PRODUCT_NAME="$(sed -n 's/^[[:space:]]*PRODUCT_NAME[[:space:]]*=[[:space:]]*//p' \
  "${SRCROOT}/Runner/Configs/AppInfo.xcconfig" 2>/dev/null | head -1)"
PRODUCT_NAME="${PRODUCT_NAME:-xiugou_tv}"

if [ -z "${TARGET_BUILD_DIR:-}" ]; then
  DEFAULT_PRODUCTS="${PROJECT_ROOT}/build/macos/Build/Products"
  # 优先用 Debug（flutter run 默认），没有再退 Release。
  if [ -d "${DEFAULT_PRODUCTS}/Debug" ]; then
    TARGET_BUILD_DIR="${DEFAULT_PRODUCTS}/Debug"
  elif [ -d "${DEFAULT_PRODUCTS}/Release" ]; then
    TARGET_BUILD_DIR="${DEFAULT_PRODUCTS}/Release"
  else
    TARGET_BUILD_DIR="${DEFAULT_PRODUCTS}/Debug"
  fi
fi

CONTENTS_FOLDER_PATH="${CONTENTS_FOLDER_PATH:-${PRODUCT_NAME}.app/Contents}"

# 放在 Contents/Resources/xiugou-runtime 而不是 Contents/MacOS：MacOS 目录里 Xcode 会对每个
# 文件当嵌套代码签名，遇到 jar 直接 code object is not signed at all / In subcomponent 失败。
# 目录名必须与 Dart 侧一致：CompanionProcessManager._bundledRuntimeDirectory 与
# LiveServiceRuntime 都会拼 `Contents/Resources/xiugou-runtime`（v1.4.0 起）。
# 用错名字（例如旧的 `Resources/app`）不会报错，只会让运行期找不到 JRE/JAR。
BUNDLE_CONTENTS="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}"
DEST="${BUNDLE_CONTENTS}/Resources/xiugou-runtime"

if [ "$STANDALONE" -eq 1 ]; then
  echo "note: 单独运行模式（未检测到 Xcode 注入的变量），使用默认值："
  echo "      SRCROOT=${SRCROOT}"
  echo "      TARGET_BUILD_DIR=${TARGET_BUILD_DIR}"
  echo "      CONTENTS_FOLDER_PATH=${CONTENTS_FOLDER_PATH}"
fi

# 清掉早期误放在 MacOS/ 下的副本，否则 Xcode 签名阶段会因嵌套 jar 失败。
rm -rf "${BUNDLE_CONTENTS}/MacOS/companion"
# 同理处理用户数据目录：早期构建把 Contents/MacOS 当成「安装目录」，便携数据
# `<exe>/user_data` 于是落进了应用包；包内未签名文件让 CodeSign 直接失败
# （code object is not signed at all … In subcomponent: …/user_data/companion.log.1），
# 也就是「第一次 flutter run 成功、退出后再次运行就构建失败」。
# 运行时已改为写 ~/Library/Application Support/XiugouTV（见 portableDirectoryPath），
# 这里兜底：先把历史数据搬回标准数据目录（-n 不覆盖已有文件，避免旧副本盖新数据），
# 再删掉包内副本 —— 否则开发者必须先手删才能编译，那份用户数据也就丢了。
STALE_USER_DATA="${BUNDLE_CONTENTS}/MacOS/user_data"
if [ -d "$STALE_USER_DATA" ]; then
  SUPPORT_DIR="${HOME:-}/Library/Application Support/XiugouTV"
  if [ -n "${HOME:-}" ] && mkdir -p "$SUPPORT_DIR" 2>/dev/null; then
    cp -Rn "$STALE_USER_DATA/." "$SUPPORT_DIR/" 2>/dev/null || true
    rm -rf "$STALE_USER_DATA"
    echo "note: moved legacy user_data out of the app bundle -> $SUPPORT_DIR"
  else
    echo "warning: 无法搬走 ${STALE_USER_DATA}（HOME 未设置？）；请手动删除，否则 CodeSign 会失败" >&2
  fi
fi

if [ ! -d "$BUNDLE_CONTENTS" ]; then
  # 单独运行时这里必须报错：脚本什么都没做却返回 0，
  # 会让 `./scripts/sync_macos_bundle.sh && flutter run` 看起来成功、实则没同步。
  if [ "$STANDALONE" -eq 1 ]; then
    echo "ERROR: bundle 目录不存在：$BUNDLE_CONTENTS" >&2
    echo "       先产出 .app，例如：flutter build macos --debug" >&2
    echo "       或直接跑 ./scripts/build_macos.sh（会裁 JRE 并同步，一步到位）" >&2
    exit 1
  fi
  echo "note: bundle dir not found ($BUNDLE_CONTENTS), skip companion sync"
  exit 0
fi

mkdir -p "$DEST"

# 1) companion-service.jar + 同级运行时依赖（bcprov）+ lib-unidbg
if [ -d "${PROJECT_ROOT}/companion/dist" ]; then
  mkdir -p "${DEST}/companion"
  rsync -a --delete "${PROJECT_ROOT}/companion/dist/" "${DEST}/companion/dist/"
  echo "note: synced companion/dist -> ${DEST}/companion/dist"
else
  echo "warning: ${PROJECT_ROOT}/companion/dist missing; run companion/build.sh — Dex 站源将不可用" >&2
fi

# 2) 可选内嵌 JRE：项目根 runtime/jre（与 Windows 发布包同一约定）
if [ -d "${PROJECT_ROOT}/runtime/jre" ]; then
  mkdir -p "${DEST}/runtime"
  rsync -a --delete "${PROJECT_ROOT}/runtime/jre/" "${DEST}/runtime/jre/"
  # ad-hoc 签名：debug 下 Xcode 不会帮我们签 bundle 内的额外可执行文件
  if [ -x "${DEST}/runtime/jre/bin/java" ]; then
    codesign --force --sign - --timestamp=none "${DEST}/runtime/jre/bin/java" >/dev/null 2>&1 || true
  fi
  echo "note: synced runtime/jre -> ${DEST}/runtime/jre"
else
  # 没有内嵌 JRE 时程序会回退到 JAVA_HOME / PATH 上的 java（需 >= 21）。
  # 开发机通常能跑，但换台没装 Java 21 的机器或分发给用户就会失败。
  echo "warning: 项目根没有 runtime/jre，bundle 将不含内置 JRE。" >&2
  echo "         运行期会回退到系统 Java（需 >= 21），仅本机可用、不适合分发。" >&2
  echo "         要内置 JRE 请跑：./scripts/build_macos.sh --no-dmg --no-zip" >&2
fi

if [ "$STANDALONE" -eq 1 ]; then
  echo "note: 同步完成 -> ${DEST}"
fi
