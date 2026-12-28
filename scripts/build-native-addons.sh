#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles the native addons the VS Code server needs into ARM64 .node
# files for the Node that actually loads them on device.
#
# That Node is the Nix-provided glibc Node 24 (nodejs_24 in the seeded
# profile, NODE_MODULE_VERSION 137) running inside proot, so the DEFAULT
# target is glibc aarch64-linux-gnu: DT_NEEDED libc.so.6 and friends, which
# glibc ld.so can dlopen. The previous default, Bionic aarch64-linux-android
# via the NDK, produced libc.so/libm.so ELFs that glibc ld.so refuses --
# every addon here then failed to load (sqlite3 at server-main startup,
# node-pty taking the terminals with it, watcher dead, zeromq gone). Bionic
# remains available as an explicit legacy opt-in only:
#
#   NATIVE_ADDONS_TARGET=gnu      # glibc aarch64-linux-gnu (the default when
#                                 # an aarch64-linux-gnu-g++ is on PATH)
#   NATIVE_ADDONS_TARGET=android  # Bionic via NDK clang (explicit opt-in)
#   NATIVE_ADDONS_TARGET=auto     # gnu if a linux-gnu cross compiler is
#                                 # present, else android if an NDK is
#
# The Microsoft-published builds of these addons are already glibc for the
# right Node major (VS Code 1.141.2 targets Node 24), but are replaced here
# by recompiling the SAME versions against the pinned Node 24 headers, so
# every addon passes this script's own soname/alignment checks. Three
# addons are recompiled this way; @vscode/spdlog is replaced by a JavaScript
# implementation instead, for the reason given at its stage at the bottom.
# One more, zeromq, is built for an extension users install rather than for
# the server tree; its stage says why it lives here anyway.
#
# Compiles by invoking the cross compiler directly rather than going through
# node-gyp. node-gyp's generator injects host-specific flags (on macOS,
# -arch) that a cross clang/gcc rejects, and these addons are small enough
# that listing their sources costs less than fighting the generator.
#
#   ./scripts/build-native-addons.sh              # into assets/vscode-reh
#   OUTPUT_ROOT=/path/to/tree ./scripts/build-native-addons.sh
#   OUTPUT_ROOT=/path/to/tree ZEROMQ_OUTPUT=/path/to/zeromq ./scripts/build-native-addons.sh
#
# OUTPUT_ROOT moves the server addons only; zeromq still goes into this
# checkout's assets/usr/lib/node-addons/zeromq unless ZEROMQ_OUTPUT moves it too.
#
# Prerequisites for the gnu target: gcc-aarch64-linux-gnu /
# g++-aarch64-linux-gnu on PATH (apt-get install gcc-aarch64-linux-gnu
# g++-aarch64-linux-gnu), or single-program overrides NATIVE_ADDONS_CC /
# NATIVE_ADDONS_CXX (and NATIVE_ADDONS_STRIP / NATIVE_ADDONS_READELF). For
# the android target: Android NDK r27+ (ANDROID_NDK_HOME, or the Android
# Studio SDK). Either way CMake (on PATH, or under the Android SDK's
# cmake/) is needed for libzmq.
#
# Why not Nix's pkgsCross gcc? The vendored nix-build/ flake is a fork of
# nix-on-droid aimed at bootstrapping, not a general cross toolchain pin;
# depending on it from a shell script would couple every local addon build
# to a Nix evaluation, and the apt cross gcc is the toolchain whose glibc
# sysroot matches the sonames verify() below asserts. Nix remains the right
# tool for the runtime on device; the addons only need its ABI, which the
# pinned Node headers already describe.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
# Movable through a name of this script's own, never a generic WORK_DIR a shell
# may have exported for something else: this script deletes WORK_DIR/src/<pkg>.
WORK_DIR="${NATIVE_ADDONS_WORK_DIR:-$ROOT_DIR/.build/native-addons}"
OUTPUT_ROOT="${OUTPUT_ROOT:-$ROOT_DIR/android/app/src/main/assets/vscode-reh}"
# Not derived from OUTPUT_ROOT: that is the server tree, which can be redirected
# and which package-assets.sh replaces wholesale. This path is also the value of
# ZEROMQ_PREBUILD in Environment.kt, relative to filesDir.
ZEROMQ_OUTPUT="${ZEROMQ_OUTPUT:-$ROOT_DIR/android/app/src/main/assets/usr/lib/node-addons/zeromq}"

# FORK (vscodroid.nixos): the editor server runs the Nix-provided Node 24
# (nodejs_24 24.22.3 from the pinned nixos-26.05 import in
# nix-build/pkgs/default.nix; Node 22.2.0 from nixpkgs-for-bootstrap lacked
# module.registerHooks and server-main.js failed to instantiate on device),
# so addons are built for major 24. NODE_MODULE_VERSION moves with the
# major, and a different one gets every addon here rejected at load with no
# useful message: terminals stop working and the log says only that a
# module could not be loaded. The check at the end compares the major of
# these headers with the runtime marker (.libnode-version written by CI),
# so those two cannot drift apart silently; nothing here reads
# remote/.npmrc. VS Code 1.141.2 declares target 24.21.0; 24.22.3 is the
# same major (ABI 137) and the version the previous bundled nodejs-lts used.
NODE_VERSION="${NODE_VERSION:-24.22.3}"

# What node-v$NODE_VERSION-headers.tar.gz must hash to, for the version on the
# line above; move the two together. Recorded here rather than read from
# nodejs.org's SHASUMS256.txt, because that file and the archive it describes
# come from one host under one path prefix: together they say the bytes arrived
# intact and nothing about whose bytes they are. These headers define the ABI
# every addon here is compiled against, so a substituted archive is a
# substituted ABI.
#
# What it does not buy: the value was taken from nodejs.org once, by hand, and
# all it does is stop changing afterwards. SHASUMS256.txt is still read below,
# only to say whether a mismatch is a bad download or a pin left behind by a
# version bump.
NODE_HEADERS_SHA256="bc93bde109befc916a62348caae708a48f9550150d786398fea2d773607c18da"

# Which libc the addons are built for. Resolved in the toolchain section
# below; declared here so every later stage reads one name.
#   gnu     -> TARGET=aarch64-linux-gnu, glibc sonames, Nix Node loads them
#   android -> TARGET=aarch64-linux-android$API, Bionic (legacy opt-in)
TARGET_KIND="${NATIVE_ADDONS_TARGET:-auto}"

# Android-only knobs, set on the android path below and left empty there
# never: API is one level above the app's minSdk, which is 29, and on
# purpose: libc++'s headers pick the timed wait from this number, and at 29
# they pick the wall clock for every release (see cond-clockwait.c). The one
# call that costs on Android 10 is wrapped there, and the android verify()
# refuses any other name Bionic gained after $MIN_API, which is the check
# the compiler made when the two levels were equal. On the gnu path both are
# unused: glibc provides pthread_cond_clockwait since 2.30.
API=
MIN_API=

# 16 KB-aligned segments, kept on BOTH targets. It began as an Android 16
# requirement (NDK r28+ defaults to it, r27 does not, so passing it made the
# result independent of the installed NDK). On the gnu path it is no longer
# an Android-loader requirement -- these files are dlopen'ed by glibc ld.so
# inside proot, which is content with the kernel page size -- but it stays:
# GNU ld accepts max-page-size=16384 for aarch64, the alignment is harmless
# to a 4 KB or 16 KB kernel, and verify-android-elf.py's --tree sweep that
# checks the packaged server tree still asks 16 KB of every aarch64 ELF in
# it, .node files included. Dropping it here would fail that sweep for a
# cosmetic reason. verify() below asserts it on both paths.
PAGE_SIZE_FLAGS=(-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384)

# Every addon here links the C++ runtime statically (-static-libstdc++) and
# binds its own global symbols locally (-Wl,-Bsymbolic), on both targets.
# -static-libstdc++ is a GCC/clang driver flag on glibc toolchains too, and
# the cross sysroot ships the static archive, so keeping it means the addon
# carries no DT_NEEDED for any libstdc++ and cannot skew against the
# libstdc++.so.6 the Nix profile provides. -Bsymbolic is the reason it must
# stay beside it: the loader binds an addon's weak and undefined symbols to
# the first definition in the process, which already holds another copy of
# the C++ runtime (libc++_shared.so via libnode.so on Android; the Nix
# libstdc++.so.6 under glibc), so without -Bsymbolic one object can be built
# by the addon's code and destroyed by the runtime's. @parcel/watcher's
# std::regex was: free() aborted with "Pointer tag ... was truncated", the
# file watcher died on every unsubscribe that carried a glob, and after
# five restarts file watching stayed off until the server restarted.
# verify() fails the build if a runtime symbol is left to the loader (the
# Bionic __ndk1 names on the android path, any unexpected DT_NEEDED on gnu).
ADDON_LINK_FLAGS=(-static-libstdc++ -Wl,-Bsymbolic)

