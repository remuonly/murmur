#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mode=${1:---run}
case "$mode" in
  --run|--build|--verify|--install|--release) ;;
  *)
    echo '用法：build_and_run.sh [--install|--run|--build|--verify|--release]' >&2
    echo '  --install  构建、使用持久证书签名、原子原地升级 /Applications/Murmur.app 并重启（推荐，保留系统权限）' >&2
    echo '  --release  构建、签名并打包 dist/Murmur-v<version>.zip 与 .sha256 用于 GitHub Release' >&2
    echo '  --build    仅构建并签名到 dist/Murmur.app' >&2
    echo '  --run      构建、签名到 dist/Murmur.app 并重启' >&2
    echo '  --verify   构建、签名到 dist/Murmur.app、重启并验证进程存活' >&2
    exit 2
    ;;
esac

if [[ ! -f script/AppIcon.icns ]]; then
  swift script/generate_icon.swift script
fi

# Resolve version metadata from VERSION + git history
version="0.1.14"
if [[ -f VERSION ]]; then
  version="$(tr -d '[:space:]' < VERSION)"
fi
build_num="${MURMUR_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 12)}"
git_commit="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"

# Resolve persistent code signing identity (prevents TCC Accessibility & Microphone reset on update)
sign_identity="-"
sign_is_local_self_signed=0
resolve_signing_identity() {
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  if [[ -n "${MURMUR_SIGN_IDENTITY:-}" ]]; then
    if [[ "$MURMUR_SIGN_IDENTITY" == "-" ]]; then
      sign_identity="-"
      return
    fi
    local matched
    matched="$(printf '%s\n' "$identities" | awk -v q="$MURMUR_SIGN_IDENTITY" 'index($0, q) { print $2; exit }')"
    sign_identity="${matched:-$MURMUR_SIGN_IDENTITY}"
    if [[ "$MURMUR_SIGN_IDENTITY" == *"Murmur Code Signing"* ]]; then
      sign_is_local_self_signed=1
    fi
    return
  fi

  local candidate
  candidate="$(printf '%s\n' "$identities" | awk 'index($0, "\"Murmur Code Signing\"") { print $2; exit }')"
  if [[ -n "$candidate" ]]; then
    sign_identity="$candidate"
    sign_is_local_self_signed=1
    return
  fi
  for pattern in '"Developer ID Application:' '"Apple Development:'; do
    candidate="$(printf '%s\n' "$identities" | awk -v pat="$pattern" 'index($0, pat) { print $2; exit }')"
    if [[ -n "$candidate" ]]; then
      sign_identity="$candidate"
      sign_is_local_self_signed=0
      return
    fi
  done
  sign_identity="-"
}

resolve_signing_identity

if [[ "${MURMUR_UNIVERSAL:-0}" == "1" ]]; then
  build_flags=(-c release --arch arm64 --arch x86_64)
  verify_arches=(arm64 x86_64)
else
  host_arch="$(uname -m)"
  build_flags=(-c release --arch "$host_arch")
  verify_arches=("$host_arch")
fi
swift build "${build_flags[@]}"
binary="$(swift build "${build_flags[@]}" --show-bin-path)/Murmur"
for arch in "${verify_arches[@]}"; do
  lipo "$binary" -verify_arch "$arch"
done

if [[ "$mode" == --install ]]; then
  output_dir="${MURMUR_INSTALL_DIR:-/Applications}"
else
  output_dir="${MURMUR_OUTPUT_DIR:-$PWD/dist}"
fi
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd -P)
bundle="$output_dir/Murmur.app"

