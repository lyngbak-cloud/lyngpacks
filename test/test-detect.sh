#!/usr/bin/env bash
# Test script for detect functionality

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TEST_DIR="$SCRIPT_DIR/fixtures"

# Colors for output
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test counter
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Test function
test_detect() {
  local test_name=$1
  local fixture_dir=$2
  local expected_exit=$3
  local expected_output=$4
  local exit_code=0

  TESTS_RUN=$((TESTS_RUN + 1))

  echo -n "Testing $test_name... "

  output=$("$ROOT_DIR/bin/detect" "$fixture_dir" 2>&1) || exit_code=$?

  if [ "$exit_code" -eq "$expected_exit" ]; then
    if [ -z "$expected_output" ] || echo "$output" | grep -q "$expected_output"; then
      echo -e "${GREEN}PASSED${NC}"
      TESTS_PASSED=$((TESTS_PASSED + 1))
      return 0
    fi
  fi

  echo -e "${RED}FAILED${NC}"
  echo "  Expected exit code: $expected_exit, got: $exit_code"
  if [ -n "$expected_output" ]; then
    echo "  Expected output to contain: $expected_output"
    echo "  Got: $output"
  fi
  TESTS_FAILED=$((TESTS_FAILED + 1))
  return 1
}

# Test detection with environment variables
test_detect_with_env() {
  local test_name=$1
  local fixture_dir=$2
  local expected_exit=$3
  local expected_output=$4
  shift 4
  local env_vars=("$@")

  TESTS_RUN=$((TESTS_RUN + 1))

  echo -n "Testing $test_name... "

  local exit_code=0
  output=$(env "${env_vars[@]}" "$ROOT_DIR/bin/detect" "$fixture_dir" 2>&1) || exit_code=$?

  if [ "$exit_code" -eq "$expected_exit" ]; then
    if [ -z "$expected_output" ] || echo "$output" | grep -q "$expected_output"; then
      echo -e "${GREEN}PASSED${NC}"
      TESTS_PASSED=$((TESTS_PASSED + 1))
      return 0
    fi
  fi

  echo -e "${RED}FAILED${NC}"
  echo "  Expected exit code: $expected_exit, got: $exit_code"
  if [ -n "$expected_output" ]; then
    echo "  Expected output to contain: $expected_output"
    echo "  Got: $output"
  fi
  TESTS_FAILED=$((TESTS_FAILED + 1))
  return 1
}

# Test version detection
test_version_detect() {
  local test_name=$1
  local fixture_dir=$2
  local language=$3
  local expected_version=$4

  TESTS_RUN=$((TESTS_RUN + 1))

  echo -n "Testing $test_name... "

  output=$(LANGUAGE="$language" "$ROOT_DIR/bin/detect-version" "$fixture_dir" 2>&1)

  if echo "$output" | grep -q "$expected_version"; then
    echo -e "${GREEN}PASSED${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
    return 0
  fi

  echo -e "${RED}FAILED${NC}"
  echo "  Expected version: $expected_version"
  echo "  Got: $output"
  TESTS_FAILED=$((TESTS_FAILED + 1))
  return 1
}

# Create test fixtures
test_version_exact() {
  local test_name=$1
  local language=$2
  local expected_version=$3
  local file=$4
  local content=$5
  local dir="$TEST_DIR/version-exact"

  TESTS_RUN=$((TESTS_RUN + 1))

  echo -n "Testing $test_name... "

  rm -rf "$dir"
  mkdir -p "$dir"
  printf '%b' "$content" > "$dir/$file"
  if [ -n "$6" ]; then
    mkdir -p "$(dirname "$dir/$6")"
    printf '%b' "$7" > "$dir/$6"
  fi
  if [ -n "$8" ]; then
    printf '%b' "$9" > "$dir/$8"
  fi

  output=$(LANGUAGE="$language" "$ROOT_DIR/bin/detect-version" "$dir" 2>&1) || true

  if [ "$output" = "$expected_version" ]; then
    echo -e "${GREEN}PASSED${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
    return 0
  fi

  echo -e "${RED}FAILED${NC}"
  echo "  Expected version: $expected_version"
  echo "  Got: $output"
  TESTS_FAILED=$((TESTS_FAILED + 1))
  return 1
}

