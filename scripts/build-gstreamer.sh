#!/bin/bash
# Build minimal x86_64 GLib 2.78.0 and GStreamer 1.24.4 (LGPL-only, with macOS applemedia
# VideoToolbox/AudioToolbox hardware decoders) from the CrossOver open-source tarball.
#
# Wine's winegstreamer.dll / winegstreamer.so uses these libraries to back Windows Media
# Foundation (for example H.264 video decoding through CLSID_CMSH264DecoderMFT).
# Only LGPL / permissive plugins are enabled (-Dgpl=disabled, -Dugly=disabled, -Dlibav=disabled).
#
# Usage: bash scripts/build-gstreamer.sh <stage>
#   prepare    stage clean copies of glib and gstreamer from crossover-sources-<CX_VER> and fetch
#              GLib's two Meson subprojects (pcre2 10.42 and gvdb at its pinned commit)
#   glib       configure, build and install x86_64 GLib 2.78.0 into <work>/build/gst
#   gstreamer  configure, build and install minimal x86_64 GStreamer 1.24.4 into <work>/build/gst
#   verify     check that key plugins (including vtdec_hw / atdec) load and no build path leaked
#   all        the four stages above, in order
#
# Environment:
#   SSFPLAY_WORK    work directory (default: <repo>/work)
#   SSFPLAY_PREFIX  neutral prefix compiled into binaries (default: /opt/ssfplay)
#   SSFPLAY_JOBS    parallel build jobs (default: number of CPUs)
#   CX_VER          CrossOver source release (default: 26.3.0)
set -euo pipefail

usage() {
  echo "Usage: bash $0 prepare|glib|gstreamer|verify|all"
}

STAGE="${1:-}"
case "$STAGE" in
  prepare|glib|gstreamer|verify|all) ;;
  *) usage; exit 1 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${SSFPLAY_WORK:-$ROOT/work}"
