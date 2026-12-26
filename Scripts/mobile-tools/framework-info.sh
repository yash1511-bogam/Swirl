#!/bin/bash
# The Info.plist that a framework in an iOS app needs. Usage: framework-info.sh <name> ios|sim
cat <<END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$1</string>
<key>CFBundleIdentifier</key><string>app.bitrig.swirl.ios.tools.$(echo "$1" | tr '_' '-' | sed 's/^-/x-/')</string>
<key>CFBundleName</key><string>$1</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>$([ "$2" = ios ] && echo iPhoneOS || echo iPhoneSimulator)</string></array>
<key>MinimumOSVersion</key><string>26.0</string>
</dict></plist>
END
