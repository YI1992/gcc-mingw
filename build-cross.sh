#!/bin/bash

# -e: 出错退出; -u: 未定义变量报错; -o pipefail: 管道中任一命令失败即失败
# 调试时可在命令行追加: bash -x build.sh ...
set -euo pipefail

# 引入源码版本/校验/下载/解包定义（sources.sh 与本脚本同目录）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/sources.sh"

ARCH=x86_64
CRT=${1:-ucrt}
UARCH=${2:-v2}

JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}

EXTRA_CRT_ARGS=""
EXTRA_GCC_ARGS=""
BINUTILS_EXTRA=""
GCC_ARCH_ARGS=""
GCC_OPT_FLAGS="-O2"

if [ "${CRT}" == "ucrt" ]; then
  EXTRA_CRT_ARGS="--with-default-msvcrt=ucrt"
elif [ "${CRT}" == "msvcrt" ]; then
  EXTRA_CRT_ARGS="--with-default-msvcrt=msvcrt-os"
else
  echo "Unsupported CRT: ${CRT} (use ucrt|msvcrt)" >&2
  exit 1
fi

if [ "${UARCH}" == "v2" ]; then
  EXTRA_CRT_ARGS="${EXTRA_CRT_ARGS} --disable-lib32"
  EXTRA_GCC_ARGS="--enable-seh-exceptions"
  BINUTILS_EXTRA="--enable-64-bit-bfd"
  GCC_ARCH_ARGS='--with-arch=x86-64-v2 --with-tune=generic'
  GCC_OPT_FLAGS="-O2"
elif [ "${UARCH}" == "v3" ]; then
  EXTRA_CRT_ARGS="${EXTRA_CRT_ARGS} --disable-lib32"
  EXTRA_GCC_ARGS="--enable-seh-exceptions"
  BINUTILS_EXTRA="--enable-64-bit-bfd"
  GCC_ARCH_ARGS='--with-arch=x86-64-v3 --with-tune=generic'
  GCC_OPT_FLAGS="-O3"
else
  echo "Unsupported UARCH: ${UARCH} (use v2|v3)" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 核心组件缓存 key
# ---------------------------------------------------------------------------
CORE_BUILD_ID="$(cat <<EOF | sha256sum | cut -d' ' -f1
GCC=${GCC_VERSION}
BINUTILS=${BINUTILS_VERSION}
MINGW=${MINGW_VERSION}
GMP=${GMP_VERSION}
MPFR=${MPFR_VERSION}
MPC=${MPC_VERSION}
ISL=${ISL_VERSION}
ZSTD=${ZSTD_VERSION}
CRT=${CRT}
UARCH=${UARCH}
GCC_OPT_FLAGS=${GCC_OPT_FLAGS}
EOF
)"

NAME=${ARCH}-${GCC_VERSION}-${MINGW_VERSION}-posix-seh-${CRT}-${UARCH}
TARGET=${ARCH}-pc-linux-gnu

function pushd_build()
{
  mkdir -p "$1" && pushd "$1"
}

function run_logged()
{
  local log="$1"; shift
  echo ">>> $* (log: ${log})"
  if ! "$@" >"${log}" 2>&1; then
    echo "!!! failed: $*" >&2
    echo "----- tail of ${log} -----" >&2
    tail -n 100 "${log}" >&2
    exit 1
  fi
}

OUTPUT="${OUTPUT:-$(pwd)}"
SOURCE="$(pwd)/source"
BUILD="$(pwd)/build-${CRT}/${TARGET}"
BOOTSTRAP="$(pwd)/bootstrap-${CRT}/${TARGET}"
PREFIX="$(pwd)/prefix-${CRT}/${TARGET}"
FINAL="$(pwd)/${NAME}"
LOG_DIR="$(pwd)/logs/${UARCH}-${CRT}"
mkdir -p "${LOG_DIR}"

download_all "${SOURCE}"

export PATH="${BOOTSTRAP}/bin:${PATH}"