stage=$(mktemp -d "$output_dir/.murmur-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
candidate="$stage/Murmur.app"
mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
cp "$binary" "$candidate/Contents/MacOS/Murmur"
cp script/Info.plist "$candidate/Contents/Info.plist"
if [[ -f script/AppIcon.icns ]]; then
  cp script/AppIcon.icns "$candidate/Contents/Resources/AppIcon.icns"
fi

# Stamp version & build metadata into bundle Info.plist
plutil -replace CFBundleShortVersionString -string "$version" "$candidate/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_num" "$candidate/Contents/Info.plist"
plutil -replace MurmurGitCommit -string "$git_commit" "$candidate/Contents/Info.plist"

if [[ "$sign_identity" == "-" ]]; then
  if [[ "$mode" == --release ]]; then
    echo "❌ --release 发布构建必须使用持久代码签名证书（不可回退 Ad-hoc）。" >&2
    echo "   请先运行 ./script/setup_signing.sh 或设置 MURMUR_SIGN_IDENTITY。" >&2
    exit 1
  fi
  echo "⚠️  未检测到持久代码签名证书，本次回退为临时 Ad-hoc 签名（更新后 macOS 会重置辅助功能/麦克风权限）。" >&2
  echo "   请运行一次 ./script/setup_signing.sh 生成持久本地签名证书。" >&2
  codesign --force --sign - "$candidate"
else
  # Pin Designated Requirement for local self-signed cert so macOS TCC trusts every future update.
  sign_args=(--force --sign "$sign_identity")
  if [[ -f script/Murmur.entitlements ]]; then
    sign_args+=(--options runtime --entitlements script/Murmur.entitlements)
  fi
  if [[ "$sign_is_local_self_signed" -eq 1 && "$sign_identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    sign_args+=(--timestamp=none --requirements "=designated => identifier \"app.murmur.dictation\" and certificate leaf = H\"$sign_identity\"")
  fi
  codesign "${sign_args[@]}" "$candidate"
  echo "已使用持久证书签名：${sign_identity}（v${version} build ${build_num} / ${git_commit}）"
fi
codesign --verify --deep --all-architectures --strict "$candidate"

running_murmur_pids() {
  ps -axo pid=,command= | awk -v target="$bundle/Contents/MacOS/Murmur" -v mode="$mode" '
    {
      pid=$1
      sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
      if (mode == "--install") {
        if ($0 ~ /\/Murmur\.app\/Contents\/MacOS\/Murmur$/) print pid
      } else if ($0 == target) {
        print pid
      }
    }
  '
}

if [[ -e "$bundle" ]]; then
  [[ ! -L "$bundle" && "$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist")" == app.murmur.dictation ]] || {
    echo "目标不是 Murmur 应用包：$bundle" >&2
    exit 1
  }
  swift - "$candidate" "$bundle" <<'SWIFT'
import Darwin
guard renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) == 0 else {
  perror("renamex_np")
  exit(1)
}
SWIFT
else
  mv "$candidate" "$bundle"
fi

if [[ "$mode" == --release ]]; then
  archive="$output_dir/Murmur-v${version}.zip"
  rm -f "$archive" "${archive}.sha256"
  ditto -c -k --sequesterRsrc --keepParent "$bundle" "$archive"
  (cd "$output_dir" && shasum -a 256 "$(basename "$archive")" > "$(basename "$archive").sha256")
  echo "发布包已生成：$archive"
  cat "${archive}.sha256"
  exit 0
fi

[[ "$mode" != --build ]] || exit 0

for pid in $(running_murmur_pids); do kill -TERM "$pid" 2>/dev/null || true; done
for ((attempt=0; attempt<50; attempt++)); do
  [[ -n "$(running_murmur_pids)" ]] || break
  sleep 0.1
done
[[ -z "$(running_murmur_pids)" ]] || { echo '旧进程仍在退出' >&2; exit 1; }

open -n "$bundle"
if [[ "$mode" == --verify || "$mode" == --install ]]; then
  sleep 1
  pid=$(running_murmur_pids)
  [[ -n "$pid" ]] || { echo 'Murmur 启动验证失败' >&2; exit 1; }
  echo "Murmur v${version} (${build_num}) 已安装并启动：${bundle}（PID ${pid}）"
fi
