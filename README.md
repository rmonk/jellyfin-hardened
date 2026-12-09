# jellyfin-hardened

Takes the official [Jellyfin](https://github.com/jellyfin/jellyfin) image (`docker.io/jellyfin/jellyfin`) for a
release, pinned by digest, applies current Debian updates, and replaces the server with the same release rebuilt from
its source tag using the newest .NET SDK of its channel. Each build is gated on a Trivy scan and a smoke test, and the
result is published to `ghcr.io/rmonk/jellyfin`.

Why rebuild the server: upstream publishes it self-contained, so the .NET and ASP.NET Core runtime is bundled in
`/jellyfin` and only moves when Jellyfin releases. At 12.4 (2026-12-09) it bundled 10.0.14, with 3 high ASP.NET Core
findings (CVE-2026-114146/-114147/-114149) fixed in 10.0.15, and the Debian base had 66 more fixable high findings.

## What gets changed

| | Official image | Hardened |
|---|---|---|
| Server (`/jellyfin`) | built when the release was cut; bundled .NET runtime of that day | same tag rebuilt with the current `mcr.microsoft.com/dotnet/sdk:<channel>` (same `dotnet publish` flags), rebuilt weekly |
| Debian packages | as built | `apt-get dist-upgrade`, rebuilt weekly |
| Web client, jellyfin-ffmpeg, GPU runtimes, jemalloc | upstream's | unchanged (taken from the official image) |
| Env, entrypoint, volumes, health check | upstream's | unchanged |

`scripts/prepare.sh` clones the server at `v<UPSTREAM_VERSION>` and the matching `jellyfin-packaging` tag and fails if
upstream's Dockerfile no longer publishes the server the same way, no longer copies it to `/jellyfin` with the web
client in `/jellyfin/jellyfin-web`, or changes the entrypoint, or if `SharedVersion.cs` isn't the expected version. The
build also checks that the official image is the same release before replacing its server files.

## Running it

The image runs as root by default, like upstream. Run it as a dedicated uid:

```yaml
image: ghcr.io/rmonk/jellyfin:latest-hardened
user: "8096:8096"
group_add: ["105"]          # render group, for /dev/dri (VA-API/QSV)
read_only: true
cap_drop: [ALL]
security_opt: [no-new-privileges:true]
tmpfs: [/tmp:mode=1777]
volumes:
  - config:/config          # must be writable by the uid
  - cache:/cache
```

## Tags

- `latest-hardened`: newest successful build of the current `UPSTREAM_VERSION`
- `<upstream>-hardened`, e.g. `12.4-hardened`
- `<upstream>-hardened-<YYYYMMDD>`: immutable, use this to pin or roll back

amd64 only.

## Automation

- `build.yml`: runs on push/PR, manually, and weekly (Mon 07:23 UTC). It runs prepare, then build, then the Trivy
  gate (fixable CRITICAL/HIGH fail the build; exceptions go in `.trivyignore.yaml`, scoped to a package URL with a reason
  and an expiry date), then the smoke test, then pushes Docker v2 manifests (podman ignores HEALTHCHECK in OCI images)
  on main only. If the `HC_PING_URL` secret is set, a successful run pings it.
- `watch-upstream.yml`: runs daily. When a newer official image version tag (with a matching source tag) appears, it
  opens a PR that bumps `UPSTREAM_VERSION` and dispatches the build on that branch. Read the release notes (Jellyfin
  migrates its database on first start) and merge when it is green.

## Smoke test

`scripts/smoke-test.sh` starts the image as uid 8096 with no capabilities, `no-new-privileges`, a read-only root, tmpfs
`/tmp`, fresh config/cache volumes and a media volume holding a generated 5 s movie, and checks:
- the uid, the reported version, the bundled ASP.NET Core runtime version, the web client, jellyfin-ffmpeg
- the startup wizard, admin login, a movie library scan that finds the test movie, and ffprobe's streams for it
- a transcode through the server to 320px H.264
- a recreate with the same volumes keeps the user and library; the image's health check passes; no permission errors

## Local build

```bash
scripts/prepare.sh
podman build --format docker -f build/src/Dockerfile.hardened $(sed 's/^/--build-arg /' build/build-args) \
  -t jellyfin:hardened build/src      # --format docker: OCI images drop HEALTHCHECK
DOCKER=podman scripts/smoke-test.sh jellyfin:hardened
```
