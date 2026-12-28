#!/usr/bin/env bash
# Common helper functions for buildpack

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

APT_EOL_FIX=". /etc/os-release 2>/dev/null; case \"\${VERSION_CODENAME:-}\" in bullseye) sed -i '/bullseye-security/d' /etc/apt/sources.list ;; buster|stretch) sed -i -e '/^deb /s|http://[a-z.]*debian.org|http://archive.debian.org|' -e '/-updates/d' /etc/apt/sources.list; echo 'Acquire::Check-Valid-Until \"false\";' > /etc/apt/apt.conf.d/99archive ;; esac"

# Output functions
header() {
  echo ""
  echo -e "${BLUE}-----> $1${NC}"
}

info() {
  echo "       $1"
}

success() {
  echo -e "${GREEN}-----> $1${NC}"
}

warning() {
  echo -e "${YELLOW}-----> $1${NC}"
}

error() {
  echo -e "${RED}-----> ERROR: $1${NC}" >&2
}

registry_host() {
  case "$1" in
    */*) ;;
    *) return 0 ;;
  esac
  local ref="${1#*://}"
  ref="${ref%%/*}"
  case "$ref" in
    *.*|*:*|localhost) echo "$ref" ;;
  esac
}

is_transient_registry_error() {
  local log="$1" host
  [ -f "$log" ] || return 1
  if grep -qE 'database system is shutting down|unexpected status from [A-Z]+ request to [^ ]+: (429|50[0-4])( |$)|failed to do request: .*(i/o timeout|connection refused|connection reset by peer|TLS handshake timeout|EOF)' "$log"; then
    return 0
  fi
  for host in $(registry_host "$REGISTRY_MIRROR") $(registry_host "$OUTPUT_IMAGE") $(registry_host "$CACHE_IMAGE"); do
    if grep -qE "unexpected status from [A-Z]+ request to https?://${host//./\\.}[/:][^ ]*: 401" "$log"; then
      return 0
    fi
  done
  return 1
}

buildx_with_retry() {
  local log="$1"
  shift
  local attempt=1 max="${BUILD_RETRY_ATTEMPTS:-3}" delay="${BUILD_RETRY_DELAY:-15}" status
  while :; do
    docker buildx build "$@" 2>&1 | tee "$log" | filter_buildx_output
    status=${PIPESTATUS[0]}
    [ "$status" -eq 0 ] && return 0
    if [ "$attempt" -ge "$max" ] || ! is_transient_registry_error "$log"; then
      return "$status"
    fi
    attempt=$((attempt + 1))
    warning "Registry temporarily unavailable, retrying build in ${delay}s (attempt ${attempt}/${max})"
    sleep "$delay"
    delay=$((delay * 2))
  done
}

# Validate a name against the POSIX environment-variable identifier rule
# (IEEE Std 1003.1 sec. 8.1): a letter or underscore followed by letters,
# digits, or underscores. This is the same constraint Docker enforces on
# `ARG`/`ENV` keys and shells enforce on `$VAR` expansion.
#
# Build args MUST satisfy it; runtime-only settings with other names (e.g. the
# dotted `discovery.seed_hosts` style used by Elasticsearch/Java) are valid
# container env vars but cannot be Docker build args, so the build-arg
# projection skips them. See docs/configuration/environment-variables.mdx.
is_valid_build_arg_name() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
}

compose_build_arg_entries() {
  jq -j 'if type == "array" then map(capture("^(?<key>[^=]+)(=(?<value>.*))?$")) else to_entries end
    | .[] | select(.value != null) | .key + "=" + (.value | tostring) + "\u0000"'
}

# Normalize a git repository reference to a canonical https URL:
#   - convert scp-style git@host:org/repo to https://host/org/repo
#   - strip a leading ssh:// or git@
#   - strip embedded credentials (https://user:pass@host/... -> https://host/...)
#   - ensure an https scheme
#   - strip a trailing ".git"
# Empty input yields empty output.
normalize_git_repository() {
  local url="$1"
  [ -z "$url" ] && return 0
  if [[ "$url" =~ ^[A-Za-z0-9._-]+@([A-Za-z0-9._-]+):(.+)$ ]]; then
    url="https://${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  fi
  url="${url#ssh://}"
  url="${url#git@}"
  url="$(printf '%s' "$url" | sed -E 's#^(https?://)[^@/]+@#\1#')"
  [[ "$url" =~ ^https?:// ]] || url="https://$url"
  url="${url%.git}"
  printf '%s' "$url"
}

# Detect language
detect_language() {
  local build_dir=$1
  "$BUILDPACK_DIR/bin/detect" "$build_dir" 2>/dev/null || echo ""
}

# Resolve one build-meta field by precedence:
#   1. the BUILD_META JSON envelope ($2), keyed by $1
#   2. a direct environment variable named $3
#   3. a git fallback value ($4)
# Echoes the first non-empty source (or empty).
resolve_meta_field() {
  local key="$1" envelope="$2" env_name="$3" git_value="$4" v=""
  if [ -n "$envelope" ] && [ "$envelope" != "{}" ]; then
    v=$(printf '%s' "$envelope" | jq -r --arg k "$key" '.[$k] // empty')
  fi
  if [ -z "$v" ] && [ -n "$env_name" ]; then
    v="${!env_name}"
  fi
  [ -z "$v" ] && v="$git_value"
  printf '%s' "$v"
}

# Gather build metadata into a compact JSON object on stdout. Precedence per
# field: $BUILD_META envelope, then MIGET_GIT_*/SOURCE_VERSION env, then git in
# $1. Builder-known fields are passed in ($2 built_at, $3 builder_version,
# $4 language). Empty fields are omitted. All git calls are guarded.
gather_build_meta() {
  local src_dir="$1" built_at="$2" builder_version="$3" language="$4"
  local envelope="${BUILD_META:-}"
  local g_commit="" g_branch="" g_desc="" g_committed="" g_repo=""

  if [ -d "$src_dir/.git" ] && command -v git >/dev/null 2>&1; then
    g_commit=$(git -C "$src_dir" rev-parse HEAD 2>/dev/null || true)
    g_branch=$(git -C "$src_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    [ "$g_branch" = "HEAD" ] && g_branch=""
    g_desc=$(git -C "$src_dir" log -1 --pretty=%s 2>/dev/null || true)
    g_committed=$(git -C "$src_dir" log -1 --date=format:'%Y-%m-%dT%H:%M:%SZ' --pretty=%cd 2>/dev/null || true)
    g_repo=$(normalize_git_repository "$(git -C "$src_dir" remote get-url origin 2>/dev/null || true)")
  fi

  local commit branch desc committed repo
  # commit precedence: envelope -> MIGET_GIT_COMMIT or SOURCE_VERSION (env tier) -> .git
  commit=$(printf '%s' "$envelope" | jq -r 'if type=="object" then (.commit // empty) else empty end' 2>/dev/null)
  [ -z "$commit" ] && commit="${MIGET_GIT_COMMIT:-${SOURCE_VERSION:-}}"
  [ -z "$commit" ] && commit="$g_commit"
  branch=$(resolve_meta_field branch "$envelope" MIGET_GIT_BRANCH "$g_branch")
  desc=$(resolve_meta_field description "$envelope" MIGET_GIT_DESCRIPTION "$g_desc")
  committed=$(resolve_meta_field committed_at "$envelope" MIGET_GIT_COMMITTED_AT "$g_committed")
  repo=$(resolve_meta_field repository "$envelope" MIGET_GIT_REPOSITORY "$g_repo")

  local commit_short=""
  [ -n "$commit" ] && commit_short="${commit:0:7}"

  jq -nc \
    --arg commit "$commit" \
    --arg commit_short "$commit_short" \
    --arg branch "$branch" \
    --arg description "$desc" \
    --arg committed_at "$committed" \
    --arg built_at "$built_at" \
    --arg builder_version "$builder_version" \
    --arg language "$language" \
    --arg repo "$repo" \
    '{commit:$commit, commit_short:$commit_short, branch:$branch,
      description:$description, committed_at:$committed_at, built_at:$built_at,
      builder_version:$builder_version, language:$language, repository:$repo}
     | with_entries(select(.value != ""))'
}

# Fill the BUILD_LABEL_FLAGS array with OCI + miget --label pairs from a
# build-meta JSON object ($1). Labels with empty values are skipped.
build_meta_label_flags() {
  local meta="$1"
  BUILD_LABEL_FLAGS=()
  [ -z "$meta" ] && return 0
  local commit branch desc repo built builder
  commit=$(printf '%s' "$meta" | jq -r '.commit // empty')
  branch=$(printf '%s' "$meta" | jq -r '.branch // empty')
  desc=$(printf '%s' "$meta" | jq -r '.description // empty')
  repo=$(printf '%s' "$meta" | jq -r '.repository // empty')
  built=$(printf '%s' "$meta" | jq -r '.built_at // empty')
  builder=$(printf '%s' "$meta" | jq -r '.builder_version // empty')
  [ -n "$commit" ]  && BUILD_LABEL_FLAGS+=(--label "org.opencontainers.image.revision=$commit")
  [ -n "$repo" ]    && BUILD_LABEL_FLAGS+=(--label "org.opencontainers.image.source=$repo")
  [ -n "$built" ]   && BUILD_LABEL_FLAGS+=(--label "org.opencontainers.image.created=$built")
  [ -n "$branch" ]  && BUILD_LABEL_FLAGS+=(--label "com.miget.git.branch=$branch")
  [ -n "$desc" ]    && BUILD_LABEL_FLAGS+=(--label "com.miget.git.description=$desc")
  [ -n "$builder" ] && BUILD_LABEL_FLAGS+=(--label "com.miget.builder.version=$builder")
  return 0
}

# Fill BUILD_META_ARG_FLAGS with MIGET_* --build-arg pairs from a build-meta
# JSON object ($1), for Dockerfile/Compose opt-in. Empty values are skipped.
build_meta_arg_flags() {
  local meta="$1"
  BUILD_META_ARG_FLAGS=()
  [ -z "$meta" ] && return 0
  local pairs=(
    "commit:MIGET_GIT_COMMIT" "commit_short:MIGET_GIT_COMMIT_SHORT"
    "branch:MIGET_GIT_BRANCH" "description:MIGET_GIT_DESCRIPTION"
    "committed_at:MIGET_GIT_COMMITTED_AT" "repository:MIGET_GIT_REPOSITORY"
    "built_at:MIGET_BUILD_AT" "builder_version:MIGET_BUILDER_VERSION"
    "language:MIGET_LANGUAGE"
  )
  local pair key argname val
  for pair in "${pairs[@]}"; do
    key="${pair%%:*}"; argname="${pair#*:}"
    val=$(printf '%s' "$meta" | jq -r --arg k "$key" '.[$k] // empty')
    [ -n "$val" ] && BUILD_META_ARG_FLAGS+=(--build-arg "$argname=$val")
  done
  return 0
}

stage_build_json() {
  local dockerfile="$1" meta_dir="$2" meta="$3"
  BUILD_META_CONTEXT_FLAGS=()
  { [ -z "$meta" ] || [ "$meta" = "{}" ]; } && return 0
  if ! mkdir -p "$meta_dir/.lyngbak" "$meta_dir/.miget" 2>/dev/null \
    || ! printf '%s' "$meta" > "$meta_dir/.lyngbak/build.json" 2>/dev/null \
    || ! cp "$meta_dir/.lyngbak/build.json" "$meta_dir/.miget/build.json" \
    || ! chmod 0755 "$meta_dir" "$meta_dir/.lyngbak" "$meta_dir/.miget" \
    || ! chmod 0644 "$meta_dir/.lyngbak/build.json" "$meta_dir/.miget/build.json"; then
    warning "Cannot stage build metadata; skipping /.lyngbak/build.json (labels + result.json still set)"
    return 0
  fi
  BUILD_META_CONTEXT_FLAGS=(--build-context "miget-meta=$meta_dir")
  {
    echo ""
    echo "# Build metadata (miget)"
    echo "COPY --from=miget-meta / /"
  } >> "$dockerfile"
  return 0
}

version_language() {
  case "$1" in
    node) echo nodejs ;;
    golang) echo go ;;
    .net|csharp) echo dotnet ;;
    maven|gradle|jdk|kotlin-jdk) echo java ;;
    *) echo "$1" ;;
  esac
}

