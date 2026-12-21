# Adopting ci-deploy in a component

A component adopts ci-deploy by replacing its own deploy plumbing (local composite actions,
inline scripts, hook helpers) with the shared actions, pinned to one SHA. Its commands, hook
phases and their order stay in the component.

## Steps

1. **Pick a release.** Use the SHA of a release tag (see [releasing](releasing.md)). Every
   reference in the component uses that full SHA with the release as a comment:
   `uses: marcortola/ci-deploy/deploy@<40-character sha> # v4.0.0`.
2. **Move every reference to a top-level workflow.** References belong in
   `.github/workflows/*.yml`. A local composite action under `.github/workflows/shared/` must not
   reference this repository: Dependabot's workflow entry would never update it, and the
   revision check rejects it. Inline the steps into the workflow, or keep the local action for
   component-specific steps only.
3. **Replace the setup.** One `setup` step replaces checkout, Ruby, Kamal installation, SSH agent,
   variable and secret export and secrets file copy. Remove the component's `Gemfile` entry for
   Kamal (or the `gem install kamal` step); the locked Kamal comes from this repository. The
   secrets file is copied to `.kamal/`; keep that copy git-ignored, or the working tree is dirty
   and the derived version carries an `_uncommitted_` suffix.

   Pass the known_hosts lines of every host the job reaches as `known-hosts` (required): setup
   pins them before the SSH key is loaded, and every SSH connection of the job refuses any other
   host key. The README's [Migrating from v1 to v2](../README.md#migrating-from-v1-to-v2) says
   what to put there and how to get it.

   A setup step that reaches no host, such as a configuration check in a pull-request job without
   an environment, still needs `known-hosts`: pass one literal line for the nonexistent
   `ci.invalid`, with the public half of a key generated once and discarded, so it pins no real
   host and trusts nothing. Use a literal, not `vars.KNOWN_HOSTS`, because GitHub does not
   document whether `vars` reach runs Dependabot triggers.

   In a deploy job, pass setup the same destination expression as the deploy step, as
   `report-destination` (and the deploy's `environment-name`, if it sets one, as
   `report-environment-name`; a configuration without destinations passes
   `report-environment-name: production`). When a setup step fails (a malformed `known-hosts`, a
   secret that cannot be exported, a missing secrets file), GitHub skips the deploy action and its
   reporting; setup then records a failed deploy in Rollbar (result `setup-failed`) and raises the
   critical item itself, with the token from `rollbar-token` or the secrets input. Leave both
   empty in operations jobs and configuration checks, which then stay silent.

   Put setup immediately before deploy: a failing step of the component's own between them
   skips the deploy action and is reported by neither. The report runs on whatever Ruby is on
   `PATH` when Ruby setup did not run (GitHub-hosted runners ship one); it needs Ruby 3.0 or
   later; without one (some self-hosted runners or container jobs) the report step fails without
   changing the job's result, and nothing reaches Rollbar.

   ```yaml
   - uses: marcortola/ci-deploy/setup@<sha> # v4.0.0
     with:
       known-hosts: ${{ vars.KNOWN_HOSTS }}
       secrets: ${{ toJSON(secrets) }}
       report-destination: ${{ inputs.destination }}
       # ...
   - uses: marcortola/ci-deploy/deploy@<sha> # v4.0.0
     with:
       destination: ${{ inputs.destination }}
       rollback: auto
   ```
