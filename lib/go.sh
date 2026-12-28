#!/bin/bash
# Go build support for lyngpacks

# Get Docker images for Go builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
go_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/golang:${version}-dev"
    RUNTIME_IMAGE="dhi.io/golang:${version}"
  else
    BUILD_IMAGE="golang:${version}"
    RUNTIME_IMAGE="debian:trixie-slim"
  fi
}

# Detect Go module name from go.mod
go_detect_module_name() {
  local build_dir="$1"

  if [ -f "$build_dir/go.mod" ]; then
    grep -E "^module " "$build_dir/go.mod" | head -1 | awk '{print $2}'
  fi
}

# Detect Go binary name from module
go_detect_binary_name() {
  local build_dir="$1"

  local module_name=$(go_detect_module_name "$build_dir")
  if [ -n "$module_name" ]; then
    basename "$module_name"
  else
    echo "app"
  fi
}

# Detect install package spec from go.mod or env
go_detect_packages() {
  local build_dir="$1"

  if [ -n "$GO_INSTALL_PACKAGE_SPEC" ]; then
    echo "$GO_INSTALL_PACKAGE_SPEC"
    return
  fi

  if [ -f "$build_dir/go.mod" ]; then
    grep -E "^//[[:space:]]*\+heroku[[:space:]]+install[[:space:]]+" "$build_dir/go.mod" | \
      sed -E 's/^\/\/[[:space:]]*\+heroku[[:space:]]+install[[:space:]]+//' | head -1
  fi
}

go_legacy_tool() {
  local build_dir="$1"

  [ -f "$build_dir/go.mod" ] && return 0
  if [ -f "$build_dir/Godeps/Godeps.json" ]; then
    echo "godep"
  elif [ -f "$build_dir/glide.yaml" ]; then
    echo "glide"
  fi
}

go_exec_name() {
  local path="$1" name
  name=$(basename "$path")
  if [[ "$name" =~ ^v([2-9]|[1-9][0-9]+)$ ]] && [ "$path" != "$name" ]; then
    name=$(basename "$(dirname "$path")")
  fi
  echo "$name"
}

go_main_dirs() {
  local build_dir="$1" file dir parent
  (
    cd "$build_dir" || exit 0
    find . \( -path './vendor' -o -name testdata -o -name '.?*' -o -name '_*' \) -prune -o \
      -type f -name '*.go' ! -name '*_test.go' -exec grep -lE '^package main([^A-Za-z0-9_]|$)' {} + 2>/dev/null | \
      while IFS= read -r file; do
        grep -qE '^//(go:build|[[:space:]]*\+build)[[:space:]]+ignore' "$file" && continue
        dir=$(dirname "$file")
        parent="$dir"
        while [ "$parent" != "." ] && [ ! -f "$parent/go.mod" ]; do
          parent=$(dirname "$parent")
        done
        [ "$parent" = "." ] && echo "$dir"
      done | LC_ALL=C sort -u
  )
}

go_root_binary() {
  local build_dir="$1" name
  name=$(go_detect_binary_name "$build_dir")
  if [ -d "$build_dir/$name" ]; then
    name="$name/$(go_exec_name "$(go_detect_module_name "$build_dir")")"
  fi
  echo "$name"
}

go_binaries() {
  local build_dir="$1" module packages dirs dir spec root
  local -a specs
  module=$(go_detect_module_name "$build_dir")
  packages=$(go_detect_packages "$build_dir")
  root="./$(go_root_binary "$build_dir")"
  dirs=$(go_main_dirs "$build_dir")
  read -r -a specs <<< "${packages:-./...}"
  for spec in "${specs[@]}"; do
    spec="${spec#"$module"}"
    spec="${spec#/}"
    spec="./${spec#./}"
    [ "$spec" = "./." ] && spec="./"
    while IFS= read -r dir; do
      case "$dir" in
        "") continue ;;
        .) dir="./" ;;
      esac
      if [ "${spec%/}" != "${dir%/}" ]; then
        [[ "$spec" == *... ]] && [[ "$dir/" == "${spec%...}"* ]] || continue
      fi
      if [ "$dir" != "./" ]; then
        echo "./bin/$(go_exec_name "$module/${dir#./}")"
      elif [ -z "$packages" ] || [ "$packages" = "." ]; then
        echo "$root"
      else
        echo "./bin/$(go_exec_name "$module")"
      fi
    done <<< "$dirs"
  done
}