load_previous_image() {
  local image="$1" log attempt
  PREVIOUS_IMAGE_CONFIG=""
  case "${image##*/}" in *:*) image="${image%:*}" ;; esac
  log=$(mktemp)
  for attempt in 1 2 3; do
    if PREVIOUS_IMAGE_CONFIG=$(docker buildx imagetools inspect "${image}:latest" --format '{{json .Image}}' 2>"$log" \
        | jq -c --arg platform "$DOCKER_PLATFORM" '(.[$platform] // .) | .config // {}' 2>/dev/null); then
      rm -f "$log"
      return 0
    fi
    PREVIOUS_IMAGE_CONFIG=""
    is_transient_registry_error "$log" || break
    [ "$attempt" -lt 3 ] && sleep 5
  done
  grep -qiE 'not found|(manifest|name) unknown' "$log" || warning "Cannot read the last build's image. Undeclared versions use the current defaults."
  rm -f "$log"
}

previous_version() {
  local lang version env_name builder
  lang=$(version_language "$1")
  [ -n "$PREVIOUS_IMAGE_CONFIG" ] || return 0

  if [ "$lang" = "elixir" ]; then
    version=$(echo "$PREVIOUS_IMAGE_CONFIG" | jq -r '.Env // [] | .[]' | awk -F= '
      $1 == "ELIXIR_VERSION" { sub(/^v/, "", $2); elixir = $2 }
      $1 == "OTP_VERSION" { split($2, otp, ".") }
      END { if (elixir != "") print elixir (otp[1] != "" ? "-otp-" otp[1] : "") }')
    if [ -n "$version" ]; then
      echo "$version"
      return 0
    fi
  fi

  version=$(echo "$PREVIOUS_IMAGE_CONFIG" | jq -r --arg label "com.miget.version.$lang" '.Labels[$label] // empty')

  case "$lang" in
    nodejs) env_name=NODE_VERSION ;;
    deno) env_name=DENO_VERSION ;;
    python|ruby|php|java|dotnet) env_name="$(echo "$lang" | tr '[:lower:]' '[:upper:]')_VERSION" ;;
    *) env_name="" ;;
  esac
  if [ -n "$env_name" ]; then
    [[ "$version" == *[0-9]* ]] || version=$(echo "$PREVIOUS_IMAGE_CONFIG" | jq -r --arg name "$env_name=" '.Env // [] | map(select(startswith($name)))[0] // "" | ltrimstr($name)')
    case "$lang" in
      deno) ;;
      nodejs|java) version=$(echo "$version" | sed -nE 's/^[^0-9]*(1\.)?([0-9]+).*/\2/p') ;;
      *) version=$(echo "$version" | sed -nE 's/^([0-9]+\.[0-9]+).*/\1/p') ;;
    esac
  fi
  if [ -n "$version" ]; then
    echo "$version"
    return 0
  fi

  builder=$(echo "$PREVIOUS_IMAGE_CONFIG" | jq -r '.Labels["com.miget.builder.version"] // empty')
  [[ "$builder" =~ ^0\.0\.([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" -lt 331 ] || return 0
  case "$lang" in
    nodejs) echo "22" ;;
    python) echo "3.12" ;;
    go) echo "1.25" ;;
    java) echo "21" ;;
    dotnet) echo "8.0" ;;
    rust) echo "1.92.0" ;;
    elixir) echo "1.18.4" ;;
    scala) echo "3.5.2" ;;
    deno) echo "2.6.1" ;;
    bun) echo "1.3.4" ;;
  esac
}

