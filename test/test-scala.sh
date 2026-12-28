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
source "$ROOT_DIR/lib/scala.sh"

get_cache_id() { echo "test-$1"; }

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

gen() {
  local out="$1" dir="$2"
  rm -f "$out"
  scala_generate_builder "$out" "$dir" "" >/dev/null 2>&1
}

mkdir -p "$TMP/np/project" "$TMP/po/project" "$TMP/asm/project" "$TMP/plain" "$TMP/play/project"
echo 'enablePlugins(JavaAppPackaging)' > "$TMP/np/build.sbt"
echo 'version := "1"' > "$TMP/np/version.sbt"
echo 'addSbtPlugin("com.github.sbt" % "sbt-native-packager" % "1.10.4")' > "$TMP/np/project/plugins.sbt"
echo 'object Build' > "$TMP/po/project/Build.scala"
echo 'addSbtPlugin("com.eed3si9n" % "sbt-assembly" % "2.3.0")' > "$TMP/asm/project/assembly.sbt"
echo 'name := "x"' > "$TMP/asm/build.sbt"
echo 'name := "x"' > "$TMP/plain/build.sbt"
echo 'lazy val root = (project in file(".")).enablePlugins(PlayScala)' > "$TMP/play/build.sbt"

USE_CACHE_MOUNTS=true
gen "$TMP/d-np" "$TMP/np"
assert "copies every root .sbt file before update" 'grep -q "^COPY \[\"build.sbt\",\"version.sbt\",\"./\"\]" "$TMP/d-np"'
assert "copies project/ before update" '[ "$(grep -n "^COPY project/" "$TMP/d-np" | cut -d: -f1)" -lt "$(grep -n "sbt update" "$TMP/d-np" | cut -d: -f1)" ]'
assert "native-packager app runs compile stage" 'grep -q "sbt compile stage" "$TMP/d-np"'
assert "native-packager app drops compile output" 'grep -q "rm -rf target/scala-\* target/streams" "$TMP/d-np"'
assert "cache mounts used" 'grep -q "id=test-coursier,target=/root/.cache/coursier" "$TMP/d-np"'
assert "default SBT_OPTS" 'grep -q "^ENV SBT_OPTS=\"-Xmx2G -XX:MaxMetaspaceSize=512m\"" "$TMP/d-np"'

gen "$TMP/d-po" "$TMP/po"
assert "project-only build skips root .sbt COPY" '! grep -q "^COPY \[" "$TMP/d-po" && grep -q "^COPY project/ project/" "$TMP/d-po"'

gen "$TMP/d-plain" "$TMP/plain"
assert "no project dir skips project COPY" '! grep -q "^COPY project/" "$TMP/d-plain"'
assert "plain app runs compile stage like Heroku" 'grep -q "sbt compile stage" "$TMP/d-plain"'
assert "plain app keeps compile output" '! grep -q "target/streams" "$TMP/d-plain"'

gen "$TMP/d-asm" "$TMP/asm"
assert "sbt-assembly app runs compile assembly" 'grep -q "sbt compile assembly" "$TMP/d-asm"'
assert "assembly app keeps compile output" '! grep -q "target/scala-" "$TMP/d-asm"'

gen "$TMP/d-play" "$TMP/play"
assert "Play app drops compile output" 'grep -q "target/resolution-cache" "$TMP/d-play"'

KEEP_SBT_CACHE=true gen "$TMP/d-keep" "$TMP/np"
assert "KEEP_SBT_CACHE keeps compile output" '! grep -q "target/streams" "$TMP/d-keep"'

SBT_TASKS="compile dist" SBT_PRE_TASKS="pre" SBT_CLEAN=true SBT_PROJECT=web gen "$TMP/d-tasks" "$TMP/plain"
assert "SBT_TASKS, SBT_PRE_TASKS, SBT_CLEAN and SBT_PROJECT applied" 'grep -q "sbt web/clean web/pre web/compile web/dist" "$TMP/d-tasks"'

SBT_PROJECT=web gen "$TMP/d-asm-proj" "$TMP/asm"
assert "SBT_PROJECT prefixes assembly tasks" 'grep -q "sbt web/compile web/assembly" "$TMP/d-asm-proj"'

SBT_OPTS='-J-Xmx3G -Dk="a$b"' gen "$TMP/d-opts" "$TMP/np"
assert "user SBT_OPTS used, -J stripped and escaped" 'grep -qF "ENV SBT_OPTS=\"-Xmx3G -Dk=\\\"a\\\$b\\\"\"" "$TMP/d-opts"'

USE_CACHE_MOUNTS=false gen "$TMP/d-nocache" "$TMP/np"
assert "no cache mounts when disabled" '! grep -q "mount=type=cache" "$TMP/d-nocache" && grep -q "^RUN sbt update || true" "$TMP/d-nocache"'

rm -f "$TMP/d-cmd"
scala_generate_builder "$TMP/d-cmd" "$TMP/np" "sbt dist" >/dev/null 2>&1
assert "BUILD_COMMAND replaces sbt tasks" 'grep -q "sbt dist \\\\" "$TMP/d-cmd" && ! grep -q "sbt compile stage" "$TMP/d-cmd"'

assert "supported JDK kept" '[ "$(scala_supported_jdk 11)" = 11 ] && [ "$(scala_supported_jdk 21)" = 21 ]'
assert "unavailable JDK falls back with a warning" '[ "$(scala_supported_jdk 24 2>/dev/null)" = 25 ] && scala_supported_jdk 24 2>&1 >/dev/null | grep -q "Java 24 is not available"'

run_web() {
  local cmd
  cmd=$("$ROOT_DIR/bin/release" "$1" | sed -n 's/^ *web: //p')
  (cd "$1" && PORT=5000 sh -c "echo $cmd")
}
mkdir -p "$TMP/play/target/universal/stage/bin" "$TMP/np/web/target/universal/stage/bin"
touch "$TMP/play/target/universal/stage/bin/my-play" "$TMP/play/target/universal/stage/bin/my-play.bat" "$TMP/np/web/target/universal/stage/bin/web"
chmod +x "$TMP/play/target/universal/stage/bin/my-play" "$TMP/np/web/target/universal/stage/bin/web"
assert "Play script found after the build and given PORT" '[ "$(run_web "$TMP/play")" = "./target/universal/stage/bin/my-play -Dhttp.port=5000" ]'
assert "subproject script found, no Play flag" '[ "$(run_web "$TMP/np")" = "./web/target/universal/stage/bin/web" ]'
echo 'name := "named"' >> "$TMP/play/build.sbt"
touch "$TMP/play/target/universal/stage/bin/named"
assert "script named after the project preferred" '[ "$(run_web "$TMP/play")" = "target/universal/stage/bin/named -Dhttp.port=5000" ]'

echo ""
echo "Tests run: $TESTS_RUN, passed: $TESTS_PASSED, failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