# ---------------------------------------------------------------------------
# 阶段 A + B
# ---------------------------------------------------------------------------
CROSS_STAMP="${PREFIX}/.cross-complete"
CROSS_READY=0
if [ -f "${CROSS_STAMP}" ] \
   && [ "$(cat "${CROSS_STAMP}")" = "${CORE_BUILD_ID}" ] \
   && [ -x "${BOOTSTRAP}/bin/${TARGET}-gcc" ] \
   && [ -d "${PREFIX}/lib" ]; then
  echo ">>> cross toolchain already built (core id match), skipping bootstrap + dependencies"
  CROSS_READY=1
fi

if [ "${CROSS_READY}" -eq 0 ]; then

pushd_build "${BUILD}/x-binutils"
run_logged "${LOG_DIR}/x-binutils-configure.log" \
  "${SOURCE}/binutils-${BINUTILS_VERSION}/configure" \
  --prefix="${BOOTSTRAP}"                        \
  --with-sysroot="${BOOTSTRAP}"                  \
  --build="${TARGET}"                            \
  --host="${TARGET}"                             \
  --target="${TARGET}"                           \
  --enable-plugins                               \
  --disable-nls                                  \
  --disable-shared                               \
  --enable-static                                \
  --disable-multilib                             \
  --disable-werror                               \
  LDFLAGS="-static"
run_logged "${LOG_DIR}/x-binutils.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/x-binutils-install.log" make install
popd

pushd_build "${BUILD}/x-mingw-w64-headers"
run_logged "${LOG_DIR}/x-headers-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-headers/configure" \
  --prefix="${BOOTSTRAP}"                                           \
  --build="${TARGET}"               \
  --host="${TARGET}"                                                \
  --target="${TARGET}"                   \
  --with-default-win32-winnt=0x0A00                                 \
  ${EXTRA_CRT_ARGS}
run_logged "${LOG_DIR}/x-headers.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/x-headers-install.log" make install
ln -sTf "${BOOTSTRAP}" "${BOOTSTRAP}/mingw"
popd

pushd_build "${BUILD}/x-gcc"
run_logged "${LOG_DIR}/x-gcc-configure.log" \
  "${SOURCE}/gcc-${GCC_VERSION}/configure" \
  --prefix="${BOOTSTRAP}"                \
  --build="${TARGET}"               \
  --host="${TARGET}"                     \
  --target="${TARGET}"                   \
  --enable-static                        \
  --disable-shared                       \
  --disable-lto                          \
  --disable-nls                          \
  --disable-multilib                     \
  --disable-werror                       \
  --disable-libgomp                      \
  --enable-tls                           \
  --enable-languages=c,c++               \
  --enable-threads=posix                 \
  --enable-checking=release              \
  --enable-large-address-aware           \
  --enable-libstdcxx-threads             \
  --disable-libstdcxx-pch                \
  --disable-libstdcxx-verbose            \
  --disable-bootstrap                    \
  CFLAGS="${GCC_OPT_FLAGS}"              \
  CXXFLAGS="${GCC_OPT_FLAGS}"            \
  LDFLAGS="-static"                      \
  ${EXTRA_GCC_ARGS}
run_logged "${LOG_DIR}/x-gcc.log" make -j"${JOBS}" all-gcc
run_logged "${LOG_DIR}/x-gcc-install-gcc.log" make install-gcc
popd

pushd_build "${BUILD}/x-mingw-w64-crt"
run_logged "${LOG_DIR}/x-crt-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-crt/configure" \
  --prefix="${BOOTSTRAP}"                                       \
  --with-sysroot="${BOOTSTRAP}"                                 \
  --build="${TARGET}"                                           \
  --host="${TARGET}"                                            \
  --target="${TARGET}"                                          \
  LDFLAGS="-static"                                             \
  --enable-warnings=0                                           \
  ${EXTRA_CRT_ARGS}
run_logged "${LOG_DIR}/x-crt.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/x-crt-install.log" make install
popd

pushd_build "${BUILD}/x-mingw-w64-winpthreads"
run_logged "${LOG_DIR}/x-winpthreads-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-libraries/winpthreads/configure" \
  --prefix="${BOOTSTRAP}"                    \
  --with-sysroot="${BOOTSTRAP}"              \
  --build="${TARGET}"                        \
  --host="${TARGET}"                         \
  --target="${TARGET}"                       \
  --disable-dependency-tracking              \
  --enable-static                            \
  --disable-shared                           \
  LDFLAGS="-static"
