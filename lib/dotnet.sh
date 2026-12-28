#!/bin/bash
# .NET build support for lyngpacks

# Get Docker images for .NET builds
# Sets: BUILD_IMAGE, RUNTIME_IMAGE
dotnet_get_images() {
  local version="$1"
  local use_dhi="$2"

  if [ "$use_dhi" = "true" ]; then
    BUILD_IMAGE="dhi.io/dotnet:${version}-sdk"
    RUNTIME_IMAGE="dhi.io/aspnetcore:${version}"
  else
    BUILD_IMAGE="mcr.microsoft.com/dotnet/sdk:${version}"
    RUNTIME_IMAGE="mcr.microsoft.com/dotnet/aspnet:${version}"
  fi
}

# Generate builder stage for .NET with layer caching
# Args: dockerfile_path, build_dir, build_command
dotnet_generate_builder() {
  local dockerfile="$1"
  local build_dir="$2"
  local build_command="$3"

  # Cache mount prefix for NuGet (only when USE_CACHE_MOUNTS is enabled)
  local mount_prefix=""
  if [ "$USE_CACHE_MOUNTS" = "true" ]; then
    mount_prefix="--mount=type=cache,id=$(get_cache_id nuget),target=/root/.nuget/packages,sharing=shared "
  fi

  local tool_restore=""
  if [ -f "$build_dir/.config/dotnet-tools.json" ]; then
    tool_restore="dotnet tool restore && "
  fi

  cat >> "$dockerfile" <<'EOF'
# .NET build optimizations
ENV NUGET_XMLDOC_MODE=skip
ENV DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
ENV DOTNET_NOLOGO=1

EOF

  dotnet_manifest_files "$build_dir" | jq -Rr '"COPY [\(tojson), \(tojson)]"' >> "$dockerfile"

  if [ -n "$tool_restore" ]; then
    echo "RUN ${mount_prefix}dotnet tool restore" >> "$dockerfile"
  fi

  cat >> "$dockerfile" <<EOF
RUN ${mount_prefix}dotnet restore || true

# Copy source code
COPY . .

EOF

  # Build/publish layer with NuGet cache mount
  if [ -n "$build_command" ]; then
    cat >> "$dockerfile" <<EOF
RUN ${mount_prefix}${tool_restore}dotnet restore \\
    && ${build_command}
EOF
  else
    # Publish to bin/publish/ relative to each project
    cat >> "$dockerfile" <<EOF
RUN ${mount_prefix}${tool_restore}dotnet publish --configuration Release -p:PublishDir=bin/publish \\
    && find . -path "*/bin/publish/*" -type f ! -name "*.dll" ! -name "*.json" ! -name "*.pdb" -exec chmod +x {} \\; \\
    && { [ ! -d bin/publish/wwwroot ] || cp -R bin/publish/wwwroot .; } \\
    && { rm -rf */obj */*/obj */*/*/obj 2>/dev/null; \\
    rm -rf */bin/Release/net* */bin/Debug 2>/dev/null; \\
    find . -maxdepth 3 -type f \\( -name "*.cs" -o -name "*.fs" -o -name "*.vb" -o -name "*.csproj" -o -name "*.fsproj" -o -name "*.vbproj" -o -name "*.sln" -o -name "*.slnx" \\) -delete 2>/dev/null; \\
    rm -rf .git .github .config/dotnet-tools.json 2>/dev/null || true; }
EOF
  fi
}

dotnet_manifest_files() {
  local build_dir="$1"
  (cd "$build_dir" && find . \( -name .git -o -name bin -o -name obj -o -name node_modules \) -prune -o -type f \( \
    -name '*.csproj' -o -name '*.fsproj' -o -name '*.vbproj' -o -name '*.sln' -o -name '*.slnx' \
    -o -name Directory.Build.props -o -name Directory.Build.targets -o -name Directory.Packages.props \
    -o -iname nuget.config -o -name global.json -o -name packages.lock.json -o -path ./.config/dotnet-tools.json \
    \) -print) | sed 's|^\./||' | LC_ALL=C sort
}

# Generate runtime stage base for .NET
# Args: dockerfile_path, runtime_image
dotnet_generate_runtime_base() {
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

# Copy cleaned build output (source files removed in builder)
COPY --from=builder --chown=1000:1000 /build /app
DOCKERFILE_FOOTER
}

# Generate runtime stage environment for .NET
# Args: dockerfile_path, is_dhi_image, dhi_user
dotnet_generate_runtime() {
  local dockerfile="$1"
  local is_dhi_image="$2"
  local dhi_user="$3"

  cat >> "$dockerfile" <<'EOF'

# .NET production environment
ENV ASPNETCORE_ENVIRONMENT=Production
ENV DOTNET_RUNNING_IN_CONTAINER=true
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1
ENV DOTNET_NOLOGO=1
ENV DOTNET_EnableWriteXorExecute=0
ENV ASPNETCORE_HTTP_PORTS=5000
EOF
}
