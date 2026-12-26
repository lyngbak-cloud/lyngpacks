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

# Get app name from mix.exs
elixir_detect_app_name() {
  local build_dir="$1"

  if [ -f "$build_dir/mix.exs" ]; then
    grep -E "app:" "$build_dir/mix.exs" | head -1 | sed 's/.*:\([a-z_]*\).*/\1/'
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
    build_steps="mix compile \\
    && if [ -d \"assets\" ]; then \\
         mix assets.deploy 2>/dev/null || (cd assets && npm install && npm run deploy && cd .. && mix phx.digest); \\
       fi"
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
