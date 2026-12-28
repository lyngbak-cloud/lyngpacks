#!/bin/bash
# Elixir/Phoenix build support for lyngpacks

# Get Docker images for Elixir builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
elixir_get_images() {
  local version="$1"
  local use_dhi="$2"

  # DHI images not available for Elixir
  if [ "$use_dhi" = "true" ]; then
    warning "DHI images not available for Elixir, using official images"
  fi
  BUILD_IMAGE="elixir:${version}"
  RUNTIME_IMAGE="elixir:${version}-slim"
}

elixir_check_otp_image() {
  local log
  [[ "$RUNTIME_IMAGE" == *-otp-*-slim ]] || return 0
  log=$(mktemp)
  if ! docker buildx imagetools inspect "$RUNTIME_IMAGE" >/dev/null 2>"$log" && \
     grep -qiE 'not found|(manifest|name) unknown' "$log"; then
    warning "No image for Elixir ${VERSION%-otp-*} on Erlang/OTP ${VERSION##*-otp-}. Using the image's own Erlang/OTP version."
    VERSION="${VERSION%-otp-*}"
    BUILD_IMAGE="${BUILD_IMAGE%-otp-*}"
    RUNTIME_IMAGE="${RUNTIME_IMAGE%-otp-*}-slim"
  fi
  rm -f "$log"
}

elixir_warn_buildpack_hooks() {
  local hooks
  hooks=$(sed -nE 's/^[[:space:]]*((hook_[a-z_]+|pre_compile|post_compile))=.*/\1/p' "$1/elixir_buildpack.config" 2>/dev/null | tr '\n' ' ')
  [ -n "$hooks" ] || return 0
  warning "Hooks in elixir_buildpack.config are not run: ${hooks% }"
  info "Move them to a Mix alias, or set BUILD_COMMAND."
}

# Detect if this is a Phoenix project
elixir_is_phoenix() {
  local build_dir="$1"

  if [ -f "$build_dir/mix.exs" ]; then
    grep -q ":phoenix" "$build_dir/mix.exs"
  else
    return 1
  fi
}

# Detect if project uses releases
elixir_uses_releases() {
  local build_dir="$1"

  if [ -f "$build_dir/mix.exs" ]; then
    grep -q "releases:" "$build_dir/mix.exs"
  else
    return 1
  fi
}

elixir_release_name() {
  local build_dir="$1" name
  name=$(grep -v '^[[:space:]]*#' "$build_dir/mix.exs" | tr '\n' ' ' | \
    sed -nE 's/.*[^a-z_]releases(:|\(?\)?,? do:?)[[:space:]]*\[[[:space:]]*"?([a-zA-Z0-9_]+)"?:.*/\2/p')
  echo "${name:-$(elixir_detect_app_name "$build_dir")}"
}

