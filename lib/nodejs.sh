#!/bin/bash
# Node.js build support for lyngpacks

# Detect package manager from lockfiles and package.json
# Sets: NODEJS_PKG_MANAGER (npm, yarn, pnpm)
# Sets: NODEJS_MULTIPLE_LOCKFILES (true if multiple lockfiles found)
nodejs_detect_pkg_manager() {
  local build_dir="$1"
  NODEJS_PKG_MANAGER=""
  NODEJS_MULTIPLE_LOCKFILES=""

  # Count lockfiles to detect conflicts
  local lockfile_count=0
  [ -f "$build_dir/package-lock.json" ] && lockfile_count=$((lockfile_count + 1))
  [ -f "$build_dir/yarn.lock" ] && lockfile_count=$((lockfile_count + 1))
  [ -f "$build_dir/pnpm-lock.yaml" ] && lockfile_count=$((lockfile_count + 1))

  if [ "$lockfile_count" -gt 1 ]; then
    NODEJS_MULTIPLE_LOCKFILES="true"
  fi

  # Check lockfiles first (most reliable) - priority: pnpm > yarn > npm
  if [ -f "$build_dir/pnpm-lock.yaml" ]; then
    NODEJS_PKG_MANAGER="pnpm"
  elif [ -f "$build_dir/yarn.lock" ]; then
    NODEJS_PKG_MANAGER="yarn"
  elif [ -f "$build_dir/package-lock.json" ]; then
    NODEJS_PKG_MANAGER="npm"
  elif [ -f "$build_dir/package.json" ]; then
    # Check packageManager field in package.json (Corepack)
    local pkg_manager=$(grep -oE '"packageManager"[[:space:]]*:[[:space:]]*"[^"]*"' "$build_dir/package.json" 2>/dev/null | head -1)
    if [ -n "$pkg_manager" ]; then
      if echo "$pkg_manager" | grep -q "pnpm"; then
        NODEJS_PKG_MANAGER="pnpm"
      elif echo "$pkg_manager" | grep -q "yarn"; then
        NODEJS_PKG_MANAGER="yarn"
      else
        NODEJS_PKG_MANAGER="npm"
      fi
    else
      NODEJS_PKG_MANAGER="npm"
    fi
  fi
}

# Detect Next.js standalone output mode
# Sets: NEXTJS_STANDALONE="true" if next.config.{js,ts,mjs} has output: "standalone"
nodejs_detect_nextjs_standalone() {
  local build_dir="$1"
  NEXTJS_STANDALONE=""

  for cfg in next.config.js next.config.ts next.config.mjs; do
    if [ -f "$build_dir/$cfg" ]; then
      if grep -qE 'output\s*:\s*["\x27]standalone["\x27]' "$build_dir/$cfg" 2>/dev/null; then
        NEXTJS_STANDALONE="true"
      fi
      break
    fi
  done
}

# Get Docker images for Node.js builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
nodejs_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/node:${version}-dev"
    RUNTIME_IMAGE="dhi.io/node:${version}"
  else
    BUILD_IMAGE="node:${version}"
    RUNTIME_IMAGE="node:${version}-slim"
  fi
}

# Generate builder stage for Node.js
# Args: dockerfile_path, build_dir, build_command, s3_cache_bucket, cache_key
nodejs_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"
  local s3_cache_bucket="$4"
  local cache_key="$5"

  # Get per-app cache IDs for BuildKit PVC cache
  local npm_id=$(get_cache_id npm)
  local yarn_id=$(get_cache_id yarn)
  local pnpm_id=$(get_cache_id pnpm)

  local node_options="${NODE_OPTIONS:---max_old_space_size=2560}"
  cat >> "$dockerfile" <<EOF