run_logged "${LOG_DIR}/x-winpthreads.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/x-winpthreads-install.log" make install
popd

pushd "${BUILD}/x-gcc"
run_logged "${LOG_DIR}/x-gcc-all.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/x-gcc-all-install.log" make install
popd

pushd_build "${BUILD}/zstd"
run_logged "${LOG_DIR}/zstd-configure.log" \
  cmake "${SOURCE}/zstd-${ZSTD_VERSION}/build/cmake" \
  -G Ninja                                       \
  -DCMAKE_BUILD_TYPE=Release                     \
  -DCMAKE_INSTALL_PREFIX="${PREFIX}"             \
  -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER      \
  -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY       \
  -DCMAKE_C_COMPILER="${TARGET}-gcc"             \
  -DCMAKE_CXX_COMPILER="${TARGET}-g++"           \
  -DCMAKE_EXE_LINKER_FLAGS="-s"                  \
  -DZSTD_BUILD_STATIC=ON                         \
  -DZSTD_BUILD_SHARED=OFF                        \
  -DZSTD_BUILD_PROGRAMS=OFF                      \
  -DZSTD_BUILD_CONTRIB=OFF                       \
  -DZSTD_BUILD_TESTS=OFF
run_logged "${LOG_DIR}/zstd.log" ninja -j"${JOBS}"
run_logged "${LOG_DIR}/zstd-install.log" ninja install
popd

pushd_build "${BUILD}/gmp"
run_logged "${LOG_DIR}/gmp-configure.log" \
  "${SOURCE}/gmp-${GMP_VERSION}/configure" \
  --prefix="${PREFIX}"                   \
  --build="${TARGET}"                    \
  --host="${TARGET}"                     \
  --target="${TARGET}"                   \
  --disable-shared                       \
  --enable-static                        \
  --enable-fat                           \
  CC="${TARGET}-gcc"                     \
  LDFLAGS="-static"                      \
  CFLAGS="-O2 -std=gnu17"
run_logged "${LOG_DIR}/gmp.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/gmp-install.log" make install
popd

pushd_build "${BUILD}/mpfr"
run_logged "${LOG_DIR}/mpfr-configure.log" \
  "${SOURCE}/mpfr-${MPFR_VERSION}/configure" \
  --prefix="${PREFIX}"                     \
  --build="${TARGET}"                      \
  --host="${TARGET}"                       \
  --target="${TARGET}"                     \
  --disable-shared                         \
  --enable-static                          \
  LDFLAGS="-static"                        \
  --with-gmp-build="${BUILD}/gmp"
run_logged "${LOG_DIR}/mpfr.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/mpfr-install.log" make install
popd

pushd_build "${BUILD}/mpc"
run_logged "${LOG_DIR}/mpc-configure.log" \
  "${SOURCE}/mpc-${MPC_VERSION}/configure" \
  --prefix="${PREFIX}"                   \
  --build="${TARGET}"                    \
  --host="${TARGET}"                     \
  --target="${TARGET}"                   \
  --disable-shared                       \
  --enable-static                        \
  LDFLAGS="-static"                      \
  --with-gmp="${PREFIX}"                 \
  --with-mpfr="${PREFIX}"
run_logged "${LOG_DIR}/mpc.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/mpc-install.log" make install
popd

pushd_build "${BUILD}/isl"
run_logged "${LOG_DIR}/isl-configure.log" \
  "${SOURCE}/isl-${ISL_VERSION}/configure" \
  --prefix="${PREFIX}"                   \
  --build="${TARGET}"                    \
  --host="${TARGET}"                     \
  --target="${TARGET}"                   \
  --disable-shared                       \
  --enable-static                        \
  LDFLAGS="-static"                      \
  --with-gmp-prefix="${PREFIX}"
run_logged "${LOG_DIR}/isl.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/isl-install.log" make install
popd

echo "${CORE_BUILD_ID}" > "${CROSS_STAMP}"
echo ">>> cross toolchain build complete"

fi

# ---------------------------------------------------------------------------
# 阶段 C 核心部分
# ---------------------------------------------------------------------------
FINAL_CORE_STAMP="${FINAL}/.final-core-complete"
FINAL_CORE_READY=0