go_default_command() {
  local build_dir="$1" binaries first
  if [ -n "$BUILD_COMMAND" ]; then
    echo "./app"
    return
  fi
  binaries=$(go_binaries "$build_dir")
  first=$(echo "$binaries" | head -1)
  if [[ "$first" == ./bin/* ]] && echo "$binaries" | grep -qx './bin/web'; then
    first="./bin/web"
  fi
  echo "${first:-./app}"
}

go_command_path() {
  local build_dir="$1" name="$2" binaries
  binaries=$(go_binaries "$build_dir")
  if [ -z "$BUILD_COMMAND" ] && ! echo "$binaries" | grep -qxF "./$name" && echo "$binaries" | grep -qxF "./bin/$name"; then
    echo "./bin/$name"
  else
    echo "./$name"
  fi
}

go_needs_cgo() {
  grep -qE '(github\.com/mattn/go-sqlite3|github\.com/confluentinc/confluent-kafka-go(/v2)?|github\.com/marcboeker/go-duckdb(/v2)?|github\.com/duckdb/duckdb-go(/v2)?)[[:space:]]+v' "$1/go.mod" 2>/dev/null
}

go_toolchain_setting() {
  local value="$GOTOOLCHAIN"
  if [ -z "$value" ] && [ -n "$BUILD_VARS" ]; then
    value=$(echo "$BUILD_VARS" | jq -r '.GOTOOLCHAIN // .BUILD_VAR_GOTOOLCHAIN // empty' 2>/dev/null)
  fi
  [[ "$value" =~ ^[A-Za-z0-9.+_-]+$ ]] || value="auto"
  echo "$value"
}

go_build_script() {
  local build_dir="$1" packages="$2" ldflags="$3"
  local build="go build -ldflags=\"${ldflags}\" ${GO_BUILD_FLAGS}"
  local list="go list -find ${GO_BUILD_FLAGS} -f '{{if eq .Name \"main\"}}{{.ImportPath}}{{end}}'"
  local root exec_name root_build others all
  root=$(go_root_binary "$build_dir")
  exec_name=$(go_exec_name "$(go_detect_module_name "$build_dir")")
  root_build="${build} -o /build/$(go_detect_binary_name "$build_dir") . \\
      && { mkdir -p bin; [ -e bin/${exec_name} ] || ln -s ../${root} bin/${exec_name}; true; }"

  if [ "$packages" = "." ]; then
    echo "$root_build"
    return
  fi
  if [ -n "$packages" ]; then
    echo "mkdir -p /build/bin \\
    && ${build} -o /build/bin/ ${packages}"
    return
  fi

  others="for pkg in \$(${list} ./... | grep -vxF \"\$(go list -find .)\"); do \\
           if ${build} -o /tmp/go-bin/ \"\$pkg\"; then \\
             for file in /tmp/go-bin/*; do [ -e \"bin/\${file##*/}\" ] || mv \"\$file\" bin/; done; \\
           else echo \"WARNING: skipped \$pkg, it does not build\"; fi; \\
           rm -rf /tmp/go-bin; \\
         done"
  all="mkdir -p /build/bin && ${build} -o /build/bin/ \$(${list} ./...)"
  echo "if [ \"\$(go list -find ${GO_BUILD_FLAGS} -f '{{.Name}}' . 2>/dev/null)\" = main ]; then \\
         ${root_build} \\
      && { ${others}; true; }; \\
       else ${all}; fi"
}

# Generate builder stage for Go
# Args: dockerfile_path, build_dir, build_command
go_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache IDs for BuildKit PVC cache
  local go_id=$(get_cache_id go)
  local gobuild_id=$(get_cache_id gobuild)

  # Detect packages
  local packages=$(go_detect_packages "$build_dir")
  [ -n "$packages" ] && info "Building Go packages: $packages"

  # Build ldflags for linker symbols
  local ldflags="-s -w"
  if [ -n "$GO_LINKER_SYMBOL" ] && [ -n "$GO_LINKER_VALUE" ]; then
    ldflags="${ldflags} -X ${GO_LINKER_SYMBOL}=${GO_LINKER_VALUE}"
  fi

  # Check for build hooks
  local pre_compile=""
  local post_compile=""
  if [ -f "$build_dir/bin/go-pre-compile" ]; then
    pre_compile="chmod +x bin/go-pre-compile && ./bin/go-pre-compile && "
    info "Found bin/go-pre-compile hook"
  fi
  if [ -f "$build_dir/bin/go-post-compile" ]; then
    post_compile=" && chmod +x bin/go-post-compile && ./bin/go-post-compile"
    info "Found bin/go-post-compile hook"
  fi

  local manifest_first=true
  if [ -f "$build_dir/vendor/modules.txt" ] || [ -f "$build_dir/go.work" ] || \
    grep -qE '=>[[:space:]]*(\.\.?(/|[[:space:]]*$)|/)' "$build_dir/go.mod" 2>/dev/null; then
    manifest_first=false
  fi

  local cgo=0
  if go_needs_cgo "$build_dir"; then
    cgo=1
    info "Enabling cgo, a dependency in go.mod needs it"
  fi

  # Go build environment
  cat >> "$dockerfile" <<EOF
# Go build environment
ARG CGO_ENABLED=${cgo}
ENV CGO_ENABLED=\$CGO_ENABLED
ENV GOOS=linux
ENV GOTOOLCHAIN=$(go_toolchain_setting)
EOF

  if [ "$manifest_first" = "true" ]; then
    # Copy go.mod and go.sum first for layer caching
    cat >> "$dockerfile" <<'EOF'

# Copy go.mod and go.sum for layer caching (dependencies cached if unchanged)
COPY go.mod go.sum* ./
EOF
  fi

  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    # BuildKit cache mount for Go modules
    if [ "$manifest_first" = "true" ]; then
      cat >> "$dockerfile" <<EOF

# Download dependencies (cached if go.mod/go.sum unchanged)
RUN --mount=type=cache,id=${go_id},target=/go/pkg/mod,sharing=shared \\
    go mod download
EOF
    fi
    cat >> "$dockerfile" <<'EOF'

# Copy rest of source code
COPY . .
EOF
    if [ -n "$build_command" ]; then
      cat >> "$dockerfile" <<EOF

RUN --mount=type=cache,id=${go_id},target=/go/pkg/mod,sharing=shared \\
    --mount=type=cache,id=${gobuild_id},target=/root/.cache/go-build,sharing=shared \\
    ${pre_compile}${build_command}${post_compile} \\
    && (rm -rf .git .github .gitignore *.go go.mod go.sum vendor/ 2>/dev/null || true)
EOF
    else
      cat >> "$dockerfile" <<EOF

# Build binaries and cleanup source files
RUN --mount=type=cache,id=${go_id},target=/go/pkg/mod,sharing=shared \\
    --mount=type=cache,id=${gobuild_id},target=/root/.cache/go-build,sharing=shared \\
    ${pre_compile}$(go_build_script "$build_dir" "$packages" "$ldflags")${post_compile} \\
    && (rm -rf .git .github .gitignore *.go go.mod go.sum vendor/ 2>/dev/null || true)
EOF
    fi
  else
    # No cache mounts
    if [ "$manifest_first" = "true" ]; then
      cat >> "$dockerfile" <<'EOF'

# Download dependencies
RUN go mod download
EOF
    fi
    cat >> "$dockerfile" <<'EOF'

# Copy rest of source code
COPY . .
EOF
    if [ -n "$build_command" ]; then
      cat >> "$dockerfile" <<EOF

RUN ${pre_compile}${build_command}${post_compile} \\
    && (rm -rf .git .github .gitignore *.go go.mod go.sum vendor/ 2>/dev/null || true)
EOF
    else
      cat >> "$dockerfile" <<EOF

# Build binaries and cleanup source files
RUN ${pre_compile}$(go_build_script "$build_dir" "$packages" "$ldflags")${post_compile} \\
    && (rm -rf .git .github .gitignore *.go go.mod go.sum vendor/ 2>/dev/null || true)
EOF
    fi
  fi
}

