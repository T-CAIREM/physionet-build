# SciNet pilot — runtime contract

Everything needed to run physionet-build on the SciNet pilot VM
(`healthdatanexus.scinet.utoronto.ca`) as Podman/Quadlet units. The deploy
workstream builds the units from this document; nothing here requires reading
the application source.

Target host: AlmaLinux 10.2 x86_64, 2 vCPU, 3.6 GB RAM, rootful Podman 5.8,
**no internet egress**. SciNet terminates TLS and the request arrives as plain
HTTP on host port 8000.

Everything below was verified by running it on an x86_64 build host (beyonder,
Docker 29) from a cold start: 26/26 checks for the core contract (§11), plus
the research-environment flag in both states (§9) and the offline update path
(§10). Facts that could **not** be verified from this workstream are marked
**[unverified]** — this workstream has no VM access and beyonder has no Podman
installed.

---

## 1. Images and artifacts

| Image | Tag | Arch | On-disk | Tarball | Already on VM? |
|---|---|---|---|---|---|
| `hdn-portal` | `3cf54074` | linux/amd64 | 1.12 GB | `hdn-portal-3cf54074.tar.gz` (235.0 MB) | no — transfer |
| `postgres` | `17-alpine` | linux/amd64 | 424 MB | `postgres-17-alpine.tar.gz` (111.0 MB) | no — transfer |
| `nginx` | `stable-alpine` | linux/amd64 | — | not shipped | **yes**, already loaded |

Artifacts are at `~/hdn-scinet-build/portal/out/` on beyonder, with `SHA256SUMS`:

```
7a89282ad32a42dd831bfecea96162d0b31abc567a7c09ddfc567b40d0a36905  hdn-portal-3cf54074.tar.gz
c6306a4e4421b4c6a53f4bd4e60a00cce984a616d87200e1690be569fa39726f  postgres-17-alpine.tar.gz
```

Identifiers for cross-checking after load:

- `hdn-portal:3cf54074` image ID `sha256:e558c52d9ae5873a809e631e1797d9c7e70a881eeea6a2914fbe6ea0523a364d`
- `postgres:17-alpine` digest `sha256:266d3c257594e195b309ae9d1805e54c788f1d7b375f56bf6c367aac6c917e7b` (server_version 17.11)
- `nginx:stable-alpine` tested against digest `sha256:47928bf67eb62a1863cb08d9ecb52d3e704304ba614eaee17884204677702951` (nginx 1.30.6).
  Confirm the VM's loaded image is close to this. The config only uses core
  modules plus `http_realip_module`, which the official image always includes.

Notes on the tarballs:

- **Compression is nearly a no-op.** Docker 29 stores layers already gzipped,
  so `docker save` emits 236.3 MB and `gzip -9` only reaches 235.0 MB. Do not
  spend time trying xz; the real payload is the ~248 MB of compressed layer
  blobs. Transfer cost at 0.64 MB/s is ~6.1 min (portal) + ~2.9 min (postgres),
  ~9 min total, plus base64 overhead.
- All 15 layers are `application/vnd.oci.image.layer.v1.tar+gzip`. **No zstd**
  anywhere, so the VM's missing `zstd` is not a problem.
- The archive is a single-manifest OCI index (built with `--provenance=false
  --sbom=false`, so no attestation manifests to confuse a loader).

Load on the VM:

```sh
podman load -i /data/hdn/images/hdn-portal-3cf54074.tar.gz
podman load -i /data/hdn/images/postgres-17-alpine.tar.gz
podman images   # expect localhost/hdn-portal:3cf54074 and docker.io/library/postgres:17-alpine
```

**[unverified]** `podman load` of these archives was not exercised — beyonder
has no Podman. The format (OCI index, one manifest, gzip layers) is what
Podman 5.x reads natively, but confirm the load before building units on it.

### Rebuilding the image

From the repository root of `physionet-build` on branch `scinet-pilot`, on an
x86_64 host with internet access:

```sh
# 1. Build the scinet-research-environment wheel from the sibling submodule
#    into docker/scinet-wheels/ (see §10). Skip only if you deliberately want
#    an image without the Slurm app.
deploy/scinet/build-wheels.sh

# 2. Build the image.
docker build --platform linux/amd64 --provenance=false --sbom=false \
  -f deploy/scinet/Dockerfile -t hdn-portal:$(git rev-parse --short HEAD) .
```

`--provenance=false --sbom=false` matter: without them BuildKit writes an
attestation manifest alongside the image and `docker save` then produces a
multi-manifest index, which is the shape most likely to confuse `podman load`.

The tag is the short git SHA of the source commit it was built from. The image
was built at commit `3cf54074`; this document is committed after it, so
`git log` shows RUNTIME.md one commit later than the tag it names. That is
expected, not drift.

---

## 2. Containers

Four long-running containers (database, application, task worker, front proxy)
plus three one-off jobs (init, create admin, optional demo data).

All containers share one network so that the DNS names below resolve. The
aliases are **not cosmetic** — `DB_HOST` and nginx's `upstream` refer to them.

| Role | Name / network alias | Image | Kind |
|---|---|---|---|
| database | `hdn-portal-db` | `postgres:17-alpine` | long-running |
| application | `hdn-portal-web` | `hdn-portal:3cf54074` | long-running |
| task worker | `hdn-portal-worker` | `hdn-portal:3cf54074` | long-running |
| front proxy | `hdn-portal-nginx` | `nginx:stable-alpine` | long-running |
| init (migrate + static) | `hdn-portal-init` | `hdn-portal:3cf54074` | one-off |
| create admin | — | `hdn-portal:3cf54074` | one-off, manual |
| demo data (optional) | — | `hdn-portal:3cf54074` | one-off, manual |

### 2.1 Database — `hdn-portal-db`

```
image:   postgres:17-alpine
command: (image default)
env:     POSTGRES_USER=physionet
         POSTGRES_PASSWORD=<same as DB_PASSWORD>   # secret
         POSTGRES_DB=physionet
volume:  hdn-pgdata:/var/lib/postgresql/data
ports:   none published (cluster-internal only)
health:  pg_isready -U physionet -d physionet
```

Postgres 17 matches production (prod runs Cloud SQL PG17). Verified
`server_version` = 17.11.

> **Watch the PGDATA path.** The repo's `docker-compose.yml` mounts
> `db_data:/var/lib/postgres/data` — note the missing `ql`. That path is not
> PGDATA, so the compose setup silently does not persist data. Use
> `/var/lib/postgresql/data` as above. Verified: after startup that directory
> contains `PG_VERSION`, `base`, `global`.

RAM: leave the defaults (`shared_buffers` 128 MB). Measured 38 MB RSS in use.

### 2.2 Application — `hdn-portal-web`

```
image:   hdn-portal:3cf54074
command: uwsgi --ini /code/docker/uwsgi-scinet.ini      # the image default CMD
env:     the full env file (§3)
volumes: hdn-static:/data/pn-static
         hdn-media:/data/pn-media
ports:   8001 (uwsgi protocol) — internal only, do NOT publish
health:  GET http://hdn-portal-web:8001 is uwsgi protocol, not HTTP.
         Health-check through nginx instead: GET /ping/ (see §2.4).
```

Sized for the host: 2 worker processes × 2 threads, recycled at 1000 requests
/ 3600 s / 512 MB RSS. Measured 260 MB RSS for master + 2 workers under light
load.

Deliberately **no `harakiri`**: nginx streams uploads unbuffered, so a
request-duration timeout would measure the client's upload time and kill
legitimate multi-GB dataset uploads. Hung workers are reclaimed by
`max-worker-lifetime`.

### 2.3 Task worker — `hdn-portal-worker`

```
image:   hdn-portal:3cf54074
command: sh -c 'python /code/physionet-django/manage.py unlock_background_tasks \
                && exec python /code/physionet-django/manage.py process_tasks --log-std'
env:     the same env file as web
volumes: hdn-static:/data/pn-static
         hdn-media:/data/pn-media
ports:   none
```

