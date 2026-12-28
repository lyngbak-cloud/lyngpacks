#!/bin/bash
# Scala (sbt) build support for lyngpacks

# Get Docker images for Scala builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
# Note: Scala uses sbtscala images for build (includes sbt), DHI for runtime
scala_get_images() {
  local version="$1"
  local use_dhi="$2"
  local build_dir="$3"

  # Detect Java major version from system.properties
  local java_major="25"
  if [ -f "$build_dir/system.properties" ]; then
    local detected_java=$(grep -E "^java.runtime.version" "$build_dir/system.properties" | cut -d'=' -f2 | tr -d '[:space:]')
    if [ -n "$detected_java" ]; then
      java_major=$(echo "$detected_java" | cut -d'.' -f1)
    fi
  fi

  # Map Java major version to sbtscala image tag
  local jdk_tag
  case "$java_major" in
    17|21|25) jdk_tag="$java_major" ;;
    8|11) jdk_tag="17" ;;
    *)  jdk_tag="25"; java_major="25" ;;
  esac

  # Detect sbt version from project/build.properties
  local sbt_version="1.13.2"
  if [ -f "$build_dir/project/build.properties" ]; then
    local detected_sbt=$(grep -E "^sbt.version" "$build_dir/project/build.properties" | cut -d'=' -f2 | tr -d '[:space:]')
    if [ -n "$detected_sbt" ]; then
      sbt_version="$detected_sbt"
    fi
  fi

  # Build: always sbtscala official image (includes sbt tools)
  BUILD_IMAGE="sbtscala/scala-sbt:eclipse-temurin-${jdk_tag}_${sbt_version%%.*}.x"

  # Runtime: DHI eclipse-temurin or official
  if [ "$use_dhi" = "true" ]; then
    RUNTIME_IMAGE="dhi.io/eclipse-temurin:${java_major}"
  else
    RUNTIME_IMAGE="eclipse-temurin:${java_major}-jre"
  fi

  # Export for runtime stage
  SCALA_JAVA_MAJOR="$java_major"
}

scala_supported_jdk() {
  case "$1" in
    8|11|17|21|25) echo "$1" ;;
    *)
      warning "Java $1 is not available for sbt builds. Using Java 25." >&2
      echo "25"
      ;;
  esac
}

# Detect sbt version from project
# Returns: sbt version or empty
scala_detect_sbt_version() {
  local build_dir="$1"

  if [ -f "$build_dir/project/build.properties" ]; then
    grep -E "^sbt.version" "$build_dir/project/build.properties" | cut -d'=' -f2 | tr -d '[:space:]'
  fi
}

# Detect if Play Framework app
scala_is_play_app() {
  local build_dir="$1"

  if [ -f "$build_dir/build.sbt" ] && grep -q "PlayScala\|PlayJava\|play.sbt.Play" "$build_dir/build.sbt"; then
    echo "true"
  else
    echo "false"
  fi
}