detect_app_version() {
  local lang="$1" dir="$2"
  PREVIOUS_VERSION="$(previous_version "$lang")" LANGUAGE="$lang" "$BUILDPACK_DIR/bin/detect-version" "$dir"
}

app_version_declared() {
  [ "$(PREVIOUS_VERSION=undeclared LANGUAGE="$1" "$BUILDPACK_DIR/bin/detect-version" "$2" 2>/dev/null)" != "undeclared" ]
}

warn_undeclared_version() {
  local lang="$1" name="$2" version="$3" dir="$4" hint
  app_version_declared "$lang" "$dir" && return 0
  if [ "$(previous_version "$lang")" = "$version" ]; then
    warning "No $name version was specified. Using the same version as the last build: $version"
  else
    warning "No $name version was specified. Using $version"
  fi
  case "$(version_language "$lang")" in
    nodejs) hint="Set engines.node in package.json" ;;
    python) hint="Add a .python-version file" ;;
    ruby) hint="Set the ruby version in your Gemfile and run 'bundle update --ruby'" ;;
    php) hint="Set require.php in composer.json" ;;
    go) hint="Add a go line to go.mod" ;;
    rust) hint="Add a rust-toolchain.toml file" ;;
    java) hint="Set java.runtime.version in system.properties" ;;
    dotnet) hint="Set TargetFramework in your project file" ;;
    elixir) hint="Add a .elixir-version file" ;;
    bun) hint="Add a .bun-version file" ;;
    *) return 0 ;;
  esac
  info "$hint to choose the version your dependencies support."
}

