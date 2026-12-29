#!/bin/bash
# Local by default. Only an explicit --distribute submits an archive to Apple.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:---local}
case "$mode" in
  --local) label=Local ;;
  --distribute)
    : "${RADIO_BUNDLE_ID:?Set the registered bundle identifier}"
    : "${RADIO_SIGNING_IDENTITY:?Set the full Developer ID Application identity}"
    : "${RADIO_TEAM:?Set the publisher team ID}"
    : "${RADIO_NOTARY_PROFILE:?Set a notarytool Keychain profile name}"
    : "${RADIO_VERSION:?Set the release version}"
    : "${RADIO_BUILD:?Set the build number}"
    [[ "$RADIO_BUNDLE_ID" != com.example.* && "$RADIO_SIGNING_IDENTITY" == "Developer ID Application: "* ]] || exit 2
    label=Distribution ;;
  *) echo "Usage: $0 [--local|--distribute]" >&2; exit 2 ;;
esac

build=(xcodebuild -project ApolloLiveRadio.xcodeproj -scheme ApolloLiveRadio
       -destination 'platform=macOS,arch=arm64' -derivedDataPath .derived
       -onlyUsePackageVersionsFromResolvedFile)
settings=("ENABLE_HARDENED_RUNTIME=YES")
if [[ "$mode" == --distribute ]]; then
    "${build[@]}" -configuration Debug test
    settings+=("RADIO_BUNDLE_ID=$RADIO_BUNDLE_ID" "MARKETING_VERSION=$RADIO_VERSION"
               "CURRENT_PROJECT_VERSION=$RADIO_BUILD" "DEVELOPMENT_TEAM=$RADIO_TEAM"
               "CODE_SIGN_IDENTITY=$RADIO_SIGNING_IDENTITY" "OTHER_CODE_SIGN_FLAGS=--timestamp")
fi
"${build[@]}" -configuration Release "${settings[@]}" build
mkdir -p .derived/packages
stage=$(mktemp -d "$PWD/.derived/packages/$label.XXXXXX")
product=$(plutil -extract CFBundleDisplayName raw -o - .derived/Build/Products/Release/ApolloLiveRadio.app/Contents/Info.plist)
app="$stage/$product.app"
ditto .derived/Build/Products/Release/ApolloLiveRadio.app "$app"
resources="$app/Contents/Resources"
binary="$app/Contents/MacOS/ApolloLiveRadio"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -dv --verbose=4 "$app" 2>&1 | grep -E 'flags=.*[(,]runtime[,)]'
entitlements=$(codesign -d --entitlements - "$app" 2>&1)
[[ "$entitlements" == *com.apple.security.app-sandbox* ]]
if [[ "$entitlements" == *get-task-allow* || "$entitlements" == *disable-library-validation* ]]; then
    echo "Unexpected debugging or library validation entitlement in Release" >&2
    exit 1
fi
[[ $(lipo -archs "$binary") == arm64 ]]
otool -L "$binary" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// { print "Unexpected dependency", $1; exit 1 }'
[[ -s "$resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]]
for file in PrivacyInfo.xcprivacy AppIcon.icns Assets.car Notices.txt LICENSE NOTICE; do [[ -s "$resources/$file" ]]; done
for catalog in Resources/Localization/*.xcstrings; do
    table=$(basename "$catalog" .xcstrings)
    for language in en de; do
        plutil -lint -s "$resources/$language.lproj/$table.strings"
    done
done
[[ ! -e "$resources/apollo.safetensors" ]]
for name in mpascnet; do
    digest=$(plutil -extract archive_sha256 raw -o - "$resources/$name-manifest.json")
    [[ $(shasum -a 256 "$resources/$name.safetensors" | awk '{print $1}') == "$digest" ]]
    cmp "Restoration/$name.safetensors" "$resources/$name.safetensors"
done
if [[ "$mode" == --distribute ]]; then
    [[ $(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist") == "$RADIO_BUNDLE_ID" ]]
    codesign -dv --verbose=4 "$app" 2>&1 | grep -F "Authority=$RADIO_SIGNING_IDENTITY"
    ditto -c -k --keepParent "$app" "$stage/Submission.zip"
    xcrun notarytool submit "$stage/Submission.zip" --keychain-profile "$RADIO_NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose "$app"
fi
zip="$stage/$product-$label.zip"
ditto -c -k --keepParent "$app" "$zip"
shasum -a 256 "$zip"
