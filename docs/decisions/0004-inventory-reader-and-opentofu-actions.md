# 0004 Deploy values from root-managed variables; share the OpenTofu check

Status: accepted, 2026-12-10.
Implementation: the removal of setup's HCP reader and `outputs-map`, and the `tofu-check` action
(`lib/sh/tofu-check.sh`); released in v4.0.0. v3.0.0 carried a published inventory this record
no longer holds (see the alternatives) and should not be adopted.

## Context

Up to v2.0.0, setup's `outputs-map` read a workspace's outputs from the HCP Terraform API with a
long-lived API token. The infrastructure behind the consumers moves to OpenTofu, and the HCP API
stopped answering on 2026-12-09, so no deploy that maps an output can run. Deploys still need a
few facts about the infrastructure: server addresses and, since
[0003](0003-pin-ssh-host-keys.md), the servers' host keys. The infrastructure is applied from the
user's own terminal, with state in Cloudflare R2: there is no AWS account for its state, no
GitHub OIDC role and no apply in CI.

The infrastructure repositories also copy the same CI loop (format check, then per root an init
without backend, retried, and validate) from one to another; some have drifted to a hard-coded
list of roots, which silently skips a new one. The loop has to be rewritten for OpenTofu in all of
them at once. [0001](0001-shared-deploy-components.md) keeps CI toolchain actions out of this
repository; this record is the new decision 0001 asks for, for `tofu-check` only.

## Decision

1. **Each OpenTofu root writes the deploy values it produces as GitHub Actions variables**
   (environment variables, or repository variables where the repository has no environment),
   lists comma-separated, and the host keys as `KNOWN_HOSTS`. setup exports them through `vars`
   like any other variable and reads nothing from the infrastructure; a caller passes
   `KNOWN_HOSTS` as [0003](0003-pin-ssh-host-keys.md)'s required `known-hosts`. A value a deploy
   needs secret stays an environment secret, never a variable, since setup prints what it
   exports.
2. **The HCP reader is removed**, with its inputs (`terraform-token`, `terraform-workspace`,
   `terraform-address`), `outputs-map` and their tests.
3. **`tofu-check` is shared.** It installs OpenTofu (pinned `opentofu/setup-opentofu`, default
   1.13.11), caches provider plugins, runs `tofu fmt -check -recursive`, discovers roots by
   `backend.tf` under `path` (a `roots` input overrides), and per root runs
   `init -backend=false -lockfile=readonly` with three attempts, `validate`, and `test` when
   `tests/` exists. A failing root does not stop the others; the step fails at the end naming
   every failure. It needs no credentials. Plan, apply and the variables each root writes stay
   in each infrastructure repository.

## Alternatives considered

- **Keep HCP, or read the OpenTofu state directly.** HCP is the outage being replaced. Reading the
  state would give deploy jobs the state, which holds every sensitive value.
- **A published inventory on S3, read through GitHub OIDC.** After each apply the infrastructure
  published every non-sensitive output as one JSON object per environment
  (`inventory-publish`), and setup assumed a reader role and fetched it for `outputs-map` and
  `known-hosts-output`. Shipped in v3.0.0 and withdrawn on 2026-12-10: with no AWS account, no OIDC role and no CI apply job, nothing is left to host or
  read the object, and the objection to variables (a write token in a CI apply job) no longer
  holds. v4.0.0 removes it.
- **The same inventory on R2** with a static read token per app repository. Rejected: it keeps a
  reader, a token per repository and a publish step for values a root can write as variables
  directly.
- **Keep the CI loop per repository.** The status quo of 0001; it is the copy that drifted. A
  shared action changes behaviour only on a release the caller pins.

## Consequences

- v4.0.0 is a major release: `outputs-map`, `known-hosts-output` and the inventory inputs are
  gone, and a caller passes the root-written variables through `vars`, so a deploy job holds no
  infrastructure credential.
- setup cannot read a sensitive output, as v2 could (masked); such a secret moves to the
  environment's secrets.
- This repository now releases for infrastructure repositories too: a change to `tofu-check`
  follows the same pinning and re-pin procedure as the deploy actions.

## Evidence and limits

The remote-consumption workflow runs the published `tofu-check` with the real OpenTofu on
fixtures carrying an S3 backend and a KMS state encryption block, with no AWS environment,
passing on clean roots and failing with both failures named; locally the same commands passed
with OpenTofu 1.13.1 under an empty environment.

Root-written environment variables reaching setup through `toJSON(vars)` are tested only with
literal JSON in the remote consumer; the first root-managed deploy (calcuonline) is the
end-to-end proof.
