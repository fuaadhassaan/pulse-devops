# syntax=docker/dockerfile:1.12
#
# Two stages:
#   deps    - full Node image, installs production dependencies only
#   runtime - distroless Node: no shell, no package manager, runs as UID 65532
#
# Both bases are pinned by multi-arch index digest, so a rebuild is reproducible
# and a re-pushed upstream tag cannot change what we ship. Dependabot bumps them.
ARG BUILD_IMAGE=node:24.24.0-trixie-slim@sha256:dba4ec110a0d6a2f5c030319586a231e634325e344b80577e25f9cbf303aa6f7
ARG RUNTIME_IMAGE=gcr.io/distroless/nodejs24-debian13:nonroot@sha256:5fdb66b60fd1637afb585b529db7d4a3c58df77d6deecae93e6fb918844497fe

# ---------------------------------------------------------------------------
# deps: runs on the build machine's native platform ($BUILDPLATFORM) even for a
# cross-arch build. That is safe only because every dependency is pure
# JavaScript (no native addons, install scripts are disabled). If a native
# module is ever added, drop the --platform flag.
# Debian (glibc) is used rather than Alpine (musl) to match the runtime libc.
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM ${BUILD_IMAGE} AS deps
WORKDIR /app
COPY app/package.json app/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --ignore-scripts --no-audit --no-fund

# ---------------------------------------------------------------------------
# runtime
# ---------------------------------------------------------------------------
FROM ${RUNTIME_IMAGE} AS runtime

ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG SOURCE_URL=https://github.com/fuaadhassaan/pulse-devops

LABEL org.opencontainers.image.title="pulse" \
      org.opencontainers.image.description="Small HTTP service with health, metrics and structured logs" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="${SOURCE_URL}" \
      org.opencontainers.image.url="${SOURCE_URL}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.authors="Fuad Hasan" \
      org.opencontainers.image.base.name="gcr.io/distroless/nodejs24-debian13:nonroot"

ENV NODE_ENV=production \
    PORT=8080 \
    APP_VERSION=${APP_VERSION}

WORKDIR /app

# Files stay owned by root and are only readable by the app user: the process
# cannot modify its own code, which also makes a read-only root filesystem trivial.
COPY --from=deps /app/node_modules ./node_modules
COPY app/package.json ./package.json
COPY app/src ./src

# Numeric UID so Kubernetes `runAsNonRoot` can verify it without reading /etc/passwd.
USER 65532:65532

EXPOSE 8080

# No curl/wget in distroless; the check is a small Node script (exit 0/1).
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["/nodejs/bin/node", "src/healthcheck.js"]

# Distroless ENTRYPOINT is already the node binary; node is PID 1 and receives
# SIGTERM directly, so graceful shutdown works without an init wrapper.
CMD ["src/index.js"]
