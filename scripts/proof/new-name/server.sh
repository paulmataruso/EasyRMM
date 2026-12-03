#!/bin/sh
# The proof's server, started as scripts/e2e/start-server.sh starts one (fresh database, roles, key, data directory),
# except that it serves TLS itself in internal mode on 127.0.0.1 and gets Let's Encrypt-style certificates from Pebble.
set -eu
D=${PROOF_DIR:-$(cd "$(dirname "$0")" && pwd)/work}
mkdir -p "$D"
pgport=${PROOF_PG_PORT:-55923}
admin_url="postgres://postgres:easyrmm-test-only@127.0.0.1:$pgport/postgres?sslmode=disable"
db=easyrmm_proof
owner_pw=$(openssl rand -hex 24)
app_pw=$(openssl rand -hex 24)
psql "$admin_url" -v ON_ERROR_STOP=1 -q -v owner_pw="$owner_pw" -v app_pw="$app_pw" -v db="$db" <<'SQL'
SET password_encryption = 'scram-sha-256';
SELECT format('CREATE ROLE easyrmm_owner LOGIN') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'easyrmm_owner') \gexec
SELECT format('CREATE ROLE easyrmm_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'easyrmm_app') \gexec
ALTER ROLE easyrmm_owner LOGIN PASSWORD :'owner_pw';
ALTER ROLE easyrmm_app LOGIN PASSWORD :'app_pw';
DROP DATABASE IF EXISTS :"db" WITH (FORCE);
CREATE DATABASE :"db" OWNER easyrmm_owner ENCODING 'UTF8' TEMPLATE template0;
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"db" TO easyrmm_app;
\connect :"db"
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL
echo $$ > "$D/server.pid"
run=$D/run
rm -rf "$run"
mkdir -p "$run/data" "$run/meshcentral" "$run/agents"
chmod 700 "$run/data" "$run/meshcentral"
patching_key=$(openssl rand -base64 32)
EASYRMM_PUBLIC_URL=https://127.0.0.1:19443 \
EASYRMM_TLS_MODE=internal \
EASYRMM_LISTEN_HTTPS=127.0.0.1:19443 \
EASYRMM_LISTEN_HTTP=127.0.0.1:19080 \
EASYRMM_LISTEN_HEALTH=127.0.0.1:19444 \
EASYRMM_LISTEN_MESH_CERT=127.0.0.1:19448 \
EASYRMM_MESH_CERT_URL=https://127.0.0.1:19448 \
EASYRMM_ACME_DIRECTORY=https://127.0.0.1:19400/dir \
EASYRMM_ACME_CA_FILE=$D/pebble/minica.pem \
EASYRMM_IP_ADDRESSES=127.0.0.1 \
EASYRMM_DATA_DIR=$run/data \
EASYRMM_MESH_CONFIG_DIR=$run/meshcentral \
EASYRMM_MESH_INTERNAL_URL=http://127.0.0.1:19445 \
EASYRMM_AGENT_DIR=$run/agents \
EASYRMM_DATABASE_URL="postgres://easyrmm_app:$app_pw@127.0.0.1:$pgport/$db?sslmode=disable" \
EASYRMM_DATABASE_MIGRATION_URL="postgres://easyrmm_owner:$owner_pw@127.0.0.1:$pgport/$db?sslmode=disable" \
EASYRMM_SECRET_KEY=$(openssl rand -base64 32) \
EASYRMM_PATCHING_KEY=$patching_key \
EASYRMM_PATCHING_URL=http://127.0.0.1:19446 \
EASYRMM_LOG_LEVEL=info \
exec "$D/bin/easyrmm-server" serve
