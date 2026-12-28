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
source "$ROOT_DIR/lib/rust.sh"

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

run_script() {
  instructions "$1" | grep "^RUN " | grep -v "cargo --version" | sed -E 's/^RUN //; s/--mount=[^ ]+ //g' | awk '{ print (NR > 1 ? "&& " : "") "{ " $0 "; }" }' | tr "\n" " "
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/app"
printf '[package]\nname = "hello"\n' > "$TMP/app/Cargo.toml"

USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/mounts" "$TMP/app" "" >/dev/null
instructions "$TMP/mounts" > "$TMP/mounts.i"
assert "one build RUN, after the source copy" '[ "$(grep -c "^RUN .*cargo build" "$TMP/mounts.i")" -eq 1 ] && [ "$(grep -n "^COPY \. \.$" "$TMP/mounts.i" | cut -d: -f1)" -lt "$(grep -n "^RUN .*cargo build" "$TMP/mounts.i" | cut -d: -f1)" ]'
assert "no dummy main" '! grep -q "fn main" "$TMP/mounts"'
assert "registry, git and target cache mounts" 'grep "^RUN " "$TMP/mounts.i" | grep -q "target=/usr/local/cargo/registry" && grep "^RUN " "$TMP/mounts.i" | grep -q "id=app-cargogit,target=/usr/local/cargo/git" && grep "^RUN " "$TMP/mounts.i" | grep -q "target=/build/target"'
assert "target cache not wiped" '! grep "^RUN .*cargo build" "$TMP/mounts.i" | grep -qE "rm -rf [^)]*target"'
assert "sources touched before the build" 'grep "^RUN " "$TMP/mounts.i" | grep -q "find . -path ./target -prune -o -type f -exec touch {} + *&& .*cargo build --release"'

USE_CACHE_MOUNTS=false rust_generate_builder "$TMP/plain" "$TMP/app" "" >/dev/null
instructions "$TMP/plain" > "$TMP/plain.i"
assert "no mounts without cache mounts" '! grep -q "mount=type=cache" "$TMP/plain"'
assert "only the source copy" '[ "$(grep -c "^COPY " "$TMP/plain.i")" -eq 1 ] && grep -q "^COPY \. \.$" "$TMP/plain.i"'
assert "target removed from the image" 'grep "^RUN " "$TMP/plain.i" | grep -q "rm -rf src target "'

assert "no toolchain step without a toolchain file" '! grep -q "cargo --version" "$TMP/mounts"'
printf '[toolchain]\nchannel = "1.95.0"\n' > "$TMP/app/rust-toolchain.toml"
USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/tc" "$TMP/app" "" >/dev/null
instructions "$TMP/tc" > "$TMP/tc.i"
assert "toolchain installed before the source copy" '[ "$(grep -E "^(COPY|RUN)" "$TMP/tc.i" | head -2 | tr "\n" "|")" = "COPY rust-toolchain.toml ./|RUN cargo --version|" ]'
echo "1.95.0" > "$TMP/app/rust-toolchain"
USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/tc2" "$TMP/app" "" >/dev/null
assert "both toolchain files copied" 'grep -q "^COPY rust-toolchain rust-toolchain.toml ./$" "$TMP/tc2"'

for mode in true false; do
  USE_CACHE_MOUNTS=$mode rust_generate_builder "$TMP/custom-$mode" "$TMP/app" "false" >/dev/null
  mkdir -p "$TMP/run-$mode/target/release" "$TMP/run-$mode/build"
  echo stale > "$TMP/run-$mode/target/release/hello"
  script=$(run_script "$TMP/custom-$mode" | sed "s|/build/|$TMP/run-$mode/build/|g")
  assert "failing BUILD_COMMAND fails the build (mounts=$mode)" '! (cd "$TMP/run-$mode" && bash -c "$script") 2>/dev/null && [ ! -e "$TMP/run-$mode/build/app" ]'
done

USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/custom-ok" "$TMP/app" "echo bin > target/release/hello && chmod +x target/release/hello" >/dev/null
mkdir -p "$TMP/run-ok/target/release" "$TMP/run-ok/build"
echo stale > "$TMP/run-ok/target/release/hello"
script=$(run_script "$TMP/custom-ok" | sed "s|/build/|$TMP/run-ok/build/|g")
assert "passing BUILD_COMMAND copies the binary" '(cd "$TMP/run-ok" && bash -c "$script") && [ "$(cat "$TMP/run-ok/build/app")" = "bin" ]'

rust_run() {
  local dir="$TMP/$1" web="$2" bins="$3" out="$TMP/$1.df" script
  mkdir -p "$dir/fake"
  printf '#!/bin/sh\nmkdir -p target/release\nfor b in %s; do echo $b > target/release/$b; chmod +x target/release/$b; done\n' "$bins" > "$dir/fake/cargo"
  chmod +x "$dir/fake/cargo"
  RUST_WEB_BINARY="$web" USE_CACHE_MOUNTS=false rust_generate_builder "$out" "$dir" "" >/dev/null
  script=$(run_script "$out" | sed "s|/build/|$dir/|g")
  (cd "$dir" && PATH="$dir/fake:$PATH" bash -c "$script")
}

mkdir -p "$TMP/ws" "$TMP/multi" "$TMP/renamed" "$TMP/appdir/app" "$TMP/nobin"
printf '[workspace]\nmembers = ["api", "worker"]\n' > "$TMP/ws/Cargo.toml"
printf '[package]\nname = "x"\n\n[[bin]]\nname = "worker"\n\n[[bin]]\nname = "server"\n' > "$TMP/multi/Cargo.toml"
printf '[package]\nname = "hello"\n' | tee "$TMP/renamed/Cargo.toml" "$TMP/appdir/Cargo.toml" > "$TMP/nobin/Cargo.toml"
echo old > "$TMP/renamed/app"
rust_run ws worker "api worker"
assert "workspace keeps every binary" '[ "$(cat "$TMP/ws/target/release/api")" = api ] && [ "$(cat "$TMP/ws/target/release/worker")" = worker ]'
assert "workspace app is the web binary" '[ "$(cat "$TMP/ws/app")" = worker ]'
rust_run multi server "server worker"
assert "each Procfile path starts its own binary" '[ "$(cat "$TMP/multi/target/release/server")" = server ] && [ "$(cat "$TMP/multi/app")" = worker ]'
rust_run renamed old-name "hello"
assert "outdated Procfile name still starts the app" '[ "$(cat "$TMP/renamed/target/release/old-name")" = hello ] && [ "$(cat "$TMP/renamed/app")" = hello ]'
rust_run appdir "" "hello"
assert "app directory keeps working" '[ "$(cat "$TMP/appdir/app/hello")" = hello ] && [ "$(cat "$TMP/appdir/target/release/hello")" = hello ]'
assert "source directories are not copied onto themselves" '! grep -q "cp -r" "$TMP/mounts.i"'
assert "a build without binaries fails" '! rust_run nobin "" "" >/dev/null 2>&1'
assert "web binary is read from the command" '[ "$(rust_web_binary "RUST_LOG=info ./target/release/api --port 1")" = api ] && [ -z "$(rust_web_binary "./app")" ]'

assert "no runtime packages by default" '[ -z "$(rust_runtime_packages "$TMP/ws")" ]'
printf '[[package]]\nname = "mysqlclient-sys"\n\n[[package]]\nname = "pq-sys"\n\n[[package]]\nname = "libsqlite3-sys"\n' > "$TMP/ws/Cargo.lock"
assert "database client libraries come from Cargo.lock" '[ "$(rust_runtime_packages "$TMP/ws")" = "libpq5 libmariadb3 libsqlite3-0" ]'
mkdir -p "$TMP/unlocked/crates/db"
echo '[workspace]' > "$TMP/unlocked/Cargo.toml"
printf '[dependencies]\ndiesel = { version = "2", features = [\n  "postgres",\n  "sqlite",\n] }\n# "mysql"\n' > "$TMP/unlocked/crates/db/Cargo.toml"
assert "without Cargo.lock they come from the Diesel features" '[ "$(rust_runtime_packages "$TMP/unlocked")" = "libpq5 libsqlite3-0" ]'
printf '[dependencies]\nsqlx = { version = "0.8", features = ["postgres"] }\n' > "$TMP/unlocked/crates/db/Cargo.toml"
assert "other crates with a postgres feature need no library" '[ -z "$(rust_runtime_packages "$TMP/unlocked")" ]'

RUSTUP_TOOLCHAIN=nightly USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/nightly" "$TMP/ws" "" >/dev/null
assert "channel from the environment is installed" 'grep -qx "ENV RUSTUP_TOOLCHAIN=nightly" "$TMP/nightly" && grep -qx "RUN cargo --version" "$TMP/nightly"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
