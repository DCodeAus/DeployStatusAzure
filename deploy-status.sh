#!/usr/bin/env bash
#
# deploy-status.sh - keep a Markdown page of what build is deployed where.
#
# Call it as a post-deploy step in the pipeline (after the scp of the EAR).
# State lives in a TSV file (the source of truth); DEPLOYMENTS.md is
# regenerated from it on every run, so never edit the Markdown by hand.
#
#   deploy-status.sh record --app shop --build 1.4.2-b118 --env PRE-PROD \
#       --line line1 --host app01.example.com \
#       [--health-url https://app01:9443/shop/health] [--expect UP]
#   deploy-status.sh render [--recheck]
#   deploy-status.sh remove --app shop --env PRE-PROD --line line1 --host app01
#
# Run with --help for all options. Portable to bash 3.2 (macOS) and Linux;
# needs only bash, awk, sort, curl (and git/ssh if you use those options).
#
# ---------------------------------------------------------------------------
# In plain terms
#   What it does:    writes down which build of which app is on which server,
#                    optionally checks the app's health page, and rebuilds a
#                    readable status page (DEPLOYMENTS.md) from that record.
#   What you need:   bash, awk, sort and curl. git if you use --git (to push
#                    the page to a repo); ssh if you use --health-via-ssh.
#   What it asks:    nothing. It never prompts; everything comes from the
#                    options above or environment variables, so it is safe
#                    to run unattended in a pipeline.
#   What it makes:   deployments.tsv (current state, one row per box),
#                    deploy-history.tsv (last 500 deploys) and DEPLOYMENTS.md
#                    (the page) in --dir. With --git it commits and pushes them.
#   What next:       open DEPLOYMENTS.md (in Azure Repos, the wiki, or any
#                    Markdown viewer). README.md explains each part of it.
# ---------------------------------------------------------------------------

set -euo pipefail

# ---------------------------------------------------------------- defaults --
DIR=${DEPLOY_STATUS_DIR:-.}               # where state + markdown live
GIT_DIR_MODE=${DEPLOY_STATUS_GIT:-0}      # 1 = DIR is a git clone: pull/commit/push
GIT_BRANCH=${DEPLOY_STATUS_BRANCH:-}      # branch to sync/push; default: upstream of HEAD, else main
OUTPUT_NAME=${DEPLOY_STATUS_OUTPUT:-DEPLOYMENTS.md}
TITLE=${DEPLOY_STATUS_TITLE:-Deployment Status}
ENV_ORDER=${DEPLOY_STATUS_ENV_ORDER:-DEV SIT UAT PRE-PROD PROD}
HISTORY_ROWS=${DEPLOY_STATUS_HISTORY_ROWS:-3}
HISTORY_KEEP=500

HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-180}     # total seconds to wait for the app to come up
HEALTH_INTERVAL=${HEALTH_INTERVAL:-10}    # seconds between attempts
HEALTH_DELAY=${HEALTH_DELAY:-0}           # seconds to wait before the first attempt
HEALTH_REQUEST_TIMEOUT=10                 # per-request curl --max-time
SSH_OPTS=${DEPLOY_STATUS_SSH_OPTS:-}      # extra ssh options, e.g. "-i ~/.ssh/deploy_key"
LOCK_TIMEOUT=120
GIT_PUSH_ATTEMPTS=5

APP="" BUILD="" ENV_NAME="" LINE="" HOST=""
HEALTH_URL="" EXPECT="" VIA_SSH=0 SSH_TARGET="" INSECURE=0 STRICT=0 RECHECK=0
# who / which run, from whichever CI we're in (Azure DevOps, Jenkins, GitLab, GitHub)
DEPLOYED_BY=${DEPLOYED_BY:-${RELEASE_DEPLOYMENT_REQUESTEDFOR:-${BUILD_REQUESTEDFOR:-${BUILD_USER_ID:-${GITLAB_USER_LOGIN:-${GITHUB_ACTOR:-${USER:-unknown}}}}}}}
PIPELINE_URL=${RELEASE_RELEASEWEBURL:-${BUILD_URL:-${CI_JOB_URL:-}}}
if [ -z "$PIPELINE_URL" ] && [ -n "${SYSTEM_COLLECTIONURI:-}" ] && [ -n "${BUILD_BUILDID:-}" ]; then
  PIPELINE_URL="${SYSTEM_COLLECTIONURI%/}/$(printf '%s' "${SYSTEM_TEAMPROJECT:-}" | sed 's/ /%20/g')/_build/results?buildId=$BUILD_BUILDID"
