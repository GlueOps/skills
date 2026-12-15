#!/usr/bin/env bash
# Roll out a GlueOps app chart version to one captain at a time. See ../SKILL.md.
# Cluster access is read-only. The only write is a branch and PR on the captain repo (`pr`).
set -uo pipefail

ORG=${CAPTAIN_ORG:-production-captains}
ROOT=${APP_CHART_RELEASE_DIR:-$HOME/app-chart-release}
NS=glueops-core
MAX_AGE_H=24

usage() { cat <<'U'
Usage: app-chart-release.sh <command> [captain-fqdn] --target VERSION [flags]

  prepare  FQDN   clone, connect, save a health baseline, run app-chart-preflight, draft the Slack message
  pr       FQDN   open the version bump PR (refused unless `prepare` passed). --dry-run shows the diff only
  validate FQDN   wait for the merge, watch the rollout, compare with the baseline, draft the Slack message
  cleanup  FQDN   remove the clone, kubeconfig and port-forward (reports are kept)
  status          table of every captain handled for this target

Flags:
  --target VERSION     app chart version, e.g. 0.18.0 (required)
  --profile NAME       AutoGlue profile, for GlueKube captains (or GLUEKUBE_SSH_PROFILE)
  --local-port N       local port for the GlueKube port-forward (default 16443)
  --wait-merge SEC     validate: how long to wait for the merge (default 900)
  --timeout SEC        validate: how long to wait for a stable rollout (default 900)
  --dry-run            pr: show the change, push nothing

Environment: CAPTAIN_ORG, APP_CHART_RELEASE_DIR (default ~/app-chart-release),
  COMMIT_TRAILER and PR_FOOTER (optional text appended to the commit message / PR body)
Exit: 0 ok, 1 stopped by a check, 2 could not run
U
}
die() { echo "ERROR: $*" >&2; exit 2; }
stop() { echo "STOP: $*" >&2; exit 1; }

CMD=${1:-}; [ $# -gt 0 ] && shift
case "$CMD" in prepare|pr|validate|cleanup|status) ;; -h|--help|"") usage; exit 0 ;; *) usage >&2; exit 2 ;; esac
C=; TARGET=; PROFILE=${GLUEKUBE_SSH_PROFILE:-}; PORT=16443; WAIT=900; LIMIT=900; DRY=
while [ $# -gt 0 ]; do case "$1" in
  --target|--profile|--local-port|--wait-merge|--timeout)
    [ $# -ge 2 ] || die "$1 needs a value"
    case "$1" in --target) TARGET=$2 ;; --profile) PROFILE=$2 ;; --local-port) PORT=$2 ;; --wait-merge) WAIT=$2 ;; --timeout) LIMIT=$2 ;; esac; shift 2 ;;
  --dry-run) DRY=1; shift ;;
  -*) die "unknown flag $1" ;;
  *) [ -z "$C" ] || die "one captain at a time"; C=$1; shift ;;
