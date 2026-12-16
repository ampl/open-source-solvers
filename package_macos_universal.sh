#!/bin/bash
# Combine the arm64 and x86_64 macOS packages of do_build_scip_unix.sh into one
# with universal libraries and executables. Runs on macOS.
#
# Usage: ./package_macos_universal.sh ARM64.zip X86_64.zip OUTPUT.zip
set -euo pipefail

[ $# -eq 3 ] || { echo "Usage: $0 ARM64.zip X86_64.zip OUTPUT.zip" >&2; exit 1; }
mkdir -p "$(dirname "$3")"
OUT_ZIP="$(cd "$(dirname "$3")" && pwd)/$(basename "$3")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/arm64" "$WORK/x86_64" "$WORK/universal"
unzip -q "$1" -d "$WORK/arm64"
unzip -q "$2" -d "$WORK/x86_64"

# The pkg-config files name the build folder and, in comments, the compiler's:
# make them relative to the package, which also makes them architecture independent.
for f in "$WORK"/*/*/lib/pkgconfig/*.pc; do
  sed -e '/^#/d' -e 's|^prefix=.*|prefix=${pcfiledir}/../..|' "$f" > "$f.new"
  mv "$f.new" "$f"
done

is_binary() {  # Mach-O file or static library
  [ ! -L "$1" ] && lipo -info "$1" >/dev/null 2>&1
}

merge() {  # merge PATH: relative to the two unpacked packages
  local arm="$WORK/arm64/$1" intel="$WORK/x86_64/$1" out="$WORK/universal/$1" single
  mkdir -p "$(dirname "$out")"
  if [ ! -e "$arm" ] || [ ! -e "$intel" ]; then
    single="$arm"; [ -e "$arm" ] || single="$intel"
    # Compiler runtimes can be needed on one architecture only (libquadmath, libgcc_s)
    case "$1" in
      *.dylib) is_binary "$single" || [ -L "$single" ] ;;
      *) false ;;
    esac || { echo "$1 is in one of the packages only" >&2; exit 1; }
    echo "$1: single architecture"
    cp -RP "$single" "$out"
  elif [ -L "$arm" ]; then
    [ "$(readlink "$arm")" = "$(readlink "$intel")" ] || { echo "$1: different links" >&2; exit 1; }
    cp -RP "$arm" "$out"
  elif is_binary "$arm"; then
    lipo -create "$arm" "$intel" -output "$out"
    lipo "$out" -verify_arch arm64 x86_64 || { echo "$1 is not universal" >&2; exit 1; }
    chmod "$(stat -f %Lp "$arm")" "$out"
    case "$1" in *.a) ;; *) codesign --force -s - "$out" ;; esac
    echo "$1: $(lipo -archs "$out")"
  else
    diff "$arm" "$intel" || { echo "$1 differs between the architectures" >&2; exit 1; }
    cp -p "$arm" "$out"
  fi
}

(cd "$WORK/arm64" && find . ! -type d) > "$WORK/files"
(cd "$WORK/x86_64" && find . ! -type d) >> "$WORK/files"
sort -u "$WORK/files" | sed 's|^\./||' > "$WORK/all"
while IFS= read -r path; do merge "$path"; done < "$WORK/all"

# Solve a small MIP with each architecture that can run here (x86_64 needs Rosetta).
prefix="$(echo "$WORK"/universal/*)"
cat > "$WORK/test.lp" <<'LP'
Maximize
 obj: 5 x + 4 y
Subject To
 c1: 6 x + 4 y <= 24
 c2: x + 2 y <= 6
General
 x y
End
LP
for arch in arm64 x86_64; do
  if ! arch -$arch /usr/bin/true 2>/dev/null; then
    echo "$arch: cannot run here, not tested"
    continue
  fi
  for exe in scip gcg; do
    out="$(arch -$arch "$prefix/bin/$exe" -c "read $WORK/test.lp opt quit")"
    echo "$out" | grep -E '^Primal Bound *: *\+2\.0*e\+01' ||
      { echo "$out"; echo "$exe failed on $arch" >&2; exit 1; }
    echo "$exe works on $arch"
  done
done

rm -f "$OUT_ZIP"
(cd "$WORK/universal" && cmake -E tar cf "$OUT_ZIP" --format=zip -- *)
