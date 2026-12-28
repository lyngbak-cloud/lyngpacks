#!/usr/bin/env bash
# Tests for lib/php.sh: FrankenPHP image selection, ext-* installs in both
# stages, and the ini file PHP actually loads.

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
source "$ROOT_DIR/lib/php.sh"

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

php_get_images 8.5 false >/dev/null 2>&1
assert "8.5 uses FrankenPHP 8.5" '[ "$BUILD_IMAGE" = "dunglas/frankenphp:builder-php8.5" ] && [ "$RUNTIME_IMAGE" = "dunglas/frankenphp:php8.5" ]'

php_get_images 8.4.3 false >/dev/null 2>&1
assert "a full version is used as is" '[ "$RUNTIME_IMAGE" = "dunglas/frankenphp:php8.4.3" ]'

php_get_images 8.2 false >/dev/null 2>&1
assert "8.2 still has its image" '[ "$RUNTIME_IMAGE" = "dunglas/frankenphp:php8.2" ]'

php_get_images 8.1 false >/dev/null 2>&1
assert "8.1 falls back to 8.3" '[ "$RUNTIME_IMAGE" = "dunglas/frankenphp:php8.3" ]'

mkdir -p "$TMP/ext" "$TMP/plain"
echo '{"require":{"php":">=8.2","ext-pdo_pgsql":"*","ext-intl":"*"}}' > "$TMP/ext/composer.json"
echo '{"require":{"php":">=8.2"}}' > "$TMP/plain/composer.json"

php_generate_builder "$TMP/builder" "$TMP/ext" "" 2>/dev/null
assert "builder installs ext-* with install-php-extensions" 'grep -q "install-php-extensions" "$TMP/builder" && ! grep -q "docker-php-ext-install" "$TMP/builder"'

source "$ROOT_DIR/lib/nodejs.sh"
source "$ROOT_DIR/lib/buildpacks.sh"
get_cache_id() { echo "cache-$1"; }

mkdir -p "$TMP/app" "$TMP/pathrepo" "$TMP/vendordir"
echo '{"require":{"php":">=8.2"},"scripts":{"compile":["echo hi"]}}' > "$TMP/app/composer.json"
echo '{}' > "$TMP/app/package.json"
echo '{"repositories":[{"type":"path","url":"../pkg"}],"require":{"php":">=8.2"}}' > "$TMP/pathrepo/composer.json"
echo '{"config":{"vendor-dir":"lib/vendor"}}' > "$TMP/vendordir/composer.json"

ADDITIONAL_LANGS=(nodejs)
USE_CACHE_MOUNTS=true php_generate_builder "$TMP/b-app" "$TMP/app" "make assets" 2>/dev/null
line() { grep -n -- "$2" "$1" | head -1 | cut -d: -f1; }
assert "composer comes from the pinned image, not the installer" 'grep -q "^COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer" "$TMP/b-app" && ! grep -q getcomposer.org "$TMP/b-app"'
assert "manifest install skips autoloader and scripts" 'grep -q "composer install --no-dev --prefer-dist --no-autoloader --no-scripts --no-interaction" "$TMP/b-app"'
assert "cache mount target matches COMPOSER_CACHE_DIR" 'grep -q "id=cache-composer,target=/tmp/composer-cache" "$TMP/b-app" && grep -q "COMPOSER_CACHE_DIR=/tmp/composer-cache composer install --no-dev --prefer-dist --no-autoloader" "$TMP/b-app"'
assert "full install with scripts runs after the source copy" '[ "$(line "$TMP/b-app" "^COPY \. \.")" -lt "$(line "$TMP/b-app" "composer install --no-dev --prefer-dist --optimize-autoloader --no-interaction")" ]'
assert "script failures are not swallowed" '! grep -q "|| true" "$TMP/b-app" && ! grep -q "2>/dev/null" "$TMP/b-app"'
assert "compile script runs before the build command" '[ "$(line "$TMP/b-app" "run-script --no-dev --no-interaction compile")" -lt "$(line "$TMP/b-app" "make assets")" ]'
assert "node deps install before the source copy" '[ "$(line "$TMP/b-app" "^COPY package.json")" -lt "$(line "$TMP/b-app" "^COPY \. \.")" ]'