This is required, not optional: `django-background-tasks` drives project
publication, file preparation, zip generation and credentialing mail. The
`unlock_background_tasks` pre-step mirrors the `ExecStartPre` in
`deploy/production/etc/systemd/system/django-background-tasks.service` and
releases tasks left locked by an unclean shutdown.

Needs the same volumes as web — its tasks write project files.

Verified: a queued task was picked up, executed, and its failure recorded with
a traceback; the failure notification went to the console email backend with
no SMTP connection attempted. Measured 109 MB RSS.

> **No `qcluster` unit.** The repo installs `django_q` and defines
> `Q_CLUSTER`, and production runs a `django-q2-tasks.service`, but nothing
> produces django-q jobs: there is no `async_task`/`Schedule` call anywhere in
> `physionet-django`, and `hdn-research-environment`'s `environment/tasks.py`
> also uses `background_task`. Running it would cost ~5 processes of RAM for
> no work. Add a unit only if a later workstream introduces a django-q
> producer.

### 2.4 Front proxy — `hdn-portal-nginx`

```
image:   nginx:stable-alpine
command: (image default)
env:     none
volumes: <conf>/nginx.conf:/etc/nginx/conf.d/default.conf:ro
         hdn-static:/data/pn-static:ro
         hdn-media:/data/pn-media:ro
ports:   0.0.0.0:8000 -> 80/tcp
health:  GET http://127.0.0.1:8000/ping/  -> 200, empty body
```

Use `deploy/scinet/nginx.conf` from this repo as the mounted config. It must
be transferred to the VM separately (the `deploy/` directory is excluded by
`.dockerignore`, so it is not inside the image).

**This container is required, not a convenience.** The project has no
whitenoise, so nothing else serves `/static`, and access-controlled media is
delivered by `X-Accel-Redirect` into nginx's `internal` `/protected/`
location. Running uWSGI alone would leave the site unstyled and all
authorised downloads broken.

It also sets `X-Forwarded-Proto: https` unconditionally with `uwsgi_param`,
which is what makes `SECURE_PROXY_SSL_HEADER` safe: a client cannot forge the
header because nginx overwrites it on every request.

On startup the image's `10-listen-on-ipv6-by-default.sh` logs
`info: can not modify /etc/nginx/conf.d/default.conf (read-only file system?)`.
That is expected with the `:ro` mount and harmless — nginx starts normally.

`set_real_ip_from` in the config currently trusts the RFC1918 ranges.
**[unverified]** The real address of SciNet's TLS terminator is unknown from
this workstream; narrow those lines once it is known. Getting it wrong only
affects the client IP in logs, not request handling.

### 2.5 One-off: init (migrate + collectstatic) — `hdn-portal-init`

```
image:   hdn-portal:3cf54074
command: /code/docker/scinet-init.sh all
env:     the same env file as web
volumes: hdn-static:/data/pn-static
         hdn-media:/data/pn-media
restart: no    (Type=oneshot; run before web/worker)
```

Idempotent, so it is safe as a `Type=oneshot` dependency of the web unit on
every boot. `all` does: create the media/static subdirectories → wait for the
database → `migrate --noinput` → `compilestatic` → `collectstatic --noinput`.
Sub-commands `dirs`, `migrate`, `static` are available if you want separate
units.

> **`compilestatic` must run before `collectstatic`.**
> `physionet-django/static/bootstrap/css/bootstrap.css` and
> `static/custom/css/home.css` are gitignored and generated at deploy time
> from the theme colour variables (`PRIMARY`, `DARK`, …). Skip it and the site
> renders with no Bootstrap CSS. `scinet-init.sh` already orders them
> correctly. Verified: 6056 static files collected without the theme overlay,
> 6057 with it, 6058 with the research-environment flag also on (that one adds
> the Slurm app's own `workbench.css`). `/static/bootstrap/css/bootstrap.css`
> returns 200 with 164 633 bytes on the upstream colours and 164 668 bytes on
> the HealthDataNexus ones -- the latter is byte-for-byte what
> healthdatanexus.ai serves, which is the check that the colour variables
> really did reach `compilestatic`.

### 2.6 One-off: create an administrator

Run **after** §2.7 if you load demo data (see the ordering warning there).

```sh
podman run --rm --network hdn-portal-net --env-file /data/hdn/portal.env \
  -v hdn-static:/data/pn-static -v hdn-media:/data/pn-media \
  -e DJANGO_SUPERUSER_PASSWORD='<password>' \
  hdn-portal:3cf54074 \
  python /code/physionet-django/manage.py createsuperuser --noinput \
    --username <name> --email <addr>
```

> **`createsuperuser` alone does not produce a usable administrator.** This
> fork overrides `UserManager.create_superuser` (`physionet-django/user/models.py`)
> to set only `is_admin=True`; it never sets `is_superuser`, and `is_staff` is
> a property returning `is_superuser`. The resulting account can log in but
> gets 302 from `/admin/` and 403 from `/console/`. Grant the flags explicitly:

```sh
podman run --rm --network hdn-portal-net --env-file /data/hdn/portal.env \
  -v hdn-static:/data/pn-static -v hdn-media:/data/pn-media \
  hdn-portal:3cf54074 \
  python /code/physionet-django/manage.py shell -c \
  "from user.models import User; u=User.objects.get(username='<name>'); \
   u.is_superuser=True; u.is_active=True; u.save(); print(u.is_staff, u.is_superuser)"
```

Verified: after this, `/admin/`, `/admin/user/user/` and `/console/` all
return 200 for that session.

### 2.7 One-off: demo data (optional)

```sh
printf 'y\ny\ny\n' | podman run --rm -i --network hdn-portal-net \
  --env-file /data/hdn/portal.env \
  -v hdn-static:/data/pn-static -v hdn-media:/data/pn-media \
  hdn-portal:3cf54074 \
  python /code/physionet-django/manage.py loaddemo
```

Loads six demo published projects, ~200 users, licences, DUAs and project
types, and copies 49 MB of demo media into `MEDIA_ROOT`. The `y` answers are
needed because `ENVIRONMENT` is not `development`, so the command asks for
three confirmations.

> **Order matters: `loaddemo` before `createsuperuser`.** The demo fixtures
> use fixed primary keys starting at 1, so loading them *after* creating an
> administrator overwrites that user row with the demo `admin` account and the
> password you set stops working. Observed directly: login failed with
> `Unsuccessful authentication`, and the account had vanished from the user
> table.

Skip this entirely for a clean pilot site; nothing else depends on it.

---

## 3. Environment

One env file shared by web, worker and the one-off jobs. A filled-in template
with comments is committed at `deploy/scinet/env.example`.

Mode `0600`: it holds `SECRET_KEY` and `DB_PASSWORD`.

> **Do not quote values.** Podman's `--env-file` (which is what Quadlet's
> `EnvironmentFile=` becomes) keeps quotation marks as part of the value.
> Verified on Docker 29: `B="hello world"` arrives as `["hello world"]`.
> If you instead load the file with systemd's own `EnvironmentFile=` in a
> plain `.service`, systemd needs the opposite and every value containing a
> space must be quoted.

### Required — Django refuses to start without these

| Variable | Meaning | Example | Secret |
|---|---|---|---|
| `SECRET_KEY` | Django signing key | `python -c 'import secrets;print(secrets.token_urlsafe(64))'` | **yes** |
| `ALLOWED_HOSTS` | comma list of accepted `Host` headers | `healthdatanexus.scinet.utoronto.ca,localhost,127.0.0.1` | no |
| `SITE_ID` | `django.contrib.sites` row id | `4` | no |
| `DB_NAME` | database name | `physionet` | no |
| `DB_USER` | database role | `physionet` | no |
| `DB_PASSWORD` | database password (= `POSTGRES_PASSWORD`) | — | **yes** |
| `DB_HOST` | database host | `hdn-portal-db` | no |
| `GCP_MEDIA_BUCKET_NAME` | unused under local storage, but read unconditionally | `unused-local-storage` | no |
| `GCP_STATIC_BUCKET_NAME` | unused under local storage, but read unconditionally | `unused-local-storage` | no |
| `SITE_NAME` | site title | `HealthDataNexus` | no |
| `STRAPLINE` | tagline under the title | `Health data sharing for Canadian researchers` | no |
| `EMAIL_SIGNATURE` | signature appended to outgoing mail | `Regards, The HealthDataNexus Team` | no |
| `FOOTER_MANAGED_BY` | footer text | `T-CAIREM` | no |
| `FOOTER_SUPPORTED_BY` | footer text | `SciNet` | no |

