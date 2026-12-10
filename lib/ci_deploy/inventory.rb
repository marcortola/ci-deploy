# frozen_string_literal: true

require "json"

module CiDeploy
  # The inventory an infrastructure root publishes after each apply (the inventory-publish action):
  # one flat JSON object, every non-sensitive output's name mapped to its value as
  # `tofu output -json` gives it. The setup action fetches it from S3 (fetch) and exports the
  # outputs a deploy configuration reads (resolve), or takes the SSH host keys from one of its
  # outputs (known_hosts). test/fixtures/inventory/inventory.json is the format both sides test.
  #
  # The outputs map has one entry per line, NAME=output, with two optional suffixes:
  #
  #   WEB_SERVER_IPS=web_server_ips            every element, comma-separated
  #   DATABASE_PRIVATE_IP=db_private_ips[0]    the first element only
  #   WORKER_SERVER_IPS=worker_server_ips?     may be missing or empty; exported as ""
  #
  # Lists are always written comma-separated, whatever their length, so one host and several
  # hosts reach the configuration in the same form (see CiDeploy::Hosts). Errors name the output
  # and the object, never a value.
  class Inventory
    class Error < StandardError; end

    Entry = Struct.new(:name, :output, :first, :optional, keyword_init: true)

    LINE = /\A(?<name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<output>[A-Za-z_][A-Za-z0-9_-]*)(?<first>\[0\])?(?<optional>\?)?\z/
    # setup's inventory inputs and the variable of the vars input each one defaults from.
    VARIABLES = { "role-arn" => "INVENTORY_ROLE_ARN", "bucket" => "INVENTORY_BUCKET", "key" => "INVENTORY_KEY" }.freeze

    # The reader role, bucket and key: each explicit input wins over its variable in vars (the
    # parsed toJSON(vars)). Every one left unresolved is named in one error.
    def self.settings(inputs:, vars:)
      settings = VARIABLES.to_h do |name, variable|
        explicit = inputs.fetch(name, "").to_s.strip
        [name, explicit.empty? ? vars.fetch(variable, "").to_s.strip : explicit]
      end
      missing = settings.select { |_name, value| value.empty? }.keys
      unless missing.empty?
        raise Error, "setup reads the inventory (outputs-map or known-hosts-output is set), but #{missing.map { |name| VARIABLES[name] }.join(', ')} " \
                     "#{missing.size == 1 ? 'is' : 'are'} not set: pass #{missing.map { |name| "inventory-#{name}" }.join(', ')} or the variable through vars."
      end

      settings
    end

    def self.parse_map(text)
      entries = text.to_s.each_line.with_index(1).filter_map do |line, number|
        stripped = line.sub(/#.*/, "").strip
        next if stripped.empty?

        match = LINE.match(stripped)
        raise Error, "outputs map line #{number} is not NAME=output, NAME=output[0] or NAME=output?: #{stripped}" unless match

        Entry.new(name: match[:name], output: match[:output], first: !match[:first].nil?, optional: !match[:optional].nil?)
      end
      duplicates = entries.map(&:name).tally.select { |_name, count| count > 1 }.keys
      raise Error, "outputs map names #{duplicates.join(', ')} more than once" if duplicates.any?

      entries
    end

    # Downloads s3://bucket/key to path with the AWS CLI, run through runner with the credentials
    # of the step's environment, and returns the inventory. The reader role may get only this one
    # object, without s3:ListBucket, so S3 answers AccessDenied, not NoSuchKey, for a missing one.
    def self.fetch(runner:, bucket:, key:, path:)
      location = "s3://#{bucket}/#{key}"
      result = runner.run("aws", "s3api", "get-object", "--bucket", bucket, "--key", key, path, echo: false, quiet: true)
      unless result.success?
        message = fetch_failure(result, bucket, location)
        detail = result.status == 127 ? "" : result.output.strip
        raise Error, detail.empty? ? message : "#{message} The AWS CLI said: #{detail}"
      end

      load(path, location)
    end

    def self.fetch_failure(result, bucket, location)
      output = result.output
      if result.status == 127
        "The aws CLI is not on PATH, so the inventory #{location} cannot be read. GitHub-hosted Ubuntu runners ship it; " \
          "on another runner, install AWS CLI v2 before setup."
      elsif output.include?("AccessDenied")
        "Access to the inventory #{location} was denied. The role in inventory-role-arn (INVENTORY_ROLE_ARN) needs s3:GetObject on " \
          "exactly this object, and its trust must accept this repository and environment; without s3:ListBucket, S3 also answers " \
          "AccessDenied when the object does not exist, so check inventory-key (INVENTORY_KEY) and that the root's apply published it."
      elsif output.include?("NoSuchKey")
        "The inventory #{location} does not exist: check inventory-key (INVENTORY_KEY) and that the root's apply published it."
      elsif output.include?("NoSuchBucket")
        "The inventory bucket #{bucket} does not exist: check inventory-bucket (INVENTORY_BUCKET)."
      else
        "aws s3api get-object exited with status #{result.status}, so the inventory #{location} is unknown and nothing was changed."
      end
    end

    def self.load(path, location = path)
      document = JSON.parse(File.read(path))
      raise Error, "the inventory #{location} is not a JSON object of outputs" unless document.is_a?(Hash)

      new(document, location: location)
    rescue JSON::ParserError
      raise Error, "the inventory #{location} is not JSON"
    rescue Errno::ENOENT
      raise Error, "the inventory #{location} was not read: run setup with outputs-map or known-hosts-output set"
    end
    private_class_method :fetch_failure

    attr_reader :location

    def initialize(outputs, location:)
      @outputs = outputs
      @location = location
    end

    def size = @outputs.size

    # Returns {name => value} for the map's entries.
    def resolve(entries)
      entries.to_h do |entry|
        value = convert(entry, @outputs[entry.output])
        if value.nil? || value.empty?
          raise Error, "Inventory output '#{entry.output}' (for #{entry.name}) is missing or empty in #{@location} (sensitive outputs are not published). Has the root been applied and published?" unless entry.optional

          value = ""
        end
        [entry.name, value]
      end
    end

    # The known_hosts lines an output holds: one string with a line per host key, or a list of
    # such strings.
    def known_hosts(output)
      value = @outputs[output]
      lines = case value
              when String then value
              when Array then value.all?(String) ? value.join("\n") : nil
              end
      raise Error, "Inventory output '#{output}' (known-hosts-output) holds neither a string nor a list of strings in #{@location}" if lines.nil? && !value.nil?
      raise Error, "Inventory output '#{output}' (known-hosts-output) is missing or empty in #{@location} (sensitive outputs are not published). Has the root been applied and published?" if lines.to_s.strip.empty?

      lines
    end

    private

    def convert(entry, value)
      case value
      when nil
        nil
      when Array
        elements = value.flatten.map { |element| scalar(entry, element) }
        entry.first ? elements.first.to_s : elements.join(",")
      else
        raise Error, "Inventory output '#{entry.output}' is not a list, so [0] does not apply" if entry.first

        scalar(entry, value)
      end
    end

    def scalar(entry, element)
      case element
      when String, Numeric, true, false
        string = element.to_s
        if string.match?(/[\s,]/) && !string.empty?
          raise Error, "Inventory output '#{entry.output}' holds an element with whitespace or a comma, which a host list cannot carry"
        end

        string
      else
        raise Error, "Inventory output '#{entry.output}' holds a nested object; map a list or a scalar output instead"
      end
    end
  end
end
