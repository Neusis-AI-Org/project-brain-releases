FROM prodrigestivill/postgres-backup-local:16

RUN apt-get update && apt-get install -y --no-install-recommends age && rm -rf /var/lib/apt/lists/*
# Upstream /backup.sh sources /env.sh on every run, scheduled or started by hand
# (docker compose exec postgres-backup /backup.sh). Pick the dump suffix there
# from the recipient, so a manual run writes the same kind of file as the nightly one.
RUN printf '%s\n' '' \
      'if [ -n "${BACKUP_AGE_RECIPIENT:-}" ]; then BACKUP_SUFFIX=.sql.gz.age; else BACKUP_SUFFIX=.sql.gz; fi' \
      'export BACKUP_SUFFIX' >> /env.sh
COPY pg_dump /usr/local/bin/pg_dump
COPY backup-init /usr/local/bin/backup-init
COPY encrypt-existing /hooks/10-encrypt-existing
RUN chmod 755 /usr/local/bin/pg_dump /usr/local/bin/backup-init /hooks/10-encrypt-existing
CMD ["/usr/local/bin/backup-init"]
