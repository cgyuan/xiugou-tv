#!/usr/bin/env bash
# macOS / Linux 版 companion-service 构建脚本，对应 companion/build.ps1。
#
# 产物布局（与 Windows 发布包一致，Dart 侧 CompanionProcessManager 就是按这个布局找的）：
#   companion/dist/companion-service.jar     自包含主 jar（Main-Class: com.fongmi.companion.Main）
#   companion/dist/bcprov-*.jar              必须与主 jar 同级的运行时依赖（签名不能并进主 jar）
#   companion/dist/lib-unidbg/*.jar          加固壳解密子进程用（unidbg + unicorn，含 osx_64/osx_arm64 dylib）
#
# 用法：
#   ./companion/build.sh                 # 用 JAVA_HOME 或 PATH 上的 javac/jar
#   JAVA_HOME=/path/to/jdk-21 ./companion/build.sh
#
# 注意：Dart 侧 CompanionProcessManager.minimumJavaMajorVersion 当前为 21。
# 若用 JDK 17 构建，生成的 class 主版本是 61，启动前必须把该常量同步改成 17，
# 否则 resolveJavaExecutable() 的版本闸门会跳过本机 JDK，companion 起不来。
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_root="$(cd "$script_dir/.." && pwd)"
src_dir="$script_dir/src"
lib_dir="$script_dir/lib"
unidbg_dir="$script_dir/lib-unidbg"
libs_dir="$script_dir/libs"
bridge_src_dir="$project_root/android-bridge/src"
out_dir="$script_dir/build"
dist_dir="$script_dir/dist"
jar_path="$dist_dir/companion-service.jar"

# ---------- 选 JDK ----------
if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/javac" ]]; then
  jdk_home="$JAVA_HOME"
elif [[ "$(uname -s)" == "Darwin" ]] && /usr/libexec/java_home -v 21+ >/dev/null 2>&1; then
  jdk_home="$(/usr/libexec/java_home -v 21+)"
else
  javac_bin="$(command -v javac || true)"
  [[ -n "$javac_bin" ]] || { echo "ERROR: 找不到 javac，请安装 JDK 17+/21+ 或设置 JAVA_HOME" >&2; exit 1; }
  jdk_home="$(cd "$(dirname "$(readlink -f "$javac_bin" 2>/dev/null || echo "$javac_bin")")/.." && pwd)"
fi
JAVAC="$jdk_home/bin/javac"
JAR="$jdk_home/bin/jar"
JAVA="$jdk_home/bin/java"
[[ -x "$JAVAC" && -x "$JAR" ]] || { echo "ERROR: $jdk_home 下缺少 javac/jar" >&2; exit 1; }

echo "[*] JDK: $jdk_home"
"$JAVA" -version 2>&1 | sed 's/^/    /'
major="$("$JAVA" -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -1)"
if [[ -n "$major" && "$major" -lt 21 ]]; then
  echo "[!] JDK 主版本 $major < 21：产物 class 版本较低，Dart 侧 minimumJavaMajorVersion 需同步改为 $major" >&2
fi

# invariant: dist 里只允许一份正式产物；构建中断留下的 companion-service-<guid>.jar 会撑大发布包。
rm -rf "$out_dir"
mkdir -p "$out_dir" "$dist_dir"
rm -f "$dist_dir"/companion-service-*.jar

# ---------- classpath ----------
# 编译期看到的 org.json 必须与打包进 jar 的那份完全一致。
#
# 下面展开依赖时会主动删掉 json-2* 的 org/，让 Android 语义的 android-json 胜出
# （JSONException extends Exception）。但 find 的产出顺序不保证，若编译期反而是
# JSON-java 的版本（JSONException extends RuntimeException）先命中，javac 就会按它
# 计算多 catch 的栈帧 LUB：
#
#     catch (org.json.JSONException | IllegalArgumentException invalid)
#     → LUB(JSONException⊂RuntimeException, IllegalArgumentException) = RuntimeException
#
# 于是 handler 帧写成 stack=[java/lang/RuntimeException]；而运行期加载的是
# extends Exception 的那份，类一链接就抛
#     VerifyError: Stack map does not match the one at exception handler …
# 表现为整站「站点插件加载失败」。所以这里显式剔除 json-2*，与打包取舍保持一致。
sep=':'
compile_jars=()
while IFS= read -r -d '' f; do
  case "$(basename "$f")" in json-2*) continue ;; esac
  compile_jars+=("$f")
done < <(find "$lib_dir" -maxdepth 1 -name '*.jar' -print0)
while IFS= read -r -d '' f; do compile_jars+=("$f"); done < <(find "$unidbg_dir" -maxdepth 1 -name '*.jar' -print0)
classpath="$(IFS="$sep"; echo "${compile_jars[*]}")"

# ---------- 编译 ----------
echo "[*] 编译 android-bridge ..."
find "$bridge_src_dir" -name '*.java' > /tmp/xg-bridge-srcs.txt
"$JAVAC" -nowarn -encoding UTF-8 -cp "$classpath" -d "$out_dir" @/tmp/xg-bridge-srcs.txt

echo "[*] 编译 companion ..."
find "$src_dir" -name '*.java' > /tmp/xg-companion-srcs.txt
"$JAVAC" -nowarn -encoding UTF-8 -cp "$out_dir$sep$classpath" -d "$out_dir" @/tmp/xg-companion-srcs.txt
rm -f /tmp/xg-bridge-srcs.txt /tmp/xg-companion-srcs.txt

