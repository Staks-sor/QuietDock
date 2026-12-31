#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
cd "$(dirname "$0")/.."
rev=4c56c337e5f5ab658e9fe49706e817cba2ffb61d
root="$PWD"
mkdir -p Vendor Build
if [[ ! -e Vendor/Kernarium ]]; then
    git clone --no-checkout https://github.com/imxieyi/Kernarium.git Vendor/Kernarium
    git -C Vendor/Kernarium checkout --detach "$rev"
fi
cd Vendor/Kernarium
[[ $(git rev-parse HEAD) == "$rev" ]] || { echo "Ожидается Kernarium $rev. Существующий checkout сохранён."; exit 1; }
packages=.build/kernarium-xcframeworks
frameworks=(KRuntime_6_18_4K KosmicKrisp MesaEGL MesaGallium)
patch="$root/scripts/image-only.patch"
profile="$root/scripts/server.fragment"
profile_id=$(shasum -a 256 < "$profile" | cut -c1-12)
revision="$rev-compact1-$profile_id-$(shasum -a 256 < "$patch" | cut -d' ' -f1)"
if [[ -f "$root/Build/runtime-revision" ]] && [[ $(cat "$root/Build/runtime-revision") == "$revision" ]]; then
    ready=1
    for name in "${frameworks[@]}"; do
        [[ -x "$packages/$name.xcframework/ios-arm64/$name.framework/$name" ]] || ready=0
    done
    if [[ $ready == 1 ]]; then exit 0; fi
fi
if ! xcrun --sdk iphoneos metal --version >/dev/null 2>&1; then
    xcodebuild -downloadComponent MetalToolchain
    xcrun --sdk iphoneos metal --version
fi
if [[ -z ${QD_CASE_DIR:-} ]]; then
    # Use a private, grow-on-write, case-sensitive APFS volume for Kbuild.
    image="$root/Build/kbuild.sparsebundle"
    dir="$(cd "$(getconf DARWIN_USER_TEMP_DIR)" && pwd -P)/QuietDock-$(printf %s "$root" | shasum | cut -c1-12)"
    if [[ ! -e "$image" ]]; then
        hdiutil create -size 40g -type SPARSEBUNDLE -fs "Case-sensitive APFS" -volname QuietDockBuild "$image"
    fi
    if ! mount | grep -Fq " on $dir ("; then
        mkdir -p "$dir"
        hdiutil attach -nobrowse -mountpoint "$dir" "$image"
    fi
    printf '%s\n' "$dir" > "$root/Build/kernel-mount"
else
    dir=$(cd "$QD_CASE_DIR" && pwd -P)
fi
if [[ "$dir" == *" "* ]]; then echo "Путь к сборке ядра должен быть без пробелов"; exit 1; fi
# Kbuild and autotools resolve physical paths. Keep the project in place
# and build the pinned commit on the same case-sensitive volume as Linux.
if [[ "$root" == *" "* ]]; then
    if [[ ! -e "$dir/Kernarium" ]]; then
        git clone --no-checkout . "$dir/Kernarium"
        git -C "$dir/Kernarium" checkout --detach "$rev"
    fi
    cd "$dir/Kernarium"
    [[ $(git rev-parse HEAD) == "$rev" ]] || { echo "Ожидается Kernarium $rev"; exit 1; }
