#!/usr/bin/env bash
# Build a minimal tesseract-core-mini.wasm targeted at non-browser wasm
# runtimes (wasmtime, wasmer, ...). The upstream Makefile produces a
# browser-shaped, embind-based binary; this script produces a STANDALONE_WASM
# binary with a flat C API:
#
#   - leptonica + tesseract built with -O3 -msimd128 -DHAVE_SSE4_1=ON
#     (Tesseract's SSE4.1 paths get translated to WASM SIMD by emcc)
#   - libpng / libjpeg / zlib via Emscripten ports, so the wasm uses the same
#     Leptonica image readers the tesseract CLI uses (output matches byte-for-
#     byte on the same eng.traineddata)
#   - src/c_wrapper.cpp replaces src/lib.cpp; no embind, no emval
#   - -sSTANDALONE_WASM=1 -sFILESYSTEM=0 — pure wasm, unmangled exports,
#     WASI imports only, no JS shim
#   - tesseract 5.5.x's simddetect.cpp is patched in-place to skip the x86
#     __cpuid_count path under __EMSCRIPTEN__
#
# Run *inside* the emscripten/emsdk Docker image with the project mounted at
# /src, e.g.:
#
#   docker run --rm -m 6g -v "$PWD":/src -w /src emscripten/emsdk:3.1.74 \
#     bash build-mini.sh
#
# Output: build/tesseract-core-mini.wasm
#
# Re-runs are cheap: leptonica + tesseract build outputs are stamped under
# build/*.uptodate and only rebuild when their commit pins change.
set -euo pipefail

cd /src

# Build third_party deps in-place; mirror the upstream Makefile but with -O3
# and Release CMake builds.
mkdir -p build install third_party

# Pre-install emscripten ports we need so leptonica's find_package can see
# them at configure time. Cheap on rerun (cached).
echo "==> ensuring emscripten ports for libpng / libjpeg / zlib"
embuilder build libpng libjpeg zlib >/dev/null

EMSDK_SYSROOT=/emsdk/upstream/emscripten/cache/sysroot
EMSDK_LIBDIR=$EMSDK_SYSROOT/lib/wasm32-emscripten

# --- Source clones -----------------------------------------------------------
. third_party_versions.mk
LEPTONICA_COMMIT_VAL=$(awk -F'=' '/^LEPTONICA_COMMIT=/ {print $2}' third_party_versions.mk)
TESSERACT_COMMIT_VAL=$(awk -F'=' '/^TESSERACT_COMMIT=/ {print $2}' third_party_versions.mk)

if [ ! -d third_party/leptonica/.git ]; then
  echo "==> cloning leptonica"
  git clone --depth 1 https://github.com/DanBloomberg/leptonica.git third_party/leptonica
fi
( cd third_party/leptonica && git fetch --depth 1 origin "$LEPTONICA_COMMIT_VAL" && git checkout "$LEPTONICA_COMMIT_VAL" )

if [ ! -d third_party/tesseract/.git ]; then
  echo "==> cloning tesseract"
  git clone --depth 1 https://github.com/tesseract-ocr/tesseract.git third_party/tesseract
fi
( cd third_party/tesseract && git fetch --depth 1 origin "$TESSERACT_COMMIT_VAL" && git checkout -f "$TESSERACT_COMMIT_VAL" && git stash || true )
# Upstream's tesseract.diff is mostly size-trimming and doesn't apply cleanly
# to 5.5.1, but the simddetect.cpp hunk *is* required: simddetect.cpp uses
# x86 inline asm under HAS_CPUID, which we trigger via -DHAVE_SSE4_1=ON for
# WASM SIMD. Gate it on !__EMSCRIPTEN__ to match the upstream fix.
SIMDFILE=third_party/tesseract/src/arch/simddetect.cpp
if [ -f "$SIMDFILE" ] && ! grep -q '!defined(__EMSCRIPTEN__)' "$SIMDFILE"; then
  echo "==> patching simddetect.cpp to skip CPUID on emscripten"
  sed -i 's@#if defined(HAVE_AVX) || defined(HAVE_AVX2) || defined(HAVE_FMA) || defined(HAVE_SSE4_1)@#if !defined(__EMSCRIPTEN__) \&\& (defined(HAVE_AVX) || defined(HAVE_AVX2) || defined(HAVE_FMA) || defined(HAVE_SSE4_1))@' "$SIMDFILE"
fi

