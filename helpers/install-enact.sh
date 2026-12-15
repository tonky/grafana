#!/usr/bin/env bash
# Install checksum-verified `enact` and `enve` binaries pinned by `.enact/ci_binaries.cue`
# for macOS (Apple Silicon) and Linux (x86_64 / aarch64).
#
# Usage:
#   ./helpers/install-enact.sh [--dir <install-dir>]
#
# Security & atomicity (1314-opus-mac-fallback):
# - Uses `curl` (never triggers macOS `com.apple.quarantine`).
# - ALL platforms ALWAYS verify against repo-committed 64-char hex SHA-256 pins
#   (Linux from `.enact/ci_binaries.cue`; macOS from hardcoded pins below).
# - Never accepts env-overridable checksum/repo pins and NEVER falls back to
#   same-release `SHA256SUMS` files.
# - Downloads and verifies BOTH `enact` and `enve` before replacing either in `INSTALL_DIR`.
# - Handles checkout and install paths containing spaces.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_DIR="${ENACT_INSTALL_DIR:-$HOME/.local/bin}"

# Repo-committed macOS Apple Silicon SHA-256 pins matching `.enact/ci_binaries.cue`
# (`enact-bin-2e63cdf62bb9aad7-cb-e21ae1a1dc65`). Never overridable via environment.
readonly MACOS_AARCH64_ENACT_SHA256="1c0b6d0a2a9be79bb824f11c56be06841bb56860ab3574844a9bb3f8513f7a2f"
readonly MACOS_AARCH64_ENVE_SHA256="5be433107ede433aa8eb1e228bd89d3922f5b455a01732d446721e0a90838dc9"

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      INSTALL_DIR="${2:?--dir requires a path}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--dir <install-dir>]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

OS="$(uname -s)"
ARCH="$(uname -m)"
case "${OS}:${ARCH}" in
  Darwin:arm64|Darwin:aarch64) PLAT="macos-aarch64" ;;
  Linux:x86_64|Linux:amd64)    PLAT="linux-x86_64" ;;
  Linux:aarch64|Linux:arm64)   PLAT="linux-aarch64" ;;
  *)
    echo "Unsupported platform: ${OS}/${ARCH} (supported: macOS arm64, Linux x86_64, Linux aarch64)" >&2
    exit 1
    ;;
esac

PINS_FILE="$REPO_ROOT/.enact/ci_binaries.cue"
if [ ! -f "$PINS_FILE" ]; then
  echo "Missing $PINS_FILE; run from a Grafana enact checkout." >&2
  exit 1
fi

TAG="$(sed -nE 's/^[[:space:]]*tag="([^"]+)"[[:space:]]*$/\1/p' "$PINS_FILE" | head -n 1)"
BASE_TEMPLATE="$(sed -nE 's/^[[:space:]]*base="([^"]+)"[[:space:]]*$/\1/p' "$PINS_FILE" | head -n 1)"
if [ -z "$TAG" ] || [ -z "$BASE_TEMPLATE" ]; then
  echo "Could not parse release tag/base from $PINS_FILE" >&2
  exit 1
fi
BASE="${BASE_TEMPLATE/\$tag/$TAG}"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "Neither sha256sum nor shasum found on PATH" >&2
    return 1
  fi
}

is_valid_sha256() {
  case "${1:-}" in
    ""|*[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 64 ]
}

# Strictly repo-committed SHA-256 lookup (never remote SHA256SUMS, never env overrides).
repo_pinned_sha_for() {
  local asset="$1"
  case "$asset" in
    enact-linux-aarch64) sed -nE 's/.*P=linux-aarch64;.*S_enact="([0-9a-f]{64})".*/\1/p' "$PINS_FILE" | head -n 1 ;;
    enve-linux-aarch64)  sed -nE 's/.*P=linux-aarch64;.*S_enve="([0-9a-f]{64})".*/\1/p' "$PINS_FILE" | head -n 1 ;;
    enact-linux-x86_64)  sed -nE 's/.*P=linux-x86_64;.*S_enact="([0-9a-f]{64})".*/\1/p' "$PINS_FILE" | head -n 1 ;;
    enve-linux-x86_64)   sed -nE 's/.*P=linux-x86_64;.*S_enve="([0-9a-f]{64})".*/\1/p' "$PINS_FILE" | head -n 1 ;;
    enact-macos-aarch64) printf '%s\n' "$MACOS_AARCH64_ENACT_SHA256" ;;
    enve-macos-aarch64)  printf '%s\n' "$MACOS_AARCH64_ENVE_SHA256" ;;
    *) return 0 ;;
  esac
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/enact-install.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "📦 Downloading and verifying enact & enve ($PLAT) from $TAG..."

# Phase 1: verify pins exist, then download and verify BOTH binaries before mutating INSTALL_DIR.
for bin in enact enve; do
  asset="${bin}-${PLAT}"
  expected="$(repo_pinned_sha_for "$asset")"
  if ! is_valid_sha256 "$expected"; then
    echo "❌ Refusing unpinned install: no repo-committed 64-char hex SHA-256 pin for $asset in $TAG." >&2
    exit 1
  fi
  tmp_bin="$TMP_DIR/$bin"
  curl -fsSL --retry 4 --retry-delay 2 --connect-timeout 20 --max-time 120 \
    "$BASE/$asset" -o "$tmp_bin"

  actual="$(sha256_of "$tmp_bin")"
  if [ "$actual" != "$expected" ]; then
    echo "❌ Checksum mismatch for $asset (repo pin): expected $expected, got $actual" >&2
    exit 1
  fi
  echo "   ✅ $asset verified against repo-committed SHA-256"
  chmod +x "$tmp_bin"
done

# Phase 2: install both verified binaries together.
mkdir -p "$INSTALL_DIR"
for bin in enact enve; do
  mv -f "$TMP_DIR/$bin" "$INSTALL_DIR/$bin"
  echo "   ✅ installed $INSTALL_DIR/$bin"
done

case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    echo ""
    echo "ℹ️  Add $INSTALL_DIR to your PATH (or invoke \"$INSTALL_DIR/enact\" directly):"
    echo "   export PATH=\"$INSTALL_DIR:\$PATH\""
    ;;
esac

echo ""
echo "✅ Installed. Next step:"
echo "   export PATH=\"$INSTALL_DIR:\$PATH\" && enact setup --fix --skip-prepare"
