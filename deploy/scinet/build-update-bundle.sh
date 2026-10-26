#!/bin/bash
#
# Build an offline update bundle for the SciNet pilot VM from a given
# scinet-research-environment commit.
#
#   deploy/scinet/build-update-bundle.sh <package-ref> [--code-from <git-range>]
#   deploy/scinet/build-update-bundle.sh --no-package --code-from <git-range>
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
[ $# -ge 1 ] || die "usage: $(basename "$0") <package-ref> [--code-from <git-range>]
       $(basename "$0") --no-package --code-from <git-range>"
pkg_ref=""
no_package=""
case "$1" in
    --no-package) no_package=1; shift ;;
    -*) die "first argument must be a package ref or --no-package" ;;
    *) pkg_ref="$1"; shift ;;
esac
code_from=""
while [ $# -gt 0 ]; do
    case "$1" in
        --no-package) no_package=1; shift ;;
        --code-from) code_from="${2:-}"; [ -n "$code_from" ] || die "--code-from needs a git range"; shift 2 ;;
        *) die "unknown option: $1" ;;
    esac
done
# A code-only bundle ships nothing but the application overlay. Used when a
# change has no package side, so that what the bundle alters is obvious from
# its contents rather than needing the reader to know the package is inert.
[ -z "$no_package" ] || [ -n "$code_from" ] || die "--no-package needs --code-from"

if [ -z "$no_package" ]; then
    [ -d "$SCINET_REPO/.git" ] || die "no git repo at $SCINET_REPO (set SCINET_REPO)"
fi

# --- resolve the ref to an immutable commit --------------------------------
if [ -n "$no_package" ]; then
    short_sha=""
    full_sha=""
    subject="code-only update"
    commit_epoch=""
    echo "==> package     : none (--no-package: application code only)"
else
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

# --- work out the application-code overlay, if any -------------------------
# Done before naming the destination, because the destination of a code-only
# bundle is named after the code it carries.
#
# deploy/ is excluded from the image by .dockerignore, and
# docker/scinet-wheels/ is a build-time drop directory whose README and
# .gitignore mean nothing at runtime -- neither belongs in an overlay.
not_runtime='^deploy/|^docker/scinet-wheels/'
files=()
code_sha=""
if [ -n "$code_from" ]; then
    deleted="$(git -C "$portal_repo" diff --diff-filter=D --name-only "$code_from" | grep -vE "$not_runtime" || true)"
    [ -z "$deleted" ] || die "range deletes files, which a tar overlay cannot express:
$deleted
Add an explicit 'RUN rm' to the Containerfile, or re-push the whole image."
    file_list="$(git -C "$portal_repo" diff --name-only "$code_from" | grep -vE "$not_runtime" || true)"
    [ -n "$file_list" ] || die "no in-image files changed in $code_from"
    # Split on newlines only, so a path with spaces survives.
    _oifs="$IFS"; IFS='
'; set -f
    files=( $file_list )
    IFS="$_oifs"; set +f

    # Name after the last commit that actually touched one of these files, NOT
    # after HEAD.
    #
    # The content comes from `git archive HEAD`, but HEAD moves on every
    # deploy/-only commit, and overlays exclude deploy/. Six consecutive
    # documentation commits once left three bundles whose overlays were named
    # -d39f2f34, -15f86aac and -314a9b74 while all three in fact contained the
    # code at 38b290da. The natural reading of the filename was wrong every
    # time, and a consumer reasonably asked why the name changed when the code
    # had not. This makes the name true.
    code_sha="$(git -C "$portal_repo" log -1 --format=%h HEAD -- "${files[@]}")"
    [ -n "$code_sha" ] || code_sha="$(git -C "$portal_repo" rev-parse --short HEAD)"
fi

if [ -n "$no_package" ]; then
    # No package commit to name the directory after, so use the commit whose
    # code this carries.
    final_dest="$BUILD_DIR/out/updates/code-$code_sha"
else
    final_dest="$BUILD_DIR/out/updates/$short_sha"
fi

# Build into a staging directory and move it into place only once it is
# complete, so the published path either does not exist or is whole.
#
# Not hypothetical: a consumer listed a bundle directory during the ~2 minutes
# between its creation and SHA256SUMS being written, saw a plausible set of
# files with no checksums, and correctly refused to apply it. A tar taken in
# that window would have produced a truncated archive that still looked like a
# bundle. `mv` within one filesystem is atomic, so the window disappears.
dest="${final_dest}.partial.$$"
if [ -n "$no_package" ]; then
    run "rm -rf $dest && mkdir -p $dest" >/dev/null
else
    run "rm -rf $dest && mkdir -p $dest/wheels" >/dev/null
fi

# One EXIT trap for both the local temp dir and the remote staging directory,
# so a failure part-way through leaves no half-built bundle behind. Cleared
# after a successful publish.
partial="$dest"
tmp="$(mktemp -d)"
cleanup() {
    rm -rf "$tmp"
    [ -n "${partial:-}" ] && run "rm -rf $partial" >/dev/null 2>&1
    return 0
}
trap cleanup EXIT