# Generate runtime stage base for Go
# Args: dockerfile_path, runtime_image
go_generate_runtime_base() {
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

# Copy binary from builder (source files already removed)
COPY --from=builder --chown=1000:1000 /build /app
DOCKERFILE_FOOTER
}

# Generate runtime stage environment for Go
# Args: dockerfile_path, is_dhi_image, dhi_user
go_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  # Check for Go toolchain copy request
  if [ "$GO_INSTALL_TOOLS_IN_IMAGE" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Copy Go toolchain from builder (GO_INSTALL_TOOLS_IN_IMAGE=true)
COPY --from=builder /usr/local/go /usr/local/go
ENV PATH="/usr/local/go/bin:$PATH"
ENV GOROOT=/usr/local/go
EOF
    info "Including Go toolchain in runtime image"
  fi

  # Check for GOPATH setup request
  if [ "$GO_SETUP_GOPATH_IN_IMAGE" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Set up GOPATH (GO_SETUP_GOPATH_IN_IMAGE=true)
ENV GOPATH=/app/go
ENV PATH="$GOPATH/bin:$PATH"
RUN mkdir -p /app/go/bin /app/go/src /app/go/pkg
EOF
    info "Setting up GOPATH in runtime image"
  fi

  # Go production environment
  cat >> "$dockerfile" <<'EOF'

# Go production environment (static binary)
ENV GOTRACEBACK=single
EOF
}
