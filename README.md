# ci-deploy

Shared GitHub Actions for deploying and operating applications with
[Kamal](https://kamal-deploy.org), and for checking OpenTofu code. One pinned revision of this
repository provides the Kamal version, the deploy flow, the hook helpers, the operations catalog
and the OpenTofu check `tofu-check`.

Released under the MIT licence; see `LICENSE`.

## Components

| Directory | What it does |
| --- | --- |
| `setup/` | Pins the SSH host keys (`known-hosts`, required) so every SSH connection of the job refuses a host whose key is missing or different, checks out the component at the workflow's commit, installs Ruby 3.3 and the locked Kamal (2.10.1), loads the SSH key, exports variables and secrets, copies the Kamal secrets file, puts this revision's helpers on `PATH` and exports `BUNDLE_GEMFILE` and `RUBYLIB` for the rest of the job. Given the deploy's destination (`report-destination`), it reports its own failure to Rollbar as a failed deploy, since GitHub then skips the deploy action. |
| `deploy/` | Builds (or checks) one explicit image version, deploys exactly that version, rolls back if the required `rollback` input says so, then always runs cleanup and Rollbar reporting and re-raises the deploy's own result. |
| `operations/` | The operations catalog: accessories, commands on hosts or in the app, consoles per stack, logs, proxy details, restart and reboot (explicit target only), free Kamal arguments. |
| `dependabot-merge/` | Merges a Dependabot security fix inside the caret range with an open alert; optionally dispatches the deploy workflow. |
| `tofu-check/` | Checks OpenTofu code without credentials: `fmt -check`, then in every root (a directory with a `backend.tf`) `init -backend=false`, `validate`, and `test` when it has `tests/`; reports every failure, then fails. |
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
    steps:
      - uses: marcortola/ci-deploy/setup@<sha> # v4.0.0
        with:
          known-hosts: ${{ vars.KNOWN_HOSTS }}   # required: see Migrating from v1 to v2
          config: etc/kamal/deploy.yml
          vars: ${{ toJSON(vars) }}   # WEB_SERVER_IPS, ... written by the OpenTofu roots
          secrets: ${{ toJSON(secrets) }}
          ssh-private-key: ${{ secrets.SSH_PRIVATE_KEY }}
          ssh-user: deploy
          report-destination: staging   # the deploy's destination: a setup failure reaches Rollbar

      - uses: marcortola/ci-deploy/deploy@<sha> # v4.0.0
        with:
          destination: staging
          rollback: "off"   # required: auto or off

  quality-gate:   # the CI job every pull request runs
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@<sha> # v7.0.1
      - uses: marcortola/ci-deploy/revision-check@<sha> # v4.0.0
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
- [Decisions](docs/decisions/README.md).

## OpenTofu

**Deploy variables.** Each OpenTofu root writes the values deploys need from it, server addresses
and `KNOWN_HOSTS`, as GitHub Actions variables of the deploying repository: environment variables
where it has environments, repository variables otherwise; a job reads environment variables only
when it declares that `environment:`. Setup exports them through `vars: ${{ toJSON(vars) }}` and
pins `known-hosts: ${{ vars.KNOWN_HOSTS }}`, so a deploy job holds no infrastructure credential
and reads no state. Write a list comma-separated; `CiDeploy::Hosts`
reads any mix of commas and whitespace, and `CiDeploy::Hosts.first` takes the first host. A
variable is public to the repository's workflows and lands in their logs, so a secret stays a
GitHub secret, passed through `secrets`.

**Checking the code.** `tofu-check` runs on pull requests without credentials: it installs
OpenTofu (`tofu-version`, default 1.13.11), checks formatting under `path`, then initialises
every root without its backend, validates it and runs its `tests/`. A root with an S3 backend
and state encryption through KMS checks the same way, since none of these reads state.

```yaml
- uses: actions/checkout@<sha> # v7.0.1
- uses: marcortola/ci-deploy/tofu-check@<sha> # v4.0.0
  with:
    path: infra
```

## Migrating to v4

v4 reads no infrastructure output: setup's `outputs-map`, `terraform-token`, `terraform-workspace`
and `terraform-address` are gone, and each value a deploy used to look up arrives as a GitHub
Actions variable the OpenTofu root writes. GitHub only warns about an input an action does not
declare, so a setup step still passing them goes on without those values; a configuration that
reads its hosts with `CiDeploy::Hosts` then fails naming the variable that holds none, but any
other read of a mapped name gets an empty or stale value silently, so move every line before
bumping. A call site still on v1.x applies [Migrating from v1 to v2](#migrating-from-v1-to-v2)
first: `known-hosts` is required. v3.0.0 is superseded by v4.0.0: a call site on it drops every
input v4 does not declare, passes `known-hosts`, removes `id-token: write` where only setup needed
it, and removes every step using an action v4 no longer ships. To move:

1. Have the root that produces each value an `outputs-map` line exported write it as a GitHub
   Actions variable under the line's name (`WEB_SERVER_IPS`), lists comma-separated. A line
   that took the first element (`output[0]`) becomes a variable holding one host, or reads the
   list with `CiDeploy::Hosts.first` in the configuration.
2. Check that `vars: ${{ toJSON(vars) }}` reaches setup, so the new variables are exported. A
   value read from a sensitive output becomes a secret of the environment, passed through
   `secrets`.
3. Drop `outputs-map`, the `terraform-*` inputs and their token secret.
4. Add `tofu-check` to the pull-request checks of the repository holding the roots.
5. Move every reference to the v4.0.0 SHA.
6. Give every repository that now references ci-deploy, the one holding the roots included, the
   [Dependabot template](docs/dependabot.md)'s weekly entry.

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
by address (a root's address variable) is written as that address. A host Kamal reaches by name is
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
  back from the servers' cloud-init): the OpenTofu root writes them as the `KNOWN_HOSTS`
  variable (see [OpenTofu](#opentofu)), which setup reads as above.

A rebuilt or reinstalled server presents a new key and is refused until the variable is updated:
that refusal is the point, so update the value only once the new key is checked the same way.

**From v1.2.0 or older.** v1.2.1 locks Kamal 2.10.1, which passes an accessory's `volumes:` entry to
Docker as written ([record 0001](docs/decisions/0001-shared-deploy-components.md#consequences)):
a relative host path (`data/textfile:/textfile`) is no longer prefixed with `$PWD`, so Docker reads
it as a named volume and the accessory boots on an empty one. Write such a path as
`$PWD/data/textfile:/textfile`, which renders the argument v1.2.0 passed.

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
