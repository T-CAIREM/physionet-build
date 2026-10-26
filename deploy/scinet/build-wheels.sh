#!/bin/bash
#
# Build the wheels that deploy/scinet/Dockerfile installs into the SciNet
# image, from the sibling scinet-research-environment submodule.
#
# Run this on a machine with internet access (the build host), from anywhere:
#   deploy/scinet/build-wheels.sh [path-to-scinet-research-environment]
#
# Default source path assumes the monorepo layout:
#   <monorepo>/services/physionet-build        <- this repo
#   <monorepo>/services/scinet-research-environment
#
# Needs `build` (pip install build) or falls back to `pip wheel`.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dest="$here/../../docker/scinet-wheels"
src="${1:-$here/../../../scinet-research-environment}"

if [ ! -f "$src/pyproject.toml" ]; then
    echo "error: no pyproject.toml under $src" >&2
    echo "pass the path to scinet-research-environment as the first argument" >&2
    exit 66
fi

src="$(cd "$src" && pwd)"
echo "==> source:      $src"
echo "==> destination: $dest"

mkdir -p "$dest"
# Only clear artefacts, never the README/.gitignore that define the directory.
rm -f "$dest"/*.whl "$dest"/*.tar.gz

# Build in a temporary directory so that a half-built wheel is never left in
# the drop directory, and so the source tree stays clean (no build/ or
# .egg-info written into the submodule, which this workstream does not own).
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cp -R "$src"/. "$tmp/pkg"
# A stale egg-info or __pycache__ copied from the source tree can make
# setuptools package the wrong file list.
find "$tmp/pkg" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf "$tmp/pkg"/*.egg-info "$tmp/pkg"/build "$tmp/pkg"/dist

if python3 -c 'import build' 2>/dev/null; then
    python3 -m build --wheel --outdir "$dest" "$tmp/pkg"
else
    echo "==> python -m build unavailable, falling back to pip wheel"
    python3 -m pip wheel --no-deps --wheel-dir "$dest" "$tmp/pkg"
fi

echo
echo "==> wheels ready:"
ls -l "$dest"/*.whl
echo
echo "Dependencies are NOT collected here: pyyaml is installed from PyPI in"
echo "the Dockerfile's builder stage. To add a package for the VM instead, use"
echo "    python3 -m pip download -d $dest <package>"
echo "which also pulls its dependency tree."
