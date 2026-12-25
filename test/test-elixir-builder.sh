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
source "$ROOT_DIR/lib/elixir.sh"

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

mkdir -p "$TMP/plain/config"
printf 'defmodule P.MixProject do\n  def project, do: [app: :plain, deps: [{:jason, "~> 1.4"}]]\nend\n' > "$TMP/plain/mix.exs"
USE_CACHE_MOUNTS=false elixir_generate_builder "$TMP/plain.df" "$TMP/plain" "" prod >/dev/null
instructions "$TMP/plain.df" > "$TMP/plain.i"

assert "config copied before deps for plain Mix" '[ "$(line_of "$TMP/plain.i" "^COPY config ./config/$")" -lt "$(line_of "$TMP/plain.i" "deps.compile")" ]'
assert "hex and rebar installed before the manifest copy" '[ "$(line_of "$TMP/plain.i" "^RUN mix local.hex --force && mix local.rebar --force$")" -lt "$(line_of "$TMP/plain.i" "^COPY mix.exs")" ]'
assert "only the Mix home saved for runtime" 'grep "deps.compile" "$TMP/plain.i" | grep -q "cp -r /root/.mix /build/.mix && mkdir -p /build/.hex"'
assert "Hex cache never copied" '! grep -q "cp -r /root/.hex" "$TMP/plain.i"'
assert "one RUN after the source copy" '[ "$(sed -n "/^COPY \. \.$/,\$p" "$TMP/plain.i" | grep -c "^RUN ")" -eq 1 ]'
assert "no asset tool install without esbuild or tailwind" '! grep -qE "esbuild.install|tailwind.install" "$TMP/plain.i"'

mkdir -p "$TMP/phx/config"
printf 'defmodule H.MixProject do\n  def project, do: [app: :hello, releases: [hello: []], deps: [{:phoenix, "~> 1.7"}, {:esbuild, "~> 0.8"}, {:tailwind, "~> 0.2"}]]\nend\n' > "$TMP/phx/mix.exs"
USE_CACHE_MOUNTS=true elixir_generate_builder "$TMP/phx.df" "$TMP/phx" "" prod >/dev/null
instructions "$TMP/phx.df" > "$TMP/phx.i"
DEPS_RUN=$(grep "deps.compile" "$TMP/phx.i")
BUILD_RUN=$(sed -n "/^COPY \. \.$/,\$p" "$TMP/phx.i" | grep "^RUN ")

assert "two RUNs with cache mounts" '[ "$(grep -c "^RUN " "$TMP/phx.i")" -eq 2 ]'
assert "hex and rebar installed under the mount" 'echo "$DEPS_RUN" | grep -q "^RUN --mount=type=cache,id=app-hex,target=/root/.hex,sharing=shared *--mount=type=cache,id=app-mix,target=/root/.mix,sharing=shared *mix local.hex --force"'
assert "esbuild and tailwind installed with deps" 'echo "$DEPS_RUN" | grep -q "mix esbuild.install --if-missing" && echo "$DEPS_RUN" | grep -q "mix tailwind.install --if-missing"'
assert "compile, assets and release in one RUN" 'echo "$BUILD_RUN" | grep -q "mix compile .*mix assets.deploy.*mix release$"'
assert "release builds skip the Mix home copy" '! grep -q "/build/.mix" "$TMP/phx.i"'

mkdir -p "$TMP/umb/apps/core/config" "$TMP/umb/apps/web" "$TMP/umb/config"
echo 'defmodule U.MixProject do end' > "$TMP/umb/mix.exs"
echo 'defmodule C.MixProject do end' > "$TMP/umb/apps/core/mix.exs"
echo 'defmodule W.MixProject do end' > "$TMP/umb/apps/web/mix.exs"
USE_CACHE_MOUNTS=false elixir_generate_builder "$TMP/umb.df" "$TMP/umb" "" prod >/dev/null

assert "one COPY per umbrella child" 'grep -q "^COPY apps/core/mix.exs ./apps/core/$" "$TMP/umb.df" && grep -q "^COPY apps/web/mix.exs ./apps/web/$" "$TMP/umb.df" && ! grep -q "apps/\*" "$TMP/umb.df"'
assert "umbrella child config copied" 'grep -q "^COPY apps/core/config ./apps/core/config/$" "$TMP/umb.df" && ! grep -q "apps/web/config" "$TMP/umb.df"'

USE_CACHE_MOUNTS=false elixir_generate_builder "$TMP/custom.df" "$TMP/plain" "mix do compile, custom" prod >/dev/null
assert "BUILD_COMMAND replaces the compile step" 'sed -n "/^COPY \. \.$/,\$p" "$TMP/custom.df" | grep -q "^RUN mix do compile, custom$"'

APT_EOL_FIX=true elixir_generate_runtime "$TMP/rt.df" prod false
assert "runtime uses the Mix and Hex homes shipped in /app" 'grep -q "^ENV HEX_HOME=/app/.hex$" "$TMP/rt.df" && grep -q "^ENV MIX_HOME=/app/.mix$" "$TMP/rt.df" && ! grep -q "COPY --from=builder" "$TMP/rt.df"'

APT_EOL_FIX=true elixir_generate_runtime_base "$TMP/rb.df" elixir:1.18-slim false ""
assert "runtime git install runs before the app COPY" 'a=$(grep -n "install -y --no-install-recommends git" "$TMP/rb.df" | cut -d: -f1); b=$(grep -n "^COPY --from=builder --chown=1000:1000 /build /app$" "$TMP/rb.df" | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]'
APT_EOL_FIX=true elixir_generate_runtime_base "$TMP/rbr.df" elixir:1.18-slim true ""
assert "releases skip the runtime git install" '! grep -q "apt-get" "$TMP/rbr.df" && grep -q "^COPY --from=builder --chown=1000:1000 /build /app$" "$TMP/rbr.df"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
