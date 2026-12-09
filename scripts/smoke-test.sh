#!/usr/bin/env bash
# Start the image the way futomaki runs it (non-root uid 8096, no capabilities, no-new-privileges,
# read-only root, tmpfs /tmp, fresh config and cache volumes, media mounted), then check:
#   - it runs as uid 8096, reports the expected version, and bundles the rebuilt .NET runtime
#   - the web client is served and the health endpoint is Healthy
#   - first-run wizard, admin login, a movie library scan (ffprobe) finds a generated test video
#   - a transcode through the server (jellyfin-ffmpeg, output in /cache) returns video
#   - a restart keeps the user and library; the image's health check passes; no permission errors
#
# Usage: scripts/smoke-test.sh <image>      (DOCKER=podman to use podman; needs curl + jq)
set -euo pipefail
trap 'echo "smoke: FAIL command failed at line $LINENO: $BASH_COMMAND" >&2' ERR

image="${1:?usage: smoke-test.sh <image>}"
docker="${DOCKER:-docker}"
root="$(cd "$(dirname "$0")/.." && pwd)"
want_version="$(tr -d '[:space:]' < "$root/UPSTREAM_VERSION")"
[[ "$want_version" =~ ^[0-9]+\.[0-9]+$ ]] && want_version="$want_version.0"   # 12.4 reports 12.4.0
tag="jellyfin-smoke-$$"
port="${SMOKE_PORT:-18096}"
base="http://127.0.0.1:$port"
uid=8096
password="Pw-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
client='MediaBrowser Client="smoke", Device="smoke", DeviceId="smoke-test", Version="1.0"'
token=
out="$(mktemp -d)"

cleanup() {
  rc=$?
  if [ $rc -ne 0 ]; then echo "--- logs ---"; $docker logs --tail 80 "$tag" 2>&1 || true; fi
  $docker rm -f "$tag" >/dev/null 2>&1 || true
  $docker volume rm -f "$tag-config" "$tag-cache" "$tag-media" >/dev/null 2>&1 || true
  rm -rf "$out"
  exit $rc
}
trap cleanup EXIT

# Volumes: config and cache owned by the runtime uid (as chowned on the hosts), and a media volume
# with a short generated movie, made with the image's own ffmpeg in a throwaway root container.
$docker run --rm --user 0:0 --entrypoint /bin/sh \
  -v "$tag-config:/config" -v "$tag-cache:/cache" -v "$tag-media:/media" "$image" -c "
    set -e
    chown $uid:$uid /config /cache
    mkdir -p '/media/Smoke Movie (2020)'
    /usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -loglevel error \
      -f lavfi -i testsrc2=duration=5:size=640x360:rate=25 -f lavfi -i sine=frequency=440:duration=5 \
      -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest '/media/Smoke Movie (2020)/Smoke Movie (2020).mkv'
    chmod -R a+rX /media"

api() {  # api <method> <path> [curl args...] -> body; fails on HTTP >= 400
  local m="$1" p="$2" auth="$client"; shift 2
  [ -n "$token" ] && auth="$client, Token=\"$token\""
  curl -fsS -X "$m" -H "Authorization: $auth" "$@" "$base$p"
}
json() { api "$1" "$2" -H 'Content-Type: application/json' -d "$3"; }

start() {
  $docker run -d --name "$tag" --user "$uid:$uid" \
    --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp:mode=1777 \
    -v "$tag-config:/config" -v "$tag-cache:/cache" -v "$tag-media:/media:ro" \
    -p "127.0.0.1:$port:8096" "$image" >/dev/null
  for _ in $(seq 120); do
    [ "$(curl -fsS "$base/health" 2>/dev/null)" = Healthy ] && return 0; sleep 2
  done
  echo "smoke: FAIL /health never reported Healthy"; return 1
}

start

running_uid="$($docker exec "$tag" sh -c 'stat -c %u /proc/1')"
[ "$running_uid" = "$uid" ] || { echo "smoke: FAIL runs as uid $running_uid, expected $uid"; exit 1; }
version="$(api GET /System/Info/Public | jq -r .Version)"
[ "$version" = "$want_version" ] || { echo "smoke: FAIL reports version $version, expected $want_version"; exit 1; }
runtime="$($docker exec "$tag" sh -c "grep -oE 'runtimepack\.Microsoft\.AspNetCore\.App\.Runtime\.linux-x64/[0-9.]+' /jellyfin/jellyfin.deps.json" | cut -d/ -f2 | head -1)"
[ -n "$runtime" ] || { echo "smoke: FAIL could not read the bundled ASP.NET Core runtime version"; exit 1; }
curl -fsS "$base/web/" | grep -qi '<html' || { echo "smoke: FAIL web client not served"; exit 1; }
$docker exec "$tag" /usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -version >/dev/null \
  || { echo "smoke: FAIL jellyfin-ffmpeg does not run"; exit 1; }
echo "smoke: uid $uid, Jellyfin $version, ASP.NET Core runtime $runtime, web client served, ffmpeg runs"

