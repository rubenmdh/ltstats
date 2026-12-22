#!/bin/sh
# Cross-compiles LTstats with a single toolchain (zig cc, static musl binaries).
#
# Usage: ./build.sh [ARCH]...        ARCH: x86_64 i686 armhf arm64 riscv64 (default: all)
# Environment:
#   ZIG    zig executable (default: zig)
#   DEPS   where BearSSL and json-c are (cloned there if missing, default: ./deps)
#   BUILD  intermediate files (default: ./build)
#   DIST   output directory (default: ./dist)
#   TA_H   use this trust anchor header instead of generating it from cacert.pem
set -eu

ROOT=$(cd "$(dirname "$0")" && pwd)
ZIG=${ZIG:-zig}
DEPS=${DEPS:-$ROOT/deps}
BUILD=${BUILD:-$ROOT/build}
DIST=${DIST:-$ROOT/dist}
TA_H=${TA_H:-}
BEARSSL_COMMIT=3c040368f6791553610e362401db1efff4b4c5b8
JSON_C_COMMIT=2372e9518e6ba95b48d37ec162bc7d93b297b52f
ARCHS=${*:-x86_64 i686 armhf arm64 riscv64}
JSON_C_SOURCES="arraylist debug json_c_version json_object json_object_iterator json_tokener json_util json_visit linkhash printbuf random_seed strerror_override"
# gnu11: include.h defines its own bool. No sanitizer: zig enables UBSan traps by default.
CFLAGS="-std=gnu11 -O3 -fno-strict-aliasing -fno-sanitize=undefined"

fetch() { # URL DIR COMMIT
    if [ ! -d "$2" ]; then
        git clone -q "$1" "$2"
        git -C "$2" checkout -q "$3"
    fi
}

target_flags() {
    case "$1" in
        x86_64) echo "-target x86_64-linux-musl" ;;
        i686) echo "-target x86-linux-musl" ;;
        armhf) echo "-target arm-linux-musleabihf -mcpu=arm1176jzf_s" ;; # ARMv6 and newer (all Raspberry Pis)
        arm64) echo "-target aarch64-linux-musl" ;;
        riscv64) echo "-target riscv64-linux-musl" ;;
        *) echo "Unknown architecture: $1" >&2; return 1 ;;
    esac
}

