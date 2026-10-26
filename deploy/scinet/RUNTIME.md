# SciNet pilot — runtime contract

Everything needed to run physionet-build on the SciNet pilot VM
(`healthdatanexus.scinet.utoronto.ca`) as Podman/Quadlet units. The deploy
workstream builds the units from this document; nothing here requires reading
the application source.

Target host: AlmaLinux 10.2 x86_64, 2 vCPU, 3.6 GB RAM, rootful Podman 5.8,
**no internet egress**. SciNet terminates TLS and the request arrives as plain
HTTP on host port 8000.

Everything below was verified by running it on an x86_64 build host (beyonder,
Docker 29) from a cold start: 26/26 checks passed. Facts that could **not** be
verified from this workstream are marked **[unverified]** — this workstream has
no VM access and beyonder has no Podman installed.

---

## 1. Images and artifacts

| Image | Tag | Arch | On-disk | Tarball | Already on VM? |
|---|---|---|---|---|---|
| `hdn-portal` | `32554ef1` | linux/amd64 | 1.11 GB | `hdn-portal-32554ef1.tar.gz` (234.1 MB) | no — transfer |
| `postgres` | `17-alpine` | linux/amd64 | 424 MB | `postgres-17-alpine.tar.gz` (111.0 MB) | no — transfer |
| `nginx` | `stable-alpine` | linux/amd64 | — | not shipped | **yes**, already loaded |

Artifacts are at `~/hdn-scinet-build/portal/out/` on beyonder, with `SHA256SUMS`:

```
fd591fded8281c1d3f9b1e777b5b8e518b38d64cd362658600a9c6b6a4c48661  hdn-portal-32554ef1.tar.gz
c6306a4e4421b4c6a53f4bd4e60a00cce984a616d87200e1690be569fa39726f  postgres-17-alpine.tar.gz
```

Identifiers for cross-checking after load:

- `hdn-portal:32554ef1` image ID `sha256:a582ea89b012181cf336fcfdfa97ccf65b61993b415959f17328c54f14cf780d`
- `postgres:17-alpine` digest `sha256:266d3c257594e195b309ae9d1805e54c788f1d7b375f56bf6c367aac6c917e7b` (server_version 17.11)
- `nginx:stable-alpine` tested against digest `sha256:47928bf67eb62a1863cb08d9ecb52d3e704304ba614eaee17884204677702951` (nginx 1.30.6).
  Confirm the VM's loaded image is close to this. The config only uses core
  modules plus `http_realip_module`, which the official image always includes.

Notes on the tarballs:

- **Compression is nearly a no-op.** Docker 29 stores layers already gzipped,
  so `docker save` emits 235.4 MB and `gzip -9` only reaches 234.1 MB. Do not
  spend time trying xz; the real payload is the 247 MB of compressed layer
  blobs. Transfer cost at 0.64 MB/s is ~6.1 min (portal) + ~2.9 min (postgres),
  ~9 min total, plus base64 overhead.
- All 15 layers are `application/vnd.oci.image.layer.v1.tar+gzip`. **No zstd**
  anywhere, so the VM's missing `zstd` is not a problem.
- The archive is a single-manifest OCI index (built with `--provenance=false
  --sbom=false`, so no attestation manifests to confuse a loader).

Load on the VM:

```sh
podman load -i /data/hdn/images/hdn-portal-32554ef1.tar.gz
podman load -i /data/hdn/images/postgres-17-alpine.tar.gz
podman images   # expect localhost/hdn-portal:32554ef1 and docker.io/library/postgres:17-alpine
```

**[unverified]** `podman load` of these archives was not exercised — beyonder
has no Podman. The format (OCI index, one manifest, gzip layers) is what
Podman 5.x reads natively, but confirm the load before building units on it.

### Rebuilding the image

From the repository root of `physionet-build` on branch `scinet-pilot`, on an
x86_64 host with internet access:

```sh
docker build --platform linux/amd64 --provenance=false --sbom=false \
  -f deploy/scinet/Dockerfile -t hdn-portal:$(git rev-parse --short HEAD) .
```

The tag is the short git SHA of the source commit it was built from. The image
was built at commit `32554ef1`; this document is committed after it, so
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
| application | `hdn-portal-web` | `hdn-portal:32554ef1` | long-running |
| task worker | `hdn-portal-worker` | `hdn-portal:32554ef1` | long-running |
| front proxy | `hdn-portal-nginx` | `nginx:stable-alpine` | long-running |
| init (migrate + static) | `hdn-portal-init` | `hdn-portal:32554ef1` | one-off |
| create admin | — | `hdn-portal:32554ef1` | one-off, manual |
| demo data (optional) | — | `hdn-portal:32554ef1` | one-off, manual |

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
image:   hdn-portal:32554ef1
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
image:   hdn-portal:32554ef1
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
image:   hdn-portal:32554ef1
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
> correctly. Verified: 6056 static files collected, and
> `/static/bootstrap/css/bootstrap.css` returns 200 with 164 633 bytes.

### 2.6 One-off: create an administrator

