---
name: app-chart-release
description: >-
  Roll out a GlueOps app chart version to captain clusters, one captain at a time: preflight,
  Slack announcement draft, version bump PR, rollout validation, cleanup. Use when asked to
  upgrade, bump or release the app chart (or "helm chart") on one or more captains, to continue
  or resume such a rollout, to check whether a captain is safe to bump, or to report which
  captains are done.
compatibility: >-
  Requires a GlueOps codespace (app-chart-preflight, captain-utils, gluekube-ssh, argocd, kubectl,
  aws, jq, python3) and gh with write access to the captain repos.
---

# App chart release

Moves captains to a new version of the GlueOps app chart (chart `app` from
`helm.gpkg.io/project-template`). The change per captain is one PR to its repo
(`production-captains/<fqdn>`) that edits `targetRevision`; Argo CD does the rest.

This is not the platform release (`captain-utils crds | argocd | platform`). Do not mix the two.

> ⚠️ **Run with a human in the loop.** These PRs restart production workloads. A person posts in
> Slack, pauses alerts, merges, and resumes alerts. Never merge a PR, push to the default branch,
> post to Slack, or change a cluster directly.

## Before starting

Get these from the person running the release:

1. **Target version.** Read the chart's release notes between the current and target versions for
   breaking changes: `gh release list -R GlueOps/project-template-helm-chart-app`, and the
   "Upgrading from" sections of its README.
2. **Captain list and order.** Nonprod first, then prod; smallest first within each. Confirm any
   captain that looks retired or replaced.
3. **AutoGlue profile** for GlueKube captains (`gluekube-ssh profile list`). EKS captains are
   detected automatically.

Set a shortcut. Use the script path inside this skill's directory:

```bash
alias acr=/path/to/app-chart-release/scripts/app-chart-release.sh
```

## Loop: one captain at a time

Finish every step for a captain before starting the next.

### 1. Prepare (read-only)

```bash
acr prepare <fqdn> --target <version> [--profile <name>]
```

Saves a health baseline, runs the preflight, and prints a Slack draft. It takes one to six minutes
depending on the number of apps.

- **Stopped by the preflight:** do not open a PR. See "When the preflight fails".
- **Passed:** report the result and these risks before asking for the go-ahead:
  - Deployments **without a readiness probe** can return errors for a few seconds when they restart,
    even with several replicas.
  - **Hook jobs** (usually database migrations) run again on the sync.
  - **Single-replica** and **Recreate** workloads can have a short outage.
  - Apps that were **already unhealthy**, so they are not blamed on this change later.

**Wait** until the person says the message is posted and alerts are paused, and agrees to the timing.

### 2. Open the PR

```bash
acr pr <fqdn> --target <version> --dry-run   # optional: show the change only
acr pr <fqdn> --target <version>
```

Refuses to run if the preflight failed, is over 24 hours old, or the repo changed since. Do not work
around a refusal; run `prepare` again. An agent can set `COMMIT_TRAILER` and `PR_FOOTER` to add its
attribution lines.

### 3. Validate

```bash
acr validate <fqdn> --target <version>
```

Start this **before** the person merges. It waits for the merge, then watches until the rollout is
stable. Starting early matters: on busy clusters the request logs rotate away within minutes. It can
run for up to 30 minutes, so run it in the background if commands have a time limit.

It passes only when every app is on the target version, every Deployment has finished restarting, and
nothing is unhealthy that was healthy before.

- **VALIDATED:** give the person the "done" message, so they can post it and resume alerts.
- **ATTENTION:** alerts stay paused. Find the cause (pod logs, ReplicaSet history, image tags) and
  report it. Rollback is a revert of the PR, and it is the person's decision. A rollback restarts the
  same workloads again.

"Healthy" does not prove an app without a readiness probe is serving traffic. Check the reported 5xx
count too. A 403 from a public URL is often CloudFront blocking automated requests, so check the
Traefik logs before calling it an outage.

### 4. Clean up

```bash
acr cleanup <fqdn> --target <version>
```

Removes the clone, kubeconfig and port-forward. Always do this, also for a captain that was stopped.
Reports stay in `~/app-chart-release/<version>/<fqdn>/`.

## When the preflight fails

The full report is in `preflight.txt` in the captain's report directory.

- **`diff`**: the new chart would change what a container receives. Report the app, the field, and the
  old and new values. The fix belongs in the customer's values repo. Write a short note for them:
  what was found, the impact, and the exact change. Run `prepare` again once they have merged it.
- **`error`** or **`unknown`**: the render failed or timed out. Find out why; never treat it as a pass.
- **`skipped`**: the ApplicationSet has no apps, so there was nothing to check. This does not block,
  but say so.

Continue with other captains in the meantime.

## Hand over or resume

`acr status --target <version>` prints a Markdown table of every captain handled from this machine. Add
the captains not started yet and the reason for any that are blocked, then share it. The reports are
local files: copy `~/app-chart-release/` if someone else continues in another codespace. Without it,
the PR list of each captain repo shows what is done; run `prepare` again for the rest.

## Rules learned the hard way

- **No PR without a passing preflight**, even for a small bump or when access is missing. A skipped
  preflight has broken an app before. If there is no cluster access, the captain is blocked.
- **Do not edit versions with a YAML tool.** Some ApplicationSets keep a second copy inside a
  `templatePatch` string that YAML tools do not see. The script finds both.
- **Crossing 0.17.0 restarts every Deployment once**, because a pod template label was removed.
- **Crossing 0.18.0 changes quoting** in `command` and `args`. A value such as `'"no"'` used to lose
  its extra quotes and now keeps them. The fix is one layer of quotes: `"no"`.
- **Never print a captain's `.env`** or put it in a report. It contains cloud credentials.
- **Customer names and findings do not belong in this repo.** It is public.