api GET /Startup/User >/dev/null
json POST /Startup/Configuration '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' >/dev/null
json POST /Startup/User "$(jq -nc --arg p "$password" '{Name:"smoke",Password:$p}')" >/dev/null
api POST /Startup/Complete >/dev/null
token="$(json POST /Users/AuthenticateByName "$(jq -nc --arg p "$password" '{Username:"smoke",Pw:$p}')" | jq -r .AccessToken)"
[ -n "$token" ] && [ "$token" != null ] || { echo "smoke: FAIL admin login returned no token"; exit 1; }
api GET /Users/Me | jq -e '.Name == "smoke" and .Policy.IsAdministrator' >/dev/null \
  || { echo "smoke: FAIL admin session does not work"; exit 1; }
echo "smoke: startup wizard, admin login"

json POST '/Library/VirtualFolders?name=Movies&collectionType=movies&refreshLibrary=true' \
  '{"LibraryOptions":{"PathInfos":[{"Path":"/media"}]}}' >/dev/null
item=
for i in $(seq 60); do
  item="$(api GET '/Items?Recursive=true&IncludeItemTypes=Movie' \
    | jq -r '.Items[] | select(.Name | startswith("Smoke Movie")) | .Id' | head -1)"
  [ -n "$item" ] && break
  # refreshLibrary is dropped if the startup scan is still running; ask again every 10 s.
  [ $((i % 5)) = 0 ] && api POST /Library/Refresh >/dev/null
  sleep 2
done
[ -n "$item" ] || { echo "smoke: FAIL library scan did not find the test movie"; exit 1; }
api GET "/Items/$item/PlaybackInfo?UserId=$(api GET /Users/Me | jq -r .Id)" \
  | jq -e '.MediaSources[0].MediaStreams | map(.Type) | index("Video") != null' >/dev/null \
  || { echo "smoke: FAIL ffprobe found no video stream"; exit 1; }
echo "smoke: library scan found the test movie, ffprobe read its streams"

# Transcode to a smaller H.264/AAC MP4 through the server (writes to /cache/transcodes).
api GET "/Videos/$item/stream.mp4?static=false&VideoCodec=h264&AudioCodec=aac&MaxWidth=320&VideoBitrate=300000&AudioBitrate=64000" \
  -m 120 -o "$out/transcode.mp4"
size="$(stat -c %s "$out/transcode.mp4")"
[ "$size" -gt 20000 ] || { echo "smoke: FAIL transcode returned only $size bytes"; exit 1; }
$docker run --rm --entrypoint /usr/lib/jellyfin-ffmpeg/ffprobe -v "$out:/out:ro,z" "$image" \
  -v error -select_streams v:0 -show_entries stream=codec_name,width -of csv=p=0 /out/transcode.mp4 \
  | grep -q '^h264,320$' || { echo "smoke: FAIL transcode output is not 320px H.264"; exit 1; }
echo "smoke: transcode through the server returned 320px H.264 ($size bytes)"

$docker stop -t 30 "$tag" >/dev/null
$docker rm "$tag" >/dev/null
start
token="$(json POST /Users/AuthenticateByName "$(jq -nc --arg p "$password" '{Username:"smoke",Pw:$p}')" | jq -r .AccessToken)"
api GET "/Items/$item" -G --data-urlencode "UserId=$(api GET /Users/Me | jq -r .Id)" | jq -e '.Name | startswith("Smoke Movie")' >/dev/null \
  || { echo "smoke: FAIL user or library missing after restart"; exit 1; }
echo "smoke: restart keeps the user and library"

# The image's HEALTHCHECK must exist and pass. (podman keeps it only in Docker-format images:
# build with `--format docker`; CI pushes Docker v2 manifests for the same reason.)
hc="$($docker image inspect --format '{{json .Config.Healthcheck}}' "$image" \
  | jq -r '.Test // empty | if .[0] == "CMD-SHELL" then ["sh", "-c", .[1]] else .[1:] end | @sh')"
[ -n "$hc" ] || { echo "smoke: FAIL the image has no health check"; exit 1; }
eval "$docker exec \"$tag\" $hc" >/dev/null || { echo "smoke: FAIL the image's health check fails"; exit 1; }
echo "smoke: image health check passes"

logs="$($docker logs "$tag" 2>&1; $docker exec "$tag" sh -c 'cat /config/log/*.log' 2>/dev/null || true)"
if grep -qiE 'UnauthorizedAccess|Access to the path .* is denied|permission denied|read-only file system' <<<"$logs"; then
  grep -iE 'UnauthorizedAccess|Access to the path .* is denied|permission denied|read-only file system' <<<"$logs" | head -5
  echo "smoke: FAIL permission error in logs"; exit 1
fi
errs="$(grep -c '\[ERR\]' <<<"$logs" || true)"
[ "$errs" = 0 ] || { echo "smoke: note: $errs [ERR] lines in the logs (not fatal):"; grep '\[ERR\]' <<<"$logs" | head -5; }
echo "smoke: PASS"
