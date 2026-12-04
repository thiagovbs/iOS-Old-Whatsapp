#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Darwin ]]; then
    echo "Este build requer macOS com o SDK iPhoneOS do Xcode." >&2
    exit 1
fi

root="$(cd "$(dirname "$0")" && pwd)"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/ipod-probe.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Payload/IPodProbe.app"
output="$root/build/IPodProbe.ipa"
extra=()
mode="${1:-}"

mkdir -p "$app" "$root/build"
plutil -lint "$root/Info.plist"
cp "$root/Info.plist" "$app/Info.plist"

if [[ "$mode" == "--qr" || "$mode" == "--link" ]]; then
    go_flags=()
    if [[ "$mode" == "--link" ]]; then
        output="$root/build/IPodProbe-Link.ipa"
        plutil -replace CFBundleIdentifier -string local.ipod.nativeprobe.link "$app/Info.plist"
        plutil -replace CFBundleDisplayName -string RetroZap "$app/Info.plist"
        plutil -replace CFBundleVersion -string 9 "$app/Info.plist"
        plutil -replace CFBundleShortVersionString -string 0.8.0 "$app/Info.plist"
        plutil -insert CFBundleIcons -xml '<dict><key>CFBundlePrimaryIcon</key><dict><key>CFBundleIconFiles</key><array><string>AppIcon60x60</string></array></dict></dict>' "$app/Info.plist"
        sips -z 120 120 "$root/RetroZap-icon.png" --out "$app/AppIcon60x60@2x.png" >/dev/null
        sips -z 180 180 "$root/RetroZap-icon.png" --out "$app/AppIcon60x60@3x.png" >/dev/null
        extra=(-DIPOD_LINK_CLIENT "$root/LinkViewController.m" -framework QuickLook
               -framework AVFoundation -framework ImageIO -framework CoreVideo -framework CoreMedia
               -framework LocalAuthentication -framework AVKit -framework PDFKit -framework SafariServices)
        go_flags=(-tags ipod_link)
    else
        output="$root/build/IPodProbe-QR.ipa"
        plutil -replace CFBundleIdentifier -string local.ipod.nativeprobe.qr "$app/Info.plist"
        plutil -replace CFBundleDisplayName -string 'Teste QR' "$app/Info.plist"
        extra=(-DIPOD_QR_PROBE)
    fi
    (
        cd "$root/qrengine"
        ditto "$(go env GOROOT)" "$stage/go"
        assembly="$stage/go/src/runtime/asm_arm64.s"
        awk -f "$root/ios12-procyield.awk" "$assembly" > "$assembly.new"
        mv "$assembly.new" "$assembly"
        export GOROOT="$stage/go" GOTOOLCHAIN=local
        GOOS=ios GOARCH=arm64 CGO_ENABLED=1 \
            CC="$(xcrun --sdk iphoneos --find clang)" \
            CGO_CFLAGS="-target arm64-apple-ios12.0 -isysroot \"$sdk\"" \
            CGO_LDFLAGS="-target arm64-apple-ios12.0 -isysroot \"$sdk\"" \
            "$GOROOT/bin/go" build -mod=readonly -buildmode=c-archive ${go_flags[@]+"${go_flags[@]}"} -o "$stage/qrengine.a" .
    )
    extra+=(-I "$stage" "$root/security_ios12.c" "$stage/qrengine.a"
           -framework CoreImage -framework CoreGraphics -framework QuartzCore -framework CoreFoundation
           -framework Security -lresolv)
fi

xcrun --sdk iphoneos clang \
    -target arm64-apple-ios12.0 -isysroot "$sdk" \
    -fobjc-arc -Wall -Wextra -framework UIKit -framework Foundation \
    "$root/main.m" ${extra[@]+"${extra[@]}"} -o "$app/IPodProbe"

if [[ "$mode" == "--qr" || "$mode" == "--link" ]]; then
    imports="$(xcrun nm -u "$app/IPodProbe")"
    if grep -Eq '(^|[[:space:]])_SecTrustCopyCertificateChain([[:space:]]|$)' <<< "$imports"; then
        echo "O executável ainda importa SecTrustCopyCertificateChain do sistema." >&2
        exit 1
    fi
    spin="$(GOROOT="$stage/go" GOTOOLCHAIN=local "$stage/go/bin/go" tool objdump \
        -s 'runtime\.procyieldAsm' "$app/IPodProbe")"
    if [[ -z "$spin" ]] || grep -Eqi 'CNTVCT_EL0|CNTFRQ_EL0|d53be0[0-5][0-9a-f]' <<< "$spin"; then
        echo "Não foi possível validar a rotina de espera do Go para iOS 12." >&2
        exit 1
    fi
fi

codesign --force --sign - --digest-algorithm=sha1,sha256 "$app"
codesign --verify --strict "$app"
xcrun lipo "$app/IPodProbe" -verify_arch arm64
minimum="$(xcrun otool -l "$app/IPodProbe" | awk '
    $1 == "cmd" { command = $2 }
    command == "LC_BUILD_VERSION" && $1 == "minos" { print $2 }
    command == "LC_VERSION_MIN_IPHONEOS" && $1 == "version" { print $2 }
')"
case "$minimum" in
    12.0|12.0.0) ;;
    *) echo "Versão mínima inesperada no binário: $minimum" >&2; exit 1 ;;
esac

ditto -c -k --keepParent "$stage/Payload" "$stage/IPodProbe.ipa"
unzip -tq "$stage/IPodProbe.ipa"
mv -f "$stage/IPodProbe.ipa" "$output"
printf '%s\n' "$output"