if [ -f "${FINAL_CORE_STAMP}" ] \
   && [ "$(cat "${FINAL_CORE_STAMP}")" = "${CORE_BUILD_ID}" ] \
   && { [ -x "${FINAL}/bin/${TARGET}-gcc" ] || [ -x "${FINAL}/bin/${TARGET}-gcc" ]; }; then
  echo ">>> final core already built (core id match), skipping binutils/mingw/gcc"
  FINAL_CORE_READY=1
fi

if [ "${FINAL_CORE_READY}" -eq 0 ]; then

pushd_build "${BUILD}/binutils"
run_logged "${LOG_DIR}/binutils-configure.log" \
  "${SOURCE}/binutils-${BINUTILS_VERSION}/configure" \
  --prefix="${FINAL}"                              \
  --with-sysroot="${FINAL}"                        \
  --build="${TARGET}"                              \
  --host="${TARGET}"                               \
  --target="${ARCH}-w64-mingw32"                   \
  --enable-lto                                   \
  --disable-shared                               \
  --enable-static                                \
  --enable-plugins                               \
  --disable-nls                                  \
  --disable-multilib                             \
  --disable-werror                               \
  --with-gmp="${PREFIX}"                         \
  --with-mpfr="${PREFIX}"                        \
  --with-mpc="${PREFIX}"                         \
  --with-isl="${PREFIX}"                         \
  --with-zstd="${PREFIX}"                        \
  ${BINUTILS_EXTRA}                              \
  LDFLAGS="-static"
run_logged "${LOG_DIR}/binutils.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/binutils-install.log" make install
popd

pushd_build "${BUILD}/mingw-w64-headers"
run_logged "${LOG_DIR}/headers-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-headers/configure" \
  --prefix="${FINAL}/${TARGET}"                                   \
  --build="${TARGET}"                    \
  --host="${TARGET}"                                              \
  --target="${ARCH}-w64-mingw32"       \
  --with-default-win32-winnt=0x0A00                               \
  ${EXTRA_CRT_ARGS}
run_logged "${LOG_DIR}/headers.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/headers-install.log" make install
ln -sTf "${FINAL}/${TARGET}" "${FINAL}/mingw"
popd

pushd_build "${BUILD}/mingw-w64-crt"
run_logged "${LOG_DIR}/crt-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-crt/configure" \
  --prefix="${FINAL}/${TARGET}"                               \
  --with-sysroot="${FINAL}/${TARGET}"                         \
  --build="${TARGET}"                    \
  --host="${TARGET}"                                          \
  --target="${ARCH}-w64-mingw32"       \
  --disable-dependency-tracking                               \
  --enable-warnings=0                                         \
  LDFLAGS="-static"                                           \
  ${EXTRA_CRT_ARGS}
run_logged "${LOG_DIR}/crt.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/crt-install.log" make install
popd

pushd_build "${BUILD}/gcc"
run_logged "${LOG_DIR}/gcc-configure.log" \
  "${SOURCE}/gcc-${GCC_VERSION}/configure" \
  --prefix="${FINAL}"                  \
  --with-sysroot="${FINAL}"            \
  --build="${TARGET}"                  \
  --target="${ARCH}-w64-mingw32"       \
  --host="${TARGET}"                   \
  --disable-dependency-tracking        \
  --disable-nls                        \
  --disable-multilib                   \
  --disable-werror                     \
  --disable-shared                     \
  --enable-static                      \
  --enable-lto                         \
  --enable-tls                         \
  --enable-languages=c,c++,lto         \
  --enable-libgomp                     \
  --enable-threads=posix               \
  --enable-checking=release            \
  --enable-mingw-wildcard              \
  --enable-large-address-aware         \
  --enable-libstdcxx-threads           \
  --disable-libstdcxx-pch              \
  --disable-libstdcxx-verbose          \
  --disable-win32-registry             \
  ${GCC_ARCH_ARGS}                     \
  ${EXTRA_GCC_ARGS}                    \
  CFLAGS="${GCC_OPT_FLAGS}"            \
  CXXFLAGS="${GCC_OPT_FLAGS}"          \
  LDFLAGS="-static"                    \
  --with-gmp="${PREFIX}"               \
  --with-mpfr="${PREFIX}"              \
  --with-mpc="${PREFIX}"               \
  --with-isl="${PREFIX}"               \
  --with-zstd="${PREFIX}"