setup_fixtures() {
  echo -e "${YELLOW}Setting up test fixtures...${NC}"
  mkdir -p "$TEST_DIR"

  # Node.js fixture
  mkdir -p "$TEST_DIR/nodejs-app"
  echo '{"name": "test", "engines": {"node": "20.x"}}' > "$TEST_DIR/nodejs-app/package.json"
  echo "22.16.0" > "$TEST_DIR/nodejs-app/.node-version"

  # Bun fixture
  mkdir -p "$TEST_DIR/bun-app"
  echo '{"name": "test-bun"}' > "$TEST_DIR/bun-app/package.json"
  touch "$TEST_DIR/bun-app/bun.lockb"
  echo "1.3.4" > "$TEST_DIR/bun-app/.bun-version"

  # Ruby fixture
  mkdir -p "$TEST_DIR/ruby-app"
  echo "gem 'rails'" > "$TEST_DIR/ruby-app/Gemfile"
  echo "3.4.4" > "$TEST_DIR/ruby-app/.ruby-version"

  # Python fixture
  mkdir -p "$TEST_DIR/python-app"
  echo "flask==2.0.0" > "$TEST_DIR/python-app/requirements.txt"
  echo "3.13.4" > "$TEST_DIR/python-app/.python-version"

  # Go fixture
  mkdir -p "$TEST_DIR/go-app"
  echo -e "module test\n\ngo 1.25" > "$TEST_DIR/go-app/go.mod"

  # Rust fixture
  mkdir -p "$TEST_DIR/rust-app"
  echo -e '[package]\nname = "test"\nversion = "0.1.0"' > "$TEST_DIR/rust-app/Cargo.toml"
  echo "1.90.0" > "$TEST_DIR/rust-app/rust-toolchain"
  mkdir -p "$TEST_DIR/rust-stable" "$TEST_DIR/rust-nightly" "$TEST_DIR/rust-toml" "$TEST_DIR/go-heroku" "$TEST_DIR/go-heroku-old"
  echo "stable" > "$TEST_DIR/rust-stable/rust-toolchain"
  printf '[toolchain]\nchannel = "nightly-2026-06-01"\n' > "$TEST_DIR/rust-nightly/rust-toolchain.toml"
  printf '[toolchain]\nchannel = "1.92"\n' > "$TEST_DIR/rust-toml/rust-toolchain"
  printf 'module test\n\n// +heroku goVersion go1.24\n\ngo 1.22\n' > "$TEST_DIR/go-heroku/go.mod"
  printf 'module test\n\n// +heroku goVersion go1.12\n\ngo 1.25.1\n' > "$TEST_DIR/go-heroku-old/go.mod"

  # Elixir fixture
  mkdir -p "$TEST_DIR/elixir-app"
  echo "defmodule Test.MixProject do" > "$TEST_DIR/elixir-app/mix.exs"
  echo "1.18.4" > "$TEST_DIR/elixir-app/.elixir-version"

  # Scala fixture
  mkdir -p "$TEST_DIR/scala-app"
  echo 'scalaVersion := "3.5.2"' > "$TEST_DIR/scala-app/build.sbt"
  echo "3.5.2" > "$TEST_DIR/scala-app/.scala-version"

  # Clojure fixtures
  mkdir -p "$TEST_DIR/clojure-app" "$TEST_DIR/clojure-deps-app"
  echo '(defproject hello "0.1.0")' > "$TEST_DIR/clojure-app/project.clj"
  echo '{:deps {org.clojure/clojure {:mvn/version "1.12.0"}}}' > "$TEST_DIR/clojure-deps-app/deps.edn"

  # Deno fixture
  mkdir -p "$TEST_DIR/deno-app"
  echo '{"tasks": {"start": "deno run main.ts"}}' > "$TEST_DIR/deno-app/deno.json"
  echo "2.6.1" > "$TEST_DIR/deno-app/.deno-version"

  # Kotlin fixture
  mkdir -p "$TEST_DIR/kotlin-app"
  echo 'plugins { kotlin("jvm") version "2.1.0" }' > "$TEST_DIR/kotlin-app/build.gradle.kts"
  echo "2.1.0" > "$TEST_DIR/kotlin-app/.kotlin-version"

  # Kotlin sources built by Maven (kotlin-maven-plugin), no Gradle files
  mkdir -p "$TEST_DIR/kotlin-maven-app/src/main/kotlin"
  echo '<project><artifactId>kotlin-maven-app</artifactId></project>' > "$TEST_DIR/kotlin-maven-app/pom.xml"
  echo 'fun main() {}' > "$TEST_DIR/kotlin-maven-app/src/main/kotlin/App.kt"

  # Dockerfile fixture (no other language files - pure Dockerfile project)
  mkdir -p "$TEST_DIR/dockerfile-app"
  echo "FROM alpine:3.21" > "$TEST_DIR/dockerfile-app/Dockerfile"
  echo "CMD echo hello" >> "$TEST_DIR/dockerfile-app/Dockerfile"

  # Compose fixture
  mkdir -p "$TEST_DIR/compose-app/api" "$TEST_DIR/compose-app/web"
  cat > "$TEST_DIR/compose-app/compose.yaml" <<EOF
services:
  api:
    build: ./api
  web:
    build:
      context: ./web
      dockerfile: Dockerfile
EOF
  echo "FROM node:22-slim" > "$TEST_DIR/compose-app/api/Dockerfile"
  echo "FROM node:22-slim" > "$TEST_DIR/compose-app/web/Dockerfile"

  # Monorepo fixture for PROJECT_PATH testing
  mkdir -p "$TEST_DIR/monorepo/services/api"
  echo '{"name": "api"}' > "$TEST_DIR/monorepo/services/api/package.json"
  mkdir -p "$TEST_DIR/monorepo/services/web"
  echo "FROM nginx" > "$TEST_DIR/monorepo/services/web/Dockerfile"

  # Unknown app (no recognizable files)
  mkdir -p "$TEST_DIR/unknown-app"
  echo "nothing" > "$TEST_DIR/unknown-app/README.md"
}

# Cleanup fixtures
cleanup_fixtures() {
  echo -e "${YELLOW}Cleaning up test fixtures...${NC}"
  rm -rf "$TEST_DIR"
}

