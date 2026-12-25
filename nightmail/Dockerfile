# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

ARG BUILD_FROM=ghcr.io/home-assistant/base:3.24
# Pinned upstream commit (anomalyco/nightmail, `production` branch). Bump deliberately.
ARG NIGHTMAIL_REF=22c84481eca6351ff7ad7ae56e3fcac5a8528683

# ---------------------------------------------------------------------------
# Upstream source, fetched by BuildKit (no git binary in any image).
# ---------------------------------------------------------------------------
FROM scratch AS src
ARG NIGHTMAIL_REF
ADD https://github.com/anomalyco/nightmail.git#${NIGHTMAIL_REF} /

# ---------------------------------------------------------------------------
# Build stages, mirroring upstream's api/Dockerfile (there the build context
# was the repo root; here every path comes from the `src` stage).
# Builder image pinned by digest exactly as upstream does.
# ---------------------------------------------------------------------------
FROM oven/bun:1.3.14-alpine@sha256:5acc90a93e91ff07bf72aa90a7c9f0fa189765aec90b47bdbf2152d2196383c0 AS bun

FROM bun AS api-source
WORKDIR /src/api
COPY --from=src /api/package.json /api/bun.lock ./
RUN bun install --frozen-lockfile
COPY --from=src /api/src ./src
COPY --from=src /api/generated ./generated

FROM api-source AS dashboard
# The dashboard's vite config reads NIGHTMAIL_BUILD_SHA, so no .git is needed.
ARG NIGHTMAIL_REF
ARG NIGHTMAIL_BUILD_SHA=${NIGHTMAIL_REF}
ENV NIGHTMAIL_BUILD_SHA=${NIGHTMAIL_BUILD_SHA}
WORKDIR /src/app
COPY --from=src /app/package.json /app/bun.lock ./
RUN bun install --frozen-lockfile
COPY --from=src /app/ ./
COPY --from=src /api/openapi.json /src/api/openapi.json
COPY --from=src /docs/ /src/docs/
RUN bun run build

FROM api-source AS build
COPY --from=src /api/tsconfig*.json /api/worker-configuration.d.ts ./
RUN bun run build

FROM bun AS production-deps
WORKDIR /app
COPY --from=src /api/package.json /api/bun.lock ./
RUN bun install --frozen-lockfile --production

# ---------------------------------------------------------------------------
# Final image: Home Assistant base (s6-overlay /init stays the entrypoint).
# ---------------------------------------------------------------------------
FROM ${BUILD_FROM}

# The Home Assistant builder passes BUILD_VERSION (the app version); a plain `docker build` leaves it empty. Docker
# counts every ARG declared before a RUN in that RUN's cache key, so a new app version re-runs the `apk add` below and
# installs the packages Alpine has then, instead of reusing the layer cached by the previous release.
ARG BUILD_VERSION

# postgresql17-contrib is required: migration 065 runs CREATE EXTENSION pg_trgm.
RUN apk add --no-cache nodejs postgresql17 postgresql17-contrib garage jq \
    && addgroup -S -g 10001 nightmail \
    && adduser -S -D -H -u 10001 -h /nonexistent -s /sbin/nologin -G nightmail nightmail

# Layout is import.meta.url-relative, so it must be exactly this. Readable by
# `nightmail`, not writable (root-owned). No USER is set: s6 needs root, and
# the runtime scripts drop privileges per service.
COPY --from=build           --chmod=u=rwX,go=rX /src/api/dist       /opt/nightmail/dist
COPY --from=dashboard       --chmod=u=rwX,go=rX /src/app/dist       /opt/nightmail/public
COPY --from=src             --chmod=u=rwX,go=rX /api/migrations     /opt/nightmail/migrations
COPY --from=build           --chmod=u=rwX,go=rX /src/api/generated  /opt/nightmail/generated
COPY --from=src             --chmod=u=rwX,go=rX /api/package.json   /opt/nightmail/package.json
# Upstream's MIT license text, which its terms require to accompany the code (documented in NOTICE.md).
COPY --from=src             --chmod=u=rwX,go=rX /LICENSE            /opt/nightmail/LICENSE
# NOTICE.md lists the third-party software in the image; the AGPL-3.0 text is Garage's license (see NOTICE.md).
COPY                        --chmod=u=rwX,go=rX NOTICE.md                /opt/nightmail/NOTICE.md
COPY                        --chmod=u=rwX,go=rX licenses/AGPL-3.0.txt    /opt/nightmail/licenses/AGPL-3.0.txt
COPY --from=production-deps --chmod=u=rwX,go=rX /app/node_modules   /opt/nightmail/node_modules

WORKDIR /opt/nightmail
ENV NODE_ENV=production
# s6 stops services in parallel for at most this long (default 3 s). Postgres and
# Garage wait for the API/worker to drain first, which needs more time.
ENV S6_SERVICES_GRACETIME=40000

# s6 services and init scripts.
COPY rootfs /

EXPOSE 8787

# Docker health state for the Supervisor (it replaces the obsolete `watchdog:` URL in config.yaml).
# /health/ready is 200 only when the API is up and can reach the database (503 otherwise); curl -f
# turns anything but 2xx into a failure. start-period 300s: a slow first start on weak hardware
# (about 450 migrations) is never counted as a failure; start-interval 5s: checks run every 5 s
# inside the start period, so the app turns healthy within seconds of becoming ready;
# 3 retries x 30s: a transient database hiccup does not mark the app unhealthy.
HEALTHCHECK --interval=30s --timeout=10s --start-period=300s --start-interval=5s --retries=3 CMD curl -fsS -o /dev/null http://127.0.0.1:8787/health/ready || exit 1

ARG NIGHTMAIL_REF
# The licenses label is an SPDX expression for the software NOTICE.md lists: this packaging, Nightmail, Node.js and jq
# (MIT), Garage (AGPL-3.0-only), PostgreSQL (PostgreSQL) and the Home Assistant base image (Apache-2.0). NOTICE.md does
# not itemise every Alpine package.
LABEL \
    org.opencontainers.image.title="Home Assistant App: Nightmail" \
    org.opencontainers.image.description="Nightmail (self-hosted Amazon SES email platform) with built-in PostgreSQL and Garage S3 storage." \
    org.opencontainers.image.source="https://github.com/thatguycleeb/nightmail-hassio" \
    org.opencontainers.image.licenses="MIT AND AGPL-3.0-only AND PostgreSQL AND Apache-2.0" \
    io.nightmail-hassio.upstream.source="https://github.com/anomalyco/nightmail" \
    io.nightmail-hassio.upstream.revision="${NIGHTMAIL_REF}"
