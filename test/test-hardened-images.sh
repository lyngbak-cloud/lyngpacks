#!/usr/bin/env bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASSED=0
FAILED=0

mkdir "$TMP/bin"
cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"imagetools inspect"*"/bun:1.5.0-dev"*) echo "ERROR: $4: not found" >&2; exit 1 ;;
  *"imagetools inspect"*) exit 1 ;;
esac
previous=""
for arg in "$@"; do
  [ "$previous" = "-f" ] && cp "$arg" "$DOCKERFILE_COPY"
  previous="$arg"
done
exit 0
EOF
chmod +x "$TMP/bin/docker"

check() {
  local name="$1" expected="$2"
  shift 2
  rm -f "$TMP/Dockerfile"
  env -i HOME="$TMP" PATH="$TMP/bin:$PATH" DOCKERFILE_COPY="$TMP/Dockerfile" BUILDPACK_DIR="$ROOT_DIR" \
    SOURCE_DIR="$TMP/app" OUTPUT_IMAGE=registry.invalid/app:1 PUSH_IMAGE=false USE_DHI=true "$@" \
    bash "$ROOT_DIR/bin/build" > "$TMP/log" 2>&1 < /dev/null || true
  if grep -qxF "$expected" "$TMP/Dockerfile" 2>/dev/null; then
    echo "PASSED $name"
    PASSED=$((PASSED + 1))
  else
    echo "FAILED $name"
    grep -E '^(FROM|CMD|ENTRYPOINT)' "$TMP/Dockerfile" 2>/dev/null || tail -5 "$TMP/log"
    FAILED=$((FAILED + 1))
  fi
}

app() {
  rm -rf "$TMP/app"
  mkdir "$TMP/app"
}

app
printf 'flask\ngunicorn\n' > "$TMP/app/requirements.txt"
printf 'from flask import Flask\napp = Flask(__name__)\n' > "$TMP/app/app.py"
check "gunicorn binds the port without a shell" 'CMD ["gunicorn","app:app","--bind","[::]:5000"]'
echo 'web: uvicorn app:app --port ${PORT:-8000}' > "$TMP/app/Procfile"
check "a Procfile port with a fallback is expanded" 'CMD ["uvicorn","app:app","--port","5000"]'

app
echo '{"scripts":{"start":"node server.js --port $PORT --name $PORTAL"}}' > "$TMP/app/package.json"
check "a port in the npm start script is expanded" 'CMD ["node","server.js","--port","5000","--name","$PORTAL"]'

app
echo '{}' > "$TMP/app/package.json"
touch "$TMP/app/bun.lock" "$TMP/app/index.ts"
echo 1.5.0 > "$TMP/app/.bun-version"
check "an unpublished Bun version uses the newest 1.x" 'FROM dhi.io/bun:1'
echo 1.4.2 > "$TMP/app/.bun-version"
check "a published Bun version is kept" 'FROM dhi.io/bun:1.4.2'

app
printf '[package]\nname = "demo"\nversion = "0.1.0"\n' > "$TMP/app/Cargo.toml"
mkdir "$TMP/app/src"
echo 'fn main() {}' > "$TMP/app/src/main.rs"
check "Rust builds get the find command" 'RUN apt-get update && apt-get install -y --no-install-recommends findutils \'
printf 'name = "demo"\nname = "pq-sys"\n' > "$TMP/app/Cargo.lock"
check "Diesel builds get the Postgres headers" 'RUN apt-get update && apt-get install -y --no-install-recommends findutils pkg-config libpq-dev \'
check "Diesel apps get the Postgres library" 'COPY --from=builder /opt/runtime-libs/ /usr/lib/'

app
echo 'psycopg2' > "$TMP/app/requirements.txt"
check "psycopg2 builds get a compiler and headers" 'RUN apt-get update && apt-get install -y --no-install-recommends build-essential pkg-config libpq-dev \'
check "psycopg2 apps get the Postgres library" 'COPY --from=builder /opt/runtime-libs/ /usr/lib/'

app
printf 'source "https://rubygems.org"\ngem "puma"\ngem "pg"\n' > "$TMP/app/Gemfile"
echo 'run ->(env) { [200, {}, ["ok"]] }' > "$TMP/app/config.ru"
check "Ruby collects what the Postgres library depends on" '    && for lib in $(ls /usr/lib/*/libpq.so.5 2>/dev/null); do \'
check "Ruby apps get the collected libraries" 'COPY --from=builder /opt/runtime-libs/ /usr/lib/'

app
echo 'uwsgi' > "$TMP/app/requirements.txt"
check "a failed Python install is tried again with a compiler" '    && apt-get update && apt-get install -y --no-install-recommends build-essential pkg-config \'
sed -n '/^RUN .*pip install -r/,/[^\\]$/p' "$TMP/Dockerfile" | sed '1s/^RUN //' > "$TMP/install.sh"
mkdir "$TMP/tools"
for tool in pip apt-get python; do
  printf '#!/bin/sh\necho "%s $1" >> "$CALLS"\n' "$tool" > "$TMP/tools/$tool"
done
echo '[ -e "$COMPILER" ]' >> "$TMP/tools/pip"
echo 'if [ "$1" = install ]; then touch "$COMPILER"; fi' >> "$TMP/tools/apt-get"
chmod +x "$TMP"/tools/*
sed -i.bak -e 's#\. /opt/venv/bin/activate#true#' -e 's#rm -rf /[^ ]*#true#g' -e 's#command -v gcc#test -e "$COMPILER"#' "$TMP/install.sh"

retry_case() {
  local name="$1" expected="$2" compiler="$3"
  rm -f "$TMP/calls" "$TMP/compiler"
  [ "$compiler" = present ] && touch "$TMP/compiler"
  CALLS="$TMP/calls" COMPILER="$TMP/compiler" PATH="$TMP/tools:$PATH" sh "$TMP/install.sh" > /dev/null 2>&1 || true
  if [ "$(grep -v '^python' "$TMP/calls" | tr '\n' ' ')" = "$expected" ]; then
    echo "PASSED $name"
    PASSED=$((PASSED + 1))
  else
    echo "FAILED $name: $(tr '\n' ' ' < "$TMP/calls")"
    FAILED=$((FAILED + 1))
  fi
}
retry_case "the retry installs the compiler first" "pip install apt-get update apt-get install pip install " missing
retry_case "no compiler is installed when the first install works" "pip install " present

echo "Results: $PASSED/$((PASSED + FAILED)) passed"
[ "$FAILED" -eq 0 ]
