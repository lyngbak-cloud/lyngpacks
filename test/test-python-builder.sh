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
source "$ROOT_DIR/lib/python.sh"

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
  awk '{ if (sub(/\\$/, "")) { buf = buf $0 " " } else { print buf $0; buf = "" } }' "$1" | grep -v '^#' | grep -v '^$'
}

line_of() {
  instructions "$1" | grep -n -- "$2" | head -1 | cut -d: -f1
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
APT_EOL_FIX=true

project() {
  local name="$1"
  shift
  mkdir -p "$TMP/$name"
  while [ $# -gt 0 ]; do
    printf '%b' "$2" > "$TMP/$name/$1"
    shift 2
  done
}

generate() {
  local name="$1" mounts="$2" build_command="${3:-}" dhi="${4:-false}"
  local out="$TMP/$name.$mounts.$dhi"
  : > "$out"
  USE_CACHE_MOUNTS="$mounts" python_generate_builder "$out" "$TMP/$name" "$build_command"
  python_generate_runtime_base "$out" "python:3.13-slim" "$TMP/$name" "$dhi" nonroot
  python_generate_runtime "$out" "$dhi" nonroot "$TMP/$name"
  echo "$out"
}

project pip requirements.txt 'flask==3.0.0\n'
F=$(generate pip true)
assert "pip: venv and pip upgrade before the manifest copy" '[ "$(line_of "$F" "pip install --upgrade pip")" -lt "$(line_of "$F" "^COPY requirements.txt")" ]'
assert "pip: install before the source copy" '[ "$(line_of "$F" "pip install -r requirements.txt")" -lt "$(line_of "$F" "^COPY \. \.$")" ]'
assert "pip: cache mount on the upgrade and install" '[ "$(instructions "$F" | grep -c "^RUN --mount=type=cache,target=/root/.cache/pip")" -eq 2 ]'
assert "runtime: venv copied before the app" '[ "$(line_of "$F" "COPY --from=builder --chown=1000:1000 /opt/venv /opt/venv")" -lt "$(line_of "$F" "COPY --from=builder --chown=1000:1000 /build /app")" ]'
assert "runtime: environment before the app" '[ "$(line_of "$F" "ENV PYTHONPATH=/app")" -lt "$(line_of "$F" "/build /app")" ]'
assert "runtime: app copy is last" 'instructions "$F" | tail -1 | grep -q "/build /app$"'

F=$(generate pip false)
assert "no mounts: caches removed in the same step" '[ "$(instructions "$F" | grep -c "rm -rf /root/.cache")" -eq 2 ] && ! grep -q -- "--mount" "$F"'

run_step() {
  local f
  f=$(generate pip false "$1")
  (cd "$TMP/pip" && sh -c "$(instructions "$f" | grep "^RUN \. /opt/venv/bin/activate && $1 " | sed "s|^RUN \. /opt/venv/bin/activate && ||")")
}
assert "build command success passes the step" 'run_step true'
assert "build command failure fails the step" '! run_step false'

project django requirements.txt 'django==5.1\n' manage.py ''
mkdir -p "$TMP/stub"
printf '#!/bin/sh\n[ "$1" = "-c" ] && exit "${STUB_DJANGO:-0}"\nexit 1\n' > "$TMP/stub/python"
chmod +x "$TMP/stub/python"
collectstatic_step() {
  local f
  f=$(generate django false)
  (cd "$TMP/django" && env "$@" sh -c "$(instructions "$f" | grep "collectstatic" | sed -e "s|^RUN \. /opt/venv/bin/activate && ||" -e "s|/opt/venv/bin/python|$TMP/stub/python|g")")
}
assert "collectstatic failure fails the step" '! collectstatic_step STUB_DJANGO=0'
assert "DISABLE_COLLECTSTATIC skips collectstatic" 'collectstatic_step DISABLE_COLLECTSTATIC=1'
assert "DISABLE_COLLECTSTATIC=0 still runs collectstatic" '! collectstatic_step DISABLE_COLLECTSTATIC=0'
assert "collectstatic skipped without django" 'collectstatic_step STUB_DJANGO=1'
rm "$TMP/django/manage.py"
assert "collectstatic skipped without manage.py" 'collectstatic_step STUB_DJANGO=0'

project reqe requirements.txt 'flask==3.0.0\n-e .\n' pyproject.toml '[project]\nname="x"\n'
F=$(generate reqe true)
assert "pip -e .: source copied before the install" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "pip install -r requirements.txt")" ] && ! grep -q "^COPY requirements.txt" "$F"'
project reqr requirements.txt '-r requirements/base.txt\n'
assert "pip -r: source copied first" 'python_needs_full_source "$TMP/reqr" pip'
project reqpin requirements.txt 'flask==3.0.0\n# -e .\nrequests[socks]==2.32.3\n'
assert "pip plain pins: manifest first" '! python_needs_full_source "$TMP/reqpin" pip'
project reqpath requirements.txt './libs/foo\n'
assert "pip local path: source copied first" 'python_needs_full_source "$TMP/reqpath" pip'

project pyproj pyproject.toml '[project]\nname="x"\n'
F=$(generate pyproj true)
assert "pyproject only: pip install . after the source copy" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "pip install \.")" ]'

