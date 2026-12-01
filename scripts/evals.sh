#!/usr/bin/env bash
# make evals (CAP-012 AC3, AC4, AC8): run every evals/<skill>/eval.yaml with waza on a scratch copy.
#   evals.sh             run all suites; exit 1 if any deterministic grader fails
#   evals.sh --selftest  run one suite whose grader is made to fail; it must exit non-zero
# EXECUTOR defaults to mock. A mock result is HARNESS ONLY and says nothing about agent quality.
set -uo pipefail
export WAZA_NO_UPDATE_CHECK=1 WAZA_TELEMETRY_OPTOUT=1
ROOT=$(cd "$(dirname "$0")/.." && pwd)
EXECUTOR=${EXECUTOR:-mock}
export VAULT_CONFIG_PATH=/dev/null VAULT_ADDR=http://127.0.0.1:8200
command -v waza >/dev/null || { echo "waza not installed" >&2; exit 2; }

digest() { # harness state, as codify-test.sh; "none" when no harness is running
  curl -sf --max-time 3 "$VAULT_ADDR/v1/sys/health" >/dev/null 2>&1 || { echo none; return; }
  { VAULT_TOKEN=root vault list -format=json sys/policies/acl 2>/dev/null
    for ns in "" admin; do for c in "policy list" "auth list" "secrets list"; do
      VAULT_TOKEN=root VAULT_NAMESPACE=$ns vault $c -format=json 2>/dev/null | jq -S -c 'if type=="object" then (keys) else . end'
    done; done; } | shasum | cut -c1-16
}

SCRATCH=$(mktemp -d); trap 'rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/repo" && cp -R "$ROOT/skills" "$ROOT/evals" "$ROOT/.waza.yaml" "$SCRATCH/repo/"
cd "$SCRATCH/repo" || exit 2

if [ "${1:-}" = "--selftest" ]; then
  f=evals/vault-exporter-setup/eval.yaml
  perl -pi -e 's/len\(output\) > 0/len(output) < 0/' "$f"
  if waza run "$f" >"$SCRATCH/self.log" 2>&1 && ! grep -q 'Failed:  *[1-9]' "$SCRATCH/self.log"; then
    echo "evals selftest FAIL: a failing grader was not caught"; exit 1
  fi
  echo "evals selftest PASS: a failing deterministic grader exits non-zero"; exit 0
fi

before=$(digest); fail=0; n=0
echo "executor=$EXECUTOR"
for f in evals/*/eval.yaml; do
  s=$(basename "$(dirname "$f")"); n=$((n+1))
  [ "$EXECUTOR" = mock ] || perl -pi -e "s/executor: mock/executor: $EXECUTOR/" "$f"
  waza run "$f" >"$SCRATCH/$s.log" 2>&1; rc=$?
  # waza exits 0 on failed tasks under the mock executor; read the counts as well
  if [ $rc -ne 0 ] || ! grep -q 'Failed:  *0' "$SCRATCH/$s.log" || ! grep -q 'Errors:  *0' "$SCRATCH/$s.log"; then
    fail=$((fail+1)); echo "FAIL $s"; grep -E '•|✗' "$SCRATCH/$s.log" | head -5
  else echo "ok   $s"; fi
done
after=$(digest)
[ "$before" = "$after" ] && echo "harness digest unchanged ($after)" || { echo "FAIL harness digest changed: $before -> $after"; fail=$((fail+1)); }
[ "$EXECUTOR" = mock ] && echo "harness only: mock executor, this result says nothing about agent quality"
echo "evals: $n suites, $fail failed"
[ $fail -eq 0 ]
