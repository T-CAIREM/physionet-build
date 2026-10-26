# Wheel drop directory

Every `.whl` and `.tar.gz` in this directory is installed into the SciNet
image by `deploy/scinet/Dockerfile`, with `pip install --no-index
--find-links`. An empty directory is fine — the build skips the step.

It exists because the SciNet VM has no internet egress, so any Python package
the portal needs beyond `pyproject.toml` has to arrive as a file.

Two things use it:

1. **`scinet-research-environment`** (the Slurm research-environment app),
   which is deliberately not in `pyproject.toml`: only this deployment
   installs it. Build it from the sibling submodule with
   `deploy/scinet/build-wheels.sh`,
   which writes here.

2. **Offline updates on the VM.** The same `--no-index --find-links` pattern
   layers a new package onto an already-loaded image without re-shipping the
   whole thing. See "Offline updates" in `deploy/scinet/RUNTIME.md`.

This directory lives under `docker/` rather than next to the Dockerfile
because `.dockerignore` excludes `deploy/` wholesale *and* excludes any
directory named `wheels` (`**/wheels/`), so neither location worked.

Wheels are **not committed** (see `.gitignore` here): they are build outputs,
and a clean checkout should not carry binaries. A build from a clean checkout
therefore produces an image *without* `scinet_environment`, which is correct
as long as `ENABLE_LOCAL_RESEARCH_ENVIRONMENTS` stays off.

Because `--no-index` is used, a package's dependencies must be in here too.
`pip download <pkg>` on a machine with internet collects the whole tree.
