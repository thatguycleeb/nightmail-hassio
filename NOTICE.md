# Third-party software

The packaging in this repository (the Dockerfile, scripts, documentation and tests) is under the MIT license in
`LICENSE`. The container image built from it also contains software from other projects. They keep their own
licenses. This page lists them. It is a plain list of what was read from the sources named below, not legal advice.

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
Versions change when the image is rebuilt.

| Package | Version | License (as recorded by Alpine) |
| --- | --- | --- |
| nodejs | 24.24.0-r0 | MIT |
| postgresql17 | 17.12-r0 | PostgreSQL |
| postgresql17-contrib | 17.12-r0 | PostgreSQL |
| garage | 2.3.0-r0 | AGPL-3.0 |
| jq | 1.8.2-r0 | MIT |

Garage (the S3-compatible object store, https://garagehq.deuxfleurs.fr) is licensed under the GNU Affero General Public
License v3.0. This repository does not modify it: the image uses Alpine's package as it is, and its source is available from
Alpine (https://gitlab.alpinelinux.org/alpine/aports, directory `community/garage`) and from the Garage project.

The packages above pull in further Alpine packages (for example `postgresql17-client` and `postgresql-common`). To list
the license of every package in an image, run:

    docker run --rm --entrypoint sh <image> -c 'grep -E "^(P|L):" /lib/apk/db/installed'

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
