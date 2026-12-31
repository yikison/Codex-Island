#!/bin/zsh
set -eu
cd "${0:A:h}"
W=${BUILD_DIR:-"$PWD/.build"}
mkdir -p "$W"
D="$(mktemp -d "$W/stage.XXXXXX")"
B="$D/Codex Island.app"
C="$B/Contents"
T=${TERMINAL_BIN:-}
if [[ -z "$T" ]]; then
  opts=(--package-path TerminalDependency --scratch-path "$W/terminal" -c release)
  swift build "${opts[@]}" --disable-automatic-resolution -j 2 --product IslandTerminalKit
  T="$(swift build "${opts[@]}" --show-bin-path)"
fi
mkdir -p "$C/MacOS"
sp="$W/sparkle-2.11.2"
if [[ ! -d "$sp/Sparkle.xcframework" ]]; then
  curl -fsSL https://github.com/sparkle-project/Sparkle/releases/download/2.11.2/Sparkle-for-Swift-Package-Manager.zip -o "$D/sparkle.zip"
  echo "0510ce38ba0f7404ea1898c90eb6126990f995fca74e6d0e6145651e5896fa68  $D/sparkle.zip" | shasum -a 256 -c -
  ditto -x -k "$D/sparkle.zip" "$sp"
  rm "$D/sparkle.zip"
fi
mkdir -p "$C/Frameworks"
ditto "$sp/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$C/Frameworks/Sparkle.framework"
cp Info.plist "$C/"
cp -R Resources "$C/"
cp "$sp/LICENSE" "$C/Resources/Sparkle-LICENSE.txt"
cp ReleaseNotes.json "$C/Resources/"
cp -R "$T/SwiftTerm_SwiftTerm.bundle" "$C/Resources/"
chmod 755 "$C/Resources/启用后台直连.command"
xcrun clang -fobjc-arc -mmacosx-version-min=13.0 -c Sources/DictationAudioTap.m -o "$W/tap.o"
xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -module-name CodexIsland -import-objc-header Sources/DictationAudioTap.h "$W/tap.o" -Osize -whole-module-optimization -num-threads 2 -swift-version 5 -I "$T/Modules" "$T/libIslandTerminalKit.a" -F "$C/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks -framework AppKit -framework SwiftUI -framework Speech -framework AVFoundation -framework CoreAudio -framework WebKit -framework PDFKit -lsqlite3 Sources/*.swift AppUpdater.swift -o "$C/MacOS/CodexIsland"
xcrun strip -S -x "$C/MacOS/CodexIsland"
identity=${SIGN_IDENTITY:--}
if [[ "$identity" != "-" ]]; then
  [[ "$identity" =~ '^[a-fA-F0-9]{40}$' ]] || { echo 'SIGN_IDENTITY requires a certificate SHA-1 fingerprint'; exit 1; }
  X="$C/XPCServices/local.mac.codexisland.PlanKeychain.xpc"
  mkdir -p "$X/Contents/MacOS"
  cp Keychain/Info.plist "$X/Contents/"
  for plist in "$C/Info.plist" "$X/Contents/Info.plist"; do
    plutil -insert PlanSigner -string "$identity" "$plist"
  done
  xcrun swiftc -target "$(uname -m)-apple-macosx13.0" -O -swift-version 5 -module-name PlanKeychain Sources/PlanKeychain.swift Keychain/main.swift -o "$X/Contents/MacOS/PlanKeychain"
  xcrun strip -S -x "$X/Contents/MacOS/PlanKeychain"
  codesign -f -s "$identity" --timestamp=none "$X"
fi
codesign -f -s "$identity" --timestamp=none "$B"
codesign --verify --deep --strict "$B"
"$C/MacOS/CodexIsland" --version
echo "$B"
if [[ "${DMG:-0}" == 1 ]]; then
  ln -s /Applications "$D/Applications"
  v="$(plutil -extract CFBundleShortVersionString raw Info.plist)"
  F="$W/Codex-Island-$v-$(uname -m).dmg"
  hdiutil create -quiet -fs HFS+ -volname "Codex Island" -srcfolder "$D" -format ULMO "$F"
  hdiutil verify -quiet "$F"
  shasum -a 256 "$F"
fi