project poetry pyproject.toml '[project]\nname="x"\n' poetry.lock ''
F=$(generate poetry true)
assert "poetry: own pinned step outside the app venv" 'instructions "$F" | grep -q "^RUN --mount=type=cache,target=/root/.cache/pip,sharing=shared python -m venv /opt/poetry && /opt/poetry/bin/pip install poetry==$PYTHON_POETRY_VERSION$"'
assert "poetry: tool step before the manifest copy" '[ "$(line_of "$F" "poetry==")" -lt "$(line_of "$F" "^COPY requirements.txt")" ]'
assert "poetry: main group only, no root before the source" 'instructions "$F" | grep -q "poetry sync --only main --no-interaction --no-ansi --no-root$"'
assert "poetry: root installed after the source" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "poetry sync --only main --no-interaction --no-ansi *&&")" ]'
assert "poetry: pypoetry cache mounted" 'grep -q "target=/root/.cache/pypoetry" "$F"'
assert "poetry: not installed into the app venv" '! grep -q "/opt/venv/bin/pip install poetry\|^RUN .*&& pip install poetry" "$F"'
project poetrypath pyproject.toml '[tool.poetry.dependencies]\nlib = { path = "libs/lib" }\n' poetry.lock ''
assert "poetry path dependency: source copied first" 'python_needs_full_source "$TMP/poetrypath" poetry'

project pipenv Pipfile '[packages]\nflask = "==3.0.0"\n' Pipfile.lock '{}'
F=$(generate pipenv true)
assert "pipenv: own pinned step outside the app venv" 'instructions "$F" | grep -q "python -m venv /opt/pipenv && /opt/pipenv/bin/pip install pipenv==$PYTHON_PIPENV_VERSION$"'
assert "pipenv: deploy install before the source" '[ "$(line_of "$F" "pipenv install --deploy")" -lt "$(line_of "$F" "^COPY \. \.$")" ]'
assert "pipenv: pipenv cache mounted" 'grep -q "target=/root/.cache/pipenv" "$F"'
project pipenvpath Pipfile '[packages]\nmyapp = {path = ".", editable = true}\n'
assert "pipenv path dependency: source copied first" 'python_needs_full_source "$TMP/pipenvpath" pipenv'