fi

TAB=$(printf '\t')
US=$(printf '\037')   # unit separator: safe IFS for splitting rows with empty fields

usage() {
  sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Commands:
  record    Upsert one deployment (app+env+line+host), run its health check, re-render.
  render    Re-render the Markdown from state. --recheck re-runs every health check.
  remove    Drop one row (e.g. a decommissioned box), re-render.

Deployment options:
  --app NAME            Application name (required)
  --build VERSION       Build/version, e.g. the Nexus version you deployed (required for record)
  --env NAME            Environment, e.g. DEV, PRE-PROD, PROD (stored upper-case)
  --line NAME           Line / cluster member, e.g. line1 (optional)
  --host HOST           Box the EAR was copied to (required)
  --deployed-by WHO     Defaults to the CI user (Azure $BUILD_REQUESTEDFOR, Jenkins, GitLab, ...)
  --pipeline-url URL    Link for the build number. Defaults to the Azure DevOps run URL
                        (or $BUILD_URL / $CI_JOB_URL on Jenkins / GitLab)

Health check options (all optional; no --health-url means "n/a", not a failure):
  --health-url URL      Page to curl. 2xx = UP.
  --expect TEXT         Response body must also contain TEXT (e.g. "UP", or the build version)
  --health-via-ssh      Run curl on the box itself over ssh (use a localhost URL)
  --ssh-target U@H      ssh destination for --health-via-ssh (default: --host)
  --insecure            curl -k, for self-signed certs
  --health-timeout SEC  Keep retrying for up to SEC seconds (default 180)
  --health-interval SEC Wait between attempts (default 10)
  --health-delay SEC    Wait before the first attempt, so the old build isn't what answers (default 0)
  --strict              Exit 2 if the health check fails (default: record it, exit 0)

Storage options:
  --dir PATH            Where deployments.tsv / DEPLOYMENTS.md live (default .)
  --git                 PATH is a git clone: fetch, update, commit and push (retries on races)
  --git-branch NAME     Branch to update (default: the clone's upstream, else main)
  --output FILE         Markdown file name (default DEPLOYMENTS.md)
  --env-order "A B C"   Section order (default "DEV SIT UAT PRE-PROD PROD")
EOF
}

die() { echo "deploy-status: $*" >&2; exit 1; }
log() { echo "deploy-status: $*" >&2; }
now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# strip characters that would break a TSV row
clean() { printf '%s' "$1" | tr '\t\r\n' '   '; }
# single-quote a string for a remote POSIX shell
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

STATE_HEADER="# app	env	line	host	build	deployed_at	deployed_by	pipeline_url	health	health_detail	checked_at	health_url	expect	via_ssh	ssh_target	insecure"
HISTORY_HEADER="# when	app	env	line	host	build	health	deployed_by	pipeline_url"

state_file()   { echo "$DIR/deployments.tsv"; }
history_file() { echo "$DIR/deploy-history.tsv"; }

# ---------------------------------------------------------------- locking ---
LOCK_DIR=""
acquire_lock() {
  mkdir -p "$DIR" || die "cannot create $DIR"
  LOCK_DIR="$DIR/.deploy-status.lock"
  local waited=0
  until mkdir "$LOCK_DIR" 2>/dev/null; do
    [ "$waited" -ge "$LOCK_TIMEOUT" ] && die "timed out waiting for $LOCK_DIR (remove it if no deploy is running)"
    sleep 2; waited=$((waited + 2))
  done
  trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
}

# ----------------------------------------------------------- health check ---
curl_once() {  # url max_time via_ssh ssh_target insecure
  local url=$1 max=$2 via_ssh=$3 target=$4 insecure=$5 k=""
  [ "$insecure" = 1 ] && k="-k"
  if [ "$via_ssh" = 1 ]; then
    # -n: don't eat stdin (we may be inside a while-read loop)
    # shellcheck disable=SC2086
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 $SSH_OPTS "$target" \
      "curl -sS $k --max-time $max -w '\n__HTTP_CODE__%{http_code}' $(sq "$url")"
  else
    # shellcheck disable=SC2086
    curl -sS $k --max-time "$max" -w '\n__HTTP_CODE__%{http_code}' "$url"
  fi
}

# Sets HC_STATUS (PASS|FAIL|NA), HC_DETAIL, HC_AT.
run_health_check() {  # url expect via_ssh ssh_target insecure
  local url=$1 expect=$2 via_ssh=$3 target=$4 insecure=$5
  HC_STATUS=NA HC_DETAIL="" HC_AT=$(now_utc)
  [ -z "$url" ] && return 0
  [ "$via_ssh" = 1 ] && [ -z "$target" ] && target=$HOST
  if [ "$HEALTH_DELAY" -gt 0 ]; then log "health: waiting ${HEALTH_DELAY}s before first check"; sleep "$HEALTH_DELAY"; fi

  local deadline=$(( $(date +%s) + HEALTH_TIMEOUT )) attempt=0 out code body remaining per
  while :; do
    attempt=$((attempt + 1))
    remaining=$(( deadline - $(date +%s) ))
    per=$HEALTH_REQUEST_TIMEOUT
    [ "$remaining" -lt "$per" ] && per=$remaining
    [ "$per" -lt 1 ] && per=1

    out=$(curl_once "$url" "$per" "$via_ssh" "$target" "$insecure" 2>&1) || true
    case $out in
      *__HTTP_CODE__*) code=${out##*__HTTP_CODE__}; body=${out%__HTTP_CODE__*} ;;
      *)               code=000; body=$out ;;
    esac

    case $code in
      2??)
        if [ -z "$expect" ] || grep -qF -- "$expect" <<<"$body"; then
          HC_STATUS=PASS HC_DETAIL="HTTP $code" HC_AT=$(now_utc)
          log "health: $url -> UP (HTTP $code, attempt $attempt)"
          return 0
        fi
        HC_DETAIL="HTTP $code but body lacks \"$expect\"" ;;
      000) HC_DETAIL="no response: $(printf '%s' "$body" | head -n 1 | sed 's/^curl: ([0-9]*) //' | cut -c1-90)" ;;
      *)   HC_DETAIL="HTTP $code" ;;
    esac

    remaining=$(( deadline - $(date +%s) ))
    if [ "$remaining" -le 0 ]; then
      HC_STATUS=FAIL HC_DETAIL=$(clean "$HC_DETAIL") HC_AT=$(now_utc)
      log "health: $url -> DOWN after $attempt attempt(s) / ${HEALTH_TIMEOUT}s ($HC_DETAIL)"
      return 0
    fi
    log "health: attempt $attempt: $HC_DETAIL; retrying in ${HEALTH_INTERVAL}s"
    if [ "$remaining" -lt "$HEALTH_INTERVAL" ]; then sleep "$remaining"; else sleep "$HEALTH_INTERVAL"; fi
  done
}

