#!/bin/bash
# Builds the patched GTK 3 and VTE that the app uses into build/macos/prefix.
# Called by build.sh; can also be run on its own.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/common.sh"

GTK_VERSION=3.24.52
GTK_SHA256=80931fa472a77b9a164f6740e3c0b444fac6770054632d35a7ff9d679e5e7b9f
GTK_URL=https://download.gnome.org/sources/gtk/3.24/gtk-$GTK_VERSION.tar.xz
VTE_VERSION=0.84.3
VTE_SHA256=eb3cfccf16d394956ab3f339115aa20b0c736ffbd279daf980a660deb70f985d
VTE_URL=https://download.gnome.org/sources/vte/0.84/vte-$VTE_VERSION.tar.xz

fetch() { # url sha256
  local file="$DOWNLOADS/${1##*/}"
  if [ ! -f "$file" ] || ! echo "$2  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    say "Downloading ${1##*/}"
    curl -fL --proto '=https' --retry 3 -sS -o "$file.part" "$1"
    echo "$2  $file.part" | shasum -a 256 -c - >/dev/null || die "Checksum mismatch: $1"
    mv "$file.part" "$file"
  fi
}

# Unpacks and patches a tarball, unless that was already done with the same
# version and patches. Prints nothing; sets $changed.
unpack() { # name version sha256
  local name=$1 version=$2 dir="$WORK/src/$1"
  local stamp
  stamp=$( (echo "$version $3"; cat "$here/patches/$name"/*.patch) | shasum -a 256)
  changed=no
  if [ -f "$dir/.stamp" ] && [ "$(cat "$dir/.stamp")" = "$stamp" ]; then return; fi
  changed=yes
  say "Unpacking and patching $name $version"
  rm -rf "${WORK:?}/src/${name:?}" "${WORK:?}/obj/${name:?}"
  mkdir -p "$dir"
  tar xf "$DOWNLOADS/$name-$version.tar.xz" -C "$dir" --strip-components 1
  local p
  for p in "$here/patches/$name"/*.patch; do
    patch -d "$dir" -p1 -s --no-backup-if-mismatch < "$p" || die "Patch failed: $p"
  done
  echo "$stamp" > "$dir/.stamp"
}

build() { # name meson-args...
  local name=$1; shift
  local log="$WORK/$name.log"
  if [ ! -f "$WORK/obj/$name/build.ninja" ]; then
    say "Configuring $name"
    meson setup "$WORK/obj/$name" "$WORK/src/$name" --prefix="$PREFIX" --libdir=lib \
      --buildtype=release --wrap-mode=nofallback "$@" > "$log" 2>&1 || { tail -40 "$log"; die "$name: configure failed"; }
  fi
  say "Building $name"
  ninja -C "$WORK/obj/$name" install > "$log" 2>&1 || { grep -A8 -E 'error:|FAILED' "$log" | head -60; die "$name: build failed, see $log"; }
}

mkdir -p "$DOWNLOADS" "$WORK/src" "$WORK/obj"
fetch "$GTK_URL" "$GTK_SHA256"
fetch "$VTE_URL" "$VTE_SHA256"

unpack gtk "$GTK_VERSION" "$GTK_SHA256"
if [ "$changed" = yes ] || [ ! -f "$PREFIX/lib/libgtk-3.0.dylib" ]; then
  # Without introspection, tests and demos: only the libraries are needed.
  build gtk -Dquartz_backend=true -Dx11_backend=false -Dwayland_backend=false \
    -Dintrospection=false -Ddemos=false -Dexamples=false -Dtests=false \
    -Dbuiltin_immodules=all -Dprint_backends=file -Dcolord=no
  # VTE must be compiled against this GTK
  rm -rf "${WORK:?}/obj/vte"; rm -f "${PREFIX:?}/lib/libvte-2.91.dylib"
fi

unpack vte "$VTE_VERSION" "$VTE_SHA256"
if [ "$changed" = yes ] || [ ! -f "$PREFIX/lib/libvte-2.91.dylib" ]; then
  # fast_float, fmt and simdutf are bundled with the VTE tarball
  build vte -Dgtk3=true -Dgtk4=false -Dgir=false -Dvapi=false -Ddocs=false \
    -Dglade=false -D_systemd=false --force-fallback-for=fast_float,fmt,simdutf
fi
