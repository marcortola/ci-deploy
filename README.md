# ci-deploy

Shared GitHub Actions for deploying and operating applications with
[Kamal](https://kamal-deploy.org), and for checking OpenTofu code and publishing its outputs.
One pinned revision of this repository provides the Kamal version, the deploy flow, the hook
helpers, the operations catalog and the OpenTofu actions `tofu-check` and `inventory-publish`.

Released under the MIT licence; see `LICENSE`.

## Components

| Directory | What it does |
| --- | --- |
| `setup/` | Pins the SSH host keys (`known-hosts`, or `known-hosts-output` from the inventory; one is required) so every SSH connection of the job refuses a host whose key is missing or different, checks out the component at the workflow's commit, installs Ruby 3.3 and the locked Kamal (2.10.1), reads the infrastructure's [inventory](#the-inventory) from S3 through GitHub OIDC when `outputs-map` or `known-hosts-output` asks for it, loads the SSH key, exports variables, secrets and inventory outputs, copies the Kamal secrets file, puts this revision's helpers on `PATH` and exports `BUNDLE_GEMFILE` and `RUBYLIB` for the rest of the job. Given the deploy's destination (`report-destination`), it reports its own failure to Rollbar as a failed deploy, since GitHub then skips the deploy action. |
| `deploy/` | Builds (or checks) one explicit image version, deploys exactly that version, rolls back if the required `rollback` input says so, then always runs cleanup and Rollbar reporting and re-raises the deploy's own result. |
| `operations/` | The operations catalog: accessories, commands on hosts or in the app, consoles per stack, logs, proxy details, restart and reboot (explicit target only), free Kamal arguments. |
| `dependabot-merge/` | Merges a Dependabot security fix inside the caret range with an open alert; optionally dispatches the deploy workflow. |
| `tofu-check/` | Checks OpenTofu code without credentials: `fmt -check`, then in every root (a directory with a `backend.tf`) `init -backend=false`, `validate`, and `test` when it has `tests/`; reports every failure, then fails. |
| `inventory-publish/` | Publishes an applied OpenTofu root's non-sensitive outputs as the [inventory](#the-inventory) setup reads, refusing a malformed `known_hosts` output. Shell steps only, with the calling job's AWS credentials. |
| `revision-check/` | Fails unless a component references this repository only from top-level workflows (every file git knows about is scanned), all pinned to one full SHA. |
| `lib/sh/hooks.sh` | Helpers Kamal hooks source to run a command from the incoming image or in the live container. |
| `bin/` | `kamal` (the locked version), `ci-deploy-reconcile-removed-roles`, `ci-deploy-host-control`, `ci-deploy-push-env` (the env push before each deploy); on `PATH` after setup. |

Every action finds its scripts through `github.action_path`, never through the consumer's checkout,
so a component pinned to a SHA runs exactly that SHA's code.

## Usage

Pin every reference to the same full commit SHA, with the release as a comment, in top-level
workflows only (`.github/workflows/*.yml`, never `.github/workflows/shared/**`):

```yaml
jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:        # replaces the workflow's permissions: list every scope the job uses
      contents: read
      id-token: write   # setup reads the inventory through GitHub OIDC
    steps:
      - uses: marcortola/ci-deploy/setup@<sha> # v3.0.0
        with:
          known-hosts-output: known_hosts   # or known-hosts: see Migrating from v1 to v2
          config: etc/kamal/deploy.yml
          vars: ${{ toJSON(vars) }}         # INVENTORY_ROLE_ARN, INVENTORY_BUCKET, INVENTORY_KEY
          secrets: ${{ toJSON(secrets) }}
          outputs-map: |
            WEB_SERVER_IPS=web_server_ips
            DATABASE_SERVER_IPS=database_server_ips[0]
          ssh-private-key: ${{ secrets.SSH_PRIVATE_KEY }}
          ssh-user: deploy
          report-destination: staging   # the deploy's destination: a setup failure reaches Rollbar

      - uses: marcortola/ci-deploy/deploy@<sha> # v3.0.0
        with:
          destination: staging
          rollback: "off"   # required: auto or off

  quality-gate:   # the CI job every pull request runs
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@<sha> # v7.0.1
      - uses: marcortola/ci-deploy/revision-check@<sha> # v3.0.0
      # ... the component's install, lint and test steps
```

Run `revision-check` as a step of the job every pull request already runs, right after its
checkout, rather than as a job of its own: it takes seconds, and a separate job bills a full runner
minute on every run.

Each action's `action.yml` documents its inputs and outputs. The guides:

- [Adopting ci-deploy in a component](docs/adoption.md), with every place the existing
  implementations diverge and the input that covers each.
- [Hooks](docs/hooks.md): the helpers, container selection and examples.
- [Operations](docs/operations.md): the catalog and its guards.
- [kamal-proxy pre-check and upgrade](docs/proxy.md).
- [Dependabot](docs/dependabot.md): the consumer template.
- [Reverting](docs/reverting.md): undoing an adoption or a bad release.
- [Releasing](docs/releasing.md).
- [Design records](docs/design-records/README.md).

## The inventory

The infrastructure publishes what deploys need to know about it, server addresses and host keys,
as one JSON object on S3 per environment: every non-sensitive output of an OpenTofu root, by
name, with its value as `tofu output -json` gives it.

```json
{
  "database_server_ips": ["192.0.2.30"],
  "known_hosts": ["192.0.2.10 ssh-ed25519 AAAA..."],
  "web_server_ips": ["192.0.2.10", "192.0.2.11"]
}
```

`test/fixtures/inventory/inventory.json` is the format both sides test: `inventory-publish` writes
it from `tofu-output.json` beside it, and setup reads it.

**Publishing.** Run `inventory-publish` after every successful apply, one with no changes
included, so a re-run heals a failed publish; in the same job, with credentials that
may put the object. It drops sensitive outputs, never prints the raw output, and refuses to
upload when the root has no non-sensitive output (not applied, or the wrong root) or when an
output named `known_hosts` (or ending in `_known_hosts`) holds a line that is not
`host keytype base64-key`. With OpenTofu installed by `opentofu/setup-opentofu`, whose default
wrapper sets every call's stdout as a step output, it calls the unwrapped `tofu-bin`, so the
outputs never become step outputs:

```yaml
- run: tofu -chdir=infra/production apply -auto-approve
- uses: marcortola/ci-deploy/inventory-publish@<sha> # v3.0.0
  with:
    root: infra/production
    bucket: example-inventory
    key: inventory/production.json
```

A value in the inventory is readable by every deploy job of the environment and lands in its logs
(setup prints what it exports), so anything secret stays a sensitive output, which is never
published.

**Reading.** Setup reads the inventory only when `outputs-map` or `known-hosts-output` is set. It
assumes `inventory-role-arn` through GitHub OIDC, so the job's permissions need `id-token: write`
beside every scope the job already uses, and fetches `s3://inventory-bucket/inventory-key` with the runner's AWS
CLI. Each of the three defaults from a variable in `vars`: `INVENTORY_ROLE_ARN`,
`INVENTORY_BUCKET` and `INVENTORY_KEY`; an explicit input wins. Setting them as environment
variables of each GitHub environment points staging and production at their own objects with the
same workflow. `aws-region` (default `eu-central-1`) is an input only: an `AWS_*` variable in
`vars` would reach every later step. The session's credentials reach the fetch step alone, never
the job's environment: the deploy, the hooks and the component's own steps run without them.
Setup fails naming each variable it could not resolve, a missing `id-token` permission, a
missing `aws` CLI, a denied or missing object, and each mapped output that is missing or empty;
never a value.

The reader role needs one action on one object, and its trust only the repositories and
environments that deploy:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::example-inventory/inventory/production.json"
  }]
}
```

Without `s3:ListBucket`, S3 answers a missing object with `AccessDenied`, and setup's error says
to check the key as well as the policy.

**Mapping outputs.** `outputs-map` exports outputs as environment variables, one `NAME=output`
per line: lists comma-separated, `NAME=output[0]` for the first element, and a trailing `?` for an
output that may be missing or empty (exported as `""`). An output wins over a variable of the
same name.

**Checking the code.** `tofu-check` runs on pull requests without credentials: it installs
OpenTofu (`tofu-version`, default 1.13.11), checks formatting under `path`, then initialises
every root without its backend, validates it and runs its `tests/`. A root with an S3 backend
and state encryption through KMS checks the same way, since none of these reads state.

```yaml
- uses: actions/checkout@<sha> # v7.0.1
- uses: marcortola/ci-deploy/tofu-check@<sha> # v3.0.0
  with:
    path: infra