if [ -z "$no_package" ]; then
    # --- ship the package source as an archive of that commit ------------------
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
    # The heredoc body and its terminator must stay at column 0: a quoted
    # heredoc is passed through verbatim, so indenting it to match the
    # surrounding block makes python fail with IndentationError and leaves
    # the terminator unmatched. Do not re-indent these to taste.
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
    # The heredoc body and its terminator must stay at column 0: a quoted
    # heredoc is passed through verbatim, so indenting it to match the
    # surrounding block makes python fail with IndentationError and leaves
    # the terminator unmatched. Do not re-indent these to taste.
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
else
    pkg_dist=""
    pkg_module=""
    wheel_name=""
fi

# --- optional application-code overlay -------------------------------------
# physionet-build is not a pip package in the image (COPY . . -> /code), so
# code changes travel as a tar overlay that ADD unpacks over /code.
code_tar=""
if [ -n "$code_from" ]; then
    echo "==> application-code overlay for $code_from (code at $code_sha)"
    printf '%s\n' "$file_list" | sed 's/^/    /'
    code_tar="physionet-code-$code_sha.tar.gz"
    # Archive from $code_sha, not HEAD. `git archive` stamps entry mtimes from
    # the commit, so archiving the same content at a later HEAD produces
    # different bytes -- two artefacts with the same truthful name and
    # different checksums. Taking it from the commit the name refers to makes
    # the overlay reproducible per commit, the same guarantee the wheel gets
    # from SOURCE_DATE_EPOCH. Safe because nothing in-image changed between
    # $code_sha and HEAD by construction: $code_sha IS the last such commit.
    git -C "$portal_repo" archive "$code_sha" -o "$tmp/code.tar" -- "${files[@]}"
    # -n: omit name/timestamp so the same input gives the same checksum.
    gzip -9 -n -c "$tmp/code.tar" > "$tmp/$code_tar"
    send "$tmp/$code_tar" "$dest"
fi

# --- Containerfile ---------------------------------------------------------
echo "==> writing Containerfile"
[ -n "$no_package" ] || pkg_dist="$(echo "$wheel_name" | sed 's/-[0-9].*$//' | tr '_' '-')"
if [ -n "$no_package" ]; then
    _hdr="# application code only: no package is installed or upgraded by this bundle"
    _netnote="# Nothing here touches the network: the bundle only unpacks files."
else
    _hdr="# scinet-research-environment @ $short_sha ($subject)"
    _netnote="# Nothing here touches the network: pip runs with --no-index."
fi
run "cat > $dest/Containerfile <<'EOF'
# Offline update bundle for the SciNet pilot portal.
# Generated by deploy/scinet/build-update-bundle.sh -- edit the script, not this.
#
$_hdr
#
# Build on the VM, in this directory (podman finds Containerfile by itself;
# docker needs -f Containerfile):
#     sha256sum -c SHA256SUMS
#     podman build -t hdn-portal:<new-tag> .
$_netnote
ARG BASE=$BASE_IMAGE
FROM \${BASE}
EOF"

if [ -z "$no_package" ]; then
    run "cat >> $dest/Containerfile <<'EOF'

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
fi

if [ -n "$code_tar" ]; then
    run "cat >> $dest/Containerfile <<'EOF'

# Application code overlay; paths inside are repo-relative to /code.
ADD $code_tar /code/
EOF"
fi

# Make the layer assert its own result, so a bad bundle fails the build on the
# VM instead of being deployed and failing at request time.
if [ -n "$no_package" ]; then
    # No package to import, so assert the overlay at least byte-compiles --
    # a syntax error in a settings file would otherwise only surface when the
    # container is started on the VM.
    _pyfiles="$(printf '%s\n' "$file_list" | grep '\.py$' | sed 's|^|/code/|' | tr '\n' ' ')"
    if [ -n "$_pyfiles" ]; then
        run "cat >> $dest/Containerfile <<'EOF'

RUN python -m py_compile $(echo $_pyfiles) && echo 'overlay compiles OK'
EOF"
    fi
else
    run "cat >> $dest/Containerfile <<'EOF'

RUN python -c \"import $pkg_module; print('$pkg_dist ($pkg_module) import OK')\"
EOF"
fi

# --- manifest + checksums --------------------------------------------------
run "cat > $dest/MANIFEST <<EOF
package:      ${no_package:+(none -- application code only)}${no_package:-scinet-research-environment}
requested:    ${pkg_ref:-n/a}
commit:       ${full_sha:-n/a}
subject:      $subject
base image:   $BASE_IMAGE
code overlay: ${code_from:-none}
built:        \$(date -u +%Y-%m-%dT%H:%M:%SZ) on \$(hostname)
note:         the wheel is reproducible (SOURCE_DATE_EPOCH=${commit_epoch:-n/a}), so
              the same commit always yields the same wheel sha256; MANIFEST
              and SHA256SUMS themselves change each run because of the line
              above
EOF"

run "cd $dest && sha256sum \$(find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort) > SHA256SUMS"

# --- publish atomically ---------------------------------------------------
# Replace an existing bundle for the same ref only now, with the new one known
# to be complete. Note this script never removes a bundle for a *different*
# ref: superseded directories are deleted deliberately and only after
# confirming nobody is running them -- deleting one that had already been
# applied cost a consumer their rollback artefact once.
run "if [ -d $final_dest ]; then rm -rf ${final_dest}.old && mv $final_dest ${final_dest}.old; fi; mv $dest $final_dest; rm -rf ${final_dest}.old" >/dev/null
partial=""
dest="$final_dest"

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
