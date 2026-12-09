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
    MARKER = /\A@(cert-authority|revoked)\z/
    BRACKETED = /\A\[[^\[\]]+\]:\d+\z/
    KEY_TYPE = /\A[a-z0-9][a-z0-9@.-]*\z/

    Entry = Struct.new(:hosts, :type, :line, keyword_init: true)

    # known_hosts lines: [marker] hosts keytype base64-key [comment]. Blank lines and # comments
    # (ssh-keyscan prints its banner as one) are skipped; at least one entry is required.
    def self.parse(text)
      entries = text.to_s.lines.each_with_index.filter_map do |raw, index|
        line = raw.strip
        next if line.empty? || line.start_with?("#")

        entry(line, index + 1)
      end
      raise ArgumentError, "The known-hosts input is required: the known_hosts lines of every host Kamal and the ci-deploy helpers reach, for example from ssh-keyscan; #{HELP}" if entries.empty?

      entries
    end

    def self.entry(line, number)
      fields = line.split(/\s+/)
      fields.shift if fields.first.match?(MARKER)
      hosts, type, key = fields
      problem = if key.nil?
                  "it has fewer than three fields (host keytype base64-key)"
                elsif !hosts.split(",").all? { |host| !host.start_with?("[") || host.match?(BRACKETED) }
                  "a host in brackets must read [address]:port"
                elsif !type.match?(KEY_TYPE)
                  "#{type.inspect} is not a key type"
                elsif !blob_of?(key, type)
                  "the key is not a base64 #{type} public key"
                end
      raise ArgumentError, "known-hosts line #{number} is not a known_hosts entry: #{problem}. A fingerprint (SHA256:...) pins nothing; #{HELP}" if problem

      Entry.new(hosts: hosts, type: type, line: line)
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
    private_class_method :entry, :blob_of?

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