# --- Leptonica static lib (-O3, libpng + libjpeg via emscripten ports) -------
#
# CMake's find_package(PNG/JPEG/ZLIB) can't reach into emscripten's port cache
# on its own, so we point each library variable at the prebuilt .a from
# embuilder above. The -sUSE_X flags in CMAKE_C_FLAGS make emcc also resolve
# the headers correctly during compile checks.
if [ ! -f build/leptonica.uptodate ]; then
  echo "==> building leptonica with -O3 + libpng/libjpeg/zlib"
  rm -rf build/leptonica
  mkdir -p build/leptonica
  ( cd build/leptonica && emcmake cmake \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/src/install \
      -DCMAKE_C_FLAGS="-O3 -msimd128 -sUSE_LIBJPEG=1 -sUSE_LIBPNG=1 -sUSE_ZLIB=1" \
      -DCMAKE_CXX_FLAGS="-O3 -msimd128 -sUSE_LIBJPEG=1 -sUSE_LIBPNG=1 -sUSE_ZLIB=1" \
      -DCMAKE_EXE_LINKER_FLAGS="-sUSE_LIBJPEG=1 -sUSE_LIBPNG=1 -sUSE_ZLIB=1" \
      -DPNG_PNG_INCLUDE_DIR=$EMSDK_SYSROOT/include \
      -DPNG_LIBRARY=$EMSDK_LIBDIR/libpng.a \
      -DJPEG_INCLUDE_DIR=$EMSDK_SYSROOT/include \
      -DJPEG_LIBRARY=$EMSDK_LIBDIR/libjpeg.a \
      -DZLIB_INCLUDE_DIR=$EMSDK_SYSROOT/include \
      -DZLIB_LIBRARY=$EMSDK_LIBDIR/libz.a \
      -DLIBWEBP_SUPPORT=OFF \
      -DOPENJPEG_SUPPORT=OFF \
      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
      ../../third_party/leptonica )
  ( cd build/leptonica && emmake make -j2 install )
  touch build/leptonica.uptodate
fi

# --- Tesseract static lib (-O3 -msimd128 -DHAVE_SSE4_1=ON) -------------------
if [ ! -f build/tesseract.uptodate ]; then
  echo "==> building tesseract with -O3 + SIMD"
  mkdir -p build/tesseract
  ( cd build/tesseract && emcmake cmake \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/src/install \
      -DBUILD_TESSERACT_BINARY=OFF \
      -DBUILD_TRAINING_TOOLS=OFF \
      -DDISABLE_CURL=ON \
      -DDISABLED_LEGACY_ENGINE=ON \
      -DENABLE_LTO=ON \
      -DGRAPHICS_DISABLED=ON \
      -DHAVE_AVX=OFF -DHAVE_AVX2=OFF -DHAVE_AVX512F=OFF -DHAVE_FMA=OFF \
      -DHAVE_SSE4_1=ON \
      -DLeptonica_DIR=/src/install/lib/cmake/leptonica \
      -DCMAKE_CXX_FLAGS="-DTESSERACT_IMAGEDATA_AS_PIX -msimd128 -O3" \
      -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
      ../../third_party/tesseract )
  ( cd build/tesseract && emmake make -j2 install )
  touch build/tesseract.uptodate
fi

# --- Final link: our wrapper + tesseract + leptonica -------------------------
echo "==> linking tesseract-core-mini.wasm"
emcc src/c_wrapper.cpp \
  -O3 -msimd128 -std=c++20 -fexperimental-library \
  -I install/include/ -L install/lib/ \
  -ltesseract -lleptonica \
  -sUSE_LIBJPEG=1 -sUSE_LIBPNG=1 -sUSE_ZLIB=1 \
  --no-entry \
  -sSTANDALONE_WASM=1 \
  -sFILESYSTEM=0 \
  -sALLOW_MEMORY_GROWTH \
  -sMAXIMUM_MEMORY=1GB \
  -sASSERTIONS=0 \
  -sINVOKE_RUN=0 \
  -sPURE_WASI \
  -sEXPORTED_FUNCTIONS=_malloc,_free,_ocr_create,_ocr_destroy,_ocr_load_model,_ocr_load_image,_ocr_load_image_bytes,_ocr_get_text,_ocr_free_string,_setThrew,_emscripten_stack_get_current,__emscripten_stack_restore \
  -o build/tesseract-core-mini.wasm

echo "==> done: build/tesseract-core-mini.wasm"
ls -lh build/tesseract-core-mini.wasm
