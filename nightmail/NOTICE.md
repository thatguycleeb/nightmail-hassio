# Third-party software

The packaging in this repository (the Dockerfile, scripts, documentation and tests) is under the MIT license in the
`LICENSE` file at the root of the repository (https://github.com/thatguycleeb/nightmail-hassio). The container image built
from it also contains software from other projects. They keep their own licenses. This page lists them. It is a plain list
of what was read from the sources named below, not legal advice.

The image carries this page at `/opt/nightmail/NOTICE.md`, upstream Nightmail's license text at `/opt/nightmail/LICENSE`
and the text of the GNU Affero General Public License v3.0 (Garage's license, see below) at
`/opt/nightmail/licenses/AGPL-3.0.txt`. The `org.opencontainers.image.licenses` label of the image is the SPDX expression
`MIT AND AGPL-3.0-only AND PostgreSQL AND Apache-2.0`, which names the licenses of the software listed on this page (it
does not itemise every Alpine package).

## Nightmail (upstream)

- Project: Nightmail, https://github.com/anomalyco/nightmail
- License: MIT, "Copyright (c) 2026 Anomaly Innovations, Inc." (the `LICENSE` file of that repository at the pinned commit)
- Pinned commit: `22c84481eca6351ff7ad7ae56e3fcac5a8528683` (the `NIGHTMAIL_REF` build argument in `nightmail/Dockerfile`)
- The image builds Nightmail from that commit and does not modify its source. Upstream's license text is copied into the
  image at `/opt/nightmail/LICENSE`.

## Home Assistant base image

- Image: `ghcr.io/home-assistant/base:3.24`, built from https://github.com/home-assistant/docker-base
  (Apache License 2.0, according to the `LICENSE` file of that repository). It is Alpine Linux 3.24 (3.24.4 when this
  page was written) with the s6-overlay init system and the bashio helper library added.
- s6-overlay, bashio and the Alpine packages that come with the base image have their own licenses. This page does not
  list them one by one.

## Packages the image installs with apk

The Dockerfile runs `apk add nodejs postgresql17 postgresql17-contrib garage jq`. The license identifiers below are
copied from the `L:` lines of `/lib/apk/db/installed` in the image built on 2026-12-25 (Alpine's own package metadata).
Every release rebuilds the image and installs these packages from Alpine's repository as it is at that time (the
Dockerfile declares `ARG BUILD_VERSION` before the `apk add`, so a new app version never reuses a cached package layer),
so the versions in the table are those of the 2026-12-25 build and change from release to release.

| Package | Version | License (as recorded by Alpine) |
| --- | --- | --- |
| nodejs | 24.24.0-r0 | MIT |
| postgresql17 | 17.12-r0 | PostgreSQL |
| postgresql17-contrib | 17.12-r0 | PostgreSQL |
| garage | 2.3.0-r0 | AGPL-3.0 |
| jq | 1.8.2-r0 | MIT |

The packages above pull in further Alpine packages (for example `postgresql17-client` and `postgresql-common`). To list
the license of every package in an image, run:

    docker run --rm --entrypoint sh <image> -c 'grep -E "^(P|L):" /lib/apk/db/installed'

### Garage (AGPL-3.0)

Garage (the S3-compatible object store, https://garagehq.deuxfleurs.fr) is licensed under the GNU Affero General Public
License v3.0 (Alpine records `AGPL-3.0`; the `LICENSE` file of the Garage repository at the tag below is the AGPL version 3
text). This repository does not modify it: the image installs Alpine's package with `apk add garage` and uses the binary
as it is (no patches, no rebuild, no replaced file). The license text is in the image at
`/opt/nightmail/licenses/AGPL-3.0.txt`; it is the `LICENSE` file of the Garage `v2.3.0` tag (sha256
`0d96a4ff68ad6d4b6f1f30f713b18d5184912ba8dd389f86aa7710db079abcb0`), and the same file is in this repository at
`nightmail/licenses/AGPL-3.0.txt`.

Where the source of the installed version (2.3.0-r0, Alpine 3.24) can be fetched. All of these were read on 2026-12-25:

- Alpine's package recipe, branch `3.24-stable` of https://gitlab.alpinelinux.org/alpine/aports, directory
  `community/garage`. Its `APKBUILD` has `pkgver=2.3.0`, `pkgrel=0`, `license="AGPL-3.0"`, and fetches
  `https://github.com/deuxfleurs-org/garage/archive/v$pkgver/garage-$pkgver.tar.gz`, with the sha512 `f0a1bd730e02...77419e3`
  (the full value is in the APKBUILD; the tarball downloaded from that URL on 2026-12-25 has exactly this sha512). The
  recipe's other files (`garage.toml`, `garage.initd`, `garage.confd`) are in the same directory. The raw recipe:
  https://gitlab.alpinelinux.org/alpine/aports/-/raw/3.24-stable/community/garage/APKBUILD.
  (The `master` branch has a newer Garage version, 2.6.0 on 2026-12-25, so the branch name matters.)
- The upstream project at the tag `v2.3.0`: the Garage project's main repository is https://git.deuxfleurs.fr/Deuxfleurs/garage
  (the GitHub copy says so in its description) and it is mirrored at https://github.com/deuxfleurs-org/garage, which is
  where the Alpine recipe fetches the tarball. The tag `v2.3.0` exists in both and points to commit
  `7b119c0b4fa58ab3cb6d5db435fe52d990f6a7aa`.

## npm dependencies and the dashboard

The production npm dependencies of Nightmail are installed in `/opt/nightmail/node_modules` inside the image. Each package
carries its own license in its own folder. They are not itemised here. The dashboard in `/opt/nightmail/public` is built
from upstream's front-end source, so it may contain code from that project's front-end dependencies. Those licenses are not
itemised here either.

## Build-only tools

The Dockerfile builds Nightmail in an `oven/bun` image and fetches its source with BuildKit. Neither is part of the published
image.

## Artwork

`nightmail/icon.png` and `nightmail/logo.png` are original artwork drawn by `tools/make-icons.py` for this repository
and are covered by the repository's MIT license. They do not use any upstream branding. The word in `logo.png` is set in
Noto Sans Bold (licensed OFL-1.1-no-RFN according to the Arch Linux package metadata); the font is not distributed here.
