# 0004 Read the published inventory; share the OpenTofu check and publish actions

Status: Accepted, 2026-12-10; amended 2026-12-10 (inventory superseded by root-managed GitHub
Actions variables, v4.0.0 removes it, see
[Amendment](#amendment-2026-12-10-inventory-superseded-by-root-managed-github-actions-variables)).
Supersedes, for `tofu-check` and `inventory-publish` only, the
"No CI toolchain actions" cut of [0001](0001-shared-deploy-components.md#amendment-2026-10-08-scope-cut).
Amends [0003](0003-pin-ssh-host-keys.md#amendment-2026-12-10-host-keys-from-the-inventory):
`known-hosts` or `known-hosts-output`, exactly one, pinned after the inventory steps.
Implementation: setup's inventory steps and inputs (`CiDeploy::Inventory`, the `inventory-inputs`,
`inventory-fetch` and `inventory-outputs` commands), the `tofu-check` and `inventory-publish`
actions (`lib/sh/tofu-check.sh`, `lib/sh/inventory-publish.sh`); not released when this record
was written (v3.0.0, a major release: inputs are removed).

## Context

Up to v2.0.0, setup's `outputs-map` read a workspace's outputs from the HCP Terraform API with a
long-lived API token. The infrastructure behind the consumers moves to OpenTofu with state in S3,
encrypted through KMS, and the HCP API stopped answering on 2026-12-09, so no deploy that maps an
output can run. Deploys still need a few facts about the infrastructure: server addresses and,
since [0003](0003-pin-ssh-host-keys.md), the servers' host keys.

The infrastructure repositories also copy the same CI loop (format check, then per root an init
without backend, retried, and validate) from one to another; some have drifted to a hard-coded
list of roots, which silently skips a new one. The loop has to be rewritten for OpenTofu in all of
them at once.

## Decision

1. **The inventory.** After each apply, the infrastructure publishes every non-sensitive output of
   the root as one flat JSON object (output name to the value `tofu output -json` gives) to S3,
   one object per environment. `test/fixtures/inventory/` holds the one format both sides test.
2. **setup reads it through GitHub OIDC**, and only when `outputs-map` or `known-hosts-output`
   asks for it. A first step resolves `inventory-role-arn`, `inventory-bucket` and
   `inventory-key` (an explicit input, else `INVENTORY_ROLE_ARN`, `INVENTORY_BUCKET` and
   `INVENTORY_KEY` from `vars`), and fails naming each one unresolved and a job without
   `id-token: write`. `aws-actions/configure-aws-credentials` then assumes the role with
   `output-credentials: true` and `output-env-credentials: false`, and only the fetch step maps
   those outputs into its own environment to run `aws s3api get-object`. The file goes to
   `RUNNER_TEMP`; later steps read the file, never the credentials. `aws-region` is an input with
   a default and not a variable, because an `AWS_*` variable in `vars` would be exported to every
   later step. No input takes an access key.
3. **`known-hosts-output`** names the inventory output holding the known_hosts lines, as an
   alternative to `known-hosts`; exactly one of the two is required, so pinning stays mandatory.
   The inventory is fetched before the keys are pinned, over HTTPS, so nothing reaches a host
   before pinning.
4. **The HCP reader is removed**, with its inputs (`terraform-token`, `terraform-workspace`,
   `terraform-address`) and tests.
5. **Two OpenTofu actions are shared.** `tofu-check` installs OpenTofu (pinned
   `opentofu/setup-opentofu`, default 1.13.11), caches provider plugins, runs
   `tofu fmt -check -recursive`, discovers roots by `backend.tf` under `path` (a `roots` input
   overrides), and per root runs `init -backend=false -lockfile=readonly` with three attempts,
   `validate`, and `test` when `tests/` exists. A failing root does not stop the others; the step
   fails at the end naming every failure. It needs no credentials. `inventory-publish` is shell
   steps only, since it runs beside the caller's apply credentials: it pipes `tofu output -json`
   straight into jq, drops sensitive outputs, checks the shape of each line of a `known_hosts`
   output, refuses an empty map (a root not applied, or the wrong one), and uploads with
   `aws s3 cp`. It calls the unwrapped binary (`tofu-bin`) when `opentofu/setup-opentofu`'s
   default wrapper is installed, since the wrapper sets each call's stdout as a step output,
   which a debug re-run logs. Plan and apply stay in each infrastructure repository,
   since its apply role trusts that repository's exact workflow file.

## Alternatives considered

- **Keep HCP, or read the OpenTofu state directly.** HCP is the outage being replaced. Reading the
  state would give deploy jobs the state bucket and its KMS key, which hold every sensitive value;
  the inventory gives them one object without secrets.
- **Publish the outputs as GitHub variables.** It needs a GitHub token with write access to every
  consumer's variables in the apply job, and the values then live in two places. One S3 object
  per environment keeps the infrastructure the only writer.
- **Export the session with `output-env-credentials: true`.** Simpler, but every later step (the
  deploy, Kamal hooks, the component's own steps) would hold credentials it never needs.
- **Read the inventory with Ruby's own HTTP and SigV4.** No CLI dependency, but signing code to
  own and test; GitHub-hosted Ubuntu runners ship AWS CLI v2, and setup names a missing CLI.
- **Keep the CI loop per repository.** The status quo of 0001's cut; it is the copy that drifted.
  A shared action changes behaviour only on a release the caller pins.

## Consequences

- v3.0.0 is a major release. A setup with `outputs-map` or `known-hosts-output` needs
  `id-token: write` in its job's permissions and the three variables; one without them reads
  nothing and needs no new permission, so operations jobs are unaffected.
- Every inventory value can reach a deploy job's log (setup prints what it exports): anything
  secret must stay a sensitive output, which is never published. setup therefore cannot read a
  sensitive output, as v2 could (masked); such a secret moves to the environment's secrets, and
  setup's missing-output error says that sensitive outputs are not published.
- The reader role needs `s3:GetObject` on one object; without `s3:ListBucket`, a missing object is
  `AccessDenied`, and setup's message says to check the key as well as the policy.
- This repository now releases for infrastructure repositories too: a change to `tofu-check` or
  `inventory-publish` follows the same pinning and re-pin procedure as the deploy actions.

## Evidence and limits

The unit suite runs setup's inventory commands as processes with a stubbed `aws`
(`test/unit/cli_test.rb`): inputs from `vars` and the override, no read without a map or
`known-hosts-output`, a missing variable and a missing OIDC permission named, `AccessDenied` and a
missing CLI, nothing written to `GITHUB_ENV` by the fetch, host keys from an output. The reader
(`test/unit/inventory_test.rb`) resolves the shared fixture, and `inventory-publish` turns
`tofu-output.json` into that same fixture with stubbed `tofu` and `aws`, also behind a stand-in
of setup-opentofu's wrapper that records its stdout as a step output, and refuses an empty map
(`test/unit/ci_scripts_test.rb`). `test/unit/actions_test.rb` checks that only the fetch step reads
the credential outputs. The remote-consumption workflow runs the published `tofu-check` with the
real OpenTofu on fixtures carrying an S3 backend and a KMS state encryption block, with no AWS
environment, passing on clean roots and failing with both failures named; locally the same
commands passed with OpenTofu 1.13.1 under an empty environment. It also runs `inventory-publish`
on a local root applied with the real OpenTofu behind setup-opentofu's default wrapper: the
upload must be the shared fixture, and the script, run as a top-level step, must set no step
output. That workflow runs every setup
with the inventory variables and no map, and one scenario with a map, which fails for lack of
`id-token: write`.

Not exercised: a real STS and S3 call. This repository has no AWS account its CI may assume, so
the role assumption and the object read are covered by stubs and by
`configure-aws-credentials`' own documentation (v6.3.2), until a consumer's first deploy.

## Amendment 2026-12-10: inventory superseded by root-managed GitHub Actions variables

Approved by the user, 2026-12-10: the infrastructure is applied from his own terminal, with state in
Cloudflare R2, and has no AWS account for its state, no GitHub OIDC role and no apply in CI. With
no CI apply job, the objection to publishing the outputs as GitHub variables (a write token in
that job) no longer holds, and nothing is left to host or read an S3 inventory.

- **Decisions 1 to 3 are withdrawn.** Each OpenTofu root writes the deploy values it produces as
  GitHub Actions variables (environment variables, or repository variables where the repository
  has no environment), lists comma-separated as setup's `outputs-map` wrote them, and the host
  keys as `KNOWN_HOSTS`. setup exports them through `vars` like any other variable; it reads
  nothing from the infrastructure. `known-hosts` is required again, as in
  [0003](0003-pin-ssh-host-keys.md#amendment-2026-12-10-inventory-withdrawn).
- **Decision 4 stands:** the HCP reader stays removed, and `outputs-map` goes with it.
- **Decision 5 stands for `tofu-check` only.** `inventory-publish` is removed.
- **v4.0.0 removes the inventory**: `CiDeploy::Inventory`, the `inventory-inputs`,
  `inventory-fetch` and `inventory-outputs` commands, setup's inventory inputs and steps,
  `known-hosts-output`, `outputs-map` and `inventory-publish`, with their tests and fixtures.
  v3.0.0, the only release that carried the inventory, is superseded and should not be adopted.
- The consequences on OIDC permissions, the reader role and sensitive outputs no longer apply. A
  value a deploy needs secret stays an environment secret, never a variable, since setup prints
  what it exports.
- **Alternative rejected: keep the inventory on R2** with a static read token per app repository.
  It keeps a reader, a token per repository and a publish step for values a root can write as
  variables directly.
- **Evidence limits:** root-written environment variables reaching setup through
  `toJSON(vars)` are tested only with literal JSON in the remote consumer; the first root-managed
  deploy (calcuonline) is the end-to-end proof.
