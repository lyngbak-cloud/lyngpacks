#!/bin/bash
# PHP build support for lyngpacks

# Get Docker images for PHP builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
php_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/php:${version}-dev"
    RUNTIME_IMAGE="dhi.io/php:${version}"
  else
    # FrankenPHP: modern PHP app server (Go + Caddy based)
    local php_major_minor=$(echo "$version" | sed 's/^\([0-9]*\.[0-9]*\).*/\1/')
    case "$php_major_minor" in
      8.[2-9]|8.[1-9][0-9]|9.*)
        if echo "$version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
          BUILD_IMAGE="dunglas/frankenphp:builder-php${version}"
          RUNTIME_IMAGE="dunglas/frankenphp:php${version}"
        else
          BUILD_IMAGE="dunglas/frankenphp:builder-php${php_major_minor}"
          RUNTIME_IMAGE="dunglas/frankenphp:php${php_major_minor}"
        fi
        ;;
      *)
        warning "PHP ${php_major_minor} is not supported, using PHP 8.3"
        BUILD_IMAGE="dunglas/frankenphp:builder-php8.3"
        RUNTIME_IMAGE="dunglas/frankenphp:php8.3"
        ;;
    esac
  fi
}

PHP_DEFAULT_EXTENSIONS="bz2 mysqli pdo_mysql pdo_pgsql pgsql sockets zip"

# Detect PHP extensions from composer.json and composer.lock
php_detect_extensions() {
  local build_dir="$1"

  {
    printf '%s\n' $PHP_DEFAULT_EXTENSIONS
    jq -r '.require | objects | keys[] | select(startswith("ext-")) | sub("ext-"; "")' "$build_dir/composer.json" 2>/dev/null
    jq -r '([.packages[]? | (.provide, .replace) | objects | keys[]]) as $provided
      | .packages[]?.require | objects | keys[]
      | select(startswith("ext-") and (IN($provided[]) | not)) | sub("ext-"; "")' "$build_dir/composer.lock" 2>/dev/null
  } | tr '[:upper:]' '[:lower:]' | sort -u | tr '\n' ' ' | xargs
}

# Install the ext-* requirements the image lacks. Loaded modules are skipped,
# matched the way composer names them (lowercase, spaces as dashes).
# Args: dockerfile_path, extensions
php_generate_extensions_install() {
  local dockerfile="$1"
  local php_extensions="$2"

  [ -z "$php_extensions" ] && return

  cat >> "$dockerfile" <<EOF

# Install PHP extensions: $php_extensions
RUN loaded=\$(php -m | tr 'A-Z ' 'a-z-'); missing=""; \\
    for ext in $php_extensions; do \\
      echo "\$loaded" | grep -qx "\$ext" || missing="\$missing \$ext"; \\
    done; \\
    if [ -n "\$missing" ]; then install-php-extensions \$missing; fi
EOF
}

# Detect web root directory
php_detect_webroot() {
  local build_dir="$1"

  for dir in web public html www; do
    if [ -f "$build_dir/$dir/index.php" ] || { [ -d "$build_dir/$dir" ] && [ ! -f "$build_dir/index.php" ]; }; then
      echo "$dir"
      return
    fi
  done
  echo "."
}

php_translate_heroku_command() {
  local args docroot
  [[ "$1" =~ ^(.*[[:space:]])?[^[:space:]]*heroku-php-(apache2|nginx)([[:space:]].*)?$ ]] || { echo "$1"; return; }
  local prefix="${BASH_REMATCH[1]}"
  read -r args <<< "${BASH_REMATCH[3]}"
  while [[ "$args" == -* ]]; do
    if [[ "$args" =~ ^-[CcFfilp][[:space:]] ]]; then
      read -r _ _ args <<< "$args"
    else
      read -r _ args <<< "$args"
    fi
  done
  read -r docroot args <<< "$args"
  docroot="${docroot%/}"
  echo "${prefix}frankenphp php-server --listen :\$PORT -r ${docroot:-.}${args:+ $args}"
}

php_composer_vendor_dir() {
  jq -r '.config["vendor-dir"] // "vendor"' "$1/composer.json" 2>/dev/null || echo vendor
}

