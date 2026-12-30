#!/usr/bin/env bash
#
# record-deploy.sh - record a deploy on the status page, keeping everything in
# THIS repository: the page lives on its own branch (default "deploy-status"),
# so no second repository is needed and main / your working copy are untouched.
#
# Put this file and deploy-status.sh in the same folder of your repo (e.g. scripts/),
# then call it from the pipeline AFTER post-release.sh:
#
#   scripts/record-deploy.sh --app shop --build "$VERSION" --env PRE-PROD \
#       --line line1 --host app01.example.com \
#       [--health-url https://app01.example.com:9443/shop/health --expect UP --insecure]
#
# Any deploy-status.sh "record" option can be passed (see README section 12).
# Other uses:  record-deploy.sh render --recheck     (hourly health recheck)
#              record-deploy.sh remove --app … --env … --line … --host …
# Needs: the pipeline's "checkout: self" step to have persistCredentials: true,
# and the build service allowed to push to the status branch (README section 6B).
#
# In plain terms
#   What you need:  git, plus deploy-status.sh sitting next to this file.
#   What it asks:   nothing; it never prompts, so it is safe in a pipeline.
#   What it makes:  a commit on the status branch with the updated
#                   DEPLOYMENTS.md, deployments.tsv and deploy-history.tsv.
#                   Your current branch and working copy are not changed.
#   What next:      switch to the status branch in Azure Repos (or publish it
#                   as a wiki) and open DEPLOYMENTS.md.

set -euo pipefail

# optional first argument: record (default) | render | remove
cmd=record
case ${1:-} in record|render|remove) cmd=$1; shift ;; esac

here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
branch=${DEPLOY_STATUS_BRANCH:-deploy-status}
worktree=${DEPLOY_STATUS_WORKTREE:-${AGENT_TEMPDIRECTORY:-${TMPDIR:-/tmp}}/deploy-status-$$}

log() { echo "record-deploy: $*" >&2; }
g() {  # git in the main repo, with a fallback identity for the one-time branch creation
  if git -C "$repo" config user.name >/dev/null 2>&1; then git -C "$repo" "$@"
  else git -C "$repo" -c user.name=deploy-status -c user.email=deploy-status@localhost "$@"; fi
}

# 1. Make sure the status branch exists on the server (first run only: create an empty one).
if ! g fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null; then
  log "branch '$branch' not found on origin - creating it (empty)"
  empty_tree=$(g mktree </dev/null)
  commit=$(g commit-tree "$empty_tree" -m "Create $branch branch for the deployment status page [skip ci]")
  g push -q origin "$commit:refs/heads/$branch" 2>/dev/null \
    || log "another run created it first - using that"
  g fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch"
fi

# 2. Check the status branch out in a separate temporary folder (a git worktree),
#    so the pipeline's own checkout is never touched. It shares the repo's
#    credentials, so pushes work with persistCredentials: true.
cleanup() { git -C "$repo" worktree remove --force "$worktree" >/dev/null 2>&1 || rm -rf "$worktree"; }
trap cleanup EXIT
g worktree add -q --detach "$worktree" "origin/$branch"

# 3. Record. deploy-status.sh fetches, updates, commits and pushes to the branch,
#    retrying if another pipeline pushed at the same time.
bash "$here/deploy-status.sh" "$cmd" --dir "$worktree" --git --git-branch "$branch" "$@"
