# SciNet pilot — HealthDataNexus branding

Makes the SciNet-hosted portal look like production HealthDataNexus
(<https://healthdatanexus.ai/>). Three parts, in decreasing order of
surprise:

1. a **static overlay** in `physionet-django/static-scinet/`, built by
   `build-theme.sh` from this tree's files plus the recorded deltas in
   `patches/`, and selected at runtime by `THEME_STATIC_DIR=static-scinet`;
2. **theme colour environment variables**, read by `manage.py compilestatic`,
   which generate `bootstrap/css/bootstrap.css` and `custom/css/home.css`;
3. **branding environment variables** (site name, strapline, logos, footer
   text, social links), read by the settings and rendered into templates.

Nothing here is specific to SciNet: it is the HDN theme. The only
SciNet-specific thing is that it ships *in the image* instead of in a GCS
bucket.

---

## 1. Why the theme is not simply copied from production

The HDN theme is **not in this repository**. `static/custom/css/style.css`
here is upstream PhysioNet pink (`#DA1259`). What the live sites serve comes
from a GCS overlay bucket, `healthdatanexus-{prod,dev}-custom-statics`, whose
contents are copied over the `collectstatic` output into
`healthdatanexus-{env}-hdn-static` by a (suspended) CronJob.

That overlay **freezes whole files**. An upstream edit to a themed file is
silently reverted on the live sites — which is what broke `/console/` in
September 2026: the overlay still held a 2024 `console.css` with no
`.console-layout` rules, so the redesigned console templates rendered as a
bare bulleted list, and re-running `collectstatic` could not fix it because
the overlay copied the old file back on top.

So this overlay is not a copy of the bucket. Each themed CSS file is

    the current file in THIS tree  +  a small recorded delta

and `build-theme.sh` rebuilds it. After an upstream bump, re-run
`build-theme.sh`: `patch` either still applies (the delta was independent of
the change) or it fails loudly, which is the signal to look at the hunk.
`build-theme.sh --check` asserts the committed overlay is still what the
sources and patches produce; run it after any merge from upstream.

Verified 2026-10-27: every file this produces is **byte-identical** to what
`storage.googleapis.com/healthdatanexus-prod-hdn-static/` serves, and prod and
dev serve byte-identical overlays, so there is one theme and not two.

The split follows `build-wheels.sh` -> `docker/scinet-wheels/`: the generator
lives under `deploy/`, which `.dockerignore` excludes from the image and
`build-update-bundle.sh` excludes from a code overlay, and only its output is
committed somewhere that ships. So `deploy/` being stripped is the point, not
a problem — but it is also why the themed files themselves cannot live there.

---

## 2. What is in the overlay, and what deliberately is not

### Themed CSS — source + delta (`patches/`)

| Overlay path | Source in this tree | The delta |
|---|---|---|
| `custom/css/style.css` | `static/custom/css/style.css` | the real theme: `:root` vars (`--primary-color #337ab7`, `--secondary-color`/`--dark-primary-color #1E3765`, `--light-color #f8f8f8`, `--rose-100 #d8e4f4`), the `.modern-ui .banner` hero (650 px, blue gradient over `images/banner.png`, `!important`), header logo width `20rem`, `hr` colour, two nav fixes |
| `custom/css/footer.css` | `static/custom/css/footer.css` | `.blog-footer` → white on `#1E3765` |
| `console/css/console.css` | `console/static/console/css/console.css` | 4 hardcoded pink `rgba(218,18,89,…)` tints → `rgba(51,122,183,…)`, and `.modern-ui .btn-primary:hover` `#c01050` → `#1E3765` |

`console.css` is the one file the overlay takes from an **application's** own
static directory rather than from `static/`. That works because a
`STATICFILES_DIRS` entry is searched before any app's static directory, so the
overlay copy wins — see the `THEME_STATIC_DIR` block in `settings/base.py`.

`footer.css` styles `.blog-footer`, which **no template in this tree renders**
(the live footer is `templates/footer.html`, `.footer.secondary-bg`, coloured
from `style.css`). The delta is kept so the overlay matches production exactly
and so any page that still reaches for `.blog-footer` is themed, but it is
inert today.

### Pure assets — committed as files

No upstream counterpart exists to preserve, so these are just copies:
`logo_full_wide.svg` (320×52; **lives only at the static root**, there is no
repository path for it, which is why `collectstatic` on GCP never touches it),
`favicon.ico`, and the six themed sidebar icons
`images/icons/{admin,environments,events,logout,projects,settings}.png`.

### Deliberately NOT in the overlay

Each of these is in the live GCS overlay but does not belong here, and the
reason matters:

| File | Why not |
|---|---|
| `custom/css/physionet.css` | byte-identical to this tree's copy — the bucket holds an untouched upstream file. Nothing to theme. |
| `fonts/inter-local.css` | byte-identical to this tree's copy. |
| `images/banner.png` | byte-identical to this tree's copy (2 208 314 B). The hero already ships. |
| `images/icons/{github,x,linkedin}.png` | byte-identical to this tree's copies. |
| `bootstrap/css/bootstrap.css` | **generated** by `compilestatic` from the colour variables below. Putting it in the overlay would shadow the generated file — the exact clobber this design avoids. |
| `custom/css/home.css` | likewise generated. |
| `bootstrap/scss/_variables.scss` | the bucket copy replaces bootstrap's `$primary: $blue !default` line and seven siblings with literals. **Verified to be a no-op**: compiling with and without it produces byte-identical `bootstrap.css`, because every one of those variables reaches the stylesheets through `theme-color()`, which reads the `$theme-colors` map that `compilestatic` writes. It is a stale hand-edit from an older set of colour variables; reproducing it would be cargo cult. |
| `images/background.jpg` | referenced only by `.main-header` in `home.css`, and **no template in this tree renders `.main-header`** — confirmed against six production pages too. 947 KB of dead weight. |

**Never add `bootstrap/css/bootstrap.css` or `custom/css/home.css` to this
overlay.** Both are generated by `compilestatic` into
`physionet-django/static/`, and because the overlay is *prepended* to
`STATICFILES_DIRS` it wins — so shipping either one would shadow the generated
file and the colour variables below would silently stop having any effect.

---

## 3. Environment variables

### Theme colours — read by `manage.py compilestatic`, not by the settings

`compilestatic` writes `static/bootstrap/scss/theme.scss` from these and
compiles it to `bootstrap/css/bootstrap.css` and `custom/css/home.css`, so it
**must run before `collectstatic`** (`docker/scinet-init.sh static` already
does both, in that order). A value that is not exactly 7 characters makes it
fail with `CommandError`.

| Variable | Set to | Was |
|---|---|---|
| `DARK` | `#1E3765` | `#343A40` |
| `PRIMARY` | `#337ab7` | `#002A5C` |
| `SECONDARY` | `#6C757D` | `#6D247A` |
| `SUCCESS` | `#28A745` | `#8DBF2E` |
| `INFO` | `#17A2B8` | `#6FC7EA` |
| `WARNING` | `#FFC107` | `#F1C500` |
| `DANGER` | `#DC3545` | `#DC4633` |
| `LIGHT` | `#F8F9FA` | `#007FA3` |
| `GRADIENT_60` | `rgba(42, 47, 52, 0.6)` | unchanged |
| `GRADIENT_85` | `rgba(42, 47, 52, 0.85)` | unchanged |

Only `DARK` and `PRIMARY` actually differ from `compilestatic`'s own built-in
defaults; the other six were overridden to upstream PhysioNet values in
`env.example` and are being set back.

Evidence: production serves
`bootstrap/scss/theme.scss`, which `compilestatic` generates from exactly
these variables, containing `dark #1E3765`, `primary #337ab7`,
`secondary #6C757D`, `success #28A745`, `info #17A2B8`, `warning #FFC107`,
`danger #DC3545`, `light #F8F9FA`, and both gradients at `rgba(42, 47, 52, …)`.
With these values the compiled `bootstrap.css` is byte-identical to
production's.

> Note on the gradients. Production's served `home.css` shows
> `rgba(30, 55, 101, …)` — a blue gradient — while its `theme.scss` shows the
> grey defaults. That is the freeze again: the `home.css` in the bucket is a
> frozen artefact from when the gradient variables were blue, and the
> variables have since gone back to the defaults. The gradient only ever
> appears in `.main-header`, which nothing renders, so the defaults are the
> faithful choice and they make `bootstrap.css` match.

### The overlay switch

| Variable | Set to | Notes |
|---|---|---|
| `THEME_STATIC_DIR` | `static-scinet` | path relative to `physionet-django/`. Unset elsewhere, so GCP deploys collect exactly the repository defaults and are unaffected. |

### Branding strings and logos

All read by `physionet/settings/base.py` and passed to templates by
`physionet/context_processors.py`. Values verified against production's
rendered HTML.

| Variable | Set to | Was | Where it shows |
|---|---|---|---|
| `SITE_NAME` | `Health Data Nexus` | `HealthDataNexus` | `<title>`, footer heading, logo `alt`, 98 templates |
| `STRAPLINE` | `Transforming health through AI` | `Health data sharing for Canadian researchers` | the home hero `<h1>` |
| `SITE_DESCRIPTION` | *(empty)* | `A platform for discovering, sharing and analysing health datasets.` | the paragraph under the hero heading — production renders it empty |
| `SITE_HEADER_LOGO` | `logo_full_wide.svg` | `images/physionet-logo.svg` | the navbar logo. Resolves to the static **root**, which is where the file is. |
| `SITE_FOOTER_LOGO` | *(empty)* | `images/physionet-logo-white.svg` | production sets no footer logo, so `footer.html` falls back to `<h1>{{ SITE_NAME }}</h1>` |
| `FOOTER_MANAGED_BY` | `Temerty Centre for AI Research and Education in Medicine` | `T-CAIREM` | first footer line |
| `FOOTER_SUPPORTED_BY` | `Supported by the Temerty Foundation through a transformational gift` | `SciNet` | second footer line |
| `FOOTER_ACCESSIBILITY_PAGE` | `https://www.utoronto.ca/accessibility` | unset | footer "Accessibility" |
| `GITHUB_LINK` | `https://github.com/T-CAIREM` | unset | footer icon |
| `X_LINK` | `https://x.com/UofT_TCAIREM` | unset | footer icon |
| `LINKEDIN_LINK` | `https://ca.linkedin.com/company/tcairem` | unset | footer icon |
| `FACEBOOK_LINK` | *(empty)* | unset | production shows no Facebook icon |
| `TERMS_AND_CONDITIONS_LINK` | *(empty)* | unset | production shows no Terms link |
| `PRIVACY_POLICY_URL` | *(empty, for now)* | unset | see below |

**These six must be set explicitly, even to empty.** They are declared
`config('…', cast=str, default=None)`, and python-decouple applies the cast to
the default, so an *unset* variable becomes the **string `"None"`** — truthy.
The live SciNet footer today renders six links pointing at `href="None"`:
GitHub, X, LinkedIn, Facebook, Terms & Conditions and Privacy Policy. Setting
them to empty strings is what hides the two production does not show.

`PRIVACY_POLICY_URL`: production points at
`https://healthdatanexus.ai/about/privacy/`. On SciNet that page is a 404 (it
is database content, see below), so this is left empty — which hides the
link — until the page exists; then set it to
`https://healthdatanexus.scinet.utoronto.ca/about/privacy/`.

---

## 4. What needs database content, not code

Out of scope here, listed so nobody looks for it in a stylesheet:

| What | Where it comes from | Production has | SciNet has |
|---|---|---|---|
| Navbar + footer "Explore" links | `physionet.models.FrontPageButton` rows (`FRONT_PAGE_BUTTONS`) | "Start Here" → `/about/start/`, "Data" → `/content/` | none, so the navbar "Explore" popup and the footer "Explore" column render empty |
| Home-page news carousel | `front_page_banner` news items | 10 posts | demo data |
| `/about/privacy/` | a static/about page record | 200 | 404 |

The home hero's heading comes from `STRAPLINE`, not from the database. Its
background comes from `style.css` (`banner.png`), which overrides the inline
`banner.webp` in `templates/home.html` because the overlay rule carries
`!important` — that is true on production too.

---

## 5. Rebuilding

```sh
deploy/scinet/theme/build-theme.sh          # rebuild static-scinet/
deploy/scinet/theme/build-theme.sh --check  # assert it is in step; use after a merge
```

Both are offline and touch nothing outside `physionet-django/static-scinet/`.
