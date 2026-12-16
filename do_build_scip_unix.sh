#!/bin/bash
# Build SCIP with Ipopt, GCG and (SoPlex variant) SoPlex on Linux or macOS,
# make the installation relocatable and package it.
#
# Usage: ./do_build_scip_unix.sh [spx] [cpx]
#   spx  SCIP with SoPlex as LP solver  -> workspace/libscip-<platform>.zip
#   cpx  SCIP with CPLEX as LP solver   -> workspace/libscip-<platform>-cpx.zip
#   No argument builds both variants.
# On Linux this runs inside a manylinux_2_28 container (see build_scip_linux.sh).
#
# Environment:
#   CPLEX_DIR   CPLEX root with include/ilcplex/cplex.h and lib/<platform>/libcplex<ver>.{so,dylib}
#               (cpx only). CPLEX files are linked against but never packaged.
#   WORKSPACE   Work directory (default ./workspace). Downloads are reused.
#   PLATFORM    Package name suffix (default linux64, linuxarm64, osx64 or osxarm64).
#   BUILD_GCG   0 to skip GCG (default 1).
#   SHARED      on for shared SCIP and GCG libraries (as before); default off: static
#               libraries (position-independent code), linked into the AMPL drivers.
#   SCIP_CPX_LIBNAME  Library base name of SCIP in the cpx variant (default scipcpx:
#               libscipcpx.a, or libscipcpx.so.<ver> / libscipcpx.<ver>.dylib when
#               shared), so both variants can be installed side by side; empty keeps libscip.
#   GCG_CPX_LIBNAME   Same for GCG (default gcgcpx; empty keeps libgcg).
#   GCG_LTO        GCG's link-time optimization (GCG option LTO, on by default in
#                  GCG): default off here; on makes libgcg hold compiler-specific
#                  intermediate code, so programs linking it need the very same
#                  compiler version (and the library is several times larger).
#   FC          Fortran compiler (macOS default: newest Homebrew gfortran).
set -euo pipefail

# ----------------------------
# Configurable versions
# ----------------------------
IPOPT_VERSION="3.14.20"
MUMPS_TP_VERSION="3.0.14"   # coin-or-tools/ThirdParty-Mumps
METIS_TP_VERSION="2.0.1"    # coin-or-tools/ThirdParty-Metis
LAPACK_VERSION="3.12.1"     # Linux only; macOS uses Accelerate
OPENMP_VERSION="21.1.8"     # macOS only (LLVM's libomp); Linux uses GCC's libgomp
JANSSON_VERSION="2.15.1"    # macOS only
SOPLEX_VERSION="8.1.0"
SCIP_VERSION="10.1.0"
GCG_VERSION="4.1.0"
BUILD_MODE="Release"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKSPACE="${WORKSPACE:-$SCRIPT_DIR/workspace}"
DOWNLOADS="$WORKSPACE/downloads"
BUILD_GCG="${BUILD_GCG:-1}"
SHARED="${SHARED:-off}"
SCIP_CPX_LIBNAME="${SCIP_CPX_LIBNAME-scipcpx}"
GCG_CPX_LIBNAME="${GCG_CPX_LIBNAME-gcgcpx}"
GCG_LTO="${GCG_LTO:-off}"
OS="$(uname -s)"
VARIANTS=("$@")
[ ${#VARIANTS[@]} -eq 0 ] && VARIANTS=(spx cpx)
for v in "${VARIANTS[@]}"; do  # fail before the long dependency build
  case "$v" in spx|cpx) ;; *) echo "Unknown variant $v (expected spx or cpx)" >&2; exit 1 ;; esac
done

