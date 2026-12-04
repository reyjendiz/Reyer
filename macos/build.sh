#!/bin/sh
# Builds macos/dist/Reyer.app and macos/dist/Reyer-<version>-macos.dmg on a Mac with Xcode 26
# (Liquid Glass needs its SDK) and:
#   brew install mpv pkgconf dylibbundler
# libmpv and the libraries it needs are copied into the app, so it runs on Macs without Homebrew,
# from the macOS version it was built on.
set -eu
cd "$(dirname "$0")"

version=$(sed -n 's/^version = "\(.*\)"/\1/p' ../Cargo.toml | head -n 1)
# libmpv's headers and library from Homebrew (SwiftPM's pkg-config lookup misses them on some setups)
brew=$(brew --prefix)
flags="-c release -Xcc -I$brew/include -Xlinker -L$brew/lib"
swift build $flags
bin="$(swift build $flags --show-bin-path)/Reyer"

app=dist/Reyer.app
rm -rf dist
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin" "$app/Contents/MacOS/Reyer"
cp -R ../assets/backgrounds "$app/Contents/Resources/"
cp ../LICENSE "$app/Contents/Resources/"
sed "s/@VERSION@/$version/g" Info.plist > "$app/Contents/Info.plist"

# libmpv and everything it links to, next to each other in Frameworks
dylibbundler -of -b -cd -x "$app/Contents/MacOS/Reyer" -d "$app/Contents/Frameworks" -p @executable_path/../Frameworks/
# dylibbundler can add the same LC_RPATH twice, and dyld on macOS 15+ refuses such a library.
# Nothing needs it: every install name already starts with @executable_path.
for f in "$app"/Contents/Frameworks/*.dylib "$app/Contents/MacOS/Reyer"; do
    while otool -l "$f" | grep -q "path @executable_path/../Frameworks/ ("; do
        install_name_tool -delete_rpath @executable_path/../Frameworks/ "$f" 2>/dev/null || break
    done
done

iconset="$(mktemp -d)/Reyer.iconset"
mkdir -p "$iconset"
for s in 16 32 128 256 512; do
    sips -z $s $s ../assets/icon/reyer_1024.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) ../assets/icon/reyer_1024.png --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Reyer.icns"

# ad-hoc signature: Apple silicon runs no unsigned code
codesign --force --deep --sign - "$app"
echo "Built $app"

stage=$(mktemp -d)
cp -R "$app" "$stage/"
ln -s /Applications "$stage/Applications"
hdiutil create -volname Reyer -srcfolder "$stage" -ov -format UDZO "dist/Reyer-$version-macos.dmg" >/dev/null
echo "Built dist/Reyer-$version-macos.dmg"
