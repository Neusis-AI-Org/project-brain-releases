---
title: Backup and Restore
sidebar_label: Backup
sidebar_position: 3
description: Back up, restore, and test Project Brain production data.
---

# Backup and restore

## Keep the key and `.env` off the server

A database backup restores your integrations only together with the key that encrypted them. In the default `local` mode, every stored credential is encrypted with `BRAIN_MASTER_KEY`. Without that key, an admin must set every integration up again: re-enter the Atlassian OAuth app, reconnect Jira and Confluence, register and install a new GitHub App, reconnect the router, and re-enter MCP server auth headers.

Keep a copy of `.env`, and of the key itself if it lives in a separate file, off the server and apart from the backups, for example in your password manager or secrets vault. A copy on the server is lost with the server, and a copy stored with the backups gives anyone who gets the backups the key as well.

A restore must reuse these production values:

| Value                                                             | Why it must match                                                                               |
| ----------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `BRAIN_MASTER_KEY`, or the file `BRAIN_MASTER_KEY_FILE` points to | Decrypts the stored credentials in `local` mode, and in `aws` mode any not yet migrated to KMS. |
| `KMS_PROVIDER`, `KMS_KEY_REF`, and access to the KMS keys         | Decrypts the stored credentials in `aws` mode.                                                  |
| `ROUTER_INITIAL_PASSWORD`                                         | Needed if you restore the router volume.                                                        |
| `APP_URL`, `APP_DOMAIN`, `AUTH_URL`                               | OAuth redirect URIs and the GitHub App are registered against them.                             |
| `AUTH_AZURE_AD_*`, `AUTH_GOOGLE_*`                                | The sign-in apps.                                                                               |
| `AUTH_ALLOWED_*`                                                  | Who may sign in.                                                                                |

`AUTH_SECRET`, `INTERNAL_SERVICE_TOKEN`, `GRAPHIFY_SIDECAR_TOKEN`, `GRAPHIFY_MCP_API_KEY`, and `POSTGRES_PASSWORD` can be new. A new `AUTH_SECRET` signs everyone out. `GRAPHIFY_MCP_API_KEY` can be a new value (`openssl rand -hex 32`) but must be set in `.env`: the graph query service refuses to start without it, and `scripts/restore.sh` stops if it is empty.

## Backup sidecars

The production overlay runs three backup sidecars automatically.

| Sidecar            | What it backs up                           | Destination            | Default retention            |
| ------------------ | ------------------------------------------ | ---------------------- | ---------------------------- |
| `postgres-backup`  | The `projectbrain` database with `pg_dump` | `./backups/postgres/`  | 7 daily, 4 weekly, 3 monthly |
| `workspace-backup` | Graphify workspace volume                  | `./backups/workspace/` | 14 days                      |
| `router-backup`    | Router volume (`omniroute_data`)           | `./backups/omniroute/` | 14 days                      |

The full retention policy, including these backups, is on [Data lifecycle](data-lifecycle.md).

`router-backup` runs at 03:30 UTC. It copies the router's database while the router keeps running, checks the copy with SQLite's `integrity_check`, and writes it with the volume's other top-level files, such as `server.env`, to `omniroute-<UTC time>.tgz`. The router writes `server.env`, which holds the key to the provider credentials, on its first start, so a run that finds it missing or cannot copy it writes no archive and prunes nothing. It leaves out call logs, caches, app logs and `db_backups/`. Set `ROUTER_BACKUP_KEEP_DAYS` in `.env` to change the retention; the newest archive is always kept. The service reports unhealthy when its newest archive is more than 26 hours old.

On an install from before `router-backup` existed, `scripts/upgrade.sh` creates `./backups/omniroute` (mode 700) and starts it. To start it by hand instead, run `mkdir -p backups/omniroute && chmod 700 backups/omniroute` and then `docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d router-backup`. If `./backups/omniroute/` still holds archives made by hand under the old instructions (`omniroute_data-*.tgz`), delete them once the first `omniroute-*.tgz` exists: the sidecar never prunes them, and they hold an old copy of the router's keys.

No host cron job is needed for local backups. The sidecars start with:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d
```

## Backup locations

```text
./backups/
+-- postgres/
|   +-- daily/
|   +-- weekly/
|   +-- monthly/
|   +-- last/
|   +-- projectbrain-pre-upgrade-*.sql.gz.age
+-- workspace/
|   +-- workspace-2026-04-29T03-00-00.tar.gz.age
+-- omniroute/
    +-- omniroute-20260429T033000Z.tgz
