#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root="$work/data/var/jb/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$root" "$work/control"
xcrun --sdk iphoneos clang -target arm64-apple-ios16.1 -isysroot "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -Os -Wall -Wextra -Werror -fobjc-arc -dynamiclib -framework Foundation -framework AVFAudio \
    -install_name @rpath/SpeechRouteSE.dylib SpeechRouteSE.m -o "$root/SpeechRouteSE.dylib"
codesign -f -s - "$root/SpeechRouteSE.dylib"
codesign --verify --strict "$root/SpeechRouteSE.dylib"
plutil -create xml1 "$root/SpeechRouteSE.plist"
plutil -insert Filter -json '{"Executables":["corespeechd","Preferences"]}' "$root/SpeechRouteSE.plist"
cat > "$work/control/control" <<'EOF'
Package: local.speechroutese
Name: Speech Route SE (test)
Version: 0.4
Architecture: iphoneos-arm64
Depends: firmware (= 16.1), mobilesubstrate
Maintainer: Local Build
Section: Tweaks
Description: Test an alternative recording mode for Siri and Dictation on the ported iPhone SE.
EOF
printf '2.0\n' > "$work/debian-binary"
for part in control data; do
    COPYFILE_DISABLE=1 tar --format ustar --uid 0 --gid 0 --uname root --gname wheel \
        -czf "$work/$part.tar.gz" -C "$work/$part" .
done
COPYFILE_DISABLE=1 tar --format arsvr4 -cf "$work/SpeechRouteSE-rootless.deb" \
    -C "$work" debian-binary control.tar.gz data.tar.gz
cp "$work/SpeechRouteSE-rootless.deb" "${1:-SpeechRouteSE-0.4-rootless.deb}"
