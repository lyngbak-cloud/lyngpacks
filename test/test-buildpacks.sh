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
source "$ROOT_DIR/lib/buildpacks.sh"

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

line_of() {
  grep -n -- "$2" "$1" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/npm" "$TMP/yarn" "$TMP/pnpm"
touch "$TMP/npm/package.json" "$TMP/npm/package-lock.json"
touch "$TMP/yarn/package.json" "$TMP/yarn/yarn.lock"
touch "$TMP/pnpm/package.json" "$TMP/pnpm/pnpm-lock.yaml"

USE_CACHE_MOUNTS=true buildpack_generate_deps "$TMP/yarn.df" nodejs "$TMP/yarn"
instructions "$TMP/yarn.df" > "$TMP/yarn.i"
assert "yarn installed in its own RUN before the lockfile COPY" '[ "$(line_of "$TMP/yarn.i" "^RUN npm install -g --prefix /opt/npm .yarn@1.22.x. ")" -lt "$(line_of "$TMP/yarn.i" "^COPY package.json yarn.lock")" ]'
assert "yarn cache mount targets the root yarn cache" 'grep -q "target=/usr/local/share/.cache/yarn" "$TMP/yarn.i"'
assert "yarn install keeps frozen lockfile" 'grep "^RUN --mount" "$TMP/yarn.i" | grep -q "yarn install --frozen-lockfile --production=false --ignore-engines$"'

USE_CACHE_MOUNTS=true buildpack_generate_deps "$TMP/pnpm.df" nodejs "$TMP/pnpm"
instructions "$TMP/pnpm.df" > "$TMP/pnpm.i"
assert "pnpm installed in its own RUN before the lockfile COPY" '[ "$(line_of "$TMP/pnpm.i" "^RUN npm install -g --prefix /opt/npm .pnpm. ")" -lt "$(line_of "$TMP/pnpm.i" "^COPY package.json pnpm-lock.yaml")" ]'
assert "pnpm cache mount targets the root pnpm store" 'grep -q "target=/root/.local/share/pnpm/store" "$TMP/pnpm.i"'

USE_CACHE_MOUNTS=true buildpack_generate_deps "$TMP/npm.df" nodejs "$TMP/npm"
instructions "$TMP/npm.df" > "$TMP/npm.i"
assert "npm has no package manager install" '! grep -q "npm install -g" "$TMP/npm.i"'
assert "npm cache mount on /root/.npm" 'grep "^RUN --mount" "$TMP/npm.i" | grep -q "target=/root/.npm.* npm ci --include=dev || npm install --include=dev$"'

USE_CACHE_MOUNTS=false buildpack_generate_deps "$TMP/yarn-nomount.df" nodejs "$TMP/yarn"
assert "no cache mounts when disabled" '! grep -q -- "--mount" "$TMP/yarn-nomount.df"'

deps_for() {
  mkdir -p "$TMP/d-$1"
  echo "$2" > "$TMP/d-$1/package.json"
  USE_CACHE_MOUNTS=false buildpack_generate_deps "$TMP/d-$1.df" nodejs "$TMP/d-$1"
  instructions "$TMP/d-$1.df" > "$TMP/d-$1.i"
}

deps_for plain '{}'
assert "registry config is copied with the lockfile" 'grep -qx "COPY package.json package-lock.json\* .npmrc\* .yarnrc\* ./" "$TMP/d-plain.i"'
for c in 'post|{"scripts":{"postinstall":"node x.js"}}' 'ws|{"workspaces":["packages/*"]}' 'file|{"dependencies":{"a":"file:./a"}}'; do
  deps_for "${c%%|*}" "${c#*|}"
  assert "full source before the install for ${c%%|*}" '[ "$(line_of "$TMP/d-${c%%|*}.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/d-${c%%|*}.i" "^RUN npm ci")" ]'
done
deps_for prebuild '{"scripts":{"heroku-prebuild":"node x.js"}}'
assert "heroku-prebuild runs before the install" 'grep -q "^RUN npm run heroku-prebuild && (npm ci" "$TMP/d-prebuild.i" && grep -q "^COPY \. \.$" "$TMP/d-prebuild.i"'
mkdir -p "$TMP/d-berry"; touch "$TMP/d-berry/yarn.lock"
deps_for berry '{"packageManager":"yarn@4.9.2+sha512.abc"}'
assert "declared Yarn 4 is installed" 'grep -q "/opt/npm .@yarnpkg/cli-dist@4.9.2. " "$TMP/d-berry.i" && grep -qx "RUN yarn install --immutable" "$TMP/d-berry.i" && grep -qx "COPY \. \." "$TMP/d-berry.i"'
buildpack_generate_build "$TMP/berry-build" nodejs "$TMP/d-berry"
assert "Yarn 4 runs the scripts" 'grep -q "yarn run build;" "$TMP/berry-build" && ! grep -q "npm run" "$TMP/berry-build"'
buildpack_generate_build "$TMP/npm-build" nodejs "$TMP/npm"
assert "heroku-cleanup runs after the build" 'instructions "$TMP/npm-build" | grep -q "npm run build; fi *&& if grep -q .\"heroku-cleanup\". package.json 2>/dev/null; then npm run heroku-cleanup; fi"'

buildpack_generate_runtime_copies "$TMP/node-rt" false nodejs:26
assert "runtime installs libatomic1 when node cannot start" 'instructions "$TMP/node-rt" | grep "^RUN /usr/local/bin/node --version" | grep -q "apt-get install -y --no-install-recommends libatomic1"'

buildpack_generate_runtime_copies "$TMP/py.df" false python:3.12.4
assert "python stdlib copied into its own directory" 'grep -q "^COPY --from=builder /usr/local/lib/python3.12 /usr/local/lib/python3.12$" "$TMP/py.df"'
assert "no flattening python glob" '! grep -q "/usr/local/lib/python\* " "$TMP/py.df"'

cat > "$TMP/runtime.df" <<'EOF'
FROM node:22 AS builder
COPY --from=other /build /app
FROM python:3.12-slim
RUN apt-get update
WORKDIR /app
COPY --from=builder --chown=1000:1000 /build /app
COPY --from=builder /opt/venv /opt/venv
EOF
buildpack_insert_runtime_copies "$TMP/runtime.df" false nodejs:22.16.0
assert "runtime copies land before the app COPY in the runtime stage" '[ "$(line_of "$TMP/runtime.df" "^COPY --from=builder /usr/local/bin/node")" -lt "$(line_of "$TMP/runtime.df" "^COPY --from=builder --chown=1000:1000 /build /app$")" ] && [ "$(line_of "$TMP/runtime.df" "^COPY --from=builder /usr/local/bin/node")" -gt "$(line_of "$TMP/runtime.df" "^RUN apt-get update$")" ]'
assert "builder stage untouched" '[ "$(sed -n 2p "$TMP/runtime.df")" = "COPY --from=other /build /app" ]'

buildpack_insert_runtime_copies "$TMP/dhi.df" true nodejs:22
assert "no runtime copies for DHI" '[ ! -e "$TMP/dhi.df" ]'

mkdir -p "$TMP/nodepy"
echo 'flask' > "$TMP/nodepy/requirements.txt"
echo '{"scripts":{"start":"node index.js"}}' > "$TMP/nodepy/package.json"
assert "release default process follows the chosen language" 'RELEASE_LANGUAGE=nodejs "$ROOT_DIR/bin/release" "$TMP/nodepy" 2>/dev/null | grep -q "web: npm start"'
mkdir -p "$TMP/server"
echo '{}' > "$TMP/server/package.json"
touch "$TMP/server/server.js"
assert "server.js is the default without a start script" 'RELEASE_LANGUAGE=nodejs "$ROOT_DIR/bin/release" "$TMP/server" | grep -q "web: node server.js"'
touch "$TMP/server/index.js"
assert "index.js still comes first" 'RELEASE_LANGUAGE=nodejs "$ROOT_DIR/bin/release" "$TMP/server" | grep -q "web: node index.js"'
assert "release still detects on its own" '"$ROOT_DIR/bin/release" "$TMP/nodepy" 2>/dev/null | grep -q "web: python"'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
