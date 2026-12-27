#!/bin/bash
# Python build support for lyngpacks

# Get Docker images for Python builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
python_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/python:${version}-dev"
    RUNTIME_IMAGE="dhi.io/python:${version}"
  else
    BUILD_IMAGE="python:${version}"
    RUNTIME_IMAGE="python:${version}-slim"
  fi
}

python_version_declared() {
  local build_dir="$1"
  [ -n "$PYTHON_VERSION" ] && return 0
  [ -f "$build_dir/runtime.txt" ] && return 0
  grep -qE '^[^#]*[0-9]' "$build_dir/.python-version" 2>/dev/null && return 0
  grep -qE '^requires-python[[:space:]]*=' "$build_dir/uv.lock" 2>/dev/null && return 0
  grep -qE '^(requires-python|python)[[:space:]]*=' "$build_dir/pyproject.toml" 2>/dev/null
}

python_previous_version() {
  local image="$1" log config attempt
  case "${image##*/}" in *:*) image="${image%:*}" ;; esac
  log=$(mktemp)
  for attempt in 1 2 3; do
    if config=$(docker buildx imagetools inspect "${image}:latest" --format '{{json .Image}}' 2>"$log"); then
      rm -f "$log"
      echo "$config" | jq -r --arg platform "$DOCKER_PLATFORM" '(.[$platform] // .) | .config.Env // [] | .[]' 2>/dev/null \
        | sed -nE 's/^PYTHON_VERSION=([0-9]+\.[0-9]+).*/\1/p' | head -1
      return 0
    fi
    is_transient_registry_error "$log" || break
    [ "$attempt" -lt 3 ] && sleep 5
  done
  grep -qiE 'not found|(manifest|name) unknown' "$log" || warning "Cannot read the Python version of the last build" >&2
  rm -f "$log"
}

# Detect which runtime libraries are needed based on requirements
# Sets: PYTHON_APT_PACKAGES
python_detect_dependencies() {
  local build_dir="$1"

  local needs_libpq=false
  local needs_mysql=false
  local needs_sqlite=false
  local needs_lxml=false

  # Check requirements.txt
  if [ -f "$build_dir/requirements.txt" ]; then
    grep -qiE "psycopg|asyncpg|aiopg" "$build_dir/requirements.txt" && needs_libpq=true
    grep -qiE "mysqlclient|pymysql|aiomysql" "$build_dir/requirements.txt" && needs_mysql=true
    grep -qiE "aiosqlite" "$build_dir/requirements.txt" && needs_sqlite=true
    grep -qiE "^lxml" "$build_dir/requirements.txt" && needs_lxml=true
  fi

  # Check pyproject.toml (for uv/poetry projects)
  if [ -f "$build_dir/pyproject.toml" ]; then
    grep -qiE "psycopg|asyncpg|aiopg" "$build_dir/pyproject.toml" && needs_libpq=true
    grep -qiE "mysqlclient|pymysql|aiomysql" "$build_dir/pyproject.toml" && needs_mysql=true
    grep -qiE "aiosqlite" "$build_dir/pyproject.toml" && needs_sqlite=true
    grep -qiE "\"lxml\"" "$build_dir/pyproject.toml" && needs_lxml=true
  fi

  # Check uv.lock for dependencies
  if [ -f "$build_dir/uv.lock" ]; then
    grep -qiE "name = \"psycopg|name = \"asyncpg|name = \"aiopg" "$build_dir/uv.lock" && needs_libpq=true
    grep -qiE "name = \"mysqlclient|name = \"pymysql|name = \"aiomysql" "$build_dir/uv.lock" && needs_mysql=true
    grep -qiE "name = \"aiosqlite" "$build_dir/uv.lock" && needs_sqlite=true
    grep -qiE "name = \"lxml" "$build_dir/uv.lock" && needs_lxml=true
  fi

  # Build apt packages list
  PYTHON_APT_PACKAGES=""
  [ "$needs_libpq" = true ] && PYTHON_APT_PACKAGES="$PYTHON_APT_PACKAGES libpq5"
  [ "$needs_mysql" = true ] && PYTHON_APT_PACKAGES="$PYTHON_APT_PACKAGES libmariadb3"
  [ "$needs_sqlite" = true ] && PYTHON_APT_PACKAGES="$PYTHON_APT_PACKAGES libsqlite3-0"
  [ "$needs_lxml" = true ] && PYTHON_APT_PACKAGES="$PYTHON_APT_PACKAGES libxml2 libxslt1.1"
}

