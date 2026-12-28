#!/usr/bin/env bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

source "$ROOT_DIR/lib/common.sh"
source "$ROOT_DIR/lib/dotnet.sh"

get_cache_id() {
  echo "app-$1"
}

assert() {
  local test_name="$1"
  local condition="$2"
  TESTS_RUN=$((TESTS_RUN + 1))
  echo -n "Testing $test_name... "
  if eval "$condition"; then
    echo -e "${GREEN}PASSED${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    echo -e "${RED}FAILED${NC}"
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

instructions() {
  awk '{ if (sub(/\\$/, "")) { buf = buf $0 " " } else { print buf $0; buf = "" } }' "$1"
}

line_of() {
  grep -n -- "$2" "$1" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

SRC="$TMP/src"
mkdir -p "$SRC/src/Web/obj" "$SRC/src/Lib/bin/Release" "$SRC/.config" "$SRC/.git" "$SRC/my app"
touch "$SRC/App.sln" "$SRC/src/Web/Web.csproj" "$SRC/src/Lib/Lib.fsproj" "$SRC/src/Web/Program.cs" \
  "$SRC/Directory.Build.props" "$SRC/Directory.Packages.props" "$SRC/NuGet.Config" "$SRC/global.json" \
  "$SRC/src/Web/packages.lock.json" "$SRC/.config/dotnet-tools.json" "$SRC/src/Web/obj/Web.csproj" \
  "$SRC/src/Lib/bin/Release/Lib.fsproj" "$SRC/.git/x.csproj" "$SRC/my app/My.vbproj"

USE_CACHE_MOUNTS=false dotnet_generate_builder "$TMP/plain" "$SRC" ""
instructions "$TMP/plain" > "$TMP/plain.i"

EXPECTED='COPY [".config/dotnet-tools.json", ".config/dotnet-tools.json"]
COPY ["App.sln", "App.sln"]
COPY ["Directory.Build.props", "Directory.Build.props"]
COPY ["Directory.Packages.props", "Directory.Packages.props"]
COPY ["NuGet.Config", "NuGet.Config"]
COPY ["global.json", "global.json"]
COPY ["my app/My.vbproj", "my app/My.vbproj"]
COPY ["src/Lib/Lib.fsproj", "src/Lib/Lib.fsproj"]
COPY ["src/Web/Web.csproj", "src/Web/Web.csproj"]
COPY ["src/Web/packages.lock.json", "src/Web/packages.lock.json"]'

assert "manifests copied one per path, sorted, bin/obj/.git skipped" '[ "$(grep "^COPY \[" "$TMP/plain.i")" = "$EXPECTED" ]'
assert "tool restore before the source" '[ "$(line_of "$TMP/plain.i" "^RUN dotnet tool restore$")" -lt "$(line_of "$TMP/plain.i" "^COPY \. \.$")" ]'
assert "warm-up restore after manifests, before the source" '[ "$(line_of "$TMP/plain.i" "^RUN dotnet restore || true$")" -gt "$(line_of "$TMP/plain.i" "^COPY \[\"src/Web/packages")" ] && [ "$(line_of "$TMP/plain.i" "^RUN dotnet restore || true$")" -lt "$(line_of "$TMP/plain.i" "^COPY \. \.$")" ]'
PUBLISH=$(grep "dotnet publish" "$TMP/plain.i")
assert "publish restores implicitly" 'echo "$PUBLISH" | grep -q "^RUN dotnet tool restore && dotnet publish --configuration Release -p:PublishDir=bin/publish" && ! echo "$PUBLISH" | grep -q -- "--no-restore"'
assert "cleanup in the publish RUN" 'echo "$PUBLISH" | grep -q "rm -rf \*/obj" && echo "$PUBLISH" | grep -q "rm -rf .git .github .config/dotnet-tools.json"'
assert "publish is the last RUN" '[ "$(grep "^RUN " "$TMP/plain.i" | tail -1)" = "$PUBLISH" ]'

USE_CACHE_MOUNTS=true dotnet_generate_builder "$TMP/mounts" "$SRC" ""
instructions "$TMP/mounts" > "$TMP/mounts.i"
assert "nuget cache mount on every RUN" '[ "$(grep -c "^RUN " "$TMP/mounts.i")" -eq 3 ] && [ "$(grep -c "^RUN --mount=type=cache,id=app-nuget,target=/root/.nuget/packages,sharing=shared " "$TMP/mounts.i")" -eq 3 ]'

USE_CACHE_MOUNTS=false dotnet_generate_builder "$TMP/custom" "$SRC" "dotnet publish -c Release --no-restore -o out"
instructions "$TMP/custom" > "$TMP/custom.i"
assert "custom command restores after the source" 'grep "^RUN " "$TMP/custom.i" | tail -1 | grep -qE "^RUN dotnet tool restore && dotnet restore +&& dotnet publish -c Release --no-restore -o out$" && [ "$(line_of "$TMP/custom.i" "^COPY \. \.$")" -lt "$(line_of "$TMP/custom.i" "--no-restore")" ]'
assert "custom command keeps manifest warm-up" 'grep -q "^RUN dotnet restore || true$" "$TMP/custom.i"'

mkdir -p "$TMP/bare"
touch "$TMP/bare/app.csproj"
USE_CACHE_MOUNTS=false dotnet_generate_builder "$TMP/bare.df" "$TMP/bare" ""
assert "no tool restore without a manifest" '! grep -q "tool restore" "$TMP/bare.df"'

assert "published wwwroot is merged into the app directory" 'instructions "$TMP/bare.df" | grep "dotnet publish" | grep -qF "cp -R bin/publish/wwwroot ."'
start_command() {
  RELEASE_LANGUAGE=dotnet "$ROOT_DIR/bin/release" "$1" | sed -n 's/^  web: //p'
}
mkdir -p "$TMP/nested/src/Web" "$TMP/root" "$TMP/fsharp" "$TMP/mixed/Lib" "$TMP/mixed/Web"
echo '<Project Sdk="Microsoft.NET.Sdk.Web"/>' > "$TMP/nested/src/Web/Web.csproj"
assert "nested project reads its content from the publish directory" '[ "$(start_command "$TMP/nested")" = "env ASPNETCORE_CONTENTROOT=/app/src/Web/bin/publish ./src/Web/bin/publish/Web" ]'
echo '<Project Sdk="Microsoft.NET.Sdk.Web"/>' > "$TMP/root/App.csproj"
assert "root project starts in the app directory" '[ "$(start_command "$TMP/root")" = "./bin/publish/App" ]'
echo '<AssemblyName>server</AssemblyName>' > "$TMP/root/App.csproj"
assert "AssemblyName names the executable" '[ "$(start_command "$TMP/root")" = "./bin/publish/server" ]'
echo '<AssemblyName>Acme.$(MSBuildProjectName)</AssemblyName>' > "$TMP/root/App.csproj"
assert "AssemblyName with the project name" '[ "$(start_command "$TMP/root")" = "./bin/publish/Acme.App" ]'
echo '<AssemblyName>$(Other)</AssemblyName>' > "$TMP/root/App.csproj"
assert "unknown AssemblyName property falls back to the project" '[ "$(start_command "$TMP/root")" = "./bin/publish/App" ]'
echo '<Project Sdk="Microsoft.NET.Sdk.Web"/>' > "$TMP/fsharp/Api.fsproj"
assert "F# project" '[ "$(start_command "$TMP/fsharp")" = "./bin/publish/Api" ]'
echo '<Project Sdk="Microsoft.NET.Sdk"/>' > "$TMP/mixed/Lib/Lib.csproj"
echo '<Project Sdk="Microsoft.NET.Sdk.Web"/>' > "$TMP/mixed/Web/Web.fsproj"
assert "web project wins across languages" '[ "$(start_command "$TMP/mixed")" = "env ASPNETCORE_CONTENTROOT=/app/Web/bin/publish ./Web/bin/publish/Web" ]'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
