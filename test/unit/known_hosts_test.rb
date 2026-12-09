# frozen_string_literal: true

require_relative "../test_helper"
require "net/ssh"
require "net/ssh/proxy/command"

# CiDeploy::KnownHosts: the setup action's known-hosts input, validated and pinned so that Kamal
# (net-ssh) and every OpenSSH client of the job refuse a host whose key is missing or different.
class KnownHostsTest < Minitest::Test
  ED25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ"

  def home = @home ||= File.join(tmpdir, "home")
  def ssh_file(name) = File.join(home, ".ssh", name)
  def pin(text) = CiDeploy::KnownHosts.new(home: home).write(CiDeploy::KnownHosts.parse(text))

  def test_known_hosts_lines_parse_with_ports_markers_comments_and_several_hosts
    text = <<~TEXT
      # 192.0.2.10:2222 SSH-2.0-OpenSSH_9.6

      [192.0.2.10]:2222 #{ED25519}
      192.0.2.11,app.example.com #{ED25519} a trailing comment
      @cert-authority *.example.com #{ED25519}\r
    TEXT
    entries = CiDeploy::KnownHosts.parse(text)
    assert_equal ["[192.0.2.10]:2222", "192.0.2.11,app.example.com", "*.example.com"], entries.map(&:hosts)
    assert_equal ["ssh-ed25519"] * 3, entries.map(&:type)
  end

  def test_an_empty_input_or_one_that_pins_nothing_fails
    ["", " \n", "# only a comment\n"].each do |text|
      error = assert_raises(ArgumentError) { CiDeploy::KnownHosts.parse(text) }
      assert_includes error.message, "known-hosts input is required", text.inspect
    end
  end

  def test_anything_but_a_known_hosts_entry_fails_naming_its_line
    {
      "a fingerprint" => "256 SHA256:nThbg6kXUpJWGl7E1IGOCspRomTxdCARLviKw6E5SY8 192.0.2.10 (ED25519)",
      "a public key file" => "#{ED25519} root@server",
      "a bare key" => ED25519,
      "a truncated key" => "192.0.2.10 #{ED25519[0...-8]}",
      "a key of another type" => "192.0.2.10 ssh-rsa #{ED25519.split.last}",
      "a port without brackets" => "[192.0.2.10:2222 #{ED25519}"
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

  # Kamal connects through net-ssh with its default options, which read ~/.ssh/config: the
  # written config makes it verify against known_hosts, and a real sshd shows the outcome.
  def test_kamal_refuses_a_host_whose_key_is_not_pinned_or_differs
    sshd = TestSupport::Sshd.new(File.join(tmpdir, "sshd"))
    pin("[192.0.2.10]:2222 #{sshd.public_key}")
    connect = lambda do |host|
      Net::SSH.start(host, "deploy", port: 2222, proxy: Net::SSH::Proxy::Command.new(sshd.proxy_command),
                                     non_interactive: true, use_agent: false, keys: [], keys_only: true, timeout: 10)
    end
    with_home(home) do
      assert_equal :always, Net::SSH.configuration_for("192.0.2.10", true)[:verify_host_key]
      assert_raises(Net::SSH::AuthenticationFailed) { connect.call("192.0.2.10") }
      assert_raises(Net::SSH::HostKeyUnknown) { connect.call("192.0.2.11") }
      File.write(ssh_file("known_hosts"), "[192.0.2.10]:2222 #{sshd.other_key}\n")
      assert_raises(Net::SSH::HostKeyMismatch) { connect.call("192.0.2.10") }
    end
  end

  def with_home(path)
    original = ENV.fetch("HOME", nil)
    ENV["HOME"] = path
    yield
  ensure
    ENV["HOME"] = original
  end
end