run_logged "${LOG_DIR}/gcc.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/gcc-install.log" make install
popd

pushd_build "${BUILD}/mingw-w64-winpthreads"
run_logged "${LOG_DIR}/winpthreads-configure.log" \
  "${SOURCE}/mingw-w64-v${MINGW_VERSION}/mingw-w64-libraries/winpthreads/configure" \
  --prefix="${FINAL}/${TARGET}"            \
  --with-sysroot="${FINAL}/${TARGET}"      \
  --build="${TARGET}"                      \
  --host="${TARGET}"                       \
  --target="${ARCH}-w64-mingw32"           \
  --disable-dependency-tracking            \
  --disable-shared                         \
  --enable-static                          \
  LDFLAGS="-static"
run_logged "${LOG_DIR}/winpthreads.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/winpthreads-install.log" make install
popd

echo "${CORE_BUILD_ID}" > "${FINAL_CORE_STAMP}"
echo ">>> final core build complete"

fi

# ---------------------------------------------------------------------------
# 阶段 C 工具部分：按组缓存
# CMake 单独一组，Ninja+Make 一组
# ---------------------------------------------------------------------------

# ---- CMake ----
CMAKE_BUILD_ID="$(cat <<EOF | sha256sum | cut -d' ' -f1
CMAKE=${CMAKE_VERSION}
CRT=${CRT}
UARCH=${UARCH}
EOF
)"
CMAKE_STAMP="${FINAL}/.cmake-complete"
CMAKE_READY=0
if [ -f "${CMAKE_STAMP}" ] \
   && [ "$(cat "${CMAKE_STAMP}")" = "${CMAKE_BUILD_ID}" ] \
   && [ -x "${FINAL}/bin/cmake" ]; then
  echo ">>> cmake already built (id match), skipping"
  CMAKE_READY=1
fi

if [ "${CMAKE_READY}" -eq 0 ]; then
pushd_build "${BUILD}/cmake"
run_logged "${LOG_DIR}/cmake-configure.log" \
  cmake "${SOURCE}/cmake-${CMAKE_VERSION}"       \
  -G Ninja                                       \
  -DCMAKE_BUILD_TYPE=Release                     \
  -DCMAKE_INSTALL_PREFIX="${FINAL}"              \
  -DCMAKE_DATA_DIR=share/cmake-4                 \
  -DCMAKE_DOC_DIR=share/cmake-4/doc              \
  -DCMAKE_MAN_DIR=share/cmake-4/man              \
  -DCMAKE_INFO_DIR=share/cmake-4/info            \
  -DCMAKE_C_COMPILER="${TARGET}-gcc"             \
  -DCMAKE_CXX_COMPILER="${TARGET}-g++"           \
  -DCMAKE_RC_COMPILER="${TARGET}-windres"        \
  -DCMAKE_EXE_LINKER_FLAGS="-s"                  \
  -DCMAKE_BOOTSTRAP=ON                           \
  -DBUILD_TESTING=OFF
run_logged "${LOG_DIR}/cmake-build.log" ninja -j"${JOBS}"
run_logged "${LOG_DIR}/cmake-install.log" ninja install
popd
echo "${CMAKE_BUILD_ID}" > "${CMAKE_STAMP}"
echo ">>> cmake build complete"
fi

# ---- Ninja + Make + ccache ----
MISC_BUILD_ID="$(cat <<EOF | sha256sum | cut -d' ' -f1
NINJA=${NINJA_VERSION}
MAKE=${MAKE_VERSION}
CCACHE=${CCACHE_VERSION}
CRT=${CRT}
UARCH=${UARCH}
EOF
)"
MISC_STAMP="${FINAL}/.misc-complete"
MISC_READY=0
if [ -f "${MISC_STAMP}" ] \
   && [ "$(cat "${MISC_STAMP}")" = "${MISC_BUILD_ID}" ] \
   && [ -x "${FINAL}/bin/ninja" ] \
   && [ -x "${FINAL}/bin/make" ] ; then
  echo ">>> ninja/make already built (id match), skipping"
  MISC_READY=1
