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
assert "yarn 1 installs dev dependencies and ignores engines" 'echo "$RUN_LINE" | grep -q "yarn install --frozen-lockfile --production=false --ignore-engines" && echo "$RUN_LINE" | grep -q "yarn install --production --frozen-lockfile --ignore-scripts --ignore-engines"'
assert "pnpm installs dev dependencies and prunes without scripts" 'echo "$RUN_LINE" | grep -q "pnpm install --frozen-lockfile --prod=false" && echo "$RUN_LINE" | grep -q "pnpm prune --prod --ignore-scripts"'
assert "heroku-prebuild runs before the install" '[ "$(echo "$RUN_LINE" | grep -bo "npm run heroku-prebuild" | cut -d: -f1)" -lt "$(echo "$RUN_LINE" | grep -bo "npm ci" | cut -d: -f1)" ]'
assert "heroku-cleanup runs after the prune" '[ "$(echo "$RUN_LINE" | grep -bo "npm run heroku-cleanup" | cut -d: -f1)" -gt "$(echo "$RUN_LINE" | grep -bo "pnpm prune --prod --ignore-scripts" | cut -d: -f1)" ]'
assert "NODE_ENV=production after the build" '[ "$(tail -1 "$TMP/plain.i")" = "ENV NODE_ENV=production" ]'

USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/custom" "$TMP" "npm run compile" "" ""
assert "BUILD_COMMAND in the same RUN" 'instructions "$TMP/custom" | grep "^RUN " | grep -q "npm run compile .*npm prune --omit=dev"'

USE_CACHE_MOUNTS=true nodejs_generate_builder "$TMP/mounts" "$TMP" "" "" ""
assert "cache mounts on the RUN" 'instructions "$TMP/mounts" | grep "^RUN " | grep -q "^RUN --mount=type=cache,id=app-npm,target=/root/.npm"'

S3_CACHE_BUCKET=bucket CACHE_KEY=key USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/s3" "$TMP" ""
assert "no package cache copied into the image" '! grep -qE "package-cache|/cache/npm" "$TMP/s3"'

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
npm_setup_for both "{\"engines\":{\"npm\":\"12.x\"}}" >/dev/null
assert "npm set up once, in its own step before the source" '[ "$(instructions "$TMP/pj-both/Dockerfile" | grep -c "npm pack")" -eq 1 ] && instructions "$TMP/pj-both/Dockerfile" | grep -E "^(RUN npm_dir|COPY \. \.)" | head -1 | grep -q "npm pack"'
assert "requested npm first on PATH before the install" 'instructions "$TMP/pj-both/Dockerfile" | grep -E "^(ENV PATH=|COPY \. \.)" | head -1 | grep -qx "ENV PATH=\"/opt/npm-bin:\${PATH}\""'

mkdir -p "$TMP/pj-yarn"
echo "{\"engines\":{\"npm\":\"12.x\"}}" > "$TMP/pj-yarn/package.json"
touch "$TMP/pj-yarn/yarn.lock"
USE_CACHE_MOUNTS=false nodejs_generate_builder "$TMP/pj-yarn/Dockerfile" "$TMP/pj-yarn" "" "" "" > "$TMP/pj-yarn/log"
assert "yarn project leaves npm alone" '! grep -q "npm pack" "$TMP/pj-yarn/Dockerfile" && ! grep -q "npm version requested" "$TMP/pj-yarn/log"'
nodejs_generate_runtime "$TMP/pj-yarn/runtime"
assert "yarn is copied into the runtime" 'grep -q "/opt/npm .yarn@1.22.x. " "$TMP/pj-yarn/Dockerfile" && grep -q "^COPY --from=builder /opt/npm /opt/npm$" "$TMP/pj-yarn/runtime" && grep -q "^ENV PATH=\"/opt/npm-bin:\${PATH}\"$" "$TMP/pj-yarn/runtime"'
npm_setup_for bare "{}" >/dev/null
nodejs_generate_runtime "$TMP/pj-bare/runtime"
assert "no npm copy into runtime without a request" '! grep -q "/opt/npm" "$TMP/pj-bare/runtime"'