php_has_path_repositories() {
  [ "$(jq '[.repositories // [] | .[] | objects | select(.type == "path")] | length' "$1/composer.json" 2>/dev/null)" -gt 0 ] 2>/dev/null
}

php_uses_composer_patches() {
  [ -f "$1/patches.json" ] || jq -e '.extra | objects | has("patches") or has("patches-file") or has("composer-patches")' "$1/composer.json" >/dev/null 2>&1
}

php_composer_auth() {
  case " ${BUILD_ARGS[*]} " in
    *" COMPOSER_AUTH="*) return ;;
    *" COMPOSER_GITHUB_OAUTH_TOKEN="*) ;;
    *) [ -n "$COMPOSER_GITHUB_OAUTH_TOKEN" ] && [ -z "$COMPOSER_AUTH" ] || return 0 ;;
  esac
  printf '%s' 'COMPOSER_AUTH="{\"github-oauth\":{\"github.com\":\"$COMPOSER_GITHUB_OAUTH_TOKEN\"}}" '
}

php_secondary_nodejs() {
  local build_dir="$1"
  local bp_lang
  [ -f "$build_dir/package.json" ] || return 1
  for bp_lang in "${ADDITIONAL_LANGS[@]}"; do
    case "$bp_lang" in nodejs|node) return 0 ;; esac
  done
  return 1
}

php_generate_composer_install() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"
  local composer_image="composer:2"
  local cache_mount=""
  local cache_env="COMPOSER_CACHE_DIR=/tmp/composer-cache $(php_composer_auth)"

  if [ ! -f "$build_dir/composer.lock" ] && jq -e '.require | objects | length > 0' "$build_dir/composer.json" >/dev/null 2>&1; then
    warning "No composer.lock found. Dependency versions can change with every build. Run 'composer update' and commit composer.lock."
  fi

  if [ -n "$REGISTRY_MIRROR" ] && declare -F rewrite_image >/dev/null; then
    composer_image=$(rewrite_image "$composer_image")
  fi
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    cache_mount="--mount=type=cache,id=$(get_cache_id composer),target=/tmp/composer-cache,sharing=shared \\
    "
  fi

  cat >> "$dockerfile" <<EOF

COPY --from=${composer_image} /usr/bin/composer /usr/local/bin/composer
EOF

  if ! php_has_path_repositories "$build_dir" && ! php_uses_composer_patches "$build_dir"; then
    cat >> "$dockerfile" <<EOF

COPY composer.json composer.lock* ./
RUN ${cache_mount}${cache_env}composer install --no-dev --prefer-dist --no-autoloader --no-scripts --no-interaction
EOF
  fi

  if php_secondary_nodejs "$build_dir"; then
    echo "" >> "$dockerfile"
    buildpack_generate_deps "$dockerfile" "nodejs" "$build_dir"
  fi

  local steps="${cache_env}composer install --no-dev --prefer-dist --optimize-autoloader --no-interaction"
  if [ "$(jq -r 'has("scripts") and (.scripts | has("compile"))' "$build_dir/composer.json" 2>/dev/null)" = "true" ]; then
    steps="${steps} \\
    && composer run-script --no-dev --no-interaction compile"
  fi
  if [ -n "$build_command" ]; then
    steps="${steps} \\
    && ${build_command}"
  fi

  cat >> "$dockerfile" <<EOF

COPY . .
RUN ${cache_mount}${steps}
EOF
}

