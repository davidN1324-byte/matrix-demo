#!/bin/bash
# First postgres start (empty $DATA_ROOT/postgres): roles and databases synapse, mas.
# Passwords from .env (SYNAPSE_DB_PASSWORD, MAS_DB_PASSWORD) are passed by docker-compose.yml.
# Synapse requires the C locale: it is set for the whole cluster (POSTGRES_INITDB_ARGS).
set -euo pipefail
for u in synapse mas; do
  var="$(echo "$u" | tr a-z A-Z)_DB_PASSWORD"
  pw="${!var:?$var is empty}"
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" -v u="$u" -v pw="$pw" <<'SQL'
CREATE ROLE :"u" LOGIN PASSWORD :'pw';
CREATE DATABASE :"u" OWNER :"u" TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C';
SQL
done
