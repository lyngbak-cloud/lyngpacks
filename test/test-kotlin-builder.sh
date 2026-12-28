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
source "$ROOT_DIR/lib/kotlin.sh"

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

P="$TMP/multi"
mkdir -p "$P/gradle/wrapper" "$P/app/src/main/kotlin" "$P/app/build/tmp" "$P/.gradle" "$P/buildSrc/src/main/kotlin" "$P/buildSrc/build" "$P/build-logic/src" "$P/src/main/kotlin"
touch "$P/gradlew" "$P/gradle/wrapper/gradle-wrapper.properties" "$P/gradle/libs.versions.toml" "$P/gradle.properties"
touch "$P/build.gradle.kts" "$P/app/build.gradle.kts" "$P/app/src/main/kotlin/App.kt" "$P/src/main/kotlin/Main.kt"
touch "$P/app/build/tmp/x.gradle" "$P/.gradle/y.gradle" "$P/buildSrc/build.gradle.kts" "$P/buildSrc/src/main/kotlin/Conv.kt" "$P/buildSrc/build/z.kt" "$P/build-logic/src/Plugin.kt"
echo 'pluginManagement { includeBuild("build-logic") }' > "$P/settings.gradle.kts"
echo 'include(":app")' >> "$P/settings.gradle.kts"

FILES=$(kotlin_build_files "$P")
assert "subproject build files included" 'echo "$FILES" | grep -qx "app/build.gradle.kts"'
assert "gradle.properties and version catalog included" 'echo "$FILES" | grep -qx "gradle.properties" && echo "$FILES" | grep -qx "gradle/libs.versions.toml"'
assert "buildSrc and includeBuild sources included" 'echo "$FILES" | grep -qx "buildSrc/src/main/kotlin/Conv.kt" && echo "$FILES" | grep -qx "build-logic/src/Plugin.kt"'
assert "build and .gradle dirs skipped" '! echo "$FILES" | grep -qE "(^|/)(build|\.gradle)/"'
assert "app sources not included" '! echo "$FILES" | grep -qE "App\.kt|Main\.kt"'
assert "list sorted" '[ "$FILES" = "$(echo "$FILES" | LC_ALL=C sort)" ]'

USE_CACHE_MOUNTS=false kotlin_generate_builder "$TMP/plain" "$P" "" "false" >/dev/null
instructions "$TMP/plain" > "$TMP/plain.i"
assert "wrapper distribution in its own step before build files" '[ "$(grep -n "^RUN ./gradlew --version --no-daemon$" "$TMP/plain.i" | cut -d: -f1)" -lt "$(grep -n "^COPY --parents" "$TMP/plain.i" | cut -d: -f1)" ]'
assert "wrapper step copies only the wrapper" 'grep -qx "COPY gradle/wrapper/ gradle/wrapper/" "$TMP/plain.i" && ! grep -qx "COPY gradle/ gradle/" "$TMP/plain.i"'
assert "build files copied with parents and optional globs" 'grep "^COPY --parents" "$TMP/plain.i" | grep -qF "\"app/build.gradle.kt[s]\"" && grep "^COPY --parents" "$TMP/plain.i" | grep -qF "\"./\"]"'
assert "dependencies resolved for all projects before the source" '[ "$(grep -n "lyngpacksResolveDependencies --init-script" "$TMP/plain.i" | cut -d: -f1)" -lt "$(grep -n "^COPY \. \.$" "$TMP/plain.i" | cut -d: -f1)" ] && grep -q "allprojects" "$TMP/plain.i"'
assert "build failure not swallowed" '! grep "build -x check" "$TMP/plain.i" | grep -qE "\|\| true$"'
assert "no cache mounts without USE_CACHE_MOUNTS" '! grep -q -- "--mount=type=cache" "$TMP/plain.i"'
assert "default task build -x check without stage" 'grep -q "^RUN ./gradlew build -x check --no-daemon " "$TMP/plain.i"'
assert "gradle state and kotlin caches cleaned" 'grep "build -x check" "$TMP/plain.i" | grep -qF "find . \( -name .gradle -o -name .kotlin -o -path '"'"'*/build/kotlin'"'"' -o -path '"'"'*/build/tmp'"'"' \) -prune -exec rm -rf {} +"'
assert "buildSrc and included builds removed" 'grep "build -x check" "$TMP/plain.i" | grep -q "gradle.properties buildSrc build-logic 2>/dev/null"'

USE_CACHE_MOUNTS=true kotlin_generate_builder "$TMP/mounts" "$P" "" "false" >/dev/null
instructions "$TMP/mounts" > "$TMP/mounts.i"
assert "every RUN mounts the gradle caches" '[ "$(grep -cE "^RUN --mount=type=cache,id=app-gradle,target=/root/.gradle/caches,sharing=shared +--mount=type=cache,id=app-gradle-wrapper,target=/root/.gradle/wrapper,sharing=shared +[^ ]" "$TMP/mounts.i")" -eq 3 ]'
assert "build cache with cache mounts" 'grep -q "build -x check --no-daemon --build-cache" "$TMP/mounts.i"'

for def in 'task stage(dependsOn: ["build", "clean"])' "task stage {" 'tasks.register("stage") {' "tasks.register<Copy>('stage')" 'val stage by tasks.registering {'; do
  echo "$def" > "$P/app/build.gradle.kts"
  assert "stage detected: $def" 'kotlin_has_stage_task "$P"'
done
for def in 'tasks.register("stageAssets")' 'val staged = 1' 'task backstage {'; do
  echo "$def" > "$P/app/build.gradle.kts"
  assert "stage not detected: $def" '! kotlin_has_stage_task "$P"'
done
echo 'tasks.register("stage") { dependsOn("build") }' > "$P/buildSrc/src/main/kotlin/Conv.kt"
USE_CACHE_MOUNTS=false kotlin_generate_builder "$TMP/stage" "$P" "" "false" >/dev/null
assert "stage task used when defined" 'instructions "$TMP/stage" | grep -q "^RUN ./gradlew stage --no-daemon "'
USE_CACHE_MOUNTS=false kotlin_generate_builder "$TMP/custom" "$P" "./gradlew shadowJar" "false" >/dev/null
assert "BUILD_COMMAND wins" 'instructions "$TMP/custom" | grep -q "^RUN ./gradlew shadowJar "'

GRADLE_TASK="shadowJar" USE_CACHE_MOUNTS=false kotlin_generate_builder "$TMP/task" "$P" "" "false" >/dev/null
assert "GRADLE_TASK wins over stage" 'instructions "$TMP/task" | grep -q "^RUN ./gradlew shadowJar --no-daemon "'

N="$TMP/nowrapper"
mkdir -p "$N"
touch "$N/build.gradle.kts"
USE_CACHE_MOUNTS=false kotlin_generate_builder "$TMP/nw" "$N" "" "false" >/dev/null
assert "no wrapper step without gradlew" '! grep -q "gradlew" "$TMP/nw" || ! grep -q -- "--version" "$TMP/nw"'
assert "system gradle without gradlew" 'instructions "$TMP/nw" | grep -q "^RUN gradle build -x check --no-daemon "'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