fi

if [ "${MISC_READY}" -eq 0 ]; then
pushd_build "${BUILD}/ninja"
run_logged "${LOG_DIR}/ninja-configure.log" \
  cmake "${SOURCE}/ninja-${NINJA_VERSION}"       \
  -G Ninja                                       \
  -DCMAKE_BUILD_TYPE=Release                     \
  -DCMAKE_C_COMPILER="${TARGET}-gcc"             \
  -DCMAKE_CXX_COMPILER="${TARGET}-g++"           \
  -DCMAKE_EXE_LINKER_FLAGS="-s"                  \
  -DBUILD_TESTING=OFF
run_logged "${LOG_DIR}/ninja-build.log" ninja -j"${JOBS}"
run_logged "${LOG_DIR}/ninja-install.log" ninja install
popd

pushd_build "${BUILD}/make"
run_logged "${LOG_DIR}/make-configure.log" \
  "${SOURCE}/make-${MAKE_VERSION}/configure" \
  --prefix="${FINAL}"                      \
  --build="${TARGET}"                      \
  --host="${TARGET}"                       \
  --target="${ARCH}-w64-mingw32"       \
  --disable-nls                            \
  --disable-rpath                          \
  --enable-case-insensitive-file-system    \
  LDFLAGS="-static"                        \
  CFLAGS="-O2 -std=gnu17"
run_logged "${LOG_DIR}/make.log" make -j"${JOBS}"
run_logged "${LOG_DIR}/make-install.log" make install
popd

echo "${MISC_BUILD_ID}" > "${MISC_STAMP}"
echo ">>> ninja/make build complete"
fi

# ---------------------------------------------------------------------------
# 清理与打包
# ---------------------------------------------------------------------------
rm -rf "${FINAL}/bin/ld.bfd.exe" "${FINAL}/${TARGET}/bin/ld.bfd.exe"
rm -rf "${FINAL}/share/cmake-4/doc"     \
       "${FINAL}/share/cmake-4/man"     \
       "${FINAL}/share/cmake-4/Help"    \
       "${FINAL}/share/bash-completion" \
       "${FINAL}/share/emacs"           \
       "${FINAL}/share/vim"             \
       "${FINAL}/share/aclocal"         \
       "${FINAL}/share/info"            \
       "${FINAL}/share/man"

# 删除 libtool 元数据文件 .la —— Windows 下运行工具链不需要它们
find "${FINAL}" -type f -name '*.la' -delete

find "${FINAL}" -type f -name '*.exe' -print0 | \
  xargs -0 -r "${TARGET}-strip" --strip-unneeded

find "${FINAL}" -type f -name '*.dll' -print0 | \
  xargs -0 -r "${TARGET}-strip" --strip-unneeded

rm -f "${FINAL}/mingw"

SEVENZ="$(command -v 7zr || command -v 7za || command -v 7zz || command -v 7z || true)"
if [ -z "${SEVENZ}" ]; then
  echo "7z/7za/7zr/7zz not found, skipping archive creation" >&2
else
  "${SEVENZ}" a -mx9 -mqs=on -mmt=on "${OUTPUT}/${NAME}.7z" "${FINAL}" \
    -xr'!.*-complete'
fi

if [[ -v GITHUB_OUTPUT ]]; then
  echo "GCC_VERSION=${GCC_VERSION}"             >>"${GITHUB_OUTPUT}"
  echo "MINGW_VERSION=${MINGW_VERSION}"         >>"${GITHUB_OUTPUT}"
  echo "BINUTILS_VERSION=${BINUTILS_VERSION}"   >>"${GITHUB_OUTPUT}"
  echo "MAKE_VERSION=${MAKE_VERSION}"           >>"${GITHUB_OUTPUT}"
  echo "UARCH=${UARCH}"                         >>"${GITHUB_OUTPUT}"
  echo "CRT=${CRT}"                             >>"${GITHUB_OUTPUT}"
  echo "ARCHIVE_NAME=${NAME}.7z"                >>"${GITHUB_OUTPUT}"
fi