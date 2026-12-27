#!/bin/bash
# Checks runner-guard.sh against made-up events: one is allowed, all the others must be refused.
set -u
GUARD="${1:-$(cd "$(dirname "$0")" && pwd)/runner-guard.sh}"
T="$(mktemp -d)"; trap 'rm -r "$T"' EXIT
# Tested without its kill, which would stop the CI job that runs this test, and without its endless wait.
grep -q 'kill -9 "$pid"' "$GUARD" || { echo "FAIL the guard no longer kills a refused job"; exit 1; }
grep -q 'while :; do sleep 60; done' "$GUARD" || { echo "FAIL the guard no longer holds a refused job"; exit 1; }
sed -e 's/kill -9 "$pid"/:/' -e 's/while :; do sleep 60; done/exit 1/' "$GUARD" > "$T/guard.sh"
SHA=1111111111111111111111111111111111111111
R=vincentlauriat/Localia
good='{"repository":{"full_name":"'$R'"},"sender":{"login":"vincentlauriat"},"pusher":{"name":"vincentlauriat"},"ref":"refs/heads/feat/x","deleted":false,"after":"'$SHA'"}'
fail=0; count=0
# check <allow|refuse> <name> <event json, or - for no file> [VAR=value ...]
check() {
  want=$1; name=$2; body=$3; shift 3
  if [ "$body" = - ]; then rm -f "$T/e"; else printf '%s' "$body" > "$T/e"; fi
  if env -i HOME="$HOME" GITHUB_EVENT_NAME=push GITHUB_REPOSITORY=$R GITHUB_ACTOR=vincentlauriat \
    GITHUB_TRIGGERING_ACTOR=vincentlauriat GITHUB_REF=refs/heads/feat/x GITHUB_SHA=$SHA \
    GITHUB_WORKFLOW_REF=$R/.github/workflows/ci.yml@refs/heads/feat/x GITHUB_EVENT_PATH="$T/e" "$@" \
    /bin/bash --noprofile --norc -e -o pipefail "$T/guard.sh" > "$T/out" 2>&1; then got=allow; else got=refuse; fi
  count=$((count + 1))
  if [ $got = "$want" ]; then echo "ok   $want: $name"; else echo "FAIL $name: got $got"; cat "$T/out"; fail=1; fi
}
with() { printf '%s' "$good" | /usr/bin/python3 -I -c 'import json,sys; e=json.load(sys.stdin); exec(sys.argv[1]); print(json.dumps(e))' "$1"; }

check allow "owner push" "$good"
for ev in pull_request pull_request_target issue_comment workflow_run workflow_dispatch schedule repository_dispatch merge_group ""; do
  check refuse "event '$ev'" "$good" GITHUB_EVENT_NAME=$ev
done
check refuse "pull request said to be a push" "$(with 'e["pull_request"]={"head":{"repo":{"full_name":"x/Localia"}}}')"
check refuse "head ref" "$good" GITHUB_HEAD_REF=patch-1
check refuse "base ref" "$good" GITHUB_BASE_REF=main
check refuse "pull ref" "$good" GITHUB_REF=refs/pull/1/merge
check refuse "tag" "$good" GITHUB_REF=refs/tags/v1
check refuse "other repository" "$good" GITHUB_REPOSITORY=x/Localia
check refuse "other actor" "$good" GITHUB_ACTOR=stranger
check refuse "dependabot" "$good" 'GITHUB_ACTOR=dependabot[bot]'
check refuse "rerun by someone else" "$good" GITHUB_TRIGGERING_ACTOR=stranger
check refuse "other workflow" "$good" GITHUB_WORKFLOW_REF=$R/.github/workflows/evil.yml@refs/heads/feat/x
check refuse "workflow of another branch" "$good" GITHUB_WORKFLOW_REF=$R/.github/workflows/ci.yml@refs/heads/other
check refuse "no variables" "$good" GITHUB_ACTOR= GITHUB_REPOSITORY= GITHUB_REF=
check refuse "no event file" -
check refuse "empty event file" ""
check refuse "corrupt event file" "{nope"
check refuse "empty event" "{}"
check refuse "event list" "[]"
check refuse "sender mismatch" "$(with 'e["sender"]["login"]="stranger"')"
check refuse "pusher mismatch" "$(with 'e["pusher"]["name"]="stranger"')"
check refuse "repository mismatch" "$(with 'e["repository"]["full_name"]="x/Localia"')"
check refuse "ref mismatch" "$(with 'e["ref"]="refs/heads/other"')"
check refuse "sha mismatch" "$(with 'e["after"]="2"*40')"
check refuse "deleted branch" "$(with 'e["deleted"]=True')"
echo "$count cases, $([ $fail = 0 ] && echo 'all as expected' || echo 'FAILURES')"
exit $fail
