#!/bin/bash
#
# Build an offline update bundle for the SciNet pilot VM from a given
# scinet-research-environment commit.
#
#   deploy/scinet/build-update-bundle.sh <package-ref> [--code-from <git-range>]
#
# Produces, on the build host, under <BUILD_DIR>/out/updates/<short-sha>/:
#
#   wheels/<pkg>.whl         the package, built from that commit
#   wheels/<dep>.whl         each dependency NOT already in the base image
#   Containerfile            FROM <base image> + pip install --no-index
#   MANIFEST                 what was built, from which commit, when
#   SHA256SUMS               checksums for every file above
#   physionet-code-*.tar.gz  only with --code-from (see below)
#
# Apply it on the VM with:
#   sha256sum -c SHA256SUMS && podman build -t <new tag> .
#
# WHY THIS EXISTS: the VM has no internet egress and the link to it runs at
# ~0.64 MB/s, so re-shipping the 235 MB image for a package change costs ~6
# minutes. A bundle is usually well under 1 MB.
#
# WHERE IT RUNS: on the Mac (or anywhere with the monorepo). It reads the
# package's git history locally, then does the parts that need internet and a
# linux/amd64 interpreter over ssh on the build host. Set BUILD_HOST=local to
# run everything here instead.
#
# Env overrides:
#   SCINET_REPO  path to scinet-research-environment (default: sibling submodule)
#   BUILD_HOST   ssh alias of the build host, or "local" (default: beyonder-external)
#   BUILD_DIR    workstream directory on the build host (default: ~/hdn-scinet-build/portal)
#   BASE_IMAGE   image the update layers onto; auto-detected if there is
#                exactly one hdn-portal:* on the build host
#
# The package ref may be a branch, tag or sha. It is always resolved to a
# commit and the bundle is built from `git archive` of that commit, never from
# a working tree: what ships is always a named commit, even when someone is
# mid-change in that repo.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
portal_repo="$(cd "$here/../.." && pwd)"

SCINET_REPO="${SCINET_REPO:-$portal_repo/../scinet-research-environment}"
BUILD_HOST="${BUILD_HOST:-beyonder-external}"
BUILD_DIR="${BUILD_DIR:-\$HOME/hdn-scinet-build/portal}"
BASE_IMAGE="${BASE_IMAGE:-}"

die() { echo "error: $*" >&2; exit 1; }

# --- arguments -------------------------------------------------------------
[ $# -ge 1 ] || die "usage: $(basename "$0") <package-ref> [--code-from <git-range>]"
pkg_ref="$1"; shift
code_from=""
while [ $# -gt 0 ]; do
    case "$1" in
        --code-from) code_from="${2:-}"; [ -n "$code_from" ] || die "--code-from needs a git range"; shift 2 ;;
        *) die "unknown option: $1" ;;
    esac
done

[ -d "$SCINET_REPO/.git" ] || die "no git repo at $SCINET_REPO (set SCINET_REPO)"

# --- resolve the ref to an immutable commit --------------------------------
full_sha="$(git -C "$SCINET_REPO" rev-parse --verify "${pkg_ref}^{commit}" 2>/dev/null)" \
    || die "'$pkg_ref' is not a commit in $SCINET_REPO"
short_sha="$(git -C "$SCINET_REPO" rev-parse --short "$full_sha")"
subject="$(git -C "$SCINET_REPO" log -1 --format=%s "$full_sha")"
commit_epoch="$(git -C "$SCINET_REPO" log -1 --format=%ct "$full_sha")"

echo "==> package repo : $SCINET_REPO"
echo "==> ref          : $pkg_ref -> $short_sha  ($subject)"

# A dirty tree is normal when someone else is working in that repo; say so
# once, then ignore it, because we archive the commit rather than the tree.
if [ -n "$(git -C "$SCINET_REPO" status --porcelain 2>/dev/null)" ]; then
    echo "    note: that repo has uncommitted changes; they are NOT in this bundle"
