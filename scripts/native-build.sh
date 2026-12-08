#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
source native/deps.lock
[[ $(dpkg --print-architecture) == amd64 ]] || { echo 'Native dependency lock currently targets Debian amd64' >&2; exit 1; }
root=$PWD
source_dir="$root/artifacts/.native-src/ublksrv"
deps="$root/artifacts/.tools/native-deps"
output="$root/artifacts/.native"
mkdir -p "$source_dir" "$deps" "$output"
if [[ ! -d "$source_dir/.git" ]]; then git -C "$source_dir" init --quiet; fi
if ! git -C "$source_dir" cat-file -e "$ublksrv_revision^{commit}" 2>/dev/null; then
    git -C "$source_dir" fetch --quiet --depth 1 https://github.com/ublk-org/ublksrv.git "$ublksrv_revision"
fi
git -C "$source_dir" checkout --quiet "$ublksrv_revision"
(
    cd "$deps"
    [[ -f "liburing-dev_${liburing_version}_amd64.deb" ]] || apt-get download "liburing-dev=$liburing_version"
    [[ -f "liburing2_${liburing_version}_amd64.deb" ]] || apt-get download "liburing2=$liburing_version"
    printf '%s  %s\n' "$liburing_dev_sha256" "liburing-dev_${liburing_version}_amd64.deb" \
                      "$liburing_runtime_sha256" "liburing2_${liburing_version}_amd64.deb" | sha256sum --check --status
    dpkg-deb -x "liburing-dev_${liburing_version}_amd64.deb" root
    dpkg-deb -x "liburing2_${liburing_version}_amd64.deb" root
)
export CPPFLAGS="-I$deps/root/usr/include"
export LDFLAGS="-L$deps/root/usr/lib/x86_64-linux-gnu"
export PKG_CONFIG_PATH="$deps/root/usr/lib/x86_64-linux-gnu/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="$deps/root"
(
    cd "$source_dir"
    [[ -f configure ]] || autoreconf -fi
    ./configure --prefix="$output"
    make -C lib -j"${CETO_BUILD_JOBS:-4}"
)
cp "$source_dir/lib/.libs/libublksrv.so.0.0.0" "$output/libublksrv.so.0.next"
mv -f "$output/libublksrv.so.0.next" "$output/libublksrv.so.0"
ln -sfn libublksrv.so.0 "$output/libublksrv.so"
cp "$deps/root/usr/lib/x86_64-linux-gnu/liburing.so.2.9" "$output/liburing.so.2.next"
mv -f "$output/liburing.so.2.next" "$output/liburing.so.2"
ln -sfn liburing.so.2 "$output/liburing.so"
cc -std=c11 -O2 -g -Wall -Wextra -Werror -fPIC -shared -pthread \
    -I"$source_dir/include" -I"$deps/root/usr/include" native/ublk.c \
    -L"$output" -Wl,-rpath,'$ORIGIN',--disable-new-dtags -lublksrv -luring \
    -o "$output/libceto-ublk.so.next"
mv -f "$output/libceto-ublk.so.next" "$output/libceto-ublk.so"
sha256sum "$output"/*.so.* "$output/libceto-ublk.so" > "$output/sha256.txt"

mkdir -p "$output/licenses"
cp "$source_dir/LICENSE" "$output/licenses/ublksrv-LICENSE"
cp "$source_dir/COPYING.LGPL" "$output/licenses/ublksrv-COPYING.LGPL"
cp "$deps/root/usr/share/doc/liburing2/copyright" "$output/licenses/liburing-copyright"
{
    sed -n '/SPDX-FileCopyrightText/s@^// @@p' "$source_dir/include/nlohmann/json.hpp" | sort -u
    cat "$source_dir/LICENSE"
} > "$output/licenses/nlohmann-json-notices"
