---
title: Data Lifecycle
sidebar_label: Data lifecycle
sidebar_position: 7
description: How long Project Brain keeps each kind of data and how deletion works.
---

# Data lifecycle

Project Brain applies one retention policy to every deployment. The windows are
global, not configured per customer. This page lists each store, how long its
data is kept, how it is removed, and the setting that controls it. It also
covers deletion and erasure, backups, the router's own data, and the data that
cleanup does not reach.

Status values:

- `enforced`: the window is in effect now.
- `planned`: the window is approved but its cleanup is not implemented yet.
- `operator`: the window is set in the router's own settings, not by Project
  Brain.

## Store retention

| Store                                                                    | Holds                                                                                                      | Window                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | How deleted                                                                       | Environment variable                                                                  | Status                                                                    |
| ------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- |
| `audit_log`                                                              | Admin and security events                                                                                  | 1 year                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | Scheduled cleanup                                                                 | `RETENTION_AUDIT_DAYS=365`                                                            | `enforced`                                                                |
| `context_reads` | Which agent (grant) and token read which project, the fixed route name and the response status (never URLs, queries or contents). The token link lasts while the token row exists (7 days after it ends, or for a grant's newest token until 7 days after the grant ends), the grant link while the grant row exists (90 days after it ends) | 90 days | Scheduled cleanup | `RETENTION_CONTEXT_READS_DAYS=90` | `enforced` |
| `context_tokens` (ended tokens) | Revoked and expired agent access tokens (hash, last 4, agent name, dates, grant) | 7 days after the token is revoked or expires (about one token per grant per hour); the newest token of a grant is kept until 7 days after the grant ends, so the admin list still shows an agent that has not refreshed for weeks; active tokens are kept while the user exists | Scheduled cleanup | None | `enforced` |
| `oauth_clients` | Agents registered for browser sign-in (name, redirect URIs); a client alone gives no access | 1 day after registration when no grant was ever made; a client with any grant row is kept until its last grant row is deleted | Scheduled cleanup, after the grant cleanup | None | `enforced` |
| `oauth_grants` | What a person agreed to for one agent (agent name, redirect URI and host, scope, dates, revoke reason) | Active until revoked or 365 days after consent; 90 days after the grant is revoked or ends, its refresh tokens, codes and access tokens go with it | Scheduled cleanup, or when the user is erased | None | `enforced` |
| `oauth_refresh_tokens` | Hashes of refresh tokens and when each was used | 90 days after the token is used or expires, even while its grant stays | Scheduled cleanup, with its grant, or when the user is erased | None | `enforced` |
| `oauth_auth_codes` | Hashes of one-time authorization codes (60 seconds) | 90 days after the code is used or expires | Scheduled cleanup, with its grant, or when the user is erased | None | `enforced` |
| `oauth_consent_nonces` | Hashes of one-time consent screen values with the authorize parameters they were made for (client, redirect URI, challenge, state), 10 minutes | 1 day after the nonce expires (it is dead after 10 minutes or its first use) | Scheduled cleanup, or when the user is erased | None | `enforced` |
| Assistant chats                                                          | Conversations and messages                                                                                 | 90 days after the last message; a member can delete a chat sooner                                                                                                                                                                                                                                                                                                                                                                                                                                                    | Scheduled cleanup or member delete                                                | `RETENTION_CHATS_DAYS=90`                                                             | `enforced`                                                                |
| Assistant drafts                                                         | Uncommitted assistant proposals                                                                            | 30 days after commit or reject; pending, approved-never-committed, and failed drafts follow their chat (or 30 days from creation when no saved chat exists)                                                                                                                                                                                                                                                                                                                                                          | Scheduled cleanup and with their chat                                             | `RETENTION_DRAFTS_DAYS=30`                                                            | `enforced`                                                                |
| Deliveries; closed project invitations                                   | Notification deliveries and invitations that are closed                                                    | Deliveries 90 days; closed invitations 90 days after accepted or revoked                                                                                                                                                                                                                                                                                                                                                                                                                                             | Scheduled cleanup                                                                 | `RETENTION_DELIVERIES_DAYS=90`, `RETENTION_INVITATIONS_DAYS=90`                       | `enforced`                                                                |
| Skill versions                                                           | Older versions of each skill                                                                               | Newest 10 per skill plus pinned versions; no age rule                                                                                                                                                                                                                                                                                                                                                                                                                                                                | Scheduled cleanup                                                                 | None                                                                                  | `enforced`                                                                |
| `sync_runs`                                                              | One row per source sync                                                                                    | 90 days; only `completed` and `failed` runs with no remaining proposal rows are deleted; the latest run, latest failed run, and latest completed run per source are kept                                                                                                                                                                                                                                                                                                                                             | Scheduled cleanup                                                                 | `RETENTION_SYNC_RUNS_DAYS=90`                                                         | `enforced`                                                                |
| `activity_events`                                                        | Project activity history                                                                                   | 90 days; the newest `project.repo_public` or `project.repo_private` event per project is kept                                                                                                                                                                                                                                                                                                                                                                                                                        | Scheduled cleanup                                                                 | `RETENTION_ACTIVITY_DAYS=90`                                                          | `enforced`                                                                |
| `sync_proposals`                                                         | Proposed file changes and their bodies                                                                     | Body cleared 30 days after the row is decided (`committed`, `rejected`, `failed`, or `approved` in a finished run), never for `pending` rows or rows of a `running`, `staged`, or `committing` run; row deleted at 90 days, except rows that delete and archive memory still need stay as body-less rows (path, state, checksums) while latest for that path, the latest failed-commit row per path, rows newer than a kept row of the same path, and committed rows applied after the latest successful graph build | Scheduled cleanup                                                                 | `RETENTION_PROPOSAL_BODY_DAYS=30`, `RETENTION_PROPOSAL_ROWS_DAYS=90`                  | `enforced`                                                                |
| `graph_runs`                                                             | Knowledge graph build logs and run rows                                                                    | Logs 30 days; row 90 days; `queued` and `running` runs, plus per project the latest run, two latest `committed`, latest `committed` that is not `no_graph_inputs`, and latest with `stats.prune = true` are kept                                                                                                                                                                                                                                                                                                     | Scheduled cleanup                                                                 | `RETENTION_GRAPH_LOGS_DAYS=30`, `RETENTION_GRAPH_RUNS_DAYS=90`                        | `enforced`                                                                |
| Deactivated users                                                        | User rows for deactivated accounts                                                                         | Anonymised after 1 year; on request within 30 days                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | Scheduled anonymisation or request                                                | `RETENTION_USER_DEACTIVATED_DAYS=365`                                                 | `enforced`                                                                |
| Sign-in tokens                                                           | Sign-in provider tokens (access, refresh, and id tokens, expiry, session state) in `accounts`              | Not stored                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           | Not applicable                                                                    | None                                                                                  | `enforced`                                                                |
| Redis failed jobs                                                        | Failed BullMQ jobs                                                                                         | 7 days; the writer queue keeps them 24 hours                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | BullMQ age and count retention; queue keys are removed on delete or purge         | `RETENTION_FAILED_JOBS_DAYS=7`                                                        | `enforced`                                                                |
| Postgres dumps                                                           | Daily, weekly, and monthly database dumps                                                                  | 7 daily, 4 weekly, 3 monthly (about 94 days) by default; encrypted locally when `BACKUP_AGE_RECIPIENT` is set, or plain with a warning when unset                                                                                                                                                                                                                                                                                                       | Backup rotation                                                                   | `BACKUP_KEEP_DAYS`, `BACKUP_KEEP_WEEKS`, `BACKUP_KEEP_MONTHS`, `BACKUP_AGE_RECIPIENT` | `enforced`                                                                |
| Pre-upgrade dumps                                                        | Database dumps taken before an upgrade                                                                     | 30 days; the newest 3 are kept                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Pruned after upgrades                                                             | `PRE_UPGRADE_BACKUP_KEEP_DAYS=30`, `PRE_UPGRADE_BACKUP_KEEP_COUNT=3`                  | `enforced`                                                                |
| Archived projects                                                        | Projects archived by a platform disconnect                                                                 | 30 days                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Purged after 30 days                                                              | None (30-day constant)                                                                | `enforced`                                                                |
| Graphify served copy                                                     | Uncompressed `graph.json` per project on the `graph_served` volume                                         | Until the project is deleted or purged                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | Manual delete and purge; archiving keeps it                                       | Not backed up; the next build regenerates it                                          | `enforced`                                                                |
| Workspace tarballs; router archives                                      | Backup archives of the Graphify workspace and router volume                                                | 14 days                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Backup rotation                                                                   | `WORKSPACE_BACKUP_RETENTION_DAYS=14`, `ROUTER_BACKUP_KEEP_DAYS=14`                    | `enforced`                                                                |
| Router data                                                              | Call logs with their bodies, proxy logs, per-request usage, conversation turn nodes, cost ledger, app logs | Call logs with their bodies and proxy logs 30 days (one setting, `retention.callLogs`); per-request usage 45 days; conversation turn nodes 30 days; cost ledger 45 days; app logs 7 days; unset router defaults are 7 days for call and proxy logs and 365 days for per-request usage                                                                                                                                                                                                                                | The router's own age cleanup                                                      | None in Project Brain (router settings)                                               | `operator` for logs, usage, and turns; `enforced` for ledger and app logs |
| Container logs                                                           | Docker stdout and stderr (every long-running service)                                                      | Size cap only: 10 MB × 5 files (about 50 MB per container); no time window                                                                                                                                                                                                                                                                                                                                                                                                                                           | Docker rotation                                                                   | None                                                                                  | `enforced`                                                                |
| Platform invitations, retired brain repos, sessions, verification tokens | Sign-in grants, retired repository records, signed-in sessions, and one-time verification tokens           | No window set                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | Removed by an admin action, sign-out, use, or user deletion; no scheduled cleanup | None                                                                                  | `enforced`                                                                |

## Deletion and erasure

A manual project delete is immediate. It removes every project-scoped record—members,
invitations, sources, sync history and proposals, files and documents, assistant
chats and drafts, skills and their versions, history, templates and rules, graph
runs, and activity—and it queues cleanup of the graph workspace and the served graph copy. The brain
repository on GitHub and the router's data are not deleted. The delete is
recorded in the audit log, including the brain repository's name.

A platform disconnect is different. It archives each affected project for 30
days, so a credential rotation or a reinstall can be recovered. It removes the
project's sources on the disconnected connection but leaves its files and brain
repository in place. During that time the remaining sources stop syncing and
the graph stops building. After 30 days the project is purged with the same
cleanup as a manual delete, including the served graph copy. Its GitHub repository is still left in place. Naming
the brain repository in the scheduled purge audit entry is planned.

**Planned.** The erasure policy will anonymise the `users` row in place,
replacing the name and email with placeholders and recording when it happened.
It sets a 30-day window for an erasure request and a one-year window for a
deactivated account. Router keys held only by that user will be revoked by the
web application. Because the yearly sweep cannot reach the router, it will list
keys it cannot reach for a super admin to revoke. These guarantees are not
enforced until the erasure work ships.

## What cleanup does not reach

- Brain-repository files and git history, including names, emails, and
  `finalized_by` metadata. Treat these as guidance only: Project Brain does not
  rewrite git history. The mirrored commit history of a code source
  (`raw/code-history/`) lists the public GitHub login of the author of each
  listed commit (empty when GitHub has none), and no author name or email
  field. Subjects are copied from the commit message, with ASCII email
  addresses replaced by [email]; an address with other letters is kept as
  written. Other personal text in a subject, such as a name, is
  not removed. Subjects get no credential scan; a secret pasted into a subject
  stays in the brain repo's git history. The history file is removed when the source is disconnected.
  When its repo leaves the scope, it is removed through a delete proposal that
  needs review, as for the mirrored files. The disconnect cleanup reaches it
  through the provider's path prefix and pattern.
- Backups made before the data was deleted or anonymised.
- Router data until it ages out under the router's own windows.
- Log lines already shipped, including the `kind: audit` line.
- A new sign-in with the same address creates a new user while the allowlist
  admits it.

## Backups

Once the 30-day erasure policy ships (`planned`), erased content can remain in a local database dump for about 124
days: 30 days before anonymisation plus about 94 days in the oldest monthly dump.
The default keeps 3 monthly dumps (`BACKUP_KEEP_MONTHS=3`); user erasure is
not implemented yet, and pre-upgrade dumps are pruned after each successful
snapshot (30 days, always keeping the newest 3). An off-host destination can
keep copies longer, because its retention is set there. Project Brain does not
edit retained backup contents. See [Backup and restore](BACKUP.md) for the
rotation and off-host rules.

## Router data

Project Brain's calls use one platform key for every project, and the router
has no per-key log delete. Router logs therefore cannot be purged per project,
and a project purge does not touch the router.

Router data ages out in the router's own windows. These are the deployment
policy values set in the router's settings; a router whose retention was never
set uses its own defaults of 7 days for call and proxy logs and 365 days for
per-request usage (see the Log retention section of the router docs):

- Call logs with their bodies and proxy logs: 30 days (one setting,
  `retention.callLogs`; the body files are deleted with their `call_logs` rows).
- Per-request usage: 45 days.
- Conversation turn nodes: 30 days.
- Cost ledger: 45 days.
- App logs: 7 days.

The first three are `operator` settings in the router. The cost ledger and app
logs are `enforced` by the router's maintenance job. Call logs are the only
place prompt and response bodies live in the router. `rawDataRetentionDays` is
an analytics floor, not the call-log deletion window.

## Brain-repo checklist

Deleting a project does not delete its brain repository. To remove it as well:

- Delete the repository on GitHub.
- Remove the GitHub App from the repository if no other project uses it.
- Git history keeps old commits, including in clones and forks.

## Legal hold

Legal hold is not supported yet. Deletion cannot be frozen for a customer or a
person.
