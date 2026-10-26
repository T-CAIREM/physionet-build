#!/bin/bash
#
# Regenerate the SciNet branding overlay in physionet-django/static-scinet/.
#
#   deploy/scinet/theme/build-theme.sh [--check]
#
# WHY THIS EXISTS. The HealthDataNexus theme is not in this repository: the
# live sites serve it from a GCS overlay bucket
# (healthdatanexus-{prod,dev}-custom-statics) whose contents are copied over
# the collectstatic output. That overlay freezes WHOLE files, so an upstream
# edit to a themed file is silently reverted on the live sites -- the failure
# that broke /console/ in September 2026, when the overlay's 2024 console.css
# was served over the redesigned console templates.
#
# So the overlay is NOT copied here. Each themed CSS file is rebuilt as
#
#     the current file in THIS tree  +  a small recorded delta (patches/*)
#
# which keeps every upstream change and re-applies only the HDN branding on
# top. After an upstream bump `git apply` either still applies (nothing to do)
# or conflicts -- and a conflict is the signal to look, instead of a silent
# revert.
#
# Pure binary assets (logo, favicon, themed icon PNGs) have no upstream
# counterpart to preserve, so those are committed as files and this script
# only checks that they are present.
#
# --check rebuilds into a scratch directory and fails if the result differs
# from what is committed under static-scinet/. Run it after any upstream merge.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
pd="$repo/physionet-django"
theme="$pd/static-scinet"
patches="$here/patches"

check_only=""
if [ "${1:-}" = "--check" ]; then
    check_only=1
elif [ $# -gt 0 ]; then
    echo "usage: $(basename "$0") [--check]" >&2; exit 64
fi

# source in this tree : patch : path inside the overlay.
#
# The overlay path is what collectstatic sees, so console.css moves from the
# console app's own static directory to console/css/ at the overlay root --
# a STATICFILES_DIRS entry is searched before any app's static directory, so
# the overlay copy wins.
themed=(
  "static/custom/css/style.css|style.css|custom/css/style.css"
  "static/custom/css/footer.css|footer.css|custom/css/footer.css"
  "console/static/console/css/console.css|console.css|console/css/console.css"
)

# Assets with no upstream counterpart: committed as-is, never regenerated.
assets=(
  logo_full_wide.svg
  favicon.ico
  images/icons/admin.png
  images/icons/environments.png
  images/icons/events.png
  images/icons/logout.png
  images/icons/projects.png
  images/icons/settings.png
)

out="$theme"
scratch=""
if [ -n "$check_only" ]; then
    scratch="$(mktemp -d)"; trap 'rm -rf "$scratch"' EXIT
    out="$scratch"
fi

for row in "${themed[@]}"; do
    src="${row%%|*}"; rest="${row#*|}"
    patch_name="${rest%%|*}"; dest="${rest#*|}"
    [ -f "$pd/$src" ] || { echo "error: missing source physionet-django/$src" >&2; exit 1; }
    [ -f "$patches/$patch_name.patch" ] || { echo "error: missing $patch_name.patch" >&2; exit 1; }
    mkdir -p "$out/$(dirname "$dest")"
    cp "$pd/$src" "$out/$dest"
    # An explicit target file: the patch headers name the SOURCE path, not the
    # overlay path, so patch must not infer which file to touch from them.
    if ! patch --quiet --no-backup-if-mismatch "$out/$dest" "$patches/$patch_name.patch"; then
        echo "FAILED  $dest  <-  $src  +  $patch_name.patch" >&2
        echo "        upstream moved under the delta; rebase $patch_name.patch" >&2
        exit 1
    fi
    printf 'built   %-26s <- %s + %s\n' "$dest" "$src" "$patch_name.patch"
done

for a in "${assets[@]}"; do
    [ -f "$theme/$a" ] || { echo "error: missing committed asset static-scinet/$a" >&2; exit 1; }
done
printf 'present %d committed binary assets\n' "${#assets[@]}"

if [ -n "$check_only" ]; then
    for row in "${themed[@]}"; do
        rest="${row#*|}"; dest="${rest#*|}"
        if cmp -s "$out/$dest" "$theme/$dest"; then
            printf 'match   %s\n' "$dest"
        else
            printf 'DRIFT   %s differs from the committed overlay\n' "$dest" >&2
            diff -u "$theme/$dest" "$out/$dest" >&2 | head -40
            exit 1
        fi
    done
    echo
    echo "overlay is in step with the sources + patches"
    exit 0
fi

echo
echo "theme overlay: $theme"
echo "Enable it at runtime with THEME_STATIC_DIR=static-scinet (see README.md)."