case "$WORK" in
  /*) ;;
  *) echo "[FAIL] SSFPLAY_WORK must be an absolute path"; exit 1 ;;
esac
case "$ROOT$WORK" in
  *[[:space:]]*) echo "[FAIL] the repository and work paths must not contain whitespace"; exit 1 ;;
esac

BUILD="$WORK/build"
MP="$WORK/macports"
CX_VER="${CX_VER:-26.3.0}"
CX_SRC="$BUILD/src/cx-$CX_VER/sources"
GST_WORK="$BUILD/gst-work"
GST_DL="$BUILD/gst-downloads"
DEST="$BUILD/gst"
PREFIX="${SSFPLAY_PREFIX:-/opt/ssfplay}"
PREFIX="${PREFIX%/}"
JOBS="${SSFPLAY_JOBS:-$(/usr/sbin/sysctl -n hw.ncpu)}"

# Pinned GLib 2.78.0 Meson subprojects (matching sources/glib/subprojects/{pcre2,gvdb}.wrap).
PCRE2_VER="10.42"
PCRE2_URL="https://github.com/PhilipHazel/pcre2/releases/download/pcre2-${PCRE2_VER}/pcre2-${PCRE2_VER}.tar.bz2"
PCRE2_SHA256="8d36cd8cb6ea2a4c2bb358ff6411b0c788633a2a45dabbf1aeb4b701d1b5e840"
PCRE2_PATCH_URL="https://wrapdb.mesonbuild.com/v2/pcre2_${PCRE2_VER}-2/get_patch"
PCRE2_PATCH_SHA256="350dc342b81a1611af43e5cc23f1b10453c7df51d5bb60ab9ee247daf03802bc"
GVDB_URL="https://gitlab.gnome.org/GNOME/gvdb.git"
GVDB_REV="0854af0fdb6d527a8d1999835ac2c5059976c210"

# Rewrite __FILE__ and debug paths so no build-machine path ends up in binaries.
PATHMAP_ARR=("-ffile-prefix-map=$WORK=/ssfplay/work" "-ffile-prefix-map=$ROOT=/ssfplay")
BUILD_PATHS=("$ROOT" "$WORK")
ROOT_REAL="$(cd "$ROOT" && pwd -P)"
WORK_REAL="$(cd "$WORK" && pwd -P)"
if [ "$WORK_REAL" != "$WORK" ]; then
  PATHMAP_ARR+=("-ffile-prefix-map=$WORK_REAL=/ssfplay/work"); BUILD_PATHS+=("$WORK_REAL")
fi
if [ "$ROOT_REAL" != "$ROOT" ]; then
  PATHMAP_ARR+=("-ffile-prefix-map=$ROOT_REAL=/ssfplay"); BUILD_PATHS+=("$ROOT_REAL")
fi

# Run a command with meson and ninja available (matching scripts/build-dxmt.sh).
with_build_tools() {
  if command -v meson >/dev/null 2>&1 && command -v ninja >/dev/null 2>&1; then
    "$@"
  elif command -v nix >/dev/null 2>&1; then
    nix shell nixpkgs#meson nixpkgs#ninja -c "$@"
  else
    echo "[FAIL] meson and ninja are required and not in PATH." >&2
    exit 1
  fi
}

need_prereqs() {
  [ -d "$CX_SRC/glib" ] && [ -d "$CX_SRC/gstreamer" ] \
    || { echo "[FAIL] CrossOver glib/gstreamer sources not found under $CX_SRC; run scripts/build-wine.sh fetch first"; exit 1; }
  [ -x "$MP/bin/pkg-config" ] \
    || { echo "[FAIL] MacPorts pkg-config not found at $MP/bin/pkg-config; run scripts/setup-macports.sh first"; exit 1; }
  /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null \
    || { echo "[FAIL] Rosetta 2 is required"; exit 1; }
}

fetch_checked() {  # fetch_checked <url> <dest file> <sha256>
  local url="$1" file="$2" want="$3" got
  if [ ! -s "$file" ]; then
    /usr/bin/curl -fL --retry 3 -o "$file.part" "$url"
    /bin/mv "$file.part" "$file"
  fi
  got="$(/usr/bin/shasum -a 256 "$file" | /usr/bin/cut -d' ' -f1)"
  [ "$got" = "$want" ] || {
    echo "[FAIL] sha256 mismatch for $file (expected $want, got $got)"; exit 1
  }
}

write_cross_file() {
  local cf="$GST_WORK/x86_64-darwin.ini"
  local pm_list="" p
  for p in "${PATHMAP_ARR[@]}"; do pm_list="$pm_list, '$p'"; done
  cat > "$cf" <<EOF
[binaries]
c = ['/usr/bin/clang', '-arch', 'x86_64']
cpp = ['/usr/bin/clang++', '-arch', 'x86_64']
objc = ['/usr/bin/clang', '-arch', 'x86_64']
objcpp = ['/usr/bin/clang++', '-arch', 'x86_64']
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = '$MP/bin/pkg-config'

[built-in options]
c_args = ['-O2', '-mmacosx-version-min=14.0', '-I$DEST/include', '-I$MP/include'${pm_list}]
cpp_args = ['-O2', '-mmacosx-version-min=14.0', '-I$DEST/include', '-I$MP/include'${pm_list}]
objc_args = ['-O2', '-mmacosx-version-min=14.0', '-I$DEST/include', '-I$MP/include'${pm_list}]
objcpp_args = ['-O2', '-mmacosx-version-min=14.0', '-I$DEST/include', '-I$MP/include'${pm_list}]
c_link_args = ['-arch', 'x86_64', '-mmacosx-version-min=14.0', '-L$DEST/lib', '-L$MP/lib']
cpp_link_args = ['-arch', 'x86_64', '-mmacosx-version-min=14.0', '-L$DEST/lib', '-L$MP/lib']
objc_link_args = ['-arch', 'x86_64', '-mmacosx-version-min=14.0', '-L$DEST/lib', '-L$MP/lib']
objcpp_link_args = ['-arch', 'x86_64', '-mmacosx-version-min=14.0', '-L$DEST/lib', '-L$MP/lib']

[host_machine]
system = 'darwin'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'

[properties]
needs_exe_wrapper = false
EOF
}

# Rewrite prefix=/opt/ssfplay -> prefix=$DEST in build-time .pc files only (never shipped),
# and strip -Wl,-rpath,${libdir} so Wine's winegstreamer.so never embeds a build-machine LC_RPATH.
fix_pc_prefix() {
  local pc
  for pc in "$DEST"/lib/pkgconfig/*.pc; do
    [ -f "$pc" ] || continue
    /usr/bin/sed -i '' -e "s|^prefix=$PREFIX$|prefix=$DEST|" -e 's|-Wl,-rpath,\${libdir}||g' "$pc"
  done
}

do_prepare() {
  echo "== prepare: GLib 2.78.0 + GStreamer 1.24.4 sources =="
  need_prereqs
  /bin/mkdir -p "$GST_WORK" "$GST_DL"
  if [ ! -d "$GST_WORK/glib-src" ]; then
    /bin/cp -c -R "$CX_SRC/glib" "$GST_WORK/glib-src" 2>/dev/null || /bin/cp -R "$CX_SRC/glib" "$GST_WORK/glib-src"
  fi
  if [ ! -d "$GST_WORK/gst-src" ]; then
    /bin/cp -c -R "$CX_SRC/gstreamer" "$GST_WORK/gst-src" 2>/dev/null || /bin/cp -R "$CX_SRC/gstreamer" "$GST_WORK/gst-src"
  fi

  # Apply Python 3.12+ gdbus-codegen patch if not already applied.
  local pf="$ROOT/patches/gstreamer/0001-glib-python312-no-distutils.patch"
  if ! ( cd "$GST_WORK/glib-src" && /usr/bin/patch -p1 -R --dry-run -s -f < "$pf" >/dev/null 2>&1 ); then
    ( cd "$GST_WORK/glib-src" && /usr/bin/patch -p1 -s -f --no-backup-if-mismatch < "$pf" )
    echo "  [applied] $(basename "$pf")"
  fi

  # Fetch and unpack pcre2-10.42 + Meson WrapDB patch.
  fetch_checked "$PCRE2_URL" "$GST_DL/pcre2-${PCRE2_VER}.tar.bz2" "$PCRE2_SHA256"
  fetch_checked "$PCRE2_PATCH_URL" "$GST_DL/pcre2_${PCRE2_VER}-2_patch.zip" "$PCRE2_PATCH_SHA256"
  if [ ! -f "$GST_WORK/glib-src/subprojects/pcre2-${PCRE2_VER}/meson.build" ]; then
    /bin/rm -rf "$GST_WORK/glib-src/subprojects/pcre2-${PCRE2_VER}"
    /usr/bin/tar -xjf "$GST_DL/pcre2-${PCRE2_VER}.tar.bz2" -C "$GST_WORK/glib-src/subprojects"
    /usr/bin/unzip -qo "$GST_DL/pcre2_${PCRE2_VER}-2_patch.zip" -d "$GST_WORK/glib-src/subprojects"
  fi

  # Fetch gvdb at pinned commit (sources/glib/subprojects/gvdb is empty in CrossOver tarball).
  if [ ! -f "$GST_WORK/glib-src/subprojects/gvdb/meson.build" ]; then
    /bin/rm -rf "$GST_WORK/glib-src/subprojects/gvdb"
    if [ -s "$GST_DL/gvdb-${GVDB_REV}.tar.gz" ]; then
      /bin/mkdir -p "$GST_WORK/glib-src/subprojects/gvdb"
      /usr/bin/tar -xzf "$GST_DL/gvdb-${GVDB_REV}.tar.gz" -C "$GST_WORK/glib-src/subprojects/gvdb" --strip-components=1
    else
      /usr/bin/git clone --no-checkout "$GVDB_URL" "$GST_WORK/glib-src/subprojects/gvdb"
      /usr/bin/git -C "$GST_WORK/glib-src/subprojects/gvdb" checkout --detach "$GVDB_REV"
      # Save an archive copy for corresponding source distribution.
      /usr/bin/git -C "$GST_WORK/glib-src/subprojects/gvdb" archive --format=tar.gz \
        --prefix="gvdb-${GVDB_REV}/" -o "$GST_DL/gvdb-${GVDB_REV}.tar.gz" "$GVDB_REV"
    fi
  fi

  write_cross_file
  echo "[OK] sources prepared in $GST_WORK"
}

do_glib() {
  echo "== glib: build & install x86_64 GLib 2.78.0 =="
  need_prereqs
  [ -f "$GST_WORK/x86_64-darwin.ini" ] || do_prepare
  local obj="$GST_WORK/glib-build" stage="$GST_WORK/glib-destdir"
  /bin/rm -rf "$obj" "$stage"
  with_build_tools /usr/bin/env \
    SSL_CERT_FILE=/etc/ssl/cert.pem \
    PKG_CONFIG="$MP/bin/pkg-config" \
    PKG_CONFIG_PATH="$MP/lib/pkgconfig:$MP/share/pkgconfig" \
    MACOSX_DEPLOYMENT_TARGET=14.0 \
    meson setup "$obj" "$GST_WORK/glib-src" \
      --cross-file "$GST_WORK/x86_64-darwin.ini" \
      --prefix="$PREFIX" \
      --buildtype=release \
      --wrap-mode=nodownload \
      -Dtests=false -Dnls=disabled -Dgtk_doc=false -Dman=false \
      -Ddtrace=false -Dsystemtap=false -Dxattr=false \
      -Dforce_fallback_for=pcre2 -Dpcre2:default_library=static
  with_build_tools ninja -C "$obj" -j"$JOBS"
  with_build_tools env DESTDIR="$stage" ninja -C "$obj" install >/dev/null
  /bin/mkdir -p "$DEST"
  /usr/bin/ditto "$stage$PREFIX" "$DEST"
  fix_pc_prefix
  echo "[OK] GLib installed to $DEST ($(PKG_CONFIG_PATH="$DEST/lib/pkgconfig" "$MP/bin/pkg-config" --modversion glib-2.0))"
}

do_gstreamer() {
  echo "== gstreamer: build & install minimal x86_64 GStreamer 1.24.4 (LGPL + applemedia) =="
  need_prereqs
  [ -f "$DEST/lib/pkgconfig/glib-2.0.pc" ] || { echo "[FAIL] GLib not installed in $DEST; run glib stage first"; exit 1; }
  local obj="$GST_WORK/gst-build" stage="$GST_WORK/gst-destdir"
  /bin/rm -rf "$obj" "$stage"
  local m4_bin="$MP/bin/gm4"
  [ -x "$m4_bin" ] || m4_bin="$(command -v m4)"
  PATH="$DEST/bin:$MP/bin:$PATH" M4="$m4_bin" with_build_tools /usr/bin/env \
    SSL_CERT_FILE=/etc/ssl/cert.pem \
    M4="$m4_bin" \
    PKG_CONFIG="$MP/bin/pkg-config" \
    PKG_CONFIG_PATH="$DEST/lib/pkgconfig:$MP/lib/pkgconfig:$MP/share/pkgconfig" \
    PKG_CONFIG_PATH_FOR_BUILD="$DEST/lib/pkgconfig:$MP/lib/pkgconfig:$MP/share/pkgconfig" \
    MACOSX_DEPLOYMENT_TARGET=14.0 \
    meson setup "$obj" "$GST_WORK/gst-src" \
      --cross-file "$GST_WORK/x86_64-darwin.ini" \
      --prefix="$PREFIX" \
      --buildtype=release \
      --wrap-mode=nodownload \
      --auto-features=disabled \
      -Dgpl=disabled \
      -Dtests=disabled -Dexamples=disabled -Dintrospection=disabled -Dnls=disabled \
      -Dorc=disabled -Ddoc=disabled -Dgtk_doc=disabled \
      -Dtools=enabled -Dbase=enabled -Dgood=enabled -Dbad=enabled \
      -Dugly=disabled -Dlibav=disabled -Ddevtools=disabled -Dges=disabled \
      -Drtsp_server=disabled -Dgst-examples=disabled -Dpython=disabled -Dsharp=disabled \
      -Drs=disabled -Dvaapi=disabled -Dtls=disabled -Dlibnice=disabled \
      -Dqt5=disabled -Dqt6=disabled -Dwebrtc=disabled \
      -Dbuild-tools-source=system \
      -Dgstreamer:coretracers=disabled -Dgstreamer:tools=enabled -Dgstreamer:check=disabled \
      -Dgst-plugins-base:app=enabled \
      -Dgst-plugins-base:audioconvert=enabled \
      -Dgst-plugins-base:audioresample=enabled \
      -Dgst-plugins-base:videoconvertscale=enabled \
      -Dgst-plugins-base:playback=enabled \
      -Dgst-plugins-base:typefind=enabled \
      -Dgst-plugins-base:rawparse=enabled \
      -Dgst-plugins-base:gl=enabled \
      -Dgst-plugins-base:gl_api=opengl \
      -Dgst-plugins-base:gl_platform=cgl \
      -Dgst-plugins-base:gl_winsys=cocoa \
      -Dgst-plugins-base:tools=disabled \
      -Dgst-plugins-good:matroska=enabled \
      -Dgst-plugins-good:isomp4=enabled \
      -Dgst-plugins-good:avi=enabled \
      -Dgst-plugins-good:wavparse=enabled \
      -Dgst-plugins-good:audioparsers=enabled \
      -Dgst-plugins-good:autodetect=enabled \
      -Dgst-plugins-good:deinterlace=enabled \
      -Dgst-plugins-good:videofilter=enabled \
      -Dgst-plugins-good:id3demux=enabled \
      -Dgst-plugins-good:apetag=enabled \
      -Dgst-plugins-bad:applemedia=enabled \
      -Dgst-plugins-bad:videoparsers=enabled \
      -Dgst-plugins-bad:gl=enabled
  PATH="$DEST/bin:$MP/bin:$PATH" M4="$m4_bin" with_build_tools ninja -C "$obj" -j"$JOBS"
  PATH="$DEST/bin:$MP/bin:$PATH" M4="$m4_bin" with_build_tools env DESTDIR="$stage" ninja -C "$obj" install >/dev/null
  /usr/bin/ditto "$stage$PREFIX" "$DEST"
  fix_pc_prefix

  # Install licence texts for every shipped GLib/GStreamer component.
  local lic="$DEST/share/licenses/gstreamer"
  /bin/mkdir -p "$lic"
  /bin/cp "$GST_WORK/glib-src/COPYING" "$lic/glib-COPYING"
  /bin/cp "$GST_WORK/glib-src/subprojects/pcre2-${PCRE2_VER}/LICENCE" "$lic/pcre2-LICENCE"
  /bin/cp "$GST_WORK/glib-src/subprojects/gvdb/COPYING" "$lic/gvdb-COPYING"
  /bin/cp "$GST_WORK/gst-src/LICENSE" "$lic/gstreamer-monorepo-LICENSE"
  /bin/cp "$GST_WORK/gst-src/subprojects/gstreamer/COPYING" "$lic/gstreamer-COPYING"
  /bin/cp "$GST_WORK/gst-src/subprojects/gst-plugins-base/COPYING" "$lic/gst-plugins-base-COPYING"
  /bin/cp "$GST_WORK/gst-src/subprojects/gst-plugins-good/COPYING" "$lic/gst-plugins-good-COPYING"
  /bin/cp "$GST_WORK/gst-src/subprojects/gst-plugins-bad/COPYING" "$lic/gst-plugins-bad-COPYING"
  echo "[OK] GStreamer installed to $DEST ($(PKG_CONFIG_PATH="$DEST/lib/pkgconfig" "$MP/bin/pkg-config" --modversion gstreamer-1.0))"
}

do_verify() {
  echo "== verify: GStreamer plugins & build-path hygiene =="
  [ -x "$DEST/bin/gst-inspect-1.0" ] || { echo "[FAIL] gst-inspect-1.0 missing in $DEST/bin"; exit 1; }
  local reg; reg="$(mktemp /tmp/gst-verify-reg.XXXXXX)"
  trap 'rm -f "$reg"' RETURN
  local el
  for el in vtdec_hw vtdec atdec h264parse matroskademux qtdemux videoconvert audioconvert audioresample decodebin capsfilter; do
    DYLD_LIBRARY_PATH="$DEST/lib:$MP/lib" \
    GST_PLUGIN_SYSTEM_PATH_1_0="$DEST/lib/gstreamer-1.0" \
    GST_REGISTRY_FORK=no \
    GST_REGISTRY_1_0="$reg" \
      "$DEST/bin/gst-inspect-1.0" "$el" >/dev/null \
      || { echo "[FAIL] GStreamer element missing or failed to load: $el"; exit 1; }
  done
  echo "  all required elements verified (including macOS VideoToolbox vtdec_hw & AudioToolbox atdec)"

  # Check that no build-machine path leaked into dylibs or plugins (other than MacPorts otool -L entries).
  local patterns=() p f total expected leaks=0
  for p in "${BUILD_PATHS[@]}"; do patterns+=(-e "$p"); done
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in *.pc|*.a) continue ;; esac
    local leak=0
    for p in "${BUILD_PATHS[@]}"; do
      total=$(( $(LC_ALL=C /usr/bin/grep -aoF -e "$p" "$f" | /usr/bin/wc -l || true) ))
      expected=$(( $(/usr/bin/otool -L "$f" 2>/dev/null | /usr/bin/sed 1d \
        | LC_ALL=C /usr/bin/grep -F -e "$MP/lib/" -e "$WORK_REAL/macports/lib/" \
        | LC_ALL=C /usr/bin/grep -F -e "$p" | /usr/bin/wc -l || true) ))
      if [ "$total" -gt "$expected" ]; then leak=1; fi
    done
    if [ "$leak" = 1 ]; then
      echo "  [LEAK] ${f#"$DEST"/}"
      leaks=$((leaks+1))
    fi
  done < <(LC_ALL=C /usr/bin/grep -rlF "${patterns[@]}" "$DEST/lib" 2>/dev/null || true)
  [ "$leaks" -eq 0 ] || { echo "[FAIL] $leaks file(s) under $DEST/lib leaked build-machine paths"; exit 1; }
  echo "[OK] verify passed (zero build-path leaks in $DEST/lib)"
}

case "$STAGE" in
  prepare) do_prepare ;;
  glib) do_glib ;;
  gstreamer) do_gstreamer ;;
  verify) do_verify ;;
  all) do_prepare; do_glib; do_gstreamer; do_verify ;;
esac
