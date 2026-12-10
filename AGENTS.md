# ci-deploy

Shared GitHub Actions and helpers that deploy components with Kamal: `setup`, `deploy`,
`operations`, `revision-check` and `dependabot-merge`, the OpenTofu actions `tofu-check` and
`inventory-publish`, the scripts in `bin/`, the Ruby in `lib/`
and the locked Kamal bundle. Consumers pin a release by commit SHA; the README is the usage
reference, `docs/` the procedures, `docs/design-records/` the decisions.

## Checks

- `nix develop --command script/lint` (ShellCheck and actionlint).
- `nix develop --command script/test` (the unit suite).
- The integration suite (`script/integration`) and the remote-consumption workflow run on CI;
  run them locally only to reproduce a failure.

## Releases

Follow [docs/releasing.md](docs/releasing.md). Pull requests merge with a merge commit only, never
squash or rebase. A pull request that changes an action, `lib`, `bin` or the bundle ends with a
commit that re-pins `.github/workflows/remote-consumer.yml` and `test/fixtures/revision-consumer`
to the commit before it; `script/check-remote-pin` checks it. Actions stay pinned by full SHA
with the release as a comment.

## Hardening

The repository follows the infrastructure hardening playbook 4.0.0
(marcortola/boilerplates, `saas/infrastructure/docs/hardening-playbook.md`). SSH host keys are
pinned, never trusted on first use ([0003](docs/design-records/0003-pin-ssh-host-keys.md)).
