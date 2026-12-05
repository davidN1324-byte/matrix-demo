# backup container (profile backup): restic snapshots to the matrix-backup partition. docs/stack/backup.md
# Base: the same image as the DB (pg_dump of the same version, no extra download); restic is a static binary.
# restic image and version: docker-compose.yml (RESTIC_IMAGE; newer — scripts/image-update.sh)
# The default only silences BuildKit (InvalidDefaultArgInFrom); compose always passes its own value
ARG RESTIC_IMAGE=restic/restic:0.19.1
FROM ${RESTIC_IMAGE} AS restic

FROM postgres:16.16
COPY --from=restic /usr/bin/restic /usr/bin/restic
COPY backupd.sh /usr/local/bin/backupd.sh
ENTRYPOINT ["bash", "/usr/local/bin/backupd.sh"]
CMD ["loop"]