```

The `./backups/` directory is mode `0700` and owned by the user running Compose. Upgrades set `./backups/postgres/` to mode `0700` and write pre-upgrade dumps mode `0600`. After each successful snapshot, `scripts/upgrade.sh` and `scripts/deploy-gce-remote.sh` prune pre-upgrade dumps older than 30 days by the UTC timestamp in their names, always keeping the newest 3. They also reclaim stamped private temporary dumps left by an interrupted snapshot when their UTC timestamp is older than the retention window. Set `PRE_UPGRADE_BACKUP_KEEP_DAYS` and `PRE_UPGRADE_BACKUP_KEEP_COUNT` in `.env` to change these defaults. The prune only touches top-level pre-upgrade dumps, not the sidecar's `daily/`, `weekly/`, or `monthly/` directories.

Database dumps are gzipped and are usually much smaller than the live database. Set `BACKUP_AGE_RECIPIENT` to the off-host public key before starting the sidecars. Postgres dumps, pre-upgrade snapshots and workspace tarballs then end in `.age`; the private identity must remain off host. Without that identity, encrypted backups cannot be recovered. On existing installations without a recipient, backups remain plain and the scripts warn. Previously written plain nightly dumps and workspace tarballs are encrypted when the backup sidecars restart, including ordinary Compose recreation. Upgrades convert both first and stop before `IMAGE_TAG` changes if a conversion fails. Linked daily, weekly, monthly and last dumps remain linked after conversion, so the transition needs space for one encrypted copy of each distinct dump. Pre-upgrade snapshots are mode 0600 in a mode 0700 directory; the newest three are kept across both encrypted and older plain files.

## Copy backups off host

Local backups are not enough. Copy them to durable storage on a schedule, encrypted.

Database dumps hold document bodies and staged sync content, and the router archive holds the router's own encryption key. Encrypt each plain file before it leaves the server, to a key that is kept off the server, and sync only encrypted copies. Files already ending in `.age` are copied without re-encryption. The examples use [age](https://age-encryption.org).

Create the key pair once, on a machine other than the server:

```bash
age-keygen -o projectbrain-backup.key
```

Store `projectbrain-backup.key` with the escrowed `.env`, not on the server. Only the public key it prints (`age1...`) goes on the server.

On the server, save this script in the install directory as `backup-offhost.sh`. It copies already encrypted files and encrypts older plain files from the last `KEEP_DAYS` days into `./backups-offhost/`, prunes old copies, and then syncs `./backups-offhost/`, never `./backups/`:

```bash
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

AGE_RECIPIENT=age1...   # used only when .env sets no BACKUP_AGE_RECIPIENT
KEEP_DAYS=30            # how long encrypted copies stay on the server

# Use the same key(s) as local encryption, so a key rotation in .env also
# reaches the off-host copies. If .env cannot be read, the script stops before
# copying anything. .env is sourced as upgrade.sh sources it: it is mode 600,
# and whoever can write it already chooses the images Docker runs, so sourcing
# it as root gives them nothing new (accepted limit). The trailing dot keeps
# $(...) from stripping a newline, which the key check below refuses.
env_recipient="$(set -a; [ ! -f .env ] || . ./.env; printf '%s.' "${BACKUP_AGE_RECIPIENT:-}")"
env_recipient="${env_recipient%.}"
[ -z "$env_recipient" ] || AGE_RECIPIENT="$env_recipient"

recipients=()
IFS=, read -r -a keys <<< "$AGE_RECIPIENT"
for key in "${keys[@]}"; do recipients+=(-r "$key"); done
# Keys are comma-separated on one line: read would drop any key after a newline.
[ "${#recipients[@]}" -gt 0 ] && [[ "$AGE_RECIPIENT" != *, && "$AGE_RECIPIENT" != *$'\n'* ]] || { echo 'invalid AGE_RECIPIENT' >&2; exit 1; }

umask 077
mkdir -p backups-offhost

# Remove partial copies left by a failed or killed run.
find backups-offhost -type f -name '*.age.tmp' -delete

