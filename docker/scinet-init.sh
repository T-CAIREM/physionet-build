#!/bin/bash
#
# One-off initialisation steps for the SciNet pilot deployment.
#
# Usage: docker/scinet-init.sh {dirs|migrate|static|all}
#
#   dirs     create the MEDIA_ROOT/STATIC_ROOT subdirectories the app expects
#   migrate  dirs, then wait for the database and apply migrations
#   static   dirs, then compile the Sass theme and collect static files
#   all      migrate followed by static
#
# Every step is idempotent, so a unit may re-run this on each boot.
# Requires DB_HOST, MEDIA_ROOT and STATIC_ROOT in the environment.

set -euo pipefail

: "${DB_HOST:?DB_HOST must be set}"
: "${MEDIA_ROOT:?MEDIA_ROOT must be set}"
: "${STATIC_ROOT:?STATIC_ROOT must be set}"

MANAGE="python /code/physionet-django/manage.py"

make_dirs() {
    echo "==> creating media/static subdirectories"
    # Matches docker/dev-entrypoint.sh. resetdb/loaddemo and the project
    # views assume these exist.
    mkdir -p "$STATIC_ROOT"/published-projects
    mkdir -p "$MEDIA_ROOT"/{active-projects,archived-projects,credential-applications,published-projects,users}
}

wait_for_db() {
    echo "==> waiting for database at $DB_HOST:${DB_PORT:-5432}"
    /code/docker/wait-for-it.sh "$DB_HOST:${DB_PORT:-5432}"
}

do_migrate() {
    make_dirs
    wait_for_db
    echo "==> applying migrations"
    $MANAGE migrate --noinput
}

do_static() {
    make_dirs
    echo "==> compiling Sass theme"
    # physionet-django/static/bootstrap/css/bootstrap.css and
    # static/custom/css/home.css are gitignored and generated from the
    # *_COLOR env vars, so compilestatic MUST run before collectstatic or the
    # site renders unstyled.
    (cd /code/physionet-django && python manage.py compilestatic)
    echo "==> collecting static files into $STATIC_ROOT"
    $MANAGE collectstatic --noinput
}

case "${1:-all}" in
    dirs)    make_dirs ;;
    migrate) do_migrate ;;
    static)  do_static ;;
    all)     do_migrate; do_static ;;
    *)
        echo "usage: $0 {dirs|migrate|static|all}" >&2
        exit 64
        ;;
esac

echo "==> scinet-init.sh ${1:-all}: done"
