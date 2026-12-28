#!/bin/bash
# Java (Maven/Gradle) build support for lyngpacks

# Get Docker images for Java builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
java_get_images() {
  local version="$1"
  local use_dhi="$2"
  local build_tool="$3"  # "maven" or "gradle"

  if [ "$use_dhi" = "true" ]; then
    # DHI uses eclipse-temurin JDK for build, distroless JRE for runtime
    # Note: Build tools (Maven/Gradle) must be installed separately
    BUILD_IMAGE="dhi.io/eclipse-temurin:${version}-jdk-dev"
    RUNTIME_IMAGE="dhi.io/eclipse-temurin:${version}"
  else
    if [ "$build_tool" = "gradle" ]; then
      BUILD_IMAGE="gradle:jdk${version}"
    else
      BUILD_IMAGE="maven:3-eclipse-temurin-${version}"
    fi
    RUNTIME_IMAGE="eclipse-temurin:${version}-jre"
  fi
}

# Detect build tool (Maven or Gradle)
# Returns: "maven" or "gradle"
java_detect_build_tool() {
  local build_dir="$1"

  if [ -f "$build_dir/pom.xml" ]; then
    echo "maven"
  elif [ -f "$build_dir/build.gradle" ] || [ -f "$build_dir/build.gradle.kts" ]; then
    echo "gradle"
  else
    echo "maven"  # default
  fi
}

java_maven_version() {
  local build_dir="$1"
  [ -f "$build_dir/system.properties" ] || return 0
  local v
  v=$(grep -E "^maven\.version" "$build_dir/system.properties" | head -1 | cut -d'=' -f2 | tr -d '[:space:]')
  if echo "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$'; then
    echo "$v"
  fi
}

# Generate builder stage for Java (Maven/Gradle)
# Args: dockerfile_path, build_dir, build_command, is_dhi
java_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"
  local is_dhi="$4"

  local build_tool
  build_tool=$(java_detect_build_tool "$build_dir")

  # Get per-app cache IDs for BuildKit PVC cache
  local maven_id=$(get_cache_id maven)
  local gradle_id=$(get_cache_id gradle)

  local maven_version=""
  local maven_wrapper=false
  if [ "$build_tool" = "maven" ]; then
    maven_version=$(java_maven_version "$build_dir")
    if [ -z "$maven_version" ] && [ -f "$build_dir/mvnw" ] && [ -f "$build_dir/.mvn/wrapper/maven-wrapper.properties" ]; then
      maven_wrapper=true
    fi
  fi

  # For DHI: install Maven or Gradle (eclipse-temurin JDK doesn't include build tools)
  if [ "$is_dhi" = "true" ]; then
    if [ "$build_tool" = "gradle" ]; then
      if [ ! -f "$build_dir/gradlew" ]; then
        cat >> "$dockerfile" <<'EOF'
# Install Gradle (DHI eclipse-temurin only has JDK, not build tools)
RUN apt-get update && apt-get install -y --no-install-recommends gradle \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
EOF
      fi
    elif [ -n "$maven_version" ]; then
      cat >> "$dockerfile" <<'EOF'
RUN apt-get update && apt-get install -y --no-install-recommends curl gzip \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
EOF
    elif [ "$maven_wrapper" = "false" ]; then
      cat >> "$dockerfile" <<'EOF'
# Install Maven (DHI eclipse-temurin only has JDK, not build tools)
RUN apt-get update && apt-get install -y --no-install-recommends maven \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
EOF
    fi
  fi

  # Java build environment
  cat >> "$dockerfile" <<'EOF'
# Java build environment
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8"
EOF

  if [ "$build_tool" = "maven" ]; then
    local mvn_cmd="mvn"
    local settings=""
    local mount=""
    if [ "$USE_CACHE_MOUNTS" = "true" ]; then
      mount="--mount=type=cache,id=${maven_id},target=/root/.m2/repository,sharing=shared \\
    "
    fi

    if [ -n "$maven_version" ]; then
      info "Using Maven ${maven_version} from system.properties"
      cat >> "$dockerfile" <<EOF

RUN mkdir -p /opt/maven \\
    && curl -fsSL "https://archive.apache.org/dist/maven/maven-${maven_version%%.*}/${maven_version}/binaries/apache-maven-${maven_version}-bin.tar.gz" \\
    | tar -xz -C /opt/maven --strip-components=1
ENV PATH="/opt/maven/bin:\${PATH}"
EOF
    elif [ "$maven_wrapper" = "true" ]; then
      mvn_cmd="./mvnw"
      info "Using Maven Wrapper (mvnw)"
      cat >> "$dockerfile" <<'EOF'

ENV MAVEN_CONFIG=
COPY --chmod=755 mvnw ./
COPY .mvn/wrapper/ .mvn/wrapper/
RUN ./mvnw -v -B
EOF
    fi

    cat >> "$dockerfile" <<'EOF'

# Copy pom.xml for layer caching (dependencies cached if pom.xml unchanged)
EOF
    [ -d "$build_dir/.mvn" ] && echo "COPY .mvn/ .mvn/" >> "$dockerfile"
    echo "COPY --parents --exclude=**/target --exclude=**/node_modules **/pom.xml ./" >> "$dockerfile"

    if [ -n "$MAVEN_SETTINGS_PATH" ]; then
      settings=" -s ${MAVEN_SETTINGS_PATH}"
      echo "COPY --parents [\"${MAVEN_SETTINGS_PATH#./}\", \"./\"]" >> "$dockerfile"
    elif [ -n "$MAVEN_SETTINGS_URL" ]; then
      settings=" -s /tmp/settings.xml"
      echo 'RUN curl -fsSL --retry 3 -o /tmp/settings.xml "$MAVEN_SETTINGS_URL"' >> "$dockerfile"
    fi

    cat >> "$dockerfile" <<EOF