project uv pyproject.toml '[project]\nname="x"\n' uv.lock ''
F=$(generate uv true)
assert "uv: pinned uv in its own step before the manifest" '[ "$(line_of "$F" "pip install uv==$PYTHON_UV_VERSION")" -lt "$(line_of "$F" "^COPY requirements.txt")" ] && ! instructions "$F" | grep "pip install uv" | grep -q "uv sync"'
assert "uv: dependencies without the project before the source" 'instructions "$F" | grep -q "uv sync --locked --no-default-groups --no-install-project$"'
assert "uv: project synced after the source" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "uv sync --locked --no-default-groups *&&")" ]'
assert "uv: link mode copy with cache mounts" 'grep -q "^ENV UV_LINK_MODE=copy$" "$F"'
assert "runtime: uv venv before the app, app excludes .venv" '[ "$(line_of "$F" "/app/.venv /app/.venv")" -lt "$(line_of "$F" "/build /app")" ] && grep -q "COPY --from=builder --chown=1000:1000 --exclude=.venv /build /app" "$F"'
F=$(generate uv false)
assert "uv no mounts: no link mode, caches removed" '! grep -q UV_LINK_MODE "$F" && grep -q "rm -rf /root/.cache" "$F"'

F=$(generate pip true "" true)
assert "dhi: no apt or user setup" '! grep -q "useradd\|apt-get" "$F"'
assert "dhi: venv before the app with the dhi owner" '[ "$(line_of "$F" "chown=nonroot:nonroot /opt/venv /opt/venv")" -lt "$(line_of "$F" "chown=nonroot:nonroot /build /app")" ]'

project none app.py 'print(1)\n'
F=$(generate none true)
assert "no manifest: no install step" '[ "$(instructions "$F" | grep -c "^RUN ")" -eq 3 ]'

DOCKER_PLATFORM=linux/amd64
sleep() { :; }
docker() { echo "$*" > "$TMP/docker-args"; echo x >> "$TMP/docker-calls"; [ -z "$FAKE_ERROR" ] || { echo "$FAKE_ERROR" >&2; return 1; }; echo "$FAKE_IMAGE"; }

FAKE_IMAGE='{"config":{"Env":["LANG=C.UTF-8","PYTHON_VERSION=3.12.8"]}}'
assert "previous version: single platform image" '[ "$(python_previous_version localhost:5000/ns/app:1-abc)" = 3.12 ]'
assert "previous version: reads the latest tag" 'grep -q "inspect localhost:5000/ns/app:latest " "$TMP/docker-args"'
FAKE_IMAGE='{"linux/amd64":{"config":{"Env":["PYTHON_VERSION=3.14.1"]}},"unknown/unknown":{}}'
assert "previous version: image index" '[ "$(python_previous_version r.io/app:1)" = 3.14 ]'
FAKE_IMAGE='{"config":{"Env":["NODE_VERSION=22.1.0"]}}'
assert "previous version: empty for another language" '[ -z "$(python_previous_version r.io/app:1)" ]'
: > "$TMP/docker-calls"; FAKE_ERROR='ERROR: r.io/app:latest: not found'
assert "previous version: empty for a new app, no retry" '[ -z "$(python_previous_version r.io/app:1)" ] && [ "$(grep -c x "$TMP/docker-calls")" -eq 1 ]'
: > "$TMP/docker-calls"; FAKE_ERROR='unexpected status from HEAD request to https://r.io/v2/app/manifests/latest: 503 Service Unavailable'
assert "previous version: retries a registry outage" '[ -z "$(python_previous_version r.io/app:1)" ] && [ "$(grep -c x "$TMP/docker-calls")" -eq 3 ]'
assert "previous version: warns when the lookup fails" 'python_previous_version r.io/app:1 2>&1 | grep -q "Cannot read"'
FAKE_ERROR='ERROR: r.io/app:latest: not found'
assert "previous version: no warning for a new app" '[ -z "$(python_previous_version r.io/app:1 2>&1)" ]'

assert "declared: plain requirements is not" '! PYTHON_VERSION= python_version_declared "$TMP/pip"'
project ranged pyproject.toml '[project]\nrequires-python = ">=3.11"\n'
assert "declared: requires-python is" 'PYTHON_VERSION= python_version_declared "$TMP/ranged"'
project pinned .python-version '3.12\n'
assert "declared: .python-version is" 'PYTHON_VERSION= python_version_declared "$TMP/pinned"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