echo "=== Building native addons for ARM64 (target: ${NATIVE_ADDONS_TARGET:-auto}) ==="

# --- Toolchain -------------------------------------------------------------

# --- target selection --------------------------------------------------------
#
# auto: gnu when an aarch64-linux-gnu-g++ is on PATH (the CI runner after its
# apt step, any Debian/Ubuntu dev box), else android when an NDK is findable.
# Explicit NATIVE_ADDONS_TARGET=gnu|android always wins; anything else is an
# error rather than a guess, because the two targets' ELFs are mutually
# unloadable and a silent fallback is the original bug.
ndk_dir() {
    if [ -n "${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}" ]; then
        echo "${ANDROID_NDK_HOME:-$ANDROID_NDK_ROOT}"
    elif [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk" ]; then
        ls -d "$ANDROID_HOME/ndk/"* 2>/dev/null | sort -V | tail -1
    elif [ -d "$HOME/Library/Android/sdk/ndk" ]; then
        ls -d "$HOME/Library/Android/sdk/ndk/"* 2>/dev/null | sort -V | tail -1
    fi
}

if [ "$TARGET_KIND" = auto ]; then
    if command -v aarch64-linux-gnu-g++ >/dev/null 2>&1 \
        || [ -n "${NATIVE_ADDONS_CXX:-}" ] || [ -n "${NATIVE_ADDONS_CC:-}" ]; then
        TARGET_KIND=gnu
    elif [ -n "$(ndk_dir)" ]; then
        echo "  WARNING: no aarch64-linux-gnu cross compiler found; falling back" >&2
        echo "           to the legacy Bionic (android) target. Install" >&2
        echo "           gcc-aarch64-linux-gnu/g++-aarch64-linux-gnu for the" >&2
        echo "           glibc addons the Nix Node actually loads." >&2
        TARGET_KIND=android
    else
        echo "ERROR: no aarch64-linux-gnu-g++ on PATH and no Android NDK found." >&2
        echo "  Install the glibc cross toolchain:" >&2
        echo "    apt-get install gcc-aarch64-linux-gnu g++-aarch64-linux-gnu" >&2
        echo "  or set NATIVE_ADDONS_TARGET=android with ANDROID_NDK_HOME." >&2
        exit 1
    fi
fi

# ANDROID_NDK_ROOT as well, the way build-glibc-shim.sh, build-exec-trampoline.sh
# and build-claude-shim.sh take it and setup.sh accepts it: one variable honoured
# there and not here built the addons with a different NDK from the shims, or
# failed here after every download setup.sh had let through.
NDK_DIR=""
if [ "$TARGET_KIND" = gnu ]; then
    TARGET=aarch64-linux-gnu
    CC="${NATIVE_ADDONS_CC:-${CC:-aarch64-linux-gnu-gcc}}"
    CXX="${NATIVE_ADDONS_CXX:-${CXX:-aarch64-linux-gnu-g++}}"
    STRIP="${NATIVE_ADDONS_STRIP:-aarch64-linux-gnu-strip}"
    READELF="${NATIVE_ADDONS_READELF:-aarch64-linux-gnu-readelf}"
    # The host binutils strip/readelf are multi-target on Debian/Ubuntu and
    # read aarch64 objects fine; the prefixed names are preferred (they are
    # what gcc-aarch64-linux-gnu installs) but not required.
    command -v "$STRIP" >/dev/null 2>&1 || STRIP=strip
    command -v "$READELF" >/dev/null 2>&1 || READELF=readelf
    [ -n "$(command -v "$CC" 2>/dev/null || true)" ] || [ -x "$CC" ] || {
        echo "ERROR: glibc cross C compiler not found: $CC" >&2
        echo "  apt-get install gcc-aarch64-linux-gnu, or set NATIVE_ADDONS_CC." >&2
        exit 1
    }
    [ -n "$(command -v "$CXX" 2>/dev/null || true)" ] || [ -x "$CXX" ] || {
        echo "ERROR: glibc cross C++ compiler not found: $CXX" >&2
        echo "  apt-get install g++-aarch64-linux-gnu, or set NATIVE_ADDONS_CXX." >&2
        echo "  (NATIVE_ADDONS_TARGET=android builds the legacy Bionic addons.)" >&2
        exit 1
    }
    command -v "$STRIP" >/dev/null 2>&1 || [ -x "$STRIP" ] || {
        echo "ERROR: strip not found ($STRIP)" >&2; exit 1;
    }
    command -v "$READELF" >/dev/null 2>&1 || [ -x "$READELF" ] || {
        echo "ERROR: readelf not found ($READELF)" >&2; exit 1;
    }
elif [ "$TARGET_KIND" = android ]; then
    TARGET=aarch64-linux-android
    API=30
    MIN_API=29
    NDK_DIR="$(ndk_dir)"
    [ -n "$NDK_DIR" ] || {
        echo "ERROR: Cannot find Android NDK. Set ANDROID_NDK_HOME." >&2; exit 1;
    }
    [ -d "$NDK_DIR" ] || { echo "ERROR: NDK not at $NDK_DIR" >&2; exit 1; }

    HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
    TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/$HOST_TAG"
    # Google ships no darwin-arm64 or linux-aarch64 host toolchain; on Apple
    # Silicon the x86_64 one runs under Rosetta.
    [ -d "$TOOLCHAIN" ] || TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/darwin-x86_64"
    [ -d "$TOOLCHAIN" ] || TOOLCHAIN="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64"
    [ -d "$TOOLCHAIN" ] || { echo "ERROR: no NDK host toolchain in $NDK_DIR" >&2; exit 1; }

    CXX="$TOOLCHAIN/bin/$TARGET$API-clang++"
    CC="$TOOLCHAIN/bin/$TARGET$API-clang"
    STRIP="$TOOLCHAIN/bin/llvm-strip"
    READELF="$TOOLCHAIN/bin/llvm-readelf"
    [ -x "$CXX" ] || { echo "ERROR: $CXX not found" >&2; exit 1; }
else
    echo "ERROR: unknown NATIVE_ADDONS_TARGET='$TARGET_KIND' (want gnu, android or auto)" >&2
    exit 1
fi

# libzmq is the one dependency here with a CMake build. The runner has cmake on
# PATH; an Android Studio install often has it only inside the SDK.
CMAKE="$(command -v cmake || true)"
if [ -z "$CMAKE" ]; then
    for sdk in "${ANDROID_HOME:-}" "$HOME/Library/Android/sdk"; do
        [ -n "$sdk" ] && [ -d "$sdk/cmake" ] || continue
        CMAKE="$(ls -d "$sdk/cmake/"*/bin/cmake 2>/dev/null | sort -V | tail -1 || true)"
        [ -n "$CMAKE" ] && break
    done
fi
[ -n "$CMAKE" ] && [ -x "$CMAKE" ] || {
    echo "ERROR: CMake not found. Install it, or add the Android SDK's cmake package." >&2
    exit 1
}

if [ "$TARGET_KIND" = android ]; then
    echo "  NDK    : $NDK_DIR"
    echo "  target : $TARGET$API (Bionic, legacy)"
else
    echo "  target : $TARGET (glibc, for the Nix Node in proot)"
fi
echo "  node   : v$NODE_VERSION headers"
echo "  output : $OUTPUT_ROOT"
echo "  zeromq : $ZEROMQ_OUTPUT"
echo "  cmake  : $CMAKE"

# --- Node headers ----------------------------------------------------------

mkdir -p "$WORK_DIR"

# A sidecar written by an earlier run outlives the code that wrote it and sits
# here naming an expected value nothing reads. Swept before the block below
# rather than inside it: the state that holds one is a work directory warm
# enough to skip that block entirely, so a sweep in there would never meet a
# sidecar. Unlike download-npm.sh's work directory this one is in no CI cache
# path, so it is a local checkout that keeps one between runs. Globbed for the
# same reason as there: the ones on disk carry version names this build no
# longer uses.
rm -f "$WORK_DIR"/node-*-headers.tar.gz.sha256

NODE_INCLUDE="$WORK_DIR/node-v$NODE_VERSION/include/node"
if [ ! -d "$NODE_INCLUDE" ]; then
    echo ""
    echo "Downloading Node v$NODE_VERSION headers..."
    # Downloaded to a file rather than piped into tar, because a pipe leaves
    # nothing to hash. These headers define the ABI every addon here is compiled
    # against, so a substituted archive is a substituted ABI -- and this was the
    # last fetch in the tree still taking bytes on trust after every other one
    # was made to verify.
    #
    # Same shape as download-npm.sh: the expected value is the digest this
    # repository pins, which is also the answer offline and on a cold cache
    # alike. That is what the sidecar beside the cache used to buy, and why it
    # is gone: two records of one expected value is one record too many.
    HEADERS_TARBALL="node-v$NODE_VERSION-headers.tar.gz"
    HEADERS_PATH="$WORK_DIR/$HEADERS_TARBALL"
    [ -f "$HEADERS_PATH" ] || curl -fsSL --show-error \
        "https://nodejs.org/dist/v$NODE_VERSION/$HEADERS_TARBALL" -o "$HEADERS_PATH"

    published=$(curl -sL "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" 2>/dev/null \
        | awk -v f="$HEADERS_TARBALL" '$2 == f { print $1; exit }' || true)
    if [ -n "$published" ] && [ "$published" != "$NODE_HEADERS_SHA256" ]; then
        echo "  WARNING : nodejs.org does not agree with the pinned digest" >&2
        echo "    pinned    : $NODE_HEADERS_SHA256" >&2
        echo "    published : $published" >&2
        echo "    If NODE_VERSION moved, update NODE_HEADERS_SHA256 to match." >&2
    fi
    actual=$( (sha256sum "$HEADERS_PATH" 2>/dev/null || shasum -a 256 "$HEADERS_PATH") | cut -d' ' -f1)
    if [ "$actual" != "$NODE_HEADERS_SHA256" ]; then
        # Left on disk, unlike before. With the expected value coming from
        # upstream a mismatch meant a damaged download; now it just as easily
        # means the pin is behind NODE_VERSION, in which case this is the right
        # archive and deleting it changes nothing but the download time.
        echo "  ERROR: $HEADERS_TARBALL does not match the pinned digest" >&2
        echo "    pinned    : $NODE_HEADERS_SHA256" >&2
        echo "    downloaded: $actual" >&2
        echo "    Remove $HEADERS_PATH to refetch it." >&2
        exit 1
    fi
    echo "  sha256  : matches the pinned digest"
    tar xz -C "$WORK_DIR" -f "$HEADERS_PATH"
fi
[ -d "$NODE_INCLUDE" ] || { echo "ERROR: headers missing at $NODE_INCLUDE" >&2; exit 1; }

# --- Build -----------------------------------------------------------------

# The comment on NODE_VERSION above promises a check comparing these headers
# against the runtime actually shipped; this is that check. An earlier form of
# it never ran in CI at all - both workflows built addons before fetching the
# runtime, and the missing-binary branch was a warning - so this one fails
# closed and reads the version marker (.libnode-version) CI writes into
# jniLibs; in the Nix build that marker declares the major of the Nix Node
# that will load these addons in proot (24.22.3 matches the seeded
# profile's nodejs_24 24.22.3 -- same major, same NODE_MODULE_VERSION 137).
# The comparison is major-only on
# purpose: NODE_MODULE_VERSION, which is what actually breaks addon loading,
# moves with the major, and a full-triple match would fail builds over a
# harmless patch bump.
JNILIBS="$ROOT_DIR/android/app/src/main/jniLibs/arm64-v8a"
runtime_version=""
if [ -f "$JNILIBS/.libnode-version" ]; then
    runtime_version=$(cat "$JNILIBS/.libnode-version")
elif [ -f "$JNILIBS/libnode.so" ]; then
    # A libnode.so from before the marker existed: read process.version out of
    # the binary itself.
    runtime_version=$(strings -n 6 "$JNILIBS/libnode.so" 2>/dev/null \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 | tr -d v || true)
fi
if [ -z "$runtime_version" ]; then
    echo "ERROR: no Node runtime version to pair against ($JNILIBS)." >&2
    echo "  CI writes .libnode-version there (see build-nix-full.yml); locally" >&2
    echo "  run scripts/download-node.sh. These addons must be built against" >&2
    echo "  the headers of the runtime that will load them." >&2
    exit 1
fi
if [ "${runtime_version%%.*}" != "${NODE_VERSION%%.*}" ]; then
    echo "ERROR: headers are for v$NODE_VERSION but the bundled runtime is v$runtime_version" >&2
    echo "  A major mismatch changes NODE_MODULE_VERSION and every addon here is" >&2
    echo "  rejected at load with no useful message. Fix NODE_VERSION or re-run" >&2
    echo "  scripts/download-node.sh before building addons." >&2
    exit 1
fi
echo "  runtime: v$runtime_version (major matches v$NODE_VERSION headers)"

# check_pair <name> <native-version> <package.json>: the .node built here must
# ship beside the SAME JS the version was chosen for. Between prerelease
# versions the private binding surface moves, so a silent mismatch is a
# runtime failure on device, not a build failure here.
check_pair() {
    local name=$1 native=$2 pkg_json=$3
    if [ ! -f "$pkg_json" ]; then
        # Fail closed: an addon built with no JS beside it is exactly the
        # unpaired state this gate exists to prevent. Fetch the server tree
        # first.
        echo "ERROR: $name JS not present at $pkg_json; cannot verify pairing" >&2
        return 1
    fi
    local js
    js=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['version'])" "$pkg_json")
    if [ "$js" != "$native" ]; then
        echo "ERROR: $name native is built from $native but the shipped JS is $js" >&2
        echo "  Align the fetch version in this script with the tree before shipping." >&2
        return 1
    fi
    echo "  pairing: $name JS matches native ($js)"
}

