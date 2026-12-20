#!/usr/bin/env bash
set -uo pipefail

# Tests that the release benchmarks run the reviewed commit of
# maximhq/bifrost-benchmarking and nothing newer: both checkouts in
# release-pipeline.yml name one fixed commit, and cost-accuracy-test.sh and
# load-test.sh, when run in CI, refuse a checkout at any other commit and never
# pull or clone that repository.
#
# Assumed interface: the workflow passes the reviewed commit to both scripts as
# BENCHMARK_SHA; in CI (CI or GITHUB_ACTIONS set) a script fails before building
# anything when BENCHMARK_DIR is missing or its HEAD is not BENCHMARK_SHA.
#
# The scripts run from a copy of the scripts directory under a throwaway root,
# with stub docker, go and vegeta on PATH and git wrapped to record every call
# and refuse clone, pull and fetch,
# so nothing is built, started or fetched.
#
# Usage: ./benchmark-pin.test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
REAL_GIT="$(command -v git)"
G=("$REAL_GIT" -c user.name=t -c user.email=t@example.com)

passed=0
failed=0
ok() { echo "  ok - $1"; passed=$((passed + 1)); }
fail() { echo "FAIL: $1" >&2; failed=$((failed + 1)); }

# --- workflow pin -----------------------------------------------------------------------
pin="$(python3 - "$ROOT/.github/workflows/release-pipeline.yml" <<'PY'
import re, sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
refs, envs = [], []
for name, job in jobs.items():
    steps = job.get("steps") or []
    for s in steps:
        w = s.get("with") or {}
        if w.get("repository") == "maximhq/bifrost-benchmarking":
            refs.append(str(w.get("ref", "")))
    for s in steps:
        run = str(s.get("run", ""))
        if "cost-accuracy-test.sh" in run or "load-test.sh" in run:
            envs.append(str({**(job.get("env") or {}), **(s.get("env") or {})}.get("BENCHMARK_SHA", "")))
# "|" separates the refs: an expression such as ${{ env.X }} holds spaces.
print("|".join(refs))
print("set" if envs and all(envs) else "unset:" + ",".join(e or "<empty>" for e in envs))
PY
)"
refs="$(sed -n 1p <<<"$pin")"
envs="$(sed -n 2p <<<"$pin")"
IFS='|' read -r -a ref_list <<<"$refs"
if [[ "${#ref_list[@]}" -ge 2 ]] && [[ "$(printf '%s\n' "${ref_list[@]}" | sort -u | wc -l)" -eq 1 ]] && [[ "${ref_list[0]}" =~ (^[0-9a-f]{40}$|BENCHMARK_SHA) ]]; then
  ok "both bifrost-benchmarking checkouts name one fixed commit"
else
  fail "bifrost-benchmarking checkouts are not pinned to one commit: refs '${refs}'"
fi
if [[ "$envs" == set ]]; then
  ok "both benchmark scripts get BENCHMARK_SHA"
else
  fail "the benchmark scripts are not given BENCHMARK_SHA (got '${envs}')"
fi

# --- sandbox ----------------------------------------------------------------------------
FAKE="$WORK/root"
mkdir -p "$FAKE/.github/workflows" "$FAKE/tmp" "$WORK/bin"
cp -R "$ROOT/.github/workflows/scripts" "$FAKE/.github/workflows/scripts"
cp -R "$ROOT/.github/workflows/configs" "$FAKE/.github/workflows/configs" 2>/dev/null || true
: > "$FAKE/.github/workflows/scripts/setup-go-workspace.sh"
printf '#!/bin/sh\nexit 0\n' > "$FAKE/tmp/bifrost-http"
chmod +x "$FAKE/tmp/bifrost-http"

cat > "$WORK/bin/go" <<EOF
#!/usr/bin/env bash
echo "go \$*" >> "$WORK/calls.log"
exit 97
EOF
cat > "$WORK/bin/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "$WORK/calls.log"
[[ "\$*" == *"ps -q"* ]] && echo stub-container
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/vegeta"
# Network operations are recorded and refused, so a run never reaches GitHub.
cat > "$WORK/bin/git" <<EOF
#!/usr/bin/env bash
echo "git \$*" >> "$WORK/calls.log"
for a in "\$@"; do
  case "\$a" in clone|pull|fetch|ls-remote) echo "git \$a refused by the test" >&2; exit 128 ;; esac
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/bin/"*