# Check if this is a uv project
python_is_uv_project() {
  local build_dir="$1"
  [ -f "$build_dir/uv.lock" ]
}

PYTHON_UV_VERSION="0.13.15"
PYTHON_POETRY_VERSION="2.5.3"
PYTHON_PIPENV_VERSION="2026.13.0"

python_package_manager() {
  local build_dir="$1"
  if python_is_uv_project "$build_dir"; then echo uv
  elif [ -f "$build_dir/requirements.txt" ]; then echo pip
  elif [ -f "$build_dir/Pipfile" ]; then echo pipenv
  elif [ -f "$build_dir/poetry.lock" ]; then echo poetry
  elif [ -f "$build_dir/pyproject.toml" ]; then echo pyproject
  else echo none
  fi
}

python_needs_full_source() {
  local build_dir="$1"
  local pm="$2"
  case "$pm" in
    pip)
      grep -qE '^[[:space:]]*(-e|--editable|-r|--requirement|-c|--constraint)([[:space:]=]|$)|^[[:space:]]*(\.|/|file:)|@[[:space:]]*file:' "$build_dir/requirements.txt"
      ;;
    pipenv)
      grep -qE '(^|[{,[:space:]])(path|editable)[[:space:]]*=' "$build_dir/Pipfile"
      ;;
    poetry|uv)
      grep -qE '(^|[{,[:space:]])path[[:space:]]*=|^\[tool\.uv\.workspace\]' "$build_dir/pyproject.toml" 2>/dev/null
      ;;
    pyproject)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Generate builder stage for Python
# Args: dockerfile_path, build_dir, build_command
python_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  local pm full_source=false
  pm=$(python_package_manager "$build_dir")
  python_needs_full_source "$build_dir" "$pm" && full_source=true

  # Cache mount prefix (only when BUILD_CACHE_DIR is set for persistent storage)
  local pip_mount="" mount_prefix="" cache_cleanup=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    pip_mount="--mount=type=cache,target=/root/.cache/pip,sharing=shared "
    case "$pm" in
      uv) mount_prefix="--mount=type=cache,target=/root/.cache/uv,sharing=shared " ;;
      poetry) mount_prefix="${pip_mount}--mount=type=cache,target=/root/.cache/pypoetry,sharing=shared " ;;
      pipenv) mount_prefix="${pip_mount}--mount=type=cache,target=/root/.cache/pipenv,sharing=shared " ;;
      *) mount_prefix="$pip_mount" ;;
    esac
  else
    cache_cleanup=" \\
    && rm -rf /root/.cache"
  fi

  cat >> "$dockerfile" <<'EOF'
ENV PYTHONUNBUFFERED=1
ENV LANG=en_US.UTF-8
EOF

  local venv activate install finish=""
  if [ "$pm" = "uv" ]; then
    # uv project: use native uv for package management
    venv="/app/.venv"
    activate=""
    [ "$USE_CACHE_MOUNTS" = "true" ] && echo 'ENV UV_LINK_MODE=copy' >> "$dockerfile"
    cat >> "$dockerfile" <<EOF
RUN ${pip_mount}pip install uv==${PYTHON_UV_VERSION}${cache_cleanup}
EOF
    install="uv venv /app/.venv \\
    && UV_PROJECT_ENVIRONMENT=/app/.venv uv sync --locked --no-default-groups"
    if [ "$full_source" = false ]; then
      install="${install} --no-install-project"
      finish="UV_PROJECT_ENVIRONMENT=/app/.venv uv sync --locked --no-default-groups"
    fi
  else
    # Non-uv Python: use pip/pipenv/poetry with venv
    venv="/opt/venv"
    activate=". /opt/venv/bin/activate && "
    cat >> "$dockerfile" <<EOF
# Create virtualenv (cached unless Python version changes)
RUN ${pip_mount}python -m venv /opt/venv \\
    && /opt/venv/bin/pip install --upgrade pip${cache_cleanup}
