# Deploying jarvis-core

jarvis-core runs on the **prod** server (`ssh prod`, Ubuntu, x86_64) with Docker
Compose. The image is built on the server from a release tag; nothing is pulled from a
registry. The home NAS is no longer used.

```
~/deployment/jarvis-core/        deployment folder: run every command here
  .env                           JARVIS_VERSION=<pinned release>, mode 600
  docker-compose.yml             symlink to src/docker-compose.yml
  backups/                       volume backups taken before every update
  .deploy-state                  what the last update did, for rollback
  src/                           git clone of this repo, checked out at v<JARVIS_VERSION>
```

- **Server**: one container `jarvis-core`, published on `0.0.0.0:8080`. It has no auth of
  its own: keep port 8080 closed to the internet. Remote access goes through the host-wide
  Cloudflare Tunnel, which is set up outside this repo and points at port 8080.
- **Data**: the named Docker volume `jarvis-data` (SQLite database and blobs). It survives
  `docker compose down`, updates and rollbacks.
- **Version**: `JARVIS_VERSION` in `.env` is the only place it is set. The image is
  `jarvis-core:<version>`, built from `git archive v<version>`, so the image never has
  uncommitted files from the clone in it.
- **Script**: `src/deploy/setup.sh` does every step below. Plain `docker compose` also works
  in the deployment folder (`ps`, `logs`).

Locally, the justfile is still used for development (`just up`, `just down`); it tags images
with `git describe` instead of a pinned version.

## Commands

Run as your normal user (in the `docker` group), in the deployment folder:

```sh
S=src/deploy/setup.sh
$S setup            # first time: .env pinned to the newest release, compose link, image
$S startup          # start the pinned version, wait until it answers
$S update           # deploy the version pinned in .env
$S update --latest  # pin the newest release in .env, then deploy it
$S rollback         # back to the version before the last update (asks; -y skips)
$S stop             # stop and remove the container; the volume stays
$S logs             # follow the server log
$S clean-images     # remove jarvis-core images the container does not use
```

## First setup

Needs git, curl, Docker Engine with the Compose plugin, and read access to the GitHub
repo from the server.

```sh
mkdir -p ~/deployment/jarvis-core && cd ~/deployment/jarvis-core
git clone git@github.com:Elven9/jarvis-core.git src
src/deploy/setup.sh setup      # creates .env pinned to the newest release, builds its image
src/deploy/setup.sh startup
```

`setup` is safe to re-run. It never starts or stops the server; with a container already
running it says to use `update`. Back up `.env` together with the backups (it only holds the
version for now).

## Updates

`update` deploys the version pinned in `.env`; `update --latest` first sets it to the newest
release tag (`vX.Y.Z`). In order:

1. Fetches tags, checks out `v<version>` in the clone (refuses when the clone has local
   changes), then continues with that release's own `setup.sh`.
2. Lists settings that `deploy/.env.example` has and `.env` lacks. `.env` is only listed,
   never changed (except `JARVIS_VERSION`).
3. Builds `jarvis-core:<version>` while the old server keeps running.
4. Stops the server, backs up `jarvis-data` to
   `backups/jarvis-data-pre-<version>-<time>.tgz`, starts the new version. Downtime is the backup
   plus the start, under a minute for a small volume.
5. Waits until `GET /v1/sessions` answers 200, then reads the server's
   `database schema ready` log line and records whether a migration ran
   (`schema_version > previous_version`).

The backup is always taken: a release with a new migration upgrades the database on its
first start, and older versions then refuse to start on it ("schema version N is newer than
this binary supports"). The backup is the only way back.

When the pinned version is already running, `update` only applies compose changes
(`docker compose up -d`), without a backup or restart.

Afterwards:

- `docker compose ps`, `setup.sh logs` to look at it.
- Old images stay for a fast rollback; `setup.sh clean-images` removes them once the new
  version has run for a while (rollback rebuilds a removed image).
- Delete old files in `backups/` by hand. Keep at least the one from the last update.

Releases before the one that added `deploy/setup.sh` cannot be deployed with `update`
(it refuses them); `rollback` can still return to one.

## Rollback

`setup.sh rollback` returns to the version before the last `update`, using `.deploy-state`:

- **No migration ran**: stops the server and starts the previous image. The data stays.
- **A migration ran, or it is unknown**: stops the server, deletes `jarvis-data`, restores the
  backup taken by that update, starts the previous image. **Everything uploaded since the
  update is lost**; the prompt says so first.

It also sets `JARVIS_VERSION` back in `.env`, checks out the old tag (when it has
`deploy/setup.sh`), and rebuilds the old image if `clean-images` removed it. Only one step back
is recorded: a second rollback refuses. To go further, set `JARVIS_VERSION` and restore a backup
by hand (next section).

## Backups and restore by hand

`src/deploy/volume.sh` (also `just export-volume-data` / `import-volume-data` locally):

```sh
src/deploy/setup.sh stop
src/deploy/volume.sh export                     # backups/jarvis-data-<time>.tgz
src/deploy/volume.sh export backups/manual.tgz
docker volume rm jarvis-data && src/deploy/volume.sh import backups/<file>.tgz
src/deploy/setup.sh startup
```

Export refuses while a container uses the volume (a live SQLite file is never copied);
import refuses when the volume exists. File owners (uid 10001) are kept. To move to another
server: export, copy the file and `.env`, then on the new server import before the first
`startup`.

## Moving off the 0.5.0 tarball folder (one time)

Before this script, prod ran 0.5.0 from an extracted release tarball in
`~/deployment/jarvis-core/jarvis-core-0.5.0/`, with a Cloudflare tunnel container
(`jarvis-core-tunnel`) in the same compose project and the port on 127.0.0.1. The first release
with `deploy/setup.sh` moves it over; the volume name is the same, so no data moves.

**The tunnel container goes away** (`--remove-orphans`): set up the host-wide tunnel to
`localhost:8080` first, or expect jarvis-core to be unreachable from outside until it exists.

```sh
cd ~/deployment/jarvis-core
git clone git@github.com:Elven9/jarvis-core.git src
src/deploy/setup.sh setup              # .env pinned to the newest release, builds its image
(cd jarvis-core-0.5.0 && IMAGE_TAG=0.5.0 docker compose down)   # stops jarvis-core and the tunnel
src/deploy/volume.sh export backups/jarvis-data-pre-move.tgz
src/deploy/setup.sh startup
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/v1/sessions   # 200
docker logs jarvis-core 2>&1 | grep 'database schema ready'
rm -rf jarvis-core-0.5.0 && docker rmi jarvis-core:0.5.0
```

To go back: `src/deploy/setup.sh stop`, restore `backups/jarvis-data-pre-move.tgz` if the new
release migrated the database, and start the old folder again (before deleting it).