# Run tests
run_tests() {
  echo -e "${YELLOW}Running detection tests...${NC}"

  # Detection tests
  test_detect "Deno detection" "$TEST_DIR/deno-app" 0 "Deno"
  test_detect "Bun detection" "$TEST_DIR/bun-app" 0 "Bun"
  test_detect "Node.js detection" "$TEST_DIR/nodejs-app" 0 "Node.js"
  test_detect "Ruby detection" "$TEST_DIR/ruby-app" 0 "Ruby"
  test_detect "Python detection" "$TEST_DIR/python-app" 0 "Python"
  test_detect "Go detection" "$TEST_DIR/go-app" 0 "Go"
  test_detect "Rust detection" "$TEST_DIR/rust-app" 0 "Rust"
  test_detect "Scala detection" "$TEST_DIR/scala-app" 0 "Scala"
  test_detect "Kotlin detection" "$TEST_DIR/kotlin-app" 0 "Kotlin"
  test_detect "Clojure detection" "$TEST_DIR/clojure-app" 0 "Clojure"
  test_detect "deps.edn without project.clj not detected" "$TEST_DIR/clojure-deps-app" 1 ""
  test_detect "Kotlin sources with Maven build" "$TEST_DIR/kotlin-maven-app" 0 "Java (Maven)"
  test_detect "Elixir detection" "$TEST_DIR/elixir-app" 0 "Elixir"
  test_detect "Dockerfile detection" "$TEST_DIR/dockerfile-app" 0 "Dockerfile"
  # Compose auto-detection disabled - use LANGUAGE=compose or COMPOSE_FILE env var
  # test_detect "Compose detection" "$TEST_DIR/compose-app" 0 "Compose"
  test_detect "Unknown app detection" "$TEST_DIR/unknown-app" 1 ""

  # PROJECT_PATH tests (monorepo support)
  echo ""
  echo -e "${YELLOW}Testing PROJECT_PATH support...${NC}"
  test_detect_with_env "PROJECT_PATH Node.js detection" "$TEST_DIR/monorepo" 0 "Node.js" "PROJECT_PATH=services/api"
  test_detect_with_env "PROJECT_PATH Dockerfile detection" "$TEST_DIR/monorepo" 0 "Dockerfile" "PROJECT_PATH=services/web"

  # DOCKERFILE_PATH tests
  echo ""
  echo -e "${YELLOW}Testing DOCKERFILE_PATH support...${NC}"
  test_detect_with_env "DOCKERFILE_PATH override" "$TEST_DIR/nodejs-app" 0 "Dockerfile" "DOCKERFILE_PATH=$TEST_DIR/dockerfile-app/Dockerfile"

  # COMPOSE_FILE tests
  echo ""
  echo -e "${YELLOW}Testing COMPOSE_FILE support...${NC}"
  test_detect_with_env "COMPOSE_FILE override" "$TEST_DIR/nodejs-app" 0 "Compose" "COMPOSE_FILE=$TEST_DIR/compose-app/compose.yaml"

  # Version detection tests
  test_version_detect "Node.js version from .node-version" "$TEST_DIR/nodejs-app" "nodejs" "22.16.0"
  test_version_detect "Bun version from .bun-version" "$TEST_DIR/bun-app" "bun" "1.3.4"
  test_version_detect "Deno version from .deno-version" "$TEST_DIR/deno-app" "deno" "2.6.1"
  test_version_detect "Ruby version from .ruby-version" "$TEST_DIR/ruby-app" "ruby" "3.4.4"
  test_version_detect "Python version from .python-version" "$TEST_DIR/python-app" "python" "3.13.4"
  test_version_detect "Go version from go.mod" "$TEST_DIR/go-app" "go" "1.25"
  test_version_detect "Rust version from rust-toolchain" "$TEST_DIR/rust-app" "rust" "1.90.0"
  test_version_detect "Rust stable channel uses the default image" "$TEST_DIR/rust-stable" "rust" "1.100.1"
  test_version_detect "Rust nightly in rust-toolchain.toml uses the default image" "$TEST_DIR/rust-nightly" "rust" "1.100.1"
  test_version_detect "Rust TOML in rust-toolchain" "$TEST_DIR/rust-toml" "rust" "1.92"
  test_version_detect "Go version from +heroku goVersion" "$TEST_DIR/go-heroku" "go" "1.24"
  test_version_detect "Go line wins over an older +heroku goVersion" "$TEST_DIR/go-heroku-old" "go" "1.25.1"
  GOVERSION=go1.26 test_version_detect "Go version from GOVERSION" "$TEST_DIR/go-app" "go" "1.26"
  test_version_detect "Scala version from .scala-version" "$TEST_DIR/scala-app" "scala" "3.5.2"
  test_version_detect "Kotlin version from .kotlin-version" "$TEST_DIR/kotlin-app" "kotlin" "2.1.0"
  test_version_detect "Elixir version from .elixir-version" "$TEST_DIR/elixir-app" "elixir" "1.18.4"

  # Node.js package manager detection tests
  echo ""
  echo -e "${YELLOW}Testing Node.js package manager detection...${NC}"
  # Create yarn project
  mkdir -p "$TEST_DIR/nodejs-yarn"
  echo '{"name": "test-yarn"}' > "$TEST_DIR/nodejs-yarn/package.json"
  touch "$TEST_DIR/nodejs-yarn/yarn.lock"
  test_detect "Node.js (yarn) detection" "$TEST_DIR/nodejs-yarn" 0 "Node.js (yarn)"

  # Create pnpm project
  mkdir -p "$TEST_DIR/nodejs-pnpm"
  echo '{"name": "test-pnpm"}' > "$TEST_DIR/nodejs-pnpm/package.json"
  touch "$TEST_DIR/nodejs-pnpm/pnpm-lock.yaml"
  test_detect "Node.js (pnpm) detection" "$TEST_DIR/nodejs-pnpm" 0 "Node.js (pnpm)"

  # Create npm project with packageManager field (Corepack)
  mkdir -p "$TEST_DIR/nodejs-corepack-yarn"
  echo '{"name": "test-corepack", "packageManager": "yarn@4.0.0"}' > "$TEST_DIR/nodejs-corepack-yarn/package.json"
  test_detect "Node.js (yarn) via packageManager" "$TEST_DIR/nodejs-corepack-yarn" 0 "Node.js (yarn)"

  # Test default versions when no version file exists
  echo ""
  echo -e "${YELLOW}Testing default versions...${NC}"
  test_version_detect "Node.js default version" "$TEST_DIR/unknown-app" "nodejs" "26"
  test_version_detect "Bun default version" "$TEST_DIR/unknown-app" "bun" "1.5.0"
  test_version_detect "Deno default version" "$TEST_DIR/unknown-app" "deno" "2.9.10"
  test_version_detect "Ruby default version" "$TEST_DIR/unknown-app" "ruby" "3.4.13"
  test_version_detect "Python default version" "$TEST_DIR/unknown-app" "python" "3.15"
  test_version_detect "Go default version" "$TEST_DIR/unknown-app" "go" "1.27"
  test_version_detect "Rust default version" "$TEST_DIR/unknown-app" "rust" "1.100.1"
  test_version_detect "Scala default version" "$TEST_DIR/unknown-app" "scala" "3.9.0"
  test_version_detect "Kotlin default version" "$TEST_DIR/unknown-app" "kotlin" "2.1.0"
  test_version_detect "Elixir default version" "$TEST_DIR/unknown-app" "elixir" "1.20.5"
  test_version_detect "PHP default version" "$TEST_DIR/unknown-app" "php" "8.5"

  echo -e "\n${YELLOW}Running version constraint tests...${NC}\n"

  export LYNGPACKS_VERSIONS_FILE="$TEST_DIR/versions.json"
  echo '{"nodejs":{"lines":["20","22","24"]},"python":{"lines":["3.11","3.12","3.13"]},"ruby":{"lines":["3.3","3.4","4.0"]},"php":{"lines":["8.2","8.3","8.4","9.0"]}}' > "$LYNGPACKS_VERSIONS_FILE"

  test_version_exact "Node.js two-bound range picks newest line inside it" "nodejs" "20" "package.json" '{"engines":{"node":">=18 <21"}}'
  test_version_exact "Node.js open range picks newest line" "nodejs" "24" "package.json" '{"engines":{"node":">=18"}}'
  test_version_exact "Node.js minimum with patch picks newest line" "nodejs" "24" "package.json" '{"engines":{"node":">=20.0.0"}}'
  test_version_exact "Node.js exclusive minimum" "nodejs" "24" "package.json" '{"engines":{"node":">22"}}'
  test_version_exact "Node.js inclusive maximum" "nodejs" "22" "package.json" '{"engines":{"node":"<=22"}}'
  test_version_exact "Node.js caret stays in its major" "nodejs" "20" "package.json" '{"engines":{"node":"^20.11.1"}}'
  test_version_exact "Node.js tilde stays in its minor" "nodejs" "20.11" "package.json" '{"engines":{"node":"~20.11.1"}}'
  test_version_exact "Node.js OR range" "nodejs" "20" "package.json" '{"engines":{"node":"18 || 20"}}'
  test_version_exact "Node.js OR of carets picks newest" "nodejs" "22" "package.json" '{"engines":{"node":"^18 || ^22"}}'
  test_version_exact "Node.js wildcard picks newest line" "nodejs" "24" "package.json" '{"engines":{"node":"*"}}'
  test_version_exact "Node.js range below every line picks its newest major" "nodejs" "18" "package.json" '{"engines":{"node":">=16 <19"}}'
  test_version_exact "Node.js range between unlisted lines" "nodejs" "18" "package.json" '{"engines":{"node":">=16 <=18"}}'
  test_version_exact "Node.js caret below every line" "nodejs" "18" "package.json" '{"engines":{"node":"^18.17.0"}}'
  test_version_exact "Node.js hyphen range" "nodejs" "22" "package.json" '{"engines":{"node":"20 - 22"}}'
  test_version_exact "Node.js minor wildcard" "nodejs" "22.11" "package.json" '{"engines":{"node":"22.11.x"}}'
  test_version_exact "Node.js equals operator" "nodejs" "22.11.0" "package.json" '{"engines":{"node":"=22.11.0"}}'
  test_version_exact "Node.js upper bound inside a line" "nodejs" "22.11" "package.json" '{"engines":{"node":">=22.0.0 <22.12.0"}}'
  test_version_exact "Node.js inclusive upper bound inside a line" "nodejs" "22.11.0" "package.json" '{"engines":{"node":">=20 <=22.11.0"}}'
  test_version_exact "Deno ignores the package version" "deno" "2.9.10" "deno.json" '{"version":"1.0.3"}'
  test_version_exact "Node.js major wildcard" "nodejs" "22" "package.json" '{"engines":{"node":"22.x"}}'
  test_version_exact "Node.js exact version stays exact" "nodejs" "22.11.0" "package.json" '{"engines":{"node":"22.11.0"}}'
  test_version_exact "Node.js bare major stays as written" "nodejs" "18" ".nvmrc" '18\n'
  test_version_exact "Node.js engines with dependency named node" "nodejs" "22" "package.json" '{"dependencies":{"node":"^18.2.0"},"engines":{"node":"22.x"}}'
  test_version_exact "Node.js lts alias" "nodejs" "lts" ".nvmrc" 'lts/*\n'
  test_version_exact "Node.js lts codename" "nodejs" "iron" ".nvmrc" 'lts/iron\n'
  test_version_exact "Python two-bound requires-python" "python" "3.12" "pyproject.toml" '[project]\nrequires-python = ">=3.10,<3.13"\n'
  test_version_exact "Python open requires-python picks newest line" "python" "3.13" "pyproject.toml" '[project]\nrequires-python = ">=3.9"\n'
  test_version_exact "Python compatible release with two parts" "python" "3.13" "pyproject.toml" '[project]\nrequires-python = "~=3.11"\n'
  test_version_exact "Python compatible release with three parts" "python" "3.11" "pyproject.toml" '[project]\nrequires-python = "~=3.11.2"\n'
  test_version_exact "Python equality wildcard" "python" "3.12" "pyproject.toml" '[project]\nrequires-python = "==3.12.*"\n'
  test_version_exact "Python range below every line keeps its lower bound" "python" "3.8" "pyproject.toml" '[project]\nrequires-python = ">=3.8,<3.10"\n'
  test_version_exact "Python runtime.txt comments are ignored" "python" "3.12.4" "runtime.txt" '# pinned\npython-3.12.4 # patch\n'
  test_version_exact "Python Poetry caret" "python" "3.13" "pyproject.toml" '[tool.poetry.dependencies]\npython = "^3.11"\n'
  test_version_exact "PHP single-pipe OR" "php" "8.4" "composer.json" '{"require":{"php":"^7.4|^8.0"}}'
  test_version_exact "PHP double-pipe OR" "php" "8.4" "composer.json" '{"require":{"php":"^8.1 || ^8.2"}}'
  test_version_exact "PHP minimum picks newest line" "php" "8.4" "composer.json" '{"require":{"php":">=8.1"}}'
  test_version_exact "PHP tilde with two parts" "php" "8.4" "composer.json" '{"require":{"php":"~8.2"}}'
  test_version_exact "PHP tilde with three parts" "php" "8.2" "composer.json" '{"require":{"php":"~8.2.0"}}'
  test_version_exact "PHP patch wildcard" "php" "8.4" "composer.json" '{"require":{"php":"8.4.*"}}'
  test_version_exact "Ruby pessimistic with three parts" "ruby" "3.3" "Gemfile" 'ruby "~> 3.3.0"\n'
  test_version_exact "Ruby pessimistic with two parts" "ruby" "3.4" "Gemfile" 'ruby "~> 3.3"\n'
  test_version_exact "Ruby open minimum stays in its major" "ruby" "3.4" "Gemfile" 'ruby ">= 3.2"\n'
  test_version_exact "Ruby open minimum on the new major" "ruby" "4.0" "Gemfile" 'ruby ">= 4.0"\n'
  test_version_exact "Ruby range uses the lockfile Ruby line" "ruby" "3.3" "Gemfile" 'ruby ">= 3.2"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n'
  test_version_exact "Ruby lockfile outside the range is ignored" "ruby" "3.4" "Gemfile" 'ruby ">= 3.4"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n'
  test_version_exact "Ruby exact Gemfile version beats the lockfile" "ruby" "3.3.5" "Gemfile" 'ruby "3.3.5"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.4.4p34\n\nBUNDLED WITH\n   2.6.7\n'
  test_version_exact "Ruby lockfile without a Gemfile version" "ruby" "3.3" "Gemfile" "gem 'rails'\n" "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n'
  test_version_exact "Ruby lockfile when the Gemfile uses a constant" "ruby" "3.3.6" "Gemfile" 'V = "3.3.6"\nruby V\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n'
  test_version_exact "Ruby lockfile for an unreadable version file" "ruby" "3.3.6" "Gemfile" 'ruby file: "mise.toml"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n'
  test_version_exact "Ruby version in parentheses" "ruby" "3.3.6" "Gemfile" 'ruby("3.3.6")\n'
  test_version_exact "Ruby indented version" "ruby" "3.3.6" "Gemfile" 'if true\n  ruby "3.3.6"\nend\n'
  test_version_exact "Ruby version with an equals sign" "ruby" "3.3.6" "Gemfile" 'ruby "= 3.3.6"\n'
  test_version_exact "Ruby two bounds" "ruby" "3.3" "Gemfile" 'ruby ">= 3.3", "< 3.4"\n'
  test_version_exact "Ruby unreadable version falls back to the default" "ruby" "3.4.13" "Gemfile" 'ruby V\n'
  test_version_exact "Ruby JRuby is rejected" "ruby" "Ruby engine 'jruby' is not supported. Use standard Ruby (MRI) or build with a Dockerfile." "Gemfile" 'ruby "3.1.4", engine: "jruby", engine_version: "9.4.9.0"\n'
  test_version_exact "Ruby .ruby-version comment and gemset" "ruby" "3.3.6" ".ruby-version" 'ruby-3.3.6@app # prod\n'
  test_version_exact "Ruby stale .ruby-version loses to the lockfile" "ruby" "3.4.1" "Gemfile" 'ruby "3.4.1"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.4.1p0\n\nBUNDLED WITH\n   2.5.6\n' ".ruby-version" '3.3.0\n'
  test_version_exact "Ruby newer patch in .ruby-version is kept" "ruby" "3.3.8" "Gemfile" 'ruby ">= 3.2"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.6p108\n\nBUNDLED WITH\n   2.5.6\n' ".ruby-version" '3.3.8\n'
  test_version_exact "Ruby newer line in .ruby-version is kept" "ruby" "3.4.5" "Gemfile" 'gem "rack"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.1p0\n\nBUNDLED WITH\n   2.5.6\n' ".ruby-version" '3.4.5\n'
  test_version_exact "Ruby newer .ruby-version outside the Gemfile range is ignored" "ruby" "3.3" "Gemfile" 'ruby "~> 3.3.0"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.3.1p0\n\nBUNDLED WITH\n   2.5.6\n' ".ruby-version" '3.4.5\n'
  test_version_exact "Ruby stale lockfile loses to a .ruby-version the Gemfile requires" "ruby" "3.4.5" "Gemfile" 'ruby file: ".ruby-version"\n' "Gemfile.lock" 'GEM\n\nRUBY VERSION\n   ruby 3.4.1p0\n\nBUNDLED WITH\n   2.5.6\n' ".ruby-version" '3.4.5\n'
  test_version_exact "PHP open minimum stays in its major" "php" "8.4" "composer.json" '{"require":{"php":">=8.2"}}'
  test_version_exact "PHP explicit upper bound may cross a major" "php" "9.0" "composer.json" '{"require":{"php":">=8.2 <10"}}'
  test_version_exact "PHP version outside require is ignored" "php" "8.4" "composer.json" '{\n"require":{\n"php":"^8.2"\n},\n"config":{"platform":{\n"php":"8.3.10"\n}}\n}'
  test_version_exact "PHP range follows the locked packages" "php" "8.3" "composer.json" '{"require":{"php":"^8.2"}}' "composer.lock" '{"packages":[{"require":{"php":">=7.4.0 <8.4.0"}},{"require":[]},{"require":{"php":"~8.2.0 || ~8.3.0"}}],"packages-dev":[{"require":{"php":"~8.2.0"}}]}'
  test_version_exact "PHP locked packages that fit no line are ignored" "php" $'       No supported PHP version satisfies every package in composer.lock. Using PHP 8.4\n8.4' "composer.json" '{"require":{"php":"^8.2"}}' "composer.lock" '{"packages":[{"require":{"php":"^7.4"}}]}'
  test_version_exact "PHP exact version beats the lockfile" "php" "8.4.12" "composer.json" '{"require":{"php":"8.4.12"}}' "composer.lock" '{"packages":[{"require":{"php":"~8.3.0"}}]}'
  test_version_exact "PHP without require.php follows the locked packages" "php" "8.3" "composer.json" '{"require":{}}' "composer.lock" '{"packages":[{"require":{"php":"~8.3.0"}}]}'
  echo '{"php":{"lines":["8.3","8.4","8.5"]}}' > "$TEST_DIR/versions-no82.json"
  LYNGPACKS_VERSIONS_FILE="$TEST_DIR/versions-no82.json" test_version_exact "PHP limited to a retired line gets it" "php" "8.2" "composer.json" '{"require":{"php":"~8.1.0 || ~8.2.0"}}'
  test_version_exact "Python open minimum below every line picks the lowest major that has one" "python" "3.13" "pyproject.toml" '[project]\nrequires-python = ">=2.7"\n'
  export PREVIOUS_VERSION="3.12"
  test_version_exact "Python without a version keeps the last build's line" "python" "3.12" "requirements.txt" 'flask\n'
  test_version_exact "Python range keeps the last build's line" "python" "3.12" "pyproject.toml" '[project]\nrequires-python = ">=3.11"\n'
  test_version_exact "Python uv.lock range keeps the last build's line" "python" "3.12" "uv.lock" 'requires-python = ">=3.11"\n'
  test_version_exact "Python range that excludes the last build's line moves on" "python" "3.13" "pyproject.toml" '[project]\nrequires-python = ">=3.13"\n'
  test_version_exact "Python explicit version beats the last build's line" "python" "3.13" ".python-version" '3.13\n'
  PREVIOUS_VERSION="8.3" test_version_exact "PHP without a version keeps the last build's line" "php" "8.3" "composer.json" '{"require":{}}' "composer.lock" '{"packages":[{"require":{"php":"^8.1"}}]}'
  test_version_exact "Python range that excludes the last build's line with != moves on" "python" "3.13" "pyproject.toml" '[project]\nrequires-python = ">=3.11,!=3.12.*"\n'
  test_version_exact "Python != on a patch release keeps the line" "python" "3.12" "pyproject.toml" '[project]\nrequires-python = ">=3.11,!=3.12.4"\n'
  test_version_exact "Python Pipfile version beats the last build's line" "python" "3.11" "Pipfile" '[requires]\npython_version = "3.11"\n'
  test_version_exact "Python Pipfile full version is preferred" "python" "3.11.9" "Pipfile" "[requires]\npython_version = '3.11'\npython_full_version = '3.11.9'\n"
  test_version_exact "Python Pipfile wildcard is ignored" "python" "3.12" "Pipfile" '[requires]\npython_version = "*"\n'
  test_version_exact "Python runtime.txt with only a comment is ignored" "python" "3.12" "runtime.txt" '# none\n'
  test_version_exact "Python Pipfile.lock version is preferred to Pipfile" "python" "3.13" "Pipfile" '[requires]\npython_version = "3.11"\n' "Pipfile.lock" '{"_meta":{"requires":{"python_version":"3.13"}}}'
  test_version_exact "Python Pipfile.lock full version is preferred" "python" "3.13.2" "Pipfile" '[requires]\npython_version = "3.11"\n' "Pipfile.lock" '{"_meta":{"requires":{"python_version":"3.13","python_full_version":"3.13.2"}}}'
  test_version_exact "Python invalid Pipfile.lock falls back to Pipfile" "python" "3.11" "Pipfile" '[requires]\npython_version = "3.11"\n' "Pipfile.lock" 'not json'
  test_version_exact "Python Pipfile is ignored when pip is used" "python" "3.12" "Pipfile" '[requires]\npython_version = "3.11"\n' "requirements.txt" 'flask\n'
  unset PREVIOUS_VERSION
  test_version_exact "Ruby exact version stays exact" "ruby" "3.3.5" "Gemfile" 'ruby "3.3.5"\n'

  export LYNGPACKS_VERSIONS_FILE="$TEST_DIR/missing.json"
  test_version_exact "Range without a versions file keeps its lower bound" "nodejs" "18" "package.json" '{"engines":{"node":">=18"}}'
  export LYNGPACKS_VERSIONS_FILE="$TEST_DIR/versions.json"
  test_version_exact "Java distribution prefix" "java" "21" "system.properties" 'java.runtime.version=zulu-21\n'
  test_version_exact ".NET SDK pin stays exact" "dotnet" "8.0.404" "global.json" '{"sdk":{"version":"8.0.404"}}'
  test_version_exact ".NET SDK pin uses the runtime line" "dotnet-runtime" "8.0" "global.json" '{"sdk":{"version":"8.0.404"}}'
  test_version_exact ".NET preview SDK uses the runtime line" "dotnet-runtime" "10.0" "global.json" '{"sdk":{"version":"10.0.100-rc.1.25451.107"}}'
  test_version_exact ".NET runtime follows an older target framework" "dotnet-runtime" "8.0" "global.json" '{"sdk":{"version":"10.0.100"}}' "a.csproj" '<TargetFramework>net8.0</TargetFramework>'
  test_version_exact ".NET rollForward within a line" "dotnet" "8.0" "global.json" '{"sdk":{"version":"8.0.110","rollForward":"latestFeature"}}'
  test_version_exact ".NET rollForward across majors reaches the target framework" "dotnet" "10.0" "global.json" '{"sdk":{"version":"8.0.110","rollForward":"latestMajor"}}' "a.csproj" '<TargetFramework>net10.0</TargetFramework>'
  test_version_exact ".NET ignores .NET Framework targets" "dotnet" "8.0" "a.csproj" '<TargetFrameworks>net8.0;net472</TargetFrameworks>'
  test_version_exact ".NET compares target frameworks numerically" "dotnet" "10.0" "a.csproj" '<TargetFrameworks>net10.0;net9.0</TargetFrameworks>'
  test_version_exact ".NET target framework from Directory.Build.props" "dotnet" "8.0" "Directory.Build.props" '<TargetFramework>net8.0</TargetFramework>' "a.csproj" '<Project Sdk="Microsoft.NET.Sdk.Web"/>'
  test_version_exact ".NET conditional target framework in Directory.Build.props" "dotnet" "9.0" "Directory.Build.props" "<TargetFramework Condition=\"'\$(TargetFramework)' == ''\">net9.0</TargetFramework>" "a.csproj" '<Project/>'
  test_version_exact ".NET project beats Directory.Build.props" "dotnet" "9.0" "Directory.Build.props" '<TargetFramework>net10.0</TargetFramework>' "a.csproj" '<TargetFramework>net9.0</TargetFramework>'
  mkdir -p "$TEST_DIR/dotnet-nested/src/Web"
  echo '<TargetFramework>net8.0</TargetFramework>' > "$TEST_DIR/dotnet-nested/Directory.Build.props"
  echo '<Project/>' > "$TEST_DIR/dotnet-nested/src/Web/Web.csproj"
  test_version_detect ".NET Directory.Build.props above a nested project" "$TEST_DIR/dotnet-nested" "dotnet" "^8.0$"
  test_version_exact "Elixir version from elixir_buildpack.config" "elixir" "1.15.7-otp-26" "elixir_buildpack.config" '# versions\nelixir_version=1.15.7\nerlang_version=26.2\nhook_compile="exit 1"\n'
  test_version_exact "Elixir version file beats elixir_buildpack.config" "elixir" "1.17.3" ".elixir-version" '1.17.3\n' "elixir_buildpack.config" 'elixir_version=1.15.7\n'
  test_version_exact "Elixir config is not executed" "elixir" "1.20.5" "elixir_buildpack.config" 'elixir_version=$(echo 1.2.3)\n'
  test_version_exact "Elixir pairs with the declared OTP" "elixir" "1.17.3-otp-26" ".tool-versions" 'erlang 26.2.5\nelixir 1.17.3\n'
  test_version_exact "Elixir keeps an OTP suffix" "elixir" "1.17.3-otp-25" ".tool-versions" 'erlang 26.2.5\nelixir 1.17.3-otp-25\n'
  test_version_exact "Elixir default satisfies the requirement" "elixir" "1.20.5" "mix.exs" '[app: :a, elixir: "~> 1.14"]\n'
  test_version_exact "Elixir patch requirement" "elixir" "1.18" "mix.exs" '[app: :a, elixir: "~> 1.18.0"]\n'
  test_version_exact "Elixir bounded requirement" "elixir" "1.18" "mix.exs" '[elixir: ">= 1.15.0 and < 1.19.0"]\n'
  test_version_exact "Elixir alternative requirements" "elixir" "1.18" "mix.exs" '[elixir: "~> 1.16.0 or ~> 1.18.0"]\n'
  test_version_exact "Elixir exact requirement" "elixir" "1.17.3" "mix.exs" '[elixir: "== 1.17.3"]\n'
  test_version_exact "Elixir requirement newer than the default" "elixir" "1.21" "mix.exs" '[elixir: "~> 1.21"]\n'
  export PREVIOUS_VERSION="1.18.4-otp-28"
  test_version_exact "Elixir without a version keeps the last build's" "elixir" "1.18.4-otp-28" "mix.exs" '[app: :a]\n'
  test_version_exact "Elixir requirement keeps the last build's version" "elixir" "1.18.4-otp-28" "mix.exs" '[elixir: "~> 1.14"]\n'
  test_version_exact "Elixir requirement above the last build's version moves on" "elixir" "1.20.5" "mix.exs" '[elixir: "~> 1.19"]\n'
  test_version_exact "Elixir requirement compares patch versions" "elixir" "1.18" "mix.exs" '[elixir: "~> 1.18.5"]\n'
  test_version_exact "Elixir declared OTP replaces the last build's" "elixir" "1.18.4-otp-27" "mix.exs" '[elixir: "~> 1.14"]\n' ".tool-versions" 'erlang 27.1\n'
  unset PREVIOUS_VERSION
  test_version_exact "JDK: exact version gives the major" "java" "21" "system.properties" 'java.runtime.version=21.0.13\n'
  test_version_exact "JDK: 1.8" "java" "8" "system.properties" 'java.runtime.version=1.8\n'
  test_version_exact "JDK: space separator" "java" "17" "system.properties" 'java.runtime.version 17\n'
  test_version_exact "JDK: jenv version file" "java" "17" ".java-version" 'openjdk64-17.0.1\n'
  test_version_exact "JDK: pom property reference" "java" "17" "pom.xml" '<maven.compiler.release>${java.version}</maven.compiler.release>\n<java.version>17</java.version>\n'
  test_version_exact "JDK: pom compiler target" "java" "17" "pom.xml" '<maven.compiler.source>17</maven.compiler.source>\n<maven.compiler.target>17</maven.compiler.target>\n'
  test_version_exact "JDK: old pom compiler target keeps the default" "java" "25" "pom.xml" '<maven.compiler.target>8</maven.compiler.target>\n'
  test_version_exact "JDK: Gradle toolchain" "java" "17" "build.gradle" 'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }\n'
  test_version_exact "JDK: test launcher is not a toolchain" "java" "25" "build.gradle" 'javaLauncher = javaToolchains.launcherFor {\n languageVersion = JavaLanguageVersion.of(11)\n}\n'
  test_version_exact "JDK: auto-provisioned toolchain keeps the default" "java" "25" "build.gradle" 'languageVersion = JavaLanguageVersion.of(17)\n' "settings.gradle" 'id "org.gradle.toolchains.foojay-resolver-convention"\n'
  test_version_exact "JDK: Gradle wrapper before 9.1" "java" "21" "build.gradle" "" "gradle/wrapper/gradle-wrapper.properties" 'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.14.3-bin.zip\n'
  test_version_exact "JDK: Gradle wrapper 9.1" "java" "25" "build.gradle" "" "gradle/wrapper/gradle-wrapper.properties" 'distributionUrl=https\\://services.gradle.org/distributions/gradle-9.1.0-bin.zip\n'
  test_version_exact "JDK: Kotlin default" "kotlin-jdk" "21" "build.gradle.kts" ""
  test_version_exact "JDK: Kotlin jvmToolchain" "kotlin-jdk" "25" "build.gradle.kts" 'kotlin { jvmToolchain(25) }\n'
  test_version_exact "JDK: sbt ignores a pom" "jdk" "25" "pom.xml" '<java.version>8</java.version>\n'
  test_version_exact "JDK: sbt reads system.properties 1.8" "jdk" "8" "system.properties" 'java.runtime.version=1.8\n'
  test_version_exact "Ruby version from Gemfile file directive" "ruby" "3.3.1" "Gemfile" 'ruby file: ".tool-versions"\n' ".tool-versions" 'nodejs 20.11.0\nruby 3.3.1\n'
}

# Main
main() {
  echo -e "${YELLOW}lyngpacks Detect Test Suite${NC}\n"

  setup_fixtures
  run_tests
  cleanup_fixtures

  echo ""
  echo -e "${YELLOW}Test Results:${NC}"
  echo "  Tests run: $TESTS_RUN"
  echo -e "  ${GREEN}Passed: $TESTS_PASSED${NC}"

  if [ $TESTS_FAILED -gt 0 ]; then
    echo -e "  ${RED}Failed: $TESTS_FAILED${NC}"
    exit 1
  else
    echo -e "\n${GREEN}All tests passed!${NC}"
    exit 0
  fi
}

main