4. **Move output lookups to variables.** Have the OpenTofu root that produces each value the
   component looked up write it as a GitHub Actions variable (the README's
   [OpenTofu](../README.md#opentofu)), and pass `vars: ${{ toJSON(vars) }}` to setup, which
   exports each under its own name:

   | Lookup in the component | Variable the root writes |
   | --- | --- |
   | a list joined with commas or spaces | the list, comma-separated |
   | the first element only (`.value[0]`) | the list, read with `CiDeploy::Hosts.first`, or that one value |
   | an output that may be absent | a variable the root may leave empty, read with `required: false` |

5. **Read hosts with `CiDeploy::Hosts`.** In the Kamal configuration, replace any split of a host
   variable (`split(",")`, `split(" ")`, a partial that loops over lines) with
   `<% require "ci_deploy/hosts" %>` and `<%= CiDeploy::Hosts.list("WEB_SERVER_IPS").to_json %>`
   (or `.first` for one host). It accepts commas, spaces and newlines, drops duplicates and
   fails the render naming the variable when it is empty. For an optional variable (one a root
   may leave empty), pass `required: false`: `list` then returns an empty list and `first`
   returns `nil`. `RUBYLIB` points at this revision's `lib/` after setup; outside the actions, set
   it yourself (see [running Kamal by hand](#running-kamal-by-hand-break-glass)).
6. **Replace the deploy.** One `deploy` step replaces version capture, build, deploy, rollback,
   metadata, cleanup and Rollbar reporting. `rollback` is required (`auto` or `off`): carry over
   the component's current behaviour, `auto` where it rolled back automatically. Choose
   `build-mode` and the branch policy explicitly (see the divergences below). Under `enforce`,
   `production-destination` must be the exact Kamal destination that reaches the production hosts:
   the policy guards only that name and a deploy without a destination, so a production
   destination named anything else (`prod`, `Production`) is not guarded at all.
7. **Port the hooks.** Source `lib/sh/hooks.sh` and replace the component's helper calls with
   `ci_deploy_exec MODE CMD` or a stack wrapper, choosing `new-image` or `live-container` for each
   command (see [hooks](hooks.md)). Keep each hook's commands, order and failure handling. Replace
   a copied `reconcile-removed-roles` with `ci-deploy-reconcile-removed-roles`, then do step 9
   before the first deploy.
8. **Replace operations workflows** with the `operations` action (see [operations](operations.md)).
9. **Review what the role reconcile will remove (mandatory, before the first deploy).** The
   copied script never ran (see below); the shared one does, so on the component's first deploy
   it removes every running container of the service whose role is no longer configured. List
   both sides with the `operations` action of the release being adopted, for every destination:

   ```yaml
   # The roles Kamal will keep
   - uses: marcortola/ci-deploy/operations@<sha> # v4.0.0
     with:
       operation: kamal
       args: config
       destination: production
   # The roles running on every host of that destination
   - uses: marcortola/ci-deploy/operations@<sha> # v4.0.0
     with:
       operation: host-exec
       server: all
       destination: production
       command: >-
         docker ps --filter label=service=<service> --filter label=destination=production
         --format '{{.Label "role"}} {{.Names}}'
   ```

   Drop `--filter label=destination=...` (and `destination`) for a configuration without
   destinations. Every running container whose role is not in the `:roles:` list of the first
   output will be stopped and removed. Review that list with the component's owner; stop the
   adoption if any of them must keep running, and add its role back to the configuration first.
10. **Add the revision check** to CI (`revision-check` after `actions/checkout`; it scans every file
    git knows about in the component).
11. **Update Dependabot** with the [template](dependabot.md).
12. **Check the proxy** on every host before the first deploy with Kamal 2.10 (see [proxy](proxy.md)).

## Divergences between existing implementations

The implementations this repository consolidates differ in the points below. Each is an input or
a setting; none is decided silently.

| Point | Variants found | How it is chosen here |
| --- | --- | --- |
| Kamal version | 2.2.2, 2.4.0, 2.10.0 | Fixed to 2.10.1 by `Gemfile.lock`. Components on older versions must pass the [proxy pre-check](proxy.md) first. |
| Build and deploy | one `kamal deploy` that builds; `kamal build push` then `kamal deploy --skip-push`; an image built by a separate Buildx step and deployed with `--skip-push` | `build-mode: kamal` (build push, then deploy `--skip-push`, one version) or `build-mode: prebuilt` (deploy an image already published, checked before any host is touched). |
| Version | Kamal's own (derived per process, so a dirty tree drew two versions); the commit SHA | One version, fixed once: the `version` input, or the commit with one `_uncommitted_` suffix. |
| Rollback | automatic rollback on; off | `rollback: auto` or `off`, required with no default, so a migration cannot silently drop it. Keep `off` where hooks run migrations older code cannot run against. |
| Rollback verification | exit status only; exit status, missing-container text and every host's version | Always the full verification. |
| Rollback target | first version seen; first version excluding `_replaced_` and the version being deployed | Always the latter, published only after the image exists. |
| Skipping hooks | supported in one component | `skip-hooks` input, warned. |
| Secrets in pre-deploy hooks | a hook's new container read the previous deploy's env file (Kamal uploads it only at boot) | The deploy pushes every app role's env file right before `kamal deploy`, also with `skip-hooks`; a failed push stops the deploy as `env-push-failed`. |
| Pausing a service around a rollout | a pause before the deploy and a resume after it, in one component | `before-deploy-command` (runs after the build, even with `skip-hooks`; failure stops the deploy) and `cleanup-command` (always runs; failure only warns), usually with `ci-deploy-host-control`. |
| Infrastructure output lookup | jq on the HCP Terraform API without status checks; status checks and retries; lists as `.value[]` (newlines), `.value[0]` or joined | None in the deploy: each OpenTofu root writes the values as GitHub Actions variables, which setup exports through `vars`; `CiDeploy::Hosts` reads each list form. |
| Host list separator in the configuration | commas, spaces | `CiDeploy::Hosts` accepts both, and newlines. |
| Kamal environment for later steps | exported to the job in some components | Always exported by setup, so rollback and version reads see it. |
| Branch and destination pairing | production only from the default branch, that branch only to production; no destination meaning production | `branch-policy` (`enforce` or `off`), `production-branch`, `production-destination`; no destination counts as production. `enforce` refuses production from any other branch, but lets the production branch deploy to any destination, so staging can be reset to it on demand. Behaviour change: `enforce` also refuses a checkout whose commit `git rev-parse HEAD` cannot read (`dubious ownership` in container jobs, `checkout: false` without a checkout). |
| Rollbar token variable | several names | `rollbar-token` input, else the first of `ROLLBAR_TOKEN`, `ROLLBAR_SERVER_TOKEN`, `ROLLBAR_ACCESS_TOKEN`, `LOG_ROLLBAR_ACCESS_TOKEN`. |
| Reporting a failure before the deploy | a single composite that reported setup failures too | Setup's `report-destination` (or `report-environment-name`): a failed setup step is reported as a failed deploy with result `setup-failed`. Its `rollbar-token` input, else the same names, read from the secrets input and then the environment. |
| Hook runner | console from a fresh container with `bin/console`; Node in the live container (post-deploy) or a fresh one; Python with a `python` prefix and no role filter; one configuration file per environment with no destination | `ci_deploy_exec MODE`, `ci_deploy_symfony`, `ci_deploy_node`, `ci_deploy_python`; `CI_DEPLOY_HOOK_ROLES` (empty for none), `CI_DEPLOY_HOOK_CONFIG`; `-d` only when Kamal sets a destination. |
| Hook retries | a local `retry` helper | `ci_deploy_retry ATTEMPTS SLEEP CMD...`. |
| Dependabot security merge | merge only; merge and dispatch the deploy workflow | `deploy-workflow` input of `dependabot-merge`. |
| Toolchain versions and CI steps (Node, PHP, container builds) | per component | Not shared: they stay in each component ([record 0001](decisions/0001-shared-deploy-components.md) § Decision, item 8). |
| OpenTofu checks | per infrastructure repository | `tofu-check` (formatting, validate and tests without credentials; [record 0004](decisions/0004-root-managed-deploy-variables-and-tofu-check.md)); plan, apply and the variables each root writes stay in each infrastructure repository. |

## Behaviour changes to review before adopting

- **Host keys are checked.** A copied workflow that let `ssh` trust a host's key on first contact
  now refuses every host not in `known-hosts`, Kamal's connections included; a rebuilt server is
  refused until its new key is pinned.
- **Removed-role reconciliation now runs.** The copied `reconcile-removed-roles` compared
  `roles:` while Kamal 2.10 prints `:roles:`, so it always skipped (fail-safe). The shared
  `ci-deploy-reconcile-removed-roles` parses Kamal's real output (covered by a test against
  `kamal config`) and renders the deployed version (`--version $KAMAL_VERSION`, so explicit and
  prebuilt versions reconcile too), so on its first run it **removes** running containers of
  roles no longer in the configuration. Step 9 above is mandatory for that reason.
- **Prebuilt images need the `service` label.** Kamal refuses an image without
  `LABEL service=<service>`; images built by Kamal carry it, images built elsewhere must add it.
- **The production branch may deploy to other destinations.** The copies refused the default
  branch anywhere but production; `enforce` refuses only production from another branch, so a
  manually dispatched deploy can reset staging to the production branch. The branch no longer
  implies the environment: choose the GitHub environment, secrets and any destination-specific
  hook behaviour from the destination (`KAMAL_DESTINATION`, `DEPLOY_ENV` or the workflow's
  destination input), never from `GITHUB_REF_NAME` or `GIT_BRANCH`.
- **A refused branch/destination pairing reports `refused`** and still sends the Rollbar report.
- **`branch-policy: enforce` fails closed.** A checkout whose commit git cannot read (a
  `dubious ownership` refusal in a container job, a `checkout: false` job without a checkout) is
  refused (`refused`) instead of deployed unchecked. Fix the checkout, or set `branch-policy: off`.
- **Each deploy pushes the env files before `kamal deploy`.** Pre-deploy hooks' `new-image`
  containers now read this deploy's secrets, not the previous deploy's. Kamal resolves the secrets
  once more for the push, so adapter-backed secrets are fetched twice per deploy, and runs the
  pre-connect hook once more (with `KAMAL_COMMAND=app`, `KAMAL_SUBCOMMAND=boot_env`; not with
  `skip-hooks`), so that hook must tolerate running twice. A failed push stops the deploy as
  `env-push-failed` with nothing rolled back
  ([record 0002](decisions/0002-push-env-before-deploy.md)).

## Running Kamal by hand (break-glass)

Deploys and operations run through the actions. When they cannot (GitHub Actions is down, or a
configuration needs reading before a fix), Kamal can run from a workstation with what the setup
action would have prepared. Use the ci-deploy revision the component pins, so the Kamal version,
`CiDeploy::Hosts` and the hook helpers are the ones its deploys use. It needs Ruby 3.3 (the
Gemfile requires `~> 3.3.0`) and Bundler:

```sh
git clone https://github.com/marcortola/ci-deploy ~/src/ci-deploy
git -C ~/src/ci-deploy checkout <the component's pinned sha>
(cd ~/src/ci-deploy && bundle install)

cd <component>/<project-directory>
export BUNDLE_GEMFILE=~/src/ci-deploy/Gemfile          # the locked Kamal
export RUBYLIB=~/src/ci-deploy/lib                     # configurations: require "ci_deploy/hosts"
export CI_DEPLOY_HOOKS_LIB=~/src/ci-deploy/lib/sh      # hooks: . "$CI_DEPLOY_HOOKS_LIB/hooks.sh"
export CI_DEPLOY_CONFIG=etc/kamal/deploy.yml           # the configuration the hook helpers pass
                                                       # (else ./etc/kamal/deploy.yml)
export PATH="$HOME/src/ci-deploy/bin:$PATH"            # kamal and the ci-deploy-* helpers
export WEB_SERVER_IPS=192.0.2.10,192.0.2.11            # each variable the OpenTofu roots write
export SSH_USER=deploy                                 # and the other variables and secrets the
                                                       # configuration and secrets file read
mkdir -p .kamal && cp etc/kamal/secrets-common .kamal/ # setup's secrets-file copy

kamal config -c etc/kamal/deploy.yml -d staging        # read the rendered configuration first
```

The helpers check host keys strictly against your own `~/.ssh/known_hosts`: add the lines the
component's `known-hosts` variable holds before the first run, or they refuse every host.

Without `RUBYLIB` the configuration fails to render (`cannot load such file -- ci_deploy/hosts`);
without `CI_DEPLOY_HOOKS_LIB` every hook that sources the helpers stops at its first line, and
without `CI_DEPLOY_CONFIG` the helpers use `./etc/kamal/deploy.yml`. A
deploy run this way gets none of the deploy action's guards (one explicit version, the branch
policy, rollback verification, Rollbar reporting): pass `--version` explicitly and report the
outcome by hand. Nor does it push the env files first: only the deploy action does, so a
`kamal deploy`, `kamal redeploy` or `kamal rollback` run by hand, or through the operations
action's free `kamal` arguments, leaves a pre-deploy hook's `new-image` container reading the
previous deploy's secrets. Push them with the same arguments, then deploy. `--skip-push` needs
the image already in the registry; if it is not, run `kamal build push -c etc/kamal/deploy.yml
-d staging --version=<version>` first:

```sh
ci-deploy-push-env -c etc/kamal/deploy.yml -d staging --version=<version>
kamal deploy --skip-push -c etc/kamal/deploy.yml -d staging --version=<version>
```