ADDITIONAL_LANGS=()
USE_CACHE_MOUNTS=false php_generate_builder "$TMP/b-nonode" "$TMP/app" "" 2>/dev/null
assert "no node deps without the nodejs buildpack" '! grep -q "COPY package.json" "$TMP/b-nonode"'
assert "no cache mounts when disabled" '! grep -q "mount=type=cache" "$TMP/b-nonode"'

php_generate_builder "$TMP/b-plain" "$TMP/plain" "" 2>/dev/null
assert "no compile step without a compile script" '! grep -q "compile" "$TMP/b-plain"'

php_generate_builder "$TMP/b-path" "$TMP/pathrepo" "" 2>/dev/null
assert "path repositories install from the full source" '! grep -q "^COPY composer.json" "$TMP/b-path" && [ "$(grep -c "composer install" "$TMP/b-path")" -eq 1 ]'

php_generate_runtime_base "$TMP/r-app" "dunglas/frankenphp:php8.4" "$TMP/app"
echo "COPY --from=builder /usr/local/bin/node /usr/local/bin/" >> "$TMP/r-app"
php_generate_runtime "$TMP/r-app" "$TMP/app"
assert "runtime copies vendor separately from the app" 'grep -q "^COPY --from=builder --chown=1000:1000 /build/vendor /app/vendor$" "$TMP/r-app" && grep -q "^COPY --from=builder --chown=1000:1000 --exclude=vendor /build /app$" "$TMP/r-app"'

php_generate_runtime "$TMP/r-vendordir" "$TMP/vendordir"
assert "app is copied after the runtime copies and ini setup" '[ "$(line "$TMP/r-app" "/usr/local/bin/node")" -lt "$(line "$TMP/r-app" "/build/vendor")" ] && [ "$(line "$TMP/r-app" "zz-lyngpacks.ini")" -lt "$(line "$TMP/r-app" "/build/vendor")" ]'
assert "runtime honours config.vendor-dir" 'grep -q "/build/lib/vendor /app/lib/vendor" "$TMP/r-vendordir" && grep -q -- "--exclude=lib/vendor" "$TMP/r-vendordir"'

mkdir -p "$TMP/nocomposer"
php_generate_runtime "$TMP/r-nocomposer" "$TMP/nocomposer"
assert "runtime without composer copies the app in one step" '[ "$(grep -c "^COPY --from=builder" "$TMP/r-nocomposer")" -eq 1 ]'

php_generate_runtime_base "$TMP/runtime" "dunglas/frankenphp:php8.4" "$TMP/ext"
php_generate_runtime "$TMP/runtime" "$TMP/ext"
assert "runtime installs ext-*" 'grep -q "for ext in bz2 intl mysqli pdo_mysql pdo_pgsql pgsql sockets zip;" "$TMP/runtime"'
assert "runtime installs them before copying the app" '[ "$(grep -n "install-php-extensions" "$TMP/runtime" | cut -d: -f1)" -lt "$(grep -n "COPY --from=builder" "$TMP/runtime" | head -1 | cut -d: -f1)" ]'

php_generate_runtime_base "$TMP/runtime-plain" "dunglas/frankenphp:php8.4" "$TMP/plain"
assert "database drivers are always installed" 'grep -q "for ext in bz2 mysqli pdo_mysql pdo_pgsql pgsql sockets zip;" "$TMP/runtime-plain"'

php_generate_runtime "$TMP/runtime-ini" "$TMP/plain"
assert "ini settings go where PHP reads them" 'grep -q "\$PHP_INI_DIR/conf.d/zz-lyngpacks.ini" "$TMP/runtime-ini" && ! grep -q "/usr/local/lib/php.ini" "$TMP/runtime-ini"'

assert "error reporting is a number PHP can read from the environment" 'grep -q "^ENV PHP_INI_ERROR_REPORTING=32767$" "$TMP/runtime-ini"'
assert "session cookies survive a redirect from another site" 'grep -q "^ENV PHP_INI_SESSION_COOKIE_SAMESITE=Lax$" "$TMP/runtime-ini"'

