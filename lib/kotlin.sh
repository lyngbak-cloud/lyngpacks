#!/bin/bash
# Kotlin (Gradle) build support for lyngpacks

# Get Docker images for Kotlin builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
kotlin_get_images() {
  local use_dhi="$1"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/eclipse-temurin:21-jdk-dev"
    RUNTIME_IMAGE="dhi.io/eclipse-temurin:21"
  else
    BUILD_IMAGE="gradle:jdk21"
    RUNTIME_IMAGE="eclipse-temurin:21-jre"
  fi
}

kotlin_included_builds() {
  local build_dir="$1"
  local d
  echo "buildSrc"
  for d in $(grep -hoE "includeBuild[[:space:]]*\(?[[:space:]]*[\"'][^\"']+[\"']" "$build_dir"/settings.gradle "$build_dir"/settings.gradle.kts 2>/dev/null \
      | sed -E "s/.*[\"']([^\"']+)[\"']$/\1/; s|^\./||; s|/+$||"); do
    case "$d" in
      ""|.|/*|..|../*|*/..|*/../*) continue ;;
    esac
    echo "$d"
  done
}

kotlin_build_files() {
  local build_dir="$1"
  local d
  (
    cd "$build_dir" || exit 0
    find . -type d \( -name build -o -name .gradle -o -name .git -o -name node_modules \) -prune -o -type f \
      \( -name '*.gradle' -o -name '*.gradle.kts' -o -name gradle.properties -o -name '*.lockfile' -o -path './gradle/*.versions.toml' \) -print
    kotlin_included_builds . | while read -r d; do
      [ -d "$d" ] && find "./$d" -type d \( -name build -o -name .gradle \) -prune -o -type f -print
    done
  ) | sed 's|^\./||' | grep -v '[][*?"\\]' | LC_ALL=C sort -u
}

kotlin_has_stage_task() {
  local build_dir="$1"
  local f
  while read -r f; do
    case "$f" in
      *.gradle|*.gradle.kts|*.kt|*.groovy|*.java) ;;
      *) continue ;;
    esac
    if grep -qsE "(^|[^[:alnum:]_.])task[[:space:]]*\(?[[:space:]]*[\"']?stage[\"']?[[:space:]]*([({,)]|$)|\.(register|create|maybeCreate)[[:space:]]*(<[^>]*>)?[[:space:]]*\([[:space:]]*[\"']stage[\"']|val[[:space:]]+stage[[:space:]]+by[[:space:]]+tasks" "$build_dir/$f"; then
      return 0
    fi
  done < <(kotlin_build_files "$build_dir")
  return 1
}

# Generate builder stage for Kotlin (Gradle)
# Args: dockerfile_path, build_dir, build_command, is_dhi
kotlin_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"
  local is_dhi="$4"

  # Get per-app cache ID for BuildKit PVC cache
  local gradle_id=$(get_cache_id gradle)

  # Detect if gradlew exists (use wrapper for correct Gradle version)
  local gradle_cmd="gradle"
  if [ -f "$build_dir/gradlew" ]; then
    gradle_cmd="./gradlew"
    info "Using Gradle Wrapper (gradlew)"
  fi

  local mounts=""
  local build_cache=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    mounts="--mount=type=cache,id=${gradle_id},target=/root/.gradle/caches,sharing=shared \\
    --mount=type=cache,id=${gradle_id}-wrapper,target=/root/.gradle/wrapper,sharing=shared \\
    "
    build_cache=" --build-cache"
  fi

  if [ -z "$build_command" ]; then
    if [ -n "$GRADLE_TASK" ]; then
      build_command="${gradle_cmd} ${GRADLE_TASK} --no-daemon${build_cache}"
    elif kotlin_has_stage_task "$build_dir"; then
      build_command="${gradle_cmd} stage --no-daemon${build_cache}"
    else
      build_command="${gradle_cmd} build -x check --no-daemon${build_cache}"
    fi
  fi

  local cleanup="rm -rf .git .github .gitignore src/ gradle/ gradlew* build.gradle* settings.gradle* gradle.properties"
  local d
  while read -r d; do
    cleanup="$cleanup $d"
  done < <(kotlin_included_builds "$build_dir")

  # Kotlin build environment
  cat >> "$dockerfile" <<'EOF'
# Kotlin build environment
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8"
EOF

  if [ -f "$build_dir/gradlew" ] && [ -d "$build_dir/gradle/wrapper" ]; then
    cat >> "$dockerfile" <<EOF

COPY gradlew ./
COPY gradle/wrapper/ gradle/wrapper/
RUN ${mounts}./gradlew --version --no-daemon
EOF
  fi

  local files
  files=$(kotlin_build_files "$build_dir" | sed -E 's/(.)$/[\1]/; s/^/"/; s/$/",/' | tr '\n' ' ')
  if [ -n "$files" ]; then
    cat >> "$dockerfile" <<EOF

COPY --parents [${files}"./"]
RUN ${mounts}printf '%s\n' 'allprojects { p -> p.tasks.register("lyngpacksResolveDependencies") { t -> def cs = p.configurations; t.doLast { cs.findAll { it.canBeResolved && !it.name.toLowerCase().contains("test") && (it.name.toLowerCase().contains("classpath") || it.name.endsWith("Processor")) }.each { c -> try { c.incoming.artifactView { lenient(true) }.files.files } catch (ignored) {} } } } }' > /tmp/lyngpacks-deps.gradle \\
    && (${gradle_cmd} lyngpacksResolveDependencies --init-script /tmp/lyngpacks-deps.gradle --no-daemon -q || echo "Gradle dependency prefetch failed, resolving during the build")
EOF
  fi

  cat >> "$dockerfile" <<EOF

COPY . .

RUN ${mounts}${build_command} \\
    && (${cleanup} 2>/dev/null; find . \\( -name .gradle -o -name .kotlin -o -path '*/build/kotlin' -o -path '*/build/tmp' \\) -prune -exec rm -rf {} + 2>/dev/null; true)
EOF

  # For DHI: copy jar to known location (distroless can't expand globs)
  if [ "$is_dhi" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Copy jar to known location for DHI (distroless has no shell to expand globs)
RUN JAR=$(find build/libs -maxdepth 1 -name "*.jar" \
    ! -name "*-sources.jar" ! -name "*-javadoc.jar" ! -name "*-tests.jar" \
    ! -name "*-plain.jar" ! -name "original-*.jar" 2>/dev/null | head -1) && \
    if [ -n "$JAR" ]; then cp "$JAR" app.jar; fi
EOF
  fi
}

# Generate runtime stage base for Kotlin
# Args: dockerfile_path, runtime_image
kotlin_generate_runtime_base() {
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

# Generate runtime stage environment for Kotlin
# Args: dockerfile_path, is_dhi_image, dhi_user
kotlin_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  cat >> "$dockerfile" <<'EOF'

# Kotlin/JVM production environment
ENV JAVA_OPTS="-Dfile.encoding=UTF-8"
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=60.0"
EOF
}
