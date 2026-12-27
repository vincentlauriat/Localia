#!/bin/bash
# Guard of the self-hosted Mac runner. The runner calls it before each job (ACTIONS_RUNNER_HOOK_JOB_STARTED),
# from a copy kept on the Mac: a pull request can edit the workflows, not this file.
#
# Allowed: a push to a branch of this repository, by its owner, for the CI workflow. Everything else is refused,
# every pull request included. A refusal also kills the job's process: a failed hook alone would still let the
# steps marked `if: always()` run.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset BASH_ENV ENV PYTHONPATH PYTHONHOME

REPO="vincentlauriat/Localia"
OWNER="vincentlauriat"
WORKFLOW="$REPO/.github/workflows/ci.yml@"

refuse() {
  echo "::error::Job refused by the runner: $1"
  pid=$PPID
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    case "$(ps -o comm= -p "$pid")" in
      */Runner.Worker | Runner.Worker) sleep 1; kill -9 "$pid" && exit 1 ;;
    esac
    pid="$(ps -o ppid= -p "$pid" | tr -d ' ')"
  done
  # Nothing to kill: hold the job here, so that no later step starts.
  while :; do sleep 60; done
}

[ "${GITHUB_EVENT_NAME:-}" = "push" ] || refuse "event '${GITHUB_EVENT_NAME:-none}', only push is allowed"
[ "${GITHUB_REPOSITORY:-}" = "$REPO" ] || refuse "wrong repository"
[ "${GITHUB_ACTOR:-}" = "$OWNER" ] || refuse "wrong actor"
[ "${GITHUB_TRIGGERING_ACTOR:-}" = "$OWNER" ] || refuse "wrong triggering actor"
[ -z "${GITHUB_HEAD_REF:-}${GITHUB_BASE_REF:-}" ] || refuse "pull request reference"
case "${GITHUB_REF:-}" in refs/heads/?*) ;; *) refuse "not a branch" ;; esac
case "${GITHUB_WORKFLOW_REF:-}" in "$WORKFLOW$GITHUB_REF") ;; *) refuse "wrong workflow" ;; esac
[ -f "${GITHUB_EVENT_PATH:-}" ] || refuse "no event file"

# The event file must say the same thing.
/usr/bin/python3 -I - "$GITHUB_EVENT_PATH" "$REPO" "$OWNER" "$GITHUB_REF" "${GITHUB_SHA:-}" <<'PY' || refuse "the event file does not match"
import json, sys
path, repo, owner, ref, sha = sys.argv[1:]
try:
    e = json.load(open(path, encoding="utf-8-sig"))
    ok = (
        "pull_request" not in e
        and e["repository"]["full_name"] == repo
        and e["sender"]["login"] == owner
        and e["pusher"]["name"] == owner
        and e["ref"] == ref
        and e["deleted"] is False
        and len(sha) == 40
        and e["after"] == sha
    )
except Exception:
    ok = False
sys.exit(0 if ok else 1)
PY

echo "Runner guard: push by $OWNER on $GITHUB_REF, allowed."
exit 0
