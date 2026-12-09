#!/usr/bin/env bash
# Set up the hardened build context for Jellyfin at the pinned upstream version.
# Result: build/src (Docker context: jellyfin server source at the release tag + Dockerfile.hardened)
# and build/build-args (KEY=VALUE lines for --build-arg).
#
# The image is upstream's official image (pinned by digest, for its web client, jellyfin-ffmpeg,
# GPU drivers and runtime layout) with the server rebuilt from source using the newest .NET SDK
# for the release's framework, so the self-contained .NET/ASP.NET Core runtime it bundles is
# current. That depends on how upstream builds its image; the anchors below are read from
# jellyfin-packaging at the tag that built this release, and fail the build if it changed.
#
# Usage: scripts/prepare.sh [upstream-version]   (default: contents of UPSTREAM_VERSION)
# Needs: git, curl, jq.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
ref="${1:-$(tr -d '[:space:]' < "$root/UPSTREAM_VERSION")}"
src="$root/build/src"
pkg="$root/build/packaging"
server_repo="${UPSTREAM_REPO:-https://github.com/jellyfin/jellyfin.git}"
packaging_repo="${PACKAGING_REPO:-https://github.com/jellyfin/jellyfin-packaging.git}"
image_repo="${UPSTREAM_IMAGE_REPO:-jellyfin/jellyfin}"

fail() { echo "prepare: $*" >&2; echo "prepare: upstream changed how it builds its image; review overlay/Dockerfile." >&2; exit 1; }

rm -rf "$root/build"
mkdir -p "$root/build"

# Server source at the release tag.
git clone --quiet --depth 1 --branch "v$ref" "$server_repo" "$src" 2>/dev/null
sha="$(git -C "$src" rev-parse HEAD)"
echo "prepare: jellyfin v$ref @ ${sha:0:12}"
rm -rf "$src/.git" "$src/.github"

# jellyfin-packaging tags each build as v<version>-<timestamp>; use the newest for this release.
pkg_tag="$(git ls-remote --tags --refs "$packaging_repo" "v$ref-*" | sed 's#.*refs/tags/##' | sort -V | tail -1)"
[ -n "$pkg_tag" ] || { echo "prepare: no jellyfin-packaging tag for v$ref" >&2; exit 1; }
git clone --quiet --depth 1 --branch "$pkg_tag" "$packaging_repo" "$pkg" 2>/dev/null
echo "prepare: jellyfin-packaging $pkg_tag"

need() {  # need <description> <file> <extended regex>: must occur exactly once
  local n
  [ -f "$2" ] || fail "anchor '$1': ${2#"$root/"} is missing"
  n="$(grep -cE -e "$3" "$2" || true)"
  [ "$n" = 1 ] || fail "anchor '$1' matched $n times in ${2#"$root/"} (expected 1)"
}
df="$pkg/docker/Dockerfile"
need "server publish command"      "$df" '^RUN dotnet publish Jellyfin\.Server --arch \$\{DOTNET_ARCH\} --configuration \$\{CONFIG\} \\$'
need "self-contained, no symbols"  "$df" '--self-contained \\$'
need "server copied to /jellyfin"  "$df" '^COPY --from=server /server /jellyfin$'
need "web copied into /jellyfin"   "$df" '^COPY --from=web /web /jellyfin/jellyfin-web$'
need "entrypoint"                  "$df" '^ENTRYPOINT \["/jellyfin/jellyfin"\]$'
asm="$(sed -nE 's/^\[assembly: AssemblyVersion\("([0-9.]+)"\)\]$/\1/p' "$src/SharedVersion.cs")"
[ "$asm" = "$ref" ] || [ "$asm" = "$ref.0" ] || fail "SharedVersion.cs has version '$asm', expected $ref"
need "server project"              "$src/Jellyfin.Server/Jellyfin.Server.csproj" '<OutputType>Exe</OutputType>'

# SDK channel from the release's global.json (e.g. 10.0.0 -> 10.0), newest image in that channel.
sdk_ver="$(jq -r .sdk.version "$src/global.json")"
channel="$(cut -d. -f1-2 <<<"$sdk_ver")"
[[ "$channel" =~ ^[0-9]+\.[0-9]+$ ]] || fail "could not read the SDK version from global.json ($sdk_ver)"
sdk_digest="$(curl -fsSI \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://mcr.microsoft.com/v2/dotnet/sdk/manifests/$channel" \
  | tr -d '\r' | sed -nE 's/^docker-content-digest: *(sha256:[0-9a-f]{64})$/\1/Ip')"
[ -n "$sdk_digest" ] || { echo "prepare: could not resolve mcr.microsoft.com/dotnet/sdk:$channel" >&2; exit 1; }
echo "prepare: sdk mcr.microsoft.com/dotnet/sdk:$channel@$sdk_digest (global.json: $sdk_ver)"

# Upstream's official image for the same release.
token="$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$image_repo:pull" | jq -r .token)"
digest="$(curl -fsSI -H "Authorization: Bearer $token" \
  -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/$image_repo/manifests/$ref" \
  | tr -d '\r' | sed -nE 's/^docker-content-digest: *(sha256:[0-9a-f]{64})$/\1/Ip')"
[ -n "$digest" ] || { echo "prepare: could not resolve docker.io/$image_repo:$ref" >&2; exit 1; }
echo "prepare: base docker.io/$image_repo:$ref@$digest"

cp "$root/overlay/Dockerfile" "$src/Dockerfile.hardened"
cat > "$root/build/build-args" <<ARGS
UPSTREAM_IMAGE=docker.io/$image_repo:$ref@$digest
SDK_IMAGE=mcr.microsoft.com/dotnet/sdk:$channel@$sdk_digest
UPSTREAM_VERSION=$ref
JELLYFIN_VERSION=$asm
UPSTREAM_DIGEST=$digest
UPSTREAM_SHA=$sha
PACKAGING_TAG=$pkg_tag
ARGS
echo "prepare: build context ready at $src"
