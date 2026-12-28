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
assert "global gem cache not used" '! grep -q "BUNDLE_GLOBAL_GEM_CACHE" "$TMP/a.i"'
assert "gem cache dropped in the install layer" 'grep "bundle install" "$TMP/a.i" | grep -q "rm -rf /build/vendor/bundle/ruby/\*/cache"'
assert "sprockets cache mount on precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "id=app-assets,target=/build/tmp/cache/assets"'
assert "bundle config removal folded into precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "rm -rf .bundle/config bin/bundle"'
assert "assets tasks run only when defined" 'grep "assets:precompile" "$TMP/a.i" | grep -q "rake -P > /tmp/rake-tasks || exit 1; }.*for task in assets:precompile assets:clean; do *if grep -qx \"rake .task\""'
assert "app RAILS_ENV and DATABASE_URL reach the build" 'grep -qxF "ENV RAILS_ENV=\${RAILS_ENV:-production}" "$TMP/a.i" && grep -qF "ENV DATABASE_URL=\${DATABASE_URL:-postgres://" "$TMP/a.i"'
assert "app BUNDLE_WITHOUT reaches the build" 'grep "bundle install" "$TMP/a.i" | grep -qF "without \"\${BUNDLE_WITHOUT-development test}\""'
assert "runtime dirs folded into precompile" 'grep "assets:precompile" "$TMP/a.i" | grep -q "mkdir -p /build/tmp /build/log"'
assert "single COPY . . after bundle install" '[ "$(grep -c "^COPY \. \.$" "$TMP/a.i")" -eq 1 ] && [ "$(line_of "$TMP/a.i" "^COPY \. \.$")" -gt "$(line_of "$TMP/a.i" "bundle install")" ]'
assert "three RUNs after apt" '[ "$(grep -c "^RUN " "$TMP/a.i")" -eq 4 ]'

USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/nomount" "$APP" "" "development test" "" false >/dev/null
assert "no cache mounts when disabled" '! grep -q -- "--mount" "$TMP/nomount"'

rm -rf "$APP/app"
CACHE_KEY=app1 USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/noassets" "$APP" "" "" "" false >/dev/null
assert "Rakefile without asset directories: load errors are tolerated" 'grep -q "rake -P > /tmp/rake-tasks || echo " "$TMP/noassets"'
assert "locked bundler has no fallback" '! grep -q "bundle --version" "$TMP/noassets"'

rm "$APP/Rakefile"
USE_CACHE_MOUNTS=false ruby_generate_builder "$TMP/plain" "$APP" "make build" "" "" false >/dev/null
instructions "$TMP/plain" > "$TMP/plain.i"
assert "non-rails folds cleanup into one RUN" '[ "$(grep -c "^RUN " "$TMP/plain.i")" -eq 4 ] && tail -1 "$TMP/plain.i" | grep -qE "rm -rf .bundle/config bin/bundle && +make build && +\(rm -rf .git"'

mv "$APP/Gemfile.lock" "$TMP/lock"
assert "missing lockfile: warns" 'ruby_generate_builder "$TMP/nolock" "$APP" "" "" "" false | grep "Gemfile.lock is missing" >/dev/null'
assert "no locked bundler: falls back to the image's bundler" 'grep -q "^RUN gem install bundler --no-document || bundle --version$" "$TMP/nolock"'
mv "$TMP/lock" "$APP/Gemfile.lock"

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

ruby_generate_runtime_base "$TMP/rt" "ruby:3.4-slim" "$APP" false "" >/dev/null
assert "runtime copies vendor/bundle first" '[ "$(line_of "$TMP/rt" "/build/vendor/bundle /app/vendor/bundle")" -lt "$(line_of "$TMP/rt" "exclude=vendor/bundle /build /app")" ]'
ruby_generate_runtime_base "$TMP/rtd" "dhi.io/ruby:3.4" "$APP" true nonroot >/dev/null
assert "dhi runtime copies vendor/bundle first" 'grep -q "chown=nonroot:nonroot /build/vendor/bundle /app/vendor/bundle" "$TMP/rtd" && grep -q "chown=nonroot:nonroot --exclude=vendor/bundle /build /app" "$TMP/rtd"'

PREVIOUS_IMAGE_CONFIG='{"Env":["LANG=C","SECRET_KEY_BASE=abc=123"]}'
assert "previous SECRET_KEY_BASE is reused" '[ "$(ruby_previous_secret_key_base)" = "abc=123" ]'
PREVIOUS_IMAGE_CONFIG='{"Env":["LANG=C"]}'
assert "image without SECRET_KEY_BASE" '[ -z "$(ruby_previous_secret_key_base)" ]'
PREVIOUS_IMAGE_CONFIG=""
assert "new app has no SECRET_KEY_BASE" '[ -z "$(ruby_previous_secret_key_base)" ]'
assert "bin/build passes the previous SECRET_KEY_BASE and masks it" 'grep -A3 "SECRET_KEY_BASE=.(ruby_previous_secret_key_base)" "$ROOT_DIR/bin/build" | grep -q "BUILD_VAR_VALUES+="'

printf "GEM\n    ethon (0.16.0)\n    pg (1.5.9)\n" > "$APP/Gemfile.lock"
mkdir -p "$APP/db"; touch "$APP/db/structure.sql"
ruby_detect_dependencies "$APP"
assert "libcurl for ethon and psql for structure.sql" '[[ "$RUBY_APT_PACKAGES" == *" libcurl4 "* && "$RUBY_APT_PACKAGES" == *" postgresql-client "* ]]'

web() {
  rm -rf "$TMP/web"; mkdir -p "$TMP/web/config"
  echo "gem 'x'" > "$TMP/web/Gemfile"
  printf "GEM\n$1" > "$TMP/web/Gemfile.lock"
  touch "$TMP/web/config.ru"
  [ -z "$2" ] || touch "$TMP/web/config/puma.rb"
  RELEASE_LANGUAGE=ruby "$ROOT_DIR/bin/release" "$TMP/web" | sed -n 's/^ *web: //p'
}
assert "puma with its config" '[ "$(web "    puma (6.6.0)\n    railties (8.0.0)\n" yes)" = "bundle exec puma -C config/puma.rb" ]'
assert "puma without its config" '[ "$(web "    puma (6.6.0)\n    sinatra (4.1.1)\n")" = "bundle exec puma -p \$PORT" ]'
assert "rails without puma config" '[ "$(web "    puma (6.6.0)\n    railties (8.0.0)\n")" = "bundle exec rails server" ]'
assert "thin" '[ "$(web "    thin (1.8.2)\n    rack (2.2.0)\n")" = "bundle exec thin start -R config.ru -e \$RACK_ENV -p \$PORT" ]'
assert "rack without puma" '[ "$(web "    rack (2.2.0)\n    webrick (1.9.1)\n" yes)" = "bundle exec rackup config.ru -p \$PORT" ]'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