ENV NPM_CONFIG_LOGLEVEL=error
ENV NODE_VERBOSE=false
ENV NODE_OPTIONS="${node_options}"
ENV NPM_CONFIG_AUDIT=false
ENV NPM_CONFIG_FUND=false
EOF

  local npm_request=""
  if [ -f "$build_dir/package.json" ]; then
    npm_request=$(jq -r 'if (.packageManager | type) == "string" then (if (.packageManager | startswith("npm@")) then (.packageManager | ltrimstr("npm@") | sub("\\+.*$"; "")) else "" end) elif (.engines.npm | type) == "string" then .engines.npm else "" end' "$build_dir/package.json" 2>/dev/null)
  fi
  if [ -n "$npm_request" ] && ! [[ "$npm_request" =~ ^[0-9A-Za-z.^~\<\>=|*\ -]+$ ]]; then
    warning "Ignoring npm version request '${npm_request}': not a version range"
    npm_request=""
  fi
  local npm_setup=""
  NODEJS_NPM_INSTALLED=""
  if [ -n "$npm_request" ] && { [ -f "$build_dir/package-lock.json" ] || { [ ! -f "$build_dir/yarn.lock" ] && [ ! -f "$build_dir/pnpm-lock.yaml" ]; }; }; then
    info "npm version requested: ${npm_request}"
    NODEJS_NPM_INSTALLED="true"
    npm_setup='npm_dir=$(mktemp -d) && npm pack "npm@__NPM_REQUEST__" --silent --pack-destination "$npm_dir" >/dev/null && mkdir -p /opt/npm /opt/npm-bin && tar -xzf "$npm_dir"/npm-*.tgz -C /opt/npm --strip-components=1 && rm -rf "$npm_dir" && ln -sf /opt/npm/bin/npm-cli.js /opt/npm-bin/npm && ln -sf /opt/npm/bin/npx-cli.js /opt/npm-bin/npx && export PATH="/opt/npm-bin:$PATH" && npm --version && '
    npm_setup="${npm_setup//__NPM_REQUEST__/$npm_request}"
  fi

  local install="if [ -f package-lock.json ]; then ${npm_setup}npm ci --include=dev; \\
    elif [ -f yarn.lock ]; then (command -v yarn || npm install -g yarn) && (yarn install --frozen-lockfile || yarn install); \\
    elif [ -f pnpm-lock.yaml ]; then (command -v pnpm || npm install -g pnpm) && (pnpm install --frozen-lockfile || pnpm install); \\
    else ${npm_setup}npm install --include=dev; fi"

  local build="$build_command"
  if [ -z "$build" ]; then
    build='if grep -q '"'"'"heroku-postbuild"'"'"' package.json 2>/dev/null; then npm run heroku-postbuild; \
    elif grep -q '"'"'"build"'"'"' package.json 2>/dev/null; then npm run build; fi'
  fi

  local prune='if [ -f package-lock.json ]; then npm prune --omit=dev --include=prod; \
       elif [ -f yarn.lock ]; then yarn install --production --frozen-lockfile --ignore-scripts; \
       elif [ -f pnpm-lock.yaml ]; then pnpm prune --prod; fi \
    && (rm -rf .git .github .gitignore test tests spec __tests__ coverage .nyc_output .cache 2>/dev/null || true)'

  local mounts=""
  local restore=""
  local save=""
  if [ -n "$s3_cache_bucket" ] && [ -n "$cache_key" ]; then
    cat >> "$dockerfile" <<'EOF'
