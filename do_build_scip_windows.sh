#!/bin/bash
# Build SCIP (with Ipopt, GCG and, for the SoPlex variant, SoPlex) on Windows
# with MSVC, and package the installed libraries.
#
# Usage: ./do_build_scip_windows.sh [spx] [cpx]
#   spx  SCIP with SoPlex as LP solver   -> workspace/libscip-windows.zip
#   cpx  SCIP with CPLEX as LP solver    -> workspace/libscip-windows-cpx.zip
#   No argument builds both variants.
#
# Environment:
#   CPLEX_DIR      CPLEX root with include/ilcplex/cplex.h and lib/win64/cplex<ver>.lib
#                  (cpx only; default ../solver-libraries-win64/cplex/2220).
#   CPLEX_LIBRARY  Explicit CPLEX import library, overrides the search in CPLEX_DIR.
#   WORKSPACE      Work directory (default ./workspace). Downloads are reused.
#   CMAKE          CMake executable (default: cmake in PATH, else the one of Visual Studio).
#   CMAKE_GENERATOR  Optional generator, e.g. "Visual Studio 17 2022" (default: CMake's newest VS).
#   RUN_TESTS      1 to run ctest after building SCIP (default 0).
#   BUILD_GCG      0 to skip GCG (default 1).
#   SHARED         on for shared SCIP and GCG libraries (DLLs, as before); default off:
#                  static libraries, linked into the AMPL drivers.
#   MT             Static MSVC runtime (/MT) for SoPlex, SCIP and GCG; default on with
#                  static libraries (the AMPL drivers use /MT), off with shared ones.
#   SCIP_CPX_LIBNAME  Library base name of SCIP in the cpx variant (default scipcpx:
#                  libscipcpx.lib, and libscipcpx.dll when shared), so both variants
#                  can be installed side by side;
#                  empty keeps libscip.
#   GCG_CPX_LIBNAME   Same for GCG (default gcgcpx; empty keeps libgcg).
#   GCG_LTO        GCG's link-time optimization (GCG option LTO, on by default in
#                  GCG): default off here; on makes libgcg hold compiler-specific
#                  intermediate code, so programs linking it need the very same
#                  compiler version (and the library is several times larger).
#   GCG_OPENMP     on: GCG with OpenMP (parallel pricing, GCG parameter
#                  pricing/masterpricer/nthreads), compiled with /openmp:llvm;
#                  the package then contains libomp140.x86_64.dll, which programs
#                  linking libgcg need. Default on; off: no OpenMP, as before.
#
# The CPLEX variant links the CPLEX DLL import library; CPLEX binaries are
# not included in its package and must come from the CPLEX distribution.
set -euo pipefail

