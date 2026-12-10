# frozen_string_literal: true

require "fileutils"
require "shellwords"
require "tmpdir"
require_relative "github"
require_relative "runner"
require_relative "kamal"
require_relative "deploy"
require_relative "metadata"
require_relative "notify"
require_relative "env_export"
require_relative "known_hosts"
require_relative "inventory"
require_relative "operations"
require_relative "revision_check"

module CiDeploy
  # Entry point for the actions' steps. Every input arrives as an environment variable (never
  # interpolated into a script), and every command runs as an argument vector.
  class CLI
    def initialize(argv, env: ENV, out: $stdout)
      @argv = argv
      @env = env
      @out = out
      @github = Github.new(env: env, out: out)
    end

    def run
      command = @argv.first.to_s
      handler = {
        "known-hosts" => :known_hosts,
        "export-env" => :export_env,
        "inventory-inputs" => :inventory_inputs,
        "inventory-fetch" => :inventory_fetch,
        "inventory-outputs" => :inventory_outputs,
        "prepare-secrets" => :prepare_secrets,
        "kamal-env" => :kamal_env,
        "deploy" => :deploy,
        "cleanup" => :cleanup,
        "notify" => :notify,
        "report-setup-failure" => :report_setup_failure,
        "finish" => :finish,
        "operation" => :operation,
        "revision-check" => :revision_check
      }[command]
      unless handler
        @out.puts "usage: ci-deploy <#{%w[inventory-inputs inventory-fetch known-hosts export-env inventory-outputs prepare-secrets kamal-env deploy cleanup notify report-setup-failure finish operation revision-check].join('|')}>"
        return 2
      end

      send(handler) || 0
    rescue ArgumentError, Inventory::Error, Metadata::PolicyViolation, Kamal::Error => e
      @github.error(e.message)
      1
    # Anything else is a bug or an environment problem, not a crash: the step still fails with an
    # annotation and status 1, and the backtrace goes to the log for diagnosis.
    rescue StandardError => e
      @github.error("Unexpected #{e.class}: #{e.message}")
      @out.puts(e.backtrace) if e.backtrace
      1
    end

    private

    def input(name, default = "")
      value = @env.fetch("CI_DEPLOY_IN_#{name}", "").to_s
      value.strip.empty? ? default : value
    end

    def project_dir
      dir = @env.fetch("CI_DEPLOY_PROJECT_DIR", "")
      raise ArgumentError, "CI_DEPLOY_PROJECT_DIR is not set: run the setup action first" if dir.empty?
      raise ArgumentError, "project directory #{dir} does not exist" unless Dir.exist?(dir)

      dir
    end

    # The deploy and operations actions must run the very code the setup action prepared: same
    # revision, same bundle, same helpers on PATH.
    def ensure_same_revision!
      home = @env.fetch("CI_DEPLOY_HOME", "")
      raise ArgumentError, "CI_DEPLOY_HOME is not set: run the setup action first" if home.empty?

      action_home = @env.fetch("CI_DEPLOY_ACTION_HOME", "")
      return if action_home.empty? || File.realpath(action_home) == File.realpath(home)

      raise ArgumentError, "the setup action ran from #{home}, this action from #{action_home}: pin every marcortola/ci-deploy action to the same SHA"
    end

    def kamal
      config = input("CONFIG", @env.fetch("CI_DEPLOY_CONFIG", "etc/kamal/deploy.yml"))
      raise ArgumentError, "Kamal configuration #{config} not found in #{project_dir}" unless File.file?(File.join(project_dir, config))

      Kamal.new(runner: runner, config: config, destination: input("DESTINATION"))
    end

    def runner = Runner.new(out: @out, chdir: project_dir)

    # The inventory the fetch step wrote, named in errors by the object it came from.
    def inventory = Inventory.load(input("INVENTORY"), "s3://#{input('INVENTORY_BUCKET')}/#{input('INVENTORY_KEY')}")

    # The host keys come from exactly one place, so pinning stays mandatory: the known-hosts lines,
    # or the inventory output known-hosts-output names. Returns that output's name, or "".
    def require_one_host_key_source
      lines = input("KNOWN_HOSTS")
      output = input("KNOWN_HOSTS_OUTPUT")
      if lines.empty? && output.empty?
        raise ArgumentError, "setup needs the SSH host keys of every host Kamal and the ci-deploy helpers reach: pass known-hosts " \
                             "(known_hosts lines) or known-hosts-output (the inventory output holding them); #{KnownHosts::HELP}"
      end
      raise ArgumentError, "pass known-hosts or known-hosts-output, not both: the host keys come from one place" unless lines.empty? || output.empty?

      output
    end

    # The setup action's first inventory step, before any credentials. The inventory is read only
    # when outputs-map or known-hosts-output asks for it, so a job that passes vars without
    # id-token: write (an operations job) never needs it. The reader role, bucket and key go to
    # the credentials and fetch steps as outputs; every missing one fails the step by name.
    def inventory_inputs
      output = require_one_host_key_source
      entries = Inventory.parse_map(input("OUTPUTS_MAP"))
      if output.empty? && entries.empty?
        @github.set_output("read", "false")
        return 0
      end

      settings = Inventory.settings(inputs: Inventory::VARIABLES.keys.to_h { |name| [name, input("INVENTORY_#{name.upcase.tr('-', '_')}")] },
                                    vars: EnvExport.parse(input("VARS"), :vars))
      if @env.fetch("ACTIONS_ID_TOKEN_REQUEST_URL", "").empty? || @env.fetch("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "").empty?
        raise ArgumentError, "setup reads the inventory (outputs-map or known-hosts-output is set) with GitHub OIDC, but this job " \
                             "cannot request an OIDC token: add `id-token: write` to the job's permissions, beside every scope it already " \
                             "uses (a job-level block replaces the workflow's)."
      end

      settings.each { |name, value| @github.set_output(name, value) }
      @github.set_output("read", "true")
      @out.puts "Reading the inventory s3://#{settings['bucket']}/#{settings['key']} as #{settings['role-arn']}."
      0
    end

    # Runs with the reader role's session in its own environment only (the credentials step
    # outputs it, never exports it) and writes the inventory under RUNNER_TEMP for the steps that
    # read it. Nothing it writes for later steps holds a credential.
    def inventory_fetch
      temp = @env.fetch("RUNNER_TEMP", "")
      path = File.join(temp.empty? ? Dir.tmpdir : temp, "ci-deploy-inventory.json")
      fetched = Inventory.fetch(runner: Runner.new(out: @out), bucket: input("INVENTORY_BUCKET"), key: input("INVENTORY_KEY"), path: path)
      @github.set_output("path", path)
      @out.puts "Read #{fetched.size} outputs from #{fetched.location}."
      0
    end

    # The setup action's step before the SSH agent and every step that can reach a host: a missing
    # or malformed value fails the job before anything connects. Standard library only.
    def known_hosts
      output = require_one_host_key_source
      entries = if output.empty?
                  KnownHosts.parse(input("KNOWN_HOSTS"))
                else
                  KnownHosts.parse(inventory.known_hosts(output), source: "inventory output '#{output}'")
                end
      KnownHosts.new(home: @env.fetch("HOME", "").empty? ? Dir.home : @env.fetch("HOME")).write(entries)
      @out.puts "Pinned #{entries.size} SSH host keys; Kamal and the ci-deploy helpers refuse any other:"
      entries.each { |entry| @out.puts "  #{entry.hosts} #{entry.type}" }
      0
    end

    def export_env
      result = EnvExport.new(github: @github).call(vars_json: input("VARS"), secrets_json: input("SECRETS"))
      @out.puts "Exported #{result.exported.size} variables and secrets."
      0
    end

    # After the variables, so an output wins over a variable of the same name. The inventory holds
    # no sensitive output (the publisher drops them), so values are logged.
    def inventory_outputs
      entries = Inventory.parse_map(input("OUTPUTS_MAP"))
      return 0 if entries.empty?

      values = inventory.resolve(entries)
      @out.puts "Resolved inventory outputs:"
      values.each do |name, value|
        @github.set_env(name, value)
        @out.puts "  #{name}=#{value}"
      end
      0
    end

    def prepare_secrets
      file = input("SECRETS_FILE")
      return 0 if file.empty?

      source = File.join(project_dir, file)
      raise ArgumentError, "secrets file #{file} not found in #{project_dir}" unless File.file?(source)

      FileUtils.mkdir_p(File.join(project_dir, ".kamal"))
      FileUtils.cp(source, File.join(project_dir, ".kamal", File.basename(file)))
      @out.puts "Copied #{file} to .kamal/#{File.basename(file)}"
      0
    end

    # Kamal reads these while rendering the configuration, so every later kamal call needs them -
    # the deploy, and also the rollback and version reads after it. They are exported to the job.
    def kamal_env
      { "REGISTRY" => "REGISTRY", "REGISTRY_USER" => "REGISTRY_USER", "REGISTRY_PASSWORD" => "REGISTRY_PASSWORD",
        "SSH_USER" => "SSH_USER", "SSH_PORT" => "SSH_PORT" }.each do |input_name, variable|
        value = input(input_name)
        next if value.empty?

        @github.mask(value) if variable == "REGISTRY_PASSWORD"
        @github.set_env(variable, value)
      end
      0
    end

    # Any failure before Deploy reports its own result (a refused policy, an invalid input, a
    # project that is not a git checkout, `kamal config` failing, any unexpected error) still sets
    # deploy-result, so the report says what happened instead of "cancelled or interrupted".
    def deploy
      ensure_same_revision!
      policy = input("BRANCH_POLICY", "enforce")
      metadata = Metadata.new(github: @github, branch: @env.fetch("GITHUB_REF_NAME", ""), commit: @env.fetch("GITHUB_SHA", ""),
                              destination: input("DESTINATION"), production_branch: input("PRODUCTION_BRANCH", "main"),
                              production_destination: input("PRODUCTION_DESTINATION", "production"),
                              policy: policy)
      begin
        metadata.validate!
        ensure_checkout_is_the_workflow_commit! if policy == "enforce"
      rescue Metadata::PolicyViolation
        @github.set_output("deploy-result", "refused")
        @github.set_output("rollback-result", "not-attempted")
        raise
      end
      metadata.export

      rollback = input("ROLLBACK")
      raise ArgumentError, "the rollback input is required: auto or off" if rollback.empty?

      deployer = Deploy.new(kamal: kamal, runner: runner, github: @github, mode: input("BUILD_MODE", "kamal"),
                            version: input("VERSION"), rollback: rollback,
                            skip_hooks: input("SKIP_HOOKS", "false") == "true", before_deploy: before_deploy_command,
                            command_env: command_env)
      outcome = deployer.call
      @out.puts "Deploy result: #{outcome.deploy_result}; rollback: #{outcome.rollback_result}"
      outcome.success? ? 0 : 1
    rescue Metadata::PolicyViolation
      raise
    # Once kamal deploy has run, the error may have come mid-deploy or mid-rollback: no host state
    # can be claimed, so the rollback result is unknown rather than not-attempted.
    rescue StandardError => e
      @github.set_output("deploy-result", "error")
      @github.set_output("rollback-result", deployer&.deploy_started? ? "unknown" : "not-attempted")
      raise e
    end

    # The branch policy checks GITHUB_REF_NAME and GITHUB_SHA; the code deployed is the checkout's
    # HEAD. Under `enforce` they must be the same commit, or a policy-checked run could deploy
    # other code. A checkout whose commit cannot be read is refused too: the check fails closed.
    def ensure_checkout_is_the_workflow_commit!
      expected = @env.fetch("GITHUB_SHA", "")
      return if expected.empty?

      head = runner.run("git", "rev-parse", "HEAD", echo: false, quiet: true)
      unless head.success?
        raise Metadata::PolicyViolation,
              "Could not read the checkout's commit (git rev-parse HEAD exited with status #{head.status}), so it cannot be checked against the workflow's commit #{expected}; " \
              "with branch-policy enforce the deploy is refused. Check out the repository (the setup action's checkout input) or set branch-policy to off."
      end
      return if head.output.strip == expected

      raise Metadata::PolicyViolation,
            "The checkout is at #{head.output.strip}, not the workflow's commit #{expected}; with branch-policy enforce the deployed code must be the commit the policy checked."
    end

    # The before-deploy and cleanup commands see the destination the way Kamal's hooks do, so a
    # helper such as ci-deploy-host-control acts only for the destination being deployed. Without
    # a destination the variable is removed, never inherited from the job.
    def command_env
      destination = input("DESTINATION")
      { "KAMAL_DESTINATION" => destination.empty? ? nil : destination }
    end

    # Split like the cleanup command: words, no shell. Empty runs nothing.
    def before_deploy_command
      command = input("BEFORE_DEPLOY_COMMAND")
      return nil if command.empty?

      Shellwords.split(command)
    rescue ArgumentError => e
      raise ArgumentError, "the before-deploy command cannot be split: #{e.message}"
    end

    # Runs after the deploy whatever its result. Its own failure is reported and swallowed, so it
    # never replaces the deploy's result.
    def cleanup
      command = input("CLEANUP_COMMAND")
      return 0 if command.empty?

      argv = Shellwords.split(command)
      result = runner.run(*argv, env: command_env)
      @github.warning("The cleanup command exited with status #{result.status}; the deploy result is unchanged.") unless result.success?
      0
    rescue ArgumentError => e
      @github.warning("The cleanup command could not be parsed (#{e.message}); the deploy result is unchanged.")
      0
    end

    def notify
      destination = input("DESTINATION")
      environment = input("ENVIRONMENT_NAME", destination.empty? ? "production" : destination)
      report(environment: environment, deploy_result: input("RESULT"), rollback_result: input("ROLLBACK_RESULT"))
      0
    rescue StandardError => e
      @github.warning("Deploy reporting failed (#{e.class}); the deploy result is unchanged.")
      0
    end

    # The setup action's last step, run only after one of its steps failed: GitHub then skips the
    # deploy action and its reporting, so setup reports the failed deploy itself. Silent unless the
    # setup action was told what it deploys (report-destination or report-environment-name), so
    # operations jobs and configuration checks never report. The token comes from the explicit
    # input, the secrets JSON (the failure may precede their export) or the environment. Setup has
    # failed already, so this never fails, and never prints the token.
    def report_setup_failure
      destination = input("REPORT_DESTINATION")
      environment = input("REPORT_ENVIRONMENT_NAME", destination)
      return 0 if environment.empty?

      report(environment: environment, deploy_result: "setup-failed", rollback_result: "not-attempted", secrets_json: input("SECRETS"))
      0
    rescue StandardError => e
      @github.warning("Setup failure reporting failed (#{e.class}); the setup failure above is unchanged.")
      0
    end

    def report(environment:, deploy_result:, rollback_result:, secrets_json: "")
      Notify.new(github: @github, env: @env).call(
        explicit_token: input("ROLLBAR_TOKEN"), secrets_json: secrets_json, environment: environment,
        deploy_result: deploy_result, rollback_result: rollback_result,
        repository: @env.fetch("GITHUB_REPOSITORY", ""), revision: @env.fetch("GITHUB_SHA", ""),
        actor: @env.fetch("GITHUB_ACTOR", ""),
        run_url: "#{@env.fetch('GITHUB_SERVER_URL', 'https://github.com')}/#{@env.fetch('GITHUB_REPOSITORY', '')}/actions/runs/#{@env.fetch('GITHUB_RUN_ID', '')}"
      )
    end

    # Restores the deploy's own result after the steps that always run.
    def finish
      result = input("RESULT")
      rollback = input("ROLLBACK_RESULT")
      if rollback == "failed"
        @github.error("The rollback did not complete. The failed version may still be serving - intervene manually.")
      elsif rollback == "unknown"
        @github.error("The deploy step failed unexpectedly after kamal deploy started, so neither the version serving nor the rollback is known. The failed version may be serving - intervene manually.")
      end
      return 0 if result == "success"

      @github.error("Deploy finished with result '#{result.empty? ? 'unknown (the deploy step did not complete)' : result}'.")
      1
    end

    def operation
      ensure_same_revision!
      inputs = %w[operation target command args roles hosts server container-mode stack lines since grep].to_h do |name|
        [name, input(name.upcase.tr("-", "_"))]
      end
      argvs = Operations.new(inputs).argvs
      kamal_runner = kamal
      argvs.each do |args|
        result = kamal_runner.run(*args)
        return result.status unless result.success?
      end
      0
    rescue Operations::Invalid => e
      @github.error(e.message)
      1
    end

    def revision_check
      component = input("COMPONENT", ".")
      check = RevisionCheck.new(component: component, workflows: input("WORKFLOWS", ".github/workflows"),
                                own_ref: input("OWN_REF", RevisionCheck.ref_from_action_path(@env.fetch("CI_DEPLOY_ACTION_HOME", ""))))
      result = check.call
      result.errors.each { |error| @github.error(error) }
      return 1 unless result.ok?

      @out.puts "#{RevisionCheck::REPOSITORY} is pinned to #{result.sha} in #{result.references.size} references."
      @github.set_output("sha", result.sha)
      0
    end
  end
end
