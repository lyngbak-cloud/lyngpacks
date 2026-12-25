#!/bin/bash
# Rust build support for lyngpacks

# Get Docker images for Rust builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
rust_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/rust:${version}-dev"
    RUNTIME_IMAGE="dhi.io/rust:${version}"
  else
    BUILD_IMAGE="rust:${version}"
    RUNTIME_IMAGE="debian:bookworm-slim"
  fi
}

# Detect binary name from Cargo.toml
rust_detect_binary_name() {
  local build_dir="$1"

  if [ -f "$build_dir/Cargo.toml" ]; then
    # Check for [[bin]] section first
    local bin_name=$(grep -A5 '^\[\[bin\]\]' "$build_dir/Cargo.toml" | grep -E '^name\s*=' | head -1 | sed 's/.*"\(.*\)".*/\1/')
    if [ -n "$bin_name" ]; then
      echo "$bin_name"
      return
    fi
    # Fall back to package name
    grep -E '^name\s*=' "$build_dir/Cargo.toml" | head -1 | sed 's/.*"\(.*\)".*/\1/'
  else
    echo "app"
  fi
}

# Generate builder stage for Rust
# Args: dockerfile_path, build_dir, build_command
rust_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache IDs for BuildKit PVC cache
  local cargo_id=$(get_cache_id cargo)
  local cargogit_id=$(get_cache_id cargogit)
  local rustbuild_id=$(get_cache_id rustbuild)

  # Detect binary name
  local binary_name=$(rust_detect_binary_name "$build_dir")
  info "Detected Rust binary: $binary_name"

  # Rust build environment
  cat >> "$dockerfile" <<'EOF'
# Rust build environment
ENV CARGO_HOME=/usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup
EOF

  local toolchain_files=""
  local f
  for f in rust-toolchain rust-toolchain.toml; do
    [ -f "$build_dir/$f" ] && toolchain_files="$toolchain_files $f"
  done
  if [ -n "$toolchain_files" ]; then
    cat >> "$dockerfile" <<EOF

COPY${toolchain_files} ./
RUN cargo --version
EOF
  fi

  local mounts=""
  local clean_target=" target"
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    mounts="--mount=type=cache,id=${cargo_id},target=/usr/local/cargo/registry,sharing=shared \\
    --mount=type=cache,id=${cargogit_id},target=/usr/local/cargo/git,sharing=shared \\
    --mount=type=cache,id=${rustbuild_id},target=/build/target,sharing=shared \\
    find . -path ./target -prune -o -type f -exec touch {} + \\
    && "
    clean_target=""
  fi

  local build_step
  local build_comment="# Build release binary"
  if [ -n "$build_command" ]; then
    build_comment="# Build with custom command"
    build_step="${build_command} \\
    && { cp target/release/${binary_name} /build/app 2>/dev/null || cp target/release/* /build/ 2>/dev/null || true; }"
  else
    build_step="cargo build --release \\
    && cp target/release/${binary_name} /build/app"
  fi

  cat >> "$dockerfile" <<EOF

# Copy source code
COPY . .

${build_comment}
RUN ${mounts}${build_step} \\
    && for dir in static public assets templates dist build; do \\
         if [ -d "\$dir" ]; then cp -r "\$dir" /build/; fi; \\
       done \\
    && (rm -rf src${clean_target} Cargo.toml Cargo.lock .git .github 2>/dev/null || true)
EOF
}

# Generate runtime stage base for Rust
# Args: dockerfile_path, runtime_image
rust_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"

  cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage
FROM ${runtime_image}

# Install ca-certificates for HTTPS calls
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \\
    && rm -rf /var/lib/apt/lists/*

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget

WORKDIR /app

# Copy binary from builder
COPY --from=builder --chown=1000:1000 /build /app
DOCKERFILE_FOOTER
}

# Generate runtime stage environment for Rust
# Args: dockerfile_path, is_dhi_image, dhi_user
rust_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  cat >> "$dockerfile" <<'EOF'

# Rust production environment
ENV RUST_BACKTRACE=1
ENV RUST_LOG=info
EOF
}
