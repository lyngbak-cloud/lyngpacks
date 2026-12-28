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
VENV="$TMP/venv"
mkdir -p "$VENV/bin" "$VENV/lib/python3.13/site-packages"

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
assert "runtime: gunicorn access log on by default" 'grep -q "^ENV GUNICORN_CMD_ARGS=\"--access-logfile -\"$" "$F"'
assert "pip: setuptools added after the install when missing" 'instructions "$F" | grep -q "pip install -r requirements.txt .*|| pip install setuptools==$PYTHON_SETUPTOOLS_VERSION"'
assert "runtime: app copy is last" 'instructions "$F" | tail -1 | grep -q "/build /app$"'

F=$(generate pip false)
assert "no mounts: caches removed in the same step" '[ "$(instructions "$F" | grep -c "rm -rf /root/.cache")" -eq 2 ] && ! grep -q -- "--mount" "$F"'

run_step() {
  local f
  f=$(generate pip false "$1")
  (cd "$TMP/pip" && sh -c "$(instructions "$f" | grep "^RUN \. /opt/venv/bin/activate && $1 " | sed -e "s|^RUN \. /opt/venv/bin/activate && ||" -e "s|/opt/venv|$VENV|g")")
}
assert "build command success passes the step" 'run_step true'
assert "build command failure fails the step" '! run_step false'

project django requirements.txt 'django==5.1\n' manage.py ''
cat > "$VENV/bin/python" <<'STUB'
#!/bin/sh
case "$2" in
  *django*) exit "${STUB_DJANGO:-0}" ;;
  *nltk*) echo "$*"; exit 0 ;;
esac
echo "$*"
exit 1
STUB
chmod +x "$VENV/bin/python"
collectstatic_step() {
  local f
  f=$(generate django false)
  (cd "$TMP/django" && env "$@" sh -c "$(instructions "$f" | grep "collectstatic" | sed -e "s|^RUN \. /opt/venv/bin/activate && ||" -e "s|/opt/venv|$VENV|g")" 2>&1)
}
assert "collectstatic failure fails the step" '! collectstatic_step STUB_DJANGO=0'
assert "DISABLE_COLLECTSTATIC skips collectstatic" 'collectstatic_step DISABLE_COLLECTSTATIC=1'
assert "DISABLE_COLLECTSTATIC=0 still runs collectstatic" '! collectstatic_step DISABLE_COLLECTSTATIC=0'
assert "collectstatic failure explains how to skip it" 'collectstatic_step STUB_DJANGO=0 | grep -q "set DISABLE_COLLECTSTATIC=1"'
mkdir -p "$TMP/django/a/b" "$TMP/django/web/x"
touch "$TMP/django/a/b/manage.py" "$TMP/django/web/manage.py"
assert "collectstatic prefers the root manage.py" 'collectstatic_step STUB_DJANGO=0 | grep -q "^manage.py collectstatic"'
assert "collectstatic skipped without django" 'collectstatic_step STUB_DJANGO=1'
rm "$TMP/django/manage.py"
assert "collectstatic uses the nearest nested manage.py" 'collectstatic_step STUB_DJANGO=0 | grep -q "^web/manage.py collectstatic"'
assert "collectstatic failure in a subdirectory does not fail the step" 'collectstatic_step STUB_DJANGO=0 >/dev/null'
rm -r "$TMP/django/a" "$TMP/django/web"
assert "collectstatic skipped without manage.py" 'collectstatic_step STUB_DJANGO=0'

project nltk requirements.txt 'nltk\n' nltk.txt 'punkt_tab\r\nstopwords\n'
assert "nltk.txt corpora are downloaded into the venv" 'instructions "$(generate nltk false)" | grep -q "nltk.downloader -d /opt/venv/nltk_data"'
project nonltk requirements.txt 'nltk\n' nltk.txt '\n'
assert "empty nltk.txt is ignored" '! grep -q "nltk.downloader" "$(generate nonltk false)"'

mkdir -p "$TMP/hooks/bin"
project hooks requirements.txt 'flask\n' bin/pre_compile 'true\n' bin/post_compile 'true\n'
F=$(generate hooks false)
assert "pre_compile runs between the source copy and the install" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "bin/pre_compile")" ] && [ "$(line_of "$F" "bin/pre_compile")" -lt "$(line_of "$F" "pip install -r")" ]'
assert "post_compile runs after collectstatic with the venv on PATH" 'instructions "$F" | grep -q "collectstatic.*PATH=\"/opt/venv/bin:\$PATH\" bin/post_compile"'
F=$(generate hooks false "make assets")
assert "post_compile runs after a build command" 'instructions "$F" | grep -q "make assets .*bin/post_compile"'
assert "no hooks without the files" '! grep -q "_compile" "$(generate pip false)"'

