#!/bin/sh
# Builds build/Signalman.app as a universal (Apple silicon + Intel) binary and
# installs it in /Applications.
set -eu
cd "$(dirname "$0")"

APP=build/Signalman.app
TARGET_OS=macos14.0
rm -rf "$APP" build/obj
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj
cp Info.plist "$APP/Contents/Info.plist"

if [ ! -f assets/AppIcon.icns ]; then
	swift assets/make-icon.swift
	iconutil -c icns assets/AppIcon.iconset -o assets/AppIcon.icns
	rm -rf assets/AppIcon.iconset
fi
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

for ARCH in arm64 x86_64; do
	xcrun swiftc -O -parse-as-library \
		-target "$ARCH-apple-$TARGET_OS" Sources/*.swift Sources/JorvikKit/*.swift -o "build/obj/Signalman-$ARCH"
done
lipo -create build/obj/Signalman-arm64 build/obj/Signalman-x86_64 -output "$APP/Contents/MacOS/Signalman"

IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
if [ -n "$IDENTITY" ] && codesign --force --options runtime --sign "$IDENTITY" --identifier local.signalman "$APP" 2>/dev/null; then
	echo "Signed with Apple Development identity"
else
	codesign --force --sign - --identifier local.signalman "$APP"
	echo "Signed ad hoc"
fi

pkill -x Signalman 2>/dev/null || true
rm -rf /Applications/Signalman.app
cp -R "$APP" /Applications/
echo "Installed /Applications/Signalman.app"
