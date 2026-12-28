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
source "$ROOT_DIR/lib/clojure.sh"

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

project() {
  local dir="$TMP/$1"
  mkdir -p "$dir"
  printf '(defproject hello "0.1.0"\n  :dependencies [[org.clojure/clojure "1.11.1"]]%s)\n' "$2" > "$dir/project.clj"
  echo "$dir"
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

RUN_COMMAND=""
LEIN_BUILD_TASK=""
LEIN_INCLUDE_IN_SLUG="false"

D=$(project uber ' :uberjar-name "hello-standalone.jar"')
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
instructions "$D/Dockerfile" > "$D/i"
assert "manifests copied before the deps step" '[ "$(grep -n "^COPY project.clj profiles.cl\[j\] ./$" "$D/i" | cut -d: -f1)" -lt "$(grep -n "^RUN lein" "$D/i" | head -1 | cut -d: -f1)" ]'
assert "deps resolved with the uberjar profile" 'grep -q "^RUN lein with-profile +uberjar deps$" "$D/i"'
assert "source copied after the deps step" '[ "$(grep -n "^RUN lein with-profile" "$D/i" | cut -d: -f1)" -lt "$(grep -n "^COPY \. \.$" "$D/i" | cut -d: -f1)" ]'
assert "uberjar built and sources removed" 'grep "^RUN " "$D/i" | tail -1 | grep -q "^RUN lein uberjar .*rm -rf .git .github .gitignore src/ test/ dev/"'
assert "no cache mounts when disabled" '! grep -q -- "--mount" "$D/i"'

USE_CACHE_MOUNTS=true clojure_generate_builder "$D/mounts" "$D" "" >/dev/null
instructions "$D/mounts" > "$D/m"
assert "both RUNs mount lein and m2 caches" '[ "$(grep -c "^RUN --mount=type=cache,id=app-lein,target=/root/.lein,sharing=shared *--mount=type=cache,id=app-m2,target=/root/.m2,sharing=shared" "$D/m")" -eq 2 ]'
assert "deps step keeps the uberjar profile with mounts" 'grep -q "sharing=shared *lein with-profile +uberjar deps$" "$D/m"'

D=$(project task '')
LEIN_BUILD_TASK="with-profile production uberjar" USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "LEIN_BUILD_TASK runs as the build" 'instructions "$D/Dockerfile" | grep -q "^RUN lein with-profile production uberjar "'
assert "custom task resolves plain deps" 'instructions "$D/Dockerfile" | grep -q "^RUN lein deps$"'

USE_CACHE_MOUNTS=false clojure_generate_builder "$D/custom" "$D" "make release" >/dev/null
assert "BUILD_COMMAND runs as the build" 'instructions "$D/custom" | grep -q "^RUN make release "'

D=$(project plain '')
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
clojure_generate_runtime "$D/runtime" false "" "$D"
assert "uberjar stays the default without uberjar-name" 'instructions "$D/Dockerfile" | grep -q "^RUN lein uberjar "'
assert "runtime sets JVM and Heroku env" 'grep -q "^ENV JAVA_OPTS=\"-Dfile.encoding=UTF-8 -XX:MaxRAMPercentage=80.0" "$D/runtime" && grep -q "^ENV LEIN_NO_DEV=yes$" "$D/runtime" && grep -q "^ENV RING_ENV=production$" "$D/runtime"'
assert "no lein in runtime for uberjar apps" '! grep -q "lein" <(grep "^COPY" "$D/runtime")'

D=$(project leinrun '')
echo 'web: lein with-profile production trampoline run' > "$D/Procfile"
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
instructions "$D/Dockerfile" > "$D/i"
clojure_generate_runtime "$D/runtime" false "" "$D"
assert "lein Procfile builds like Heroku" 'grep -q "^RUN lein with-profile production compile :all " "$D/i"'
assert "lein Procfile resolves production deps" 'grep -q "^RUN lein with-profile production deps$" "$D/i"'
assert "lein Procfile keeps sources and m2" 'grep "^RUN " "$D/i" | tail -1 | grep -q "cp -a /root/.m2 /home/miget/.m2" && ! grep -q "src/" "$D/i"'
assert "lein Procfile copies lein into runtime" 'grep -q "^COPY --from=builder /usr/local/bin/lein /usr/local/bin/lein$" "$D/runtime" && grep -q "^COPY --from=builder --chown=1000:1000 /home/miget/.m2 /home/miget/.m2$" "$D/runtime" && grep -q "^ENV HOME=/home/miget$" "$D/runtime"'
clojure_generate_runtime "$D/dhi" true nonroot "$D" >/dev/null
assert "no lein copies on DHI" '! grep -q "lein" <(grep "^COPY" "$D/dhi")'

D=$(project leinuber ' :uberjar-name "hello-standalone.jar"')
echo 'worker: lein run -m hello.worker' > "$D/Procfile"
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "lein Procfile with uberjar-name still builds the uberjar" 'instructions "$D/Dockerfile" | grep -q "^RUN lein uberjar "'

D=$(project slug '')
LEIN_INCLUDE_IN_SLUG=true USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "LEIN_INCLUDE_IN_SLUG keeps sources" '! grep -q "src/" "$D/Dockerfile"'
echo 'web: java -jar target/uberjar/leiningen-free.jar' > "$D/Procfile"
assert "lein only matched as a command" '! clojure_needs_lein_at_runtime "$D"'

D=$(project binbuild '')
mkdir -p "$D/bin"
echo 'clojure -T:build uber' > "$D/bin/build"
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "bin/build ignored when not executable" 'instructions "$D/Dockerfile" | grep -q "^RUN lein uberjar "'
chmod +x "$D/bin/build"
rm "$D/Dockerfile"
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "executable bin/build replaces lein" 'instructions "$D/Dockerfile" | grep -q "^RUN bin/build " && ! grep -q "lein uberjar" "$D/Dockerfile"'
assert "Clojure CLI installed for bin/build" 'grep -q "download.clojure.org/install/linux-install" "$D/Dockerfile"'
echo 'lein uberjar' > "$D/bin/build"
rm "$D/Dockerfile"
USE_CACHE_MOUNTS=false clojure_generate_builder "$D/Dockerfile" "$D" "" >/dev/null
assert "no Clojure CLI when bin/build does not use it" '! grep -q "download.clojure.org" "$D/Dockerfile"'

release_web() {
  "$ROOT_DIR/bin/release" "$1" | sed -n 's/^ *web: //p'
}

D=$(project rel1 ' :uberjar-name "hello-standalone.jar" :target-path "target/%s"')
assert "default web uses target/%s" '[ "$(release_web "$D")" = "java -jar target/uberjar/hello-standalone.jar" ]'
D=$(project rel2 ' :uberjar-name "hello-standalone.jar"')
assert "default web uses lein default target" '[ "$(release_web "$D")" = "java -jar target/hello-standalone.jar" ]'
D=$(project rel3 '')
assert "default web uses name and version" '[ "$(release_web "$D")" = "java -jar target/hello-0.1.0-standalone.jar" ]'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
