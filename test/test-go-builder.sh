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

go_app() {
  local dir="$TMP/$1" main
  mkdir -p "$dir"
  printf 'module github.com/acme/%s\n\ngo 1.23\n%s\n' "${2:-web}" "$3" > "$dir/go.mod"
  shift 3
  for main in "$@"; do
    mkdir -p "$dir/$main"
    printf 'package main\n\nfunc main() {}\n' > "$dir/$main/main.go"
  done
  echo "$dir"
}

release_web() {
  bash "$ROOT_DIR/bin/release" "$1" | sed -n 's/^  web: //p'
}

ROOT_MAIN=$(go_app root web "" .)
assert "root main starts the real binary" '[ "$(RELEASE_LANGUAGE=go release_web "$ROOT_MAIN")" = "./web" ]'
CMDS=$(go_app cmds web "" cmd/server cmd/worker)
assert "cmd mains are found" '[ "$(go_binaries "$CMDS" | tr "\n" " ")" = "./bin/server ./bin/worker " ]'
assert "first main starts by default" '[ "$(RELEASE_LANGUAGE=go release_web "$CMDS")" = "./bin/server" ]'
CMDWEB=$(go_app cmdweb app "" cmd/api cmd/web)
assert "a main named web is preferred" '[ "$(RELEASE_LANGUAGE=go release_web "$CMDWEB")" = "./bin/web" ]'
assert "BUILD_COMMAND keeps the old default" '[ "$(BUILD_COMMAND=make RELEASE_LANGUAGE=go release_web "$CMDS")" = "./app" ]'
SPEC=$(go_app spec web "// +heroku install ./cmd/worker ./cmd/api" . cmd/api cmd/worker)
assert "install directive is read without log output" '[ "$(go_detect_packages "$SPEC")" = "./cmd/worker ./cmd/api" ]'
assert "install directive decides the default" '[ "$(go_default_command "$SPEC")" = "./bin/worker" ]'
assert "install directive builds only its packages" 'grep "go build" "$(gen "$SPEC" true)" | grep -qE -- "-o /build/bin/ \./cmd/worker \./cmd/api *&&"'
assert "pattern spec matches below its directory" '[ "$(GO_INSTALL_PACKAGE_SPEC="./cmd/..." go_binaries "$SPEC" | tr "\n" " ")" = "./bin/api ./bin/worker " ]'
assert "dot spec builds only the root" '[ "$(GO_INSTALL_PACKAGE_SPEC=. go_binaries "$SPEC")" = "./web" ] && ! GO_INSTALL_PACKAGE_SPEC=. go_build_script "$SPEC" . "" | grep -q "go list"'
VERSIONED=$(go_app versioned web/v2 "" .)
assert "major version suffix keeps the old root name" '[ "$(go_binaries "$VERSIONED")" = "./v2" ] && go_build_script "$VERSIONED" "" "" | grep -qF "ln -s ../v2 bin/web"'
CLASH=$(go_app clash server "" . server)
rm "$CLASH/server/main.go" && printf 'package server\n' > "$CLASH/server/server.go"
assert "root binary next to a directory of the same name" '[ "$(go_binaries "$CLASH")" = "./server/server" ]'
SKIPS=$(go_app skips web "" . tools vendor/x/y nested/cmd testdata/z)
printf '//go:build ignore\n\npackage main\n' > "$SKIPS/tools/main.go"
echo 'module x' > "$SKIPS/nested/go.mod"
assert "ignored, vendored, nested and testdata mains are skipped" '[ "$(go_main_dirs "$SKIPS")" = "." ]'
assert "bare command in bin gets its path" '[ "$(go_command_path "$CMDS" worker)" = "./bin/worker" ] && [ "$(go_command_path "$ROOT_MAIN" web)" = "./web" ] && [ "$(go_command_path "$ROOT_MAIN" start.sh)" = "./start.sh" ]'

SQLITE=$(go_app sqlite web "require github.com/mattn/go-sqlite3 v1.14.24" .)
assert "cgo stays off by default" 'grep -qxF "ENV CGO_ENABLED=\${CGO_ENABLED:-0}" "$PLAIN"'
assert "cgo is on for go-sqlite3" 'grep -qxF "ENV CGO_ENABLED=\${CGO_ENABLED:-1}" "$(gen "$SQLITE" false)"'
assert "go.mod toolchains can be downloaded" 'grep -qx "ENV GOTOOLCHAIN=auto" "$PLAIN"'
assert "user toolchain setting wins" '[ "$(GOTOOLCHAIN=local go_toolchain_setting)" = local ] && [ "$(BUILD_VARS="{\"BUILD_VAR_GOTOOLCHAIN\":\"go1.24.1\"}" go_toolchain_setting)" = go1.24.1 ]'

mkdir -p "$TMP/godep/Godeps" "$TMP/glide" && touch "$TMP/godep/Godeps/Godeps.json" "$TMP/glide/glide.yaml"
assert "legacy tools are named" '[ "$(go_legacy_tool "$TMP/godep")" = godep ] && [ "$(go_legacy_tool "$TMP/glide")" = glide ] && [ -z "$(go_legacy_tool "$ROOT_MAIN")" ]'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