fi

# --- remote/local command plumbing -----------------------------------------
if [ "$BUILD_HOST" = local ]; then
    run() { bash -c "$1"; }
    send() { mkdir -p "$(eval echo "$2")"; cp "$1" "$(eval echo "$2")/"; }
else
    run() { ssh -o BatchMode=yes "$BUILD_HOST" "$1"; }
    send() { scp -q -o BatchMode=yes "$1" "$BUILD_HOST:$2/"; }
fi

run "mkdir -p $BUILD_DIR/out/updates" >/dev/null
# Resolve to an absolute path now: scp does not shell-expand $HOME or ~ in a
# remote destination, so every later copy needs a literal path.
BUILD_DIR="$(run "cd $BUILD_DIR && pwd" | tr -d '\r')"
[ -n "$BUILD_DIR" ] || die "could not resolve BUILD_DIR on $BUILD_HOST"

# --- pick the base image ---------------------------------------------------
if [ -z "$BASE_IMAGE" ]; then
    # No mapfile/readarray here: macOS still ships bash 3.2.
    found="$(run "docker images --format '{{.Repository}}:{{.Tag}}' | grep '^hdn-portal:' | sort" | tr -d '\r' | grep . || true)"
    n_found="$(printf '%s\n' "$found" | grep -c . || true)"
    case "$n_found" in
        0) die "no hdn-portal:* image on $BUILD_HOST; set BASE_IMAGE" ;;
        1) BASE_IMAGE="$found" ;;
        *) die "several hdn-portal images on $BUILD_HOST ($(echo $found)); set BASE_IMAGE" ;;
    esac
fi
echo "==> base image   : $BASE_IMAGE"

dest="$BUILD_DIR/out/updates/$short_sha"
run "rm -rf $dest && mkdir -p $dest/wheels" >/dev/null

# --- ship the package source as an archive of that commit ------------------
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
git -C "$SCINET_REPO" archive "$full_sha" --prefix="pkgsrc/" -o "$tmp/pkgsrc.tar"
send "$tmp/pkgsrc.tar" "$BUILD_DIR"
run "cd $BUILD_DIR && rm -rf pkgsrc && tar xf pkgsrc.tar && rm -f pkgsrc.tar"

# --- build the wheel, inside the base image ---------------------------------
# Using the image's own interpreter keeps the artefact's python/abi/platform
# tags correct. Resolving on the host instead silently yields the wrong file
# whenever the host python differs from the image's.
echo "==> building wheel"
# The source is copied to a writable path inside the container first:
# setuptools writes .egg-info next to pyproject.toml, which fails on a
# read-only mount, and we do not want build droppings in the source tree.
# SOURCE_DATE_EPOCH (the commit's own timestamp) makes the wheel
# reproducible: without it setuptools stamps the current time into every zip
# entry, so the same commit produced a different sha256 on every run and the
# checksum could not be used to confirm "this is the bundle for that commit".
run "docker run --rm -v $BUILD_DIR/pkgsrc:/src:ro -v $dest/wheels:/out \
        -e SOURCE_DATE_EPOCH=$commit_epoch \
        $BASE_IMAGE sh -c 'cp -R /src /tmp/build && pip wheel --no-deps --no-cache-dir -w /out /tmp/build'" \
    | sed -n 's/^.*\(Successfully built.*\)$/    \1/p;s/^\(ERROR.*\)$/    \1/p'

wheel_name="$(run "ls -1 $dest/wheels" | tr -d '\r' | head -1)"
[ -n "$wheel_name" ] || die "no wheel produced"
echo "    $wheel_name"