# Restore package cache from S3 (if available)
COPY .package-cache/npm/ /tmp/s3-npm-cache/
COPY .package-cache/yarn/ /tmp/s3-yarn-cache/
COPY .package-cache/pnpm/ /tmp/s3-pnpm-cache/
EOF
    # Only use BuildKit cache mounts when USE_CACHE_MOUNTS is enabled (requires persistent storage)
    if [ "$USE_CACHE_MOUNTS" = "true" ]; then
      mounts="--mount=type=cache,id=${npm_id},target=/tmp/buildkit-npm,sharing=shared \\
    --mount=type=cache,id=${yarn_id},target=/tmp/buildkit-yarn,sharing=shared \\
    --mount=type=cache,id=${pnpm_id},target=/tmp/buildkit-pnpm,sharing=shared \\
    "
      restore='mkdir -p /root/.npm /root/.yarn /root/.pnpm-store \
    && (cp -rn /tmp/s3-npm-cache/* /tmp/buildkit-npm/ 2>/dev/null || true) \
    && (cp -rn /tmp/s3-yarn-cache/* /tmp/buildkit-yarn/ 2>/dev/null || true) \
    && (cp -rn /tmp/s3-pnpm-cache/* /tmp/buildkit-pnpm/ 2>/dev/null || true) \
    && (cp -r /tmp/buildkit-npm/* /root/.npm/ 2>/dev/null || true) \
    && (cp -r /tmp/buildkit-yarn/* /root/.yarn/ 2>/dev/null || true) \
    && (cp -r /tmp/buildkit-pnpm/* /root/.pnpm-store/ 2>/dev/null || true) \
    && '
      save=' \
    && (cp -r /root/.npm/* /tmp/buildkit-npm/ 2>/dev/null || true) \
    && (cp -r /root/.yarn/* /tmp/buildkit-yarn/ 2>/dev/null || true) \
    && (cp -r /root/.pnpm-store/* /tmp/buildkit-pnpm/ 2>/dev/null || true)'
    else
      restore='mkdir -p /root/.npm /root/.yarn /root/.pnpm-store \
    && (cp -rn /tmp/s3-npm-cache/* /root/.npm/ 2>/dev/null || true) \
    && (cp -rn /tmp/s3-yarn-cache/* /root/.yarn/ 2>/dev/null || true) \
    && (cp -rn /tmp/s3-pnpm-cache/* /root/.pnpm-store/ 2>/dev/null || true) \
    && '
    fi
  elif [ "$USE_CACHE_MOUNTS" = "true" ]; then
    mounts="--mount=type=cache,id=${npm_id},target=/root/.npm,sharing=shared \\
    --mount=type=cache,id=${yarn_id},target=/root/.yarn,sharing=shared \\
    --mount=type=cache,id=${pnpm_id},target=/root/.pnpm-store,sharing=shared \\
    "
  fi

  # Set NODE_ENV=production for build (frameworks use it for optimized output) and prune
  cat >> "$dockerfile" <<EOF
COPY . .
RUN ${mounts}${restore}${install} \\
    && export NODE_ENV=production \\
    && ${build} \\
    && ${prune}${save}
ENV NODE_ENV=production
EOF

  if [ -n "$s3_cache_bucket" ] && [ -n "$cache_key" ]; then
    cat >> "$dockerfile" <<'EOF'
# Save package cache for S3 upload
RUN mkdir -p /cache/npm /cache/yarn /cache/pnpm \
    && cp -r /root/.npm/* /cache/npm/ 2>/dev/null || true \
    && cp -r /root/.yarn/* /cache/yarn/ 2>/dev/null || true \
    && cp -r /root/.pnpm-store/* /cache/pnpm/ 2>/dev/null || true
EOF
  fi
}

# Generate Next.js standalone assembly step for builder stage
# Copies static assets and public dir into the standalone output
# Args: dockerfile_path
nodejs_generate_nextjs_standalone_assembly() {
  local dockerfile="$1"

  cat >> "$dockerfile" <<'EOF'

# Assemble Next.js standalone output
RUN cp -r .next/static .next/standalone/.next/static 2>/dev/null || true \
    && cp -r public .next/standalone/public 2>/dev/null || true
EOF
}

# Generate optimized runtime COPY for Next.js standalone
# Args: dockerfile_path, runtime_image, is_dhi, dhi_user
nodejs_generate_nextjs_standalone_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local is_dhi="$3"
  local dhi_user="$4"

  if [ "$is_dhi" = "true" ]; then
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage (Next.js standalone)
FROM ${runtime_image}

WORKDIR /app
COPY --from=builder --chown=${dhi_user}:${dhi_user} /build/.next/standalone /app
ENV HOSTNAME=::
DOCKERFILE_FOOTER
  else
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage (Next.js standalone)
FROM ${runtime_image}

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget

WORKDIR /app
COPY --from=builder --chown=1000:1000 /build/.next/standalone /app
ENV HOSTNAME=::
DOCKERFILE_FOOTER
  fi
}

# Generate runtime stage for Node.js
# Args: dockerfile_path
nodejs_generate_runtime() {
  local dockerfile="$1"

  if [ "$NODEJS_NPM_INSTALLED" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'
COPY --from=builder /opt/npm /opt/npm
COPY --from=builder /opt/npm-bin /opt/npm-bin
ENV PATH="/opt/npm-bin:${PATH}"
EOF
  fi

  cat >> "$dockerfile" <<'EOF'

# Node.js production environment
ENV NODE_ENV=production
ENV NPM_CONFIG_LOGLEVEL=error
EOF
}