# Download dependencies (cached if pom.xml unchanged)
RUN ${mount}${mvn_cmd}${settings} dependency:go-offline -B -DexcludeReactor=true || true

# Copy rest of source code
COPY . .

# Build and cleanup source files
RUN ${mount}${build_command:-${mvn_cmd}${settings} ${MAVEN_CUSTOM_GOALS:-package} ${MAVEN_CUSTOM_OPTS:--DskipTests} -B} \\
    && (rm -rf .git .github .gitignore src/ .mvn/ mvnw* pom.xml 2>/dev/null || true)
EOF
  else
    # Gradle: detect if gradlew exists (use wrapper for correct Gradle version)
    local gradle_cmd="gradle"
    local mount=""
    if [ "$USE_CACHE_MOUNTS" = "true" ]; then
      mount="--mount=type=cache,id=${gradle_id},target=/root/.gradle/caches,sharing=shared \\
    "
    fi

    if [ -f "$build_dir/gradlew" ]; then
      gradle_cmd="./gradlew"
      info "Using Gradle Wrapper (gradlew)"
      cat >> "$dockerfile" <<'EOF'

COPY --chmod=755 gradlew ./
COPY gradle/wrapper/ gradle/wrapper/
RUN ./gradlew --version --no-daemon
EOF
    fi

    if [ -z "$build_command" ]; then
      if [ -n "$GRADLE_TASK" ]; then
        build_command="${gradle_cmd} ${GRADLE_TASK} --no-daemon"
      elif kotlin_has_stage_task "$build_dir"; then
        build_command="${gradle_cmd} stage --no-daemon"
      fi
    fi

    cat >> "$dockerfile" <<'EOF'

# Copy Gradle build files for layer caching (dependencies cached if build files unchanged)
COPY --parents --exclude=**/build --exclude=**/.gradle --exclude=**/node_modules **/build.gradle* **/settings.gradle* **/gradle.propertie[s] ./
EOF
    [ -d "$build_dir/gradle" ] && echo "COPY gradle/ gradle/" >> "$dockerfile"
    [ -d "$build_dir/buildSrc" ] && echo "COPY buildSrc/ buildSrc/" >> "$dockerfile"
    [ -d "$build_dir/build-logic" ] && echo "COPY build-logic/ build-logic/" >> "$dockerfile"

    cat >> "$dockerfile" <<EOF
COPY <<'LPEOF' /tmp/lp-dependencies.gradle
allprojects {
    tasks.register("lpDependencies") {
        def resolvable = project.configurations.matching { it.canBeResolved }
        doLast {
            resolvable.each { c ->
                try {
                    c.files
                } catch (Exception ignored) {
                }
            }
        }
    }
}
LPEOF

# Download dependencies using gradle (cached if build files unchanged)
RUN ${mount}${gradle_cmd} --init-script /tmp/lp-dependencies.gradle lpDependencies --no-daemon -Dorg.gradle.configuration-cache=false || true

# Copy rest of source code
COPY . .

# Build and cleanup source files
RUN ${mount}${build_command:-${gradle_cmd} build -x test --no-daemon} \\
    && (rm -rf .git .github .gitignore .gradle src/ gradle/ gradlew* build.gradle* settings.gradle* gradle.properties 2>/dev/null || true)
EOF
  fi

  # For DHI: copy jar to known location (distroless can't expand globs)
  if [ "$is_dhi" = "true" ]; then
    cat >> "$dockerfile" <<'EOF'

# Copy jar to known location for DHI (distroless has no shell to expand globs)
RUN JAR=$(find target build/libs -maxdepth 1 -name "*.jar" \
    ! -name "*-sources.jar" ! -name "*-javadoc.jar" ! -name "*-tests.jar" \
    ! -name "*-plain.jar" ! -name "original-*.jar" 2>/dev/null | head -1) && \
    if [ -n "$JAR" ]; then cp "$JAR" app.jar; fi
EOF
  fi
}

# Generate runtime stage base for Java
# Args: dockerfile_path, runtime_image, is_dhi_image, dhi_user
java_generate_runtime_base() {
  local dockerfile="$1"
  local runtime_image="$2"
  local is_dhi_image="$3"
  local dhi_user="$4"

  if [ "$is_dhi_image" = true ]; then
    # DHI distroless runtime - no shell, no user creation needed
    cat >> "$dockerfile" <<DOCKERFILE_FOOTER

# Runtime stage (DHI distroless)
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

# Generate runtime stage environment for Java
# Args: dockerfile_path, is_dhi_image, dhi_user
java_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  if [ "$is_dhi_image" = true ]; then
    cat >> "$dockerfile" <<EOF

# Java production environment
ENV JAVA_OPTS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=80.0"
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=60.0"
ENV HOME=/home/${dhi_user}

# Switch to non-root user
USER ${dhi_user}
EOF
  else
    cat >> "$dockerfile" <<'EOF'

# Java production environment
ENV JAVA_OPTS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=80.0"
ENV JAVA_TOOL_OPTIONS="-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=60.0"
ENV HOME=/home/miget

# Switch to non-root user
USER 1000
EOF
  fi
}