# Encrypt to a temporary name and move it into place only on success, so a
# partial file is never skipped as up to date or uploaded. A failed find
# listing only delays some copies until the next run.
failed=0
while IFS= read -r -d '' f; do
  # When both generations remain, prefer the locally encrypted original. If
  # encryption is turned off (BACKUP_AGE_RECIPIENT emptied) mid-week, the plain
  # weekly or monthly dump is skipped while its .age sibling remains; the same
  # dump still goes off host under its daily name.
  case "$f" in *.age) ;; *) [ ! -f "$f.age" ] || continue ;; esac
  out="backups-offhost/${f#backups/}"
  case "$f" in *.age) ;; *) out+=.age ;; esac
  case "$f" in
    *.age) [ -f "$out" ] && cmp -s "$f" "$out" && continue ;;
    *) [ -f "$out" ] && [ "$out" -nt "$f" ] && continue ;;
  esac
  mkdir -p "$(dirname "$out")"
  if { case "$f" in *.age) cp "$f" "$out.tmp" && touch "$out.tmp" ;; *) age "${recipients[@]}" -o "$out.tmp" "$f" ;; esac; }; then
    mv "$out.tmp" "$out"
  else
    rm -f "$out.tmp"
    failed=1
  fi
done < <(find backups -type f \( -name '*.gz' -o -name '*.tgz' -o -name '*.gz.age' -o -name '*.tgz.age' \) -mtime -"$KEEP_DAYS" -print0)

# Prune encrypted copies older than KEEP_DAYS, or whose backup is gone. A failed
# find listing only prunes less until the next run.
find backups-offhost -type f -name '*.age' -mtime +"$KEEP_DAYS" -delete
while IFS= read -r -d '' out; do
  f="backups/${out#backups-offhost/}"
  [ -e "$f" ] || [ -e "${f%.age}" ] || rm -f "$out"
done < <(find backups-offhost -type f -name '*.age' -print0)

if [ "$failed" -ne 0 ]; then
  echo "backup-offhost: encryption failed, not syncing" >&2
  exit 1
fi

# Choose one destination.
aws s3 sync backups-offhost/ "s3://acme-projectbrain-backups/$(hostname)/"
# gsutil -m rsync -r backups-offhost/ "gs://acme-projectbrain-backups/$(hostname)/"
# az storage blob sync --account-name acmeprojectbrain --container backups --source backups-offhost/ --delete-destination false
# rclone copy backups-offhost/ remote:projectbrain-backups   # S3, B2, R2, OneDrive, and others
```

Set retention on the destination, for example with a bucket lifecycle rule, and make it longer than `KEEP_DAYS`. Each of these tools re-uploads any local file the destination no longer has, so if the destination deleted a copy that is still in `./backups-offhost/`, the next run would put it back. The script never re-encrypts a backup older than `KEEP_DAYS`, so once its local copy is pruned, only the destination's retention decides how long it is kept. The commands above never delete from the destination: `rclone sync` would, so the example uses `rclone copy`.

Run the script as root, so it can read every sidecar's files whatever their owner. Run it after the local backups, for example at `04:15` UTC, after `router-backup`'s 03:30 UTC run, from root's crontab. Cron uses the server's local time, so convert the time if the server is not on UTC:

```text
15 4 * * * /opt/project-brain/backup-offhost.sh
```

Replace `/opt/project-brain` with your install directory.

## Restore the database

Use `scripts/restore.sh` for database restores. After confirmation it decrypts and decompresses the whole dump into an unlinked temporary file, before it stops services or changes Postgres or Redis. A dump that fails to decrypt or decompress, or that does not fit the temporary filesystem, stops with the installation unchanged. It then stops web, worker, the graphify sidecar and, with the production overlay, `postgres-backup`. It force-drops and recreates the database even when another session is connected, clears only BullMQ's `bull:*` keys in Redis, then restores the staged dump in a single transaction that stops on the first SQL error. After a successful restore it runs migrations defensively, starts the app and resumes `postgres-backup`. The worker recreates scheduled sync jobs when it starts; jobs queued before the restore do not run against the restored database.

The server's `.env` must hold the production values listed in [Keep the key and `.env` off the server](#keep-the-key-and-env-off-the-server).

Copy the encrypted dump to the server and supply an identity at restore time (for example, from a temporary protected mount). Do not store the identity in the install directory or `.env`. The restore stages the decrypted SQL in an unlinked private temporary file, so a killed restore leaves no named plaintext dump, and loads that staged copy only after the stream has finished. Ensure the host's temporary filesystem has room for the uncompressed dump and is protected appropriately:

```bash
RESTORE_AGE_IDENTITY=/path/to/projectbrain-backup.key ./scripts/restore.sh ./backups/postgres/daily/projectbrain-20260429.sql.gz.age
```

Older plain dumps still work:

```bash
./scripts/restore.sh ./backups/postgres/daily/projectbrain-20260429.sql.gz
```

The script asks you to type `restore` before it changes data.

For automation:

```bash
RESTORE_ASSUME_YES=true ./scripts/restore.sh ./backups/postgres/daily/projectbrain-20260429.sql.gz
```

:::warning
Restores are in-place and destructive. The current database is dropped and recreated.
If staging fails, the script exits and nothing was changed. If the load fails, the script exits before migrations or startup. The database may be empty or partly restored, the app services are stopped, and restore again from a good backup.
:::

Expected downtime is 1-5 minutes for small instances and longer for large dumps.

## Restore the workspace volume

The workspace contains shallow Git clones and graphify artifacts. Losing it does not lose product data, but the next graph rebuild starts cold. The worker never writes the GitHub installation token into the workspace: git gets it from a credential helper for each clone or fetch. Before each graphify run the worker also resets the remote to the public URL and verifies it by re-reading `origin`, which clears a token an older release left there, so a snapshot of the workspace volume should not contain live GitHub installation tokens. (Installation tokens expire one hour after issuance regardless.)

Restore it only if you want to avoid the cold-start cost.

The `graph_served` volume is not part of this backup and needs no restore: the next build of each project regenerates its served `graph.json`.

For a `.tar.gz.age` workspace snapshot, decrypt on the host into the container's stdin. The identity stays outside the install directory and no plain tarball is written (for an older plain `.tar.gz`, replace the `age -d` command with `cat`):

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml stop worker graphify-sidecar graphify-egress-proxy

(set -o pipefail; age -d -i /path/to/projectbrain-backup.key backups/workspace/workspace-<timestamp>.tar.gz.age | \
  docker run --rm -i -v project-brain_graphify_workspace:/workspace \
    alpine sh -c 'cd /workspace && tar -xzf - --strip-components=2')

docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d worker graphify-sidecar graphify-egress-proxy
```