add_version_label() {
  [ -n "$2" ] && BUILD_LABEL_FLAGS+=(--label "com.miget.version.$(version_language "$1")=$2")
  return 0
}

collect_shared_libraries() {
  local pattern libraries=""
  for pattern in "$@"; do
    libraries="$libraries /usr/lib/*/$pattern"
  done
  cat <<EOF
RUN mkdir -p /opt/runtime-libs \\
    && for lib in \$(ls${libraries} 2>/dev/null); do \\
         cp -L "\$lib" /opt/runtime-libs/; \\
         ldd "\$lib" | while read -r name arrow path rest; do \\
           case "\$name:\$path" in libc.so.6:*|libm.so.6:*) ;; *:/*) cp -L "\$path" /opt/runtime-libs/ ;; esac; \\
         done; \\
       done
EOF
}

hardened_library_steps() {
  local dev_packages="" patterns="" package
  for package in "$@"; do
    case "$package" in
      libpq5) dev_packages="$dev_packages libpq-dev"; patterns="$patterns libpq.so.5" ;;
      libmariadb3) dev_packages="$dev_packages default-libmysqlclient-dev"; patterns="$patterns libmariadb.so.3" ;;
      libsqlite3-0) dev_packages="$dev_packages libsqlite3-dev"; patterns="$patterns libsqlite3.so.0" ;;
      libssl3) dev_packages="$dev_packages libssl-dev"; patterns="$patterns libssl.so.3" ;;
      libxml2) dev_packages="$dev_packages libxml2-dev"; patterns="$patterns libxml2.so.*" ;;
      libxslt1.1) dev_packages="$dev_packages libxslt1-dev"; patterns="$patterns libxslt.so.1 libexslt.so.0" ;;
      *) dev_packages="$dev_packages $package" ;;
    esac
  done
  [ -n "$dev_packages" ] || return 0
  cat <<EOF

RUN apt-get update && apt-get install -y --no-install-recommends${dev_packages} \\
    && rm -rf /var/lib/apt/lists/*
EOF
  [ -z "$patterns" ] || collect_shared_libraries $patterns
}
