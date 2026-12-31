#!/bin/zsh
set -eu
cd "${0:A:h}"
out=../.build/catalina
app="$out/Codex Island Catalina.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
swiftc -Osize -swift-version 5 -target x86_64-apple-macosx10.15 main.swift Reader.swift ../Sources/QuotaResize.swift -o "$app/Contents/MacOS/Island"
cp Info.plist "$app/Contents/"
cp 更新日志.txt "$app/Contents/Resources/"
codesign -f -s - "$app"
codesign --verify --strict --deep "$app"
xcrun vtool -show-build "$app/Contents/MacOS/Island"
ditto -c -k --keepParent "$app" "$out/Island-Catalina-Intel.zip"
