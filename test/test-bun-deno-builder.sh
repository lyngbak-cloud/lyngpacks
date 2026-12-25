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
source "$ROOT_DIR/lib/bun.sh"
source "$ROOT_DIR/lib/deno.sh"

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
  awk '{ if (sub(/\\$/, "")) { buf = buf $0 " " } else { print buf $0; buf = "" } }' "$1" | grep -vE '^(#|$)'
}

line_of() {
  grep -nE "$2" "$1" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

bun_case() {
  local name="$1" pkg="$2" mounts="${3:-false}"
  mkdir -p "$TMP/bun-$name"
  echo "$pkg" > "$TMP/bun-$name/package.json"
  USE_CACHE_MOUNTS=$mounts bun_generate_builder "$TMP/bun-$name/Dockerfile" "$TMP/bun-$name" "" >/dev/null
  instructions "$TMP/bun-$name/Dockerfile" > "$TMP/bun-$name.i"
}

bun_case plain '{"dependencies":{"hono":"4.0.0"}}'
assert "bun copies manifest, lockfile, bunfig and npmrc first" 'grep -qx "COPY package.json bun.lock\* bunfig.toml\* .npmrc\* ./" "$TMP/bun-plain.i"'
assert "bun installs before copying source" '[ "$(line_of "$TMP/bun-plain.i" "^RUN bun install")" -lt "$(line_of "$TMP/bun-plain.i" "^COPY \. \.$")" ]'
assert "bun always leaves a node_modules dir" 'grep -q "^RUN bun install && mkdir -p node_modules$" "$TMP/bun-plain.i"'

bun_case mounts '{}' true
assert "bun cache mount uses a fixed cache dir" 'grep -q "^RUN --mount=type=cache,id=app-bun,target=/var/cache/bun-install,sharing=shared *BUN_INSTALL_CACHE_DIR=/var/cache/bun-install bun install" "$TMP/bun-mounts.i"'
assert "bun cache mount no longer assumes /root" '! grep -q "/root/.bun" "$TMP/bun-mounts.i"'

for c in 'ws|{"workspaces":["packages/*"]}' 'patch|{"patchedDependencies":{"a@1.0.0":"patches/a.patch"}}' 'post|{"scripts":{"postinstall":"node x.js"}}' 'prepare|{"scripts":{"prepare":"husky"}}' 'filedep|{"dependencies":{"a":"file:./vendor/a"}}' 'linkdep|{"devDependencies":{"a":"link:a"}}'; do
  bun_case "${c%%|*}" "${c#*|}"
  assert "bun copies full source before install for ${c%%|*}" '[ "$(line_of "$TMP/bun-${c%%|*}.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/bun-${c%%|*}.i" "^RUN bun install")" ] && [ "$(grep -c "^COPY " "$TMP/bun-${c%%|*}.i")" -eq 1 ]'
done

bun_case scripts '{"scripts":{"start":"bun index.ts","build":"bun build"}}'
assert "bun keeps manifest-first with ordinary scripts" 'grep -q "^COPY package.json" "$TMP/bun-scripts.i" && grep -q "^RUN bun run build$" "$TMP/bun-scripts.i"'

bun_generate_runtime_base "$TMP/bun-rt" "oven/bun:1-slim" "false" ""
instructions "$TMP/bun-rt" > "$TMP/bun-rt.i"
assert "bun runtime copies node_modules before app files" '[ "$(line_of "$TMP/bun-rt.i" "^COPY --from=builder --chown=1000:1000 /build/node_modules /app/node_modules$")" -lt "$(line_of "$TMP/bun-rt.i" "^COPY --from=builder --chown=1000:1000 --exclude=node_modules /build /app$")" ]'

bun_generate_runtime_base "$TMP/bun-rt-dhi" "dhi.io/bun:1" "true" "nonroot"
assert "bun DHI runtime splits node_modules too" 'grep -q "^COPY --from=builder --chown=nonroot:nonroot --exclude=node_modules /build /app$" "$TMP/bun-rt-dhi" && ! grep -q "useradd" "$TMP/bun-rt-dhi"'

deno_case() {
  local name="$1"
  shift
  mkdir -p "$TMP/deno-$name"
  while [ $# -gt 0 ]; do
    echo "$2" > "$TMP/deno-$name/$1"
    shift 2
  done
  echo 'console.log(1)' > "$TMP/deno-$name/main.ts"
  deno_generate_builder "$TMP/deno-$name/Dockerfile" "$TMP/deno-$name" "" >/dev/null
  instructions "$TMP/deno-$name/Dockerfile" > "$TMP/deno-$name.i"
}

deno_manifest_first() {
  grep -qx "COPY deno.json\* package.json\* deno.lock\* ./" "$1" && [ "$(line_of "$1" "^RUN deno install$")" -lt "$(line_of "$1" "^COPY \. \.$")" ]
}

deno_case json deno.json '{"imports":{"hono":"npm:hono@4"}}'
assert "deno.json imports install before source" 'deno_manifest_first "$TMP/deno-json.i"'

deno_case jsonc deno.jsonc '{ // c
  "imports": {"hono":"npm:hono@4"} }'
assert "deno.jsonc imports install before source" 'deno_manifest_first "$TMP/deno-jsonc.i"'

deno_case pkg deno.json '{"tasks":{}}' package.json '{"dependencies":{"hono":"4"}}'
assert "package.json dependencies install before source" 'deno_manifest_first "$TMP/deno-pkg.i"'

deno_case none deno.json '{"tasks":{}}'
assert "no deps means no install and one COPY" '! grep -q "deno install" "$TMP/deno-none.i" && [ "$(grep -c "^COPY " "$TMP/deno-none.i")" -eq 1 ]'

deno_case ws deno.json '{"workspace":["./a"],"imports":{"hono":"npm:hono@4"}}'
assert "deno workspace installs after full source" '[ "$(grep -c "^COPY " "$TMP/deno-ws.i")" -eq 1 ] && [ "$(line_of "$TMP/deno-ws.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/deno-ws.i" "^RUN deno install$")" ]'

deno_case importmap deno.json '{"importMap":"./import_map.json"}' package.json '{"dependencies":{"a":"1"}}'
assert "deno external import map installs after full source" '[ "$(line_of "$TMP/deno-importmap.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/deno-importmap.i" "^RUN deno install$")" ]'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
