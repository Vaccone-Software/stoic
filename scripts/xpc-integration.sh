#!/bin/sh
set -eu
cd "$(dirname "$0")/xpc-integration"

swift build -c release
bin=$(swift build -c release --show-bin-path)

app=out/IntegrationApp.app
service=$app/Contents/XPCServices/IntegrationService.xpc
rm -rf out
mkdir -p "$app/Contents/MacOS" "$service/Contents/MacOS"
cp "$bin/IntegrationApp" "$app/Contents/MacOS/IntegrationApp"
cp "$bin/IntegrationService" "$service/Contents/MacOS/IntegrationService"

plist() {
    cat > "$1" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$2</string>
<key>CFBundleExecutable</key><string>$3</string>
<key>CFBundleName</key><string>$3</string>
<key>CFBundlePackageType</key><string>$4</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>27.0</string>
$5
</dict></plist>
PLIST
}
plist "$app/Contents/Info.plist" com.stoic.xpc-integration IntegrationApp APPL ""
plist "$service/Contents/Info.plist" com.stoic.xpc-integration.service IntegrationService 'XPC!' \
    '<key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>'
codesign --force --sign - "$service"
codesign --force --sign - "$app"

perl -e 'alarm shift; exec @ARGV or die "exec: $!"' 180 "$app/Contents/MacOS/IntegrationApp"
