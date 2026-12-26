#!/bin/bash
# Bun build support for lyngpacks

# Get Docker images for Bun builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
bun_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/bun:${version}-dev"
    RUNTIME_IMAGE="dhi.io/bun:${version}"
  else
    BUILD_IMAGE="oven/bun:${version}"
    RUNTIME_IMAGE="oven/bun:${version}-slim"
  fi
}

# Detect entry point from package.json scripts.start or common patterns
# Returns: index.ts, server.ts, src/index.ts, etc.
bun_detect_entrypoint() {
  local build_dir="$1"

  # Check package.json scripts.start for entry point
  if [ -f "$build_dir/package.json" ]; then
    local start_script=$(jq -r '.scripts.start // empty' "$build_dir/package.json" 2>/dev/null)
    if [ -n "$start_script" ]; then
      # Extract .ts/.js file from start command (e.g., "bun run index.ts" -> "index.ts")
      local entrypoint=$(echo "$start_script" | grep -oE '[a-zA-Z0-9_/-]+\.(ts|tsx|js|mjs)' | head -1)
      if [ -n "$entrypoint" ] && [ -f "$build_dir/$entrypoint" ]; then
        echo "$entrypoint"
        return
      fi
    fi
  fi

  # Fall back to common entry point patterns
  for file in index.ts server.ts app.ts main.ts src/index.ts src/server.ts index.js server.js; do
    if [ -f "$build_dir/$file" ]; then
      echo "$file"
      return
    fi
  done

  # Default to index.ts
  echo "index.ts"
}

# Check if package.json has a build script
bun_has_build_script() {
  local build_dir="$1"

  if [ -f "$build_dir/package.json" ]; then
    jq -e '.scripts.build' "$build_dir/package.json" >/dev/null 2>&1
  else
    return 1
  fi
}

# Generate builder stage for Bun
# Args: dockerfile_path, build_dir, build_command
bun_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache ID for BuildKit PVC cache
  local bun_id=$(get_cache_id bun)

  # Detect entry point
  local entrypoint=$(bun_detect_entrypoint "$build_dir")
  info "Detected Bun entry point: $entrypoint"

  # Check for build script
  local has_build=$(bun_has_build_script "$build_dir" && echo "true" || echo "false")

  local manifest_first=true
  if bun_install_needs_source "$build_dir"; then
    manifest_first=false
    info "bun install needs the full source (workspaces, patches, local deps or install scripts)"
  fi

  if [ "$manifest_first" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Copy dependency files for layer caching
COPY package.json bun.lock* bunfig.toml* .npmrc* ./
EOF
  else
    cat >> "$dockerfile" <<'EOF'

# Copy source code
COPY . .
EOF
  fi

  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    cat >> "$dockerfile" <<EOF

# Install dependencies (cached if package.json/lockfile unchanged)
RUN --mount=type=cache,id=${bun_id},target=/var/cache/bun-install,sharing=shared \\
    BUN_INSTALL_CACHE_DIR=/var/cache/bun-install bun install && mkdir -p node_modules
EOF
  else
    cat >> "$dockerfile" <<'EOF'

# Install dependencies
RUN bun install && mkdir -p node_modules
EOF
  fi

  if [ "$manifest_first" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Copy source code
COPY . .
EOF
  fi

  if [ -n "$build_command" ]; then
    cat >> "$dockerfile" <<EOF

# Build with custom command
RUN ${build_command}
EOF
  elif [ "$has_build" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Run build script
RUN bun run build
EOF
  fi
}

bun_install_needs_source() {
  local build_dir="$1"

  [ -f "$build_dir/package.json" ] || return 1
  jq -e '
    (.workspaces // null) != null
    or (.patchedDependencies // null) != null
    or ((.scripts // {}) | to_entries | any(.key | IN("preinstall", "install", "postinstall", "preprepare", "prepare", "postprepare")))
    or ([.dependencies, .devDependencies, .optionalDependencies] | map(select(type == "object") | to_entries[] | .value | strings | test("^(file|link):")) | any)
  ' "$build_dir/package.json" >/dev/null 2>&1
}

bun_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local is_dhi="$3"
  local dhi_user="$4"

  if [ "$is_dhi" = "true" ]; then
    cat >> "$dockerfile" <<EOF

# Runtime stage (Docker Hardened Image - uses ${dhi_user} user)
FROM ${runtime_image}

WORKDIR /app
COPY --from=builder --chown=${dhi_user}:${dhi_user} /build/node_modules /app/node_modules
COPY --from=builder --chown=${dhi_user}:${dhi_user} --exclude=node_modules /build /app
EOF
  else
    cat >> "$dockerfile" <<EOF

# Runtime stage
FROM ${runtime_image}

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget

WORKDIR /app
COPY --from=builder --chown=1000:1000 /build/node_modules /app/node_modules
COPY --from=builder --chown=1000:1000 --exclude=node_modules /build /app
EOF
  fi
}

# Generate runtime stage for Bun
# Args: dockerfile_path
bun_generate_runtime() {
  local dockerfile="$1"
  # Bun uses default locations, no special env vars needed
  :
}
