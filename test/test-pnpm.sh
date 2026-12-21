#!/usr/bin/env bash
# Tests that a pnpm install survives a dependency whose build script nobody
# approved, both as the primary language and as an additional buildpack.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

source "$ROOT_DIR/lib/common.sh"
source "$ROOT_DIR/lib/nodejs.sh"
source "$ROOT_DIR/lib/buildpacks.sh"

assert() {
  local test_name="$1"
  local condition="$2"
  TESTS_RUN=$((TESTS_RUN + 1))
  echo -n "Testing $test_name... "
  if eval "$condition"; then
    echo -e "${GREEN}PASSED${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    echo -e "${RED}FAILED${NC}"
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

get_cache_id() { echo "$1"; } # defined in bin/build

touch "$TMP/pnpm-lock.yaml"

set_before_install() {
  awk '/^ENV pnpm_config_strict_dep_builds=false$/ { set = NR } /pnpm install/ && !install { install = NR } END { exit !(set && install && set < install) }' "$1"
}

for mounts in true false; do
  USE_CACHE_MOUNTS=$mounts

  nodejs_generate_builder "$TMP/primary-$mounts" "$TMP" ""
  assert "primary Node.js, cache mounts $mounts" 'set_before_install "$TMP/primary-$mounts"'

  buildpack_generate_deps "$TMP/additional-$mounts" nodejs "$TMP"
  assert "additional Node.js, cache mounts $mounts" 'set_before_install "$TMP/additional-$mounts"'
done

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