# ------------------------------------------------------------- mutations ----
ensure_files() {
  mkdir -p "$DIR"
  [ -f "$(state_file)" ]   || echo "$STATE_HEADER"   > "$(state_file)"
  [ -f "$(history_file)" ] || echo "$HISTORY_HEADER" > "$(history_file)"
}

# Replace the row keyed by app+env+line+host with $NEW_ROW (or delete it if
# NEW_ROW is empty); append when absent. Values go through ENVIRON, not -v,
# so backslashes are not interpreted.
upsert_row() {
  local f tmp
  f=$(state_file); tmp="$f.tmp.$$"
  K_APP=$APP K_ENV=$ENV_NAME K_LINE=$LINE K_HOST=$HOST NEW_ROW=${NEW_ROW:-} \
  awk -F'\t' '
    /^#/ { print; next }
    $1 == ENVIRON["K_APP"] && $2 == ENVIRON["K_ENV"] && $3 == ENVIRON["K_LINE"] && $4 == ENVIRON["K_HOST"] {
      if (!done && ENVIRON["NEW_ROW"] != "") print ENVIRON["NEW_ROW"]
      done = 1; next
    }
    { print }
    END { if (!done && ENVIRON["NEW_ROW"] != "") print ENVIRON["NEW_ROW"] }
  ' "$f" > "$tmp"
  mv "$tmp" "$f"
}

append_history() {
  local f tmp
  f=$(history_file); tmp="$f.tmp.$$"
  printf '%s\n' "$1" >> "$f"
  { echo "$HISTORY_HEADER"; grep -v '^#' "$f" | tail -n "$HISTORY_KEEP"; } > "$tmp"
  mv "$tmp" "$f"
}