```

## Migrating from v2 to v3

v3 reads infrastructure outputs from the published inventory instead of the HCP Terraform API:
`terraform-token`, `terraform-workspace` and `terraform-address` are gone. GitHub only warns
about an input an action does not declare, so a setup step still passing them goes on to fail
while resolving the inventory, naming the variables or the permission it lacks. A call site still
on v1.x applies [Migrating from v1 to v2](#migrating-from-v1-to-v2) first. To move:

1. Publish each environment's inventory with `inventory-publish` after its apply, and create the
   reader role (above) with a trust for the deploying repositories and environments.
2. Set `INVENTORY_ROLE_ARN`, `INVENTORY_BUCKET` and `INVENTORY_KEY` as variables of each
   environment (or pass the inputs).
3. Sensitive outputs are not published: move a secret an `outputs-map` line read from a
   sensitive output to the environment's secrets (passed through `secrets`), and drop that line.
4. Add `id-token: write` to the permissions of every job whose setup has `outputs-map` or
   `known-hosts-output`. A job-level `permissions` block replaces the workflow's, so it lists every
   scope the job uses (`contents: read`, and for example `packages: write` when the job pushes
   images with `GITHUB_TOKEN`). When setup runs in a reusable workflow, its caller must grant
   `id-token: write` too: a called workflow cannot raise the permissions it receives.
5. Drop the `terraform-*` inputs and their token secret.
6. Optionally replace `known-hosts` with `known-hosts-output` once the inventory holds the keys.
7. Move every reference to the v3.0.0 SHA.

A job without `outputs-map` and `known-hosts-output`, such as an operations job, reads nothing and
needs no new permission.

## Migrating from v1 to v2

v2 checks SSH host keys. v1 trusted whatever key a host presented the first time the job reached
it, so a runner could not tell a server from an impostor at the same address. Now setup's
`known-hosts` input is required, and every SSH connection of the job refuses a host whose key is
not in it, or differs from it: Kamal's own (net-ssh), `ci-deploy-host-control`,
`ci-deploy-reconcile-removed-roles`, and any other `ssh` that reads `~/.ssh/config`. Setup fails
before it loads the SSH key or anything reaches a host, when the input is empty or a line is not
a known_hosts entry Kamal reads.

**What the input takes.** known_hosts lines, `host keytype base64-key`, one per host and key type,
as many hosts as the job reaches: every server and accessory host, a jump host (`ssh.proxy`) and a
remote builder. A host on a port other than 22 is written `[address]:port`, with the port Kamal
connects to (`ssh.port`): `[192.0.2.10]:2222 ssh-ed25519 AAAA...`. A host the configuration lists
by address (the inventory's IP outputs) is written as that address. A host Kamal reaches by name is
looked up under the name and the address it resolved to, and Kamal's known_hosts reader (SSHKit)
finds a plain line only when that one line names both: `web.example.com,192.0.2.10 ssh-ed25519
AAAA...` (or `[web.example.com]:2222,[192.0.2.10]:2222` on another port). The name alone, or the
name and the address on two lines, is not found and the host is refused; hashed lines, as
`ssh-keyscan -H` prints them, match on the name alone. Several hosts can share a line
(`192.0.2.10,192.0.2.11 ssh-ed25519 AAAA...`). Blank lines and `#` comments are ignored. Setup
refuses a line that pins nothing or that Kamal ignores: a fingerprint (`SHA256:...`), a bare
public key, a `@cert-authority` or `@revoked` line, a pattern (`*`, `?`, `!`), a port outside
brackets and a key type other than `ssh-ed25519`, `ecdsa-sha2-nistp256`, `-nistp384`,
`-nistp521`, `ssh-rsa` and `ssh-dss`. The value is public, so a repository or environment
variable holds it, not a secret:

