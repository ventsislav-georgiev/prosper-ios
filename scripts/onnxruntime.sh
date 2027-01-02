#!/bin/bash
# #3696: Microsoft's ONNX Runtime for iOS into app/Frameworks (not in git). xcodegen runs it (project.yml), so CI
# needs no step of its own. It comes from Microsoft's NuGet package: their Swift package isn't out yet and the
# CocoaPods archive can't be fetched. Both the package and the framework in it are pinned by SHA-256.
# The framework's zip is kept in ~/Library/Caches: the package is 139 MB and every worktree needs it.
set -euo pipefail
# Stays at 1.28.0: from 1.29 on Microsoft's iOS builds report to Microsoft. Don't raise it without looking for that.
version=1.28.0
package=769d1d3ea8ab6cd69f737c9dd4d4462aa4ad0ccfa106eaf506efc40d7bead5db
framework=0299c13fb655fe8a23ad752fa049f78d6b983d905b101ba125fd2ccd4b69304d

cd "$(dirname "$0")/../app"
[ "$(cat Frameworks/onnxruntime.sha256 2>/dev/null)" = $framework ] && exit 0
is() { echo "$1  $2" | shasum -a 256 -c - >/dev/null 2>&1; }

cache="$HOME/Library/Caches/prosper-onnxruntime"
zip="$cache/$framework.zip"
if ! is $framework "$zip"; then
    tmp=$(mktemp -d)
    trap 'rm -f "$tmp/package" "$tmp/framework"; rmdir "$tmp"' EXIT
    curl -fsSL --retry 3 -o "$tmp/package" \
        "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/$version/microsoft.ml.onnxruntime.$version.nupkg"
    is $package "$tmp/package" || { echo "error: ONNX Runtime's package didn't match its checksum" >&2; exit 1; }
    unzip -p "$tmp/package" runtimes/ios/native/onnxruntime.xcframework.zip > "$tmp/framework"
    is $framework "$tmp/framework" || { echo "error: ONNX Runtime's framework didn't match its checksum" >&2; exit 1; }
    mkdir -p "$cache"
    mv "$tmp/framework" "$zip"
fi
rm -rf Frameworks
mkdir Frameworks
# The Mac app doesn't link it.
unzip -qo "$zip" -x '*maccatalyst*' -d Frameworks
found=0
grep -qaF events.data.microsoft.com Frameworks/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/onnxruntime || found=$?
[ $found = 1 ] || { echo "error: this ONNX Runtime may report to Microsoft (or its device library is missing)" >&2; exit 1; }
echo $framework > Frameworks/onnxruntime.sha256
