#!/usr/bin/env bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

source "$ROOT_DIR/lib/common.sh"
source "$ROOT_DIR/lib/ruby.sh"

get_cache_id() {
  echo "app-$1"
}

buildpack_generate_deps() { :; }
buildpack_generate_build() { :; }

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

ADDITIONAL_LANGS=()
LANG_NORMALIZED=ruby
APT_EOL_FIX=true

APP="$TMP/app"
mkdir -p "$APP/app/assets"
printf "source 'https://rubygems.org'\ngem 'rails'\n" > "$APP/Gemfile"
printf "GEM\n\nBUNDLED WITH\n   2.6.7\n" > "$APP/Gemfile.lock"
touch "$APP/Rakefile"

CACHE_KEY=app1 USE_CACHE_MOUNTS=true ruby_generate_builder "$TMP/a" "$APP" "" "development test" "" false >/dev/null
CACHE_KEY=app1 USE_CACHE_MOUNTS=true ruby_generate_builder "$TMP/b" "$APP" "" "development test" "" false >/dev/null
instructions "$TMP/a" > "$TMP/a.i"

assert "builder output is deterministic" 'cmp -s "$TMP/a" "$TMP/b"'
assert "build SECRET_KEY_BASE depends on CACHE_KEY" '[ "$(CACHE_KEY=x ruby_build_secret_key_base)" != "$(CACHE_KEY=y ruby_build_secret_key_base)" ]'
assert "bundler installed before the Gemfile copy" '[ "$(line_of "$TMP/a.i" "^RUN gem install bundler -v .2.6.7.")" -lt "$(line_of "$TMP/a.i" "^COPY Gemfile Gemfile.lock")" ]'
assert "GEM_HOME set before bundler install" '[ "$(line_of "$TMP/a.i" "^ENV GEM_HOME=")" -lt "$(line_of "$TMP/a.i" "^RUN gem install bundler")" ]'
assert "bundle install not reinstalling bundler" '! grep "bundle install" "$TMP/a.i" | grep -q "gem install"'
assert "per-app bundle cache id" 'grep "bundle install" "$TMP/a.i" | grep -q "id=app-bundle,target=/root/.bundle/cache"'
assert "global gem cache enabled" 'grep -q "BUNDLE_GLOBAL_GEM_CACHE=true bundle install --jobs" "$TMP/a.i"'
assert "gem cache dropped in the install layer" 'grep "bundle install" "$TMP/a.i" | grep -q "rm -rf /build/vendor/bundle/ruby/\*/cache"'
assert "sprockets cache mount on precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "id=app-assets,target=/build/tmp/cache/assets"'
assert "bundle config removal folded into precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "rm -rf .bundle/config bin/bundle"'
assert "runtime dirs folded into precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "mkdir -p /build/tmp /build/log"'
assert "single COPY . . after bundle install" '[ "$(grep -c "^COPY \. \.$" "$TMP/a.i")" -eq 1 ] && [ "$(line_of "$TMP/a.i" "^COPY \. \.$")" -gt "$(line_of "$TMP/a.i" "bundle install")" ]'
assert "three RUNs after apt" '[ "$(grep -c "^RUN " "$TMP/a.i")" -eq 4 ]'

USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/nomount" "$APP" "" "development test" "" false >/dev/null
assert "no cache mounts when disabled" '! grep -q -- "--mount" "$TMP/nomount"'

rm -rf "$APP/app"
USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/plain" "$APP" "make build" "" "" false >/dev/null
instructions "$TMP/plain" > "$TMP/plain.i"
assert "non-rails folds cleanup into one RUN" '[ "$(grep -c "^RUN " "$TMP/plain.i")" -eq 4 ] && tail -1 "$TMP/plain.i" | grep -qE "rm -rf .bundle/config bin/bundle && +make build && +\(rm -rf .git"'

for gemfile in "gemspec" "eval_gemfile 'Gemfile.common'" "gem 'x', :path => 'vendor/x'" "path 'engines' do" "ruby file: '.tool-versions'"; do
  printf "source 'https://rubygems.org'\n%s\n" "$gemfile" > "$APP/Gemfile"
  rm -f "$TMP/full"
  USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/full" "$APP" "" "" "" false >/dev/null
  instructions "$TMP/full" > "$TMP/full.i"
  assert "full source before install for: $gemfile" '[ "$(grep -c "^COPY \. \.$" "$TMP/full.i")" -eq 1 ] && [ "$(line_of "$TMP/full.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/full.i" "bundle install")" ] && ! grep -q "^COPY Gemfile" "$TMP/full.i"'
done

for gemfile in "gem 'x', path: 'vendor/x'" "ruby file: '.ruby-version'" "gem 'rails'"; do
  printf "source 'https://rubygems.org'\n%s\n" "$gemfile" > "$APP/Gemfile"
  assert "manifest-first kept for: $gemfile" '! ruby_gemfile_needs_full_source "$APP"'
done

RUBY_STATE_DIR="$TMP/state" CACHE_KEY=app1 ruby_runtime_secret_key_base > "$TMP/s1"
RUBY_STATE_DIR="$TMP/state" CACHE_KEY=app1 ruby_runtime_secret_key_base > "$TMP/s2"
RUBY_STATE_DIR="$TMP/state" CACHE_KEY=app2 ruby_runtime_secret_key_base > "$TMP/s3"
assert "runtime secret is 128 hex chars" 'grep -qE "^[0-9a-f]{128}$" "$TMP/s1"'
assert "runtime secret persists per app" 'cmp -s "$TMP/s1" "$TMP/s2" && ! cmp -s "$TMP/s1" "$TMP/s3"'
assert "runtime secret is not the build secret" '[ "$(cat "$TMP/s1")" != "$(CACHE_KEY=app1 ruby_build_secret_key_base)" ]'
assert "runtime secret falls back to random" '[ -n "$(RUBY_STATE_DIR=/nonexistent/ro CACHE_KEY=app1 ruby_runtime_secret_key_base 2>/dev/null)" ]'

ruby_generate_runtime_base "$TMP/rt" "ruby:3.4-slim" "$APP" false "" >/dev/null
assert "runtime copies vendor/bundle first" '[ "$(line_of "$TMP/rt" "/build/vendor/bundle /app/vendor/bundle")" -lt "$(line_of "$TMP/rt" "exclude=vendor/bundle /build /app")" ]'
ruby_generate_runtime_base "$TMP/rtd" "dhi.io/ruby:3.4" "$APP" true nonroot >/dev/null
assert "dhi runtime copies vendor/bundle first" 'grep -q "chown=nonroot:nonroot /build/vendor/bundle /app/vendor/bundle" "$TMP/rtd" && grep -q "chown=nonroot:nonroot --exclude=vendor/bundle /build /app" "$TMP/rtd"'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