fi
line=kernel/mainline-6.18
conf="$line/source-location.conf"
if [[ ! -f $conf ]]; then printf 'UML_KERNEL_SOURCE_DIR=%s/linux\n' "$dir" > "$conf"; fi
grep -Fxq "UML_KERNEL_SOURCE_DIR=$dir/linux" "$conf" || { echo "Проверьте $conf. Файл сохранён без изменений."; exit 1; }
deps=dependencies
export CMAKE_BUILD_PARALLEL_LEVEL=${CMAKE_BUILD_PARALLEL_LEVEL:-4}
export UML_KERNEL_JOBS=${UML_KERNEL_JOBS:-4}
# The replay has a local Git suffix. Keep the upstream release IDs reserved
# for upstream bundles and select our own through the supported CMake inputs.
base_release="quietdock-${rev:0:12}"
out="$PWD/.build/kernel/artifacts"
for product in linux android; do
    release=$base_release
    build="$dir/build-$product"
    if [[ $product == linux ]]; then
        release="$base_release-$profile_id"
        build="$dir/build-qdserver"
    fi
    desc="$line/artifacts/accepted-4k.env"
    if [[ $product == android ]]; then desc="$line/artifacts/accepted-android-4k.env"; fi
    # Values from the pinned upstream tree.
    source "$desc"
    bundle="$out/$UML_KERNEL_ARTIFACT_FAMILY-arm64-4k-$release"
    if [[ $product == linux ]]; then linux_bundle=$bundle; else android_bundle=$bundle; fi
    if [[ -d "$bundle" ]]; then
        python3 kernel/common/artifacts/verify-kernel-artifact.py --artifact "$bundle" \
          --common-root "$PWD/kernel/common" --abi-metadata "$PWD/kernel/common/abi/identity.env" \
          --kernel-metadata "$PWD/$line/patches/metadata.env"
        continue
    fi
    if [[ -z ${prepared:-} ]]; then
        "$deps/prepare.sh" --product kernel-host-tools
        "$deps/prepare.sh" --archive-manifest dependencies/kernel-host-tools/archives.tsv
        "$deps/build-kernel-host-tools.sh"
        "$line/scripts/prepare-source.sh"
        prepared=1
    fi
    tools="$(brew --prefix llvm)/bin"
    export UML_KERNEL_CC="$tools/clang" UML_KERNEL_HOST_CC="$tools/clang"
    export UML_KERNEL_LD="$(command -v ld.lld)"
    (
        if [[ $product == linux ]]; then
            # Keep the upstream checkout and Android policy intact.
            stage=$(mktemp -d "$dir/QuietDockKernel.XXXXXX")
            trap 'rm -rf "$stage"' EXIT
            cp -R kernel "$stage/"
            cp "$profile" "$stage/$line/config/mainline.fragment"
            mkdir -p "$stage/.build"
            for input in dependencies .build/dependencies darwin scripts; do
                ln -s "$PWD/$input" "$stage/$input"
            done
            cd "$stage"
        fi
        "$line/build/build-kernel.sh" --product "$product" --build "$build"
        python3 "$line/build/publish-artifact.py" --product "$product" --source "$dir/linux" \
          --build "$build" --output-root "$out" --release-id "$release" \
          --objcopy "$tools/llvm-objcopy"
    )
done
"$deps/prepare.sh" --product ios-network
"$deps/build-ios-network.sh" --platform ios
"$deps/prepare.sh" --product apple-gpu-vulkan-experiment
# Mesa rebuilds PATH from the Python, Meson and Ninja directories. Keep
# Homebrew's parser tools visible there instead of falling back to Bison 2.3.
if [[ ${UML_MESA_PYTHON:-} == "$root/Build/env/bin/python3" ]]; then
    for tool in bison flex; do
        dest="$root/Build/env/bin/$tool"
        if [[ ! -e "$dest" ]]; then ln -s "$(brew --prefix "$tool")/bin/$tool" "$dest"; fi
    done
fi
"$deps/build-apple-gpu.sh" --platform ios
# The public release lacks the initramfs for generic desktop guests. The
# QuietDock guest uses the separate direct EROFS API with its own /opt/qd/init.
# Package a clean local commit, leaving both upstream checkouts untouched.
upstream=$PWD
fork="$dir/QuietDockRuntime-${revision: -12}"
if [[ ! -e "$fork" ]]; then
    git clone --no-checkout "$upstream" "$fork"
    git -C "$fork" checkout --detach "$rev"
fi
cd "$fork"
[[ -z $(git status --porcelain) ]] || { echo "Проверьте изменения в $fork"; exit 1; }
if [[ $(git rev-parse HEAD) == "$rev" ]]; then
    git apply --index "$patch"
    git -c user.name=QuietDock -c user.email=build@quietdock.invalid commit --no-gpg-sign \
      -m "Support a Linux runtime for direct EROFS images only"
fi
git -c diff.suppressBlankEmpty=true -c core.abbrev=7 diff "$rev" HEAD | cmp - "$patch"
mkdir -p .build
for input in dependencies kernel; do
    if [[ ! -e .build/$input ]]; then ln -s "$upstream/.build/$input" ".build/$input"; fi
done
Kernarium/scripts/package-ios-frameworks.sh --sdk device \
  --configure-arg -DQUIETDOCK_IMAGE_ONLY=ON \
  --configure-arg "-DUML_MAINLINE_618_KERNEL_ARTIFACT_DIR=$linux_bundle" \
  --configure-arg "-DUML_ANDROID17_KERNEL_ARTIFACT_DIR=$android_bundle" \
  --configure-arg -DUML_AOT_MODE=OFF \
  --configure-arg "-DCMAKE_CXX_FLAGS_RELEASE=-Os -DNDEBUG" \
  --configure-arg "-DCMAKE_OBJCXX_FLAGS_RELEASE=-Os -DNDEBUG" \
  --configure-arg "-DCMAKE_C_FLAGS_RELEASE=-Os -DNDEBUG" \
  --configure-arg "-DCMAKE_SHARED_LINKER_FLAGS_RELEASE=-Wl,-x,-unexported_symbol,_uml_arm64_gadget_*,-unexported_symbol,__Z*,-unexported_symbol,_epoxy_*"
for name in "${frameworks[@]}"; do
    framework="$packages/$name.xcframework"
    test -x "$framework/ios-arm64/$name.framework/$name"
    ditto "$framework" "$root/Vendor/Kernarium/$framework"
done
printf '%s\n' "$revision" > "$root/Build/runtime-revision"