# pack_pinned <package> <version> <sha256> <dest.tgz>
#   -> the registry tarball at <dest.tgz>, matching the digest this checkout states
#
# The addons here, and the node-addon-api headers compiled into them,
# were the only downloads in this repository with no digest this checkout
# states. Everything else is anchored: the Node headers above, the Node tarball
# in download-npm.sh, all five VSIXs in download-extensions.sh, and the Termux
# and Alpine packages through a signed index. Each of those carries the same
# reasoning, and it applies hardest here: these tarballs are C++ that gets
# compiled into `.node` files that ship in every APK, load into the server
# or extension host process, and pass every ELF gate whatever they contain. `npm pack` and
# `npm install` both check the tarball against the registry's own integrity
# value, which proves the bytes arrived and nothing about whose bytes they are
# -- the same "serve and certify" gap the comments above describe.
#
# The tarball is kept rather than deleted after unpacking, and re-hashed on
# every run, so a cached source directory is verified again rather than trusted
# for having been verified once. That is what termux_download_packages does with
# a cached .deb, and for the same reason: nothing here can tell a file this
# script wrote from one left by anything else with write access to .build.
#
# `npm pack` writes <name>-<version>.tgz into the working directory, so it runs
# in a scratch directory of its own: packing beside a tarball that is already
# there would leave two for the move below to choose between.
pack_pinned() {
    local pkg=$1 version=$2 expected=$3 dest=$4

    if [ ! -f "$dest" ]; then
        # Resolved before the cd below, so a relative NATIVE_ADDONS_WORK_DIR
        # (the script accepts one) still names the same file from inside the
        # scratch dir.
        local dest_abs scratch
        dest_abs="$(cd "$(dirname "$dest")" && pwd)/$(basename "$dest")"
        scratch=$(mktemp -d "$WORK_DIR/pack.XXXXXX")
        ( cd "$scratch" && npm pack "$pkg@$version" --quiet >/dev/null && mv ./*.tgz "$dest_abs" )
        rm -rf "$scratch"
    fi

    local actual
    actual=$( (sha256sum "$dest" 2>/dev/null || shasum -a 256 "$dest") | cut -d' ' -f1)
    if [ "$actual" != "$expected" ]; then
        # Removed, so a rerun refetches rather than measuring the same bad file.
        rm -f "$dest"
        echo "ERROR: $pkg@$version does not match the digest this checkout states" >&2
        echo "  expected: $expected" >&2
        echo "  got     : $actual" >&2
        echo "  Either the version constant moved without its digest, or the" >&2
        echo "  registry is serving different bytes under the same version." >&2
        return 1
    fi
}

# fetch <package> <version> <sha256> <node-addon-api version> <its sha256>
#   -> echoes the unpacked source directory
#
# node-addon-api is pinned per package because it supplies napi.h and therefore
# shapes the compiled ABI surface, and each package declares a different caret
# range: floating inside one meant the addon's ABI could move without any
# version in this repository changing. Pinned by digest as well as by version,
# and fetched the way the addon itself is: it was `npm install`ed by version
# alone, which left the one input compiled into every addon anchored to
# nothing this checkout states while the paragraph above claimed everything
# was. Unpacked on every run rather than behind a napi.h guard, so a directory
# left by that install is replaced by the verified tarball rather than kept.
fetch() {
    local pkg=$1 version=$2 expected=$3 addon_api=$4 addon_api_expected=$5
    local dir="$WORK_DIR/src/${pkg//\//_}-$version"
    local tgz="$dir/source.tgz"
    local api_tgz="$dir/node-addon-api.tgz"
    local api_dir="$dir/node_modules/node-addon-api"

    if [ ! -f "$tgz" ]; then
        rm -rf "$dir"
        mkdir -p "$dir"
    fi
    pack_pinned "$pkg" "$version" "$expected" "$tgz" || return 1

    # Unpacked over a cleared directory on every run, keeping only the two
    # tarballs pack_pinned re-hashes. Behind a package.json guard, an edited or
    # half-extracted source file beside a verified tarball was compiled as it
    # stood, which is the trust the paragraph above pack_pinned says this avoids.
    find "$dir" -mindepth 1 -maxdepth 1 ! -name source.tgz ! -name node-addon-api.tgz -exec rm -rf {} +
    ( cd "$dir" && tar xzf source.tgz --strip-components=1 )

    # node-addon-api supplies napi.h; nothing else is needed to link. Unpacked
    # under node_modules by hand rather than written into a package.json that
    # check_pair reads.
    pack_pinned node-addon-api "$addon_api" "$addon_api_expected" "$api_tgz" || return 1
    rm -rf "$api_dir"
    mkdir -p "$api_dir"
    tar xzf "$api_tgz" -C "$api_dir" --strip-components=1

    echo "$dir"
}

# compile <src-dir> <out.node> <sources...> -- <extra compiler flags...>
compile() {
    local src=$1 out=$2; shift 2
    local sources=() flags=()
    local seen_sep=0
    for arg in "$@"; do
        if [ "$arg" = "--" ]; then seen_sep=1; continue; fi
        if [ "$seen_sep" -eq 0 ]; then sources+=("$src/$arg"); else flags+=("$arg"); fi
    done

    mkdir -p "$(dirname "$out")"
    "$CXX" \
        -shared -fPIC -std=c++17 -O2 \
        "${ADDON_LINK_FLAGS[@]}" \
        "${PAGE_SIZE_FLAGS[@]}" \
        -DNAPI_VERSION=9 \
        -I"$NODE_INCLUDE" \
        -I"$src/node_modules/node-addon-api" \
        "${flags[@]}" \
        -o "$out" \
        "${sources[@]}"
    "$STRIP" "$out"
}

# verify <out.node>: the ELF must be loadable by the runtime named by
# TARGET_KIND, or fail the build here rather than surface as a dlopen error
# or an abort on a user's device. The two targets assert opposite things
# about DT_NEEDED, which is the whole point of the split:
#
#   android (legacy): verify-android-elf.py -- every DT_NEEDED resolvable by
#     Bionic/bundled names, 16 KB LOAD alignment, no foreign PT_INTERP --
#     plus no __ndk1 libc++ symbol left to the loader and no strong
#     reference to a Bionic symbol gained after $MIN_API.
#   gnu (default): the INVERSE. verify-android-elf.py refuses glibc, and
#     glibc is exactly what these files must now be. Assert instead:
#       * e_machine is AArch64;
#       * DT_NEEDED is a non-empty subset of the sonames the Nix glibc
#         profile provides, and includes libc.so.6 -- a .node with no
#         libc.so.6 came out of a -nostdlib or Bionic/musl accident;
#       * no Bionic soname (libc.so, libm.so, ...) anywhere in DT_NEEDED;
#       * no __ndk1 symbol (Bionic libc++ contamination -- with
#         -static-libstdc++ a gnu addon has no business naming it) and no
#         Bionic-versioned UND symbol (@LIBC_Q/@LIBC_R/...);
#       * no PT_INTERP: a .node is dlopen'ed, never exec'ed; an INTERP
#         would mean an executable for some other loader;
#       * LOAD segments aligned to at least 16 KB (PAGE_SIZE_FLAGS; see
#         its comment for why this survives the move to glibc).
#     Deliberately NOT asserted: a GLIBC_ symbol-version ceiling. The Nix
#     profile's glibc is newer than the runner's cross sysroot glibc in
#     every configuration CI builds today, and a ceiling would have to move
#     with both pins; DT_NEEDED + symbol-set checks catch the failure that
#     actually bites (wrong loader family), a version ceiling would mostly
#     catch version bumps. Flagged as a residual risk in the report.
verify() {
    local out=$1 name=$2

    if [ "$TARGET_KIND" = android ]; then
        # Shared with download-node.sh rather than reimplemented against the
        # NDK's readelf: an addon and the runtime that loads it have to agree
        # about what "loads on Android" means, and two copies drift.
        python3 "$SCRIPT_DIR/verify-android-elf.py" "$out" || return 1

        # A relocation that names a libc++ symbol is one the loader will bind
        # to whichever copy it finds first (see ADDON_LINK_FLAGS). The output
        # is read in full before counting: grep -q would close the pipe early
        # and, under pipefail, report a match as the pipeline's failure.
        local relocs loose
        relocs=$("$READELF" -rW "$out") || return 1
        loose=$(printf '%s\n' "$relocs" | grep -c '__ndk1' || true)
        if [ "$loose" -ne 0 ]; then
            echo "  ERROR: $name leaves $loose libc++ symbols to the dynamic loader;" \
                "it must link with ADDON_LINK_FLAGS" >&2
            return 1
        fi

        # Bionic versions each export by the release that added it: LIBC_Q is
        # API 29, LIBC_R is 30, and so on up the alphabet. A strong reference
        # to anything after $MIN_API's letter fails dlopen on that release; a
        # weak one resolves to null there and is the caller's to test. [R-Z]
        # is everything after Q: a literal, right for a MIN_API of 29 and to
        # be revisited with it.
        local late
        late=$("$READELF" --dyn-syms -W "$out" \
            | awk '$5 == "GLOBAL" && $7 == "UND" && $8 ~ /@LIB[A-Z]*_[R-Z]$/ {print $8}') || return 1
        if [ -n "$late" ]; then
            echo "  ERROR: $name needs what Bionic gained after API $MIN_API:" $late >&2
            return 1
        fi
        printf '  ok   %-24s %8s bytes\n' "$name" "$(wc -c < "$out" | tr -d ' ')"
        return 0
    fi

    # --- gnu ---------------------------------------------------------------
    local header needed lib bad dynsyms worst
    header=$("$READELF" -hW "$out") || return 1
    if ! printf '%s\n' "$header" | grep -q 'Machine:.*AArch64'; then
        echo "  ERROR: $name is not AArch64:" >&2
        printf '%s\n' "$header" | grep -E 'Class:|Machine:' >&2 || true
        return 1
    fi

    # DT_NEEDED sonames: readelf -d prints "(NEEDED)  Shared library: [x]".
    needed=$("$READELF" -dW "$out" \
        | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p') || return 1
    if ! printf '%s\n' "$needed" | grep -qx 'libc.so.6'; then
        echo "  ERROR: $name does not link libc.so.6 (DT_NEEDED: $(printf '%s' "$needed" | tr '\n' ' '));" >&2
        echo "         a glibc addon for the Nix Node must, or it came from the wrong libc" >&2
        return 1
    fi
    for lib in $needed; do
        case "$lib" in
            libc.so.6|libm.so.6|libdl.so.2|libpthread.so.0|librt.so.1|\
            libresolv.so.2|libstdc++.so.6|libgcc_s.so.1|ld-linux-aarch64.so.1)
                ;;
            libc.so|libm.so|libdl.so|liblog.so|libandroid.so|libstdc++.so)
                echo "  ERROR: $name links Bionic $lib; glibc ld.so cannot dlopen it" >&2
                return 1
                ;;
            *)
                echo "  ERROR: $name has unexpected DT_NEEDED $lib (not a Nix-glibc soname)" >&2
                return 1
                ;;
        esac
    done

    # Bionic contamination in the symbol table: __ndk1 (libc++) or a
    # Bionic-versioned UND name (@LIBC_Q, @LIBC_R, ...). glibc versions look
    # like GLIBC_2.17 / GLIBCXX_3.4 and do not match.
    dynsyms=$("$READELF" --dyn-syms -W "$out") || return 1
    bad=$(printf '%s\n' "$dynsyms" | grep -E '__ndk1|__android_|@LIB[A-Z]+_[A-Z]' || true)
    if [ -n "$bad" ]; then
        echo "  ERROR: $name references Bionic symbols:" >&2
        printf '%s\n' "$bad" >&2
        return 1
    fi

    # No PT_INTERP: dlopen'ed, not exec'ed (see header comment).
    if "$READELF" -lW "$out" | grep -q 'INTERP'; then
        echo "  ERROR: $name has a PT_INTERP; a .node addon must be a plain shared object" >&2
        return 1
    fi

    # LOAD alignment >= 16 KB. readelf -l LOAD lines end with the Align value,
    # printed in hex (0x4000) by GNU readelf and decimal by llvm-readelf, so
    # convert through bash arithmetic, which reads both (a plain -lt would
    # error on the hex form and silently pass). sort -n on the raw strings is
    # only a pre-filter; the converted minimum over the LOAD lines is below.
    local worst_raw worst_dec=0 align a
    worst_raw=$("$READELF" -lW "$out" | awk '$1 == "LOAD" {print $NF}')
    for align in $worst_raw; do
        a=$((align)) || a=0
        if [ "$worst_dec" -eq 0 ] || [ "$a" -lt "$worst_dec" ]; then worst_dec=$a; fi
    done
    if [ -z "$worst_raw" ] || [ "$worst_dec" -lt 16384 ]; then
        echo "  ERROR: $name LOAD alignment min is $worst_dec bytes;" \
             "PAGE_SIZE_FLAGS must give 16384" >&2
        return 1
    fi
    worst=$worst_dec
    printf '  ok   %-24s %8s bytes (glibc, libc.so.6)\n' "$name" "$(wc -c < "$out" | tr -d ' ')"
}

failed=0

# node-pty: the terminal. ptyHostMain imports it statically, so a failure here
# is not a degraded terminal, it is no terminal at all.
echo ""
echo "node-pty..."
PTY_VERSION=1.2.0-beta.15
# Move this with PTY_VERSION; see fetch() for why the value is stated here
# rather than read from the registry beside the payload.
PTY_SHA256=114ac80c3fe075eff76217a4122d135576582695f49c03a5da3835cdfc2f89c5
# node-pty declares ^7.1.0, so this is the top of that range.
PTY_ADDON_API=7.1.1
# sha256 of node-addon-api-7.1.1.tgz as `npm pack` wrote it on 2026-08-24,
# whose sha512 matched the registry's dist.integrity for that version. Move it
# with PTY_ADDON_API; see pack_pinned() for why it is stated here.
PTY_ADDON_API_SHA256=b10455d15a977c0cd17a1cb0eb679e03d939f8ef8d4302eb33e1f78dacc71f82
PTY_SRC=$(fetch node-pty "$PTY_VERSION" "$PTY_SHA256" "$PTY_ADDON_API" "$PTY_ADDON_API_SHA256")
# No -lutil on either target, so binding.gyp needs no patching: on Bionic
# forkpty() is in libc, and on glibc it has been in libc.so.6 since glibc
# 2.34 merged libutil (the cross sysroot in CI is far newer). Passing -lutil
# would link an empty compatibility archive for nothing.
compile "$PTY_SRC" "$OUTPUT_ROOT/node_modules/node-pty/build/Release/pty.node" \
    src/unix/pty.cc \
    -- -DNODE_ADDON_API_DISABLE_DEPRECATED -DNODE_GYP_MODULE_NAME=pty
verify "$OUTPUT_ROOT/node_modules/node-pty/build/Release/pty.node" node-pty || failed=1
check_pair node-pty "$PTY_VERSION" "$OUTPUT_ROOT/node_modules/node-pty/package.json" || failed=1

# @parcel/watcher: recursive file watching. watcherMain imports it statically
# too, so without it recursive watching is dead rather than degraded, and an
# extension is simply never told a file changed.
echo ""
echo "@parcel/watcher..."
WATCHER_VERSION=2.5.6
WATCHER_SHA256=8daa7285bee7e10bebce179007afcf07108c1b8ce9dbe5081f3db319d5453648
# @parcel/watcher declares ^7.0.0. Same tarball as node-pty's, stated again
# because the pin is per package.
WATCHER_ADDON_API=7.1.1
WATCHER_ADDON_API_SHA256=b10455d15a977c0cd17a1cb0eb679e03d939f8ef8d4302eb33e1f78dacc71f82
WATCHER_SRC=$(fetch @parcel/watcher "$WATCHER_VERSION" "$WATCHER_SHA256" \
    "$WATCHER_ADDON_API" "$WATCHER_ADDON_API_SHA256")
# binding.gyp holds the sources in TWO arrays and both are needed: the
# unconditional one at the top of the target, and the OS=="linux" or OS=="android"
# branch. Taking only the branch, or the top array minus a file, links an addon
# that still builds and still passes an ELF check, because the gap shows up as an
# undefined symbol rather than a missing library. src/Debounce.cc is the one that
# was lost that way: Watcher.cc calls Debounce::getShared(), so the addon reached
# the device with four UND Debounce symbols, nothing to resolve them, and dlopen
# refusing the whole file. Recursive watching was dead, not degraded.
#
# Android has inotify, so that backend is the one that matters; watchman stays
# compiled in and inert because nothing serves its socket here.
#
# CLOCKWAIT_FLAGS because Debounce waits with a timeout, which at API $API is
# pthread_cond_clockwait, and Android 10 has no such function. Android only:
# glibc has provided pthread_cond_clockwait in libc.so.6 since glibc 2.30,
# and cond-clockwait.c calls pthread_cond_timedwait_monotonic_np, a
# Bionic-only name that does not exist in glibc headers at all -- so on the
# gnu target the wrapper is skipped, not merely unnecessary.
CLOCKWAIT_FLAGS=()
if [ "$TARGET_KIND" = android ]; then
    "$CC" -c -fPIC -O2 -o "$WORK_DIR/cond-clockwait.o" "$SCRIPT_DIR/cond-clockwait.c"
    CLOCKWAIT_FLAGS=(-Wl,--wrap=pthread_cond_clockwait "$WORK_DIR/cond-clockwait.o")
fi
compile "$WATCHER_SRC" "$OUTPUT_ROOT/node_modules/@parcel/watcher/build/Release/watcher.node" \
    src/binding.cc src/Watcher.cc src/Backend.cc src/DirTree.cc src/Glob.cc \
    src/Debounce.cc \
    src/watchman/BSER.cc src/watchman/WatchmanBackend.cc \
    src/shared/BruteForceBackend.cc src/linux/InotifyBackend.cc src/unix/legacy.cc \
    -- -fexceptions -DNAPI_DISABLE_CPP_EXCEPTIONS \
       -DWATCHMAN -DINOTIFY -DBRUTE_FORCE -DNODE_GYP_MODULE_NAME=watcher \
       "${CLOCKWAIT_FLAGS[@]}"
verify "$OUTPUT_ROOT/node_modules/@parcel/watcher/build/Release/watcher.node" @parcel/watcher || failed=1
check_pair @parcel/watcher "$WATCHER_VERSION" "$OUTPUT_ROOT/node_modules/@parcel/watcher/package.json" || failed=1

# @vscode/sqlite3: the workbench's storage engine, and what the Copilot CLI
# session store opens through the embedder. Recompiled here (not replaced by
# a published prebuild) because the published linux-arm64 glibc build is
# built for the Node major VS Code 1.141.2 declares (24), the same major
# the seeded Nix Node 24 loads it with; rebuilt here anyway to keep the
# glibc soname/alignment checks in verify() covering it -- at server-main
# startup this one is imported statically, so a load failure
# here is the reported "server never starts", not a degraded feature. On the
# gnu target it links the Nix profile's glibc/libstdc++ family with
# -static-libstdc++ (see ADDON_LINK_FLAGS), so Copilot's old
# "(modelSelectionFailed)" three-layers-from-cause symptom cannot recur from a
# missing libstdc++.so.6 either. Bundles SQLite itself: the amalgamation
# compiles as C, the addon as C++, so this block is two-phase where the
# others are one call. The C compile needs no target flags beyond the cross
# compiler (-fPIC, defines): sqlite3.c has no Bionic/glbc divergence.
echo ""
echo "@vscode/sqlite3..."
SQLITE_VERSION=5.1.12-vscode
SQLITE_SHA256=521675e4de9714e91862d1aff6d10cf88351e3c03ad9b699062b7b754ccb9144
# @vscode/sqlite3 declares ^8.2.0, a different major from the two above, which
# is why the pin is per package rather than one constant for the file.
SQLITE_ADDON_API=8.9.2
# Taken the same way as PTY_ADDON_API_SHA256, on the same day.
SQLITE_ADDON_API_SHA256=4cd65698541b19a33f798f1dc25c02c6ed1c9d7749b8824b1a1ccecdd197c8ea
SQLITE_SRC=$(fetch @vscode/sqlite3 "$SQLITE_VERSION" "$SQLITE_SHA256" \
    "$SQLITE_ADDON_API" "$SQLITE_ADDON_API_SHA256")
SQLITE_AMALGAMATION="$SQLITE_SRC/sqlite-autoconf-3390400"
if [ ! -d "$SQLITE_AMALGAMATION" ]; then
    tar xzf "$SQLITE_SRC/deps/sqlite-autoconf-3390400.tar.gz" -C "$SQLITE_SRC"
fi
# Defines are deps/sqlite3.gyp's list. NDEBUG matters: without it SQLite
# compiles its internal assert()s in and slows every query.
SQLITE_DEFINES=(
    -DNDEBUG -D_REENTRANT=1 -DSQLITE_THREADSAFE=1 -DHAVE_USLEEP=1
    -DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS4 -DSQLITE_ENABLE_FTS5
    -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_DBSTAT_VTAB=1
    -DSQLITE_ENABLE_MATH_FUNCTIONS
)
SQLITE_OUT="$OUTPUT_ROOT/node_modules/@vscode/sqlite3/build/Release/vscode-sqlite3.node"
mkdir -p "$(dirname "$SQLITE_OUT")"
"$CC" -c -fPIC -O2 "${SQLITE_DEFINES[@]}" \
    -o "$WORK_DIR/sqlite3.o" "$SQLITE_AMALGAMATION/sqlite3.c"
# node_addon_api_except in binding.gyp means C++ exceptions are ON here, unlike
# the addons above, so -fexceptions and no NAPI_DISABLE_CPP_EXCEPTIONS.
"$CXX" \
    -shared -fPIC -std=c++17 -O2 -fexceptions \
    "${ADDON_LINK_FLAGS[@]}" \
    "${PAGE_SIZE_FLAGS[@]}" \
    -DNAPI_VERSION=8 -DNODE_API_SWALLOW_UNTHROWABLE_EXCEPTIONS \
    "${SQLITE_DEFINES[@]}" \
    -I"$NODE_INCLUDE" \
    -I"$SQLITE_SRC/node_modules/node-addon-api" \
    -I"$SQLITE_AMALGAMATION" \
    -o "$SQLITE_OUT" \
    "$SQLITE_SRC/src/backup.cc" "$SQLITE_SRC/src/database.cc" \
    "$SQLITE_SRC/src/node_sqlite3.cc" "$SQLITE_SRC/src/statement.cc" \
    "$WORK_DIR/sqlite3.o"
"$STRIP" "$SQLITE_OUT"
verify "$SQLITE_OUT" @vscode/sqlite3 || failed=1
check_pair @vscode/sqlite3 "$SQLITE_VERSION" \
    "$OUTPUT_ROOT/node_modules/@vscode/sqlite3/package.json" || failed=1

# zeromq: the messaging addon the Jupyter extension carries, built for an
# extension this app does not bundle. ms-toolsai.jupyter from Open VSX ships
# zeromq 6.0.0-beta.16 with prebuilds for glibc and musl, built for the Node
# major upstream targets (24), same major as the seeded Nix Node 24; built
# here anyway to keep the version/ABI in one place. Without a matching addon
# the extension falls back to starting a Jupyter
# server, which asks to pip install jupyter and notebook -- builds that
# cannot run here, started by console scripts that cannot exec from
# filesDir. With this addon loaded the extension talks to an ipykernel
# directly instead. Cost, for the record: this is the only stage that needs
# CMake and a from-source libzmq cross build (minutes on the runner); it is
# kept because dropping it silently breaks Jupyter, which is the ZEROMQ_
# PREBUILD contract Environment.kt publishes.
#
# Written outside the server tree. The JS that loads it lives in the
# user-installed extension, so there is no package.json here to pair it with,
# and an extension update would wipe anything written into the extension's own
# directory. Environment.kt sets ZEROMQ_PREBUILD to this directory, and the
# extension's loader (@aminya/node-gyp-build) takes the first *.node in its
# build/Release. The version is the one that extension bundles: a Jupyter
# release that moves to another zeromq needs this pin moved with it.
#
# libzmq is built from the revision zeromq.js pins for this version
# (script/build.ts) and linked statically. At that revision it is LGPL-3.0 or
# later with a static linking exception, which is at the end of COPYING.LESSER;
# the notices are copied beside the addon for that reason. It is configured
# with CMake options only and not patched; a patched libzmq would have to carry
# the same exception. CURVE is off: Jupyter signs its messages with HMAC and
# does not use it (on the android path its allocator also does not compile
# against NDK r30's libc++; on gnu it would additionally drag in libsodium).
echo ""
echo "zeromq..."
ZEROMQ_VERSION=6.0.0-beta.16
# Taken the same way as PTY_SHA256, on 2026-09-14.
ZEROMQ_SHA256=563de0cd82f1f32d0f8a2d8abb10609114a6fd445f5f62adb4e8f654c1861b22
# zeromq declares ^5.0.0, so this is the top of that range.
ZEROMQ_ADDON_API=5.1.0
ZEROMQ_ADDON_API_SHA256=7634bafde54326a66b3feda30398211278343cd989db47451732eeb9d9854d19
LIBZMQ_REV=20de92ac0a2b2b9a1869782a429df68f93c3625e
# A GitHub-generated archive, and GitHub does not promise those are
# byte-stable. A mismatch can therefore mean GitHub regenerated it rather than
# that the source changed, but either way nothing is built from bytes that do
# not match what this checkout states.
LIBZMQ_SHA256=b78c20d3112c64713b9ec72df9e9bb553935e8a581e1d58cb82c670efb346b83
ZEROMQ_SRC=$(fetch zeromq "$ZEROMQ_VERSION" "$ZEROMQ_SHA256" \
    "$ZEROMQ_ADDON_API" "$ZEROMQ_ADDON_API_SHA256")

LIBZMQ_TGZ="$WORK_DIR/src/libzmq-$LIBZMQ_REV.tar.gz"
[ -f "$LIBZMQ_TGZ" ] || curl -fsSL --show-error \
    "https://github.com/zeromq/libzmq/archive/$LIBZMQ_REV.tar.gz" -o "$LIBZMQ_TGZ"
actual=$( (sha256sum "$LIBZMQ_TGZ" 2>/dev/null || shasum -a 256 "$LIBZMQ_TGZ") | cut -d' ' -f1)
if [ "$actual" != "$LIBZMQ_SHA256" ]; then
    rm -f "$LIBZMQ_TGZ"
    echo "ERROR: libzmq at $LIBZMQ_REV does not match the digest this checkout states" >&2
    echo "  expected: $LIBZMQ_SHA256" >&2
    echo "  got     : $actual" >&2
    exit 1
fi

# Unpacked, configured and built from scratch on every run. The CMake cache
# records the toolchain file's absolute path, and CI and a local checkout use
# different toolchains, so a reused build directory would build with the
# wrong one.
LIBZMQ_SRC="$WORK_DIR/src/libzmq-$LIBZMQ_REV"
LIBZMQ_BUILD="$WORK_DIR/libzmq-build"
LIBZMQ_PREFIX="$WORK_DIR/libzmq-install"
rm -rf "$LIBZMQ_SRC" "$LIBZMQ_BUILD" "$LIBZMQ_PREFIX"
tar xzf "$LIBZMQ_TGZ" -C "$WORK_DIR/src"
# CMAKE_POLICY_VERSION_MINIMUM because libzmq still declares a 2.8 minimum,
# which CMake 4 refuses to configure; CMake 3.x ignores the variable.
#
# Toolchain per target. android: the NDK's file, as before. gnu: a small
# generated file naming Linux/aarch64 and this script's cross compilers
# (resolved to absolute paths, since CMake caches them; a compiler value
# with arguments such as "clang --target=..." is therefore NOT supported
# for libzmq -- the apt wrappers are single programs). No CMAKE_SYSROOT:
# the cross gcc carries its own glibc sysroot. STATIC_LIBRARY try-compile
# keeps libzmq's feature probes from trying to RUN an aarch64 binary on the
# x86_64 runner.
ZMQ_CMAKE_TOOLCHAIN_ARGS=()
if [ "$TARGET_KIND" = android ]; then
    ZMQ_CMAKE_TOOLCHAIN_ARGS=(
        -DCMAKE_TOOLCHAIN_FILE="$NDK_DIR/build/cmake/android.toolchain.cmake"
        -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM="android-$API"
    )
else
    CC_ABS="$(command -v "$CC" 2>/dev/null || echo "$CC")"
    CXX_ABS="$(command -v "$CXX" 2>/dev/null || echo "$CXX")"
    mkdir -p "$WORK_DIR/cmake"
    cat > "$WORK_DIR/cmake/aarch64-linux-gnu.toolchain.cmake" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER "$CC_ABS")
set(CMAKE_CXX_COMPILER "$CXX_ABS")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
EOF
    ZMQ_CMAKE_TOOLCHAIN_ARGS=(
        -DCMAKE_TOOLCHAIN_FILE="$WORK_DIR/cmake/aarch64-linux-gnu.toolchain.cmake"
    )
fi
"$CMAKE" -S "$LIBZMQ_SRC" -B "$LIBZMQ_BUILD" \
    "${ZMQ_CMAKE_TOOLCHAIN_ARGS[@]}" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_INSTALL_PREFIX="$LIBZMQ_PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_STATIC=ON -DBUILD_SHARED=OFF -DBUILD_TESTS=OFF -DWITH_DOCS=OFF \
    -DWITH_LIBSODIUM=OFF -DENABLE_CURVE=OFF -DENABLE_WS=OFF -DWITH_TLS=OFF \
    -DENABLE_DRAFTS=OFF -DWITH_PERF_TOOL=OFF -DENABLE_CPACK=OFF \
    > "$WORK_DIR/libzmq-configure.log" 2>&1 \
    || { tail -n 30 "$WORK_DIR/libzmq-configure.log" >&2; echo "ERROR: libzmq configure failed" >&2; exit 1; }
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
{ "$CMAKE" --build "$LIBZMQ_BUILD" --parallel "$JOBS" && "$CMAKE" --install "$LIBZMQ_BUILD"; } \
    > "$WORK_DIR/libzmq-build.log" 2>&1 \
    || { tail -n 30 "$WORK_DIR/libzmq-build.log" >&2; echo "ERROR: libzmq build failed" >&2; exit 1; }

# The whole directory is replaced: the loader takes the first *.node it lists,
# so a file left by an earlier run could be the one that loads.
ZEROMQ_OUT="$ZEROMQ_OUTPUT/build/Release/zeromq.node"
rm -rf "$ZEROMQ_OUTPUT"
mkdir -p "$(dirname "$ZEROMQ_OUT")"
# Flags are binding.gyp's Release configuration: C++ exceptions on, libzmq
# static. libzmq.a is linked as an ordinary archive, never --whole-archive, so
# only the objects the binding references come in.
"$CXX" \
    -shared -fPIC -std=c++17 -O2 -fexceptions \
    "${ADDON_LINK_FLAGS[@]}" \
    "${PAGE_SIZE_FLAGS[@]}" \
    -DNAPI_CPP_EXCEPTIONS -DZMQ_STATIC \
    -DNODE_GYP_MODULE_NAME=zeromq -DBUILDING_NODE_EXTENSION \
    "${CLOCKWAIT_FLAGS[@]}" \
    -I"$NODE_INCLUDE" \
    -I"$ZEROMQ_SRC/node_modules/node-addon-api" \
    -I"$LIBZMQ_PREFIX/include" \
    -o "$ZEROMQ_OUT" \
    "$ZEROMQ_SRC/src/context.cc" "$ZEROMQ_SRC/src/incoming_msg.cc" \
    "$ZEROMQ_SRC/src/module.cc" "$ZEROMQ_SRC/src/observer.cc" \
    "$ZEROMQ_SRC/src/outgoing_msg.cc" "$ZEROMQ_SRC/src/proxy.cc" \
    "$ZEROMQ_SRC/src/socket.cc" \
    "$LIBZMQ_PREFIX/lib/libzmq.a"
"$STRIP" "$ZEROMQ_OUT"
verify "$ZEROMQ_OUT" zeromq || failed=1
# What the licences ask to travel with the binary: zeromq.js's MIT notice,
# libzmq's LGPL text with its exception and the AUTHORS file its headers name,
# and node-addon-api's MIT notice, since it is compiled in as well.
cp "$ZEROMQ_SRC/LICENSE" "$ZEROMQ_OUTPUT/LICENSE"
cp "$LIBZMQ_SRC/COPYING.LESSER" "$ZEROMQ_OUTPUT/libzmq-COPYING.LESSER"
cp "$LIBZMQ_SRC/AUTHORS" "$ZEROMQ_OUTPUT/libzmq-AUTHORS"
cp "$ZEROMQ_SRC/node_modules/node-addon-api/LICENSE.md" "$ZEROMQ_OUTPUT/node-addon-api-LICENSE.md"

# @vscode/spdlog, the file logger, and the one addon here that is replaced
# rather than rebuilt. UNAFFECTED by the gnu/android split below it in this
# file: it ships no ELF either way. Historically its published spdlog.node
# linked libstdc++.so.6, which Bionic does not have, so the dlopen failed on
# every device -- and the cost was invisible from the failure: the server's
# SpdLogLogger catches the import error, keeps every message in an in-memory
# buffer that only the addon-loaded path ever drains, and reports nothing,
# so no server, ptyHost, agentHost or extension-host log file is ever
# written, and the buffer grows for the life of the Node process. Under the
# Nix glibc Node that published addon would now load (libstdc++.so.6 is in
# the profile) -- with the wrong NODE_MODULE_VERSION, being built for Node
# 24. Rebuilding it for 22 is possible; the shim is kept deliberately
# instead, for the reasons that were already sufficient under Bionic and
# still are:
#
# Replaced rather than rebuilt because spdlog's value is fast async C++
# logging and what the server asks of it here is appending lines to a file.
# The JS below does that with no third-party C++ tree in the build, no
# NODE_MODULE_VERSION to keep paired against the runtime, no DT_NEEDED for
# verify() to argue about on either target, and 650 KB less ELF in the APK.
#
# Replaced outright rather than wrapped, for two reasons. A runtime
# "try native, fall back to JS" choice leaves nothing in the artifact saying
# which logger is live, where a build-time replacement can be read off the
# tree; and the native branch would be dead code on the android target and
# an ABI gamble on the gnu one. The .node is deleted with it so nothing
# keeps a loader that answers to a different Node major, which also empties
# the "CANNOT help: spdlog.node needs libstdc++.so.6" line that
# build-glibc-shim.sh --scan prints, instead of teaching readers to skip it.
echo ""
echo "@vscode/spdlog..."
SPDLOG_DIR="$OUTPUT_ROOT/node_modules/@vscode/spdlog"
if [ ! -f "$SPDLOG_DIR/package.json" ]; then
    # Fail closed for the same reason check_pair does: a tree with no
    # @vscode/spdlog is not a tree this shim belongs in. Fetch the server first.
    echo "ERROR: @vscode/spdlog not at $SPDLOG_DIR; cannot install the JS logger" >&2
    failed=1
else
    cat > "$SPDLOG_DIR/index.js" <<'JSEOF'
// VSCodroid: pure-JavaScript stand-in for the @vscode/spdlog native addon.
//
// Installed by scripts/build-native-addons.sh, which also deletes
// build/Release/spdlog.node. Do not restore the published index.js: it loads
// that addon, which is built for a different Node major than the runtime
// that loads it here (and, under the old Bionic build, linked a
// libstdc++.so.6 Bionic does not have, so the load failed on every device;
// the server catches that failure and buffers log messages in memory
// forever instead, writing no log file at all). This shim is kept on
// purpose on both targets: no ABI to pair, no ELF to verify.
//
// Covers the surface the packaged bundles call and no more. spdlog's pattern
// language is NOT parsed: the server asks for one fixed pattern or for none,
// and those two shapes are the whole vocabulary here, so setPattern() with any
// other pattern still logs, in the default shape. Writes are synchronous,
// which is what the server's own setFlushOn(0) asks for, and what keeps the
// last lines before a SIGKILL on disk.
'use strict';

const fs = require('fs');
const path = require('path');

// spdlog's level numbering, which is what the caller maps its own levels onto:
// 0 trace .. 5 critical, 6 off.
const LEVEL_NAMES = ['trace', 'debug', 'info', 'warning', 'error', 'critical'];

let globalLevel = 0;

function pad(value, width) {
	return String(value).padStart(width, '0');
}

// "%Y-%m-%d %H:%M:%S.%e" in local time, the one pattern the server asks for.
function stamp() {
	const d = new Date();
	return `${d.getFullYear()}-${pad(d.getMonth() + 1, 2)}-${pad(d.getDate(), 2)} ` +
		`${pad(d.getHours(), 2)}:${pad(d.getMinutes(), 2)}:${pad(d.getSeconds(), 2)}.` +
		`${pad(d.getMilliseconds(), 3)}`;
}

class Logger {
	// loggerType and name are upstream's signature. Neither is used: both
	// logger types rotate the same way here, and the pattern the server asks
	// for has no %n, so the name never appears in a line.
	constructor(loggerType, name, filepath, maxFileSize, maxFiles) {
		this._filepath = filepath;
		this._maxFileSize = maxFileSize > 0 ? maxFileSize : Infinity;
		this._maxFiles = maxFiles > 0 ? maxFiles : 1;
		this._level = globalLevel;
		this._raw = false;
		this._reported = false;
		this._dropped = false;
		// Deliberately not caught: a logger that cannot open its file must
		// reject, so the caller's own catch prints why. Swallowing here is
		// what turns an unwritable log directory back into silence.
		fs.mkdirSync(path.dirname(filepath), { recursive: true });
		this._fd = fs.openSync(filepath, 'a');
		this._size = fs.fstatSync(this._fd).size;
	}

	// Once, then quiet. The caller's log() has no try/catch around these level
	// methods, so throwing from here would turn a full disk into a crash in
	// whatever code happened to be logging.
	_report(err) {
		if (this._reported) return;
		this._reported = true;
		console.error(`[spdlog-shim] ${this._filepath}: ${err && err.message}`);
	}

	// spdlog's rotating_file_sink naming: base.log, base.1.log .. base.N.log.
	_rotated(index) {
		if (index === 0) return this._filepath;
		const ext = path.extname(this._filepath);
		return `${this._filepath.slice(0, this._filepath.length - ext.length)}.${index}${ext}`;
	}

	_rotate() {
		try {
			fs.closeSync(this._fd);
			this._fd = null;
			// The rename into the last slot is what drops the oldest file.
			// maxFiles === 1 has no slot to rename into, so the base file is
			// truncated instead, also what spdlog does.
			for (let i = this._maxFiles - 1; i > 0; i--) {
				if (fs.existsSync(this._rotated(i - 1))) {
					fs.renameSync(this._rotated(i - 1), this._rotated(i));
				}
			}
			this._fd = fs.openSync(this._filepath, this._maxFiles > 1 ? 'a' : 'w');
			this._size = fs.fstatSync(this._fd).size;
		} catch (err) {
			this._report(err);
		}
	}

	_write(level, message) {
		if (level < this._level || this._dropped) return;
		if (this._fd === null) {
			try {
				this._fd = fs.openSync(this._filepath, 'a');
				this._size = fs.fstatSync(this._fd).size;
			} catch (err) {
				this._report(err);
				return;
			}
		}
		const line = this._raw
			? `${message}\n`
			: `${stamp()} [${LEVEL_NAMES[level]}] ${message}\n`;
		const bytes = Buffer.byteLength(line);
		if (this._size + bytes > this._maxFileSize) this._rotate();
		if (this._fd === null) return;
		try {
			fs.writeSync(this._fd, line);
			this._size += bytes;
		} catch (err) {
			this._report(err);
		}
	}

	trace(message) { this._write(0, message); }
	debug(message) { this._write(1, message); }
	info(message) { this._write(2, message); }
	warn(message) { this._write(3, message); }
	error(message) { this._write(4, message); }
	critical(message) { this._write(5, message); }

	getLevel() { return this._level; }
	setLevel(level) { this._level = level; }

	// Nothing to do: every write above is a writeSync, so there is never
	// anything buffered for flush() to push out.
	flush() {}

	setPattern() { this._raw = false; }
	clearFormatters() { this._raw = true; }

	drop() {
		this._dropped = true;
		if (this._fd === null) return;
		try { fs.closeSync(this._fd); } catch (err) { this._report(err); }
		this._fd = null;
	}
}

async function createLogger(loggerType, name, filepath, maxFileSize, maxFiles) {
	return new Logger(loggerType, name, filepath, maxFileSize, maxFiles);
}

exports.version = 'vscodroid-js-shim';
exports.Logger = Logger;
exports.setLevel = function (level) { globalLevel = level; };
// Accepted and ignored: writes are synchronous, so every message is already on
// disk whatever threshold the caller names.
exports.setFlushOn = function () {};
exports.createRotatingLogger = function (name, filepath, maxFileSize, maxFiles) {
	return createLogger('rotating', name, filepath, maxFileSize, maxFiles);
};
exports.createAsyncRotatingLogger = function (name, filepath, maxFileSize, maxFiles) {
	return createLogger('rotating_async', name, filepath, maxFileSize, maxFiles);
};
JSEOF
    rm -f "$SPDLOG_DIR/build/Release/spdlog.node"
    rmdir "$SPDLOG_DIR/build/Release" "$SPDLOG_DIR/build" 2>/dev/null || true

    cat > "$WORK_DIR/spdlog-shim-check.mjs" <<'JSEOF'
// Proves the shim writes. The failure it replaces was silent, so a shim that is
// merely present and broken would be the same silence with more steps, and
// nothing downstream would catch it: verify-server-tree.py only reads e_machine
// from binaries, and the server itself treats an unusable logger as normal.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const shim = process.argv[2];
let failed = false;
const fail = (message) => { console.error(`  FAIL @vscode/spdlog: ${message}`); failed = true; };

// Imported, not required: all five server entry points reach it as
// `await import("@vscode/spdlog")`, so this also proves the named exports
// survive the CommonJS-to-ESM interop that a require() here would not exercise.
const spdlog = await import(pathToFileURL(shim).href);

for (const name of ["version", "Logger", "setLevel", "setFlushOn",
	"createRotatingLogger", "createAsyncRotatingLogger"]) {
	if (spdlog[name] === undefined) fail(`no export named ${name}`);
}

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "spdlog-shim-check-"));

// The nested directory is the real case, not a corner of it: the server hands
// createAsyncRotatingLogger a logsHome that does not exist yet.
const logFile = path.join(dir, "logs", "check.log");
spdlog.setFlushOn(0);
const logger = await spdlog.createAsyncRotatingLogger("check", logFile, 30 * 1024 * 1024, 1);
logger.setPattern("%Y-%m-%d %H:%M:%S.%e [%l] %v");
logger.setLevel(0);
logger.info("shim-writes-this");
logger.flush();
logger.drop();
if (!fs.existsSync(logFile) || !fs.readFileSync(logFile, "utf8").includes("shim-writes-this")) {
	fail(`nothing reached ${logFile}`);
}

// A rotating logger that never rotates would move the unbounded growth this
// replaces from memory onto the phone's disk, so the size limit is measured
// rather than assumed.
const rollFile = path.join(dir, "roll.log");
const roller = await spdlog.createAsyncRotatingLogger("roll", rollFile, 64, 3);
roller.clearFormatters();
roller.setLevel(0);
for (let i = 0; i < 12; i++) roller.info(`line-${i}-padded-to-force-a-roll`);
roller.drop();
if (!fs.existsSync(path.join(dir, "roll.1.log"))) fail("the 64-byte limit did not roll the file");

// A temporary rotation error must not disable a live logger, while drop stays final.
for (const fault of ['rename', 'open']) {
	for (const dropAfterFailure of [false, true]) {
		const file = path.join(dir, `${fault}-${dropAfterFailure}.log`);
		const recovering = await spdlog.createAsyncRotatingLogger('recovery', file, 64, 3);
		recovering.clearFormatters();
		recovering.info('before-failure');
		const rename = fs.renameSync;
		const open = fs.openSync;
		let faultCount = 0;
		const denied = () => { faultCount++; return Object.assign(new Error('temporary rotation refusal'), { code: 'EACCES' }); };
		try {
			fs.renameSync = function (from, to) {
				if (fault === 'rename' && from === file) throw denied();
				return rename.call(this, from, to);
			};
			fs.openSync = function (name, flags, ...rest) {
				if (fault === 'open' && name === file && flags === 'a') throw denied();
				return open.call(this, name, flags, ...rest);
			};
			recovering.info('x'.repeat(80));
			if (dropAfterFailure) recovering.drop();
		} finally {
			fs.renameSync = rename;
			fs.openSync = open;
		}
		if (faultCount !== 1) fail(`${fault}: the controlled rotation error was not reached once`);
		recovering.info('after-recovery');
		const wroteAfter = fs.existsSync(file) && fs.readFileSync(file, 'utf8').includes('after-recovery');
		if (wroteAfter === dropAfterFailure) fail(`${fault}: ${dropAfterFailure ? 'drop reopened the logger' : 'the live logger did not recover'}`);
		recovering.drop();
		recovering.info('after-drop');
		if (fs.existsSync(file) && fs.readFileSync(file, 'utf8').includes('after-drop')) fail(`${fault}: drop allowed another write`);
	}
}

fs.rmSync(dir, { recursive: true, force: true });
if (failed) process.exit(1);
JSEOF
    if node "$WORK_DIR/spdlog-shim-check.mjs" "$SPDLOG_DIR/index.js"; then
        printf '  ok   %-24s %8s bytes (JavaScript, no addon)\n' "@vscode/spdlog" \
            "$(wc -c < "$SPDLOG_DIR/index.js" | tr -d ' ')"
    else
        failed=1
    fi
fi

echo ""
[ "$failed" -eq 0 ] || { echo "=== FAILED ==="; exit 1; }
echo "=== Native addons built ==="