# ----------------------------
# Platform settings
# ----------------------------
setup_platform() {
  local arch; arch="$(uname -m)"
  if [ "$OS" = Darwin ]; then
    NPROC="$(sysctl -n hw.logicalcpu)"
    DEFAULT_PLATFORM=$([ "$arch" = arm64 ] && echo osxarm64 || echo osx64)
    SHLIB_EXT=dylib
    LIBPATH_VAR=DYLD_LIBRARY_PATH
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
    if [ -z "${FC:-}" ]; then
      FC="$(ls "$(brew --prefix)"/bin/gfortran-[0-9]* 2>/dev/null | sort -V | tail -1)"
      [ -n "$FC" ] || FC=gfortran
    fi
    export FC
    # SCIP finds Ipopt and the coin-or libraries find each other through pkg-config.
    command -v pkg-config >/dev/null || brew install pkgconf
  else
    NPROC="$(nproc)"
    DEFAULT_PLATFORM=$([ "$arch" = aarch64 ] && echo linuxarm64 || echo linux64)
    SHLIB_EXT=so
    LIBPATH_VAR=LD_LIBRARY_PATH
  fi
  PLATFORM="${PLATFORM:-$DEFAULT_PLATFORM}"
}

# ----------------------------
# Helpers
# ----------------------------
download() {  # download URL FILE: fetch once into the downloads cache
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

# fetch_github OWNER/REPO TAG DIRNAME [tar args]: extract a tag archive into
# $WORKSPACE/src/DIRNAME (once); extra tar arguments, for example --exclude.
fetch_github() {
  local repo="$1" tag="$2" dir="$3" file="${3}.tar.gz"; shift 3
  download "https://github.com/$repo/archive/refs/tags/$tag.tar.gz" "$file"
  if [ ! -d "$WORKSPACE/src/$dir" ]; then
    # Extract beside and rename, so an interrupted extraction is redone next time.
    rm -rf "$WORKSPACE/src/$dir.part"
    mkdir -p "$WORKSPACE/src/$dir.part"
    tar -xzf "$DOWNLOADS/$file" -C "$WORKSPACE/src/$dir.part" --strip-components=1 "$@"
    mv "$WORKSPACE/src/$dir.part" "$WORKSPACE/src/$dir"
  fi
}

cmake_build() {  # cmake_build SRC BUILDDIR PREFIX [args]
  local src="$1" bld="$2" prefix="$3"; shift 3
  # lib, not lib64 (RHEL default): one library folder to relocate and package.
  cmake -S "$src" -B "$bld" -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_BUILD_TYPE=$BUILD_MODE -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "$@"
  cmake --build "$bld" --parallel "$NPROC"
  cmake --install "$bld"
}

autotools_build() {  # autotools_build SRC BUILDDIR [configure args]
  local src="$1" bld="$2"; shift 2
  rm -rf "$bld"; mkdir -p "$bld"
  (cd "$bld" && "$src/configure" "$@" && make -j"$NPROC" && make install)
}

# ----------------------------
# Ipopt chain: LAPACK (Linux), METIS, MUMPS, Ipopt as shared libraries
# in DEPS_PREFIX; copied into each variant's prefix.
# ----------------------------
lapack_flags() {
  if [ "$OS" = Darwin ]; then
    echo "-framework Accelerate"
  else
    # Static, position-independent reference LAPACK/BLAS, linked into MUMPS and Ipopt.
    echo "-L$DEPS_PREFIX/lib64 -L$DEPS_PREFIX/lib -llapack -lblas -lgfortran -lm"
  fi
}

build_lapack() {
  [ "$OS" = Darwin ] && return 0
  fetch_github Reference-LAPACK/lapack v$LAPACK_VERSION lapack-$LAPACK_VERSION
  cmake_build "$WORKSPACE/src/lapack-$LAPACK_VERSION" "$BUILD_ROOT/build-lapack" "$DEPS_PREFIX" \
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_TESTING=OFF \
    -DBUILD_INDEX64_EXTAPI=OFF \
    -DCMAKE_Fortran_COMPILER="${FC:-gfortran}"
}

build_ipopt_chain() {
  [ -f "$DEPS_STAMP" ] && return 0
  rm -rf "$DEPS_PREFIX"; mkdir -p "$DEPS_PREFIX"
  build_lapack
  local lapack; lapack="$(lapack_flags)"
  export PKG_CONFIG_PATH="$DEPS_PREFIX/lib/pkgconfig"
  local common=(--prefix="$DEPS_PREFIX" --enable-shared --disable-static ${FC:+F77="$FC" FC="$FC"})

  fetch_github coin-or-tools/ThirdParty-Metis releases/$METIS_TP_VERSION ThirdParty-Metis
  (cd "$WORKSPACE/src/ThirdParty-Metis" && [ -d metis-4.0 ] || ./get.Metis)
  # METIS 4 is old C: GCC 14 and clang reject its implicit declarations by default.
  autotools_build "$WORKSPACE/src/ThirdParty-Metis" "$BUILD_ROOT/build-metis" "${common[@]}" \
    ADD_CFLAGS="-Wno-implicit-function-declaration -Wno-incompatible-pointer-types -Wno-int-conversion"

  fetch_github coin-or-tools/ThirdParty-Mumps releases/$MUMPS_TP_VERSION ThirdParty-Mumps
  (cd "$WORKSPACE/src/ThirdParty-Mumps" && ls MUMPS >/dev/null 2>&1 || ./get.Mumps)
  autotools_build "$WORKSPACE/src/ThirdParty-Mumps" "$BUILD_ROOT/build-mumps" "${common[@]}" \
    --with-lapack-lflags="$lapack"

  fetch_github coin-or/Ipopt releases/$IPOPT_VERSION Ipopt-$IPOPT_VERSION
  autotools_build "$WORKSPACE/src/Ipopt-$IPOPT_VERSION" "$BUILD_ROOT/build-ipopt" "${common[@]}" \
    --disable-java --disable-sipopt --with-lapack-lflags="$lapack"
  touch "$DEPS_STAMP"
}

install_ipopt() {  # copy the Ipopt chain (no LAPACK archives) into PREFIX
  local prefix="$1"
  mkdir -p "$prefix"
  cp -R "$DEPS_PREFIX/include" "$prefix/"
  mkdir -p "$prefix/lib"
  cp -RP "$DEPS_PREFIX"/lib/*.$SHLIB_EXT* "$prefix/lib/"
  cp -R "$DEPS_PREFIX/lib/pkgconfig" "$prefix/lib/"
  # pkg-config files point at DEPS_PREFIX; retarget them to this prefix.
  sed -i.bak "s|$DEPS_PREFIX|$prefix|g" "$prefix"/lib/pkgconfig/*.pc && rm -f "$prefix"/lib/pkgconfig/*.bak
}

# ----------------------------
# SCIP components
# ----------------------------
build_soplex() {
  local prefix="$1"
  fetch_github scipopt/soplex v$SOPLEX_VERSION soplex-$SOPLEX_VERSION
  cmake_build "$WORKSPACE/src/soplex-$SOPLEX_VERSION" "$BUILD_ROOT/build-soplex-$SOPLEX_VERSION-$2" "$prefix" \
    -DBOOST=OFF -DPAPILO=OFF -DGMP=OFF -DMPFR=OFF -DZLIB=OFF \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON  # a static libscip links libsoplex.a, not libsoplex-pic.a
}

build_scip() {  # build_scip LPS PREFIX [extra cmake args]
  local lps="$1" prefix="$2"; shift 2
  fetch_github scipopt/scip v$SCIP_VERSION scip-$SCIP_VERSION
  # Static libscip exports its Ipopt dependency; found through pkg-config, that is
  # the target PkgConfig::_PC_IPOPT, unknown to users of the installed package (GCG).
  # Without pkg-config, FindIPOPT records the library path instead (clearing what
  # an earlier configuration with pkg-config cached in a reused build folder).
  local pc=(-UCMAKE_DISABLE_FIND_PACKAGE_PkgConfig)
  [ "$SHARED" = on ] || pc=(-DCMAKE_DISABLE_FIND_PACKAGE_PkgConfig=ON
                            -UIPOPT_LIBRARIES -UIPOPT_INCLUDE_DIRS "-U_PC_IPOPT*")
  # TPI=tny enables the concurrent solve used for tech:threads.
  # AMPL=off: SCIP's own .nl reader carries an older copy of MP, whose symbols clash
  # with those of the AMPL drivers linking libscip (ampl/solvers-private#118).
  cmake_build "$WORKSPACE/src/scip-$SCIP_VERSION" \
    "$BUILD_ROOT/build-scip-$SCIP_VERSION-$lps" "$prefix" "${pc[@]}" \
    -DSHARED=$SHARED -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DLPS=$lps -DSYM=snauty -DTPI=tny \
    -DPAPILO=OFF -DZIMPL=OFF -DAMPL=OFF -DZLIB=OFF -DREADLINE=OFF -DGMP=OFF \
    -DIPOPT=ON -DIPOPT_DIR="$prefix" "$@"
}

# libname_args PROJECT TARGET NAME: set LIBNAME_ARGS to the CMake arguments renaming
# the library TARGET of PROJECT to NAME (cmake/libname.cmake). An empty NAME keeps
# the original name, also in a build folder configured with a name before.
libname_args() {
  LIBNAME_ARGS=("-UCMAKE_PROJECT_$1_INCLUDE")
  [ -n "$3" ] || return 0
  LIBNAME_ARGS=("-DCMAKE_PROJECT_$1_INCLUDE=$SCRIPT_DIR/cmake/libname.cmake"
                "-DLIBNAME_TARGET=$2" "-DLIBNAME_OUTPUT=$3")
}

# Optional dependencies of GCG on macOS, as shared libraries in GCG_DEPS_PREFIX:
# OpenMP (parallel pricing), which Apple's compiler comes without, and Jansson (JSON
# decompositions). Built here rather than taken from Homebrew, which has no binaries
# of libomp for Intel Macs, and so that both architectures get the same versions.
# Sets the array GCG_DEPS_ARGS to the CMake arguments for GCG.
build_gcg_deps() {
  GCG_DEPS_ARGS=()
  [ "$OS" = Darwin ] || return 0
  GCG_DEPS_ARGS=(-DOpenMP_ROOT="$GCG_DEPS_PREFIX" -DJANSSON_DIR="$GCG_DEPS_PREFIX")
  [ -f "$GCG_DEPS_STAMP" ] && return 0
  rm -rf "$GCG_DEPS_PREFIX"

  # The OpenMP sources expect LLVM's CMake modules in ../cmake.
  local c src="$WORKSPACE/src/openmp-$OPENMP_VERSION"
  rm -rf "$src"
  for c in openmp cmake; do
    download "https://github.com/llvm/llvm-project/releases/download/llvmorg-$OPENMP_VERSION/$c-$OPENMP_VERSION.src.tar.xz" \
      "llvm-$c-$OPENMP_VERSION.tar.xz"
    mkdir -p "$src/$c"
    tar -xJf "$DOWNLOADS/llvm-$c-$OPENMP_VERSION.tar.xz" -C "$src/$c" --strip-components=1
  done
  cmake_build "$src/openmp" "$BUILD_ROOT/build-openmp" "$GCG_DEPS_PREFIX" \
    -DLIBOMP_INSTALL_ALIASES=OFF -DOPENMP_ENABLE_OMPT_TOOLS=OFF

  fetch_github akheron/jansson v$JANSSON_VERSION jansson-$JANSSON_VERSION
  cmake_build "$WORKSPACE/src/jansson-$JANSSON_VERSION" "$BUILD_ROOT/build-jansson" "$GCG_DEPS_PREFIX" \
    -DJANSSON_BUILD_SHARED_LIBS=ON -DJANSSON_EXAMPLES=OFF -DJANSSON_BUILD_DOCS=OFF \
    -DJANSSON_WITHOUT_TESTS=ON
  touch "$GCG_DEPS_STAMP"
}

build_gcg() {  # build_gcg PREFIX TAG [extra cmake args]
  [ "$BUILD_GCG" = 1 ] || return 0
  build_gcg_deps
  # miplib2010-scripts (not needed) has dangling symlinks: tar cannot set their
  # times on macOS Docker file shares (self-hosted ARM64 agent).
  local prefix="$1" tag="$2"; shift 2
  fetch_github scipopt/gcg v$GCG_VERSION gcg-$GCG_VERSION --exclude="*/miplib2010-scripts"
  cmake_build "$WORKSPACE/src/gcg-$GCG_VERSION" "$BUILD_ROOT/build-gcg-$GCG_VERSION-$tag" "$prefix" \
    -DSHARED=$SHARED -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DGMP=OFF -DSYM=none \
    -DSCIP_DIR="$prefix/lib/cmake/scip" -DLTO=$GCG_LTO \
    ${GCG_DEPS_ARGS[@]+"${GCG_DEPS_ARGS[@]}"} "$@"
}

# ----------------------------
# Relocation: relative rpaths, bundled non-system runtime libraries
# (gfortran, quadmath). CPLEX is never bundled.
# ----------------------------
is_system_lib_linux() {
  case "$(basename "$1")" in
    linux-vdso*|ld-linux*|libc.so*|libm.so*|libdl.so*|libpthread.so*|librt.so*|libutil.so*|\
    libstdc++.so*|libgcc_s.so*|libcplex*) return 0 ;;
  esac
  return 1
}