Replace:

- `<timestamp>` with the snapshot timestamp
- `project-brain_graphify_workspace` with the volume name from `docker volume ls`

## Restore the router volume

The router volume (`omniroute_data`) holds the router's database, settings and provider credentials, and the key that decrypts them, so an archive is as sensitive as the volume. `router-backup` archives it every night. To restore from an off-host copy, decrypt it as in [Restore the database](#restore-the-database) and put the `.tgz` in `./backups/omniroute/`. To restore one archive, stop the services that use the volume, move the current database aside, and unpack the archive:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml stop omniroute omniroute-maint router-backup

sudo docker run --rm \
  -v project-brain_omniroute_data:/data \
  -v "$PWD/backups/omniroute/omniroute-<time>.tgz:/backup.tgz:ro" \
  alpine sh -c 'set -e
    mkdir -p /data/pre-restore
    for f in /data/storage.sqlite /data/storage.sqlite-wal /data/storage.sqlite-shm; do
      if [ -e "$f" ]; then mv "$f" /data/pre-restore/; fi
    done
    tar xzf /backup.tgz -C /data
    chown -R 1000:1000 /data'

docker compose -f docker-compose.yml -f docker-compose.prod.yml start omniroute omniroute-maint router-backup
```

Replace:

- `<time>` with the archive's timestamp
- `project-brain_omniroute_data` with the volume name from `docker volume ls`

The `-wal` and `-shm` files must go with the old database: SQLite would apply a leftover write-ahead log to the restored file. The router image runs as uid 1000, so the files are handed back to it. Delete `pre-restore/` once the router works.

Keep archives as private as the volume: they hold the router's own encryption key. Restoring one brings back OAuth refresh tokens as they were at backup time, so providers that rotate them on every refresh, such as Codex, may need to be signed in again.

## Run a restore drill

:::tip
A backup is only useful after you have proven it restores.
:::

The drill proves both the backup and the escrowed key. Run it once before launch, then quarterly:

1. Create a clean staging VM.
2. Run `./scripts/install.sh`. It writes a new `.env` with a freshly generated `BRAIN_MASTER_KEY`, and no sign-in provider.
3. In the staging `.env`:
   - Replace `BRAIN_MASTER_KEY` with the escrowed production key. In `aws` mode, also set `KMS_PROVIDER` and `KMS_KEY_REF`, and give staging access to the KMS keys.
   - Copy the `AUTH_AZURE_AD_*` or `AUTH_GOOGLE_*` values and `AUTH_ALLOWED_*` from production, so a production super admin can sign in.
   - Register staging's redirect URI on that sign-in app: `https://<staging-domain>/api/auth/callback/microsoft-entra-id` or `https://<staging-domain>/api/auth/callback/google`. Remove it after the drill.
