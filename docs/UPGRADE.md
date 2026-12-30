---
title: Upgrade Project Brain
sidebar_label: Upgrade
sidebar_position: 2
description: Roll Project Brain forward to a new release safely.
---

# Upgrade Project Brain

Each Project Brain release has its own image tag. To upgrade, set `IMAGE_TAG` to the new version and restart the stack.

Use the upgrade script in production. It takes a database snapshot, updates the image tag, stops the worker, runs migrations, restarts services, checks readiness, and starts the nightly router backup.

Run upgrades from the public release checkout:

```bash
cd project-brain-releases
git pull --ff-only
```

## Run an upgrade

```bash
./scripts/upgrade.sh v1.5.0
```

Replace `v1.5.0` with the version you want to install.

## What the script does

1. Creates a pre-upgrade database snapshot:

   ```text
   ./backups/postgres/projectbrain-pre-upgrade-<timestamp>.sql.gz.age
   ```

   With `BACKUP_AGE_RECIPIENT` set, the snapshot is encrypted to its off-host public key; otherwise it ends in `.sql.gz` and the script warns. Keep the private identity off the server. The directory is mode `0700` and the snapshot is mode `0600`. After a successful snapshot, the script prunes pre-upgrade dumps older than 30 days, always keeping the newest 3. Set `PRE_UPGRADE_BACKUP_KEEP_DAYS` and `PRE_UPGRADE_BACKUP_KEEP_COUNT` in `.env` to adjust these limits.

2. Writes the new tag to `.env` and removes obsolete `GIT_SHA` and `BUILD_TIME` overrides if present:

   ```env
   IMAGE_TAG=v1.5.0
   APP_VERSION=v1.5.0
   ```

   If `.env` has no `GRAPHIFY_MCP_API_KEY`, or it is empty, the script generates one and writes it (mode `0600` is kept). An existing key is never changed.

   `/api/health` reports `APP_VERSION` (pinned to the requested release tag in `.env`), alongside the Git SHA and build time baked into the running Docker image (identifying the release image, not the installation host or upgrade execution time).