esac; done
[[ "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--target must be a version such as 0.18.0"
if [ "$CMD" != status ]; then [[ "$C" =~ ^[a-z0-9][a-z0-9.-]+$ ]] || die "captain FQDN is required"; fi
for t in git gh jq kubectl python3 argocd captain-utils app-chart-preflight; do command -v $t >/dev/null || die "$t not found (use a GlueOps codespace)"; done

D=$ROOT/$TARGET/$C; REPO=$D/repo; R=$ORG/$C; BRANCH=chore/app-chart-$TARGET
export KUBECONFIG=$D/kubeconfig   # one file per captain, so contexts can never be mixed up

# jq helpers. "Ours" = app chart Applications that the captain repo controls, directly or through an ApplicationSet.
JQ='def srcs: [(.spec.sources[]?), (.spec.source // empty)];
def rev: [srcs[] | select(.chart=="app" and ((.repoURL//"")|test("project-template"))) | .targetRevision][0];
def res($k): [.items[]|select(.metadata.name=="captain-manifests")|.status.resources[]?|select(.kind==$k)|.name];
def owner: [.metadata.ownerReferences[]?|select(.kind=="ApplicationSet")|.name][0];
def st: "\(.status.sync.status)/\(.status.health.status)";
def ours: res("ApplicationSet") as $s | res("Application") as $a
  | [.items[]|select(rev)|owner as $o|.metadata.name as $n|select(if $o then ($s|index($o)) else ($a|index($n)) end)];
def bad: [.items[]|select(st!="Synced/Healthy")|{n:.metadata.name,s:st}];
'
q() { jq "$@"; }
get_apps() { kubectl get applications -n $NS -o json >"$1.tmp" && mv "$1.tmp" "$1"; }
tenant_ns() { q -r "$JQ"' ours[]|select(owner)|.spec.destination.namespace' "$1" | sort -u; }
failed_jobs() { kubectl get jobs -A -o json | jq -r '.items[]|select(any(.status.conditions[]?;.type=="Failed" and .status=="True"))|"\(.metadata.namespace)/\(.metadata.name)"' | sort; }
pods() { captain-utils pods list -o json; }

GLUEKUBE=
connect() {
  rm -f "$KUBECONFIG"
  if grep -qs 'eks update-kubeconfig' "$REPO/.env"; then
    set -a; . "$REPO/.env" >/dev/null 2>&1; set +a     # never print this file: it holds credentials
  else
    command -v gluekube-ssh >/dev/null || die "gluekube-ssh not found"
    [ -n "$PROFILE" ] || die "GlueKube captain: pass --profile (see: gluekube-ssh profile list)"
    GLUEKUBE=1
    gluekube-ssh kubectl "$C" --profile "$PROFILE" --detach -o json --kubeconfig "$KUBECONFIG" --local-port "$PORT" \
      >"$D/forward.json" 2>"$D/forward.err" || { tail -3 "$D/forward.err" >&2; die "no access through AutoGlue"; }
  fi
  [ -s "$KUBECONFIG" ] || die "no kubeconfig was written for $C"
  local n; n=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 ~ /^Ready/' | wc -l)
  [ "$n" -gt 0 ] || die "cannot reach the cluster of $C"
  NODES=$n
}
disconnect() {
  [ -n "$GLUEKUBE" ] && gluekube-ssh port-forward stop "$C" --local-port "$PORT" --yes >/dev/null 2>&1
  rm -f "$KUBECONFIG"
}

# Prints "file:line:version" for each live `chart: app` source. Works on text, not parsed YAML, because some
# ApplicationSets keep a source inside a templatePatch string that YAML tools do not see.
find_versions() { python3 -I - "$REPO/manifests" <<'P'
import pathlib, re, sys
key = re.compile(r'^(\s*(?:- )?\s*)([A-Za-z]+):\s*(.*?)\s*(?:\s#.*)?$')
for f in sorted(p for p in pathlib.Path(sys.argv[1]).rglob('*') if p.suffix in ('.yaml', '.yml')):
    L = f.read_text().split('\n')
    def parse(i):
        if L[i].lstrip().startswith('#'): return None
        m = key.match(L[i])
        return (len(m[1]), '- ' in m[1], m[2], m[3].strip('"\'')) if m else None
    for i in range(len(L)):
        k = parse(i)
        if not k or k[2] != 'chart' or k[3] != 'app': continue
        col, block = k[0], [i]
        for step in (-1, 1):
            j = i
            while True:
                if step == -1 and (parse(j) or (0, False))[1] and parse(j)[0] == col: break
                j += step
                if not 0 <= j < len(L): break
                if not L[j].strip() or L[j].lstrip().startswith('#'): continue
                p = parse(j); ind = len(L[j]) - len(L[j].lstrip())
                if p and p[0] == col:
                    if step == 1 and p[1]: break
                    block.append(j)
                elif ind < col: break
        kv = {parse(j)[2]: (j, parse(j)[3]) for j in block}
        if 'project-template' not in kv.get('repoURL', (0, ''))[1]: continue
        if 'targetRevision' not in kv: sys.exit(f'{f}:{i+1}: chart app without targetRevision')
        n, v = kv['targetRevision']
        print(f'{f}:{n+1}:{v}')
P
}

prepare() {
  mkdir -p "$D"
  if [ -d "$REPO" ]; then cleanup_repo || exit 1; fi
  if [ -s "$D/pr-url.txt" ]; then
    [ "$(gh pr view "$(cat "$D/pr-url.txt")" --json state --jq .state)" != OPEN ] || stop "a PR is already open: $(cat "$D/pr-url.txt")"
    rm -f "$D/pr-url.txt"
  fi
  echo "== $C -> app chart $TARGET"
  gh repo clone "$R" "$REPO" -- -q || die "cannot clone $R"
  local head vers rc sets restart cur
  head=$(git -C "$REPO" rev-parse HEAD)
  vers=$(find_versions) || die "could not read the versions in manifests/"
  [ -n "$vers" ] || stop "no live app chart source found in $R manifests/"
  echo "-- versions in the repo"; sed "s#^$REPO/##" <<<"$vers"
  trap disconnect EXIT; connect
  rm -f "$D"/{prepare.json,after.apps.json,validate.json,slack-done.txt}
  echo "-- baseline"; get_apps "$D/before.apps.json" || die "cannot list Applications"
  pods >"$D/before.pods.json" || die "captain-utils pods list failed"
  failed_jobs >"$D/before.jobs.txt"
  q -r --argjson n "$NODES" "$JQ"'"nodes ready: \($n)   applications: \(.items|length)","already not healthy: \(bad|map("\(.n)=\(.s)")|join(" ")|if .=="" then "none" else . end)"' "$D/before.apps.json"
  jq -r '"unhealthy pods: \(length)",(.[]|"  \(.namespace)/\(.name) \(.status)")' "$D/before.pods.json"
  echo "failed jobs: $(tr '\n' ' ' <"$D/before.jobs.txt")"
  echo "-- workloads of the apps this PR changes"
  : >"$D/deploys.jsonl"
  for n in $(tenant_ns "$D/before.apps.json"); do kubectl get deploy -n "$n" -o json | jq -c '.items[]|{ns:.metadata.namespace,n:.metadata.name,r:.spec.replicas,strategy:.spec.strategy.type,probe:all(.spec.template.spec.containers[];.readinessProbe!=null)}' >>"$D/deploys.jsonl"; done
  jq -rs '"deployments: \(length) (pods: \(map(.r)|add//0))","without readiness probe: \(map(select(.probe|not))|length)","single replica: \(map(select(.r==1)|.n)|join(" "))","strategy Recreate (downtime): \(map(select(.strategy=="Recreate")|.n)|join(" "))"' "$D/deploys.jsonl"
  q -r "$JQ"' ours[]|.metadata.name as $a|.status.operationState.syncResult.resources[]?|select(.hookType and .kind=="Job")|"hook job, runs again on sync: \($a) \(.name)"' "$D/before.apps.json" | tee "$D/hooks.txt"
  q -r "$JQ"' ours[]|.metadata.name as $a|[.status.operationState.syncResult.resources[]?|select(.hookType)|.name] as $h|.status.resources[]?|select(.kind=="Job" and (.name as $n|$h|index($n)|not))|"plain Job, can fail with \"field is immutable\": \($a) \(.name)"' "$D/before.apps.json"
  echo "-- preflight"
  app-chart-preflight --target "$TARGET" --render-timeout 300 --no-color --wide --all --save "$D/preflight.json" >"$D/preflight.txt" 2>&1; rc=$?
  sed -n '/^Target/,$p' "$D/preflight.txt" | { [ $rc = 0 ] && sed -n '/^Target/,/^$/p;/^APPLICATIONSET/,/^$/p;/^Verdict/,$p' || cat; }
  [ $rc = 0 ] || grep -q '^Target' "$D/preflight.txt" || tail -5 "$D/preflight.txt"
  cur=$(awk -F: '{print $NF}' <<<"$vers" | sort -uV | paste -sd, | sed 's/,/, /g')
  # 0.17.0 removed a pod template label: a bump across it restarts every Deployment once.
  restart=$(awk -F: '{print $NF}' <<<"$vers" | python3 -I -c 'import sys
v=lambda s:tuple(map(int,s.split(".")))
print(str(any(v(l.strip())<(0,17,0)<=v(sys.argv[1]) for l in sys.stdin)).lower())' "$TARGET") || restart=null
  sets=$(sed -n '/^APPLICATIONSET/,/^$/p' "$D/preflight.txt" | awk 'NR>1&&NF{i=NF-5; print $1": "$(i+1)"/"$i" ok"}')
  jq -n --arg c "$C" --arg t "$TARGET" --arg h "$head" --arg cur "$cur" --argjson rc $rc --argjson at "$(date +%s)" --argjson rs "$restart" --arg sets "$sets" \
    '{captain:$c,target:$t,head:$h,current:$cur,preflight_rc:$rc,at:$at,restart:$rs,sets:$sets}' >"$D/prepare.json"
  [ $rc = 0 ] || stop "preflight did not pass (exit $rc). Do not open a PR. Full report: $D/preflight.txt"
  if [ -z "$(awk -F: -v t="$TARGET" '$NF!=t' <<<"$vers")" ]; then echo "Already on $TARGET, nothing to do."; return; fi
  {
    echo "Starting app chart upgrade on $C"
    echo "• App chart: $cur → $TARGET"
    echo "• Preflight passed: $(paste -sd';' <<<"$sets" | sed 's/;/; /g')"
    jq -rs --argjson rs "$restart" '(map(select(.probe|not))|length) as $np
      | if $rs then "• Expected impact: \(length) Deployments restart once (rolling update)." + (if $np>0 then " \($np) have no readiness probe, so brief request errors are possible." else "" end)
        else "• Expected impact: no restarts expected from the version change" end' "$D/deploys.jsonl"
    [ -s "$D/hooks.txt" ] && echo "• These hook jobs run again: $(awk '{print $NF}' "$D/hooks.txt" | paste -sd' ')"
    q -r "$JQ"'bad|select(length>0)|"• Already not healthy before the change: \(map(.n)|join(", "))"' "$D/before.apps.json"
    echo "• Rollback: revert the PR"; echo "Alerts for this cluster are paused during the change."
  } >"$D/slack-start.txt"
  echo; echo "PREFLIGHT PASSED. Review the list above, then post this and pause alerts:"; echo; cat "$D/slack-start.txt"
}

pr() {
  [ -f "$D/prepare.json" ] || stop "run prepare first"
  [ "$(jq .preflight_rc "$D/prepare.json")" = 0 ] || stop "the last preflight did not pass"
  local age head vers n body f l v
  age=$(( ($(date +%s) - $(jq .at "$D/prepare.json")) / 3600 )); [ $age -lt $MAX_AGE_H ] || stop "the preflight is ${age}h old, run prepare again"
  [ -d "$REPO" ] || stop "clone is gone, run prepare again"
  [ -z "$(git -C "$REPO" status --porcelain)" ] || stop "$REPO has local changes"
  git -C "$REPO" fetch -q origin || die "git fetch failed"
  head=$(git -C "$REPO" rev-parse origin/HEAD); [ "$head" = "$(jq -r .head "$D/prepare.json")" ] || stop "the default branch moved since the preflight, run prepare again"
  if [ -n "$(git -C "$REPO" ls-remote --heads origin "$BRANCH")" ]; then
    n=$(gh pr list -R "$R" --head "$BRANCH" --state open --json url --jq '.[].url'); [ -z "$n" ] || stop "a PR is already open: $n"
    BRANCH=$BRANCH-$(date -u +%Y%m%d%H%M)   # left over from an earlier, merged or reverted attempt
  fi
  git -C "$REPO" checkout -q -B "$BRANCH" "$head"
  vers=$(find_versions | awk -F: -v t="$TARGET" '$NF!=t') || die "could not read the versions"
  [ -n "$vers" ] || stop "every app chart source is already on $TARGET"
  while IFS=: read -r f l v; do [[ "$v" =~ ^[0-9.]+$ ]] || stop "$f:$l has version '$v', edit it by hand"; sed -i "${l}s/${v//./\\.}/$TARGET/" "$f"; done <<<"$vers"
  n=$(wc -l <<<"$vers"); git -C "$REPO" --no-pager diff
  [ "$(git -C "$REPO" diff --numstat | awk '{a+=$1;d+=$2}END{print a+0,d+0}')" = "$n $n" ] || { git -C "$REPO" checkout -q .; stop "unexpected diff, nothing was pushed"; }
  if [ -n "$DRY" ]; then git -C "$REPO" checkout -q . ; echo "dry run: $n line(s) would change, nothing was pushed"; return; fi
  body="Bumps the GlueOps app chart to $TARGET.

| File | From | To |
|---|---|---|
$(while IFS=: read -r f l v; do echo "| \`${f#"$REPO"/}\` line $l | $v | $TARGET |"; done <<<"$vers")

**Preflight** (\`app-chart-preflight --target $TARGET\`, $(date -u -d "@$(jq .at "$D/prepare.json")" '+%F %H:%M UTC')): passed
$(jq -r .sets "$D/prepare.json" | sed 's/^/- /')

$(sed -n '/^• \(Expected\|These\|Already\)/s/^• /- /p' "$D/slack-start.txt")

**Rollback:** revert this PR.${PR_FOOTER:+

$PR_FOOTER}"
  local msg
  msg="chore: update app chart $(jq -r .current "$D/prepare.json") -> $TARGET"
  git -C "$REPO" commit -qam "$msg${COMMIT_TRAILER:+

$COMMIT_TRAILER}" && git -C "$REPO" push -q -u origin "$BRANCH" 2>/dev/null || die "commit or push failed"
  gh pr create -R "$R" --head "$BRANCH" --title "$msg" --body "$body" | tee "$D/pr-url.txt"
  [ -s "$D/pr-url.txt" ] || die "the branch was pushed but the PR was not created"
  echo "Review and merge it. Start validate now: it waits for the merge."
}

validate() {
  [ -s "$D/pr-url.txt" ] && [ -f "$D/before.apps.json" ] || stop "run prepare and pr first"
  local url m at end ok=0 base rev gen bad roll err A=$D/after.apps.json nss T=$D/traffic.txt first=1 seen now last=0 since
  url=$(cat "$D/pr-url.txt"); end=$((SECONDS+WAIT)); echo "waiting for the merge of $url"
  while :; do m=$(gh pr view "$url" --json state,mergeCommit --jq 'if .state=="CLOSED" then "CLOSED" else .mergeCommit.oid // "" end'); [ -n "$m" ] && break
    [ $SECONDS -lt $end ] || stop "not merged within ${WAIT}s"; sleep 5; done
  [ "$m" != CLOSED ] || stop "the PR was closed without a merge"
  at=$(gh pr view "$url" --json mergedAt --jq .mergedAt); echo "merged $at ($m)"
  trap disconnect EXIT; connect
  nss=$(tenant_ns "$D/before.apps.json"); base=$(q -c "$JQ"'bad|map(.n)' "$D/before.apps.json"); : >"$T"
  end=$((SECONDS+LIMIT))
  while [ $SECONDS -lt $end ]; do
    get_apps "$A" || { ok=0; sleep 5; continue; }
    rev=$(jq -r '.items[]|select(.metadata.name=="captain-manifests")|.status.sync|.revision // .revisions[0] // ""' "$A")
    [ "$rev" = "$m" ] && seen=1 || { git -C "$REPO" fetch -q origin 2>/dev/null; git -C "$REPO" merge-base --is-ancestor "$m" "$rev" 2>/dev/null && seen=1 || seen=0; }
    gen=$(q -r --arg t "$TARGET" "$JQ"'ours|"\(map(select(rev==$t))|length)/\(length)"' "$A")
    bad=$(q -r --argjson b "$base" "$JQ"'bad|map(select(.n as $n|$b|index($n)|not)|"\(.n)=\(.s)")|join(" ")' "$A")
    roll=; err=; now=$SECONDS; since=$([ $first ] && echo 300 || echo $((now-last+15))); last=$now
    for n in $nss; do
      roll+=$(kubectl get deploy -n "$n" -o json | jq -r '.items[]|select((.status.observedGeneration<.metadata.generation) or ((.status.updatedReplicas//0)<.spec.replicas) or ((.status.replicas//0)>.spec.replicas))|"\(.metadata.name) "' || echo "unknown ")
      err+=$(kubectl get pods -n "$n" --no-headers 2>/dev/null | awk '$3 ~ /CrashLoop|ImagePull|ErrImage|CreateContainer/ {printf "%s:%s ",$1,$3}')
      # Read logs while the rollout runs: on busy clusters they rotate away within minutes.
      for p in $(kubectl get pods -n glueops-core-public-traefik -o name 2>/dev/null); do kubectl logs -n glueops-core-public-traefik "$p" --since=${since}s --tail=-1 2>/dev/null; done \
        | jq -rR --arg n "-$n-" --arg at "$at" 'fromjson?|select(.DownstreamStatus and ((.RouterName//"")|contains($n)))|(.StartUTC//.time) as $t|select($t>=$at)|"\($t) \(.DownstreamStatus) \(.RequestHost//.RouterName) \(.RequestCount//"")"' >>"$T"
    done; first=
    echo "$(date -u +%T) merge-seen=$seen on-$TARGET=$gen not-healthy=$(wc -w <<<"$bad") restarting=$(wc -w <<<"$roll")${err:+ POD ERRORS: $err}"
    if [ $seen = 1 ] && [ "${gen%/*}" = "${gen#*/}" ] && [ -z "$bad$roll" ]; then ok=$((ok+1)); else ok=0; fi
    [ $ok -lt 4 ] || break
    sleep 10
  done
  sort -u -o "$T" "$T"
  local issues=()
  [ $ok -ge 4 ] || issues+=("not stable within ${LIMIT}s: on target $gen; not healthy: ${bad:-none}; restarting: ${roll:-none}")
  pods >"$D/after.pods.json" || issues+=("could not list pods")
  # Pod names change in a restart, so compare with the generated suffix removed.
  local np nj no
  np=$(jq -rn --slurpfile b "$D/before.pods.json" --slurpfile a "$D/after.pods.json" 'def k: "\(.namespace)/\(.name|sub("(-[a-z0-9]{8,10})?-[a-z0-9]{5}$";""))"; ($b[0]|map(k)) as $o|$a[0][]|select(k as $k|$o|index($k)|not)|"\(.namespace)/\(.name):\(.status)"' | paste -sd' ')
  [ -z "$np" ] || issues+=("new unhealthy pods: $np")
  nj=$(failed_jobs | comm -13 "$D/before.jobs.txt" - | paste -sd' '); [ -z "$nj" ] || issues+=("new failed jobs: $nj")
  no=$(q -r "$JQ"'ours[]|select((.status.operationState.phase//"Succeeded")!="Succeeded")|"\(.metadata.name): \(.status.operationState.phase) \(.status.operationState.message)"' "$A" | head -10 | paste -sd';'); [ -z "$no" ] || issues+=("sync errors: $no")
  echo "-- result"
  local tot healthy e5 traf
  tot=$(jq '.items|length' "$A"); healthy=$(q "$JQ"'(.items|length)-(bad|length)' "$A")
  echo "applications: $healthy/$tot Synced and Healthy (already not healthy before: $(jq -r 'join(" ")|if .=="" then "none" else . end' <<<"$base"))"
  if [ -s "$T" ]; then
    e5=$(awk '$2>=500' "$T" | wc -l); traf="$e5 of $(wc -l <"$T") logged requests failed with 5xx between $(head -1 "$T" | cut -c12-16) and $(tail -1 "$T" | cut -c12-16) UTC"
    echo "$traf (merged at ${at:11:5}; anything before the first log line was not measured)"; awk '$2>=500{print "  "substr($1,12,5),$2,$3}' "$T" | sort | uniq -c | head -20
  else traf="request errors were not measured"; echo "$traf (no public Traefik access logs)"; fi
  jq -n --arg c "$C" --arg u "$url" --arg at "$at" --arg m "$m" --arg h "$healthy/$tot" --arg g "$gen" --arg tr "$traf" '{captain:$c,pr:$u,merged:$at,commit:$m,healthy:$h,on_target:$g,traffic:$tr,issues:$ARGS.positional}' --args ${issues[@]+"${issues[@]}"} >"$D/validate.json"
  if [ ${#issues[@]} -gt 0 ]; then printf 'ATTENTION: %s\n' "${issues[@]}"; echo "Find the cause before resuming alerts or starting another captain. Rollback: revert $url"; exit 1; fi
  { echo "Done: $C is on app chart $TARGET."; echo "$gen apps upgraded, $healthy/$tot apps Synced and Healthy, no new unhealthy pods. $traf."
    jq -r 'select(length>0)|"Not healthy before the change either: \(join(", "))."' <<<"$base"; echo "Alerts can be resumed."; } >"$D/slack-done.txt"
  echo; echo "VALIDATED. Post this and resume alerts:"; echo; cat "$D/slack-done.txt"
}

cleanup_repo() {
  [ -d "$REPO" ] || return 0
  [ -z "$(git -C "$REPO" status --porcelain)" ] && [ -z "$(git -C "$REPO" log --branches --not --remotes --oneline)" ] || { echo "STOP: $REPO has unpushed work, not removed" >&2; return 1; }
  rm -rf "$REPO"
}
cleanup() {
  if command -v gluekube-ssh >/dev/null && [ -s "$D/forward.json" ]; then gluekube-ssh port-forward stop "$C" --yes >/dev/null 2>&1; fi
  rm -f "$KUBECONFIG" "$D/forward.json" "$D/forward.err"; cleanup_repo || exit 1
  echo "cleaned up $C (reports kept in $D)"
}

status() {
  echo "| Captain | Preflight | PR | Merged (UTC) | Apps healthy | Result |"; echo "|---|---|---|---|---|---|"
  local d v
  for d in "$ROOT/$TARGET"/*/; do [ -f "$d/prepare.json" ] || continue; v=$d/validate.json; [ -f "$v" ] || v=/dev/null
    jq -r --arg pr "$(cat "$d/pr-url.txt" 2>/dev/null)" --slurpfile v "$v" '($v[0]//{}) as $v|"| \(.captain) | \(if .preflight_rc==0 then "passed" else "STOPPED" end) | \($pr) | \($v.merged//"") | \($v.healthy//"") | \(if $v.issues==null then (if $pr=="" then "not started" else "PR open or not validated" end) elif ($v.issues|length)==0 then "validated" else ($v.issues|join("; ")) end) |"' "$d/prepare.json"
  done
}

$CMD
