#!/bin/bash
# Copyright (c) 2026 LanDen Labs - Dennis Lang
#
# Build a macOS distribution of lldu from the Release binary:
#   - checks the binary is universal (arm64 + x86_64)
#   - signs it: with MAC_APP_IDENTITY (Developer ID Application, hardened runtime + timestamp) when
#     set, otherwise ad-hoc
#   - builds lldu-<version>-macos.pkg, an installer that puts lldu in /usr/local/bin (already on
#     the default PATH). Signed with MAC_INSTALLER_IDENTITY (Developer ID Installer) when set.
#   - notarizes + staples the pkg when both identities and NOTARY_APPLE_ID / NOTARY_TEAM_ID /
#     NOTARY_PASSWORD (app-specific password) are set
#   - zips the bare binary as lldu-<version>-macos.zip
#
#   scripts/build-dist-mac.sh                          # ad-hoc signed, finds the Release binary
#   scripts/build-dist-mac.sh -v v6.09.10 -b build/Release/lldu -o dist
#
# Output: dist/lldu-<version>-macos.pkg and dist/lldu-<version>-macos.zip

set -euo pipefail

app=lldu
bundle_id="com.landenlabs.$app"
root=$(cd "$(dirname "$0")/.." && pwd)
version=""
bin=""
outdir="$root/dist"

while getopts "v:b:o:" opt; do
    case $opt in
        v) version=$OPTARG ;;
        b) bin=$OPTARG ;;
        o) outdir=$OPTARG ;;
        *) echo "usage: $0 [-v version] [-b binary] [-o outdir]" >&2; exit 2 ;;
    esac
done

# Version: -v (e.g. the git tag) if it is numeric, otherwise the VERSION file.
version=${version#v}
if ! [[ $version =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    version=$(head -n 1 "$root/VERSION" | tr -d ' \r\n')
    version=${version#v}
fi

# 1. The Release binary
if [[ -z $bin ]]; then
    for c in "$root/build/Release/$app" "$root/DerivedData/Build/Products/Release/$app"; do
        if [[ -x $c ]]; then bin=$c; break; fi
    done
fi
[[ -n $bin && -x $bin ]] || { echo "No Release $app binary found (build Release first or pass -b)" >&2; exit 1; }
echo "Program: $bin"

archs=$(lipo -archs "$bin")
echo "Archs:   $archs"
[[ " $archs " == *" x86_64 "* && " $archs " =~ \ arm64e?\  ]] ||
    { echo "$bin is not universal (build with ARCHS=\"arm64 x86_64\")" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root/usr/local/bin" "$work/resources" "$outdir"
staged="$work/root/usr/local/bin/$app"
cp -X "$bin" "$staged"
chmod 755 "$staged"

# 2. Sign the binary
if [[ -n ${MAC_APP_IDENTITY:-} ]]; then
    echo "Signer:  $MAC_APP_IDENTITY"
    codesign --force --options runtime --timestamp --identifier "$bundle_id" --sign "$MAC_APP_IDENTITY" "$staged"
else
    echo "Signer:  ad-hoc (no MAC_APP_IDENTITY)"
    codesign --force --identifier "$bundle_id" --sign - "$staged"
fi
codesign --verify --strict --verbose=2 "$staged"
# Drop extended attributes (quarantine, provenance) so pkgbuild does not add ._ AppleDouble files.
xattr -cr "$work/root"

# 3. Installer package: component pkg + distribution (title, arch / OS checks, closing note)
pkgbuild --root "$work/root" --identifier "$bundle_id" --version "$version" \
    --install-location / --ownership recommended "$work/$app-component.pkg"

minos=$(vtool -show-build "$staged" 2>/dev/null | awk '$1 == "minos" { print $2; exit }' || true)
os_check=""
[[ -n $minos ]] && os_check="<allowed-os-versions><os-version min=\"$minos\"/></allowed-os-versions>"

cat > "$work/resources/conclusion.html" <<EOF
<html><body style="font-family: -apple-system, sans-serif; font-size: 13px">
<p><b>$app $version</b> is installed in <code>/usr/local/bin/$app</code>.</p>
<p>Open a new Terminal window and run <code>$app -?</code></p>
<p>To remove it:<br>
<code>sudo rm /usr/local/bin/$app</code><br>
<code>sudo pkgutil --forget $bundle_id</code></p>
<p><a href="https://landenlabs.com">https://landenlabs.com</a></p>
</body></html>
EOF

cat > "$work/distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>$app $version</title>
    <organization>com.landenlabs</organization>
    <domains enable_localSystem="true" enable_anywhere="false" enable_currentUserHome="false"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    $os_check
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <choices-outline>
        <line choice="default"><line choice="$bundle_id"/></line>
    </choices-outline>
    <choice id="default"/>
    <choice id="$bundle_id" visible="false"><pkg-ref id="$bundle_id"/></choice>
    <pkg-ref id="$bundle_id" version="$version" onConclusion="none">$app-component.pkg</pkg-ref>
</installer-gui-script>
EOF

name="$app-$version-macos"
pkg="$outdir/$name.pkg"
rm -f "$pkg"
sign_pkg=()
if [[ -n ${MAC_INSTALLER_IDENTITY:-} ]]; then
    sign_pkg=(--sign "$MAC_INSTALLER_IDENTITY" --timestamp)
fi
productbuild --distribution "$work/distribution.xml" --package-path "$work" \
    --resources "$work/resources" ${sign_pkg[@]+"${sign_pkg[@]}"} "$pkg"

# 4. Notarize (needs Developer ID signatures on both the binary and the pkg)
if [[ -n ${NOTARY_APPLE_ID:-} && -n ${NOTARY_TEAM_ID:-} && -n ${NOTARY_PASSWORD:-} ]]; then
    if [[ -n ${MAC_APP_IDENTITY:-} && -n ${MAC_INSTALLER_IDENTITY:-} ]]; then
        xcrun notarytool submit "$pkg" --apple-id "$NOTARY_APPLE_ID" --team-id "$NOTARY_TEAM_ID" \
            --password "$NOTARY_PASSWORD" --wait
        xcrun stapler staple "$pkg"
    else
        echo "warning: notarization skipped - needs MAC_APP_IDENTITY and MAC_INSTALLER_IDENTITY" >&2
    fi
fi

# 5. Zip of the bare (signed) binary for people who just want to copy it
zip="$outdir/$name.zip"
rm -f "$zip"
ditto -c -k --norsrc --noextattr --noqtn "$staged" "$zip"

echo "Built $pkg"
echo "Built $zip"
