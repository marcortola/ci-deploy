# Design records

Significant, durable decisions about ci-deploy and their rationale. One file per decision,
numbered in order. A record is amended (dated, linked) when the decision changes, or superseded
by a new record that links back; it is never rewritten to hide what was decided before.

Each record states the context, the decision, the alternatives considered, the consequences and
the limits of the evidence behind it. Current behaviour and procedures live in the other
documents under `docs/`, not here.

| Record | Status |
| --- | --- |
| [0001 Shared deploy components](0001-shared-deploy-components.md) | Accepted 2026-10-08, amended 2026-10-08, 2026-10-09, 2026-10-10, 2026-12-04 and twice 2026-12-10 (partly superseded by 0004) |
| [0002 Push the env files before kamal deploy](0002-push-env-before-deploy.md) | Accepted 2026-11-21 |
| [0003 Pin SSH host keys](0003-pin-ssh-host-keys.md) | Accepted 2026-12-09, amended twice 2026-12-10 |
| [0004 Read the published inventory; share the OpenTofu actions](0004-inventory-reader-and-opentofu-actions.md) | Accepted 2026-12-10, amended 2026-12-10 (inventory superseded; v4.0.0 removes it) |
