#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo 'This script requires macOS with Xcode and the iOS SDK.' >&2
  exit 1
fi
python3 "$project_root/scripts/assemble_runtime.py"
# Native installation needs the Rust library. Set IPADN_REQUIRE_NATIVE=1 (CI
# does) to fail instead of building an IPA without it.
native_flags=""
if bash "$project_root/scripts/build_native_install.sh"; then
  native_flags="$(cat "$project_root/build/native/link-flags.txt")"
elif [ "${IPADN_REQUIRE_NATIVE:-0}" = "1" ]; then
  echo 'Native installation library build failed.' >&2
  exit 1
else
  echo 'warning: native installation library not built; native installation will be unavailable.' >&2
fi
xcodebuild -resolvePackageDependencies -project "$project_root/iPadn.xcodeproj" -scheme iPadn
# Build version: CI sets IPADN_MARKETING_VERSION to 2.5.6.N (no date, no +commit)
# (SideStore-style; the prefix tracks the upstream base). Without it the
# project default (2.5.6) is used, so local builds keep working.
marketing_version_args=()
if [ -n "${IPADN_MARKETING_VERSION:-}" ]; then
  marketing_version_args=(MARKETING_VERSION="$IPADN_MARKETING_VERSION")
fi
xcodebuild -project "$project_root/iPadn.xcodeproj" -scheme iPadn -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$project_root/build/DerivedData" CODE_SIGNING_ALLOWED=NO \
  "${marketing_version_args[@]}" \
  IPADN_NATIVE_LDFLAGS="$native_flags" build
package_root="$project_root/build/Export"
mkdir -p "$package_root/Payload"
if [ -d "$package_root/Payload/iPadn.app" ]; then
  rm -r "$package_root/Payload/iPadn.app"
fi
cp -R "$project_root/build/DerivedData/Build/Products/Release-iphoneos/iPadn.app" "$package_root/Payload/"
if [ -n "$native_flags" ]; then
  # MIT idevice is linked into the executable.
  cp "$project_root/build/native/idevice-MIT.txt" "$package_root/Payload/iPadn.app/"
fi
# Strip local symbols (keep globals/dynamic symbols: native install is
# resolved with dlsym). Shrinks the IPA; crash logs lose symbol names.
app_bundle="$package_root/Payload/iPadn.app"
xcrun strip -x "$app_bundle/iPadn"
for appex in "$app_bundle"/PlugIns/*.appex; do
  [ -d "$appex" ] || continue
  appex_name="$(basename "$appex" .appex)"
  xcrun strip -x "$appex/$appex_name"
done
# Embed entitlements with ldid. The Xcode build above runs with signing
# disabled, so without this step the IPA carries no entitlements at all and
# SideStore/AltStore have nothing to inherit when re-signing: the App Group
# (FairPlay decrypt staging container) would be lost. ldid fake-signing
# only writes the entitlement blob into LC_CODE_SIGNATURE; it is not an Apple signature and
# the IPA still needs re-signing before installation.
if ! command -v ldid >/dev/null 2>&1; then
  echo 'ldid is required to embed entitlements (brew install ldid).' >&2
  exit 1
fi
ldid -S"$project_root/iPadn/iPadn.entitlements" "$app_bundle/iPadn"
# The Live Activity extension carries the same App Group as the main app
# (application-groups only, no other entitlement), so re-signing can grant
# both binaries the same shared container.
for appex in "$app_bundle"/PlugIns/*.appex; do
  [ -d "$appex" ] || continue
  appex_name="$(basename "$appex" .appex)"
  ldid -S"$project_root/iPadn/iPadn.entitlements" "$appex/$appex_name"
done
ditto -c -k --keepParent "$package_root/Payload" "$project_root/build/iPadn-unsigned.ipa"
echo "Created $project_root/build/iPadn-unsigned.ipa (requires your signing tool before installation)."