EOF
    case "$pm" in
      pip)
        install="pip install -r requirements.txt"
        ;;
      pipenv)
        echo "RUN ${pip_mount}python -m venv /opt/pipenv && /opt/pipenv/bin/pip install pipenv==${PYTHON_PIPENV_VERSION}${cache_cleanup}" >> "$dockerfile"
        if [ -f "$build_dir/Pipfile.lock" ]; then
          install="/opt/pipenv/bin/pipenv install --deploy"
        else
          install="/opt/pipenv/bin/pipenv install"
        fi
        ;;
      poetry)
        echo "RUN ${pip_mount}python -m venv /opt/poetry && /opt/poetry/bin/pip install poetry==${PYTHON_POETRY_VERSION}${cache_cleanup}" >> "$dockerfile"
        install="/opt/poetry/bin/poetry sync --only main --no-interaction --no-ansi"
        if [ "$full_source" = false ]; then
          finish="${install}"
          install="${install} --no-root"
        fi
        ;;
      pyproject)
        install="pip install ."
        ;;
    esac
  fi

  # Python-optimized layer caching: copy requirements first, pip install, then copy rest
  if [ "$full_source" = true ]; then
    echo "COPY . ." >> "$dockerfile"
  else
    echo "# Copy dependency files first for layer caching (pip install cached if requirements unchanged)" >> "$dockerfile"
    echo "COPY requirements.txt* pyproject.toml* poetry.lock* Pipfile* uv.lock* ./" >> "$dockerfile"
  fi

  if [ "$pm" != "none" ]; then
    cat >> "$dockerfile" <<EOF
RUN ${mount_prefix}${activate}${install}${cache_cleanup}
EOF
  fi

  if [ "$full_source" = false ]; then
    echo "" >> "$dockerfile"
    echo "# Copy rest of source code (this layer changes on every code change)" >> "$dockerfile"
    echo "COPY . ." >> "$dockerfile"
  fi

  local step
  if [ -n "$build_command" ]; then
    step="${build_command}"
  else
    step="if [ -f manage.py ] && [ \"\${DISABLE_COLLECTSTATIC:-0}\" = 0 ] && ${venv}/bin/python -c 'import django' 2>/dev/null; then ${venv}/bin/python manage.py collectstatic --noinput; fi"
  fi
  local run_mount=""
  if [ -n "$finish" ]; then
    step="${finish} \\
    && ${step}"
    run_mount="$mount_prefix"
  fi

  cat >> "$dockerfile" <<EOF
RUN ${run_mount}${activate}${step} \\
    && (find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null; \\
       rm -rf .git .github .gitignore test tests pytest.ini .pytest_cache .coverage htmlcov 2>/dev/null; true)${finish:+${cache_cleanup}}
EOF
  echo "ENV PATH=\"${venv}/bin:\$PATH\"" >> "$dockerfile"
}

# Generate runtime stage base for Python (apt-get install, user creation)
# Args: dockerfile_path, runtime_image, build_dir
python_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local build_dir="$3"
  local is_dhi_image="${4:-false}"
  local dhi_user="${5:-nonroot}"

  local owner="1000:1000"
  if [ "$is_dhi_image" = true ]; then
    owner="${dhi_user}:${dhi_user}"
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage (Docker Hardened Image - uses ${dhi_user} user)
FROM ${runtime_image}
DOCKERFILE_FOOTER
  else
    python_detect_dependencies "$build_dir"

    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage
FROM ${runtime_image}

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget
DOCKERFILE_FOOTER

    # Install runtime dependencies BEFORE copying app (for layer caching)
    if [ -n "$PYTHON_APT_PACKAGES" ]; then
      cat >> "$dockerfile" <<EOF

# Install runtime dependencies BEFORE copying app (for layer caching)
RUN ${APT_EOL_FIX} \\
    && apt-get update && apt-get install -y --no-install-recommends ${PYTHON_APT_PACKAGES} \\
    && apt-get clean && rm -rf /var/lib/apt/lists/*
EOF
    fi
  fi

  local venv="/opt/venv"
  python_is_uv_project "$build_dir" && venv="/app/.venv"

  cat >> "$dockerfile" <<EOF

WORKDIR /app

# Copy virtualenv from builder
COPY --from=builder --chown=${owner} ${venv} ${venv}
ENV PATH="${venv}/bin:\$PATH"

# Python production environment
ENV PYTHONUNBUFFERED=1
ENV LANG=en_US.UTF-8
ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONPATH=/app
ENV FORWARDED_ALLOW_IPS=*
EOF
}

# Generate runtime stage environment for Python
# Args: dockerfile_path, is_dhi_image, dhi_user, build_dir
python_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"
  local build_dir="$4"

  local owner="1000:1000"
  [ "$is_dhi_image" = true ] && owner="${dhi_user}:${dhi_user}"
  local exclude=""
  python_is_uv_project "$build_dir" && exclude="--exclude=.venv "

  cat >> "$dockerfile" <<EOF

# Copy application from builder
COPY --from=builder --chown=${owner} ${exclude}/build /app
EOF
}
