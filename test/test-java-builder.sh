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
source "$ROOT_DIR/lib/java.sh"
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

line_of() {
  grep -nF -- "$2" "$1" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

gen() {
  local dir="$1" mounts="$2" dhi="${3:-false}" cmd="${4:-}"
  : > "$dir/Dockerfile"
  USE_CACHE_MOUNTS="$mounts" java_generate_builder "$dir/Dockerfile" "$dir" "$cmd" "$dhi" >/dev/null
  instructions "$dir/Dockerfile" > "$dir/Dockerfile.i"
}

M="$TMP/maven"
mkdir -p "$M/core" "$M/app"
touch "$M/pom.xml" "$M/core/pom.xml" "$M/app/pom.xml"
gen "$M" false
assert "every pom copied with its path before go-offline" 'grep -q "^COPY --parents --exclude=\*\*/target --exclude=\*\*/node_modules \*\*/pom.xml ./$" "$M/Dockerfile.i"'
assert "no per-file pom COPY" '[ "$(grep -c "pom.xml" <(grep "^COPY" "$M/Dockerfile.i"))" -eq 1 ]'
assert "go-offline excludes reactor modules" 'grep -q "^RUN mvn dependency:go-offline -B -DexcludeReactor=true || true$" "$M/Dockerfile.i"'
assert "poms before go-offline, source after" '[ "$(line_of "$M/Dockerfile.i" "**/pom.xml")" -lt "$(line_of "$M/Dockerfile.i" "dependency:go-offline")" ] && [ "$(line_of "$M/Dockerfile.i" "dependency:go-offline")" -lt "$(line_of "$M/Dockerfile.i" "COPY . .")" ]'
assert "system mvn package by default" 'grep -q "^RUN mvn package -DskipTests -B " "$M/Dockerfile.i"'
assert "no wrapper step without mvnw" '! grep -q "mvnw -v" "$M/Dockerfile.i"'

W="$TMP/mvnw"
mkdir -p "$W/.mvn/wrapper"
touch "$W/pom.xml" "$W/mvnw" "$W/.mvn/wrapper/maven-wrapper.properties" "$W/.mvn/maven.config"
gen "$W" true
assert "wrapper downloaded in its own step" 'grep -q "^COPY --chmod=755 mvnw ./$" "$W/Dockerfile.i" && grep -q "^COPY .mvn/wrapper/ .mvn/wrapper/$" "$W/Dockerfile.i" && grep -q "^RUN ./mvnw -v -B$" "$W/Dockerfile.i"'
assert "MAVEN_CONFIG cleared for the wrapper" 'grep -q "^ENV MAVEN_CONFIG=$" "$W/Dockerfile.i"'
assert "wrapper step before .mvn and pom" '[ "$(line_of "$W/Dockerfile.i" "./mvnw -v")" -lt "$(line_of "$W/Dockerfile.i" "COPY .mvn/ .mvn/")" ] && [ "$(line_of "$W/Dockerfile.i" "COPY .mvn/ .mvn/")" -lt "$(line_of "$W/Dockerfile.i" "**/pom.xml")" ]'
assert "wrapper used for go-offline and package" 'grep -qE "^RUN --mount=type=cache,id=app-maven,target=/root/.m2/repository,sharing=shared +./mvnw dependency:go-offline" "$W/Dockerfile.i" && grep -q "./mvnw package -DskipTests -B" "$W/Dockerfile.i"'
gen "$W" false true
assert "DHI skips apt maven with a wrapper" '! grep -q "apt-get" "$W/Dockerfile.i"'

echo "maven.version=3.9.6" > "$W/system.properties"
gen "$W" false
assert "maven.version wins over the wrapper" '! grep -q "mvnw" <(grep -v "rm -rf" "$W/Dockerfile.i") && grep -q "maven-3/3.9.6/binaries/apache-maven-3.9.6-bin.tar.gz" "$W/Dockerfile.i" && grep -q "^ENV PATH=\"/opt/maven/bin:\${PATH}\"$" "$W/Dockerfile.i"'
gen "$W" false true
assert "DHI with maven.version gets curl, not apt maven" '! grep -q "install -y --no-install-recommends maven" "$W/Dockerfile.i" && grep -q "install -y --no-install-recommends curl gzip" "$W/Dockerfile.i"'
echo "maven.version=3.9; rm -rf /" > "$W/system.properties"
gen "$W" false
assert "invalid maven.version ignored" '! grep -q "/opt/maven" "$W/Dockerfile.i" && grep -q "./mvnw -v" "$W/Dockerfile.i"'

P="$TMP/plain-dhi"
mkdir -p "$P"
touch "$P/pom.xml"
gen "$P" false true
assert "DHI without wrapper still installs maven" 'grep -q "apt-get install -y --no-install-recommends maven" "$P/Dockerfile.i"'
gen "$P" false false "mvn -B verify"
assert "custom build command kept" 'grep -q "^RUN mvn -B verify " "$P/Dockerfile.i"'

G="$TMP/gradle"
mkdir -p "$G/gradle/wrapper" "$G/buildSrc/src"
touch "$G/gradlew" "$G/gradle/wrapper/gradle-wrapper.properties" "$G/gradle/libs.versions.toml" "$G/build.gradle" "$G/settings.gradle" "$G/buildSrc/build.gradle"
gen "$G" true
assert "gradle wrapper downloaded in its own step" 'grep -q "^COPY --chmod=755 gradlew ./$" "$G/Dockerfile.i" && grep -q "^COPY gradle/wrapper/ gradle/wrapper/$" "$G/Dockerfile.i" && grep -q "^RUN ./gradlew --version --no-daemon$" "$G/Dockerfile.i"'
assert "wrapper dist kept in the layer, not a cache mount" '! grep -q "/root/.gradle/wrapper" "$G/Dockerfile.i"'
assert "gradle, buildSrc dirs copied" 'grep -q "^COPY gradle/ gradle/$" "$G/Dockerfile.i" && grep -q "^COPY buildSrc/ buildSrc/$" "$G/Dockerfile.i" && ! grep -q "build-logic" "$G/Dockerfile.i"'
assert "build files of every project copied with their paths" 'grep -q "^COPY --parents --exclude=\*\*/build --exclude=\*\*/.gradle --exclude=\*\*/node_modules \*\*/build.gradle\* \*\*/settings.gradle\* \*\*/gradle.propertie\[s\] ./$" "$G/Dockerfile.i"'
assert "wrapper step before build files" '[ "$(line_of "$G/Dockerfile.i" "gradlew --version")" -lt "$(line_of "$G/Dockerfile.i" "COPY --parents")" ]'
assert "dependencies resolved for every project" 'grep -q "^allprojects {$" "$G/Dockerfile" && grep -q "c.files" "$G/Dockerfile" && grep -q "./gradlew --init-script /tmp/lp-dependencies.gradle lpDependencies --no-daemon -Dorg.gradle.configuration-cache=false || true$" "$G/Dockerfile.i"'
assert "build files before resolve, source after" '[ "$(line_of "$G/Dockerfile.i" "COPY --parents")" -lt "$(line_of "$G/Dockerfile.i" "lpDependencies --no-daemon")" ] && [ "$(line_of "$G/Dockerfile.i" "lpDependencies --no-daemon")" -lt "$(line_of "$G/Dockerfile.i" "COPY . .")" ]'
assert ".gradle removed after build" 'grep "gradlew build -x test" "$G/Dockerfile.i" | grep -q "rm -rf .git .github .gitignore .gradle "'
gen "$G" false true
assert "DHI skips apt gradle with a wrapper" '! grep -q "apt-get" "$G/Dockerfile.i"'

N="$TMP/gradle-nowrapper"
mkdir -p "$N"
touch "$N/build.gradle"
gen "$N" false true "gradle shadowJar"
assert "DHI without wrapper still installs gradle" 'grep -q "apt-get install -y --no-install-recommends gradle" "$N/Dockerfile.i"'
assert "no wrapper step without gradlew" '! grep -q "gradlew" <(grep -v "rm -rf" "$N/Dockerfile.i")'
assert "custom gradle command removes .gradle" 'grep -q "^RUN gradle shadowJar .*rm -rf .git .github .gitignore .gradle " "$N/Dockerfile.i"'

T="$TMP/gradle-stage"
mkdir -p "$T"
touch "$T/gradlew"
echo 'task stage(dependsOn: ["installDist"])' > "$T/build.gradle"
gen "$T" false
assert "stage task used when defined" 'grep -q "^RUN ./gradlew stage --no-daemon " "$T/Dockerfile.i"'
GRADLE_TASK="bootJar -Pprod" gen "$T" false
assert "GRADLE_TASK wins over stage" 'grep -q "^RUN ./gradlew bootJar -Pprod --no-daemon " "$T/Dockerfile.i"'
GRADLE_TASK="bootJar" gen "$T" false false "./gradlew shadowJar"
assert "BUILD_COMMAND wins over GRADLE_TASK" 'grep -q "^RUN ./gradlew shadowJar " "$T/Dockerfile.i"'

MAVEN_CUSTOM_GOALS="clean install" MAVEN_CUSTOM_OPTS="-DskipTests -Pprod" gen "$M" false
assert "MAVEN_CUSTOM_GOALS and MAVEN_CUSTOM_OPTS applied" 'grep -q "^RUN mvn clean install -DskipTests -Pprod -B " "$M/Dockerfile.i"'
MAVEN_SETTINGS_PATH="./ci/settings.xml" gen "$M" false
assert "MAVEN_SETTINGS_PATH copied before go-offline" '[ "$(line_of "$M/Dockerfile.i" "COPY --parents [\"ci/settings.xml\", \"./\"]")" -lt "$(line_of "$M/Dockerfile.i" "dependency:go-offline")" ]'
assert "MAVEN_SETTINGS_PATH used by both maven runs" '[ "$(grep -c "^RUN mvn -s ./ci/settings.xml " "$M/Dockerfile.i")" -eq 2 ]'
MAVEN_SETTINGS_URL="https://example.com/s.xml" gen "$M" false
assert "MAVEN_SETTINGS_URL downloaded without its value in the Dockerfile" 'grep -qF "/tmp/settings.xml \"\$MAVEN_SETTINGS_URL\"" "$M/Dockerfile.i" && ! grep -q "example.com" "$M/Dockerfile.i" && [ "$(grep -c "^RUN mvn -s /tmp/settings.xml " "$M/Dockerfile.i")" -eq 2 ]'

java_generate_runtime "$TMP/runtime" false ""
assert "heap share reaches the JVM without JAVA_OPTS" 'grep -q "^ENV JAVA_TOOL_OPTIONS=.*-XX:MaxRAMPercentage=60.0" "$TMP/runtime"'

release_web() {
  RELEASE_LANGUAGE="$1" "$ROOT_DIR/bin/release" "$2" | sed -n 's/^ *web: //p'
}
run_web() {
  local dir="$2" cmd
  cmd=$(release_web "$1" "$dir")
  (cd "$dir" && PORT=5000 sh -c "java() { echo \"\$*\"; }; $cmd")
}

R="$TMP/rel"
mkdir -p "$R/spring/build/libs" "$R/maven/target" "$R/quarkus/target/quarkus-app"
echo "id 'org.springframework.boot' version '3.4.0'" > "$R/spring/build.gradle"
touch "$R/spring/build/libs/demo-1.0-plain.jar" "$R/spring/build/libs/demo-1.0.jar"
assert "Gradle Spring app starts the boot jar on PORT" '[ "$(run_web java "$R/spring")" = "-Dserver.port=5000 -jar build/libs/demo-1.0.jar" ]'
assert "Kotlin Spring app starts the boot jar on PORT" '[ "$(run_web kotlin "$R/spring")" = "-Dserver.port=5000 -jar build/libs/demo-1.0.jar" ]'
assert "SERVER_PORT is respected" '[ "$(SERVER_PORT=8080 run_web java "$R/spring")" = "-Dserver.port=8080 -jar build/libs/demo-1.0.jar" ]'
echo '<project/>' > "$R/maven/pom.xml"
touch "$R/maven/target/original-web.jar" "$R/maven/target/web-sources.jar" "$R/maven/target/web.jar"
assert "Maven app skips original and sources jars" '[ "$(run_web java "$R/maven")" = "-jar target/web.jar" ]'
touch "$R/maven/target/web-jar-with-dependencies.jar"
assert "fat jar still first" '[ "$(run_web java "$R/maven")" = "-jar target/web-jar-with-dependencies.jar" ]'
echo '<groupId>io.quarkus.platform</groupId>' > "$R/quarkus/pom.xml"
touch "$R/quarkus/target/app-1.0.jar" "$R/quarkus/target/quarkus-app/quarkus-run.jar"
assert "Quarkus runner used" '[ "$(run_web java "$R/quarkus")" = "-Dquarkus.http.port=5000 -jar target/quarkus-app/quarkus-run.jar" ]'
assert "default command is safe in a JSON CMD" 'jq -e . >/dev/null <<< "[\"$(release_web java "$R/spring")\"]"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
