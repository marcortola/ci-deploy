# Decisions

`docs/decisions/NNNN-<slug>.md` is one significant, durable decision: context, the decision,
alternatives, consequences; unchanged once accepted but for its status, and a changed decision is
a new record that supersedes it. Current behaviour and procedures live in the other documents
under `docs/`.

Earlier versions of each record, amendments included, live in Git:
`git log --follow docs/decisions/<record>`.

- [0001](0001-shared-deploy-components.md): Shared deploy components (accepted)
- [0002](0002-push-env-before-deploy.md): Push the env files before kamal deploy (accepted)
- [0003](0003-pin-ssh-host-keys.md): Pin SSH host keys (accepted)
- [0004](0004-inventory-reader-and-opentofu-actions.md): Deploy values from root-managed variables; share the OpenTofu check (accepted)
