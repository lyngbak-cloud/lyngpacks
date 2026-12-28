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

nodejs_declared_version() {
  local build_dir="$1" pm="$2" request
  request=$(jq -r --arg pm "$pm" 'if (.packageManager | type) == "string" and (.packageManager | startswith($pm + "@")) then (.packageManager | ltrimstr($pm + "@") | sub("\\+.*$"; "")) elif (.engines[$pm]? | type) == "string" then .engines[$pm] else "" end' "$build_dir/package.json" 2>/dev/null)
  if [ -n "$request" ] && ! [[ "$request" =~ ^[0-9A-Za-z.^~\<\>=|*\ -]+$ ]]; then
    warning "Ignoring $pm version request '${request}': not a version range" >&2
    request=""
  fi
  echo "$request"
}

nodejs_resolve_package_manager() {
  local build_dir="$1" request major
  NODEJS_PM_PACKAGE=""
  NODEJS_YARN_BERRY="false"
  NODEJS_YARN_PNP="false"

  if [ -f "$build_dir/pnpm-lock.yaml" ]; then
    request=$(nodejs_declared_version "$build_dir" pnpm)
    NODEJS_PM_PACKAGE="pnpm${request:+@$request}"
  elif [ -f "$build_dir/yarn.lock" ]; then
    request=$(nodejs_declared_version "$build_dir" yarn)
    major=$(echo "$request" | sed -nE 's/^[^0-9]*([0-9]+).*/\1/p')
    if grep -qE '^yarnPath:' "$build_dir/.yarnrc.yml" 2>/dev/null; then
      NODEJS_YARN_BERRY="true"
      NODEJS_PM_PACKAGE="yarn@1.22.x"
    elif [ "${major:-1}" -ge 2 ]; then
      NODEJS_YARN_BERRY="true"
      NODEJS_PM_PACKAGE="@yarnpkg/cli-dist@$request"
    else
      NODEJS_PM_PACKAGE="yarn@${request:-1.22.x}"
    fi
    if [ "$NODEJS_YARN_BERRY" = "true" ] && ! grep -qE "^nodeLinker:[[:space:]]*[\"']?node-modules" "$build_dir/.yarnrc.yml" 2>/dev/null; then
      NODEJS_YARN_PNP="true"
    fi
  fi
}