elixir_start_command() {
  local build_dir="$1" name server=""
  if grep -qsE ':phoenix(_live[a-z_]*)?,' "$build_dir/mix.exs" "$build_dir"/apps/*/mix.exs; then
    server="phoenix"
  fi
  if elixir_uses_releases "$build_dir"; then
    name=$(elixir_release_name "$build_dir")
    echo "${server:+env PHX_SERVER=true }_build/${MIX_ENV:-prod}/rel/$name/bin/$name start"
  elif [ -n "$server" ]; then
    echo "mix phx.server"
  else
    echo "mix run --no-halt"
  fi
}

# Get app name from mix.exs
elixir_detect_app_name() {
  local build_dir="$1"

  if [ -f "$build_dir/mix.exs" ]; then
    grep -oE '(^|[^a-z_])app:[[:space:]]*:[a-zA-Z0-9_]+' "$build_dir/mix.exs" | head -1 | sed 's/.*://'
  else
    echo "app"
  fi
}

# Generate builder stage for Elixir
# Args: dockerfile_path, build_dir, build_command, mix_env
elixir_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"
  local mix_env="$4"

  # Get per-app cache IDs for BuildKit PVC cache
  local hex_id=$(get_cache_id hex)
  local mix_id=$(get_cache_id mix)

  # Detect project type
  local is_phoenix=$(elixir_is_phoenix "$build_dir" && echo "true" || echo "false")
  local uses_releases=$(elixir_uses_releases "$build_dir" && echo "true" || echo "false")
  local app_name=$(elixir_detect_app_name "$build_dir")

  if [ "$is_phoenix" = "true" ]; then
    info "Detected Phoenix application"
  fi

  # Elixir build environment
  cat >> "$dockerfile" <<EOF
# Elixir build environment
ENV MIX_ENV=${mix_env}
ENV ERL_FLAGS="-noinput"
ENV HEX_HOME=/root/.hex
ENV MIX_HOME=/root/.mix
EOF

  if [ "$USE_CACHE_MOUNTS" != "true" ]; then
    cat >> "$dockerfile" <<'EOF'

RUN mix local.hex --force && mix local.rebar --force
EOF
  fi

  # Copy dependency files first for layer caching
  cat >> "$dockerfile" <<'EOF'

# Copy dependency files for layer caching
COPY mix.exs mix.lock* ./
EOF

  # For umbrella projects, copy all child mix.exs files
  if [ -d "$build_dir/apps" ]; then
    info "Detected Elixir umbrella project"
    local child child_name
    for child in "$build_dir"/apps/*/mix.exs; do
      [ -f "$child" ] || continue
      child_name=$(basename "$(dirname "$child")")
      echo "COPY apps/${child_name}/mix.exs ./apps/${child_name}/" >> "$dockerfile"
      if [ -d "$build_dir/apps/${child_name}/config" ]; then
        echo "COPY apps/${child_name}/config ./apps/${child_name}/config/" >> "$dockerfile"
      fi
    done
  fi

  if [ -d "$build_dir/config" ]; then
    cat >> "$dockerfile" <<'EOF'
COPY config ./config/
EOF
  fi

  local deps_steps="mix deps.get --only ${mix_env} \\
    && mix deps.compile"
  if [ -f "$build_dir/mix.exs" ] && grep -q ":esbuild" "$build_dir/mix.exs"; then
    deps_steps="${deps_steps} \\
    && { mix esbuild.install --if-missing || true; }"
  fi
  if [ -f "$build_dir/mix.exs" ] && grep -q ":tailwind" "$build_dir/mix.exs"; then
    deps_steps="${deps_steps} \\
    && { mix tailwind.install --if-missing || true; }"
  fi
  if [ "$uses_releases" != "true" ]; then
    deps_steps="${deps_steps} \\
    && cp -r /root/.mix /build/.mix && mkdir -p /build/.hex"
  fi

  local build_steps
  if [ -n "$build_command" ]; then
    build_steps="${build_command}"
  elif [ "$is_phoenix" = "true" ]; then
    build_steps="mix compile"
    if [ -f "$build_dir/assets/package.json" ]; then
      build_steps="${build_steps} \\
    && (cd assets && npm install) \\
    && { mix assets.deploy || (cd assets && npm run deploy && cd .. && mix phx.digest); }"
    elif [ -d "$build_dir/assets" ]; then
      build_steps="${build_steps} \\
    && mix assets.deploy"
    fi
  else
    build_steps="mix compile"
  fi
  if [ -z "$build_command" ] && [ "$uses_releases" = "true" ]; then
    build_steps="${build_steps} \\
    && mix release"
  fi

  local run_prefix="RUN"
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    run_prefix="RUN --mount=type=cache,id=${hex_id},target=/root/.hex,sharing=shared \\
    --mount=type=cache,id=${mix_id},target=/root/.mix,sharing=shared \\
   "
    deps_steps="mix local.hex --force \\
    && mix local.rebar --force \\
    && ${deps_steps}"
  fi

  cat >> "$dockerfile" <<EOF

# Fetch and compile dependencies (cached if mix.exs/mix.lock/config unchanged)
${run_prefix} ${deps_steps}

# Copy rest of source code
COPY . .

${run_prefix} ${build_steps}
EOF
}

elixir_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local uses_releases="$3"
  local npm_copies="$4"

  cat >> "$dockerfile" <<EOF

FROM ${runtime_image}

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt

RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget
EOF

  if [ "$uses_releases" != "true" ]; then
    cat >> "$dockerfile" <<EOF

# Install git (needed for git dependency verification at runtime)
RUN ${APT_EOL_FIX} \\
    && apt-get update && apt-get install -y --no-install-recommends git && rm -rf /var/lib/apt/lists/*
EOF
  fi

  cat >> "$dockerfile" <<EOF

WORKDIR /app
${npm_copies}COPY --from=builder --chown=1000:1000 /build /app
EOF
}

# Generate runtime stage for Elixir
# Args: dockerfile_path, mix_env, uses_releases
elixir_generate_runtime() {
  local dockerfile="$1"
  local mix_env="$2"
  local uses_releases="$3"

  cat >> "$dockerfile" <<EOF

# Elixir runtime environment
ENV MIX_ENV=${mix_env}
ENV HOME=/home/miget
EOF

  if [ "$uses_releases" = "true" ]; then
    # Releases are self-contained - no hex/mix needed at runtime
    info "Using Elixir release (no hex/mix needed at runtime)"
  else
    # Without releases, mix phx.server needs hex/mix and git (for git deps verification)
    cat >> "$dockerfile" <<EOF
ENV HEX_HOME=/app/.hex
ENV MIX_HOME=/app/.mix
EOF
  fi
}
