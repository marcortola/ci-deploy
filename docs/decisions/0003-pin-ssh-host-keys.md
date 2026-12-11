# 0003 Pin SSH host keys

Status: accepted, 2026-12-09.
Implementation: setup's `known-hosts` input, `CiDeploy::KnownHosts` and the strict options of
`bin/ci-deploy-host-control` and `bin/ci-deploy-reconcile-removed-roles`; released in v2.0.0.

## Context

Up to v1.2.1 no SSH connection of a deploy job checked the host it reached:

- The two helpers passed `StrictHostKeyChecking` in its trust-on-first-use mode, and a runner
  starts with an empty `~/.ssh/known_hosts`, so every first contact, which on an ephemeral runner
  is every contact, was trusted.
- Kamal connects through net-ssh 7.3, whose default `verify_host_key` is the same mode
  (`Net::SSH::Verifiers::AcceptNewOrLocalTunnel` when the option is unset,
  `lib/net/ssh/transport/session.rb`).

Anyone who could answer at a server's address (a hijacked route, a reassigned IP, DNS for a
named host) received the deploy's SSH session: the env files with every secret, the registry
login and a root-equivalent Docker socket. The infrastructure hardening playbook 4.0.0 requires
pinned host keys for automated SSH.

## Decision

1. **setup takes a required `known-hosts` input**: known_hosts lines, as `ssh-keyscan` prints them
   or Terraform outputs them. It is public data, passed as a variable and not masked. The
   infrastructure roots write the lines as the `KNOWN_HOSTS` GitHub Actions variable
   ([0004](0004-inventory-reader-and-opentofu-actions.md)), which a caller passes as
   `known-hosts`.
2. **It is pinned before anything can reach a host**: right after Ruby setup and before the SSH
   agent, since checkout (HTTPS, no persisted credentials), the paths step and Ruby setup make no
   SSH connection. Running it after Ruby setup keeps v1's prerequisites: no Ruby of the runner's
   own is needed for it. `bin/ci-deploy known-hosts` appends the lines to
   `~/.ssh/known_hosts` and prepends a `Host *` block with `StrictHostKeyChecking yes` to
   `~/.ssh/config`. net-ssh reads that file by default and turns the setting into
   `verify_host_key: :always`; OpenSSH reads it too. Prepending matters: in both, the first value
   obtained for an option wins, so a later block (a self-hosted runner's own, or
   webfactory/ssh-agent's appended `Host key-<sha>.github.com` blocks) cannot relax it.
3. **The input is validated, not trusted.** An empty input, or a line that is not a known_hosts
   entry (a `SHA256:` fingerprint, a bare key, a public key file, a truncated or mistyped key, a
   non-standard port without brackets), fails the step with an `::error::` that names the input,
   the line and the README's migration section. A composite action does not enforce
   `required: true`, so the check is ci-deploy's own. The step also refuses the lines Kamal's
   known_hosts reader (SSHKit 1.25, `Netssh::KnownHostsKeys`) ignores, which would otherwise pass
   setup and leave their host refused mid-deploy: `@cert-authority` and `@revoked` lines,
   patterns (`*`, `?`, `!`; SSHKit matches names exactly) and key types outside net-ssh's
   `SUPPORTED_TYPE`.
4. **A host Kamal reaches by name is pinned under its name and address, on one line.** net-ssh
   looks such a host up as `name,address` (`host_as_string`), and SSHKit returns a plain entry
   only when every name of that list has it, comparing key objects that are equal only when
   they come from the same line. So `web.example.com,192.0.2.10 ssh-ed25519 ...` is found, while
   the name alone, or the name and the address on two lines, is not; a hashed line
   (`ssh-keyscan -H`) matches on any one name. A host listed by address is looked up as that
   address alone.
5. **The helpers also pass `-o StrictHostKeyChecking=yes`**, so they stay strict when run by hand
   with a user configuration that says otherwise.
6. **A major release.** Every consumer must add the input, so the change is v2.0.0 and has no
   compatibility switch.

## Alternatives considered

- **Keep trust on first use.** Rejected: on an ephemeral runner every connection is a first use.
- **Scan the hosts from the runner (`ssh-keyscan` in setup).** Pins whatever answers, which is
  the attack this guards against. Rejected.
- **An optional input, strict only when set.** Leaves every consumer that does not act
  unprotected and still on v2. Rejected.
- **Host keys from a published inventory output** (`known-hosts-output`, read by setup from
  [0004](0004-inventory-reader-and-opentofu-actions.md)'s first inventory, as an alternative to
  `known-hosts`, exactly one of the two required and pinned after the inventory steps). Shipped
  in v3.0.0 and withdrawn with the inventory in v4.0.0: the roots write the lines as a variable
  instead, and nothing is left to read the inventory.
- **Fingerprints instead of keys.** Neither OpenSSH nor net-ssh pins a host by fingerprint
  through known_hosts. Rejected; a fingerprint is refused with a message saying so.
- **Passing `verify_host_key` through Kamal's configuration.** Kamal 2.10 has no such option;
  it would need a patched Kamal, against [0001](0001-shared-deploy-components.md). Rejected.
- **Masking the value.** Host keys are public; masking would garble every log line that names a
  host. Rejected.

## Consequences

- Each consumer keeps one variable with the lines of every host its jobs reach, jump hosts and
  remote builders included, and updates it when a server is rebuilt; until then the server is
  refused.
- A Kamal configuration with `ssh: config: false`, or a `config` list without `~/.ssh/config`,
  makes Kamal ignore the setting. setup does not render the configuration, so it cannot detect
  that cheaply; the README's migration section says so.
- Git over SSH to github.com is checked too, against the runner image's
  `/etc/ssh/ssh_known_hosts`, which this change leaves alone.
- OpenSSH reads the account's home directory from the password database, net-ssh reads `HOME`.
  Where they differ (some container jobs) the helpers find no keys and refuse every host: the
  failure is closed.

## Evidence and limits

The net-ssh behaviour is read from the 7.3.6 gem's source (`Net::SSH::Config`,
`Net::SSH::Verifiers`) and the SSHKit lookup from the 1.25.1 gem's
(`lib/sshkit/backends/netssh/known_hosts.rb`), and exercised: `test/unit/known_hosts_test.rb`
connects through SSHKit's net-ssh backend with a home holding the written files, through a
ProxyCommand that runs `sshd -i`, and gets `HostKeyUnknown` for a host not pinned and
`HostKeyMismatch` for a different key; it also asks SSHKit's lookup for `name,address` against
a written file, finding the one-line and hashed entries and not the name-only or two-line ones. The
helpers' tests (`test/unit/host_control_test.rb`, `test/unit/reconcile_test.rb`) run real `ssh`
against the same sshd and see "Host key verification failed". The integration suite pins its
Docker-in-Docker servers through `bin/ci-deploy known-hosts`, deploys with them, then shows Kamal
refusing both an unpinned and a mismatched key. The remote-consumption workflow runs the
published setup with and without the input.

Not exercised: a self-hosted runner, a container job, a jump host and a remote builder; each
relies on OpenSSH or net-ssh reading the same `~/.ssh` files, which the tests do not cover there.
