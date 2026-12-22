#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -sm)" != "Darwin arm64" ]]; then
    echo '请在 Apple 芯片 Mac 的原生终端运行。' >&2
    exit 1
fi
swift build -c release --product MeetingDiarize
bin=$(swift build -c release --show-bin-path)
stage=$(mktemp -d .build/hy.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="Hy会议.app"
bundle="$stage/$app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp Resources/Info.plist "$bundle/"
cp Resources/Meeting.icns "$bundle/Resources/"
plutil -lint "$bundle/Info.plist"
swiftc -parse-as-library -target arm64-apple-macosx14.0 -O 程序/MeetingApp.swift 程序/Voiceprints.swift \
    -o "$bundle/MacOS/MeetingTranscriber"
codesign --force --sign - "$stage/$app"
codesign --verify --strict --deep "$stage/$app"
if [[ -e "$app" || -L "$app" ]]; then
    if [[ -L "$app" || "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != com.joguly.hymeeting ]]; then
        echo '同名应用已存在且标识不同，已停止安装。' >&2
        exit 1
    fi
    mv "$app" "$stage/previous.app"
fi
if ! mv "$stage/$app" "$app"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$app"; fi
    exit 1
fi
install -m 755 "$bin/MeetingDiarize" 程序/MeetingDiarize
mkdir -p -m 700 本机录音 会议记录
echo 'Hy会议已构建。请在完成 Python 环境和模型配置后启动。'