nodejs_generate_package_manager() {
  local dockerfile="$1"
  [ -n "$NODEJS_PM_PACKAGE" ] || return 0
  cat >> "$dockerfile" <<EOF
RUN npm install -g --prefix /opt/npm "${NODEJS_PM_PACKAGE}" && mkdir -p /opt/npm-bin && ln -sf /opt/npm/bin/* /opt/npm-bin/
ENV PATH="/opt/npm-bin:\${PATH}"
EOF
  if [ "$NODEJS_YARN_PNP" = "true" ]; then
    echo 'ENV YARN_ENABLE_GLOBAL_CACHE=false' >> "$dockerfile"
  fi
}

nodejs_yarn_install() {
  if [ "$NODEJS_YARN_BERRY" = "true" ]; then
    echo "yarn install --immutable"
  else
    echo "yarn install --frozen-lockfile --production=false --ignore-engines"
  fi
}

nodejs_yarn_prune() {
  local build_dir="$1"
  if [ "$NODEJS_YARN_BERRY" != "true" ]; then
    echo "yarn install --production --frozen-lockfile --ignore-scripts --ignore-engines"
  elif nodejs_has_install_scripts "$build_dir" || jq -e '.workspaces != null' "$build_dir/package.json" >/dev/null 2>&1; then
    echo "true"
  else
    echo "if yarn workspaces focus --help >/dev/null 2>&1; then yarn workspaces focus --all --production; fi"
  fi
}

nodejs_has_install_scripts() {
  jq -e '(.scripts // {}) | keys | any(IN("preinstall", "install", "postinstall", "prepare"))' "$1/package.json" >/dev/null 2>&1
}

nodejs_install_needs_source() {
  local build_dir="$1"
  [ "$NODEJS_YARN_BERRY" = "true" ] && return 0
  [ -f "$build_dir/pnpm-workspace.yaml" ] || [ -f "$build_dir/.pnpmfile.cjs" ] && return 0
  nodejs_has_install_scripts "$build_dir" && return 0
  jq -e '
    .workspaces != null
    or .pnpm.patchedDependencies != null
    or .scripts["heroku-prebuild"] != null
    or ([.dependencies, .devDependencies, .optionalDependencies] | map(select(type == "object") | to_entries[] | .value | strings | test("^(file|link):")) | any)
  ' "$build_dir/package.json" >/dev/null 2>&1
}

# Generate builder stage for Node.js
# Args: dockerfile_path, build_dir, build_command
nodejs_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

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
  NODEJS_NPM_INSTALLED=""
  if [ -n "$npm_request" ] && { [ -f "$build_dir/package-lock.json" ] || { [ ! -f "$build_dir/yarn.lock" ] && [ ! -f "$build_dir/pnpm-lock.yaml" ]; }; }; then
    info "npm version requested: ${npm_request}"
    NODEJS_NPM_INSTALLED="true"
    local npm_step='RUN npm_dir=$(mktemp -d) && npm pack "npm@__NPM_REQUEST__" --silent --pack-destination "$npm_dir" >/dev/null && mkdir -p /opt/npm /opt/npm-bin && tar -xzf "$npm_dir"/npm-*.tgz -C /opt/npm --strip-components=1 && rm -rf "$npm_dir" && ln -sf /opt/npm/bin/npm-cli.js /opt/npm-bin/npm && ln -sf /opt/npm/bin/npx-cli.js /opt/npm-bin/npx && /opt/npm-bin/npm --version'
    npm_step="${npm_step//__NPM_REQUEST__/$npm_request}"
    printf '%s\nENV PATH="/opt/npm-bin:${PATH}"\n' "$npm_step" >> "$dockerfile"
  fi

  nodejs_resolve_package_manager "$build_dir"
  if [ -n "$NODEJS_PM_PACKAGE" ]; then
    NODEJS_NPM_INSTALLED="true"
    nodejs_generate_package_manager "$dockerfile"
  fi

  local yarn_install=$(nodejs_yarn_install)
  if [ "$NODEJS_YARN_BERRY" != "true" ]; then
    yarn_install="(${yarn_install} || yarn install --production=false --ignore-engines)"
  fi
  local script_runner="npm run"
  [ "$NODEJS_YARN_BERRY" = "true" ] && script_runner="yarn run"

  local install="if grep -q '\"heroku-prebuild\"' package.json 2>/dev/null; then npm run heroku-prebuild; fi \\
    && if [ -f package-lock.json ]; then npm ci --include=dev; \\
    elif [ -f yarn.lock ]; then ${yarn_install}; \\
    elif [ -f pnpm-lock.yaml ]; then (pnpm install --frozen-lockfile --prod=false || pnpm install --prod=false); \\
    else npm install --include=dev; fi"

  local build="$build_command"
  if [ -z "$build" ]; then
    build="if grep -q '\"heroku-postbuild\"' package.json 2>/dev/null; then ${script_runner} heroku-postbuild; \\
    elif grep -q '\"build\"' package.json 2>/dev/null; then ${script_runner} build; fi"
  fi

  local prune="if [ -f package-lock.json ]; then npm prune --omit=dev --include=prod; \\
       elif [ -f yarn.lock ]; then $(nodejs_yarn_prune "$build_dir"); \\
       elif [ -f pnpm-lock.yaml ]; then (pnpm prune --prod --ignore-scripts || pnpm prune --prod); fi \\
    && if grep -q '\"heroku-cleanup\"' package.json 2>/dev/null; then ${script_runner} heroku-cleanup; fi \\
    && (rm -rf .git .github .gitignore test tests spec __tests__ coverage .nyc_output .cache 2>/dev/null || true)"

  local mounts=""
  local restore=""
  local save=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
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
    if [ "$NODEJS_NPM_COPIED" != "true" ]; then
      printf '%s\n' "COPY --from=builder /opt/npm /opt/npm" "COPY --from=builder /opt/npm-bin /opt/npm-bin" >> "$dockerfile"
    fi
    echo 'ENV PATH="/opt/npm-bin:${PATH}"' >> "$dockerfile"
  fi
  if [[ "$NODEJS_PM_PACKAGE" == pnpm* ]]; then
    echo 'ENV pnpm_config_verify_deps_before_run=warn' >> "$dockerfile"
  fi

  cat >> "$dockerfile" <<'EOF'

# Node.js production environment
ENV NODE_ENV=production
ENV NPM_CONFIG_LOGLEVEL=error
EOF
}