rewrite() { echo "$1" | sed -E "$PYTHON_EDITABLE_PATHS"; }
assert "editable paths: pth" '[ "$(rewrite /build/src)" = /app/src ] && [ "$(rewrite /build)" = /app ]'
assert "editable paths: finder mapping" '[ "$(rewrite "{'"'a': '/build/src/a', 'b': '/build/build/b'"'}")" = "{'"'a': '/app/src/a', 'b': '/app/build/b'"'}" ]'
assert "editable paths: unrelated paths" '[ "$(rewrite "/opt/build/x /builder/y")" = "/opt/build/x /builder/y" ]'
assert "editable paths: rewritten in the last step" 'instructions "$(generate pip false)" | grep "collectstatic" | grep -q "site-packages .*/build.*/app"'

apt_packages() { PYTHON_APT_PACKAGES=""; python_detect_dependencies "$TMP/$1"; echo "$PYTHON_APT_PACKAGES"; }
mkdir -p "$TMP/nested/requirements"
project nested requirements.txt '-r requirements/prod.txt\n' requirements/prod.txt 'psycopg2==2.9.9\n-r ./base.txt' requirements/base.txt '-r ../requirements/prod.txt\nlxml==5.0'
assert "system libraries from nested requirements" '[ "$(apt_packages nested)" = " libpq5 libxml2 libxslt1.1" ]'
project piplock Pipfile '[packages]\ndj = "*"\n[dev-packages]\nlxml = "*"\n' Pipfile.lock '{"default":{"psycopg2":{}},"develop":{"lxml":{}}}'
assert "system libraries from Pipfile.lock" '[ "$(apt_packages piplock)" = " libpq5" ]'
project pipnolock Pipfile '[packages]\nmysqlclient = "*"\n'
assert "system libraries from Pipfile" '[ "$(apt_packages pipnolock)" = " libmariadb3" ]'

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
assert "poetry: own pinned step outside the app venv" 'instructions "$F" | grep -q "^RUN --mount=type=cache,target=/root/.cache/pip,sharing=shared python -m venv /opt/poetry && /opt/poetry/bin/pip install .poetry<=$PYTHON_POETRY_VERSION.$"'
assert "poetry: tool step before the manifest copy" '[ "$(line_of "$F" "poetry<=")" -lt "$(line_of "$F" "^COPY requirements.txt")" ]'
assert "poetry: main group only, no root before the source" 'instructions "$F" | grep -q "poetry install --only main --no-interaction --no-ansi --no-root$"'
assert "poetry: root installed after the source" '[ "$(line_of "$F" "^COPY \. \.$")" -lt "$(line_of "$F" "poetry install --only main --no-interaction --no-ansi *&&")" ]'
assert "poetry: pypoetry cache mounted" 'grep -q "target=/root/.cache/pypoetry" "$F"'
assert "poetry: not installed into the app venv" '! grep -q "/opt/venv/bin/pip install poetry\|^RUN .*&& pip install poetry" "$F"'
project poetrypath pyproject.toml '[tool.poetry.dependencies]\nlib = { path = "libs/lib" }\n' poetry.lock ''
assert "poetry path dependency: source copied first" 'python_needs_full_source "$TMP/poetrypath" poetry'

project pipenv Pipfile '[packages]\nflask = "==3.0.0"\n' Pipfile.lock '{}'
F=$(generate pipenv true)
assert "pipenv: own pinned step outside the app venv" 'instructions "$F" | grep -q "python -m venv /opt/pipenv && /opt/pipenv/bin/pip install .pipenv<=$PYTHON_PIPENV_VERSION.$"'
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

project pipweb Pipfile '[packages]\ngunicorn = "*"\n' app.py 'app = Flask(__name__)\n'
assert "release: gunicorn found in Pipfile" '"$ROOT_DIR/bin/release" "$TMP/pipweb" | grep -q "web: gunicorn app:app"'
project pipasgi Pipfile '[packages]\nuvicorn = "*"\n' main.py 'app = FastAPI()\n'
assert "release: uvicorn found in Pipfile" '"$ROOT_DIR/bin/release" "$TMP/pipasgi" | grep -q "web: uvicorn main:app"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
