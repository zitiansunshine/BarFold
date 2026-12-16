app = BarFold.app/Contents
all:
	mkdir -p $(app)/MacOS
	clang -fobjc-arc -Wall -O2 -framework Cocoa -framework Security BarFold.m -o $(app)/MacOS/BarFold
	cp Info.plist $(app)/
	mkdir -p $(app)/Resources
	cp BarFold.icns $(app)/Resources/
	codesign --force --sign - --entitlements BarFold.entitlements BarFold.app
	codesign --verify --strict BarFold.app
