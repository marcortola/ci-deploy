# frozen_string_literal: true

require "fileutils"

module CiDeploy
  # Pins the SSH host keys of every host a deploy reaches (the setup action's known-hosts input).
  #
  # The entries are appended to ~/.ssh/known_hosts, which OpenSSH and net-ssh both read by default,
  # and a `Host *` block with `StrictHostKeyChecking yes` is put first in ~/.ssh/config, so Kamal
  # (net-ssh reads that file, and maps the setting to verify_host_key: :always) refuses a host whose
  # key is missing or different. The ci-deploy-* helpers pass the same option on their own command
  # line. The first block wins in OpenSSH and in net-ssh, so a later `Host *` cannot loosen it.
  class KnownHosts
    HELP = "see https://github.com/marcortola/ci-deploy#migrating-from-v1-to-v2"
    CONFIG = <<~CONFIG
      # ci-deploy setup: refuse every host whose key is not pinned in known_hosts (the known-hosts input).
      Host *
          StrictHostKeyChecking yes

    CONFIG
    BRACKETED = /\A\[[^\[\]]+\]:\d+\z/
    # The key types Kamal reads: SSHKit's known_hosts lookup skips a line whose type is not in
    # Net::SSH::KnownHosts::SUPPORTED_TYPE (net-ssh 7.3 with the bundle's ed25519 gem). Listed here
    # so the CLI needs no gem; test/unit/known_hosts_test.rb fails when the two lists differ.
    KEY_TYPES = %w[ssh-rsa ssh-dss ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 ssh-ed25519].freeze

    Entry = Struct.new(:hosts, :type, :line, keyword_init: true)

    # known_hosts lines: hosts keytype base64-key [comment]. Blank lines and # comments (ssh-keyscan
    # prints its banner as one) are skipped; at least one entry is required. Only the lines Kamal
    # reads are accepted: SSHKit's lookup (sshkit 1.25, Netssh::KnownHostsKeys) ignores marker
    # lines and other key types and matches host names exactly, so such a line would pass here and
    # leave its host refused mid-deploy. source names where the lines come from in errors.
    def self.parse(text, source: "known-hosts")
      entries = text.to_s.lines.each_with_index.filter_map do |raw, index|
        line = raw.strip
        next if line.empty? || line.start_with?("#")

        entry(line, index + 1, source)
      end
      raise ArgumentError, "#{source} holds no known_hosts line: it must pin every host Kamal and the ci-deploy helpers reach, for example with lines from ssh-keyscan; #{HELP}" if entries.empty?

      entries
    end

    def self.entry(line, number, source)
      hosts, type, key = line.split(/\s+/)
      problem = if hosts.start_with?("@")
                  "Kamal does not read #{hosts} lines; pin each host's own key"
                elsif key.nil?
                  "it has fewer than three fields (host keytype base64-key)"
                elsif (bad_host = hosts.split(",").filter_map { |host| host_problem(host) }.first)
                  bad_host
                elsif !KEY_TYPES.include?(type)
                  "Kamal does not read #{type.inspect} keys, only #{KEY_TYPES.join(', ')}"
                elsif !blob_of?(key, type)
                  "the key is not a base64 #{type} public key"
                end
      raise ArgumentError, "#{source} line #{number} is not a known_hosts entry Kamal reads: #{problem}. A fingerprint (SHA256:...) pins nothing; #{HELP}" if problem

      Entry.new(hosts: hosts, type: type, line: line)
    end

    # An IPv6 address holds several colons and a hashed name (|1|salt|hash) none, so one colon
    # outside brackets is a port.
    def self.host_problem(host)
      if host.match?(/[*?!]/)
        "Kamal matches host names exactly, so the pattern #{host} pins nothing"
      elsif host.start_with?("[") ? !host.match?(BRACKETED) : host.count(":") == 1
        "a host on another port must read [address]:port"
      end
    end

    # A public key decodes to length-prefixed fields, the first its own type name (RFC 4253,
    # section 6.6), with nothing left over: a truncated or mistyped key fails here.
    def self.blob_of?(key, type)
      blob = key.unpack1("m0")
      fields = []
      offset = 0
      while offset + 4 <= blob.bytesize
        length = blob.byteslice(offset, 4).unpack1("N")
        offset += 4
        return false if offset + length > blob.bytesize

        fields << blob.byteslice(offset, length)
        offset += length
      end
      offset == blob.bytesize && fields.size >= 2 && fields.first == type
    rescue ArgumentError
      false
    end
    private_class_method :entry, :host_problem, :blob_of?

    def initialize(home:)
      @ssh_dir = File.join(home, ".ssh")
    end

    def known_hosts_path = File.join(@ssh_dir, "known_hosts")
    def config_path = File.join(@ssh_dir, "config")

    def write(entries)
      FileUtils.mkdir_p(@ssh_dir, mode: 0o700)
      existing = File.file?(known_hosts_path) ? File.read(known_hosts_path) : ""
      separator = existing.empty? || existing.end_with?("\n") ? "" : "\n"
      File.open(known_hosts_path, "a", 0o644) { |file| file.write(separator, entries.map { |entry| "#{entry.line}\n" }.join) }

      config = File.file?(config_path) ? File.read(config_path) : ""
      File.open(config_path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |file| file.write(CONFIG, config) }
    end
  end
end
