#!/usr/bin/env bash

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

get_cache_id() {
  echo "app-$1"
}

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

instructions() {
  awk '{ if (sub(/\\$/, "")) { buf = buf $0 " " } else { print buf $0; buf = "" } }' "$1"
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/plain" "$TMP" "" "" ""
instructions "$TMP/plain" > "$TMP/plain.i"
RUN_LINE=$(grep '^RUN ' "$TMP/plain.i")

assert "one RUN in the builder" '[ "$(grep -c "^RUN " "$TMP/plain.i")" -eq 1 ]'
assert "install, build and prune share it" 'echo "$RUN_LINE" | grep -q "npm ci --include=dev" && echo "$RUN_LINE" | grep -q "npm run build" && echo "$RUN_LINE" | grep -q "npm prune --omit=dev --include=prod"'
assert "install runs before NODE_ENV=production" '[ "$(echo "$RUN_LINE" | grep -bo "npm ci" | cut -d: -f1)" -lt "$(echo "$RUN_LINE" | grep -bo "export NODE_ENV=production" | cut -d: -f1)" ]'
assert "no NODE_ENV before the install" '! sed -n "1,/^RUN /p" "$TMP/plain.i" | grep -q "^ENV NODE_ENV"'
assert "source copied before the RUN" '[ "$(grep -n "^COPY \. \.$" "$TMP/plain.i" | cut -d: -f1)" -lt "$(grep -n "^RUN " "$TMP/plain.i" | cut -d: -f1)" ]'
assert "npm audit and fund off" 'grep -q "^ENV NPM_CONFIG_AUDIT=false$" "$TMP/plain.i" && grep -q "^ENV NPM_CONFIG_FUND=false$" "$TMP/plain.i"'
assert "yarn and pnpm unchanged" 'echo "$RUN_LINE" | grep -q "yarn install --production --frozen-lockfile --ignore-scripts" && echo "$RUN_LINE" | grep -q "pnpm prune --prod"'
assert "NODE_ENV=production after the build" '[ "$(tail -1 "$TMP/plain.i")" = "ENV NODE_ENV=production" ]'

USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/custom" "$TMP" "npm run compile" "" ""
assert "BUILD_COMMAND in the same RUN" 'instructions "$TMP/custom" | grep "^RUN " | grep -q "npm run compile .*npm prune --omit=dev"'

USE_CACHE_MOUNTS=true nodejs_generate_builder "$TMP/mounts" "$TMP" "" "" ""
assert "cache mounts on the RUN" 'instructions "$TMP/mounts" | grep "^RUN " | grep -q "^RUN --mount=type=cache,id=app-npm,target=/root/.npm"'

USE_CACHE_MOUNTS=true nodejs_generate_builder "$TMP/s3" "$TMP" "" "bucket" "key"
instructions "$TMP/s3" > "$TMP/s3.i"
assert "S3 restore, install and save in one RUN" 'grep "^RUN --mount" "$TMP/s3.i" | grep -q "cp -rn /tmp/s3-npm-cache.*npm ci --include=dev.*npm prune --omit=dev.*cp -r /root/.npm/\* /tmp/buildkit-npm/"'
assert "S3 cache exported" 'grep -q "^RUN mkdir -p /cache/npm" "$TMP/s3.i"'

npm_setup_for() {
  local dir="$TMP/pj-$1"
  mkdir -p "$dir"
  echo "$2" > "$dir/package.json"
  USE_CACHE_MOUNTS=false nodejs_generate_builder "$dir/Dockerfile" "$dir" "" "" "" >/dev/null
  instructions "$dir/Dockerfile" | grep "^RUN " | grep -o 'npm pack "npm@[^"]*"' | sort -u
}

assert "no npm install without a request" '[ -z "$(npm_setup_for none "{}")" ]'
assert "engines.npm installs that npm" '[ "$(npm_setup_for engines "{\"engines\":{\"npm\":\"12.x\"}}")" = "npm pack \"npm@12.x\"" ]'
assert "packageManager npm wins over engines.npm" '[ "$(npm_setup_for pm "{\"packageManager\":\"npm@10.9.2+sha512.abc\",\"engines\":{\"npm\":\"12.x\"}}")" = "npm pack \"npm@10.9.2\"" ]'
assert "packageManager pnpm means no npm request" '[ -z "$(npm_setup_for pnpm "{\"packageManager\":\"pnpm@9.0.0\",\"engines\":{\"npm\":\"12.x\"}}")" ]'
assert "range with spaces and || kept whole" '[ "$(npm_setup_for range "{\"engines\":{\"npm\":\">=10 <12 || 12.x\"}}")" = "npm pack \"npm@>=10 <12 || 12.x\"" ]'
assert "shell characters ignored" '[ -z "$(npm_setup_for bad "{\"engines\":{\"npm\":\"1; rm -rf /\"}}")" ]'
assert "npm set up in both npm branches" '[ "$(npm_setup_for both "{\"engines\":{\"npm\":\"12.x\"}}" | wc -l | tr -d " ")" -eq 1 ] && [ "$(instructions "$TMP/pj-both/Dockerfile" | grep "^RUN " | grep -o "npm pack" | wc -l | tr -d " ")" -eq 2 ]'
assert "requested npm first on PATH for the whole RUN" 'instructions "$TMP/pj-both/Dockerfile" | grep "^RUN " | grep -q "export PATH=\"/opt/npm-bin:\$PATH\" && npm --version && npm ci --include=dev"'

mkdir -p "$TMP/pj-yarn"
echo "{\"engines\":{\"npm\":\"12.x\"}}" > "$TMP/pj-yarn/package.json"
touch "$TMP/pj-yarn/yarn.lock"
USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/pj-yarn/Dockerfile" "$TMP/pj-yarn" "" "" "" > "$TMP/pj-yarn/log"
assert "yarn project leaves npm alone" '! grep -q "npm pack" "$TMP/pj-yarn/Dockerfile" && ! grep -q "npm version requested" "$TMP/pj-yarn/log"'
nodejs_generate_runtime "$TMP/pj-yarn/runtime"
assert "no npm copy into runtime without a request" '! grep -q "/opt/npm" "$TMP/pj-yarn/runtime"'

npm_setup_for rt "{\"engines\":{\"npm\":\"12.x\"}}" >/dev/null
nodejs_generate_runtime "$TMP/pj-rt/runtime"
assert "requested npm copied into runtime and on PATH" 'grep -q "^COPY --from=builder /opt/npm /opt/npm$" "$TMP/pj-rt/runtime" && grep -q "^COPY --from=builder /opt/npm-bin /opt/npm-bin$" "$TMP/pj-rt/runtime" && grep -q "^ENV PATH=\"/opt/npm-bin:\${PATH}\"$" "$TMP/pj-rt/runtime"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
