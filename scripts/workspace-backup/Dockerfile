FROM offen/docker-volume-backup:v2

RUN apk add --no-cache age
COPY backup-init /usr/local/bin/backup-init
RUN chmod 755 /usr/local/bin/backup-init
ENTRYPOINT ["/usr/local/bin/backup-init"]