> The two `GCP_*_BUCKET_NAME` variables are the easiest way to get a confusing
> failure. `physionet/settings/base.py` reads them with a bare `config(...)`
> **before** it looks at `STORAGE_TYPE`, so they are mandatory even though
> local storage never uses them. Any non-empty string works.

### Core configuration

| Variable | Meaning | Value for the pilot | Secret |
|---|---|---|---|
| `DJANGO_SETTINGS_MODULE` | settings module (the env-driven one) | `physionet.settings.settings` | no |
| `ENVIRONMENT` | environment label; `development` relaxes destructive-command prompts | `production` | no |
| `DEBUG` | Django debug mode. Must stay false — `true` pulls in `debug_toolbar`, which is **not** in this image | `False` | no |
| `DB_PORT` | database port | `5432` | no |

### Storage — local filesystem, no GCS

| Variable | Meaning | Value | Secret |
|---|---|---|---|
| `STORAGE_TYPE` | `LOCAL` or `GCP` | `LOCAL` | no |
| `MEDIA_ROOT` | user uploads + private published files | `/data/pn-media` | no |
| `STATIC_ROOT` | collected static + public published files | `/data/pn-static` | no |
| `MEDIA_X_ACCEL_ALIAS` | URL prefix nginx maps to `MEDIA_ROOT` | `/protected` | no |
| `THEME_STATIC_DIR` | optional static overlay directory, relative to `physionet-django/`, prepended to `STATICFILES_DIRS` so it wins over the repository defaults | `static-scinet` | no |

`MEDIA_X_ACCEL_ALIAS` must match the `location /protected/` block in
`nginx.conf`. If you change one, change the other.

### Reverse proxy and cookies

| Variable | Meaning | Value | Secret |
|---|---|---|---|
| `SECURE_PROXY_SSL_HEADER_NAME` | WSGI key naming the forwarded scheme | `HTTP_X_FORWARDED_PROTO` | no |
| `SECURE_PROXY_SSL_HEADER_VALUE` | value that means "client used https" | `https` | no |
| `CSRF_TRUSTED_ORIGINS` | scheme-qualified origins accepted on POST | `https://healthdatanexus.scinet.utoronto.ca` | no |
| `SESSION_COOKIE_SECURE` | mark the session cookie `Secure` | `True` | no |
| `CSRF_COOKIE_SECURE` | mark the CSRF cookie `Secure` | `True` | no |
| `SESSION_COOKIE_AGE` | session lifetime, seconds | `43200` | no |
| `SECURE_HSTS_SECONDS` | HSTS `max-age`; `0` sends no header | `300` to start | no |
| `SECURE_HSTS_INCLUDE_SUBDOMAINS` | add `includeSubDomains` | `False` | no |
| `SECURE_HSTS_PRELOAD` | add `preload` | `False` | no |

`CSRF_TRUSTED_ORIGINS` is not optional here. Without it every POST fails
Django 4.2's CSRF origin check, because the browser sends
`Origin: https://healthdatanexus.scinet.utoronto.ca` while the request reaches
the app over plain HTTP. Verified: login works with it set, and a POST with no
token still returns 403, so the protection is intact.

`CSRF_COOKIE_SECURE` matters because the CSRF cookie cannot be `HttpOnly` --
the forms read it -- so `Secure` is the only protection it can have. It
defaults to whatever `SESSION_COOKIE_SECURE` is, since the two cookies travel
on the same request over the same scheme; letting them disagree is how the
live site ended up serving `csrftoken` without `Secure`.

**HSTS is the one header a mistake in which cannot be withdrawn**: a browser
that has seen it refuses plain HTTP to the host for the full `max-age`, and
nothing the server sends afterwards shortens that. So it starts at 300s with
`includeSubDomains` and `preload` off; raise it (86400, then 31536000) only
once the site is confirmed healthy over HTTPS, and leave `preload` off until
every subdomain is known to serve HTTPS, because browsers bake preload into
their shipped lists. `SecurityMiddleware` emits the header only on requests it
considers secure, so it also depends on `SECURE_PROXY_SSL_HEADER_NAME` above.

Verified behind the nginx front container: `csrftoken` and `sessionid` both
come back `Secure`, the response carries `Strict-Transport-Security:
max-age=300` with no `includeSubDomains` or `preload`, login still succeeds
(302) and a tokenless POST is still 403.

### Email — no egress

| Variable | Meaning | Value | Secret |
|---|---|---|---|
| `EMAIL_BACKEND` | Django mail backend | `django.core.mail.backends.console.EmailBackend` | no |
| `EMAIL_FILE_PATH` | only for the `filebased` backend | unset | no |
| `DEFAULT_FROM_EMAIL` | default sender | `HealthDataNexus <noreply@healthdatanexus.scinet.utoronto.ca>` | no |
| `CONTACT_EMAIL` / `SERVER_EMAIL` / `CREDENTIAL_EMAIL` / `ERROR_EMAIL` | addresses used in templates and error mail | see `env.example` | no |
| `ADMINS_NAME` / `ADMINS_MAIL` | Django `ADMINS` | see `env.example` | no |
| `PROJECT_EDITOR_EMAIL` | editor address pattern | `editor+PROJECT-SLUG@…` | no |

The console backend writes messages to stdout, where journald captures them.
Use `filebased` plus `EMAIL_FILE_PATH=/data/mail` (on a writable volume) if
you would rather keep them as files. **Do not** leave the default SMTP
backend: with no relay reachable, every view that sends mail (registration,
credentialing, project submission) returns a 500.

### Features off for the pilot

| Variable | Meaning | Value |
|---|---|---|
| `ENABLE_CLOUD_RESEARCH_ENVIRONMENTS` | GCP research environments (`hdn-research-environment`) | `False` |
| `ENABLE_LOCAL_RESEARCH_ENVIRONMENTS` | Slurm research environments (`scinet_environment`) — see §9 | `False` for now |
| `ENABLE_SSO` | SAML/remote-user SSO | `False` |
| `ORCID_LOGIN_ENABLED` | ORCID login | `False` |
| `BLOCKED_REGIONS` | geographic blocking | empty |
| `GEOIP_PATH` | GeoIP2 database path | empty |
| `OIDC_RSA_KEY_FILE` | OIDC provider signing key | empty |
| `OIDC_ISS_ENDPOINT` | OIDC issuer | empty |
| `SENTRY_DSN` | Sentry (needs egress) | empty |

`ENABLE_CLOUD_RESEARCH_ENVIRONMENTS=False` turns off the GCP integration.
Verified with the site running: the `environment` app is absent from
`INSTALLED_APPS` and `/environments/` is absent from the URL conf, and every
other page works.

`ENABLE_LOCAL_RESEARCH_ENVIRONMENTS` is its on-premise counterpart, already
built into this image and documented in §9. It is off until the Slurm
workstream gives the go-ahead. The two are independent flags, not one backend
selector, so that a migration can route both; turning both on at once would
put two "Research Environments" entries in the navigation.

With `OIDC_RSA_KEY_FILE` empty, `OIDC_ENABLED` is false and `OIDC_ISS_ENDPOINT`
is not required — setting a key without the issuer raises
`ImproperlyConfigured` at startup.

### Features on

| Variable | Meaning | Value |
|---|---|---|
| `ENABLE_LIGHTWAVE` | waveform viewer (native `sandboxed-lightwave` + libwfdb) | `True` |
| `ENABLE_FILE_DOWNLOADS_OPTION` | per-project download toggle | `true` |
| `COPY_FILES_TO_NEW_VERSION` | copy files when versioning a project | `true` |
| `ALLOWED_ACCESS_POLICIES` | selectable access policies | `OPEN,RESTRICTED,CREDENTIALED,CONTRIBUTOR_REVIEW` |

