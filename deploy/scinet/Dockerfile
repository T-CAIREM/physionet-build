# Image for the SciNet pilot VM (healthdatanexus.scinet.utoronto.ca).
#
# Why this is separate from the repository root Dockerfile:
#   - the root Dockerfile builds the image used on GKE and is driven by
#     cloudbuild.yaml; it installs the dev dependency group and keeps the
#     build toolchain in the final image (~1.6 GB). Changing it risks the
#     GCP deployment.
#   - the SciNet VM has no internet egress, so this image is carried there
#     as a `docker save | gzip` tarball over a ~0.64 MB/s link. Size matters.
#
# This is a two-stage build of the same application with only the main
# dependency group, producing a ~3x smaller image. KEEP IN SYNC with the root
# Dockerfile when dependencies or native build steps change there.
#
# Build (on an x86_64 host, from the repository root):
#   docker build --platform linux/amd64 -f deploy/scinet/Dockerfile \
#       -t hdn-portal:$(git rev-parse --short HEAD) .

# ---------------------------------------------------------------------------
# Stage 1: build native dependencies and install Python packages
# ---------------------------------------------------------------------------
FROM python:3.11-bookworm AS builder

RUN apt-get update -y \
    && apt-get install -y --no-install-recommends \
        build-essential \
        libcap-dev \
        libflac-dev \
        libpcre3-dev \
        libpq-dev \
        libseccomp-dev \
        wget \
    && rm -rf /var/lib/apt/lists/*

# WFDB: provides libwfdb (linked by lightwave) and the wfdbcal calibration
# database. --without-netfiles drops the libcurl dependency, which we do not
# want on a host with no egress anyway.
RUN wget https://github.com/bemoody/wfdb/archive/10.7.0.tar.gz -O wfdb.tar.gz \
    && tar -xf wfdb.tar.gz \
    && (cd wfdb-* && ./configure --without-netfiles && make -C lib install && make -C data install) \
    && ldconfig \
    && rm -rf wfdb*

# LightWAVE: the seccomp-sandboxed waveform server invoked by lightwave.views.
RUN wget https://github.com/bemoody/lightwave/archive/0.73.tar.gz -O lightwave.tar.gz \
    && tar -xf lightwave.tar.gz \
    && (cd lightwave-* && make sandboxed-lightwave && mkdir -p /usr/local/bin && install -m 4755 sandboxed-lightwave /usr/local/bin) \
    && rm -rf lightwave*

# Install poetry into its own virtualenv so that poetry and its dependency
# tree do not end up in the site-packages directory we copy to the final
# stage.
#
# Poetry is invoked by absolute path and deliberately NOT added to PATH:
# putting its venv first would make bare `pip` and `python` resolve to that
# venv, so the pip installs further down would silently land in poetry's
# environment instead of the system site-packages this image ships.
RUN python -m venv /opt/poetry \
    && /opt/poetry/bin/pip install --no-cache-dir "poetry<2"

WORKDIR /code
COPY pyproject.toml poetry.lock ./

# --only main omits the dev group (selenium, moto, coverage,
# django-debug-toolbar). The pilot runs with DEBUG=False, so nothing in that
# group is imported at runtime.
RUN /opt/poetry/bin/poetry config virtualenvs.create false \
    && /opt/poetry/bin/poetry config installer.modern-installation false \
    && /opt/poetry/bin/poetry install --no-root --only main \
    && rm -rf /root/.cache/pypoetry /root/.cache/pip \
    && python -c "import django; print('django into system site-packages:', django.__file__)"

# pyyaml is a dependency of scinet-research-environment (below) but only a
# dev-group transitive of physionet-build, so it is absent from an
# --only main install. Pinned to the version already in poetry.lock to avoid
# introducing a second pyyaml into the dependency picture.
RUN pip install --no-cache-dir "pyyaml==6.0.1"

# Optional local packages, installed from files because the SciNet VM has no
# egress. In practice this is scinet-research-environment, the Slurm
# research-environment app, built by deploy/scinet/build-wheels.sh; it is
# deliberately not in pyproject.toml since only this deployment uses it.
#
# The directory lives under docker/ rather than deploy/ because .dockerignore
# excludes deploy/ entirely and also any directory named "wheels".
# The directory is committed but its contents are not, so an empty drop is
# normal: the build then produces an image without scinet_environment, which
# is correct as long as ENABLE_LOCAL_RESEARCH_ENVIRONMENTS stays off.
# --no-index keeps this reproducible and offline-identical.
COPY docker/scinet-wheels /tmp/wheels
RUN set -eu; \
    pkgs="$(find /tmp/wheels -maxdepth 1 -type f \( -name '*.whl' -o -name '*.tar.gz' \) -print)"; \
    if [ -n "$pkgs" ]; then \
        echo "installing local packages:"; echo "$pkgs"; \
        pip install --no-cache-dir --no-index --find-links /tmp/wheels $pkgs; \
    else \
        echo "no local packages in docker/scinet-wheels, skipping"; \
    fi; \
    rm -rf /tmp/wheels

# uWSGI JSON logging plugin. Not loaded by docker/uwsgi-scinet.ini, but built
# and shipped so that docker/uwsgi.ini (which references the .so path) stays
# usable from this image.
COPY docker/uwsgi-json-logging-plugin docker/uwsgi-json-logging-plugin
RUN cd docker/uwsgi-json-logging-plugin \
    && ./build_plugin.sh

# ---------------------------------------------------------------------------
# Stage 2: runtime
# ---------------------------------------------------------------------------
FROM python:3.11-slim-bookworm

# Runtime shared libraries and helper programs:
#   libpq5        psycopg2
#   libpcre3      uWSGI routing
#   libcap2       uWSGI, lightwave sandbox
#   libseccomp2   lightwave sandbox
#   libflac12     libwfdb (FLAC-compressed records)
#   postgresql-client  dropdb/createdb, used by manage.py resetdb
#   zip           physionet.utility.zip_dir, used when publishing a project
#   unzip         inspecting user-uploaded archives
#   perl          provides zipdetails, used to normalise permissions in
#                 published zips (optional: absence is only logged)
#   libxml2       uWSGI (built against libxml2 for its config parser)
RUN apt-get update -y \
    && apt-get install -y --no-install-recommends \
        libcap2 \
        libflac12 \
        libpcre3 \
        libpq5 \
        libseccomp2 \
        libxml2 \
        perl \
        postgresql-client \
        unzip \
        zip \
    && rm -rf /var/lib/apt/lists/*

# Python packages and the uWSGI binary.
COPY --from=builder /usr/local/lib/python3.11/site-packages /usr/local/lib/python3.11/site-packages
COPY --from=builder /usr/local/bin/uwsgi /usr/local/bin/uwsgi

# WFDB shared library + calibration database, and the lightwave sandbox
# binary (setuid, hence the explicit mode).
#
# Only the real library is copied: a `COPY libwfdb.so*` glob dereferences the
# SONAME symlinks and writes three identical files, which both wastes space
# and makes ldconfig complain. The links are recreated below.
COPY --from=builder /usr/local/lib/libwfdb.so.10.7 /usr/local/lib/
COPY --from=builder /usr/local/database /usr/local/database
COPY --from=builder --chmod=4755 /usr/local/bin/sandboxed-lightwave /usr/local/bin/sandboxed-lightwave
RUN ln -sf libwfdb.so.10.7 /usr/local/lib/libwfdb.so.10 \
    && ln -sf libwfdb.so.10 /usr/local/lib/libwfdb.so \
    && ldconfig \
    # Byte-compiled caches from the build stage are not needed: the modules
    # are compiled on first import into the same (writable) tree anyway, and
    # shipping them roughly doubles the size of site-packages.
    && find /usr/local/lib/python3.11/site-packages -name '__pycache__' -type d -prune -exec rm -rf {} + \
    && ldconfig -p | grep -q libwfdb

WORKDIR /code
COPY . .

# The built plugin must be copied after `COPY . .`, which would otherwise
# overwrite the directory with the plugin sources only.
COPY --from=builder /code/docker/uwsgi-json-logging-plugin/escape_json_plugin.so \
    docker/uwsgi-json-logging-plugin/escape_json_plugin.so

RUN chmod +x /code/docker/wait-for-it.sh \
             /code/docker/dev-entrypoint.sh \
             /code/docker/scinet-init.sh

# Unbuffered so that uWSGI/journald see log lines as they are produced.
ENV PYTHONUNBUFFERED=1

EXPOSE 8001

CMD ["uwsgi", "--ini", "/code/docker/uwsgi-scinet.ini"]
