# frozen_string_literal: true

require_relative "../test_helper"
require "net/ssh"
require "net/ssh/proxy/command"
require "sshkit"

# CiDeploy::KnownHosts: the setup action's known-hosts input, validated and pinned so that Kamal
# (net-ssh) and every OpenSSH client of the job refuse a host whose key is missing or different.
class KnownHostsTest < Minitest::Test
  ED25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ"

  def home = @home ||= File.join(tmpdir, "home")
  def ssh_file(name) = File.join(home, ".ssh", name)
  def pin(text) = CiDeploy::KnownHosts.new(home: home).write(CiDeploy::KnownHosts.parse(text))

  # A hashed name, as `ssh-keyscan -H` prints it.
  def hashed(name)
    salt = "0123456789abcdefghij"
    "|1|#{[salt].pack('m0')}|#{[OpenSSL::HMAC.digest('sha1', salt, name)].pack('m0')}"
  end

  def test_known_hosts_lines_parse_with_ports_comments_hashed_names_and_several_hosts
    text = <<~TEXT
      # 192.0.2.10:2222 SSH-2.0-OpenSSH_9.6

      [192.0.2.10]:2222 #{ED25519}
      app.example.com,192.0.2.11 #{ED25519} a trailing comment
      #{hashed('app.example.com')} #{ED25519}
      2001:db8::10,[2001:db8::11]:2222 #{ED25519}\r
    TEXT
    entries = CiDeploy::KnownHosts.parse(text)
    assert_equal ["[192.0.2.10]:2222", "app.example.com,192.0.2.11", hashed("app.example.com"), "2001:db8::10,[2001:db8::11]:2222"], entries.map(&:hosts)
    assert_equal ["ssh-ed25519"] * 4, entries.map(&:type)
  end

  # SSHKit, through which Kamal connects, skips the lines of any other type.
  def test_the_key_types_are_those_kamal_reads
    assert_equal Net::SSH::KnownHosts::SUPPORTED_TYPE.sort, CiDeploy::KnownHosts::KEY_TYPES.sort
  end

  def test_an_empty_input_or_one_that_pins_nothing_fails
    ["", " \n", "# only a comment\n"].each do |text|
      error = assert_raises(ArgumentError) { CiDeploy::KnownHosts.parse(text) }
      assert_includes error.message, "known-hosts holds no known_hosts line", text.inspect
    end
  end

  def test_anything_but_a_known_hosts_entry_fails_naming_its_line
    {
      "a fingerprint" => "256 SHA256:nThbg6kXUpJWGl7E1IGOCspRomTxdCARLviKw6E5SY8 192.0.2.10 (ED25519)",
      "a public key file" => "#{ED25519} root@server",
      "a bare key" => ED25519,
      "a truncated key" => "192.0.2.10 #{ED25519[0...-8]}",
      "a key of another type" => "192.0.2.10 ssh-rsa #{ED25519.split.last}",
      "an unclosed bracket" => "[192.0.2.10:2222 #{ED25519}",
      "a port without brackets" => "192.0.2.10:2222 #{ED25519}",
      "a @cert-authority line" => "@cert-authority *.example.com #{ED25519}",
      "a @revoked line" => "@revoked 192.0.2.10 #{ED25519}",
      "a wildcard pattern" => "*.example.com #{ED25519}",
      "a single-character pattern" => "web?.example.com #{ED25519}",
      "a negated pattern" => "192.0.2.10,!192.0.2.11 #{ED25519}",
      "a key type Kamal does not read" => "192.0.2.10 sk-ssh-ed25519@openssh.com #{ED25519.split.last}"
    }.each do |label, line|
      error = assert_raises(ArgumentError, label) { CiDeploy::KnownHosts.parse("192.0.2.9 #{ED25519}\n#{line}\n") }
      assert_includes error.message, "known-hosts line 2", label
    end
  end

  # webfactory/ssh-agent appends its deploy-key blocks to ~/.ssh/config; a self-hosted runner may
  # hold its own known hosts and config. Both survive, and the strict block comes first.
  def test_entries_are_appended_and_the_strict_block_goes_first
    FileUtils.mkdir_p(File.join(home, ".ssh"))
    File.write(ssh_file("known_hosts"), "github.example.com #{ED25519}")
    File.write(ssh_file("config"), "Host *\n    StrictHostKeyChecking no\n")
    pin("[192.0.2.10]:2222 #{ED25519}")
    assert_equal "github.example.com #{ED25519}\n[192.0.2.10]:2222 #{ED25519}\n", File.read(ssh_file("known_hosts"))
    assert File.read(ssh_file("config")).start_with?(CiDeploy::KnownHosts::CONFIG)
    assert File.read(ssh_file("config")).end_with?("StrictHostKeyChecking no\n")
    assert_equal :always, Net::SSH::Config.for("192.0.2.10", [ssh_file("config")])[:verify_host_key]
  end

  def test_a_fresh_home_gets_private_files
    pin("192.0.2.10 #{ED25519}")
    assert_equal 0o700, File.stat(File.join(home, ".ssh")).mode & 0o777
    assert_equal 0o600, File.stat(ssh_file("config")).mode & 0o777
    assert_equal "192.0.2.10 #{ED25519}\n", File.read(ssh_file("known_hosts"))
  end

  # OpenSSH clients that read the config rather than the helpers' own options (a Kamal jump host,
  # a remote builder over ssh://) are strict too.
  def test_openssh_reads_the_written_config_as_strict
    pin("192.0.2.10 #{ED25519}")
    output, status = Open3.capture2e("ssh", "-G", "-F", ssh_file("config"), "deploy@192.0.2.10")
    assert status.success?, output
    assert_includes output.lines(chomp: true), "stricthostkeychecking true"
  end

  # Kamal connects through SSHKit's net-ssh backend, whose options read ~/.ssh/config: the
  # written config makes it verify against known_hosts, through SSHKit's own known_hosts lookup
  # (a fresh one per connection: the default instance caches each file by its unexpanded path),
  # and a real sshd shows the outcome.
  def test_sshkit_refuses_a_host_whose_key_is_not_pinned_or_differs
    sshd = TestSupport::Sshd.new(File.join(tmpdir, "sshd"))
    pin("[192.0.2.10]:2222 #{sshd.public_key}")
    connect = lambda do |name|
      host = SSHKit::Host.new("deploy@#{name}:2222")
      host.ssh_options = { proxy: Net::SSH::Proxy::Command.new(sshd.proxy_command), known_hosts: SSHKit::Backend::Netssh::KnownHosts.new,
                           non_interactive: true, use_agent: false, keys: [], keys_only: true, timeout: 10 }
      capture_io { SSHKit::Backend::Netssh.new(host) { execute(:true) }.run }
    end
    with_home(home) do
      assert_equal :always, Net::SSH.configuration_for("192.0.2.10", true)[:verify_host_key]
      assert_raises(Net::SSH::AuthenticationFailed) { connect.call("192.0.2.10") }
      assert_raises(Net::SSH::HostKeyUnknown) { connect.call("192.0.2.11") }
      File.write(ssh_file("known_hosts"), "[192.0.2.10]:2222 #{sshd.other_key}\n")
      assert_raises(Net::SSH::HostKeyMismatch) { connect.call("192.0.2.10") }
    end
  end

  # net-ssh looks a host up as "name,address" when Kamal reaches it by name (host_as_string), and
  # SSHKit finds a plain entry only when one line names both; a hashed line matches on either.
  def test_sshkit_finds_a_host_reached_by_name_only_through_a_line_with_its_address_or_a_hashed_name
    pin(<<~TEXT)
      name-only.example.com #{ED25519}
      split.example.com #{ED25519}
      192.0.2.11 #{ED25519}
      both.example.com,192.0.2.12 #{ED25519}
      #{hashed('hashed.example.com')} #{ED25519}
    TEXT
    found = lambda do |hostlist|
      SSHKit::Backend::Netssh::KnownHosts.new.search_for(hostlist, user_known_hosts_file: ssh_file("known_hosts"), global_known_hosts_file: []).count
    end
    assert_equal 0, found.call("name-only.example.com,192.0.2.10")
    assert_equal 0, found.call("split.example.com,192.0.2.11")
    assert_equal 1, found.call("both.example.com,192.0.2.12")
    assert_equal 1, found.call("hashed.example.com,192.0.2.13")
  end

  def with_home(path)
    original = ENV.fetch("HOME", nil)
    ENV["HOME"] = path
    yield
  ensure
    ENV["HOME"] = original
  end
end