apply_record() {
  ensure_files
  local now; now=$(now_utc)
  NEW_ROW=$(printf '%s\t' "$APP" "$ENV_NAME" "$LINE" "$HOST" "$BUILD" "$now" "$DEPLOYED_BY" \
    "$PIPELINE_URL" "$HC_STATUS" "$HC_DETAIL" "$HC_AT" "$HEALTH_URL" "$EXPECT" "$VIA_SSH" "$SSH_TARGET")
  NEW_ROW="$NEW_ROW$INSECURE"
  upsert_row
  append_history "$(printf '%s\t' "$now" "$APP" "$ENV_NAME" "$LINE" "$HOST" "$BUILD" "$HC_STATUS" "$DEPLOYED_BY")$PIPELINE_URL"
  render_markdown
}

apply_remove() {
  ensure_files
  NEW_ROW="" upsert_row
  render_markdown
}

RECHECK_FAILED=0
apply_render() {
  ensure_files
  if [ "$RECHECK" = 1 ]; then
    local f tmp
    f=$(state_file); tmp="$f.tmp.$$"
    : > "$tmp"
    RECHECK_FAILED=0 HEALTH_DELAY=0   # the app is already running; no start-up wait
    while IFS=$US read -r app env line host build at by purl hs hd hat url expect via target insecure; do
      case $app in '#'*) echo "$STATE_HEADER" >> "$tmp"; continue ;; esac
      if [ -n "$url" ]; then
        HOST=$host
        run_health_check "$url" "$expect" "$via" "$target" "$insecure"
        hs=$HC_STATUS hd=$HC_DETAIL hat=$HC_AT
        [ "$hs" = FAIL ] && RECHECK_FAILED=1
      fi
      printf '%s\t' "$app" "$env" "$line" "$host" "$build" "$at" "$by" "$purl" "$hs" "$hd" "$hat" \
        "$url" "$expect" "$via" "$target" >> "$tmp"
      printf '%s\n' "$insecure" >> "$tmp"
    done < <(tr '\t' "$US" < "$f")
    mv "$tmp" "$f"
  fi
  render_markdown
}

