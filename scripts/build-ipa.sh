#!/bin/sh
set -e
cd "$(dirname "$0")/.."
python3 scripts/generate-icon.py
xcodegen generate -q
xcodebuild -project TingyuFM.xcodeproj -scheme TingyuFM -configuration Release -destination "generic/platform=iOS" -derivedDataPath build/derived CODE_SIGNING_ALLOWED=NO -quiet build
rm -rf build/Payload build/TingyuFM.ipa
mkdir build/Payload
cp -R build/derived/Build/Products/Release-iphoneos/TingyuFM.app build/Payload/
(cd build && zip -qry TingyuFM.ipa Payload && rm -r Payload)
echo "build/TingyuFM.ipa"