4. Block outbound traffic from the staging containers to the hosts that carry production's credentials: `api.github.com`, `github.com`, `auth.atlassian.com`, and `api.atlassian.com`. With the production key, the staging worker can use those credentials. Its scheduler is always on, because `docker-compose.yml` sets `SCHEDULER_ENABLED: 'true'` for the worker, so `.env` can't turn it off, and it may start a sync as soon as the worker starts after the restore. Unblocked, it could rotate production's Atlassian refresh tokens and commit to your brain repositories.

   Put the rule where container traffic passes through it:
   - At the VPC or NIC level, with a rule that can deny, such as an AWS network ACL, a GCP VPC firewall egress rule, or an Azure network security group. AWS security groups can't deny.
   - Or on the VM, in the `DOCKER-USER` iptables chain. Host firewall rules in `ufw` or the `OUTPUT` chain don't see container traffic, because it is forwarded from the Docker bridge network rather than sent by the host.

   These hosts don't have fixed addresses, so block the ranges GitHub and Atlassian publish. On the VM, for example, after installing `ipset` and `jq` (`sudo apt-get install -y ipset jq` on Ubuntu or Debian):

   ```bash
   sudo ipset create pb-drill-block hash:net
   { curl -fsS https://api.github.com/meta | jq -r '.api[], .git[], .web[]'
     curl -fsS https://ip-ranges.atlassian.com/ | jq -r '.items[].cidr'
   } | grep -v : | xargs -n1 sudo ipset -exist add pb-drill-block
   sudo iptables -I DOCKER-USER -m set --match-set pb-drill-block dst -j REJECT
   ```

5. Prove the block from inside the worker container. Every host must print `blocked`:

   ```bash
   docker compose -f docker-compose.yml -f docker-compose.prod.yml exec worker node -e '
   for (const h of ["api.github.com", "github.com", "auth.atlassian.com", "api.atlassian.com"])
     fetch("https://" + h, { signal: AbortSignal.timeout(5000) })
       .then(() => console.log("REACHABLE", h), () => console.log("blocked", h));'
   ```

   Don't continue while any host prints `REACHABLE`.

6. Copy a recent off-host encrypted backup to staging and supply the identity at restore time, as in [Restore the database](#restore-the-database).
7. Run `RESTORE_AGE_IDENTITY=/path/to/key ./scripts/restore.sh <path>`.
8. Sign in as a super admin.
9. Check that the key decrypts the stored credentials:
   - **Admin > Integrations**: the Atlassian OAuth chip must show `configured`. It shows `not configured` when the stored secret can't be decrypted.
   - If there is no Atlassian OAuth app but the router is connected, **Admin > Router** must open. With the right key it shows `Needs setup`, which is expected because the staging router is new. With the wrong key the page fails with a server error.
   - Don't use the GitHub card. It reads only the App id, so it looks the same with the wrong key.
10. Verify that the expected data exists.
11. Destroy the staging VM.

If the drill fails, fix the restore path or recover the key before relying on the backup.

## Disable backup sidecars

If your platform already handles backups, such as Velero, pgBackRest, or managed Postgres backups, remove the sidecars from the production overlay or override them with a third Compose file.

`scripts/upgrade.sh` still creates a mode `0600` pre-upgrade snapshot and prunes old snapshots after each successful dump, even when the sidecars are disabled (30 days, newest 3 always kept; configure both limits in `.env`). It writes `.sql.gz.age` when the recipient is set; otherwise it warns and writes a plain `.sql.gz`.

## Not backed up

| Data                         | Reason                                                                                                                                                                                                                                                          |
| ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Redis                        | BullMQ queues can be rebuilt. In-flight jobs may re-run.                                                                                                                                                                                                        |
| Caddy data volume            | Caddy can re-issue certificates on startup.                                                                                                                                                                                                                     |
| Graphify served copy         | The `graph_served` volume holds one uncompressed `graph.json` per project. The next graph build regenerates each copy from the committed `graph.json.gz`.                                                                                                       |
| Customer Git repositories    | Source code remains in the customer GitHub organization. Project Brain stores pointers and derived context.                                                                                                                                                     |
| Router volume subdirectories | `router-backup` keeps only the database and the volume's top-level files. It leaves out every subdirectory, today `call_logs/`, `cache/`, `logs/` and `db_backups/`: request logs, caches the router refills, and the pre-upgrade copy `omniroute-maint` keeps. |
