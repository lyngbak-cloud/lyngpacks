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
source "$ROOT_DIR/lib/go.sh"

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
  grep -n "$2" "$1" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

app() {
  local dir="$TMP/$1"
  mkdir -p "$dir"
  printf 'module example.com/%s\n\ngo 1.23\n\nrequire github.com/golang-migrate/migrate/v4 v4.18.1\n' "$1" > "$dir/go.mod"
  echo "$dir"
}

gen() {
  local dir="$1"
  USE_CACHE_MOUNTS="$2" go_generate_builder "$dir/Dockerfile" "$dir" "" >/dev/null
  instructions "$dir/Dockerfile" > "$dir/Dockerfile.i"
  echo "$dir/Dockerfile.i"
}

PLAIN=$(gen "$(app plain)" false)
assert "go.mod copied before the source" '[ "$(line_of "$PLAIN" "^COPY go.mod go.sum\* ./$")" -lt "$(line_of "$PLAIN" "^COPY \. \.$")" ]'
assert "go mod download before the source" '[ "$(line_of "$PLAIN" "^RUN go mod download$")" -lt "$(line_of "$PLAIN" "^COPY \. \.$")" ]'
assert "no golang-migrate install" '! grep -q "golang-migrate" "$PLAIN"'

MOUNTS=$(gen "$(app mounts)" true)
assert "download mounts only the module cache" 'grep "go mod download" "$MOUNTS" | grep -q "^RUN --mount=type=cache,id=app-go,target=/go/pkg/mod,sharing=shared *go mod download$"'
assert "build mounts both caches" 'grep "go build" "$MOUNTS" | grep -q "target=/go/pkg/mod.*target=/root/.cache/go-build"'

VEND=$(app vend)
mkdir -p "$VEND/vendor" && touch "$VEND/vendor/modules.txt"
VEND=$(gen "$VEND" true)
assert "vendored app skips go mod download" '! grep -q "go mod download" "$VEND" && ! grep -q "^COPY go.mod" "$VEND"'

WORK=$(app work)
printf 'go 1.23\n\nuse .\n' > "$WORK/go.work"
WORK=$(gen "$WORK" false)
assert "go.work app copies the source first" '! grep -q "go mod download" "$WORK" && ! grep -q "^COPY go.mod" "$WORK"'

for target in "./lib" "../lib" "/src/lib" "."; do
  REPL=$(app "repl$TESTS_RUN")
  printf 'replace (\n\texample.com/lib => %s\n)\n' "$target" >> "$REPL/go.mod"
  REPL=$(gen "$REPL" false)
  assert "local replace $target copies the source first" '! grep -q "go mod download" "$REPL"'
done

REMOTE=$(app remote)
echo 'replace example.com/lib => example.com/fork v1.2.3' >> "$REMOTE/go.mod"
REMOTE=$(gen "$REMOTE" false)
assert "module replace keeps go mod download" 'grep -q "^RUN go mod download$" "$REMOTE"'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
