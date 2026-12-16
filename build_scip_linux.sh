#!/bin/bash
# Build the SCIP libraries for Linux inside a manylinux_2_28 container
# (AlmaLinux 8, glibc 2.28, GCC 14 toolset), see do_build_scip_unix.sh.
#
# Usage: ./build_scip_linux.sh x64|arm64 [spx] [cpx]
# Environment: CPLEX_DIR (host path, cpx only), mounted read-only into the container.
set -euo pipefail
cd "$(dirname "$0")"

case "${1:-}" in
  x64)   image="quay.io/pypa/manylinux_2_28_x86_64" ;;
  arm64) image="quay.io/pypa/manylinux_2_28_aarch64" ;;
  *) echo "Usage: $0 x64|arm64 [spx] [cpx]" >&2; exit 1 ;;
esac
shift

hostpath() { echo "$1"; }
if command -v cygpath >/dev/null 2>&1; then
  # Git Bash on Windows (local testing): Docker needs Windows host paths.
  export MSYS_NO_PATHCONV=1
  hostpath() { cygpath -w "$1"; }
fi

mounts=(-v "$(hostpath "$PWD"):/scip-build")
# Root in the container cannot change ownership on some bind mounts (Docker on
# macOS shares host folders through a VM): GNU tar, run as root, would try to
# restore the archive owners and fail. Also applies to the coin-or get.* scripts.
envs=(-e TAR_OPTIONS=--no-same-owner)
if [ -n "${CPLEX_DIR:-}" ]; then
  mounts+=(-v "$(hostpath "$CPLEX_DIR"):/cplex:ro")
  envs+=(-e CPLEX_DIR=/cplex)
fi

# Tools missing from the image: wget (ThirdParty-Metis download), file.
# The container runs as root; hand the workspace back to the calling user
# where the mount allows it (not needed, and not possible, on macOS hosts).
docker run --rm "${mounts[@]}" "${envs[@]}" "$image" /bin/bash -c "
  set -e
  dnf install -y -q wget file
  trap 'chown -R $(id -u):$(id -g) /scip-build/workspace 2>/dev/null || true' EXIT
  /scip-build/do_build_scip_unix.sh $*
"