Run **after** §2.7 if you load demo data (see the ordering warning there).

```sh
podman run --rm --network hdn-portal-net --env-file /data/hdn/portal.env \
  -v hdn-static:/data/pn-static -v hdn-media:/data/pn-media \
  -e DJANGO_SUPERUSER_PASSWORD='<password>' \
  hdn-portal:32554ef1 \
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
  hdn-portal:32554ef1 \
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
  hdn-portal:32554ef1 \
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

`MEDIA_X_ACCEL_ALIAS` must match the `location /protected/` block in
`nginx.conf`. If you change one, change the other.

### Reverse proxy and cookies

| Variable | Meaning | Value | Secret |
|---|---|---|---|
| `SECURE_PROXY_SSL_HEADER_NAME` | WSGI key naming the forwarded scheme | `HTTP_X_FORWARDED_PROTO` | no |
| `SECURE_PROXY_SSL_HEADER_VALUE` | value that means "client used https" | `https` | no |
| `CSRF_TRUSTED_ORIGINS` | scheme-qualified origins accepted on POST | `https://healthdatanexus.scinet.utoronto.ca` | no |
| `SESSION_COOKIE_SECURE` | mark the session cookie `Secure` | `True` | no |
| `SESSION_COOKIE_AGE` | session lifetime, seconds | `43200` | no |

`CSRF_TRUSTED_ORIGINS` is not optional here. Without it every POST fails
Django 4.2's CSRF origin check, because the browser sends
`Origin: https://healthdatanexus.scinet.utoronto.ca` while the request reaches
the app over plain HTTP. Verified: login works with it set, and a POST with no
token still returns 403, so the protection is intact.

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
| `ENABLE_SSO` | SAML/remote-user SSO | `False` |
| `ORCID_LOGIN_ENABLED` | ORCID login | `False` |
| `BLOCKED_REGIONS` | geographic blocking | empty |
| `GEOIP_PATH` | GeoIP2 database path | empty |
| `OIDC_RSA_KEY_FILE` | OIDC provider signing key | empty |
| `OIDC_ISS_ENDPOINT` | OIDC issuer | empty |
| `SENTRY_DSN` | Sentry (needs egress) | empty |

`ENABLE_CLOUD_RESEARCH_ENVIRONMENTS=False` is the switch the brief asked
about. Verified with the site running: the `environment` app is absent from
`INSTALLED_APPS` and `/environments/` is absent from the URL conf, and every
other page works. This is the seam the SciNet/Slurm integration will later
plug into.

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

Measured sizes after a demo-data install: static 124 MB (6056 files), media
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
  hdn-portal:32554ef1 python /code/physionet-django/manage.py shell -c \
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
3. **`manage.py check --deploy` reports four warnings**, all expected:
   `SECURE_HSTS_SECONDS` and `SECURE_SSL_REDIRECT` unset (TLS and redirection
   are SciNet's job, upstream of us), `CSRF_COOKIE_SECURE` unset (the session
   cookie is `Secure`; the CSRF cookie has to be readable by the form), and a
   `SECRET_KEY` length warning that applies only to the smoke-test key.
4. **No custom MIME types.** Production includes
   `deploy/common/etc/nginx/custom-mime.types`, which maps ~100 physiological
   data extensions to `application/octet-stream`. The pilot config omits it, so
   unusual extensions are served as nginx's default type. Harmless for
   browsing; add the file if raw-signal downloads misbehave.
5. **`loaddemo` has a latent bug**: its three-prompt confirmation path calls
   `sys.exit` without importing `sys`, so answering anything but `y` raises
   `NameError` instead of exiting cleanly. Only reachable outside a
   `development` environment. Not fixed — out of scope for this workstream.
6. **Podman-specific behaviour is unverified** throughout, as noted in §1:
   image load, Quadlet network aliases, and volume SELinux labelling on
   AlmaLinux (`:z`/`:Z` may be needed on the bind-mounted `nginx.conf`) were
   not exercised from this workstream.

---

## 9. Verification log

Run from a cold start on beyonder (Docker 29, x86_64) against
`hdn-portal:32554ef1`, following §7's order exactly: **26 of 26 checks passed.**

| Check | Result |
|---|---|
| `scinet-init.sh all` (migrate, compilestatic, collectstatic) | exit 0, 6056 static files |
| `loaddemo` | exit 0, 1688 objects + 49 MB media |
| `createsuperuser` + `is_superuser` grant | `is_staff True is_superuser True` |
| db / web / worker / nginx running | all `true` |
| `GET /ping/` | 200 |
| `GET /` | 200, 18 592 B |
| `GET /login/` | 200, 11 245 B |
| `GET /admin/login/` | 200 |
| `GET /static/bootstrap/css/bootstrap.css` | 200, 164 633 B (proves compilestatic ran) |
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
| memory, all four containers under load | db 38 MB + web 261 MB + worker 109 MB + nginx 8 MB = **~430 MB** |

The RAM headroom is the comfortable result: ~430 MB against 3.6 GB leaves room
for Postgres cache growth and real upload traffic without touching the uWSGI
sizing.