Lightwave is verified working in this image: `/lightwave/` renders, and
`/lightwave/server?action=info&db=demowave/1.0.0` returns valid JSON from the
sandboxed native binary, which proves libwfdb, libseccomp and the setuid
wrapper all survived the slim runtime stage.

### Logging and theme

| Variable | Meaning | Value |
|---|---|---|
| `JSON_LOGGING` | JSON log records | `False` (plain text is easier to read in journald) |
| `LOGLEVEL` | app log level | `info` |
| `DARK` `PRIMARY` `SECONDARY` `SUCCESS` `INFO` `WARNING` `DANGER` `LIGHT` | Bootstrap theme colours, 7-char hex | see `env.example` |
| `GRADIENT_60` `GRADIENT_85` | homepage overlay colours | `rgba(42, 47, 52, 0.6)` / `(…, 0.85)` |

The colour variables are read by `manage.py compilestatic`, not by the
settings module, so they only matter to the init job. Changing one means
re-running `scinet-init.sh static`. A hex value that is not exactly 7
characters makes `compilestatic` fail with `CommandError`.

---

## 4. Volumes

| Volume | Mounted at | Containers | Contents |
|---|---|---|---|
| `hdn-pgdata` | `/var/lib/postgresql/data` | db | the database cluster |
| `hdn-media` | `/data/pn-media` | web, worker, init (rw); nginx (ro) | uploads, private published files, profile photos |
| `hdn-static` | `/data/pn-static` | web, worker, init (rw); nginx (ro) | collected static assets, public published files |

All three hold state that must survive a restart; put them on `/data`, which
SciNet backs up. `hdn-media` is the one that is genuinely irreplaceable —
`hdn-static` can be rebuilt by re-running the init job, and `hdn-pgdata` is
rebuildable only if you are willing to lose all accounts and projects.

Container paths are fixed by `MEDIA_ROOT`/`STATIC_ROOT` and by `nginx.conf`;
the host side is the deploy workstream's choice.

Measured sizes after a demo-data install: static 124 MB (6057 files with the
theme overlay active, 6056 without), media
49 MB. Real datasets grow `hdn-media` without bound — it is the thing to watch
on a 32 GB disk.

---

## 5. Ports

| Port | Where | Purpose |
|---|---|---|
| `8000/tcp` | **host**, `0.0.0.0` | the public site; SciNet's TLS terminator forwards here |
| `80/tcp` | nginx container | nginx listener, mapped from host 8000 |
| `8001/tcp` | web container | uWSGI protocol; internal only, must not be published |
| `5432/tcp` | db container | Postgres; internal only, must not be published |

Only host port 8000 is exposed. A placeholder `webserver` container currently
occupies it — it has to be stopped before `hdn-portal-nginx` can bind, and per
the shared brief that needs the orchestrator's go-ahead.

---

## 6. Health check

```
GET http://127.0.0.1:8000/ping/   ->  200, empty body
```

`physionet.views.ping` returns `HttpResponse(status=200)` and touches no
database, so it reports "the WSGI app is up" rather than "the stack is
healthy". Good for a liveness probe.

For a readiness check that also proves the database and static pipeline, use
`GET /` (200, ~18.5 KB) or `GET /login/` (200, ~11 KB).

The `Host` header must be in `ALLOWED_HOSTS`. A probe that sends the container
IP as `Host` gets **400**, not 200 — verified: `Host: evil.example.com`
returns 400. Either probe via `127.0.0.1` (already allowed) or set an explicit
`Host: healthdatanexus.scinet.utoronto.ca`.

---

## 7. Startup order

```
          hdn-portal-db  (wait for pg_isready)
                 |
          hdn-portal-init          Type=oneshot, idempotent
          (dirs, migrate, compilestatic, collectstatic)
                 |
       +---------+---------+
       |                   |
 hdn-portal-web      hdn-portal-worker
       |
 hdn-portal-nginx    (needs web's alias to resolve)
```

In Quadlet terms: `init` has `After=`/`Requires=` the db unit, web and worker
have `After=`/`Requires=` the init unit, and nginx has `After=` web.

`scinet-init.sh` waits for the database itself (`docker/wait-for-it.sh`), so a
slow Postgres start delays the init job rather than failing it. nginx, by
contrast, resolves `hdn-portal-web` at startup and **exits** if the name does
not resolve, so its ordering dependency is real.

First-time-only steps, in this order, after init and before announcing the
site: `loaddemo` (optional) → `createsuperuser` → grant `is_superuser`.

### Site domain

`SITE_ID=4` points at the `sites.json` fixture row whose domain is
`localhost:8000`. That domain is only used to build absolute URLs in outgoing
mail, so with the console backend it is cosmetic. To correct it:

```sh
podman run --rm --network hdn-portal-net --env-file /data/hdn/portal.env \
  hdn-portal:3cf54074 python /code/physionet-django/manage.py shell -c \
  "from django.contrib.sites.models import Site; s=Site.objects.get(pk=4); \
   s.domain='healthdatanexus.scinet.utoronto.ca'; s.name='HealthDataNexus'; s.save()"
```

Re-running `loaddemo` resets it, so do this after any demo reload.

---

## 8. Known limitations and deviations

1. **uWSGI runs as root inside the container**, as it does in the GCP image
   (`uid = root` in both ini files). Under rootful Podman that is host root.
   Not changed here because the application chmods published project files
   (`0444`/`0555`) and writes into both volumes, so moving to a non-root UID
   needs volume-ownership work and its own test pass. Worth revisiting;
   `podman logs` will show `*** WARNING: you are running uWSGI as root !!! ***`
   until then.
2. **Two Dockerfiles to keep in sync.** `deploy/scinet/Dockerfile` is separate
   from the repository-root Dockerfile so that changing the SciNet build cannot
   break the GKE image that `cloudbuild.yaml` produces. When dependencies or
   native build steps change at the root, mirror them here.
3. **`manage.py check --deploy` reports four warnings**, all expected and all
   deliberate: `W005` (`includeSubDomains` not set) and `W021` (`preload` not
   set) are the conservative HSTS choice described in §3; `W008`
   (`SECURE_SSL_REDIRECT`) is SciNet's job upstream of us; `W009` is a
   `SECRET_KEY` length warning that applies only to the smoke-test key.
   `W004` (HSTS) and `W016` (CSRF cookie) were in this list and are now fixed.
   Do not "fix" W005 or W021 without reading the HSTS note first.
4. **No custom MIME types.** Production includes
   `deploy/common/etc/nginx/custom-mime.types`, which maps ~100 physiological
   data extensions to `application/octet-stream`. The pilot config omits it, so
   unusual extensions are served as nginx's default type. Harmless for
   browsing; add the file if raw-signal downloads misbehave.
5. **The GCP sites very likely render the same six `href="None"` footer
   links.** The cause was in shared code (`settings/base.py` read the six
   link variables with `config(..., cast=str, default=None)`, and
   python-decouple casts the default, so unset arrived as the string
   `'None'`, which is truthy). It is fixed on this branch, but nothing has
   been changed or verified on GCP: those deployments are affected wherever
   their environment leaves `GITHUB_LINK`, `X_LINK`, `LINKEDIN_LINK`,
   `FACEBOOK_LINK`, `TERMS_AND_CONDITIONS_LINK` or `PRIVACY_POLICY_URL`
   unset. Checking is a one-line look at the rendered footer. **[unverified
   on GCP]** -- deliberately out of scope here, and worth its own change.
6. **`loaddemo` has a latent bug**: its three-prompt confirmation path calls
   `sys.exit` without importing `sys`, so answering anything but `y` raises
   `NameError` instead of exiting cleanly. Only reachable outside a
   `development` environment. Not fixed — out of scope for this workstream.
7. **Podman-specific behaviour is unverified** throughout, as noted in §1:
   image load, Quadlet network aliases, and volume SELinux labelling on
   AlmaLinux (`:z`/`:Z` may be needed on the bind-mounted `nginx.conf`) were
   not exercised from this workstream.

---

## 9. Slurm research environments (`scinet_environment`)

The `scinet-research-environment` package — the Slurm/HPC replacement for the
GCP research-environment integration — **is already installed in
`hdn-portal:3cf54074`**, but wired off. Nothing needs transferring to switch
it on.