3. Verifies image signatures if `COSIGN_VERIFY=true` and `cosign` is installed.
4. Pulls `migrate`, `web`, `worker`, `graphify-sidecar`, `graphify-egress-proxy`, and `graphify-mcp` at the new tag.
5. Stops `worker`, which first finishes its active jobs, for up to 15 minutes. See [Jobs running during an upgrade](#jobs-running-during-an-upgrade).
6. Runs the one-shot `migrate` service. If it fails, the script starts the previous worker again and exits non-zero. If it is interrupted, or the `migrate` container may still be running when Compose exits, the script leaves the worker stopped (see below).
7. Starts `web`, `worker`, `graphify-sidecar`, `graphify-egress-proxy`, and `graphify-mcp`.
8. Polls `/api/health` for up to two minutes.
9. Starts or restarts the nightly router backup, `router-backup`, when the Compose files define it (the production overlay does), and creates `./backups/omniroute` (mode 700) first if it is missing. If this step fails, the script prints a warning and the upgrade still succeeds.

The upgrade is healthy when `/api/health` returns `readiness=true`.

If readiness fails, the script exits non-zero and prints inspection commands.

Apart from `router-backup`, the script does not restart the router (`omniroute`) or start new router services. To apply router changes from a release, such as a new router image or the `omniroute-maint` service, run this once afterwards:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d omniroute omniroute-maint
```

A new router image goes live only through that command, so read the release notes first when a release changes the router image. Neither the script nor the command takes a copy of the router volume. The move from router 3.8.51 to 3.8.55 cannot be undone by switching the image back: the new router encrypts its stored router keys in place, and the old one then cannot reveal them. Do the following before you run the command for that release:

- Check that the disk has free space of at least twice the size of the router's `storage.sqlite`. At its first start the new router writes a full copy of the database into `db_backups/` on the router volume, and it does not start if it cannot.
- Stop `omniroute` and copy the whole `omniroute_data` volume, `server.env` included. That copy is the only way back: put the old image back and restore the copy ([Restore the router volume](BACKUP.md#restore-the-router-volume)). Router keys created after the upgrade stop working on a restore, and so may Codex logins the router refreshed since.
- Allow a few minutes for the first start on a large database.
- If you keep the router's request log for longer than 7 days, set `retention.callLogs` explicitly first. 3.8.55 treats a stored value of exactly 90 as unset and then keeps 7 days.

## Jobs running during an upgrade

The script stops `worker` before the migrations, so the old worker cannot write while they run. When it stops, the worker takes no new jobs and waits for its active ones, such as a source sync or a graph build. The script gives it up to 900 seconds (15 minutes).

A job still running after that is cut short, and the new worker runs it again after the upgrade. A cut graph build stays listed as running until it is marked failed, up to 35 minutes after it started with the default graph build timeout, and **Rebuild** reports a build already running until then. A graph build of a large project can take longer than 15 minutes. To keep it from being cut, upgrade when no build is running, or give the worker more time:

```bash
WORKER_STOP_TIMEOUT=3600 ./scripts/upgrade.sh v1.5.0
```

Syncs and graph builds that come due while the worker is stopped wait in the queue and run once the new worker starts.

If the script ends after it has stopped the worker, from an error, Ctrl-C or a dropped SSH session, it prints the command that brings the worker back.

If it is interrupted during the migrations, or Compose exits while the `migrate` container may still be running, the script does not start the previous worker, because the migrations may still be applying. Wait until `docker compose ps -a --status running migrate` (with the same `-f` files) lists nothing, then run the upgrade again.

## If web and worker run without the LLM key

`install.sh` from v0.1.0 or earlier wrote the LLM API key on its own line in `.env`, below an empty `GOOGLE_GENERATIVE_AI_API_KEY=`, `ANTHROPIC_API_KEY=` or `OPENAI_API_KEY=` line. On such an install, web and worker run without the key. Older upgrade scripts stopped there with `command not found`; `upgrade.sh` now reads only the settings it needs from `.env`, so it carries on, and web and worker still run without the key.

Move the key back onto its line, for example `OPENAI_API_KEY=<your key>`, with no line of its own left behind, then run the upgrade again. The upgrade recreates web and worker, so they get the key.

Nothing in Project Brain reads `LLM_PROVIDER`, `LLM_MODEL` or these provider key lines: LLM keys are held by the router (`/admin/router`). Instead of repairing the key line, you can delete all of these lines, including the key's own line, and keep the key only in the router.

## Enable image signature verification

Signature verification is recommended for production.

Install `cosign` once:

```bash
curl -sLO https://github.com/sigstore/cosign/releases/latest/download/cosign-linux-amd64
sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign
```

Turn on verification:

```bash
sed -i 's|^COSIGN_VERIFY=.*|COSIGN_VERIFY=true|' .env
```

After this, when `cosign` is installed, `upgrade.sh` rejects images that were not signed by the release workflow on a version tag. If `cosign` is missing, it warns and continues without checking.

## Roll back

Schema migrations are forward-only. If a release includes a schema-breaking migration, you cannot safely roll back by changing `IMAGE_TAG` alone.

To return to an older release when no schema-breaking migration came after it, run that release's own files. In `project-brain-releases`, run `git checkout <previous-tag>`, then `./scripts/upgrade.sh <previous-tag>` (replace the placeholder with an existing release tag). A newer release's files can name images that an older release never published, and the upgrade then fails at the image pull, before it stops any service. Run `git checkout main` before the next upgrade. A release older than the one that introduced the graph query service does not know it, so its Compose file leaves `graphify-mcp` running as an orphan on the old network. Remove only this install's container after rolling back (the older Compose file does not list the service, so `docker compose rm` cannot name it):

```bash
project=$(docker compose -f docker-compose.yml -f docker-compose.prod.yml config | sed -n 's/^name: //p')
docker ps -aq --filter "label=com.docker.compose.project=${project}" \
  --filter label=com.docker.compose.service=graphify-mcp | xargs -r docker rm -f
```

Releases before local backup encryption write plain backups again, even with `BACKUP_AGE_RECIPIENT` set: the pre-upgrade snapshot, the nightly dumps and the workspace archives. Encrypted files already on disk stay as they are.

Use one of these paths:

| Path                  | When to use it                                                                             |
| --------------------- | ------------------------------------------------------------------------------------------ |
| Fix forward           | Preferred. Upgrade to the next patch release, such as `v1.5.1`.                            |
| Restore from snapshot | Use when you must return to the previous version. Data written after the snapshot is lost. |

To restore from the pre-upgrade snapshot, run these commands from your current checkout. The `scripts/restore.sh` of a release before local backup encryption cannot read an `.age` snapshot.

```bash
sed -i -e 's|^IMAGE_TAG=.*|IMAGE_TAG=<previous-tag>|' -e 's|^APP_VERSION=.*|APP_VERSION=<previous-tag>|' .env
RESTORE_AGE_IDENTITY=/path/to/projectbrain-backup.key ./scripts/restore.sh ./backups/postgres/projectbrain-pre-upgrade-<timestamp>.sql.gz.age
```

The identity stays off host until restore time; the script decrypts through a pipe. If `BACKUP_AGE_RECIPIENT` was unset, the snapshot instead ends in `.sql.gz` and restores without an identity. The newest three pre-upgrade snapshots are kept, including older plain ones. The restore script drops and recreates the database, restores the snapshot, re-runs migrations defensively, and starts the old version.

:::warning
Restore only during a maintenance window. Any writes made between the snapshot and restore are lost.
:::

## Get release notifications

Project Brain does not auto-pull new images.

Use one of these notify-only options:

- Watch [project-brain-releases](https://github.com/Neusis-AI-Org/project-brain-releases/releases).
- Run [Diun](https://crazymax.dev/diun/) alongside the stack.

Do not allow an auto-pull tool to run migrations against a live database.

## Scale the web service

A deployment can run multiple `web` containers:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --scale web=3
```

Only one process may run the scheduler. The Compose files already set `SCHEDULER_ENABLED=true` only on `worker` and force it to `false` on `web`.

Do not scale `worker` above one instance unless you also split the queue topology. The BullMQ scheduler is designed to run as a single instance.
