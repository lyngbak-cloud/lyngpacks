#!/bin/bash
# Clojure (Leiningen) build support for lyngpacks

# Get Docker images for Clojure builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
clojure_get_images() {
  local version="$1"
  local use_dhi="$2"
  local build_dir="$3"

  # DHI not available for Clojure
  if [ "$use_dhi" = "true" ]; then
    warning "DHI images not available for Clojure, using official images"
  fi

  # Detect Java major version from system.properties
  local java_major="25"
  if [ -f "$build_dir/system.properties" ]; then
    local detected_java=$(grep -E "^java.runtime.version" "$build_dir/system.properties" | cut -d'=' -f2 | tr -d '[:space:]')
    if [ -n "$detected_java" ]; then
      java_major=$(echo "$detected_java" | cut -d'.' -f1)
    fi
  fi

  BUILD_IMAGE="clojure:temurin-${java_major}-lein"
  RUNTIME_IMAGE="eclipse-temurin:${java_major}-jre"

  # Export for runtime stage
  CLOJURE_JAVA_MAJOR="$java_major"
}

# Detect uberjar name from project.clj
clojure_detect_uberjar_name() {
  local build_dir="$1"

  if [ -f "$build_dir/project.clj" ]; then
    grep -E ':uberjar-name[[:space:]]+"' "$build_dir/project.clj" | \
      sed -E 's/.*:uberjar-name[[:space:]]+"([^"]+)".*/\1/' | head -1
  fi
}

clojure_needs_lein_at_runtime() {
  local build_dir="$1"

  case "$LEIN_INCLUDE_IN_SLUG" in
    true|yes|1) return 0 ;;
  esac
  if echo "$RUN_COMMAND" | grep -qE '(^|[[:space:];&|])lein([[:space:]]|$)'; then
    return 0
  fi
  [ -f "$build_dir/Procfile" ] && grep -qE '^[[:alnum:]_-]+:(.*[[:space:];&|])?lein([[:space:]]|$)' "$build_dir/Procfile"
}

# Generate builder stage for Clojure (Leiningen)
# Args: dockerfile_path, build_dir, build_command
clojure_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache IDs for BuildKit PVC cache
  local lein_id=$(get_cache_id lein)
  local m2_id=$(get_cache_id m2)

  # Detect uberjar name for build task
  local uberjar_name=$(clojure_detect_uberjar_name "$build_dir")
  if [ -n "$uberjar_name" ]; then
    info "Detected uberjar-name: $uberjar_name"
  fi

  local keep_lein=false
  if clojure_needs_lein_at_runtime "$build_dir"; then
    keep_lein=true
    info "Keeping Leiningen, dependencies and sources in the image"
  fi

  # Determine build task
  local build_task="uberjar"
  if [ -n "$LEIN_BUILD_TASK" ]; then
    build_task="$LEIN_BUILD_TASK"
  elif [ "$keep_lein" = "true" ] && [ -z "$uberjar_name" ]; then
    build_task="with-profile production compile :all"
  fi

  local deps_task="deps"
  case "$build_task" in
    uberjar) deps_task="with-profile +uberjar deps" ;;
    "with-profile production compile :all") deps_task="with-profile production deps" ;;
  esac

  local build_run="lein ${build_task}"
  if [ -z "$build_command" ] && [ -x "$build_dir/bin/build" ]; then
    build_command="bin/build"
  fi
  if [ -n "$build_command" ]; then
    build_run="${build_command}"
  fi

  local cleanup="(rm -rf .git .github .gitignore src/ test/ dev/ resources/public/js/compiled 2>/dev/null || true)"
  if [ "$keep_lein" = "true" ]; then
    cleanup="rm -rf .git .github .gitignore && mkdir -p /home/miget && cp -a /root/.m2 /home/miget/.m2"
  fi

  local mounts=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    # BuildKit cache mounts for Leiningen/Maven
    mounts="--mount=type=cache,id=${lein_id},target=/root/.lein,sharing=shared \\
    --mount=type=cache,id=${m2_id},target=/root/.m2,sharing=shared \\
    "
  fi

  # Clojure build environment
  cat >> "$dockerfile" <<'EOF'
# Clojure build environment
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8"
ENV LEIN_ROOT=1
EOF

  if [ "$build_run" = "bin/build" ] && grep -qE '(^|[^[:alnum:]_./-])(clj|clojure)([[:space:]]|$)' "$build_dir/bin/build"; then
    cat >> "$dockerfile" <<'EOF'
RUN curl -fsSL --retry 3 -o /tmp/clojure-install.sh https://download.clojure.org/install/linux-install-1.12.6.1673.sh \
    && bash /tmp/clojure-install.sh && rm /tmp/clojure-install.sh
EOF
  fi

  # Copy project.clj first for layer caching
  cat >> "$dockerfile" <<EOF

# Copy project.clj for layer caching (dependencies cached if project.clj unchanged)
COPY project.clj profiles.cl[j] ./

# Download dependencies using lein (cached if project.clj unchanged)
RUN ${mounts}lein ${deps_task}

# Copy rest of source code
COPY . .

# Build uberjar and cleanup source files
RUN ${mounts}${build_run} \\
    && ${cleanup}
EOF
}

# Generate runtime stage base for Clojure
# Args: dockerfile_path, runtime_image
clojure_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"

  cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage
FROM ${runtime_image}

# Create non-root user with home directory
RUN getent group 1000 >/dev/null 2>&1 || groupadd -g 1000 miget; \\
    getent passwd 1000 >/dev/null 2>&1 || useradd -u 1000 -g 1000 -m miget; \\
    mkdir -p /home/miget && chown 1000:1000 /home/miget

WORKDIR /app

# Copy application from builder (source files already removed)
COPY --from=builder --chown=1000:1000 /build /app
DOCKERFILE_FOOTER
}

# Generate runtime stage environment for Clojure
# Args: dockerfile_path, is_dhi_image, dhi_user, build_dir
clojure_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"
  local build_dir="$4"

  cat >> "$dockerfile" <<'EOF'

# Clojure/JVM production environment
ENV JAVA_OPTS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=80.0 -Dclojure.main.report=stderr"
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=60.0"
ENV LEIN_NO_DEV=yes
ENV RING_ENV=production
EOF

  if clojure_needs_lein_at_runtime "$build_dir"; then
    if [ "$is_dhi_image" = true ]; then
      warning "Leiningen cannot run on a DHI runtime image; use an uberjar process instead"
      return 0
    fi
    cat >> "$dockerfile" <<'EOF'
COPY --from=builder /usr/local/bin/lein /usr/local/bin/lein
COPY --from=builder /usr/share/java/ /usr/share/java/
COPY --from=builder --chown=1000:1000 /home/miget/.m2 /home/miget/.m2
ENV HOME=/home/miget
EOF
  fi
}
