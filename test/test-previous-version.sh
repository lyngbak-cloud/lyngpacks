#!/usr/bin/env bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILDPACK_DIR="$ROOT_DIR"

TESTS_RUN=0
TESTS_FAILED=0

source "$ROOT_DIR/lib/common.sh"

assert() {
  TESTS_RUN=$((TESTS_RUN + 1))
  if eval "$2"; then
    echo "Testing $1... PASSED"
  else
    echo "Testing $1... FAILED"
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

set +e
set -o pipefail
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
DOCKER_PLATFORM=linux/amd64
sleep() { :; }
docker() { echo "$*" > "$TMP/args"; echo x >> "$TMP/calls"; [ -z "$FAKE_ERROR" ] || { echo "$FAKE_ERROR" >&2; return 1; }; echo "$FAKE_IMAGE"; }
image() { FAKE_ERROR=""; FAKE_IMAGE="$1"; load_previous_image r.io/ns/app:1-abc; }

image '{"config":{"Env":["LANG=C","PYTHON_VERSION=3.12.8"]}}'
assert "reads the latest tag" 'grep -q "inspect r.io/ns/app:latest " "$TMP/args"'
assert "python from Env" '[ "$(previous_version python)" = 3.12 ]'
assert "other language is empty" '[ -z "$(previous_version nodejs)" ]'
FAKE_IMAGE='{"config":{}}'; load_previous_image localhost:5000/ns/app
assert "registry port is not a tag" 'grep -q "inspect localhost:5000/ns/app:latest " "$TMP/args"'
image '{"linux/amd64":{"config":{"Env":["NODE_VERSION=22.16.0"]}},"unknown/unknown":{}}'
assert "node major from an image index" '[ "$(previous_version node)" = 22 ]'
image '{"config":{"Env":["DENO_VERSION=2.6.1"]}}'
assert "deno keeps the full version" '[ "$(previous_version deno)" = 2.6.1 ]'
image '{"config":{"Env":["JAVA_VERSION=jdk-21.0.6+7"]}}'
assert "java major" '[ "$(previous_version java)" = 21 ]'
image '{"config":{"Env":["DOTNET_VERSION=8.0.11"]}}'
assert "dotnet line" '[ "$(previous_version dotnet)" = 8.0 ]'
image '{"config":{"Env":["OTP_VERSION=28.5.0.8","ELIXIR_VERSION=v1.18.4"],"Labels":{"com.miget.version.elixir":"1.18.4","com.miget.builder.version":"0.0.330"}}}'
assert "elixir with its OTP major" '[ "$(previous_version elixir)" = 1.18.4-otp-28 ]'
image '{"config":{"Env":["ELIXIR_VERSION=v1.18.4"]}}'
assert "elixir without an OTP version" '[ "$(previous_version elixir)" = 1.18.4 ]'
image '{"config":{"Env":["PYTHON_VERSION=3.12.8"],"Labels":{"com.miget.version.python":"3.13","com.miget.version.nodejs":"24"}}}'
assert "label wins over Env" '[ "$(previous_version python)" = 3.13 ]'
assert "secondary language from its label" '[ "$(previous_version nodejs)" = 24 ]'
image '{"config":{"Env":["NODE_VERSION=22.16.0"],"Labels":{"com.miget.version.python":"3.12.8","com.miget.version.nodejs":"lts","com.miget.version.java":"1.8","com.miget.version.rust":"1.92.0"}}}'
assert "label patch version keeps only its line" '[ "$(previous_version python)" = 3.12 ]'
assert "label without a number falls back to Env" '[ "$(previous_version nodejs)" = 22 ]'
assert "java 1.8 label" '[ "$(previous_version java)" = 8 ]'
assert "label without an Env counterpart stays exact" '[ "$(previous_version rust)" = 1.92.0 ]'
image '{"config":{"Labels":{"com.miget.builder.version":"0.0.330"}}}'
assert "additional python from an old builder" '[ "$(previous_version python)" = 3.12 ]'
assert "old builder maps to the old default" '[ "$(previous_version rust)" = 1.92.0 ]'
image '{"config":{"Labels":{"com.miget.builder.version":"0.0.331"}}}'
assert "newer builder has no old default" '[ -z "$(previous_version rust)" ]'

: > "$TMP/calls"; FAKE_ERROR='ERROR: r.io/ns/app:latest: not found'
assert "new app: no warning" '[ -z "$(load_previous_image r.io/ns/app:1 2>&1)" ]'
assert "new app: no retry" '[ "$(grep -c x "$TMP/calls")" -eq 1 ]'
: > "$TMP/calls"; FAKE_ERROR='unexpected status from HEAD request to https://r.io/v2/app/manifests/latest: 503 Service Unavailable'
assert "outage: warns" 'load_previous_image r.io/ns/app:1 2>&1 | grep -q "Cannot read"'
assert "outage: retries" '[ "$(grep -c x "$TMP/calls")" -eq 3 ]'

mkdir -p "$TMP/none" "$TMP/pinned" "$TMP/unlocked"
touch "$TMP/none/Cargo.lock"
echo 1.90.0 > "$TMP/pinned/rust-toolchain"
image '{"config":{"Labels":{"com.miget.version.rust":"1.92.0"}}}'
assert "undeclared app keeps its version" '[ "$(detect_app_version rust "$TMP/none")" = 1.92.0 ]'
assert "Rust app without Cargo.lock uses the default" '[ "$(detect_app_version rust "$TMP/unlocked")" = 1.100.1 ]'
assert "Rust app without Cargo.lock is warned" 'warn_undeclared_version rust Rust 1.100.1 "$TMP/unlocked" | grep "Using 1.100.1" >/dev/null'
assert "undeclared app is warned" 'warn_undeclared_version rust Rust 1.92.0 "$TMP/none" | grep "same version as the last build: 1.92.0" >/dev/null'
assert "declared app uses its own version" '[ "$(detect_app_version rust "$TMP/pinned")" = 1.90.0 ]'
assert "declared app is not warned" '[ -z "$(warn_undeclared_version rust Rust 1.90.0 "$TMP/pinned")" ]'
image '{"config":{"Env":["JAVA_VERSION=jdk-21.0.6+7"]}}'
mkdir -p "$TMP/target17" "$TMP/target25"
echo '<maven.compiler.target>17</maven.compiler.target>' > "$TMP/target17/pom.xml"
echo '<maven.compiler.target>25</maven.compiler.target>' > "$TMP/target25/pom.xml"
for lang in java jdk kotlin-jdk; do
  assert "last JDK kept: $lang" '[ "$(detect_app_version "$lang" "$TMP/none")" = 21 ]'
done
assert "compiler target does not lower the last JDK" '[ "$(detect_app_version java "$TMP/target17")" = 21 ]'
assert "compiler target above the last JDK wins" '[ "$(detect_app_version java "$TMP/target25")" = 25 ]'
assert "undeclared JDK is warned" 'warn_undeclared_version jdk Java 21 "$TMP/none" | grep "same version as the last build: 21" >/dev/null'
PREVIOUS_IMAGE_CONFIG=""
assert "new app uses the default" '[ "$(detect_app_version rust "$TMP/none")" = 1.100.1 ]'
for lang in nodejs bun ruby python go php java dotnet rust elixir scala deno clojure kotlin; do
  assert "undeclared is recognised: $lang" '! app_version_declared "$lang" "$TMP/none"'
done

echo ""
echo "Results: $((TESTS_RUN - TESTS_FAILED))/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