# ---------------------------------------------------------------- render ----
render_markdown() {
  local out="$DIR/$OUTPUT_NAME" tmp
  tmp="$out.tmp.$$"
  {
    # prefix each row with its environment's rank, then sort:
    # env rank, env name, app, line, host
    ENV_ORDER=$ENV_ORDER awk -F'\t' -v OFS='\t' '
      BEGIN { n = split(toupper(ENVIRON["ENV_ORDER"]), a, " "); for (i = 1; i <= n; i++) r[a[i]] = i }
      /^#/ || NF < 5 { next }
      { print (($2 in r) ? r[$2] : 999), $0 }
    ' "$(state_file)" | sort -t "$TAB" -k1,1n -k3,3 -k2,2 -k4,4 -k5,5
    echo "__HISTORY__"
    grep -v '^#' "$(history_file)" | tail -n "$HISTORY_ROWS" || true
  } | TITLE=$TITLE GENERATED=$(now_utc) awk -F'\t' '
    function esc(s)  { gsub(/\|/, "\\&#124;", s); return s }
    function dash(s) { return (s == "") ? "—" : esc(s) }
    function ts(t)   { return (t == "") ? "—" : substr(t, 1, 10) " " substr(t, 12, 5) }
    function link(text, url) { return (url == "") ? text : "[" text "](" url ")" }
    function health(st, detail, url, via,   label) {
      if (st == "PASS")      label = "✅ UP"
      else if (st == "FAIL") label = "❌ DOWN"
      else                   return "➖ n/a"
      label = (via == "1") ? label : link(label, url)
      return (st == "FAIL" && detail != "") ? label " — " esc(detail) : label
    }
    $0 == "__HISTORY__" { inhist = 1; next }
    inhist { hist[++nh] = $0; next }
    {
      # $1 rank, $2 app, $3 env, $4 line, $5 host, $6 build, $7 deployed_at, $8 by,
      # $9 pipeline_url, $10 health, $11 detail, $12 checked_at, $13 url,
      # $14 expect, $15 via_ssh, $16 ssh_target, $17 insecure
      nr++
      if (!($3 in seenenv)) { seenenv[$3] = 1; envs[++ne] = $3 }
      if (!($2 in seenapp)) { seenapp[$2] = 1; apps[++na] = $2 }
      k = $2 SUBSEP $3
      if (index(SUBSEP builds[k] SUBSEP, SUBSEP $6 SUBSEP) == 0) {
        builds[k] = (builds[k] == "") ? $6 : builds[k] SUBSEP $6
        nb[k]++
      }
      if ($10 == "FAIL") down++
      rows[$3, ++cnt[$3]] = "| " esc($2) " | " dash($4) " | `" esc($5) "` | " link("**" esc($6) "**", $9) \
        " | " ts($7) " | " dash($8) " | " health($10, $11, $13, $15) " | " ($13 == "" ? "—" : ts($12)) " |"
    }
    END {
      print "# " ENVIRON["TITLE"]
      print ""
      print "> Generated by `deploy-status.sh` — do not edit by hand. Last updated **" ts(ENVIRON["GENERATED"]) " UTC**."
      print ""
      if (nr == 0) { print "_No deployments recorded yet._"; exit }
      if (down > 0) { print "> ❌ **" down " deployment(s) failing their health check.**"; print "" }

      # overview: app x environment
      for (i = 2; i <= na; i++) { v = apps[i]; for (j = i - 1; j >= 1 && apps[j] > v; j--) apps[j + 1] = apps[j]; apps[j + 1] = v }
      print "## Overview"
      print ""
      hdr = "| App |"; sep = "|---|"
      for (e = 1; e <= ne; e++) { hdr = hdr " [" esc(envs[e]) "](#" tolower(envs[e]) ") |"; sep = sep "---|" }
      print hdr; print sep
      drift = 0
      for (a = 1; a <= na; a++) {
        line = "| **" esc(apps[a]) "** |"
        for (e = 1; e <= ne; e++) {
          k = apps[a] SUBSEP envs[e]
          if (!(k in builds)) { line = line " — |"; continue }
          b = builds[k]; gsub(SUBSEP, " / ", b)
          if (nb[k] > 1) { b = b " ⚠️"; drift = 1 }
          line = line " " esc(b) " |"
        }
        print line
      }
      if (drift) { print ""; print "⚠️ = lines/boxes in that environment are running different builds." }

      for (e = 1; e <= ne; e++) {
        print ""
        print "## " envs[e]
        print ""
        print "| App | Line | Host | Build | Deployed (UTC) | By | Health | Checked (UTC) |"
        print "|---|---|---|---|---|---|---|---|"
        for (i = 1; i <= cnt[envs[e]]; i++) print rows[envs[e], i]
      }

      if (nh > 0) {
        print ""
        print "## Recent deploys"
        print ""
        print "| When (UTC) | App | Env | Line | Host | Build | Health | By |"
        print "|---|---|---|---|---|---|---|---|"
        for (i = nh; i >= 1; i--) {
          split(hist[i], h, "\t")
          st = (h[7] == "PASS") ? "✅" : (h[7] == "FAIL") ? "❌" : "➖"
          print "| " ts(h[1]) " | " esc(h[2]) " | " esc(h[3]) " | " dash(h[4]) " | `" esc(h[5]) "` | " \
            link(esc(h[6]), h[9]) " | " st " | " dash(h[8]) " |"
        }
      }
    }
  ' > "$tmp"
  mv "$tmp" "$out"
  log "wrote $out"
}

# ------------------------------------------------------------ git wrapper ---
g() {
  if git -C "$DIR" config user.name >/dev/null 2>&1; then git -C "$DIR" "$@"
  else git -C "$DIR" -c user.name=deploy-status -c user.email=deploy-status@localhost "$@"; fi
}

# Run a mutation against the latest upstream; if the push loses a race with
# another pipeline, reset to the new upstream and re-apply.
with_store() {  # fn commit_message
  local fn=$1 msg=$2 attempt=1 branch=$GIT_BRANCH up
  acquire_lock
  if [ "$GIT_DIR_MODE" != 1 ]; then "$fn"; return; fi

  # Works on a normal clone and on a detached-HEAD checkout (e.g. Azure Pipelines "checkout:")
  if [ -z "$branch" ]; then
    if up=$(g rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then branch=${up#origin/}; else branch=main; fi
  fi
  while :; do
    g fetch -q origin "+refs/heads/$branch:refs/remotes/origin/$branch"
    g reset -q --hard "origin/$branch"
    "$fn"
    g add -A -- deployments.tsv deploy-history.tsv "$OUTPUT_NAME"
    if g diff --cached --quiet; then log "git: nothing to commit"; return 0; fi
    g commit -q -m "$msg [skip ci]"   # status updates must never trigger pipelines
    if g push -q origin "HEAD:refs/heads/$branch" 2>/dev/null; then log "git: pushed ($msg)"; return 0; fi
    [ "$attempt" -ge "$GIT_PUSH_ATTEMPTS" ] && die "git push failed after $attempt attempts"
    log "git: push rejected (attempt $attempt), retrying against new upstream"
    attempt=$((attempt + 1)); sleep $(( (RANDOM % 5) + 1 ))
  done
}

# ------------------------------------------------------------------ main ----
CMD=${1:-}; [ $# -gt 0 ] && shift
case $CMD in
  record|render|remove) ;;
  -h|--help|help|"") usage; exit 0 ;;
  *) die "unknown command '$CMD' (try --help)" ;;
