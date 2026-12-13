# Decisions

A decision record keeps one significant choice and why it was made. The
model is the workstation's record
[0102](https://github.com/marcortola/workstation-os-image/blob/main/docs/decisions/0102-specs-and-decisions-model.md),
its requirement and record rules record
[0109](https://github.com/marcortola/workstation-os-image/blob/main/docs/decisions/0109-spec-scenarios-and-record-order.md):

- `docs/decisions/NNNN-<slug>.md` is one decision under the headings
  `## Context`, `## Decision`, `## Alternatives` and `## Consequences`, at
  most 250 lines. It holds the decision as it stands: no dated chapters,
  dated Outcome or Evidence sections, inline "Amended <date>" notes or
  deploy state. Once accepted only its status changes; a changed decision
  is a new record that supersedes it.
- The status is one line, `Status: <value>[, YYYY-MM-DD].`, the value one of
  proposed, accepted, rejected, deprecated or `superseded by NNNN`; relations
  to other records go in Context.
- A new record takes the next free number. A migrated batch was numbered in
  migration order, so a number says nothing of a record's date; a number is
  never changed or reused.
- Cite a record as "record NNNN", never "design record", and a section as
  `record NNNN § <heading>` or a Markdown link with its anchor, never by
  date. A runtime string that cites a document is code: it changes with its
  tests and ships with the code.
- Current behaviour and procedures live in the other documents under `docs/`.
  Routine edits need no record.

A migrated record's earlier history, amendments included, is its former
path's log, `git log -- <former path>` (`docs/design-records/` here), the
path the migration pull request lists: `git log --follow` loses it after
the migration's squash merge.

Detailed measurements and evidence manifests are dropped, since this
repository has no `docs/benchmarks/`; Git keeps them.

## Index

One row per record, in number order, each of at most 200 characters.

| Record | Decision | Status |
|---|---|---|
| [0001](0001-shared-deploy-components.md) | Shared deploy components | accepted |
| [0002](0002-push-env-before-deploy.md) | Push the env files before kamal deploy | accepted |
| [0003](0003-pin-ssh-host-keys.md) | Pin SSH host keys | accepted |
| [0004](0004-root-managed-deploy-variables-and-tofu-check.md) | Deploy values from root-managed variables; share the OpenTofu check | accepted |
