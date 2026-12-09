#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mode=${1:---run}
case "$mode" in
  --run|--build|--verify) ;;
  *) echo '用法：build_and_run.sh [--run|--build|--verify]' >&2; exit 2 ;;
esac

if [[ ! -f script/AppIcon.icns ]]; then
  swift script/generate_icon.swift script
fi

build_flags=(-c release --arch arm64 --arch x86_64)
swift build "${build_flags[@]}"
binary="$(swift build "${build_flags[@]}" --show-bin-path)/Murmur"
lipo "$binary" -verify_arch arm64
lipo "$binary" -verify_arch x86_64

output_dir=${MURMUR_OUTPUT_DIR:-$PWD/dist}
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd -P)
bundle="$output_dir/Murmur.app"
stage=$(mktemp -d "$output_dir/.murmur-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
candidate="$stage/Murmur.app"
mkdir -p "$candidate/Contents/MacOS" "$candidate/Contents/Resources"
cp "$binary" "$candidate/Contents/MacOS/Murmur"
cp script/Info.plist "$candidate/Contents/"
if [[ -f script/AppIcon.icns ]]; then
  cp script/AppIcon.icns "$candidate/Contents/Resources/AppIcon.icns"
fi
codesign --force --sign "${MURMUR_SIGN_IDENTITY:--}" "$candidate"
codesign --verify --all-architectures --strict "$candidate"

running_pids() {
  ps -axo pid=,command= | awk -v exe="$bundle/Contents/MacOS/Murmur" '
    { pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == exe) print pid }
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
[[ "$mode" != --build ]] || exit 0

for pid in $(running_pids); do kill -TERM "$pid"; done
for ((attempt=0; attempt<50; attempt++)); do
  [[ -n "$(running_pids)" ]] || break
  sleep 0.1
done
[[ -z "$(running_pids)" ]] || { echo '旧进程仍在退出' >&2; exit 1; }
open -n "$bundle"
if [[ "$mode" == --verify ]]; then
  sleep 1
  pid=$(running_pids)
  [[ -n "$pid" ]] || { echo 'Murmur 启动验证失败' >&2; exit 1; }
  echo "Murmur 已启动，PID $pid"
fi
