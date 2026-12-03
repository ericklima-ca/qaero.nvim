#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONTAINER_NAME="qaero-test-pg-$$"
TLS_CONTAINER_NAME="qaero-test-pg-tls-$$"
PG_PORT="${QAERO_TEST_PG_PORT:-15432}"
PG_TLS_PORT="${QAERO_TEST_PG_TLS_PORT:-15433}"
PG_PASS="qaero_test_password"
TMP_CERT_DIR="$(mktemp -d)"

cleanup() {
  docker rm -f "${CONTAINER_NAME}" "${TLS_CONTAINER_NAME}" >/dev/null 2>&1 || true
  rm -rf "${TMP_CERT_DIR}"
}
trap cleanup EXIT

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Docker daemon is not running. Start Docker Desktop and re-run ./scripts/test-docker-pg.sh" >&2
  exit 1
fi

echo "==> Starting ephemeral PostgreSQL 16 container on port ${PG_PORT}..."
docker run -d --rm \
  --name "${CONTAINER_NAME}" \
  -e POSTGRES_USER=qaero \
  -e POSTGRES_PASSWORD="${PG_PASS}" \
  -e POSTGRES_DB=qaero_test \
  -p "127.0.0.1:${PG_PORT}:5432" \
  postgres:16-alpine >/dev/null

for _ in $(seq 1 40); do
  if docker exec "${CONTAINER_NAME}" pg_isready -U qaero -d qaero_test >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if ! docker exec "${CONTAINER_NAME}" pg_isready -U qaero -d qaero_test >/dev/null 2>&1; then
  echo "ERROR: PostgreSQL container did not become ready in time" >&2
  docker logs "${CONTAINER_NAME}" >&2 || true
  exit 1
fi

export QAERO_TEST_PG_URL="postgres://qaero:${PG_PASS}@127.0.0.1:${PG_PORT}/qaero_test?sslmode=disable"

# Also spin up a TLS-enabled PostgreSQL container to test verify-full and hostname mismatch rejection!
if command -v openssl >/dev/null 2>&1; then
  echo "==> Generating ephemeral CA + server certificate for TLS verify-full integration test..."
  openssl req -new -x509 -days 1 -nodes \
    -subj "/CN=qaero-test-ca" \
    -keyout "${TMP_CERT_DIR}/ca.key" \
    -out "${TMP_CERT_DIR}/ca.crt" >/dev/null 2>&1

  cat > "${TMP_CERT_DIR}/san.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = localhost

[v3_req]
subjectAltName = DNS:localhost,IP:127.0.0.1
EOF

  openssl req -new -nodes \
    -keyout "${TMP_CERT_DIR}/server.key" \
    -out "${TMP_CERT_DIR}/server.csr" \
    -config "${TMP_CERT_DIR}/san.cnf" >/dev/null 2>&1

  openssl x509 -req -days 1 \
    -in "${TMP_CERT_DIR}/server.csr" \
    -CA "${TMP_CERT_DIR}/ca.crt" \
    -CAkey "${TMP_CERT_DIR}/ca.key" \
    -CAcreateserial \
    -out "${TMP_CERT_DIR}/server.crt" \
    -extensions v3_req \
    -extfile "${TMP_CERT_DIR}/san.cnf" >/dev/null 2>&1

  chmod 600 "${TMP_CERT_DIR}/server.key"

  echo "==> Starting TLS-enabled PostgreSQL 16 container on port ${PG_TLS_PORT}..."
  docker run -d --rm \
    --name "${TLS_CONTAINER_NAME}" \
    -e POSTGRES_USER=qaero \
    -e POSTGRES_PASSWORD="${PG_PASS}" \
    -e POSTGRES_DB=qaero_test \
    -p "127.0.0.1:${PG_TLS_PORT}:5432" \
    -v "${TMP_CERT_DIR}:/certs:ro" \
    postgres:16-alpine \
    sh -c 'cp /certs/server.crt /certs/server.key /var/lib/postgresql/ && chown postgres:postgres /var/lib/postgresql/server.key && chmod 600 /var/lib/postgresql/server.key && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/server.crt -c ssl_key_file=/var/lib/postgresql/server.key' >/dev/null

  for _ in $(seq 1 40); do
    if docker exec "${TLS_CONTAINER_NAME}" pg_isready -U qaero -d qaero_test >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done

  if docker exec "${TLS_CONTAINER_NAME}" pg_isready -U qaero -d qaero_test >/dev/null 2>&1; then
    export QAERO_TEST_PG_TLS_URL="postgres://qaero:${PG_PASS}@127.0.0.1:${PG_TLS_PORT}/qaero_test"
    export QAERO_TEST_PG_CA="${TMP_CERT_DIR}/ca.crt"
  fi
fi

echo "==> Building qaero-engine..."
"${ROOT_DIR}/scripts/build.sh"

echo "==> Running Go PostgreSQL integration tests (with -race)..."
(cd "${ROOT_DIR}/engine" && go test -race -tags=integration -v -count=1 ./...)

echo "==> Running headless Neovim E2E tests..."
(cd "${ROOT_DIR}" && nvim --headless -u NONE -l tests/e2e/run.lua)

echo "==> Running benchmarks (including warm cached explorer metadata)..."
(cd "${ROOT_DIR}" && nvim --headless -u NONE -l tests/bench/run.lua)

echo "==> All Docker PostgreSQL integration & E2E tests passed!"
