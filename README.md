# Nightmail app repository for Home Assistant

An unofficial Home Assistant app repository (apps were called add-ons in older versions) with one app:
`nightmail`, which packages [Nightmail](https://github.com/anomalyco/nightmail), a self-hosted email platform for
Amazon SES (transactional email, campaigns, inbound mail, a web dashboard and an API). One app runs everything:
the Nightmail API and dashboard, its background worker, PostgreSQL 17 and Garage (S3-compatible storage).

This repository is not affiliated with the Nightmail authors or with the Home Assistant project.

## Status

As of 2026-12-27 nothing has been tested on a real Home Assistant Supervisor or with a real OIDC sign-in provider.
Version 0.1.0 of the container image was published on 2026-12-26 as `ghcr.io/thatguycleeb/app-nightmail`: one
multi-arch image for `amd64` and `aarch64`, in public packages (see the Packages of this repository on GitHub; the
publishing steps are in [`PUBLISHING.md`](PUBLISHING.md)). Its keyless Cosign signatures were verified on 2026-12-27
against the signer `build-app.yaml` on `main` of this repository.

- Verified: building the image and running it with an automated suite of several hundred checks (first start,
  restarts, ordered shutdown, secrets handling, the sign-in setup helpers, option validation, the database, S3
  storage and the health endpoints), on a local Docker host and on GitHub's build runner (both amd64).
- Not verified: signing in with a real OIDC issuer, the real Supervisor (options, the Docker health state and the Watchdog switch, cold backups, restore,
  updates), running on `aarch64` (it is built and published, but no test has started it), slow hardware, and any
  real or simulated mail sending.

The full list is in the section "What has and has not been verified" of [`nightmail/DOCS.md`](nightmail/DOCS.md).

## Add the repository to Home Assistant

The repository is public. You need administrator rights and Home Assistant Operating System.

1. Go to **Settings** > **Apps** > **Install app**.
2. Select **Menu** (three dots) > **Repositories** > **Add**.
3. Enter `https://github.com/thatguycleeb/nightmail-hassio` and select **Add**.
4. Find **Nightmail** in the app store.

There is also a [My Home Assistant link](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fthatguycleeb%2Fnightmail-hassio)
(the `supervisor_add_addon_repository` redirect with a `repository_url`) that opens the same dialog with the address filled in.

An app can access your system and your data, so add only repositories you trust. Before installing, read
[`nightmail/DOCS.md`](nightmail/DOCS.md): the app needs a public HTTPS address in front of port 8787 and an OIDC
client at a sign-in provider, and it has no Home Assistant sidebar panel.

## Build and test locally

Prerequisites: Docker with BuildKit (`docker buildx`) and network access (the Dockerfile fetches the pinned upstream
source and the base images), `python3` with PyYAML, and about 10 minutes for the full suite. All values in the tests
are fake, and no mail is sent.

    BUILD=1 tests/smoke.sh               # build nightmail-hassio:phase3 (amd64) and run the whole suite
    python3 -I tests/check-config.py     # config.yaml against the Supervisor's option rules, and the image name
    python3 -I tests/check-docs.py       # DOCS.md, README.md, CHANGELOG.md and translations against the sources
    python3 -I tests/check-repo.py       # the repository metadata and the GitHub workflows
    python3 -I tests/check-repo-selftest.py   # proves check-repo.py fails on each deliberate breakage (needs git)

The suite's default image tag is `nightmail-hassio:phase3`, a name from the development phases; set `IMAGE=...` to use
another tag, and `NM_SMOKE_PORT_A` / `NM_SMOKE_PORT_B` if its default host ports (18787, 18788) are taken.
To build the image only: `docker buildx build --platform linux/amd64 --load -t nightmail-hassio:local nightmail`.

`tools/make-icons.py` redraws `nightmail/icon.png` and `nightmail/logo.png` (needs Pillow and the Noto Sans Bold font).

## Layout

    repository.yaml     repository name, address and maintainer, read by Home Assistant
    nightmail/          the app: config.yaml, Dockerfile, DOCS.md, README.md, CHANGELOG.md, translations/,
                        icon.png, logo.png, rootfs/ (s6 services and init scripts), NOTICE.md (licenses of the
                        software the image contains; also in the image), licenses/AGPL-3.0.txt (Garage's license)
    tests/              smoke.sh (Docker suite), check-config.py, check-docs.py, check-repo.py,
                        check-repo-selftest.py (breaks a copy of the tree on purpose and requires check-repo.py to
                        fail), helper scripts
    tools/              make-icons.py
    .github/            workflows (builder, build-app, ci, lint) and dependabot.yml
    PUBLISHING.md       maintainer runbook for the first publish, releases, upstream bumps and rollback
    LICENSE             MIT license of this repository

## License and credit

The packaging in this repository (Dockerfile, scripts, documentation, tests, artwork) is released under the MIT
license in [`LICENSE`](LICENSE).

Nightmail itself is the work of its upstream authors and is MIT licensed (copyright Anomaly Innovations, Inc.).
The image builds it from one pinned upstream commit without changes to its source, and carries upstream's license
text at `/opt/nightmail/LICENSE`. The other software in the image (the Home Assistant base image, Node.js,
PostgreSQL, Garage, jq) keeps its own license: see [`nightmail/NOTICE.md`](nightmail/NOTICE.md). Note that Garage is AGPL-3.0.
