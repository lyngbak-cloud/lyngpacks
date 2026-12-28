#!/usr/bin/env bash
# Tests for build-var name validation.
#
# Contract (see docs/configuration/environment-variables.mdx): only keys that
# are POSIX environment-variable identifiers (IEEE Std 1003.1 §8.1 -> the same
# rule Docker enforces on `ARG`/`ENV`) may be projected as Docker build args /
# `ARG` lines. Runtime-only settings with dotted names (e.g. the Elasticsearch
# `discovery.seed_hosts` style) are valid container env vars but are NOT valid
# build args, so they must be skipped from the build-arg projection -- otherwise
# they emit `ARG discovery.seed_hosts`, which is an invalid Dockerfile
# instruction and fails the build.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Load the real helper from the shared lib.
source "$ROOT_DIR/lib/common.sh"

assert() {
  local test_name="$1"
  local condition="$2"
  local detail="$3"
  TESTS_RUN=$((TESTS_RUN + 1))
  echo -n "Testing $test_name... "
  if eval "$condition"; then
    echo -e "${GREEN}PASSED${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    echo -e "${RED}FAILED${NC}"
    [ -n "$detail" ] && echo "  $detail"
    TESTS_FAILED=$((TESTS_FAILED + 1))
  fi
}

# --- predicate: POSIX env-var / Docker ARG identifier rule ---
assert "accepts UPPER_SNAKE"        'is_valid_build_arg_name NODE_ENV'
assert "accepts leading underscore" 'is_valid_build_arg_name _PRIVATE'
assert "accepts lower + digits"     'is_valid_build_arg_name port5000'
assert "rejects dotted key"         '! is_valid_build_arg_name discovery.seed_hosts'
assert "rejects hyphen"             '! is_valid_build_arg_name my-var'
assert "rejects leading digit"      '! is_valid_build_arg_name 9lives'
assert "rejects empty"              '! is_valid_build_arg_name ""'

eval "$(sed -n '/^import_build_options()/,/^}/p' "$ROOT_DIR/bin/build")"
options() { (unset GRADLE_TASK GO_BUILD_FLAGS NODE_VERSION; [ -z "$2" ] || export GRADLE_TASK="$2"; BUILD_VARS="$1" import_build_options; echo "$GRADLE_TASK|$GO_BUILD_FLAGS|$NODE_VERSION"); }
assert "build options come from BUILD_VARS" '[ "$(options "{\"BUILD_VAR_GRADLE_TASK\":\"clean shadowJar\",\"GO_BUILD_FLAGS\":\"-tags=a=b\"}")" = "clean shadowJar|-tags=a=b|" ]'
assert "a direct build option wins over BUILD_VARS" '[ "$(options "{\"BUILD_VAR_GRADLE_TASK\":\"a\"}" b)" = "b||" ]'
assert "versions are not taken from BUILD_VARS" '[ "$(options "{\"BUILD_VAR_NODE_VERSION\":\"18\"}")" = "||" ]'
assert "missing or invalid BUILD_VARS is ignored" '[ "$(options "")$(options "x")" = "||||" ]'

# --- regression: the guard's deps come from lib/common.sh, so the call site
# must run AFTER the source line. When it ran before (call ~line 216, source
# ~line 373), is_valid_build_arg_name/warning were undefined at call time:
# every key returned 127 from the not-found check and ALL build args were
# silently dropped ("is_valid_build_arg_name: command not found" in builds). ---
call_line=$(grep -n '^build_arg_flags_from_build_vars$' "$ROOT_DIR/bin/build" | head -1 | cut -d: -f1)
source_line=$(grep -n 'source .*lib/common\.sh' "$ROOT_DIR/bin/build" | head -1 | cut -d: -f1)
assert "build-vars call runs after lib/common.sh is sourced" \
  '[ -n "$call_line" ] && [ -n "$source_line" ] && [ "$call_line" -gt "$source_line" ]' \
  "call at line ${call_line:-?}, common.sh sourced at line ${source_line:-?}"

# --- integration: build_arg_flags_from_build_vars() skips invalid keys ---
# Exercise the real implementation extracted from bin/build (same technique as
# test-generate-secret.sh) so the guard is proven at the actual call site.
if command -v jq >/dev/null 2>&1; then
  FN_SRC=$(sed -n '/^build_arg_flags_from_build_vars()/,/^}/p' "$ROOT_DIR/bin/build")
  if [ -z "$FN_SRC" ]; then
    echo -e "${RED}FAILED${NC}: could not extract build_arg_flags_from_build_vars() from bin/build"
    exit 1
  fi
  eval "$FN_SRC"

  BUILD_VARS='{"BUILD_VAR_NODE_ENV":"production","BUILD_VAR_discovery.seed_hosts":"a,b,c"}'
  build_arg_flags_from_build_vars
  flags="${BUILD_ARGS[*]}"

  assert "keeps valid build arg"  '[[ "$flags" == *"NODE_ENV=production"* ]]' "flags=$flags"
  assert "drops dotted build arg" '[[ "$flags" != *"discovery.seed_hosts"* ]]' "flags=$flags"

  FILTER_SRC=$(sed -n '/^filter_buildx_output()/,/^}/p' "$ROOT_DIR/bin/build")
  eval "$FILTER_SRC"
  BUILD_VARS='{"BUILD_VAR_DEPLOY_KEY":"-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAE\nQyNTUxOQAAACBmYWtlZmFrZWZha2VmYWtl\n-----END OPENSSH PRIVATE KEY-----\n","BUILD_VAR_NODE_ENV":"production"}'
  build_arg_flags_from_build_vars
  masked=$(printf '%s\n' '#11 [deps 4/4] RUN if [ -z "-----BEGIN OPENSSH PRIVATE KEY-----' 'b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAE' 'QyNTUxOQAAACBmYWtlZmFrZWZha2VmYWtl' '-----END OPENSSH PRIVATE KEY-----" ]; then exit 1; fi' 'NODE_ENV=production' | filter_buildx_output)
  assert "masks every line of a multi-line secret" '[[ "$masked" != *"b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAE"* && "$masked" != *"QyNTUxOQAAACBmYWtlZmFrZWZha2VmYWtl"* && "$masked" != *"BEGIN OPENSSH"* ]]' "masked=$masked"
  assert "leaves non-secret values readable" '[[ "$masked" == *"NODE_ENV=production"* ]]' "masked=$masked"

  map_args=$(printf '%s' '{"A":"1","FROMENV":null,"N":2}' | compose_build_arg_entries | tr '\0' '|')
  list_args=$(printf '%s' '["LISTED=one","FROMENV","EQ=a=b","EMPTY="]' | compose_build_arg_entries | tr '\0' '|')
  assert "compose map args"                   '[ "$map_args" = "A=1|N=2|" ]' "got=$map_args"
  assert "compose list args"                  '[ "$list_args" = "LISTED=one|EQ=a=b|EMPTY=|" ]' "got=$list_args"
else
  echo "  (skipping jq integration tests: jq not found)"
fi

assert "compose builds start from BUILD_VARS args" \
  'grep -q '"'"'BUILD_ARGS=("${BUILD_VAR_ARGS\[@\]}")'"'"' "$ROOT_DIR/bin/build"'
assert "user Dockerfile is built in place" \
  '! grep -q -- '"'"'-f Dockerfile '"'"' "$ROOT_DIR/bin/build"'

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ] || exit 1