json_c_headers() {
    inc=$BUILD/include/json-c
    mkdir -p "$inc"
    cp "$DEPS"/json-c/*.h "$inc/"
    sed -e 's/@JSON_H_JSON_PATCH@//' -e 's/@JSON_H_JSON_POINTER@//' "$DEPS/json-c/json.h.cmakein" > "$inc/json.h"
    echo '#define JSON_C_HAVE_INTTYPES_H 1' > "$inc/json_config.h"
    {
        for d in STDC_HEADERS HAVE_STDLIB_H HAVE_STRING_H HAVE_STRINGS_H HAVE_INTTYPES_H HAVE_STDINT_H HAVE_STDARG_H \
                 HAVE_FCNTL_H HAVE_UNISTD_H HAVE_LIMITS_H HAVE_ENDIAN_H HAVE_SYS_TYPES_H HAVE_SYS_STAT_H HAVE_SYS_PARAM_H \
                 HAVE_SYS_RANDOM_H HAVE_SYS_RESOURCE_H HAVE_DECL_INFINITY HAVE_DECL_ISINF HAVE_DECL_ISNAN HAVE_DECL_NAN \
                 HAVE_OPEN HAVE_REALLOC HAVE_SNPRINTF HAVE_STRCASECMP HAVE_STRDUP HAVE_STRERROR HAVE_STRNCASECMP \
                 HAVE_VASPRINTF HAVE_VPRINTF HAVE_VSNPRINTF HAVE_STRTOLL HAVE_STRTOULL HAVE_ATOMIC_BUILTINS \
                 HAVE_GETRANDOM HAVE_GETRUSAGE; do
            echo "#define $d 1"
        done
        echo '#define SIZEOF_INT __SIZEOF_INT__'
        echo '#define SIZEOF_INT64_T 8'
        echo '#define SIZEOF_LONG __SIZEOF_LONG__'
        echo '#define SIZEOF_LONG_LONG __SIZEOF_LONG_LONG__'
        echo '#define SIZEOF_SIZE_T __SIZEOF_SIZE_T__'
        echo '#define SIZEOF_SSIZE_T __SIZEOF_SIZE_T__'
    } > "$inc/config.h"
}

build_libs() { # ARCH
    flags=$(target_flags "$1")
    obj=$BUILD/$1
    if [ ! -f "$obj/libbearssl.a" ]; then
        mkdir -p "$obj/bearssl"
        for dir in "$DEPS"/BearSSL/src "$DEPS"/BearSSL/src/*/; do
            dir=${dir%/}
            ls "$dir"/*.c > /dev/null 2>&1 || continue
            (cd "$obj/bearssl" && "$ZIG" cc $flags -O2 -fno-sanitize=undefined -I "$DEPS/BearSSL/inc" -I "$DEPS/BearSSL/src" -c "$dir"/*.c)
        done
        (cd "$obj/bearssl" && "$ZIG" ar rcs ../libbearssl.a ./*.o*)
    fi
    if [ ! -f "$obj/libjson-c.a" ]; then
        mkdir -p "$obj/json-c"
        for f in $JSON_C_SOURCES; do
            "$ZIG" cc $flags -O2 -fno-sanitize=undefined -D_GNU_SOURCE -I "$BUILD/include/json-c" -c "$DEPS/json-c/$f.c" -o "$obj/json-c/$f.o"
        done
        (cd "$obj/json-c" && "$ZIG" ar rcs ../libjson-c.a ./*.o)
    fi
}

trust_anchors() {
    mkdir -p "$BUILD/include"
    if [ -n "$TA_H" ]; then
        cp "$TA_H" "$BUILD/include/TA.h"
    elif [ ! -f "$BUILD/include/TA.h" ]; then
        # brssl runs on the build host
        "$ZIG" cc -O2 -fno-sanitize=undefined -I "$DEPS/BearSSL/inc" -I "$DEPS/BearSSL/src" \
            "$DEPS"/BearSSL/tools/*.c "$DEPS"/BearSSL/src/*.c "$DEPS"/BearSSL/src/*/*.c -o "$BUILD/brssl"
        curl -sSfo "$BUILD/cacert.pem" https://curl.se/ca/cacert.pem
        "$BUILD/brssl" ta "$BUILD/cacert.pem" > "$BUILD/include/TA.h"
    fi
}

mkdir -p "$DEPS" "$BUILD" "$DIST"
fetch https://www.bearssl.org/git/BearSSL "$DEPS/BearSSL" $BEARSSL_COMMIT
fetch https://github.com/json-c/json-c.git "$DEPS/json-c" $JSON_C_COMMIT
json_c_headers
trust_anchors

for arch in $ARCHS; do
    echo "== $arch"
    flags=$(target_flags "$arch")
    build_libs "$arch"
    obj=$BUILD/$arch
    common="$flags $CFLAGS -static -s -Wall -Wextra -Wno-deprecated-declarations -I $BUILD/include -I $DEPS -I $DEPS/BearSSL/inc"
    "$ZIG" cc $common "$ROOT/agent.c" "$obj/libbearssl.a" -o "$DIST/ltstats_agent_$arch"
    "$ZIG" cc $common "$ROOT/server.c" "$obj/libjson-c.a" "$obj/libbearssl.a" -o "$DIST/ltstats_server_$arch"
    "$ZIG" cc $common -DLISTEN_ALL "$ROOT/server.c" "$obj/libjson-c.a" "$obj/libbearssl.a" -o "$DIST/ltstats_server_docker_$arch"
done
