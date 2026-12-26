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
  instructions "$1" | grep "^RUN " | tail -1 | sed -E 's/^RUN //; s/--mount=[^ ]+ //g'
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/app"
printf '[package]\nname = "hello"\n' > "$TMP/app/Cargo.toml"

USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/mounts" "$TMP/app" "" >/dev/null
instructions "$TMP/mounts" > "$TMP/mounts.i"
assert "one RUN, after the source copy" '[ "$(grep -c "^RUN " "$TMP/mounts.i")" -eq 1 ] && [ "$(grep -n "^COPY \. \.$" "$TMP/mounts.i" | cut -d: -f1)" -lt "$(grep -n "^RUN " "$TMP/mounts.i" | cut -d: -f1)" ]'
assert "no dummy main" '! grep -q "fn main" "$TMP/mounts"'
assert "registry, git and target cache mounts" 'grep "^RUN " "$TMP/mounts.i" | grep -q "target=/usr/local/cargo/registry" && grep "^RUN " "$TMP/mounts.i" | grep -q "id=app-cargogit,target=/usr/local/cargo/git" && grep "^RUN " "$TMP/mounts.i" | grep -q "target=/build/target"'
assert "target cache not wiped" '! grep "^RUN " "$TMP/mounts.i" | grep -qE "rm -rf [^)]*target"'
assert "sources touched before the build" 'grep "^RUN " "$TMP/mounts.i" | grep -q "find . -path ./target -prune -o -type f -exec touch {} + *&& cargo build --release"'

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

USE_CACHE_MOUNTS=true rust_generate_builder "$TMP/custom-ok" "$TMP/app" "true" >/dev/null
mkdir -p "$TMP/run-ok/target/release" "$TMP/run-ok/build"
echo bin > "$TMP/run-ok/target/release/hello"
script=$(run_script "$TMP/custom-ok" | sed "s|/build/|$TMP/run-ok/build/|g")
assert "passing BUILD_COMMAND copies the binary" '(cd "$TMP/run-ok" && bash -c "$script") && [ "$(cat "$TMP/run-ok/build/app")" = "bin" ]'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