```yaml
- uses: marcortola/ci-deploy/setup@<sha> # v2.0.0
  with:
    known-hosts: ${{ vars.KNOWN_HOSTS }}
```

**Getting the value.** Either:

- run `ssh-keyscan` once, from a network you trust, and check what it printed against the server
  itself before storing it: `ssh-keyscan -p 2222 192.0.2.10 192.0.2.11 > known_hosts`, then
  `ssh-keygen -lf known_hosts` here and `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the
  server (or its provider's console) must show the same fingerprints. `ssh-keyscan` prints one
  name per line, so scan a host Kamal reaches by name with `-H`, or add its address to each of
  its lines; or
- take it from the infrastructure when it knows the host keys (it generated them, or reads them
  back from the servers' cloud-init): publish them as an output of the root, `known_hosts`, in
  the [inventory](#the-inventory), and pass `known-hosts-output: known_hosts` instead of
  `known-hosts`. Setup reads the inventory before it pins the keys, and checks the lines as it
  checks the input.

A rebuilt or reinstalled server presents a new key and is refused until the variable is updated:
that refusal is the point, so update the value only once the new key is checked the same way.

**In a public repository.** Its run logs are public, and GitHub prints a step's inputs in them, so
the value of `known-hosts` shows in every run. A host key is no secret, but an origin address
behind a proxy such as Cloudflare is: it lets anyone reach the server around the proxy. Store
hashed lines (`ssh-keyscan -H`), which name no host and which Kamal matches as it does plain ones,
and keep them in a variable, never in a committed file. Hashing keeps the addresses out of the
input only: Kamal's own output names each host it connects to, so an origin that must stay hidden
also needs a firewall that admits only the proxy on its web ports.

**Limits.**

- Kamal reads the setting from `~/.ssh/config`. A configuration with `ssh: config: false`, or a
  `config` list of files without `~/.ssh/config`, makes Kamal skip it and trust new keys again;
  ci-deploy does not detect that (setup does not render the configuration), so remove the key.
- Git over SSH to github.com in the same job is checked too. GitHub-hosted runners ship its keys
  in `/etc/ssh/ssh_known_hosts`; elsewhere, add github.com's lines, checked against the
  fingerprints GitHub publishes.
- The keys go to `$HOME/.ssh`, where net-ssh looks. OpenSSH reads the home directory of the
  user's account instead; they are the same on GitHub-hosted runners, but a container job whose
  `HOME` differs leaves the helpers without the keys, and they refuse every host.
- By hand (see [running Kamal by hand](docs/adoption.md#running-kamal-by-hand-break-glass)), the
  helpers refuse a host missing from your own `~/.ssh/known_hosts`.

**Steps.** Store the value as a variable, add `known-hosts` to every setup step, then move every
reference to the v2.0.0 SHA; Dependabot's grouped pull request for v2.0.0 fails at setup until the
input is there.

## Development

The devShell (`nix develop`) provides Ruby 3.3, Bundler, ShellCheck, actionlint, git and jq.

```sh
nix develop --command bundle install
nix develop --command script/lint          # ShellCheck and actionlint
nix develop --command script/test          # unit suite (Minitest), includes a real `kamal config` render
nix develop --command script/integration   # slow: Docker-in-Docker servers, registry, two apps, proxy upgrade
script/check-remote-pin                     # the remote-consumption pin carries HEAD's action code
```

The integration suite needs Docker with privileged containers and binds 127.0.0.1:55000,
127.0.0.2:2222 and 127.0.0.3:2222. It removes everything it starts (`cid-it-*`) on exit;
`CI_DEPLOY_IT_KEEP=1` keeps the environment for inspection.
