#!/bin/zsh
# 编译菜单栏应用。用法：app/build.sh [install]，install 会放进 ~/Applications 并启动
set -e
cd "${0:A:h}/.."
app="build/Claude Switch.app"
rm -r "$app" 2>/dev/null || true
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp app/Info.plist "$app/Contents/"
cp claude-switch app/AppIcon.icns "$app/Contents/Resources/"
swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx13.0" \
  -o "$app/Contents/MacOS/ClaudeSwitch" app/ClaudeSwitch.swift
codesign --force --sign - "$app"
echo "已生成：$app"
if [[ "$1" == install ]]; then
  dest="$HOME/Applications/Claude Switch.app"
  osascript -e 'tell application id "io.github.agracefulboy.claude-switch" to quit' >/dev/null 2>&1 || true
  mkdir -p "$HOME/Applications"
  ditto "$app" "$dest"
  open "$dest"
  echo "已安装并启动：$dest"
fi
