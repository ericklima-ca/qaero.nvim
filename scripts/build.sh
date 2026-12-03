#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE_DIR="${ROOT_DIR}/engine"
BIN_DIR="${ROOT_DIR}/bin"
VERSION="${QAERO_VERSION:-0.1.0-dev}"
COMMIT="${QAERO_COMMIT:-$(git -C "${ROOT_DIR}" rev-parse --short HEAD 2>/dev/null || echo unknown)}"
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

mkdir -p "${BIN_DIR}"

LDFLAGS="-s -w -X qaero.nvim/engine/internal/app.Version=${VERSION} -X qaero.nvim/engine/internal/app.Commit=${COMMIT} -X qaero.nvim/engine/internal/app.BuildDate=${BUILD_DATE}"

if [[ "${1:-}" == "--release" ]]; then
  DIST_DIR="${ROOT_DIR}/dist"
  mkdir -p "${DIST_DIR}"
  rm -f "${DIST_DIR}/SHA256SUMS"

  TARGETS=(
    "darwin/arm64"
    "darwin/amd64"
    "linux/amd64"
    "linux/arm64"
    "windows/amd64"
    "windows/arm64"
  )

  for target in "${TARGETS[@]}"; do
    IFS="/" read -r GOOS GOARCH <<< "${target}"
    EXT=""
    if [[ "${GOOS}" == "windows" ]]; then
      EXT=".exe"
    fi
    OUT="${DIST_DIR}/qaero-engine-${VERSION}-${GOOS}-${GOARCH}${EXT}"
    echo "Building ${OUT}..."
    (
      cd "${ENGINE_DIR}"
      CGO_ENABLED=0 GOOS="${GOOS}" GOARCH="${GOARCH}" \
        go build -trimpath -ldflags "${LDFLAGS}" -o "${OUT}" ./cmd/qaero-engine
    )
  done

  (
    cd "${DIST_DIR}"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum qaero-engine-* > SHA256SUMS
    else
      shasum -a 256 qaero-engine-* > SHA256SUMS
    fi
  )
  echo "Release artifacts written to ${DIST_DIR}"
else
  OUT="${BIN_DIR}/qaero-engine"
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* || "$(uname -s)" == CYGWIN* ]]; then
    OUT="${OUT}.exe"
  fi
  echo "Building ${OUT}..."
  (
    cd "${ENGINE_DIR}"
    CGO_ENABLED=0 go build -trimpath -ldflags "${LDFLAGS}" -o "${OUT}" ./cmd/qaero-engine
  )
  echo "Built ${OUT}"
fi