# ----------------------------
# Configurable versions
# ----------------------------
IPOPT_VERSION="3.14.20"
SOPLEX_VERSION="8.1.0"
SCIP_VERSION="10.1.0"
GCG_VERSION="4.1.0"
BUILD_MODE="Release"
SHARED="${SHARED:-off}"
if [ "$SHARED" = on ]; then MT="${MT:-off}"; else MT="${MT:-on}"; fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKSPACE="${WORKSPACE:-$SCRIPT_DIR/workspace}"
DOWNLOADS="$WORKSPACE/downloads"
RUN_TESTS="${RUN_TESTS:-0}"
BUILD_GCG="${BUILD_GCG:-1}"
SCIP_CPX_LIBNAME="${SCIP_CPX_LIBNAME-scipcpx}"
GCG_CPX_LIBNAME="${GCG_CPX_LIBNAME-gcgcpx}"
GCG_LTO="${GCG_LTO:-off}"
GCG_OPENMP="${GCG_OPENMP:-on}"
VARIANTS=("$@")
[ ${#VARIANTS[@]} -eq 0 ] && VARIANTS=(spx cpx)

# ----------------------------
# Tools
# ----------------------------
find_cmake() {
  if [ -n "${CMAKE:-}" ]; then return; fi
  if command -v cmake >/dev/null 2>&1; then CMAKE=cmake; return; fi
  # Fall back to the CMake bundled with the newest Visual Studio installation.
  local vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
  local vs
  vs="$("$vswhere" -latest -products '*' -property installationPath | tr -d '\r')"
  CMAKE="$(cygpath -u "$vs")/Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe"
  [ -x "$CMAKE" ] || { echo "CMake not found" >&2; exit 1; }
}

# Configure arguments common to all CMake projects built here.
cmake_configure() {
  local src="$1" bld="$2" prefix="$3"; shift 3
  local gen=()
  [ -n "${CMAKE_GENERATOR:-}" ] && gen=(-G "$CMAKE_GENERATOR")
  # SCIP and GCG set policy CMP0091, under which the /MT that GCG appends to the
  # flags is ignored: select the runtime through CMAKE_MSVC_RUNTIME_LIBRARY too.
  # (-U: a build folder configured with MT=on returns to the default.)
  local rt=(-UCMAKE_MSVC_RUNTIME_LIBRARY)
  [ "$MT" = on ] && rt=("-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded\$<\$<CONFIG:Debug>:Debug>")
  "$CMAKE" "${gen[@]}" -A x64 -S "$src" -B "$bld" \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_BUILD_TYPE=$BUILD_MODE "${rt[@]}" "$@"
  "$CMAKE" --build "$bld" --config $BUILD_MODE --parallel
  "$CMAKE" --install "$bld" --config $BUILD_MODE
}

# download URL FILE: fetch once into the downloads cache.
download() {
  mkdir -p "$DOWNLOADS"
  [ -f "$DOWNLOADS/$2" ] && return 0
  # Download beside and rename, so an interrupted transfer is never taken for the
  # file. Retry whole transfers (curl --retry does not cover resets mid-transfer)
  # and abort stalls (below 1 kB/s for 60 s).
  local i
  for i in 1 2 3; do
    curl -fL --retry 3 --speed-limit 1024 --speed-time 60 -o "$DOWNLOADS/$2.part" "$1" &&
      mv "$DOWNLOADS/$2.part" "$DOWNLOADS/$2" && return 0
    echo "Download failed (attempt $i of 3): $1" >&2
    sleep 10
  done
  return 1
}


extract_zip() {
  mkdir -p "$2"
  (cd "$2" && "$CMAKE" -E tar xf "$1")
}

# fetch_source NAME VERSION: extract github.com/scipopt/NAME tag vVERSION
# into $WORKSPACE/NAME-VERSION (once).
fetch_source() {
  local name="$1" ver="$2"
  download "https://github.com/scipopt/$name/archive/refs/tags/v$ver.zip" "$name-$ver.zip"
  [ -d "$WORKSPACE/$name-$ver" ] || extract_zip "$DOWNLOADS/$name-$ver.zip" "$WORKSPACE"
}

# ----------------------------
# Components
# ----------------------------
# Ipopt: official MSVC binaries (MD runtime) unpacked into the prefix.
install_ipopt() {
  local prefix="$1" pkg="Ipopt-$IPOPT_VERSION-win64-msvs2022-md"
  download "https://github.com/coin-or/Ipopt/releases/download/releases%2F$IPOPT_VERSION/$pkg.zip" "$pkg.zip"
  rm -rf "$WORKSPACE/$pkg"
  extract_zip "$DOWNLOADS/$pkg.zip" "$WORKSPACE"
  mkdir -p "$prefix"
  cp -r "$WORKSPACE/$pkg"/. "$prefix"/
  # SCIP's FindIPOPT looks for ipopt.lib.
  mv "$prefix/lib/ipopt.dll.lib" "$prefix/lib/ipopt.lib"
}

# SoPlex library only: Boost would only be needed for the soplex binary.
build_soplex() {
  local prefix="$1"
  fetch_source soplex $SOPLEX_VERSION
  cmake_configure "$WORKSPACE/soplex-$SOPLEX_VERSION" "$WORKSPACE/build-soplex-$SOPLEX_VERSION" "$prefix" \
    -DBOOST=false -DPAPILO=false -DGMP=false -DMPFR=false -DZLIB=false -DMT=$MT
}

# build_scip LPS PREFIX BUILDDIR [extra cmake args]
build_scip() {
  local lps="$1" prefix="$2" bld="$3"; shift 3
  fetch_source scip $SCIP_VERSION
  # TPI=tny enables the concurrent solve used for tech:threads.
  # AMPL=off: SCIP's own .nl reader carries an older copy of MP, whose symbols clash
  # with those of the AMPL drivers linking libscip (ampl/solvers-private#118).
  cmake_configure "$WORKSPACE/scip-$SCIP_VERSION" "$bld" "$prefix" \
    -DSHARED=$SHARED -DMT=$MT -DLPS=$lps -DSYM=snauty -DTPI=tny \
    -DPAPILO=false -DZIMPL=false -DAMPL=false -DZLIB=false -DREADLINE=false -DGMP=false \
    -DIPOPT=true -DIPOPT_DIR="$prefix" "$@"
  if [ "$RUN_TESTS" = 1 ]; then
    (cd "$bld" && "$(dirname "$CMAKE")/ctest" -C $BUILD_MODE --output-on-failure)
  fi
}

# libname_args PROJECT TARGET NAME: set LIBNAME_ARGS to the CMake arguments renaming
# the library TARGET of PROJECT to NAME (cmake/libname.cmake). An empty NAME keeps
# the original name, also in a build folder configured with a name before.
libname_args() {
  LIBNAME_ARGS=("-UCMAKE_PROJECT_$1_INCLUDE")
  [ -n "$3" ] || return 0
  LIBNAME_ARGS=("-DCMAKE_PROJECT_$1_INCLUDE=$(cygpath -m "$SCRIPT_DIR/cmake/libname.cmake")"
                "-DLIBNAME_TARGET=$2" "-DLIBNAME_OUTPUT=$3")
}

# gcg_openmp_args: CMake arguments for GCG's OpenMP (parallel pricing). GCG needs
# OpenMP 3 features (tasks, atomic read/write) beyond MSVC's /openmp (2.0), so it
# disables OpenMP with MSVC; /openmp:llvm with /openmp:experimental provides them
# and uses the LLVM runtime libomp140.x86_64.dll.
# Sets the array GCG_OPENMP_ARGS.
gcg_openmp_args() {
  if [ "$GCG_OPENMP" = on ]; then
    local f="/openmp:llvm /openmp:experimental"
    GCG_OPENMP_ARGS=(-DOPENMP=ON "-DOpenMP_C_FLAGS=$f" "-DOpenMP_CXX_FLAGS=$f"
                     -DOpenMP_C_LIB_NAMES= -DOpenMP_CXX_LIB_NAMES=)
  else
    GCG_OPENMP_ARGS=(-DOPENMP=OFF)
  fi
}

# build_gcg PREFIX BUILDDIR [extra cmake args]
build_gcg() {
  local prefix="$1" bld="$2"; shift 2
  [ "$BUILD_GCG" = 1 ] || return 0
  fetch_source gcg $GCG_VERSION
  gcg_openmp_args
  cmake_configure "$WORKSPACE/gcg-$GCG_VERSION" "$bld" "$prefix" \
    -DSHARED=$SHARED -DMT=$MT -DGMP=false -DSYM=none -DSCIP_DIR="$prefix/lib/cmake/scip" -DLTO=$GCG_LTO \
    "${GCG_OPENMP_ARGS[@]}" "$@"
  [ "$GCG_OPENMP" = on ] && copy_openmp_runtime "$prefix"
  return 0
}

# copy_openmp_runtime PREFIX: the LLVM OpenMP runtime next to gcg.exe (package
# bin/), from the Visual C++ redistributable installed in System32.
copy_openmp_runtime() {
  local dll=/c/Windows/System32/libomp140.x86_64.dll
  [ -f "$dll" ] || { echo "$dll not found (Visual C++ redistributable)" >&2; exit 1; }
  cp "$dll" "$1/bin/"
}

# smoke_test PREFIX LPNAME [PATHDIR]: solve a MIP and an MINLP (Ipopt) from SCIP's
# test instances with the installed scip.exe, a MIP with gcg.exe, and check the
# LP solver in the banners.
smoke_test() {
  local prefix="$1" lp="$2" extra="${3:-}" inst="$WORKSPACE/scip-$SCIP_VERSION/check/instances" f out
  [ -n "$extra" ] && extra="$(cygpath -u "$extra")"  # PATH needs POSIX form
  inst="$(cygpath -m "$inst")"  # inside -c, MSYS does not translate paths for scip.exe
  for f in MIP/flugpl.mps MINLP/gastrans.osil; do
    out="$(PATH="$prefix/bin:$extra:$PATH" "$prefix/bin/scip.exe" -c "read $inst/$f opt quit")"
    echo "$out" | grep -E "^SCIP version|^SCIP Status|^Primal Bound"
    echo "$out" | grep -q "LP solver: $lp" || { echo "Smoke test: LP solver $lp not used" >&2; exit 1; }
    echo "$out" | grep -q "optimal solution found" || { echo "Smoke test failed on $f" >&2; exit 1; }
  done
  # gcg uses libscip.dll and the same LP solver.
  if [ "$BUILD_GCG" = 1 ]; then
    out="$(PATH="$prefix/bin:$extra:$PATH" "$prefix/bin/gcg.exe" -c "read $inst/MIP/flugpl.mps opt quit")"
    echo "$out" | grep -E "^GCG version|^SCIP Status"
    echo "$out" | grep -q "LP solver: $lp" || { echo "Smoke test: gcg does not use $lp" >&2; exit 1; }
    echo "$out" | grep -q "optimal solution found" || { echo "Smoke test failed for gcg" >&2; exit 1; }
  fi
}

# relative_cmake_paths PREFIX: the installed CMake files name other packages (SCIP,
# for GCG) and static libraries' dependencies (ipopt.lib) by absolute path; make
# paths below PREFIX relative to the unpacked package. Paths elsewhere (CPLEX) are
# left as they are.
relative_cmake_paths() {
  local prefix f; prefix="$(cygpath -m "$1")"
  for f in "$1"/lib/cmake/*/*-targets*.cmake; do
    sed -i "s|$prefix/|\${_IMPORT_PREFIX}/|g" "$f"
  done
  for f in "$1"/lib/cmake/*/*-config.cmake; do
    sed -i "s|$prefix/|\${CMAKE_CURRENT_LIST_DIR}/../../../|g" "$f"
  done
}

# package PREFIX ZIPNAME: zip lib, include and bin with the prefix folder name on top.
package() {
  local prefix="$1" zip="$2"
  relative_cmake_paths "$prefix"
  rm -f "$WORKSPACE/$zip"
  (cd "$(dirname "$prefix")" && "$CMAKE" -E tar cf "$WORKSPACE/$zip" --format=zip \
     "$(basename "$prefix")/lib" "$(basename "$prefix")/include" "$(basename "$prefix")/bin")
}

# ----------------------------
# Variants
# ----------------------------
build_variant_spx() {
  local prefix="$WORKSPACE/scip_install"
  rm -rf "$prefix"
  install_ipopt "$prefix"
  build_soplex "$prefix"
  build_scip spx "$prefix" "$WORKSPACE/build-scip-$SCIP_VERSION-spx" -DSOPLEX_DIR="$prefix/lib/cmake/soplex"
  build_gcg "$prefix" "$WORKSPACE/build-gcg-$GCG_VERSION-spx"
  smoke_test "$prefix" SoPlex
  package "$prefix" libscip-windows.zip
}

build_variant_cpx() {
  local prefix="$WORKSPACE/scip_install_cpx"
  local cplex_dir="${CPLEX_DIR:-$SCRIPT_DIR/../solver-libraries-win64/cplex/2220}"
  # Forward slashes: CI passes Windows paths, which CMake would read as escapes.
  cplex_dir="$(cygpath -m "$cplex_dir")"
  local cplex_lib="${CPLEX_LIBRARY:-$(ls "$cplex_dir"/lib/win64/cplex[0-9]*.lib 2>/dev/null | head -1)}"
  [ -f "$cplex_dir/include/ilcplex/cplex.h" ] || { echo "cplex.h not found under $cplex_dir" >&2; exit 1; }
  [ -f "$cplex_lib" ] || { echo "CPLEX library not found; set CPLEX_LIBRARY" >&2; exit 1; }
  rm -rf "$prefix"
  install_ipopt "$prefix"
  # SCIP's FindCPLEX does not know the CPLEX 22.1.2+ library names or the
  # lib/win64 layout, so pass the include directory and library directly.
  # Renamed libraries (SCIP_CPX_LIBNAME, GCG_CPX_LIBNAME): installable beside the spx variant.
  libname_args SCIP libscip "$SCIP_CPX_LIBNAME"
  build_scip cpx "$prefix" "$WORKSPACE/build-scip-$SCIP_VERSION-cpx" \
    -DCPLEX_DIR="$cplex_dir" -DCPLEX_INCLUDE_DIRS="$cplex_dir/include/ilcplex" \
    -DCPLEX_LIBRARY="$cplex_lib" ${LIBNAME_ARGS[@]+"${LIBNAME_ARGS[@]}"}
  libname_args GCG libgcg "$GCG_CPX_LIBNAME"
  build_gcg "$prefix" "$WORKSPACE/build-gcg-$GCG_VERSION-cpx" ${LIBNAME_ARGS[@]+"${LIBNAME_ARGS[@]}"}
  smoke_test "$prefix" CPLEX "$cplex_dir/lib/win64"
  package "$prefix" libscip-windows-cpx.zip
}

find_cmake
mkdir -p "$WORKSPACE"
for v in "${VARIANTS[@]}"; do
  case "$v" in
    spx) build_variant_spx ;;
    cpx) build_variant_cpx ;;
    *) echo "Unknown variant $v (expected spx or cpx)" >&2; exit 1 ;;
  esac
done
