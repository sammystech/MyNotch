#!/bin/zsh
# Bumps the build number, archives a Release build and uploads it to TestFlight
# (same recipe as RideTrack: App Store Connect API key when present).
set -e
cd "$(dirname "$0")"
CUR=$(command grep -m1 'CURRENT_PROJECT_VERSION' project.yml | command grep -oE '[0-9]+')
NEXT=$((CUR + 1))
[[ "$1" == "--keep" ]] && NEXT=$CUR
sed -i '' "s/CURRENT_PROJECT_VERSION: \"$CUR\"/CURRENT_PROJECT_VERSION: \"$NEXT\"/" project.yml
echo "▸ Build $NEXT"
xcodegen generate >/dev/null
rm -rf build/Portal.xcarchive build/upload
AUTH=()
KEY=~/Downloads/AuthKey_TU74H5XWBG.p8
[[ -f $KEY ]] && AUTH=(-authenticationKeyPath $KEY -authenticationKeyID TU74H5XWBG \
  -authenticationKeyIssuerID cd5276c0-2ef1-42e4-af22-4e679a6c9145)
echo "▸ Archiving…"
xcodebuild -project Portal.xcodeproj -scheme Portal -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/Portal.xcarchive \
  -allowProvisioningUpdates "${AUTH[@]}" archive -quiet
[[ "$1" == "--archive-only" ]] && { echo "✓ Archived"; exit 0; }
cat > build/UploadOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>CH6CSBA54G</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
echo "▸ Uploading…"
xcodebuild -exportArchive -archivePath build/Portal.xcarchive -exportPath build/upload \
  -exportOptionsPlist build/UploadOptions.plist -allowProvisioningUpdates "${AUTH[@]}"
echo "✅ Uploaded build $NEXT"
