# 0001 Shared deploy components

Status: accepted, 2026-10-08.
Implementation: phase 1 (this repository); consumers migrated to v1.0.0 on 2026-10-09.

## Context

Several components deployed with Kamal through copies of the same composite actions, hook helpers
and scripts. The copies had drifted: different Kamal versions (2.2.2 to 2.4.0), different Terraform
output parsing, different rollback and retry behaviour, and a role-reconciliation script that
silently never ran because it compared against a configuration format Kamal no longer prints.
Fixes landed in one copy and not in the others.

[0004](0004-inventory-reader-and-opentofu-actions.md) adds `tofu-check`, the one CI toolchain
action this repository shares; the rest of this record stands as written below.

## Decision

1. **One public repository of independent composite actions**: `setup`, `deploy`, `operations`,
   and the CI helpers `dependabot-merge` and `revision-check` (plus `tofu-check`, from 0004).
   Each resolves its own scripts through `github.action_path`, never through the consumer's
   checkout, so the code that runs is the code at the pinned SHA.
2. **Pinned by full commit SHA** in consumers, with the release as a comment, updated by one
   grouped weekly Dependabot pull request. References are allowed only in top-level
   `.github/workflows/*.yml`: Dependabot does not see deeper files and a reference elsewhere
   could pin a second revision. The revision check enforces a single revision and the location
   rule.
3. **Ruby 3.3 and Kamal 2.10.1 locked** by `Gemfile.lock`. Not 2.10.0: it reads every accessory
   volume that is not an absolute path as a host path relative to `$PWD`, so a Docker named
   volume (`name:/data`) becomes a bind mount of `$PWD/name`, an empty directory in the SSH
   user's home, instead of the accessory's data. 2.10.1's only change passes an accessory's
   `volumes:` entry to `docker run` as written
   ([basecamp/kamal#1738](https://github.com/basecamp/kamal/pull/1738)).
4. **Deploy invariants live in one place** (`lib/ci_deploy/deploy.rb`): one explicit version for
   build and deploy; a failed build or missing prebuilt image changes no host; metadata,
   notifications and rollback are centralised; cleanup and notification run after failures and
   the original result is preserved. The rollback policy is explicit, `auto` or `off`, and
   required with no default, so a component that relies on automatic rollback cannot lose it by
   omitting the input.
5. **Hook order and commands stay local.** The shared part is the mechanism (role
   reconciliation, executors for new image or live container with an explicit choice,
   parametrised host control), not the per-component sequence.
6. **The proxy is never changed by a deploy.** Kamal 2.10's default proxy version (v0.9.0) is
   used without an override in configuration; restart and reboot are catalog operations that
   require an explicit target.
7. **Operations take argument vectors.** Free Kamal arguments are split like shell words and
   passed without `eval` or a runner shell.
8. **No CI toolchain actions.** Node, PHP, Terraform and container steps stay in each component.
   Each such action would wrap a few lines of a component's own CI around a third-party action;
   moving those lines behind a pinned shared action adds a level of indirection and a release
   step for every change, for little gain. Reintroducing one is a new decision with its own
   record, as 0004 is for `tofu-check`.
9. **No local launcher.** Deploys and operations run only through the actions: the user never
   deploys from a workstation, so a launcher would be code to maintain and keep identical in every
   component without a caller. When the actions cannot run, the manual
   [break-glass procedure](../adoption.md#running-kamal-by-hand-break-glass), with no launcher,
   applies.
10. **`branch-policy: enforce` guards the production destination only.** The production
    destination (or no destination) deploys only from the production branch; the production
    branch may deploy to any other destination. The other `enforce` checks hold: the checkout
    must be the workflow's commit, and a checkout whose commit git cannot read is refused. The
    consumers retire their long-lived `dev` branch, and staging is deployed only by hand,
    resetting it to the production branch on demand.

## Alternatives considered

- **Reusable workflows** instead of composite actions: they hide steps from the consumer's job,
  cannot share a job's checkout and SSH state with local steps, and fix the job layout. Rejected.
- **A gem** installed in each component: adds a release channel separate from the action pins and
  lets the action code and the Ruby code drift. Rejected; the bundle comes from the same SHA.
- **Moving tags** (`@v1`): convenient, but mutable and not reviewable. Rejected for SHA pins.
- **Pinning the proxy version in the shared configuration helpers**: would make every deploy an
  implicit proxy change on shared hosts. Rejected.
- **Shared Node, PHP, Terraform and container actions.** Built in phase 1 and cut before release,
  for the reason in decision 8.
- **A local launcher** (`ci-deploy-local`) installing the same bundle on a workstation. Built in
  phase 1 and cut before release, for the reason in decision 9.
- **Refusing the production branch for any non-production destination**, with
  `branch-policy: off` on the manual staging deploy. Rejected: `off` also drops the
  workflow-commit check and the no-destination guard.

## Consequences

- Behaviour changes for consumers are listed in [adoption](../adoption.md), notably that role
  reconciliation now actually removes orphaned containers.
- Hosts still on kamal-proxy older than v0.9.0 need the explicit [proxy procedure](../proxy.md)
  before their first Kamal 2.10 deploy.
- Kamal 2.10's `proxy reboot` has no `--image-version`; a specific proxy version can only come from
  the host's boot configuration or Kamal's minimum.
- A ci-deploy release is a SHA plus tag ([releasing](../releasing.md)); reverting is reverting the
  pin bump ([reverting](../reverting.md)).
- A component adopts the setup, deploy and operations actions, the hook helpers,
  `dependabot-merge` and the revision check, and keeps its own toolchain steps.
- Production is guarded only when `production-destination` names the production destination
  exactly: nothing catches a misnamed one. The branch no longer implies the environment, so a
  consumer selects its GitHub environment and hook behaviour by destination.
- Under Kamal 2.10.1 an accessory with a named volume mounts the volume, and a relative host path
  (`data/sub:/data`, `./data:/data`) is passed to Docker unchanged instead of being prefixed with
  `$PWD`. An accessory with a named volume booted under v1.0.0 to v1.2.0 keeps running on
  `$HOME/<name>` until its next `kamal accessory boot` or `reboot`, which then mounts the Docker
  volume; its data must be moved into the volume first. No consumer scanned on 2026-12-04 was
  affected.

## Evidence and limits

The deploy flow, hooks, operations and proxy upgrade are covered by the unit suite and by the
integration suite (`script/integration`), which deploys to disposable Docker-in-Docker hosts over
SSH, including two applications sharing one proxy upgraded from v0.8.1 to v0.9.0. Neither
exercises a real registry with authentication, Terraform Cloud, or real notification endpoints;
those paths are covered by unit tests with stubs only.

The branch policy is covered by the unit and CLI-process tests. The remote-consumption workflow
runs on pull requests, whose ref is never the production branch, so no remote run exercises a
production-branch deploy to staging.

This repository's only accessory test uses an absolute path; the named-volume behaviour rests on
upstream's `volume args with docker named volume` test and the v2.10.0...v2.10.1 comparison.