# ---------- 内联依赖到主 jar ----------
echo "[*] 展开依赖 jar ..."
dep_root="$out_dir/_deps"
service_root="$out_dir/_services"
mkdir -p "$dep_root" "$service_root"
for lib in "$lib_dir"/*.jar; do
  [[ -e "$lib" ]] || continue
  name="$(basename "$lib" .jar)"
  work="$dep_root/$name"
  mkdir -p "$work"
  ( cd "$work" && "$JAR" xf "$lib" )

  # Android 语义的 org.json（android-json-*.jar）必须胜出：标准 JSON-java 会对非 String 值
  # 抛 JSONException，让整站返回 0 分类 / 空数据（同 build.ps1）。
  if [[ "$name" == json-2* ]]; then
    rm -rf "$work/org"
  fi
  ( cd "$work" && tar cf - . ) | ( cd "$out_dir" && tar xf - )
  if [[ -d "$work/META-INF/services" ]]; then
    for svc in "$work/META-INF/services"/*; do
      [[ -f "$svc" ]] || continue
      cat "$svc" >> "$service_root/$(basename "$svc")"
      echo >> "$service_root/$(basename "$svc")"
    done
  fi
done

mkdir -p "$out_dir/META-INF/services"
for svc in "$service_root"/*; do
  [[ -f "$svc" ]] || continue
  sort -u "$svc" | sed '/^[[:space:]]*$/d' > "$out_dir/META-INF/services/$(basename "$svc")"
done
rm -rf "$dep_root" "$service_root"

# 依赖里有 JDK21+ 编译的 module-info.class（class 65）：低版本 jar 工具读它会抛
# InvalidModuleDescriptorException。产物按 classpath 使用，模块描述符无用，直接剔除。
find "$out_dir" -name 'module-info.class' -delete

# ---------- okhttp 调试日志注入（可选，失败仅告警） ----------
okhttp_builder="$out_dir/okhttp3/OkHttpClient\$Builder.class"
if [[ -f "$okhttp_builder" ]]; then
  if ! "$JAVA" -cp "$out_dir$sep$classpath" com.fongmi.companion.agent.PatchOkHttp "$okhttp_builder"; then
    echo "[!] WARN: PatchOkHttp 失败；XIUGOU_DEBUG 下无 HTTP 调试日志"
  fi
else
  echo "[!] WARN: 未找到 okhttp3 OkHttpClient\$Builder.class；HTTP 调试日志关闭"
fi

# ---------- 随 jar 发布的资源 ----------
# android-bridge/resources 下是运行期从 jar 根目录读取的数据：
#   source-rules.properties      站源别名 / 屏蔽规则（SourceRules）
#   gm-runtime.js、catnode/      脚本站源运行时（getResourceAsStream("/gm-runtime.js") 等）
#   php/bridge.php、xptv/        PHP / XPTV 站源运行时
#   licenses/                    第三方许可
# javac 不会带上非 .java 文件，必须显式复制进 jar 根目录；build.ps1 有同样的步骤。
bridge_resources_dir="$project_root/android-bridge/resources"
if [[ -d "$bridge_resources_dir" ]]; then
  cp -R "$bridge_resources_dir/." "$out_dir"/
  echo "[*] 复制 android-bridge/resources -> jar 根目录"
else
  echo "ERROR: android-bridge resources not found: $bridge_resources_dir" >&2
  exit 1
fi

# ---------- 打包 ----------
echo "[*] 打包 companion-service.jar ..."
manifest="$out_dir/MANIFEST.MF"
{
  printf 'Manifest-Version: 1.0\n'
  printf 'Main-Class: com.fongmi.companion.Main\n'
  printf 'Premain-Class: com.fongmi.companion.agent.HttpLogAgent\n'
  printf 'Agent-Class: com.fongmi.companion.agent.HttpLogAgent\n'
  printf 'Can-Retransform-Classes: true\n'
  printf '\n'
} > "$manifest"

pending="$dist_dir/companion-service-$$.jar"
trap 'rm -f "$pending"' EXIT
( cd "$out_dir" && "$JAR" cfm "$pending" "$manifest" . )
[[ -s "$pending" ]] || { echo "ERROR: 生成的 jar 为空" >&2; exit 1; }
mv -f "$pending" "$jar_path"
trap - EXIT
rm -f "$manifest"

# ---------- 运行时依赖必须与主 jar 同级 ----------
if [[ -d "$libs_dir" ]]; then
  for lib in "$libs_dir"/*.jar; do
    [[ -e "$lib" ]] || continue
    cp -f "$lib" "$dist_dir/"
    echo "    + runtime lib: $(basename "$lib")"
  done
fi

if [[ -d "$unidbg_dir" ]]; then
  mkdir -p "$dist_dir/lib-unidbg"
  cp -f "$unidbg_dir"/*.jar "$dist_dir/lib-unidbg/" 2>/dev/null || true
  echo "    + guard-decrypt libs: $(ls "$dist_dir/lib-unidbg" | wc -l | tr -d ' ') jar(s) -> dist/lib-unidbg"
else
  echo "[!] WARN: 缺少 lib-unidbg，加固站点无法自动解密（退回 SpiderNull）"
fi

echo "[+] 构建完成: $jar_path ($(du -h "$jar_path" | cut -f1))"
echo "    自检: \"$JAVA\" -jar \"$jar_path\" --port=0 --stdin-watch=on   # 应打印 [COMPANION_READY] PORT=<n>"
