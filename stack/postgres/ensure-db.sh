#!/bin/bash
# db-init service (docker-compose.yml), on every stack start: role and database authentik.
# Missing — creates them; present — only updates the password from .env (AUTHENTIK_DB_PASSWORD). Does not touch synapse and mas.
# Database locale C, like the whole cluster (POSTGRES_INITDB_ARGS).
set -euo pipefail
: "${AUTHENTIK_DB_PASSWORD:?AUTHENTIK_DB_PASSWORD is empty in .env}"
psql -v ON_ERROR_STOP=1 -q -v pw="$AUTHENTIK_DB_PASSWORD" <<'SQL'
SELECT 'CREATE ROLE authentik LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'authentik')\gexec
ALTER ROLE authentik WITH LOGIN PASSWORD :'pw';
SELECT 'CREATE DATABASE authentik OWNER authentik TEMPLATE template0 ENCODING ''UTF8'' LC_COLLATE ''C'' LC_CTYPE ''C'''
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'authentik')\gexec
SQL
echo "Database authentik is ready."