# The import name is NOT the distribution name: this package installs as
# scinet-research-environment but imports as scinet_environment. Read the
# top-level module out of the wheel rather than guessing from the filename,
# so the generated self-check actually checks something real.
pkg_module="$(run "docker run --rm -i -v $dest/wheels:/w:ro $BASE_IMAGE python - <<'PY'
import zipfile
z = zipfile.ZipFile('/w/$wheel_name')
names = z.namelist()
tl = [n for n in names if n.endswith('.dist-info/top_level.txt')]
if tl:
    mods = [l.strip() for l in z.read(tl[0]).decode().splitlines() if l.strip()]
    if mods:
        print(mods[0]); raise SystemExit(0)
tops = set()
for n in names:
    if '/' in n:
        t = n.split('/')[0]
        if not (t.endswith('.dist-info') or t.endswith('.data')):
            tops.add(t)
print(sorted(tops)[0] if tops else '')
PY" | tr -d '\r' | grep . | head -1)"
[ -n "$pkg_module" ] || die "could not determine the import name from $wheel_name"
echo "    imports as: $pkg_module"

# --- add only the dependencies the base image is missing -------------------
# Reads Requires-Dist from the freshly built wheel and checks each against the
# (assumes the base image has `packaging`, which physionet-build pins as a
# main dependency, so this holds for any hdn-portal image)
# distributions already installed in the base image, so a dependency added
# upstream later is picked up automatically instead of being hard-coded.
# `docker run -i` is required: without it the heredoc below never reaches the
# container's stdin, python sees EOF, prints nothing, and the empty result is
# indistinguishable from "no missing dependencies".
echo "==> resolving dependencies against the base image"
missing="$(run "docker run --rm -i -v $dest/wheels:/w:ro $BASE_IMAGE python - <<'PY'
import zipfile, glob, sys
from importlib.metadata import version, PackageNotFoundError
from packaging.requirements import Requirement
whl = glob.glob('/w/*.whl')[0]
reqs = []
with zipfile.ZipFile(whl) as z:
    meta = next(n for n in z.namelist() if n.endswith('.dist-info/METADATA'))
    for line in z.read(meta).decode().splitlines():
        if line.startswith('Requires-Dist:'):
            reqs.append(line.split(':', 1)[1].strip())
for raw in reqs:
    r = Requirement(raw)
    if r.marker and not r.marker.evaluate():
        continue
    try:
        have = version(r.name)
    except PackageNotFoundError:
        print(raw); continue
    if not r.specifier.contains(have, prereleases=True):
        print(raw)
PY" | tr -d '\r' | grep . || true)"

if [ -n "$missing" ]; then
    echo "$missing" | sed 's/^/    missing: /'
    while IFS= read -r req; do
        [ -n "$req" ] || continue
        run "docker run --rm -v $dest/wheels:/out $BASE_IMAGE \
                pip download --no-deps --no-cache-dir -d /out '$req'" \
            | sed -n 's/^.*\(Saved .*\)$/    \1/p'
    done <<< "$missing"
else
    echo "    all dependencies already present in the base image"
fi

# --- optional application-code overlay -------------------------------------
# physionet-build is not a pip package in the image (COPY . . -> /code), so
# code changes travel as a tar overlay that ADD unpacks over /code.
code_tar=""
if [ -n "$code_from" ]; then
    echo "==> application-code overlay for $code_from"
    # deploy/ is excluded from the image by .dockerignore, and
    # docker/scinet-wheels/ is a build-time drop directory whose README and
    # .gitignore mean nothing at runtime -- neither belongs in an overlay.
    not_runtime='^deploy/|^docker/scinet-wheels/'
    deleted="$(git -C "$portal_repo" diff --diff-filter=D --name-only "$code_from" | grep -vE "$not_runtime" || true)"
    [ -z "$deleted" ] || die "range deletes files, which a tar overlay cannot express:
$deleted
Add an explicit 'RUN rm' to the Containerfile, or re-push the whole image."
    file_list="$(git -C "$portal_repo" diff --name-only "$code_from" | grep -vE "$not_runtime" || true)"
    [ -n "$file_list" ] || die "no in-image files changed in $code_from"
    printf '%s\n' "$file_list" | sed 's/^/    /'
    # Split on newlines only, so a path with spaces survives.
    _oifs="$IFS"; IFS='