# Detect if sbt-native-packager is used
scala_uses_native_packager() {
  local build_dir="$1"

  if grep -qs "sbt-native-packager" "$build_dir"/project/*.sbt; then
    echo "true"
  else
    echo "false"
  fi
}

scala_uses_assembly() {
  local build_dir="$1"

  if grep -qs "sbt-assembly" "$build_dir"/project/*.sbt; then
    echo "true"
  else
    echo "false"
  fi
}

scala_sbt_opts() {
  local opts=""
  local opt
  for opt in ${SBT_OPTS:-}; do
    opt="${opt#-J}"
    opts="${opts:+$opts }${opt}"
  done
  if [ -z "$opts" ]; then
    opts="-Xmx2G -XX:MaxMetaspaceSize=512m"
  fi
  printf '%s' "$opts" | sed -e 's/[\\"$]/\\&/g'
}

scala_sbt_tasks() {
  local build_dir="$1"
  local is_play_app="$2"
  local uses_native_packager="$3"

  local tasks="${SBT_TASKS:-compile stage}"
  if [ "$tasks" = "compile stage" ] && [ "$is_play_app" != "true" ] && [ "$uses_native_packager" != "true" ] \
    && [ "$(scala_uses_assembly "$build_dir")" = "true" ]; then
    tasks="compile assembly"
  fi
  if [ -n "${SBT_PRE_TASKS:-}" ]; then
    tasks="${SBT_PRE_TASKS} ${tasks}"
  fi
  if [ "${SBT_CLEAN:-false}" = "true" ]; then
    tasks="clean ${tasks}"
  fi
  if [ -n "${SBT_PROJECT:-}" ]; then
    local prefixed=""
    local task
    for task in $tasks; do
      prefixed="${prefixed:+$prefixed }${SBT_PROJECT}/${task}"
    done
    tasks="$prefixed"
  fi
  echo "$tasks"
}

# Generate builder stage for Scala (sbt)
# Args: dockerfile_path, build_dir, build_command
scala_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Get per-app cache IDs for BuildKit PVC cache
  local sbt_id=$(get_cache_id sbt)
  local ivy_id=$(get_cache_id ivy)
  local coursier_id=$(get_cache_id coursier)

  # Detect sbt version
  local sbt_version=$(scala_detect_sbt_version "$build_dir")
  if [ -n "$sbt_version" ]; then
    info "Detected sbt version: $sbt_version"
    # Validate sbt version
    local sbt_major=$(echo "$sbt_version" | cut -d'.' -f1)
    local sbt_minor=$(echo "$sbt_version" | cut -d'.' -f2)
    if [ "$sbt_major" = "0" ] && [ "$sbt_minor" -lt "13" ]; then
      error "sbt version $sbt_version is not supported. Minimum supported version is 0.13.18"
      exit 1
    elif [ "$sbt_major" = "0" ] && [ "$sbt_minor" = "13" ]; then
      warning "sbt 0.13.x is deprecated. Please upgrade to sbt 1.x"
    elif [ "$sbt_major" = "2" ]; then
      warning "sbt 2.x detected - support is experimental"
    fi
  fi

  # Detect Play Framework and native-packager
  local is_play_app=$(scala_is_play_app "$build_dir")
  local uses_native_packager=$(scala_uses_native_packager "$build_dir")

  if [ "$is_play_app" = "true" ]; then
    info "Detected Play Framework application"
  fi
  if [ "$uses_native_packager" = "true" ]; then
    info "Detected sbt-native-packager plugin"
  fi

  # Scala/sbt build environment
  cat >> "$dockerfile" <<EOF
# Scala/sbt build environment
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8"
ENV SBT_OPTS="$(scala_sbt_opts)"
EOF

  local mounts=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    mounts="--mount=type=cache,id=${sbt_id},target=/root/.sbt,sharing=shared \\
    --mount=type=cache,id=${ivy_id},target=/root/.ivy2,sharing=shared \\
    --mount=type=cache,id=${coursier_id},target=/root/.cache/coursier,sharing=shared \\
    "
  fi

  local sbt_files=()
  local f
  for f in "$build_dir"/*.sbt; do
    [ -f "$f" ] && sbt_files+=("\"$(basename "$f")\"")
  done

  if [ ${#sbt_files[@]} -gt 0 ] || [ -d "$build_dir/project" ]; then
    echo "" >> "$dockerfile"
    echo "# Copy sbt build files for layer caching (dependencies cached if build files unchanged)" >> "$dockerfile"
    if [ ${#sbt_files[@]} -gt 0 ]; then
      echo "COPY [$(printf '%s,' "${sbt_files[@]}")\"./\"]" >> "$dockerfile"
    fi
    if [ -d "$build_dir/project" ]; then
      echo "COPY project/ project/" >> "$dockerfile"
    fi
    cat >> "$dockerfile" <<EOF

# Download dependencies using sbt (cached if build files unchanged)
RUN ${mounts}sbt update || true
EOF
  fi

  local build_step="$build_command"
  if [ -z "$build_step" ]; then
    build_step="sbt $(scala_sbt_tasks "$build_dir" "$is_play_app" "$uses_native_packager")"
  fi

  local cleanup="rm -rf .git .github .gitignore src/ project/ *.sbt 2>/dev/null || true"
  if [ -z "$build_command" ] && { [ "$is_play_app" = "true" ] || [ "$uses_native_packager" = "true" ]; } \
    && [ "${KEEP_SBT_CACHE:-false}" != "true" ]; then
    cleanup="rm -rf target/scala-* target/streams 2>/dev/null; find target/resolution-cache -mindepth 1 ! -name reports ! -name '*-compile.xml' -exec rm -rf {} + 2>/dev/null; ${cleanup}"
  fi

  cat >> "$dockerfile" <<EOF

# Copy rest of source code
COPY . .

# Build and cleanup source files
RUN ${mounts}${build_step} \\
    && (${cleanup})
EOF
}

# Generate runtime stage base for Scala
# Args: dockerfile_path, runtime_image, is_dhi_image, dhi_user
scala_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local is_dhi_image="$3"
  local dhi_user="${4:-nonroot}"

  if [ "$is_dhi_image" = "true" ]; then
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage (Docker Hardened Image - uses ${dhi_user} user)
FROM ${runtime_image}

WORKDIR /app

# Copy application from builder (source files already removed)
COPY --from=builder --chown=${dhi_user}:${dhi_user} /build /app
DOCKERFILE_FOOTER
  else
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
  fi
}

# Generate runtime stage environment for Scala
# Args: dockerfile_path, is_dhi_image, dhi_user
scala_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  cat >> "$dockerfile" <<'EOF'

# Scala/JVM production environment
ENV JAVA_OPTS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=80.0"
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8"
EOF
}
