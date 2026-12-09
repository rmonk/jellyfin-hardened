# check=skip=InvalidDefaultArgInFrom

# Hardened Jellyfin image: upstream's official image for the same release (pinned by digest), with
# current Debian packages and the server rebuilt from the release tag with the newest .NET SDK of
# its channel. Upstream publishes the server self-contained, so the .NET and ASP.NET Core runtime
# is bundled into /jellyfin and only changes when Jellyfin releases; rebuilding brings it to the
# current patch. Everything else is upstream's: the web client (/jellyfin/jellyfin-web),
# jellyfin-ffmpeg, the Intel/Mali GPU runtimes, jemalloc, env, entrypoint, volumes and health check.
#
# Build context: build/src (jellyfin source at the tag + this file), prepared by scripts/prepare.sh.
# Build args come from build/build-args. No defaults on purpose: the bases must be the digest-pinned
# refs from build/build-args, and a build without them should fail (line 1 silences BuildKit's
# warning about exactly this).
ARG SDK_IMAGE
ARG UPSTREAM_IMAGE

FROM ${SDK_IMAGE} AS server
ARG JELLYFIN_VERSION
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
WORKDIR /src
COPY . .
# Same flags as upstream (jellyfin-packaging docker/Dockerfile, amd64 only here).
RUN dotnet publish Jellyfin.Server --arch x64 --configuration Release \
      --output=/server --self-contained \
      -p:DebugSymbols=false -p:DebugType=none \
 && test -x /server/jellyfin \
 && grep -qF "\"Jellyfin.Controller/${JELLYFIN_VERSION}\"" /server/jellyfin.deps.json \
 && grep -oE '"runtimepack\.Microsoft\.AspNetCore\.App\.Runtime\.linux-x64/[0-9.]+"' /server/jellyfin.deps.json

FROM ${UPSTREAM_IMAGE}
ARG UPSTREAM_VERSION
ARG JELLYFIN_VERSION
ARG UPSTREAM_DIGEST
ARG UPSTREAM_SHA
ARG PACKAGING_TAG
ARG HARDENED_VERSION=dev
ARG HARDENED_SOURCE=

USER root
# Anchors: the image must still be laid out the way this overlay assumes (server + web in
# /jellyfin, started by /jellyfin/jellyfin) and be the same release as the source. Then upgrade
# Debian and drop upstream's server files, keeping only the web client.
RUN set -eu; \
    test -x /jellyfin/jellyfin; \
    test -f /jellyfin/jellyfin-web/index.html; \
    grep -qF "\"Jellyfin.Controller/${JELLYFIN_VERSION}\"" /jellyfin/jellyfin.deps.json; \
    test -x /usr/lib/jellyfin-ffmpeg/ffmpeg; \
    apt-get update; \
    apt-get -y --no-install-recommends dist-upgrade; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*; \
    find /jellyfin -mindepth 1 -maxdepth 1 ! -name jellyfin-web -exec rm -rf {} +
COPY --from=server /server /jellyfin

LABEL org.opencontainers.image.title="jellyfin (hardened)" \
      org.opencontainers.image.version="${HARDENED_VERSION}" \
      org.opencontainers.image.source="${HARDENED_SOURCE}" \
      org.opencontainers.image.description="Jellyfin ${UPSTREAM_VERSION}: official image with current Debian and the server rebuilt with the current .NET runtime" \
      org.opencontainers.image.licenses="GPL-2.0-only" \
      org.jellyfin-hardened.upstream-version="${UPSTREAM_VERSION}" \
      org.jellyfin-hardened.upstream-digest="${UPSTREAM_DIGEST}" \
      org.jellyfin-hardened.upstream-revision="${UPSTREAM_SHA}" \
      org.jellyfin-hardened.packaging-tag="${PACKAGING_TAG}"