mkdir -p "$TMP/lock"
echo '{"require":{"php":"^8.2","ext-redis":"*"}}' > "$TMP/lock/composer.json"
echo '{"packages":[{"name":"a/a","require":{"php":"^8.1","ext-gd":"*","ext-PDO":"*","ext-mcrypt":"*"}},{"name":"b/b","require":[]},{"name":"c/c","provide":{"ext-mcrypt":"*"}}],"packages-dev":[{"name":"d/d","require":{"ext-xdebug":"*"}}]}' > "$TMP/lock/composer.lock"
assert "extensions of locked packages are installed" '[ "$(php_detect_extensions "$TMP/lock")" = "bz2 gd mysqli pdo pdo_mysql pdo_pgsql pgsql redis sockets zip" ]'

assert "missing lock is reported" 'php_generate_builder "$TMP/b-nolock" "$TMP/plain" "" | grep -q "No composer.lock found"'
assert "present lock is not reported" '! php_generate_builder "$TMP/b-lock" "$TMP/lock" "" | grep -q "No composer.lock found"'

for patches in '{"extra":{"patches":{"a/a":{"fix":"patches/a.patch"}}}}' '{"extra":{"patches-file":"p.json"}}'; do
  mkdir -p "$TMP/patched"
  echo "$patches" > "$TMP/patched/composer.json"
  rm -f "$TMP/b-patched"
  php_generate_builder "$TMP/b-patched" "$TMP/patched" "" >/dev/null 2>&1
  assert "patched packages install from the full source" '! grep -q "^COPY composer.json" "$TMP/b-patched" && [ "$(grep -c "composer install" "$TMP/b-patched")" -eq 1 ]'
done

BUILD_ARGS=(--build-arg "COMPOSER_GITHUB_OAUTH_TOKEN=ghp_value")
php_generate_builder "$TMP/b-token" "$TMP/lock" "" >/dev/null 2>&1
assert "GitHub token reaches composer by reference only" '[ "$(grep -c "COMPOSER_AUTH=.*github.com.*\$COMPOSER_GITHUB_OAUTH_TOKEN.* composer install" "$TMP/b-token")" -eq 2 ] && ! grep -q ghp_value "$TMP/b-token"'
BUILD_ARGS+=(--build-arg "COMPOSER_AUTH={}")
assert "COMPOSER_AUTH from the app wins" '[ -z "$(php_composer_auth)" ]'
BUILD_ARGS=()
assert "no composer auth without a token" '[ -z "$(php_composer_auth)" ]'

SERVE='frankenphp php-server --listen :$PORT -r'
assert "vendor/bin web command" '[ "$(php_translate_heroku_command "vendor/bin/heroku-php-apache2 public/")" = "$SERVE public" ]'
assert "web command options are dropped" '[ "$(php_translate_heroku_command "heroku-php-nginx -C nginx.conf -v -F fpm.conf web/")" = "$SERVE web" ]'
assert "web command without a document root" '[ "$(php_translate_heroku_command "heroku-php-nginx -C nginx.conf")" = "$SERVE ." ]'
assert "commands around the web command are kept" '[ "$(php_translate_heroku_command "php check.php && exec vendor/bin/heroku-php-nginx public/ & wait")" = "php check.php && exec $SERVE public & wait" ]'

mkdir -p "$TMP/web/public"
touch "$TMP/web/index.php"
assert "assets folder is not the web root" '[ "$(php_detect_webroot "$TMP/web")" = "." ]'
assert "release uses the same web root" 'RELEASE_LANGUAGE=php "$ROOT_DIR/bin/release" "$TMP/web" | grep -qF "web: $SERVE ."'
touch "$TMP/web/public/index.php"
assert "folder with index.php is the web root" '[ "$(php_detect_webroot "$TMP/web")" = "public" ]'
rm "$TMP/web/index.php" "$TMP/web/public/index.php"
assert "folder is the web root when the project root has no index.php" '[ "$(php_detect_webroot "$TMP/web")" = "public" ]'
echo "web: vendor/bin/heroku-php-nginx -C nginx.conf public/" > "$TMP/web/Procfile"
assert "release translates the Procfile" 'RELEASE_LANGUAGE=php "$ROOT_DIR/bin/release" "$TMP/web" | grep -qF "web: $SERVE public"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