# Generate builder stage for PHP
# Args: dockerfile_path, build_dir, build_command
php_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache ID for BuildKit PVC cache
  local composer_id=$(get_cache_id composer)

  # Detect PHP extensions
  local php_extensions=$(php_detect_extensions "$build_dir")

  # Check if this is a DHI image
  local is_dhi_image="false"
  if [[ "$BUILD_IMAGE" == dhi.io/* ]]; then
    is_dhi_image="true"
  fi

  # Install PHP extensions if needed
  if [ -n "$php_extensions" ]; then
    if [ "$is_dhi_image" = "true" ]; then
      cat >> "$dockerfile" <<EOF
# Install PHP extensions: $php_extensions
RUN for ext in $php_extensions; do \\
      if ! php -m | grep -qi "\$ext"; then \\
        echo "Installing extension: \$ext" && \\
        pecl install "\$ext" 2>/dev/null || echo "Extension \$ext may be bundled or unavailable"; \\
        echo "extension=\$ext.so" >> \$PHP_INI_DIR/conf.d/\$ext.ini 2>/dev/null || true; \\
      fi; \\
    done
EOF
    else
      php_generate_extensions_install "$dockerfile" "$php_extensions"
    fi
  fi

  # Install unzip for Composer zip downloads (FrankenPHP builder doesn't include it)
  if [ "$is_dhi_image" != "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Install unzip for faster Composer downloads (zip instead of git clone)
RUN apt-get update && apt-get install -y --no-install-recommends unzip \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
EOF
  fi

  # Check if composer.json exists
  if [ ! -f "$build_dir/composer.json" ]; then
    # No composer, just copy everything
    cat >> "$dockerfile" <<'EOF'

# No composer.json, copy source files
COPY . .
EOF
    if [ -n "$build_command" ]; then
      cat >> "$dockerfile" <<EOF

RUN ${build_command}
EOF
    fi
    return
  fi

  if [ "$is_dhi_image" = "true" ]; then
    # Copy composer files first for layer caching
    cat >> "$dockerfile" <<'EOF'

# Copy composer files for layer caching (dependencies cached if unchanged)
COPY composer.json composer.lock* ./
EOF

    # DHI images: install composer locally
    if [ "$USE_CACHE_MOUNTS" = "true" ]; then
      cat >> "$dockerfile" <<EOF

# Install composer and dependencies (cached if composer.json/lock unchanged)
RUN --mount=type=cache,id=${composer_id},target=/root/.composer,sharing=shared \\
    php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \\
    && php composer-setup.php \\
    && php -r "unlink('composer-setup.php');" \\
    && php composer.phar install --no-dev --optimize-autoloader --ignore-platform-reqs --no-scripts

# Copy rest of source code
COPY . .
EOF
    else
      cat >> "$dockerfile" <<'EOF'

# Install composer and dependencies
RUN php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && php composer-setup.php \
    && php -r "unlink('composer-setup.php');" \
    && php composer.phar install --no-dev --optimize-autoloader --ignore-platform-reqs --no-scripts

# Copy rest of source code
COPY . .
EOF
    fi

    # Run post-install scripts and build command
    if [ -n "$build_command" ]; then
      cat >> "$dockerfile" <<EOF

# Run composer scripts and build command
RUN php composer.phar run-script post-install-cmd --no-interaction 2>/dev/null || true \\
    && ${build_command} \\
    && rm -f composer.phar
EOF
    else
      cat >> "$dockerfile" <<'EOF'

# Run composer scripts and cleanup
RUN php composer.phar run-script post-install-cmd --no-interaction 2>/dev/null || true \
    && rm -f composer.phar
EOF
    fi
  else
    php_generate_composer_install "$dockerfile" "$build_dir" "$build_command"
  fi
}

# Generate runtime stage base for PHP
# Extensions are installed before the app is copied, so code changes keep them cached.
# Args: dockerfile_path, runtime_image, build_dir
php_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local build_dir="$3"

  cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage
FROM ${runtime_image}

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget
DOCKERFILE_FOOTER

  php_generate_extensions_install "$dockerfile" "$(php_detect_extensions "$build_dir")"

  cat >> "$dockerfile" <<DOCKERFILE_FOOTER

WORKDIR /app
DOCKERFILE_FOOTER
}

php_generate_app_copy() {
  local dockerfile="$1"
  local build_dir="$2"

  echo "" >> "$dockerfile"
  if [ -f "$build_dir/composer.json" ]; then
    local vendor_dir=$(php_composer_vendor_dir "$build_dir")
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER
COPY --from=builder --chown=1000:1000 /build/${vendor_dir} /app/${vendor_dir}
COPY --from=builder --chown=1000:1000 --exclude=${vendor_dir} /build /app
DOCKERFILE_FOOTER
  else
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER
# Copy application from builder (source files already removed)
COPY --from=builder --chown=1000:1000 /build /app
DOCKERFILE_FOOTER
  fi
}

# Generate runtime stage environment for PHP
# Args: dockerfile_path, build_dir
php_generate_runtime() {
  local dockerfile="$1"
  local build_dir="$2"

  # Detect web root directory
  local php_webroot=$(php_detect_webroot "$build_dir")

  cat >> "$dockerfile" <<EOF

# PHP production ini settings
ENV PHP_INI_MEMORY_LIMIT=256M
ENV PHP_INI_MAX_EXECUTION_TIME=30
ENV PHP_INI_MAX_INPUT_TIME=60
ENV PHP_INI_POST_MAX_SIZE=64M
ENV PHP_INI_UPLOAD_MAX_FILESIZE=32M
ENV PHP_INI_MAX_FILE_UPLOADS=20
ENV PHP_INI_DISPLAY_ERRORS=Off
ENV PHP_INI_LOG_ERRORS=On
ENV PHP_INI_ERROR_REPORTING=32767
ENV PHP_INI_EXPOSE_PHP=Off
ENV PHP_INI_DATE_TIMEZONE=UTC
ENV PHP_INI_SESSION_USE_STRICT_MODE=1
ENV PHP_INI_SESSION_USE_COOKIES=1
ENV PHP_INI_SESSION_USE_ONLY_COOKIES=1
ENV PHP_INI_SESSION_COOKIE_HTTPONLY=1
ENV PHP_INI_SESSION_COOKIE_SECURE=1
ENV PHP_INI_SESSION_COOKIE_SAMESITE=Lax
ENV PHP_INI_OPCACHE_ENABLE=1
ENV PHP_INI_OPCACHE_MEMORY_CONSUMPTION=128
ENV PHP_INI_OPCACHE_VALIDATE_TIMESTAMPS=0
ENV PHP_INI_REALPATH_CACHE_SIZE=4096K
ENV PHP_INI_REALPATH_CACHE_TTL=600

# FrankenPHP environment
ENV CADDY_ADMIN=off
ENV PHP_WEBROOT=${php_webroot}

# Configure PHP ini and Caddy data directory
RUN mkdir -p /app/${php_webroot} /data/caddy \\
    && chown -R 1000:1000 /data/caddy \\
    && echo 'memory_limit = \${PHP_INI_MEMORY_LIMIT}' > \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'max_execution_time = \${PHP_INI_MAX_EXECUTION_TIME}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'max_input_time = \${PHP_INI_MAX_INPUT_TIME}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'post_max_size = \${PHP_INI_POST_MAX_SIZE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'upload_max_filesize = \${PHP_INI_UPLOAD_MAX_FILESIZE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'max_file_uploads = \${PHP_INI_MAX_FILE_UPLOADS}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'display_errors = \${PHP_INI_DISPLAY_ERRORS}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'log_errors = \${PHP_INI_LOG_ERRORS}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'error_reporting = \${PHP_INI_ERROR_REPORTING}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'expose_php = \${PHP_INI_EXPOSE_PHP}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'date.timezone = \${PHP_INI_DATE_TIMEZONE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.use_strict_mode = \${PHP_INI_SESSION_USE_STRICT_MODE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.use_cookies = \${PHP_INI_SESSION_USE_COOKIES}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.use_only_cookies = \${PHP_INI_SESSION_USE_ONLY_COOKIES}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.cookie_httponly = \${PHP_INI_SESSION_COOKIE_HTTPONLY}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.cookie_secure = \${PHP_INI_SESSION_COOKIE_SECURE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'session.cookie_samesite = \${PHP_INI_SESSION_COOKIE_SAMESITE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'opcache.enable = \${PHP_INI_OPCACHE_ENABLE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'opcache.memory_consumption = \${PHP_INI_OPCACHE_MEMORY_CONSUMPTION}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'opcache.validate_timestamps = \${PHP_INI_OPCACHE_VALIDATE_TIMESTAMPS}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'realpath_cache_size = \${PHP_INI_REALPATH_CACHE_SIZE}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini \\
    && echo 'realpath_cache_ttl = \${PHP_INI_REALPATH_CACHE_TTL}' >> \$PHP_INI_DIR/conf.d/zz-lyngpacks.ini
EOF

  php_generate_app_copy "$dockerfile" "$build_dir"
}