Turn it on by adding to the env file and restarting web + worker:

```
ENABLE_LOCAL_RESEARCH_ENVIRONMENTS=True
```

Then **re-run the init job**: the app ships two migrations
(`scinet_environment.0001_initial`, `0002_remove_workbenchsession_workspace_project_id`)
which create its two tables. `scinet-init.sh all` applies them and also
collects the app's CSS.

It mounts at **`/workbench/`**, deliberately not `/environments/`, so that
both backends can be routed during a migration. A "Research Environments"
entry appears in the navigation for logged-in users.

### Its settings

Every field of the package's `SciNetConfig` is reachable as
`SCINET_<FIELD_NAME_UPPER>`; `settings/base.py` forwards whatever `SCINET_*`
it finds in the environment rather than a fixed list, so a field added
upstream needs no change here. All are optional — the package supplies its own
default for each — and they take effect only while the flag is on. A blank
value counts as unset.

| Variable | Meaning | Package default |
|---|---|---|
| `SCINET_SLURM_ACCOUNT` | Slurm account for `sbatch --account` | `def-mmamdani` |
| `SCINET_PARTITION` | Slurm partition | `compute` |
| `SCINET_DEFAULT_WALLTIME` | default job walltime | `08:00:00` |
| `SCINET_MAX_WALLTIME` | walltime ceiling offered in the form | `24:00:00` (Trillium's `compute` MaxTime is 1 day) |
| `SCINET_PROJECT_ROOT` | root of the project allocation | `/project/def-mmamdani` |
| `SCINET_DATASETS_DIR` | where staged datasets live | `<project_root>/datasets` |
| `SCINET_USERS_DIR` | per-user workbench state | `<project_root>/users` |
| `SCINET_SESSIONS_DIR` | session/connection files | `<project_root>/sessions` |
| `SCINET_SCRATCH_ROOT` | scratch filesystem root | `/scratch` |
| `SCINET_JUPYTER_VENV` | pre-staged JupyterLab virtualenv — **every Jupyter workbench needs this**, since no Trillium module provides JupyterLab and compute nodes have no internet | `""` (rely on `PATH`) |
| `SCINET_PORT_RANGE_START` | first port offered to a workbench | `8000` (int) |
| `SCINET_PORT_RANGE_END` | last port offered to a workbench | `9999` (int) |
| `SCINET_USE_CONTAINERS` | run workbenches in containers | `false` (bool) |
| `SCINET_CONTAINER_REGISTRY` | registry for those containers | `""` |
| `SCINET_MODULES` | workbench type → environment module, **JSON object** | `{"jupyter": "jupyterlab-apps/1.0", "rstudio": "rstudio-server/4.5", "python": "python/3.12.4", "code_server": "code-server/4.101.2"}` |
| `SCINET_SBATCH_EXTRA_ARGS` | flags added to every `sbatch`, **JSON array**. Needed because `sbatch` on Trillium is a shell *function* wrapping the binary and `subprocess.run` bypasses it | `["--export=NONE", "--get-user-env"]` |

Scalars (str/int/bool) are handed over as strings and coerced by the package;
`SCINET_USE_CONTAINERS` accepts `true/false/1/0/yes/no`.

`SCINET_MODULES` and `SCINET_SBATCH_EXTRA_ARGS` are the two that are not plain
strings: they must be JSON, because the package does not coerce container
fields and `adapter.py` does `list(config.sbatch_extra_args)` — a bare string
would be split into single characters. Pass compact JSON with no spaces, since
the env file is read by `podman --env-file`:

```
SCINET_MODULES={"jupyter":"jupyterlab-apps/1.0","rstudio":"rstudio-server/4.5"}
SCINET_SBATCH_EXTRA_ARGS=["--export=NONE","--get-user-env"]
```

A malformed value raises `ImproperlyConfigured` at startup naming the
variable, the shape it wants and an example — including the plausible-looking
`SCINET_SBATCH_EXTRA_ARGS=--export=NONE --get-user-env`, which is not JSON.
Write `[]` for a genuinely empty list; a blank value is treated as unset.

Verified end to end on the build host, both states:

| Check | Flag off | Flag on |
|---|---|---|
| app in `INSTALLED_APPS` | `False` | `True` |
| `GET /workbench/` anonymous | 404 | 302 to login |
| `GET /workbench/` authenticated | — | **200, "Research Workbenches"** |
| `scinet*` tables in Postgres | 0 | 2 |
| `/workbench/` links on the homepage | 0 | 1 (logged in), 0 (anonymous) |
| `GET /static/scinet_environment/css/workbench.css` | — | 200 |
| settings passthrough | — | `slurm_account=def-pilot`, `modules={'jupyter': 'jupyterlab-apps/1.0'}`, unset keys keep package defaults |
| tracebacks / import errors in the log | 0 | 0 |
| homepage, `/login/`, `/ping/` | 200 | 200 |

### What is NOT wired, and what it would take

- **No Slurm connectivity has been tested from this workstream.** The adapter
  shells out to `sbatch`/`squeue`/`scancel`/`sacct` via
  `subprocess.run` (`scinet_environment/adapter.py`), and **none of those
  binaries are in this image**. Listing workbenches works with zero sessions
  because the sync loop has nothing to iterate, which is what the 200 above
  proves; *creating* one will fail until the container can reach Slurm.
  Deciding how — Slurm client binaries in the image, an `ssh` hop to
  `tri-login01`, or a host-side helper — belongs to the Slurm workstream.
  **[unverified]**
- ~~Several `SciNetConfig` fields could not be configured from the
  environment.~~ Fixed upstream in the package (`_get_config()` now walks the
  dataclass) and here (`settings/base.py` forwards every `SCINET_*`), so all
  sixteen fields are reachable. Verified field by field; see §10.
- **Access-revocation signals**: the app's `ready()` connects `post_save`
  handlers to `user.CredentialApplication` and `project.DataAccessRequest` to
  stop sessions when access is withdrawn. Both imports are wrapped in
  `try/except ImportError`, and both models exist here, so they connect — but
  the revocation path itself was not exercised.

---

## 10. Offline updates

Both the app and its packages can be updated on the VM without re-shipping
the 235 MB image. All three prerequisites are present in
`hdn-portal:3cf54074`: **pip 24.0, setuptools 79.0.1 and wheel 0.46.3**.

### Adding or updating a Python package

1. On a machine with internet, collect the package *and its dependency tree*
   as files:

   ```sh
   python3 -m pip download -d ./wheels <package>==<version>
   ```

   Prefer wheels over sdists: the runtime image has no C compiler, so an sdist
   that needs to build an extension will fail. For a pure-python package the
   result is usually tens of KB.

   **Resolve against the target interpreter, not the build host's.** pip picks
   the artefact matching the Python it is running under, so running it on the
   host can silently hand you the wrong thing — doing exactly this on beyonder
   (Python 3.13) produced `PyYAML-6.0.1.tar.gz`, an sdist, because PyYAML
   6.0.1 publishes no 3.13 wheel. Run pip inside the image instead and the
   platform, interpreter and ABI all match by construction:

   ```sh
   podman run --rm -v "$PWD/wheels:/out" hdn-portal:3cf54074 \
       pip download --no-deps -d /out <package>==<version>
   ```

   That returned the correct
   `PyYAML-6.0.1-cp311-cp311-manylinux_2_17_x86_64...whl`.

2. Transfer `./wheels` to the VM (base64, per the shared brief) — kilobytes,
   not hundreds of megabytes.

3. On the VM, layer a new image on top of the existing one:

   ```sh
   cd /data/hdn/update
   cat > Containerfile <<'EOF'
   FROM localhost/hdn-portal:3cf54074
   COPY wheels /tmp/wheels
   RUN pip install --no-cache-dir --no-index --find-links /tmp/wheels <package> \
       && rm -rf /tmp/wheels
   EOF
   podman build -t hdn-portal:3cf54074-u1 .
   ```

   `--no-index` keeps pip from ever reaching for the network, so this works
   air-gapped and fails loudly if a dependency is missing from `wheels/`
   rather than hanging on a DNS timeout.

4. Point the web, worker and init units at the new tag and restart them.
   Keep the old tag until the new one is proven — rollback is a tag change,
   with no transfer at all.

Verified on the build host: `docker build --network none` from this image,
installing a probe wheel with `--no-index`, succeeded; the derived image had
the new package importable and Django 4.2.30 still intact, and cost **+16 MB**
versus the 235 MB a full re-ship would have cost.
### Building a bundle: `deploy/scinet/build-update-bundle.sh`

Bundles are generated, not hand-assembled, because the Slurm package is under
active development and each of its commits needs a fresh one.

```sh
deploy/scinet/build-update-bundle.sh <package-ref> [--code-from <git-range>]
```

`<package-ref>` is any ref in `scinet-research-environment` — branch, tag or
sha. It is resolved to a commit and the bundle is built from
`git archive` of **that commit**, never from a working tree, so what ships is
always a named commit even while someone is mid-change in that repo (the
script says so when it notices a dirty tree). Output goes to
`<build-dir>/out/updates/<short-sha>/`, one directory per commit, so earlier
bundles stay on disk for rollback.

It runs from the monorepo (it needs the package's git history) and does the
internet- and linux/amd64-dependent parts over ssh on the build host.
Overrides: `SCINET_REPO`, `BUILD_HOST` (`local` to run everything locally),
`BUILD_DIR`, `BASE_IMAGE` (auto-detected when exactly one `hdn-portal:*`
exists on the build host).

What it does that is easy to get wrong by hand:

- **Builds the wheel with the image's own interpreter**, so the python, ABI
  and platform tags match the target rather than the build host's.
- **Ships only the dependencies the base image lacks.** It reads
  `Requires-Dist` from the freshly built wheel and checks each against the
  distributions installed in the base image, skipping `extra ==` markers, so
  a dependency added upstream later is picked up without editing the script.
  Against `3cf54074` both `django>=4.2` and `pyyaml>=6.0` are already
  satisfied, so nothing extra ships; against the older `32554ef1` it correctly
  pulls the PyYAML wheel.
- **Forces the reinstall**, because the package version never changes (see the
  warning under "The current bundle").
- **Derives the import name from the wheel's `top_level.txt`** for the
  generated self-check. The distribution is `scinet-research-environment` but
  the module is `scinet_environment`; guessing from the distribution name
  produced a Containerfile whose check failed with `ModuleNotFoundError`.
- **Makes the wheel reproducible** by passing the commit's own timestamp as
  `SOURCE_DATE_EPOCH`. Without it setuptools stamps the current time into the
  zip and the same commit yielded a different sha256 every run, which made the
  checksum useless for confirming "this is the bundle for that commit".
  Verified: two consecutive runs of the same ref produce an identical wheel
  sha256. (`MANIFEST` and `SHA256SUMS` still differ per run — `MANIFEST`
  records the build time on purpose.)
- **Refuses a `--code-from` range that deletes files**, since a tar overlay
  cannot express a deletion, naming the files and telling you to add a
  `RUN rm` or re-push instead.

`--code-from <range>` adds the application-code overlay described below;
without it the bundle is wheels only. Files under `deploy/` and
`docker/scinet-wheels/` are filtered out — neither reaches `/code` at runtime.

The bundle is built in a `.partial.<pid>` directory and moved into place only
once complete, because `mv` within a filesystem is atomic. A consumer once
listed a destination during the two minutes between its creation and
`SHA256SUMS` being written, saw a plausible set of files with no checksums and
correctly refused to apply it; a `tar` taken in that window would have
produced a truncated archive that still looked like a bundle. A failed build
cleans up after itself and leaves the previous bundle untouched.

**The overlay is named after, and archived from, the last commit that actually
touched one of its files** — not `HEAD`. Overlays exclude `deploy/`, so a
documentation commit moves `HEAD` without changing the overlay: six
consecutive such commits once produced three bundles whose overlays were named
`-d39f2f34`, `-15f86aac` and `-314a9b74` while all three contained the code at
`38b290da`. Archiving from that commit rather than `HEAD` also makes the
tarball reproducible, because `git archive` stamps entry mtimes from the
commit — otherwise the same content at a later `HEAD` yields different bytes,
and two artefacts could share a name and differ in checksum. Verified: two
runs produce an identical overlay digest, and it matches the overlay in the
production bundle already applied to the VM, so an applied artefact can be
re-derived from its commit alone.

`--no-package --code-from <range>` builds a **code-only** bundle: no wheel is
built and nothing is installed, so a change with no package side ships on its
own and the blast radius is visible in the file list. The layer then asserts
that the overlaid `.py` files byte-compile, instead of importing a package it
did not install. Those bundles land in `out/updates/code-<portal-sha>/`.

### Current bundles

Two, built against the same base `hdn-portal:3cf54074` and deliberately kept
apart so that what each one changes is obvious from its contents.

#### Staging — two bundles

`c076530` is **live on staging**. `69fcce8` was built but never applied —
staging went `c0dc8e0` → `c076530` directly — and is kept only because it was
announced. Both have the same
portal overlay as production, byte-identical in content (verified by extracting
both and diffing: same file list, no differences, same content hash
`e7ed50bb…`), so they differ only in the package.

**`out/updates/69fcce8/` — built, never applied** (164 KB)

```
b37a4368a50913df7f52f540e7fed23798ff5fd1f7eb84a17e3f465ec3657863  Containerfile
f412406eb9df99a977e93b3dd7d1deebf8121198e6bc9a536bd64a066545aab7  MANIFEST
fb7da4041043c3e4fe7ac5bad4dd994355ace28ab12397cb4f5e60f31dab349c  physionet-code-314a9b74.tar.gz
a27fb5dd18c9044c62020bed05cff16fd9e1b736938295cd52f4b469157c07f7  wheels/scinet_research_environment-0.1.0-py3-none-any.whl
```

Package commit `69fcce8`, the proxy-view CSRF fix. This directory was rebuilt
after being deleted; the wheel sha256 reproduces the original build exactly,
but the overlay filename and `MANIFEST` differ from the figures first
published, so verify against the set above.

**`out/updates/c076530/` — LIVE on staging** (164 KB)

```
d67fca4dc09e08bd0893f1211dd3494304f4496b1c6b1bd84f36dbe6d1947194  Containerfile
6da74b8e693de518b682009bc9dfe982b6c68d6f7fc4a44475b57720eaa69266  MANIFEST
4bc4c786b0b8bf031d4e15520dcfea5582c9964931846c460b99851a0820adb4  physionet-code-15f86aac.tar.gz
3c07e4101460a324d09af64cc492e093d038ec2a9f6e37bb7494f2e304887e7f  wheels/scinet_research_environment-0.1.0-py3-none-any.whl
```

Package commit `c076530`, a superset of `69fcce8` and `e03cc16` (confirmed by
ancestry): the CSRF fix plus the `auth_request` authorisation endpoint,
including the fixed-path `/workbench/authz/` form that takes the session id in
an `X-Workbench-Session` header.

Both are for the **localhost-only staging portal, not production.**

Verified on both: checksums; the wheel carries `@csrf_exempt` on
`workbench_proxy` with `_reject_cross_origin` retained, so the token
requirement is dropped and the origin check kept. On `c076530` the
authorisation endpoint answers with codes nginx's `auth_request` can act on,
never a redirect:

| request | result |
|---|---|
| `/workbench/authz/` + `X-Workbench-Session: <random uuid>`, anonymous | **401** |
| same, authenticated, session does not exist | **403** |
| authenticated, header omitted | **403** |
| `/workbench/<random uuid>/authz/`, authenticated | **403** |
| any 302 or 5xx | **none** |

nginx cannot follow a redirect from a subrequest, which is why the view does
its own authentication check instead of using `@login_required`.

Flag-on smoke on both: `/workbench/` and `/workbench/create/` 200, 6058 static
files, theme served, `bootstrap.css` 164 668 bytes, footer `href="None"` 0, no
tracebacks.

> **Never delete a bundle that may have been applied.** A bundle was removed
> here as "superseded" while staging was running it (`c0dc8e0`; `69fcce8` was
> also deleted but, as it turned out, had never been applied). Superseded
> directories are still worth deleting — a stale bundle beside a current one
> does get applied by mistake — but only after asking whoever might be running
> it. `build-update-bundle.sh` never deletes a bundle for a different ref;
> that is a manual act and needs a manual check.
>
> Beyonder is not the rollback store, which limits the damage: the VM keeps
> both the layered images and the bundle directories, so a rollback there is a
> variable change and a re-run with no transfer. Deleting a directory on
> beyonder only hurts in the window between a consumer reading it and fetching
> it — which is the window the atomic publish closes.

#### Production — `out/updates/code-38b290da/` (104 KB)

Code only: no package is installed or upgraded, so the research-environment
flag stays off and nothing about workbenches changes.

```
232204d4352f17e8074058e46607bd63de5513bfa5314ed583131a3680936471  Containerfile
198b00a5f46b47b15b8aba328e85a304f2556f0866624372d2787acd8719aa07  MANIFEST
b646f40348a6e2804899c99a2011021ec21ff5033e5da657876d6b2c787a2684  physionet-code-38b290da.tar.gz
```

**What it changes**, 13 files, and nothing else:

| file(s) | change |
|---|---|
| `docker/uwsgi-scinet.ini` | `buffer-size = 65535` — fixes the live 502s (below). Needs only a web restart. |
| `physionet-django/physionet/settings/base.py` | `CSRF_COOKIE_SECURE` + env-driven HSTS; the six footer links no longer render `href="None"`; `THEME_STATIC_DIR` for the branding overlay; and the `SCINET_*` passthrough, inert while the research-environment flag is off |
| `physionet-django/static-scinet/**` (11 files) | the HealthDataNexus theme overlay — CSS, icons, favicon, logo |

> **This bundle needs the init job re-run**, unlike a settings-only one:
> `scinet-init.sh static` is what compiles the theme and copies static files
> onto the shared volume nginx serves. Apply the bundle without it and the
> theme silently does not appear.

Env file additions to activate it: `CSRF_COOKIE_SECURE=True`,
`SECURE_HSTS_SECONDS=300`, `THEME_STATIC_DIR=static-scinet`, and the branding
and colour values — all in `deploy/scinet/env.example`. The `buffer-size` fix
needs no variable.

It supersedes two earlier bundles, both of which were partial:

- `code-a48a06a4` — the 502 fix plus cookie/HSTS, no theme and no footer fix.
  Released separately and ahead of branding as the minimal fix for a live
  fault; **deleted** now that this bundle is approved and supersedes it.
- `code-14f35958` and `code-791123d3` — theme plus the above, but built before
  the footer fix, so they would have shipped the six `href="None"` links.
  **Deleted.**

Nothing superseded is kept on disk: a stale bundle beside a current one is the
thing most likely to be applied by mistake, and it has already happened once
in this workstream (a bundle that silently did not upgrade its package).

#### Applying either

```sh
cd /data/hdn/update/<bundle>
sha256sum -c SHA256SUMS
podman build -t hdn-portal:3cf54074-u1 .
```

`podman build .` finds `Containerfile` by itself; docker needs
`-f Containerfile`. Pass `--build-arg BASE=...` to layer onto a different base
than the one recorded in the file. Then point the web, worker and init units
at the new tag, re-run the init job if the bundle touches migrations, static
files or the theme, and restart. The old tag stays on disk, so rollback is
editing the tag back and restarting, with no transfer.

> **The generated Containerfile uses `pip install --force-reinstall`, and that
> is load-bearing.** This package's version string stays `0.1.0` from commit
> to commit, so a plain `pip install` finds the requirement already satisfied
> and leaves the *old* code installed. The update then builds, deploys and
> verifies cleanly while changing nothing. Caught only because a test asserted
> a new field was reachable and got `AttributeError`.

Note that two commits with identical code still produce different wheel
checksums, because `SOURCE_DATE_EPOCH` is the commit's own timestamp. The
guarantee is one bundle per commit, not one per content.

#### Large request headers: uWSGI buffer-size and the nginx header buffers

The live site returned 502 to real browsers. uWSGI's default `buffer-size` is
4096 and `docker/uwsgi-scinet.ini` never set it, so a request block larger
than that was refused and the connection dropped:

```
hdn-portal-web:   invalid request block size: 7866 (max 4096)...skip
hdn-portal-nginx: recv() failed (104: Connection reset by peer) while reading
                  response header from upstream
```

This is the normal case on this host rather than an edge case. The site is
under `*.utoronto.ca`, so a browser sends it the cookies accumulated from
every other UofT site, and the Cookie header alone routinely passes 4 KB.
Every page failed for anyone in that state while a fresh browser worked, which
is what made it look intermittent.

**Two settings have to move together**, and raising only one leaves the fault
in place in a different form:

| where | setting | why |
|---|---|---|
| `docker/uwsgi-scinet.ini` | `buffer-size = 65535` | the whole request block — request line, headers and uwsgi vars — must fit. 65535 is the ceiling, not a guess: the uwsgi protocol carries this length in a 16-bit field. Allocated per worker, so 2 workers × 2 threads costs a few hundred KB at worst. |
| nginx (vm-deploy's template) | `large_client_header_buffers 4 32k` | the **per-buffer size** is the binding limit, not the count: a browser sends all cookies as one `Cookie` line, a single header line must fit in a single buffer, and at the default `8k` nginx rejects a bigger Cookie line with **400** before uWSGI ever sees it. |

nginx accepting a header that uWSGI then refuses is exactly the 502 above, so
if only nginx is raised the symptom does not change. Measured from the deploy
side before the fix: a 4 KB Cookie gave 502 (uWSGI refusing the request block)
and an 8 KB Cookie gave 400 (nginx refusing the header line at the old 8k
per-buffer limit) — two different failures from one missing pair of settings.

> **`buffer-size` lives in the image, so an image rollback loses it.** The
> older tags kept on the VM for rollback have no `buffer-size` in their baked-in
> ini, so rolling back to one reintroduces the 502. The deploy side therefore
> also passes `--buffer-size 65535` on the uWSGI command line, which covers
> every tag regardless of what its ini says. That is the more robust place for
> it; this file keeps the ini setting so a fresh build is correct on its own.

**Blast radius, derived from the measured logs:** uWSGI logged a request block
of 8451 bytes for an 8038-byte Cookie header, so the non-cookie part is ~413
bytes. Against the 4096 limit, any browser carrying more than roughly **3.6 KB
of cookies** got a 502 on every page — lower than the 7866-byte report alone
suggests.

Verified on the build host over the full nginx → uWSGI path:

| Cookie header | base image `3cf54074` | with the fix |
|---|---|---|
| ~1 KB | 200 | 200 |
| ~4 KB | — | 200 |
| ~8 KB | **502** (`invalid request block size: 8451 (max 4096)`) | 200 |
| ~16 KB | **502** (`invalid request block size: 16424 (max 4096)`) | 200 |
| ~30 KB | — | 200 |

With the fix there are no `invalid request block size` entries and no upstream
connection resets, and a `POST /login/` carrying ~16 KB of cookies reaches
Django. The overlay lands where the image's `CMD` reads it
(`/code/docker/uwsgi-scinet.ini`, `buffer-size = 65535`).

> `docker/uwsgi.ini`, which builds the **GCP** image, has the same missing
> setting and was deliberately left alone here. GKE is exposed to the same
> failure wherever request headers get large; worth fixing on its own change.

#### Verified: the broker being down degrades instead of failing

The earlier bundle returned 500 from `/workbench/` and
`/workbench/<id>/status/` when the transport was unreachable, because only
`workbench_detail` consulted `views._is_service_down()`. Fixed upstream in
`c0dc8e0`, and re-tested here with the flag on, `SCINET_TRANSPORT=broker` and
a valid broker config whose broker is unreachable (`https://127.0.0.1:1`,
connection refused, with throwaway mTLS material so that only reachability
was wrong) and a `RUNNING` session row present so the views actually sync:

| page | result |
|---|---|
| `/workbench/` with a running session | **200**, service-down banner, and the last-known rows still listed behind it |
| `/workbench/<id>/status/` | **200** with `service_available: false` and a `message` |
| `/workbench/<id>/` detail | **200**, shows the unavailable state |
| `/workbench/create/` | 200 |
| `/workbench/` with no sessions | 200 (the broker is never contacted) |
| anywhere under `/workbench/` | **no 5xx** |
| rest of the portal (`/`, `/login/`, `/ping/`) | unaffected |
| web log | warnings only (`workbench service unavailable: <urlopen error [Errno 111] Connection refused>`), no tracebacks |

Two security properties of the status endpoint were checked at the same time,
since that payload used to carry a workbench credential:

- the JSON contains no `token`, `access_token`, `password` or `ssh_command`
- polling another user's session id returns `404 {"error": "Not found"}` and
  leaks nothing; the detail page for it is also 404. Verified with a second
  user whose session carried a recognisable token value, which appeared in
  neither response.

**19 of 19 checks passed.** Note the harness had to stop reading `csrftoken`
from curl's cookie jar for this: now that `CSRF_COOKIE_SECURE` is on, curl
refuses to store a `Secure` cookie arriving over plain HTTP, so the token is
read from the `Set-Cookie` header instead, which is what a browser on the real
HTTPS site keeps. A test that logs in over the plain-HTTP front door needs the
same treatment.

### Application code is not pip-installable

The application is not a pip package in this image — `COPY . .` puts it at
`/code` — so application changes travel as a file overlay rather than a wheel:

```
ADD physionet-code-<sha>.tar.gz /code/
```

Build the tarball from git so it matches a commit exactly, listing the files
that changed and letting the repo-relative paths land on `/code`:

```sh
git archive HEAD -o physionet-code-$(git rev-parse --short HEAD).tar -- \
  $(git diff --name-only <old-sha>..HEAD | grep -v '^deploy/')
gzip -9 physionet-code-*.tar
```

`deploy/` is filtered out because `.dockerignore` keeps it out of the image,
so those files have no counterpart under `/code`.

**Limitation:** a tar overlay can add and replace files but cannot express a
*deletion*. If a release removes or renames a file, either add an explicit
`RUN rm` to the Containerfile or re-push the whole image. Check with
`git diff --diff-filter=D --name-only <old>..HEAD` before relying on an
overlay; for this bundle it was empty.

Re-run the init job after an overlay if it touches migrations, static files or
the theme.

**When to give up and re-push instead.** A full image is 235 MB, ~6 min of
transfer. Prefer it once the overlay stops being obviously safe: a dependency
change in `pyproject.toml`/`poetry.lock`, a file deletion or rename, a Python
or native-library bump, or simply enough churn that reasoning about the delta
costs more than the 6 minutes. Note that a rebuilt image shares most of its
content-addressed layers with the one already on the VM, but `podman load` of
a `docker save` tarball carries every layer regardless — only a registry would
dedupe on the wire, and there is none here, so a re-push always costs the full
235 MB.

### Build-time packages

The same mechanism runs at image build time from `docker/scinet-wheels/`:
every `.whl` or `.tar.gz` dropped there is installed with
`pip install --no-index --find-links`, and an empty directory is skipped.
That is how `scinet-research-environment` gets in — see that directory's
README and `deploy/scinet/build-wheels.sh`.

The directory sits under `docker/` rather than next to the Dockerfile because
`.dockerignore` excludes `deploy/` wholesale *and* excludes any directory
named `wheels` (`**/wheels/`), which silently kept the files out of the build
context.

---

## 11. Verification log

Run from a cold start on beyonder (Docker 29, x86_64) against
`hdn-portal:3cf54074`, following §7's order exactly: **26 of 26 checks passed**,
with `ENABLE_LOCAL_RESEARCH_ENVIRONMENTS` at its default of off. The
research-environment flag and the offline update path have their own result
tables in §9 and §10.

| Check | Result |
|---|---|
| `scinet-init.sh all` (migrate, compilestatic, collectstatic) | exit 0; 6056 static files, 6057 with the theme overlay, 6058 with the Slurm flag also on |
| `loaddemo` | exit 0, 1688 objects + 49 MB media |
| `createsuperuser` + `is_superuser` grant | `is_staff True is_superuser True` |
| db / web / worker / nginx running | all `true` |
| `GET /ping/` | 200 |
| `GET /` | 200, 18 592 B |
| `GET /login/` | 200, 11 245 B |
| `GET /admin/login/` | 200 |
| `GET /static/bootstrap/css/bootstrap.css` | 200; 164 633 B on upstream colours, 164 668 B on the HDN ones — identical to what healthdatanexus.ai serves (proves compilestatic ran *and* that the colour vars reached it) |
| `GET /static/images/physionet-logo.svg` | 200 |
| `GET /users/rgmark/profile-photo/` | 200, 83 665 B JPEG (proves X-Accel-Redirect) |
| `GET /content/demoecg/get-zip/10.5.24/` | 200, 1 600 385 B zip (proves media X-Accel + `Content-Disposition`) |
| `GET /files/demoecg/10.5.24/SHA256SUMS.txt` | 200 with `Content-Security-Policy: sandbox` |
| `GET /protected/x` directly | 404 (internal location not externally reachable) |
| `GET /definitely-not-a-page/` | 404 via the app's handler |
| `POST /login/` with token | 302 → `/projects/` |
| session cookie | `sessionid=…; HttpOnly; SameSite=Lax; Secure` |
| `GET /settings/profile/` authenticated | 200, username rendered |
| `GET /admin/`, `/admin/user/user/`, `/console/` | 200 |
| `POST /login/` without token | 403 |
| `Host: evil.example.com` | 400 |
| background task queued → executed | traceback recorded, notification to console backend |
| `/lightwave/server?action=info&db=demowave/1.0.0` | 200, valid JSON from the native binary |
| memory, all four containers under load | db 38 MB + web 261 MB + worker 111 MB + nginx 8 MB = **~418 MB** |
| `scinet_environment` wired off by default | absent from `INSTALLED_APPS`, `/workbench/` 404, no `scinet*` tables, navigation unchanged |
| `scinet_environment` importable in the image | `import scinet_environment, yaml` succeeds (installed, just not wired) |
| offline layering, `docker build --network none` | probe wheel installed with `--no-index`, +16 MB, base image intact |
| offline layering, generated bundle onto a rebuilt `32554ef1` | 84 KB bundle delivers the Slurm app + wiring, +22 MB, full §9 matrix passes, `manage.py check` clean |
| `build-update-bundle.sh` reproducibility | two consecutive runs of the same ref give an identical wheel sha256 |
| every `SCINET_*` field reaches the package config | 10/10 with correct Python types (list/int/bool/dict/str); bad input raises a named `ImproperlyConfigured`; flag off forwards nothing |
| cookie hardening | `csrftoken` + `sessionid` both `Secure`, `Strict-Transport-Security: max-age=300` (no subdomains/preload), login still 302, tokenless POST still 403 |
| large request headers | base image 502s at ~8 KB of cookies with the production log signature; with `buffer-size = 65535` 1/4/8/16/30 KB all 200, no resets, POST reaches Django (9/9) |
| footer links | shipped image renders exactly six `href="None"` on `/login/`; zero after dropping `cast=str`, with set/empty/unset all behaving |
| theme overlay + converged bundle | 6057 static files, logo/favicon/console.css/style.css all 200, served `style.css` hash equals the overlay copy (not the repo default), `#337ab7` appears 33x in the compiled `bootstrap.css`, branding strings rendered, 16 KB cookie still 200 |
| staging authz endpoint (`c076530`) | 401 anonymous, 403 authenticated-no-such-session, 403 with the header omitted, 403 on the per-uuid route; no 302 and no 5xx on any |
| staging bundle, broker unreachable | all workbench pages 200: banner on the dashboard, `service_available: false` from the poller, no 5xx; status JSON carries no credential and another user's session is 404 (19/19) |

The RAM headroom is the comfortable result: ~430 MB against 3.6 GB leaves room
for Postgres cache growth and real upload traffic without touching the uWSGI
sizing.