esac

need() { [ $# -ge 2 ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
  case $1 in
    --app)             need "$@"; APP=$(clean "$2"); shift ;;
    --build)           need "$@"; BUILD=$(clean "$2"); shift ;;
    --env)             need "$@"; ENV_NAME=$(upper "$(clean "$2")"); shift ;;
    --line)            need "$@"; LINE=$(clean "$2"); shift ;;
    --host)            need "$@"; HOST=$(clean "$2"); shift ;;
    --deployed-by)     need "$@"; DEPLOYED_BY=$2; shift ;;
    --pipeline-url)    need "$@"; PIPELINE_URL=$2; shift ;;
    --health-url)      need "$@"; HEALTH_URL=$(clean "$2"); shift ;;
    --expect)          need "$@"; EXPECT=$(clean "$2"); shift ;;
    --health-via-ssh)  VIA_SSH=1 ;;
    --ssh-target)      need "$@"; SSH_TARGET=$(clean "$2"); shift ;;
    --insecure)        INSECURE=1 ;;
    --health-timeout)  need "$@"; HEALTH_TIMEOUT=$2; shift ;;
    --health-interval) need "$@"; HEALTH_INTERVAL=$2; shift ;;
    --health-delay)    need "$@"; HEALTH_DELAY=$2; shift ;;
    --strict)          STRICT=1 ;;
    --recheck)         RECHECK=1 ;;
    --dir)             need "$@"; DIR=$2; shift ;;
    --git)             GIT_DIR_MODE=1 ;;
    --git-branch)      need "$@"; GIT_BRANCH=$2; shift ;;
    --output)          need "$@"; OUTPUT_NAME=$2; shift ;;
    --env-order)       need "$@"; ENV_ORDER=$2; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "unknown option '$1' (try --help)" ;;
  esac
  shift
done
DEPLOYED_BY=$(clean "$DEPLOYED_BY"); PIPELINE_URL=$(clean "$PIPELINE_URL")

# Check the agent has everything before touching anything, and say exactly
# what is missing (agents are often locked down, so this is the only report).
need_cmds="awk sed sort tr date grep cut head tail mkdir mv"
[ "$GIT_DIR_MODE" = 1 ] && need_cmds="$need_cmds git"
{ [ -n "$HEALTH_URL" ] || [ "$RECHECK" = 1 ]; } && need_cmds="$need_cmds curl"
[ "$VIA_SSH" = 1 ] && need_cmds="$need_cmds ssh"
missing=""
for c in $need_cmds; do command -v "$c" >/dev/null 2>&1 || missing="$missing $c"; done
[ -z "$missing" ] || die "this machine is missing required command(s):$missing - ask the agent administrators to install them"

case $CMD in
  record)
    [ -n "$APP" ] && [ -n "$BUILD" ] && [ -n "$ENV_NAME" ] && [ -n "$HOST" ] \
      || die "record needs --app, --build, --env and --host"
    # health check runs once, before taking the lock / touching git
    run_health_check "$HEALTH_URL" "$EXPECT" "$VIA_SSH" "$SSH_TARGET" "$INSECURE"
    with_store apply_record "deploy: $APP $BUILD -> $ENV_NAME${LINE:+/$LINE} ($HOST) [health: $HC_STATUS]"
    if [ "$STRICT" = 1 ] && [ "$HC_STATUS" = FAIL ]; then log "health check failed: $HC_DETAIL"; exit 2; fi
    ;;
  remove)
    [ -n "$APP" ] && [ -n "$ENV_NAME" ] && [ -n "$HOST" ] || die "remove needs --app, --env and --host (and --line if it had one)"
    with_store apply_remove "remove: $APP from $ENV_NAME${LINE:+/$LINE} ($HOST)"
    ;;
  render)
    with_store apply_render "render$([ "$RECHECK" = 1 ] && echo ' (health recheck)')"
    if [ "$STRICT" = 1 ] && [ "$RECHECK_FAILED" = 1 ]; then log "one or more health checks failed"; exit 2; fi
    ;;
esac