# A local stand-in for bifrost-benchmarking with two commits.
BENCH="$WORK/bench"
mkdir -p "$BENCH/mocker" "$BENCH/hitter"
"$REAL_GIT" init -q "$BENCH"
echo 'package main' > "$BENCH/mocker/main.go"
echo 'package main' > "$BENCH/hitter/main.go"
"${G[@]}" -C "$BENCH" add -A && "${G[@]}" -C "$BENCH" commit -qm reviewed
REVIEWED="$("$REAL_GIT" -C "$BENCH" rev-parse HEAD)"
echo '// newer' >> "$BENCH/hitter/main.go"
"${G[@]}" -C "$BENCH" commit -qam newer
NEWER="$("$REAL_GIT" -C "$BENCH" rev-parse HEAD)"

# run_script <script> <bench dir> <expected sha>: runs the copy in CI mode;
# sets RC, OUT and CALLS.
run_script() {
  : > "$WORK/calls.log"
  OUT="$(cd "$FAKE" && PATH="$WORK/bin:$PATH" CI=true GITHUB_ACTIONS=true SKIP_GATEWAY_BUILD=1 \
    BENCHMARK_DIR="$2" BENCHMARK_SHA="$3" HOME="$WORK/home" \
    timeout 60 bash "$FAKE/.github/workflows/scripts/$1" 2>&1)"
  RC=$?
  CALLS="$(cat "$WORK/calls.log")"
}

for script in cost-accuracy-test.sh load-test.sh; do
  "$REAL_GIT" -C "$BENCH" checkout -q --detach "$NEWER"
  run_script "$script" "$BENCH" "$REVIEWED"
  if [[ "$RC" -ne 0 ]] && ! grep -q '^go ' <<<"$CALLS" && grep -q "$REVIEWED\|BENCHMARK_SHA" <<<"$OUT"; then
    ok "$script refuses a benchmark checkout at another commit before building"
  else
    fail "$script ran on a benchmark checkout at another commit (exit $RC; go calls: $(grep -c '^go ' <<<"$CALLS"))"
  fi
  if grep -qE '^git (-C [^ ]+ )?(pull|clone|fetch)' <<<"$CALLS"; then
    fail "$script updated the benchmark checkout: $(grep -E '^git (-C [^ ]+ )?(pull|clone|fetch)' <<<"$CALLS" | head -1)"
  else
    ok "$script never pulls, clones or fetches the benchmark repository"
  fi

  # Without a prebuilt gateway a script would build one: the checkout is validated
  # before anything is built or installed.
  mv "$FAKE/tmp/bifrost-http" "$WORK/bifrost-http.saved"
  run_script "$script" "$WORK/missing-bench" "$REVIEWED"
  mv "$WORK/bifrost-http.saved" "$FAKE/tmp/bifrost-http"
  if [[ "$RC" -ne 0 ]] && ! grep -q '^git clone' <<<"$CALLS" && [[ ! -d "$WORK/missing-bench" ]]; then
    ok "$script fails on a missing benchmark checkout instead of cloning one"
  else
    fail "$script cloned or went on without a benchmark checkout (exit $RC)"
  fi
  if grep -q '^go ' <<<"$CALLS"; then
    fail "$script built or installed something before validating the benchmark checkout: $(grep '^go ' <<<"$CALLS" | head -1)"
  else
    ok "$script validates the benchmark checkout before building anything"
  fi

  # Regression: the reviewed commit gets through to the mocker build.
  "$REAL_GIT" -C "$BENCH" checkout -q --detach "$REVIEWED"
  run_script "$script" "$BENCH" "$REVIEWED"
  if grep -q '^go ' <<<"$CALLS"; then
    ok "$script goes on to build with the reviewed commit"
  else
    fail "$script stopped before building with the reviewed commit (exit $RC): $(tail -3 <<<"$OUT")"
  fi
done

# The load generator the load test installs when the runner has none is one fixed release.
if grep -qE 'vegeta/v12@v12\.[0-9]+\.[0-9]+' "$ROOT/.github/workflows/scripts/load-test.sh" \
  && ! grep -qE 'vegeta/v12@latest' "$ROOT/.github/workflows/scripts/load-test.sh"; then
  ok "load-test.sh installs vegeta at an exact version"
else
  fail "load-test.sh installs vegeta at a moving version"
fi

echo
echo "$passed passed, $failed failed"
[[ "$failed" -eq 0 ]]