relocate_linux() {
  local prefix="$1" f dep copied=1
  while [ $copied = 1 ]; do
    copied=0
    # Executables too: with static SCIP and GCG libraries, gcg itself needs libgomp.
    for f in "$prefix"/lib/*.so* "$prefix"/bin/*; do
      [ -L "$f" ] && continue
      file "$f" | grep -q ELF || continue
      for dep in $(ldd "$f" | awk '/=> \//{print $3}'); do
        is_system_lib_linux "$dep" && continue
        case "$dep" in "$prefix"/*) continue ;; esac
        [ -e "$prefix/lib/$(basename "$dep")" ] && continue
        cp -L "$dep" "$prefix/lib/"; copied=1
      done
    done
  done
  for f in "$prefix"/lib/*.so*; do [ -L "$f" ] || patchelf --set-rpath '$ORIGIN' "$f"; done
  for f in "$prefix"/bin/*; do
    file "$f" | grep -q ELF && patchelf --set-rpath '$ORIGIN/../lib' "$f"
  done
}

# Mach-O dependencies given by absolute non-system paths (Homebrew, build prefixes).
macho_foreign_deps() {
  otool -L "$1" | tail -n +2 | awk '{print $1}' |
    grep -vE '^(/usr/lib/|/System/|@)' | grep -v libcplex || true
}

# Names of @rpath dependencies, e.g. libquadmath referenced by Homebrew's libgfortran.
macho_rpath_deps() {
  otool -L "$1" | tail -n +2 | awk '{print $1}' | sed -n 's|^@rpath/||p' | grep -v libcplex || true
}

# Copy the non-system libraries the installation depends on into PREFIX/lib,
# looking up @rpath dependencies in the directories of the copied libraries, of
# the gfortran runtime and of GCG's dependencies.
bundle_macos_deps() {
  local prefix="$1" f dep base dir copied=1
  local search=("$(dirname "$("$FC" -print-file-name=libgfortran.dylib)")" "$GCG_DEPS_PREFIX/lib")
  while [ $copied = 1 ]; do
    copied=0
    # Executables too: with static SCIP and GCG libraries, gcg itself links OpenMP.
    for f in "$prefix"/lib/*.dylib "$prefix"/bin/*; do
      [ -L "$f" ] && continue
      file "$f" | grep -q Mach-O || continue
      for dep in $(macho_foreign_deps "$f"); do
        base="$(basename "$dep")"
        [ -e "$prefix/lib/$base" ] && continue
        cp -L "$dep" "$prefix/lib/$base"; chmod u+w "$prefix/lib/$base"
        search+=("$(dirname "$dep")"); copied=1
      done
      for base in $(macho_rpath_deps "$f"); do
        [ -e "$prefix/lib/$base" ] && continue
        for dir in "${search[@]}"; do
          [ -e "$dir/$base" ] || continue
          cp -L "$dir/$base" "$prefix/lib/$base"; chmod u+w "$prefix/lib/$base"; copied=1; break
        done
      done
    done
  done
}

# Rewrite install names to @rpath and rpaths to @loader_path, then re-sign.
relocate_macos() {
  local prefix="$1" f dep rp
  bundle_macos_deps "$prefix"
  for f in "$prefix"/lib/*.dylib "$prefix"/bin/*; do
    [ -L "$f" ] && continue
    file "$f" | grep -q Mach-O || continue
    case "$f" in *.dylib) install_name_tool -id "@rpath/$(basename "$f")" "$f" ;; esac
    for dep in $(macho_foreign_deps "$f"); do
      install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f"
    done
    for rp in $(otool -l "$f" | awk '/cmd LC_RPATH/{getline; getline; print $2}' | sort -u); do
      install_name_tool -delete_rpath "$rp" "$f"
    done
    case "$f" in */bin/*) install_name_tool -add_rpath @loader_path/../lib "$f" ;;
                 *) install_name_tool -add_rpath @loader_path "$f" ;; esac
    codesign --force -s - "$f"
  done
}

relocate() {
  if [ "$OS" = Darwin ]; then relocate_macos "$1"; else relocate_linux "$1"; fi
}

# smoke_test PREFIX LPNAME [LIBDIR]: solve a MIP and an MINLP (Ipopt) with the
# relocated scip binary and check the LP solver in the banner.
smoke_test() {
  local prefix="$1" lp="$2" extra="${3:-}" inst="$WORKSPACE/src/scip-$SCIP_VERSION/check/instances" f out
  for f in MIP/flugpl.mps MINLP/gastrans.osil; do
    out="$(env "$LIBPATH_VAR=$extra" "$prefix/bin/scip" -c "read $inst/$f opt quit")"
    echo "$out" | grep -E "^SCIP version|^SCIP Status|^Primal Bound"
    echo "$out" | grep -q "LP solver: $lp" || { echo "Smoke test: LP solver $lp not used" >&2; exit 1; }
    echo "$out" | grep -q "optimal solution found" || { echo "Smoke test failed on $f" >&2; exit 1; }
  done
  # gcg links libscip (scip embeds SCIP's objects): with shared libraries, checks the
  # relocated library layout.
  if [ "$BUILD_GCG" = 1 ]; then
    out="$(env "$LIBPATH_VAR=$extra" "$prefix/bin/gcg" -c "read $inst/MIP/flugpl.mps opt quit")"
    echo "$out" | grep -E "^GCG version|^SCIP Status"
    echo "$out" | grep -q "LP solver: $lp" || { echo "Smoke test: gcg does not use $lp" >&2; exit 1; }
    echo "$out" | grep -q "optimal solution found" || { echo "Smoke test failed for gcg" >&2; exit 1; }
  fi
}

# relative_paths PREFIX: the installed CMake and pkg-config files name the
# installation, and static libraries' dependencies (libipopt), by absolute path;
# make paths below PREFIX relative to the unpacked package. Paths elsewhere (CPLEX)
# are left as they are.
relative_paths() {
  local f
  # -i.orig: BSD and GNU sed
  for f in "$1"/lib/cmake/*/*-targets*.cmake; do
    sed -i.orig "s|$1/|\${_IMPORT_PREFIX}/|g" "$f" && rm -f "$f.orig"
  done
  for f in "$1"/lib/cmake/*/*-config.cmake; do
    sed -i.orig "s|$1/|\${CMAKE_CURRENT_LIST_DIR}/../../../|g" "$f" && rm -f "$f.orig"
  done
  # The comments in the pkg-config files list the build machine's compiler folders.
  for f in "$1"/lib/pkgconfig/*.pc; do
    sed -i.orig -e '/^#/d' -e "s|$1|\${pcfiledir}/../..|g" "$f" && rm -f "$f.orig"
  done
}

package() {  # package PREFIX ZIPNAME
  local prefix="$1" zip="$2" top; top="$(basename "$prefix")"
  relative_paths "$prefix"
  rm -f "$WORKSPACE/$zip"
  (cd "$(dirname "$prefix")" && cmake -E tar cf "$WORKSPACE/$zip" --format=zip \
     "$top/lib" "$top/include" "$top/bin")
}

# ----------------------------
# Variants
# ----------------------------
build_variant_spx() {
  local prefix="$BUILD_ROOT/scip_install"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
  rm -rf "$prefix"
  install_ipopt "$prefix"
  build_soplex "$prefix" spx
  build_scip spx "$prefix" -DSOPLEX_DIR="$prefix/lib/cmake/soplex"
  build_gcg "$prefix" spx
  relocate "$prefix"
  smoke_test "$prefix" SoPlex
  package "$prefix" "libscip-$PLATFORM.zip"
}

# cplex_link_library LIBDIR: the CPLEX shared library to link against. The Linux
# library has no SONAME, so linking it would record its build path in DT_NEEDED;
# link a copy with SONAME set instead (only in the build tree, never packaged).
cplex_link_library() {
  local lib; lib="$(ls "$1"/libcplex[0-9]*.$SHLIB_EXT | head -1)"
  if [ "$OS" != Darwin ] && [ -z "$(patchelf --print-soname "$lib")" ]; then
    mkdir -p "$BUILD_ROOT/cplex-link"
    cp "$lib" "$BUILD_ROOT/cplex-link/"
    lib="$BUILD_ROOT/cplex-link/$(basename "$lib")"
    patchelf --set-soname "$(basename "$lib")" "$lib"
  fi
  echo "$lib"
}

build_variant_cpx() {
  local prefix="$BUILD_ROOT/scip_install_cpx"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig"
  local cplex_dir="${CPLEX_DIR:?CPLEX_DIR must be set for the cpx variant}"
  local libdir; libdir="$(dirname "$(ls "$cplex_dir"/lib/*/libcplex[0-9]*.$SHLIB_EXT | head -1)")"
  [ -f "$cplex_dir/include/ilcplex/cplex.h" ] || { echo "cplex.h not found under $cplex_dir" >&2; exit 1; }
  rm -rf "$prefix"
  install_ipopt "$prefix"
  # Renamed libraries (SCIP_CPX_LIBNAME, GCG_CPX_LIBNAME): installable beside the spx variant.
  libname_args SCIP libscip "$SCIP_CPX_LIBNAME"
  # SCIP's FindCPLEX does not know the versioned library name: pass it explicitly.
  build_scip cpx "$prefix" -DCPLEX_DIR="$cplex_dir" \
    -DCPLEX_INCLUDE_DIRS="$cplex_dir/include/ilcplex" -DCPLEX_LIBRARY="$(cplex_link_library "$libdir")" \
    "${LIBNAME_ARGS[@]}"
  libname_args GCG libgcg "$GCG_CPX_LIBNAME"
  build_gcg "$prefix" cpx "${LIBNAME_ARGS[@]}"
  relocate "$prefix"
  smoke_test "$prefix" CPLEX "$libdir"
  package "$prefix" "libscip-$PLATFORM-cpx.zip"
}

setup_platform
# Builds and installations per platform: a self-hosted agent may build several in one checkout.
BUILD_ROOT="$WORKSPACE/$PLATFORM"
DEPS_PREFIX="$BUILD_ROOT/ipopt_install"
DEPS_STAMP="$DEPS_PREFIX/.done-$IPOPT_VERSION-$MUMPS_TP_VERSION-$METIS_TP_VERSION-$LAPACK_VERSION"
GCG_DEPS_PREFIX="$BUILD_ROOT/gcgdeps_install"  # macOS only
GCG_DEPS_STAMP="$GCG_DEPS_PREFIX/.done-$OPENMP_VERSION-$JANSSON_VERSION"
mkdir -p "$WORKSPACE"
build_ipopt_chain
for v in "${VARIANTS[@]}"; do
  case "$v" in
    spx) build_variant_spx ;;
    cpx) build_variant_cpx ;;
    *) echo "Unknown variant $v (expected spx or cpx)" >&2; exit 1 ;;
  esac
done
