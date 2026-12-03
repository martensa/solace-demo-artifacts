#!/bin/bash
set -euo pipefail

# =============================================================
# postgres-init.sh -- database and role `nisshi` in the lab
# Postgres (compose container `postgres`) for the broker nisshi
# (its Kafka log, PostgreSQL engine).
# =============================================================
# Only `docker exec` into the running container (never compose
# up/down/recreate). Idempotent: creates what is missing, sets the
# role password from NISSHI_PG_PASSWORD (.env) on every run. SQL goes
# through stdin only; the password is never in argv or in output.
#
#   ./scripts/postgres-init.sh   # create or update DB/role nisshi
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

case "${1:-}" in
  "") ;;
  -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

no_xtrace
load_env
check_fixed_names
docker_ok

printf '%s' "$NISSHI_PG_PASSWORD" | grep -Eq '^[0-9a-f]{48}$' ||
  die "NISSHI_PG_PASSWORD in .env must be 48 hex characters (run ./start.sh)."
docker container inspect "$PG_CONTAINER" >/dev/null 2>&1 ||
  die "container 'postgres' not found (lab Postgres, ~/docker-compose/postgres; never created from here)."
pg_running || die "container 'postgres' is not running (docker start postgres)."
pg_wait_ready || die "Postgres in container 'postgres' not ready after 60 s."

role_before="$(echo "SELECT 1 FROM pg_roles WHERE rolname = 'nisshi';" | psql_admin -At)"
db_before="$(echo "SELECT 1 FROM pg_database WHERE datname = 'nisshi';" | psql_admin -At)"

# Unquoted heredoc: only $NISSHI_PG_PASSWORD (hex) is expanded;
# \gexec stays literal. Statement logging off for this session, also
# for failing statements (log_min_error_statement), so the ALTER ROLE
# with the password never reaches the server log.
psql_admin <<SQL
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = panic;
SELECT 'CREATE ROLE nisshi LOGIN'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'nisshi')\gexec
ALTER ROLE nisshi WITH LOGIN PASSWORD '$NISSHI_PG_PASSWORD';
SELECT 'CREATE DATABASE nisshi OWNER nisshi'
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'nisshi')\gexec
REVOKE CONNECT ON DATABASE nisshi FROM PUBLIC;
GRANT CONNECT ON DATABASE nisshi TO nisshi;
SQL

if [ "$role_before" = 1 ]; then info "role nisshi: present (password set from .env)"; else info "role nisshi: created"; fi
if [ "$db_before" = 1 ]; then info "database nisshi: present"; else info "database nisshi: created"; fi
