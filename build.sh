#!/bin/zsh
# Kullanım: ./build.sh          -> dist/Okur.app
#           ./build.sh install  -> ayrıca /Applications içine kopyalar ve başlatır
set -e
cd "$(dirname "$0")"
APP="dist/Okur.app"
rm -rf dist build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build
cp Okur.swift build/
swiftc -O build/Okur.swift -o "$APP/Contents/MacOS/Okur" -framework Cocoa -framework Vision -framework Carbon \
	-framework ServiceManagement -framework UniformTypeIdentifiers -framework NaturalLanguage -framework ScreenCaptureKit
cp Info.plist "$APP/Contents/Info.plist"
[[ -f AppIcon.icns ]] || swift Icon.swift
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Sabit "designated requirement": izin cdhash'e değil bundle id'ye bağlanır,
# böylece yeniden derlemelerde Ekran Kaydı izni kaybolmaz.
codesign --force --sign - --identifier com.gurayyilmaz.okur \
	-r='designated => identifier "com.gurayyilmaz.okur"' "$APP" >/dev/null
if [[ "$1" == "install" ]]; then
	osascript -e 'tell application id "com.gurayyilmaz.okur" to quit' 2>/dev/null || true
	for i in {1..25}; do pgrep -xq Okur || break; sleep 0.2; done
	rm -rf /Applications/Okur.app
	cp -R "$APP" /Applications/
	open /Applications/Okur.app
	echo "Yüklendi: /Applications/Okur.app"
fi
echo "Hazır: $APP"