'; set -f
    files=( $file_list )
    IFS="$_oifs"; set +f
    head_sha="$(git -C "$portal_repo" rev-parse --short HEAD)"
    code_tar="physionet-code-$head_sha.tar.gz"
    git -C "$portal_repo" archive HEAD -o "$tmp/code.tar" -- "${files[@]}"
    # -n: omit name/timestamp so the same input gives the same checksum.
    gzip -9 -n -c "$tmp/code.tar" > "$tmp/$code_tar"
    send "$tmp/$code_tar" "$dest"
fi

# --- Containerfile ---------------------------------------------------------
echo "==> writing Containerfile"
pkg_dist="$(echo "$wheel_name" | sed 's/-[0-9].*$//' | tr '_' '-')"
run "cat > $dest/Containerfile <<'EOF'
# Offline update bundle for the SciNet pilot portal.
# Generated by deploy/scinet/build-update-bundle.sh -- edit the script, not this.
#
# scinet-research-environment @ $short_sha ($subject)
#
# Build on the VM, in this directory (podman finds Containerfile by itself;
# docker needs -f Containerfile):
#     sha256sum -c SHA256SUMS
#     podman build -t hdn-portal:<new-tag> .
# Nothing here touches the network: pip runs with --no-index.
ARG BASE=$BASE_IMAGE
FROM \${BASE}

COPY wheels /tmp/wheels
# --force-reinstall is required, not defensive: this package's version stays
# at 0.1.0 across commits, so plain \`pip install\` finds the requirement
# already satisfied and silently leaves the OLD code in place -- the update
# builds and deploys cleanly while changing nothing.
# --no-deps keeps pip from reaching for django/pyyaml, which are either
# already in the base image or shipped here; the bundle only contains wheels
# the base image was missing.
RUN pip install --no-cache-dir --no-index --no-deps --force-reinstall \\
        /tmp/wheels/*.whl \\
    && rm -rf /tmp/wheels
EOF"

if [ -n "$code_tar" ]; then
    run "cat >> $dest/Containerfile <<'EOF'

# Application code overlay; paths inside are repo-relative to /code.
ADD $code_tar /code/
EOF"
fi

# Make the layer assert its own result, so a bad bundle fails the build on the
# VM instead of being deployed and failing at request time.
run "cat >> $dest/Containerfile <<'EOF'

RUN python -c \"import $pkg_module; print('$pkg_dist ($pkg_module) import OK')\"
EOF"

# --- manifest + checksums --------------------------------------------------
run "cat > $dest/MANIFEST <<EOF
package:      scinet-research-environment
requested:    $pkg_ref
commit:       $full_sha
subject:      $subject
base image:   $BASE_IMAGE
code overlay: ${code_from:-none}
built:        \$(date -u +%Y-%m-%dT%H:%M:%SZ) on \$(hostname)
note:         the wheel is reproducible (SOURCE_DATE_EPOCH=$commit_epoch), so
              the same commit always yields the same wheel sha256; MANIFEST
              and SHA256SUMS themselves change each run because of the line
              above
EOF"

run "cd $dest && sha256sum \$(find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort) > SHA256SUMS"

echo
echo "==> bundle: $dest"
run "cd $dest && find . -type f | sed 's|^\./||' | sort | while read f; do printf '    %-72s %8.1f KB\n' \"\$f\" \"\$(stat -c%s \"\$f\" | awk '{print \$1/1024}')\"; done"
echo -n "==> total: "
run "du -sh $dest | cut -f1"
echo
echo "==> SHA256SUMS"
run "cat $dest/SHA256SUMS" | sed 's/^/    /'
echo
echo "Re-run this script with a newer ref when the package changes; each"
echo "commit gets its own directory, so earlier bundles stay available for"
echo "rollback."
