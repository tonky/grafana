#!/usr/bin/env bash
# What the postgres_tests and pgvector blocks' images set up
# (devenv/docker/blocks/postgres_tests, devenv/docker/blocks/pgvector):
# superuser grafanatest/grafanatest owning its database (POSTGRES_USER, POSTGRES_PASSWORD),
# setup.sql's grafanadstest (which only grafanatest may connect to), and grafana_vectors
# with the pgvector (`vector`) extension enabled. Idempotent: the service's postStart, on
# every start of a kept data directory too.
set -euo pipefail
port="${1:?usage: postgres-setup.sh <port>}"
psql -h 127.0.0.1 -p "${port}" -U postgres -d postgres -v ON_ERROR_STOP=1 -q <<'SQL'
SELECT 'CREATE ROLE grafanatest SUPERUSER LOGIN PASSWORD ''grafanatest'''
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafanatest')\gexec
SELECT 'CREATE DATABASE grafanatest OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafanatest')\gexec
SELECT 'CREATE DATABASE grafanadstest OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafanadstest')\gexec
SELECT 'CREATE DATABASE grafana_vectors OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafana_vectors')\gexec
SELECT 'CREATE DATABASE grafanatest_1 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafanatest_1')\gexec
SELECT 'CREATE DATABASE grafanatest_2 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafanatest_2')\gexec
SELECT 'CREATE DATABASE grafanatest_3 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafanatest_3')\gexec
SELECT 'CREATE DATABASE grafana_vectors_1 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafana_vectors_1')\gexec
SELECT 'CREATE DATABASE grafana_vectors_2 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafana_vectors_2')\gexec
SELECT 'CREATE DATABASE grafana_vectors_3 OWNER grafanatest'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'grafana_vectors_3')\gexec
REVOKE CONNECT ON DATABASE grafanadstest FROM PUBLIC;
GRANT CONNECT ON DATABASE grafanadstest TO grafanatest;
SQL
for db in grafanatest grafana_vectors grafanatest_1 grafanatest_2 grafanatest_3 grafana_vectors_1 grafana_vectors_2 grafana_vectors_3; do
	psql -h 127.0.0.1 -p "${port}" -U postgres -d "${db}" -v ON_ERROR_STOP=1 -q \
		-c 'CREATE EXTENSION IF NOT EXISTS vector;'
done