pm_case() {
  local dir="$TMP/pm-$1"
  mkdir -p "$dir"
  touch "$dir/$2"
  echo "$3" > "$dir/package.json"
  [ -z "$4" ] || printf '%b' "$4" > "$dir/.yarnrc.yml"
  USE_CACHE_MOUNTS=false nodejs_generate_builder "$dir/Dockerfile" "$dir" "" >/dev/null
  instructions "$dir/Dockerfile" > "$dir/i"
}
pm_spec() { sed -nE 's/^RUN npm install -g --prefix \/opt\/npm "([^"]*)".*/\1/p' "$TMP/pm-$1/i"; }

pm_case y4 yarn.lock '{"packageManager":"yarn@4.9.2+sha512.abc"}' 'nodeLinker: node-modules\n'
assert "Yarn 4 from packageManager" '[ "$(pm_spec y4)" = "@yarnpkg/cli-dist@4.9.2" ]'
assert "Yarn 4 install, build and prune commands" 'grep -q "elif \[ -f yarn.lock \]; then yarn install --immutable;" "$TMP/pm-y4/i" && grep -q "yarn run build" "$TMP/pm-y4/i" && grep -q "yarn workspaces focus --all --production" "$TMP/pm-y4/i" && ! grep -q -- "--frozen-lockfile --ignore-scripts" "$TMP/pm-y4/i"'
assert "node-modules linker keeps the global cache" '! grep -q YARN_ENABLE_GLOBAL_CACHE "$TMP/pm-y4/i"'
pm_case ypath yarn.lock '{"scripts":{"postinstall":"husky"}}' 'yarnPath: .yarn/releases/yarn-4.9.2.cjs\n'
assert "yarnPath runs through Yarn 1" '[ "$(pm_spec ypath)" = "yarn@1.22.x" ] && grep -q "yarn install --immutable" "$TMP/pm-ypath/i"'
assert "Plug and Play cache stays in the app" 'grep -qx "ENV YARN_ENABLE_GLOBAL_CACHE=false" "$TMP/pm-ypath/i"'
assert "no Yarn 4 prune with install scripts" '! grep -q "workspaces focus" "$TMP/pm-ypath/i"'
pm_case y1 yarn.lock '{"engines":{"yarn":"1.19.1"}}'
assert "Yarn 1 from engines.yarn" '[ "$(pm_spec y1)" = "yarn@1.19.1" ] && grep -q "yarn install --frozen-lockfile" "$TMP/pm-y1/i"'
pm_case p9 pnpm-lock.yaml '{"engines":{"pnpm":"9.x"}}'
assert "pnpm from engines.pnpm" '[ "$(pm_spec p9)" = "pnpm@9.x" ]'
nodejs_generate_runtime "$TMP/pm-p9/runtime"
assert "pnpm does not reinstall at start" 'grep -qx "ENV pnpm_config_verify_deps_before_run=warn" "$TMP/pm-p9/runtime"'
pm_case ppm pnpm-lock.yaml '{"packageManager":"pnpm@10.28.0+sha512.a","engines":{"pnpm":"9.x"}}'
assert "packageManager wins over engines.pnpm" '[ "$(pm_spec ppm)" = "pnpm@10.28.0" ]'
pm_case pbad pnpm-lock.yaml '{"engines":{"pnpm":"$(id)"}}'
assert "invalid pnpm request is ignored" '[ "$(pm_spec pbad)" = "pnpm" ]'

npm_setup_for rt "{\"engines\":{\"npm\":\"12.x\"}}" >/dev/null
nodejs_generate_runtime "$TMP/pj-rt/runtime"
assert "requested npm copied into runtime and on PATH" 'grep -q "^COPY --from=builder /opt/npm /opt/npm$" "$TMP/pj-rt/runtime" && grep -q "^COPY --from=builder /opt/npm-bin /opt/npm-bin$" "$TMP/pj-rt/runtime" && grep -q "^ENV PATH=\"/opt/npm-bin:\${PATH}\"$" "$TMP/pj-rt/runtime"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
