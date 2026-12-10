# frozen_string_literal: true

require_relative "../test_helper"
require "socket"

# The steps of the deploy action, run as the action runs them: separate processes sharing only
# the GitHub files and the environment.
class CliTest < Minitest::Test
  SHA = "0123456789abcdef0123456789abcdef01234567"
  INVENTORY_VARS = { "INVENTORY_ROLE_ARN" => "arn:aws:iam::123456789012:role/example-reader", "INVENTORY_BUCKET" => "example-inventory",
                     "INVENTORY_KEY" => "inventory/production.json" }.freeze
  OIDC = { "ACTIONS_ID_TOKEN_REQUEST_URL" => "https://token.example", "ACTIONS_ID_TOKEN_REQUEST_TOKEN" => "example-request-token" }.freeze
  HOST_KEY_BLOB = "AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ"

  def setup
    @gh = TestSupport::GithubFiles.new
    @project = File.join(tmpdir, "project")
    FileUtils.mkdir_p(File.join(@project, "etc/kamal"))
    File.write(File.join(@project, "etc/kamal/deploy.yml"), "service: example\n")
    @stubs = TestSupport::Stubs.new(tmpdir)
    @stubs.add("git", "case \"$*\" in \"rev-parse HEAD\") echo #{SHA} ;; esac")
    kamal(build: 0, deploy: 0)
    @stubs.add("ci-deploy-push-env")
  end

  def teardown = @gh.cleanup

  def kamal(build:, deploy:)
    @stubs.add("kamal", <<~SH)
      case "$1" in
        app) printf 'App Host: 192.0.2.10\\nprevious\\n\\n' ;;
        build) exit #{build} ;;
        deploy) exit #{deploy} ;;
      esac
    SH
  end

  # The deploy step needs an explicit rollback policy; tests that are not about it use off.
  def step(command, inputs = {}, env = {})
    inputs = { rollback: "off" }.merge(inputs) if command == "deploy"
    base = @gh.env.merge("PATH" => @stubs.path, "CI_DEPLOY_HOME" => ROOT, "CI_DEPLOY_ACTION_HOME" => ROOT,
                         "CI_DEPLOY_PROJECT_DIR" => @project, "CI_DEPLOY_CONFIG" => "etc/kamal/deploy.yml",
                         "GITHUB_REF_NAME" => "main", "GITHUB_SHA" => SHA, "GITHUB_REPOSITORY" => "example/app")
    inputs.each { |name, value| base["CI_DEPLOY_IN_#{name.to_s.upcase}"] = value }
    Open3.capture2e(clean_env(base.merge(env)), RbConfig.ruby, File.join(ROOT, "bin/ci-deploy"), command, **spawn_options)
  end

  def test_unknown_command_prints_usage
    output, status = step("nope")
    assert_equal 2, status.exitstatus
    assert_includes output, "usage: ci-deploy"
  end

  def test_successful_deploy_and_finish
    _output, status = step("deploy")
    assert status.success?
    assert_equal "success", @gh.outputs["deploy-result"]
    _output, status = step("finish", result: "success", rollback_result: "not-needed")
    assert status.success?
  end

  # The push is found on PATH by name, as the setup action puts this revision's bin/ there.
  def test_deploy_pushes_the_env_files_right_before_kamal_deploy
    output, status = step("deploy", { destination: "staging" })
    assert status.success?, output
    calls = @stubs.calls.reject { |call| call.first == "git" }.map { |call| call.first(3) }
    assert_equal [%w[kamal app version], %w[kamal build push], %w[ci-deploy-push-env -c etc/kamal/deploy.yml], %w[kamal deploy --skip-push]], calls
    assert_equal [["-c", "etc/kamal/deploy.yml", "-d", "staging", "--version=#{SHA}"]], @stubs.calls_to("ci-deploy-push-env")
  end

  def test_failed_env_push_fails_the_step_without_a_deploy_and_finish_keeps_the_failure
    @stubs.add("ci-deploy-push-env", "exit 1")
    _output, status = step("deploy", rollback: "auto")
    refute status.success?
    assert_equal({ "deploy-result" => "env-push-failed", "rollback-result" => "not-attempted" },
                 @gh.outputs.slice("deploy-result", "rollback-result"))
    refute(@stubs.calls_to("kamal").any? { |args| %w[deploy rollback].include?(args.first) })

    output, status = step("finish", result: "env-push-failed", rollback_result: "not-attempted")
    refute status.success?
    assert_includes output, "Deploy finished with result 'env-push-failed'"
  end

  def test_failed_build_only_reads_from_hosts_and_finish_keeps_the_failure
    kamal(build: 1, deploy: 0)
    _output, status = step("deploy", rollback: "auto")
    refute status.success?
    assert_equal [%w[app version], %w[build push]], @stubs.calls_to("kamal").map { |args| args.first(2) }
    assert_equal "build-failed", @gh.outputs["deploy-result"]

    output, status = step("finish", result: "build-failed", rollback_result: "not-attempted")
    refute status.success?
    assert_includes output, "Deploy finished with result 'build-failed'"
  end

  # Staging is reset to the production branch on demand: enforce guards production only.
  def test_the_production_branch_deploys_to_staging_under_enforce
    output, status = step("deploy", { destination: "staging" })
    assert status.success?, output
    refute_includes output, "reserved for production"
    assert_equal "success", @gh.outputs["deploy-result"]
    assert(@stubs.calls_to("kamal").any? { |args| args.first == "deploy" && args.each_cons(2).include?(%w[-d staging]) })
    assert_equal "staging", @gh.exported["DEPLOY_ENV"]
  end

  def test_the_production_branch_to_staging_still_requires_the_workflow_commit
    @stubs.add("git", "case \"$*\" in \"rev-parse HEAD\") echo #{"f" * 40} ;; esac")
    output, status = step("deploy", { destination: "staging" })
    refute status.success?
    assert_includes output, "not the workflow's commit #{SHA}"
    assert_equal({ "deploy-result" => "refused", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  def test_a_feature_branch_deploys_to_staging_under_enforce
    output, status = step("deploy", { destination: "staging" }, "GITHUB_REF_NAME" => "feature/login")
    assert status.success?, output
    assert_equal "success", @gh.outputs["deploy-result"]
  end

  def test_branch_policy_violation_reports_refused_and_runs_nothing
    output, status = step("deploy", { destination: "production" }, "GITHUB_REF_NAME" => "feature/login")
    refute status.success?
    assert_includes output, "Production deployments are only allowed from the 'main' branch, not 'feature/login'."
    assert_equal({ "deploy-result" => "refused", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  def test_no_destination_from_a_feature_branch_is_refused_as_production
    output, status = step("deploy", {}, "GITHUB_REF_NAME" => "feature/login")
    refute status.success?
    assert_includes output, "Production deployments are only allowed from the 'main' branch, not 'feature/login'."
    assert_equal({ "deploy-result" => "refused", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  def test_custom_production_names_are_enforced
    names = { production_branch: "release", production_destination: "live" }
    output, status = step("deploy", names.merge(destination: "live"))
    refute status.success?
    assert_includes output, "Production deployments are only allowed from the 'release' branch, not 'main'."
    assert_equal "refused", @gh.outputs["deploy-result"]
    assert_empty @stubs.calls_to("kamal")

    output, status = step("deploy", names.merge(destination: "staging"), "GITHUB_REF_NAME" => "release")
    assert status.success?, output
    output, status = step("deploy", names.merge(destination: "production"), "GITHUB_REF_NAME" => "feature/login")
    assert status.success?, "with a custom production destination, 'production' is an ordinary destination: #{output}"
  end

  def test_the_rollback_policy_is_required
    output, status = step("deploy", rollback: "")
    refute status.success?
    assert_includes output, "the rollback input is required: auto or off"
    assert_equal({ "deploy-result" => "error", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  def test_an_invalid_version_reports_error_not_cancelled
    output, status = step("deploy", version: "not a tag")
    refute status.success?
    assert_includes output, "is not a valid image tag"
    assert_equal "error", @gh.outputs["deploy-result"]
    assert_equal "not-attempted", @gh.outputs["rollback-result"]
    assert_empty @stubs.calls_to("kamal")
  end

  def test_a_project_that_is_not_a_git_checkout_reports_error
    @stubs.add("git", "exit 128")
    output, status = step("deploy", branch_policy: "off")
    refute status.success?
    assert_includes output, "is not a git checkout"
    assert_equal "error", @gh.outputs["deploy-result"]
  end

  def test_a_failing_kamal_config_in_prebuilt_mode_reports_error
    @stubs.add("kamal", <<~SH)
      case "$1" in
        app) printf 'App Host: 192.0.2.10\nprevious\n\n' ;;
        config) echo "ERROR (KeyError): missing secret" >&2; exit 1 ;;
      esac
    SH
    output, status = step("deploy", build_mode: "prebuilt", version: "v2")
    refute status.success?
    assert_includes output, "kamal config failed"
    assert_equal "error", @gh.outputs["deploy-result"]
    assert_equal "not-attempted", @gh.outputs["rollback-result"]
    refute(@stubs.calls_to("kamal").any? { |args| args.first == "deploy" })
  end

  def test_an_error_result_is_reported_as_failed_and_re_raised
    output, status = step("finish", result: "error", rollback_result: "not-attempted")
    refute status.success?
    assert_includes output, "Deploy finished with result 'error'"
  end

  def test_enforce_refuses_a_checkout_that_is_not_the_workflow_commit
    @stubs.add("git", "case \"$*\" in \"rev-parse HEAD\") echo #{"f" * 40} ;; esac")
    output, status = step("deploy")
    refute status.success?
    assert_includes output, "not the workflow's commit #{SHA}"
    assert_equal({ "deploy-result" => "refused", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")

    _output, status = step("deploy", branch_policy: "off")
    assert status.success?, "branch-policy off deploys the checkout as it is"
  end

  def test_enforce_refuses_when_the_checkout_commit_cannot_be_read
    @stubs.add("git", "echo 'fatal: not a git repository' >&2; exit 128")
    output, status = step("deploy")
    refute status.success?
    assert_includes output, "::error::Could not read the checkout's commit (git rev-parse HEAD exited with status 128)"
    assert_equal({ "deploy-result" => "refused", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  def test_branch_policy_off_and_custom_production_names
    _output, status = step("deploy", { destination: "staging", branch_policy: "off" })
    assert status.success?
    _output, status = step("deploy", { destination: "live", production_branch: "release", production_destination: "live" },
                           "GITHUB_REF_NAME" => "release")
    assert status.success?
  end

  def test_cleanup_failure_after_a_failed_deploy_keeps_the_original_result
    kamal(build: 0, deploy: 1)
    _output, status = step("deploy")
    refute status.success?
    assert_equal "deploy-failed", @gh.outputs["deploy-result"]

    @stubs.add("cleanup-tool", "exit 9")
    output, status = step("cleanup", cleanup_command: "cleanup-tool --resume 'telemetry stack'")
    assert status.success?, "a failing cleanup must not change the step result"
    assert_includes output, "exited with status 9; the deploy result is unchanged"
    assert_equal [["--resume", "telemetry stack"]], @stubs.calls_to("cleanup-tool")

    _output, status = step("notify", result: "deploy-failed", rollback_result: "disabled")
    assert status.success?
    output, status = step("finish", result: "deploy-failed", rollback_result: "disabled")
    refute status.success?
    assert_includes output, "'deploy-failed'"
  end

  # The setup action puts this repository's bin/ on PATH (after the stubs here, so kamal and ssh record).
  def host_control_env
    @stubs.add("ssh")
    { "PATH" => "#{@stubs.path}:#{File.join(ROOT, 'bin')}", "SSH_USER" => "deploy", "SERVER_IPS" => "192.0.2.10",
      "KAMAL_DESTINATION" => "production" }
  end

  def test_host_control_skips_a_staging_deploy_through_the_before_deploy_and_cleanup_commands
    command = "ci-deploy-host-control --command /usr/local/sbin/example-control"
    env = host_control_env
    output, status = step("deploy", { destination: "staging", branch_policy: "off", before_deploy_command: "#{command} pause" }, env)
    assert status.success?, output
    _output, status = step("cleanup", { destination: "staging", cleanup_command: "#{command} resume" }, env)
    assert status.success?
    assert_empty @stubs.calls_to("ssh"), "a job-level KAMAL_DESTINATION must not leak into a staging deploy"
  end

  def test_host_control_runs_for_production_through_the_before_deploy_and_cleanup_commands
    command = "ci-deploy-host-control --command /usr/local/sbin/example-control"
    env = host_control_env
    output, status = step("deploy", { destination: "production", before_deploy_command: "#{command} pause" }, env)
    assert status.success?, output
    _output, status = step("cleanup", { destination: "production", cleanup_command: "#{command} resume" }, env)
    assert status.success?
    assert_equal ["sudo -n /usr/local/sbin/example-control pause", "sudo -n /usr/local/sbin/example-control resume"],
                 @stubs.calls_to("ssh").map(&:last)
  end

  def test_without_a_destination_the_commands_see_no_kamal_destination
    @stubs.add("show-destination", %(echo "destination=${KAMAL_DESTINATION-unset}" >> "#{tmpdir}/destination.log"))
    _output, status = step("deploy", { before_deploy_command: "show-destination" }, "KAMAL_DESTINATION" => "staging")
    assert status.success?
    _output, status = step("cleanup", { cleanup_command: "show-destination" }, "KAMAL_DESTINATION" => "staging")
    assert status.success?
    assert_equal "destination=unset\ndestination=unset\n", File.read(File.join(tmpdir, "destination.log"))
  end

  def test_cleanup_command_is_not_run_through_a_shell
    marker = File.join(tmpdir, "pwned")
    @stubs.add("cleanup-tool")
    _output, status = step("cleanup", cleanup_command: "cleanup-tool resume; touch #{marker}")
    assert status.success?
    refute File.exist?(marker)
    assert_equal [["resume;", "touch", marker]], @stubs.calls_to("cleanup-tool")
  end

  def test_unparseable_cleanup_command_only_warns
    output, status = step("cleanup", cleanup_command: "tool 'unterminated")
    assert status.success?
    assert_includes output, "::warning::The cleanup command could not be parsed"
  end

  def test_notify_failure_never_fails_the_step
    output, status = step("notify", { rollbar_token: "token", result: "deploy-failed" },
                          "CI_DEPLOY_ROLLBAR_ENDPOINT" => "http://127.0.0.1:9")
    assert status.success?, output
    assert_includes output, "::warning::Could not report the deploy to Rollbar"
  end

  def test_finish_without_a_result_reports_an_interrupted_deploy
    output, status = step("finish")
    refute status.success?
    assert_includes output, "unknown (the deploy step did not complete)"
  end

  def test_finish_flags_a_failed_rollback_even_when_reporting_the_deploy_result
    output, status = step("finish", result: "deploy-failed", rollback_result: "failed")
    refute status.success?
    assert_includes output, "The rollback did not complete"
  end

  def test_deploy_needs_the_setup_action
    output, status = step("deploy", {}, "CI_DEPLOY_HOME" => nil)
    refute status.success?
    assert_includes output, "run the setup action first"

    output, status = step("deploy", {}, "CI_DEPLOY_PROJECT_DIR" => nil)
    refute status.success?
    assert_includes output, "CI_DEPLOY_PROJECT_DIR is not set"
  end

  def test_deploy_from_another_revision_is_refused
    other = File.join(tmpdir, "other")
    FileUtils.mkdir_p(other)
    output, status = step("deploy", {}, "CI_DEPLOY_ACTION_HOME" => other)
    refute status.success?
    assert_includes output, "pin every marcortola/ci-deploy action to the same SHA"
    assert_empty @stubs.calls_to("kamal")
  end

  # An error outside the expected classes (here Errno::ENOENT from a missing action path) still
  # sets the error result, fails the step with an annotation and runs nothing.
  def test_an_unexpected_error_in_the_deploy_step_reports_error
    output, status = step("deploy", {}, "CI_DEPLOY_ACTION_HOME" => File.join(tmpdir, "missing"))
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::Unexpected Errno::ENOENT"
    assert_equal({ "deploy-result" => "error", "rollback-result" => "not-attempted" }, @gh.outputs)
    assert_empty @stubs.calls_to("kamal")
  end

  # Once kamal deploy has run, an unexpected error cannot say whether a host changed or the
  # rollback completed: the rollback result is unknown, never not-attempted.
  def test_an_unexpected_error_after_kamal_deploy_ran_reports_an_unknown_rollback
    kamal(build: 0, deploy: 1)
    fault = File.join(tmpdir, "fault.rb")
    File.write(fault, <<~RUBY)
      $LOAD_PATH.unshift #{File.join(ROOT, 'lib').inspect}
      require "ci_deploy/cli"
      CiDeploy::Rollback.prepend(Module.new { def call(*) = raise(IOError, "connection lost during the rollback") })
    RUBY
    output, status = step("deploy", { rollback: "auto" }, "RUBYOPT" => "-r#{fault}")
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::Unexpected IOError: connection lost during the rollback"
    assert(@stubs.calls_to("kamal").any? { |args| args.first == "deploy" })
    assert_equal "error", @gh.outputs["deploy-result"]
    assert_equal "unknown", @gh.outputs["rollback-result"]

    output, status = step("finish", result: "error", rollback_result: "unknown")
    refute status.success?
    assert_includes output, "intervene manually"
    assert_includes output, "Deploy finished with result 'error'"
  end

  def test_an_unexpected_error_in_another_step_fails_it_with_an_annotation
    File.write(File.join(@project, "etc/kamal/secrets-common"), "A=$A\n")
    File.write(File.join(@project, ".kamal"), "a file where the directory belongs\n")
    output, status = step("prepare-secrets", secrets_file: "etc/kamal/secrets-common")
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::Unexpected Errno::EEXIST"

    output, status = step("operation", { operation: "proxy-details" }, "CI_DEPLOY_ACTION_HOME" => File.join(tmpdir, "missing"))
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::Unexpected Errno::ENOENT"
    assert_empty @stubs.calls_to("kamal")
  end

  def test_export_env_and_kamal_env
    _output, status = step("export-env", vars: '{"APP_HOST":"app.example.com"}', secrets: %({"SSH_KEY":"a\\nb"}))
    assert status.success?
    _output, status = step("kamal-env", registry: "registry.example.com", registry_password: "pw", ssh_user: "deploy")
    assert status.success?
    assert_equal({ "APP_HOST" => "app.example.com", "SSH_KEY" => "a\nb", "REGISTRY" => "registry.example.com",
                   "REGISTRY_PASSWORD" => "pw", "SSH_USER" => "deploy" }, @gh.exported)
  end

  # The setup action's host-key step: composite actions do not enforce required inputs, so the step
  # itself fails on an empty or malformed value, naming the input, before anything is written.
  def test_known_hosts_pins_the_keys_and_refuses_a_missing_or_malformed_input
    home = File.join(tmpdir, "home")
    line = "[192.0.2.10]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ"
    { "" => "::error::setup needs the SSH host keys", "SHA256:nThbg6kXUpJWGl7E1IGOCspRomTxdCARLviKw6E5SY8" => "::error::known-hosts line 1" }.each do |value, error|
      output, status = step("known-hosts", { known_hosts: value }, "HOME" => home)
      assert_equal 1, status.exitstatus, value
      assert_includes output, error
      assert_includes output, "#migrating-from-v1-to-v2"
      refute File.exist?(File.join(home, ".ssh")), value
    end

    output, status = step("known-hosts", { known_hosts: "#{line}\n" }, "HOME" => home)
    assert status.success?, output
    assert_equal "#{line}\n", File.read(File.join(home, ".ssh/known_hosts"))
    assert_includes File.read(File.join(home, ".ssh/config")), "StrictHostKeyChecking yes"
  end

  # The setup action's inventory steps, in order: inventory-inputs decides whether anything is
  # read and resolves the role, bucket and key; inventory-fetch runs with the session in its own
  # environment (a stub aws here); known-hosts and inventory-outputs read the fetched file.
  def inventory_inputs(inputs, env = OIDC)
    step("inventory-inputs", { known_hosts: "192.0.2.10 ssh-ed25519 #{HOST_KEY_BLOB}", vars: JSON.generate(INVENTORY_VARS) }.merge(inputs), env)
  end

  def fetch_inventory(aws_body)
    @stubs.add("aws", aws_body)
    @temp = File.join(tmpdir, "runner-temp")
    FileUtils.mkdir_p(@temp)
    step("inventory-fetch", { inventory_bucket: "example-inventory", inventory_key: "inventory/production.json" },
         "RUNNER_TEMP" => @temp, "AWS_ACCESS_KEY_ID" => "ASIAEXAMPLE", "AWS_SECRET_ACCESS_KEY" => "example-secret",
         "AWS_SESSION_TOKEN" => "example-session")
  end

  def test_inventory_inputs_resolve_from_vars_and_an_explicit_input_overrides_them
    output, status = inventory_inputs(outputs_map: "WEB_SERVER_IPS=web_server_ips")
    assert status.success?, output
    assert_equal({ "role-arn" => INVENTORY_VARS["INVENTORY_ROLE_ARN"], "bucket" => "example-inventory", "key" => "inventory/production.json",
                   "read" => "true" }, @gh.outputs)

    output, status = inventory_inputs(outputs_map: "WEB_SERVER_IPS=web_server_ips", inventory_key: "inventory/staging.json",
                                      inventory_bucket: "example-other-inventory")
    assert status.success?, output
    assert_equal "inventory/staging.json", @gh.outputs["key"]
    assert_equal "example-other-inventory", @gh.outputs["bucket"]
    assert_empty @gh.exported, "nothing reaches the job's environment"
  end

  # Every inventory variable resolves from vars, yet nothing asks for the inventory: no reader runs,
  # and a job without id-token: write (no OIDC request variables here) is unaffected.
  def test_inventory_inputs_read_nothing_without_an_outputs_map_or_known_hosts_output
    output, status = inventory_inputs({ vars: JSON.generate(INVENTORY_VARS), outputs_map: "", known_hosts_output: "" }, {})
    assert status.success?, output
    assert_equal({ "read" => "false" }, @gh.outputs)
  end

  def test_inventory_inputs_fail_naming_an_unresolved_variable
    output, status = inventory_inputs(outputs_map: "WEB_SERVER_IPS=web_server_ips", vars: JSON.generate(INVENTORY_VARS.except("INVENTORY_KEY")))
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::"
    assert_includes output, "INVENTORY_KEY is not set"
    refute_includes @gh.outputs.keys, "read"
  end

  def test_inventory_inputs_fail_without_the_id_token_permission
    output, status = inventory_inputs({ known_hosts: "", known_hosts_output: "known_hosts" }, {})
    assert_equal 1, status.exitstatus
    assert_includes output, "id-token: write"
  end

  def test_inventory_inputs_need_exactly_one_host_key_source
    output, status = inventory_inputs({ known_hosts_output: "known_hosts" })
    assert_equal 1, status.exitstatus
    assert_includes output, "not both"
    output, status = inventory_inputs({ known_hosts: "" })
    assert_equal 1, status.exitstatus
    assert_includes output, "known-hosts-output"
  end

  def test_inventory_fetch_writes_the_object_under_runner_temp_and_exports_no_credential
    fixture = File.join(ROOT, "test/fixtures/inventory/inventory.json")
    output, status = fetch_inventory(%(cp "#{fixture}" "$7"))
    assert status.success?, output
    assert_equal [["s3api", "get-object", "--bucket", "example-inventory", "--key", "inventory/production.json", File.join(@temp, "ci-deploy-inventory.json")]],
                 @stubs.calls_to("aws")
    assert_equal({ "path" => File.join(@temp, "ci-deploy-inventory.json") }, @gh.outputs)
    assert_empty @gh.exported
    %w[ASIAEXAMPLE example-secret example-session].each { |value| refute_includes output, value }
  end

  def test_inventory_fetch_failures_name_the_cause
    output, status = fetch_inventory("echo 'An error occurred (AccessDenied) when calling the GetObject operation: Access Denied' >&2; exit 254")
    assert_equal 1, status.exitstatus
    assert_includes output, "::error::Access to the inventory s3://example-inventory/inventory/production.json was denied"
    assert_empty @gh.outputs
  end

  def test_known_hosts_from_an_inventory_output
    home = File.join(tmpdir, "home")
    path = File.join(tmpdir, "inventory.json")
    File.write(path, JSON.generate("known_hosts" => ["192.0.2.10 ssh-ed25519 #{HOST_KEY_BLOB}", "192.0.2.11 ssh-ed25519 #{HOST_KEY_BLOB}"], "bad_known_hosts" => "SHA256:abc"))
    output, status = step("known-hosts", { known_hosts_output: "known_hosts", inventory: path }, "HOME" => home)
    assert status.success?, output
    assert_equal "192.0.2.10 ssh-ed25519 #{HOST_KEY_BLOB}\n192.0.2.11 ssh-ed25519 #{HOST_KEY_BLOB}\n", File.read(File.join(home, ".ssh/known_hosts"))

    output, status = step("known-hosts", { known_hosts_output: "bad_known_hosts", inventory: path }, "HOME" => File.join(tmpdir, "other"))
    assert_equal 1, status.exitstatus
    assert_includes output, "inventory output 'bad_known_hosts' line 1"
  end

  def test_inventory_outputs_export_the_mapped_outputs_and_fail_naming_a_missing_one
    path = File.join(ROOT, "test/fixtures/inventory/inventory.json")
    output, status = step("inventory-outputs", outputs_map: "WEB_SERVER_IPS=web_server_ips\nDB=database_server_ips[0]", inventory: path)
    assert status.success?, output
    assert_equal({ "WEB_SERVER_IPS" => "192.0.2.10,192.0.2.11", "DB" => "192.0.2.30" }, @gh.exported)

    output, status = step("inventory-outputs", outputs_map: "CACHE=cache_ips", inventory: path, inventory_bucket: "example-inventory",
                                               inventory_key: "inventory/production.json")
    assert_equal 1, status.exitstatus
    assert_includes output, "Inventory output 'cache_ips' (for CACHE) is missing or empty in s3://example-inventory/inventory/production.json (sensitive outputs are not published)"
    refute_includes @gh.exported.keys, "CACHE"
  end

  def test_prepare_secrets_copies_the_file_and_refuses_a_missing_one
    File.write(File.join(@project, "etc/kamal/secrets-common"), "A=$A\n")
    _output, status = step("prepare-secrets", secrets_file: "etc/kamal/secrets-common")
    assert status.success?
    assert File.file?(File.join(@project, ".kamal/secrets-common"))

    output, status = step("prepare-secrets", secrets_file: "etc/kamal/missing")
    refute status.success?
    assert_includes output, "secrets file etc/kamal/missing not found"
  end
end

# The setup action's failure report, run as the action runs it against a local stand-in for
# Rollbar that records each request.
class SetupFailureReportTest < Minitest::Test
  class FakeRollbar
    attr_reader :requests

    def initialize(status: 200)
      @status = status
      @requests = []
      @server = TCPServer.new("127.0.0.1", 0)
      @thread = Thread.new do
        loop { serve(@server.accept) }
      rescue IOError
        nil
      end
    end

    def url = "http://127.0.0.1:#{@server.addr[1]}"

    def stop
      @server.close
      @thread.join
    end

    private

    def serve(client)
      path = client.gets.to_s.split[1]
      headers = {}
      while (line = client.gets) && line != "\r\n"
        name, value = line.split(":", 2)
        headers[name.downcase] = value.strip
      end
      body = client.read(headers["content-length"].to_i)
      @requests << { path: path, token: headers["x-rollbar-access-token"], body: JSON.parse(body) }
      client.write("HTTP/1.1 #{@status} Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
    ensure
      client.close
    end
  end

  TOKEN = "rollbar-token-from-secrets"

  def setup
    @gh = TestSupport::GithubFiles.new
    @rollbar = FakeRollbar.new
  end

  def teardown
    @rollbar.stop
    @gh.cleanup
  end

  # No CI_DEPLOY_HOME or project directory: the failure may come before setup records them.
  def report(inputs, env = {})
    base = @gh.env.merge("CI_DEPLOY_ROLLBAR_ENDPOINT" => @rollbar.url, "GITHUB_REPOSITORY" => "example/app",
                         "GITHUB_SHA" => "abc123", "GITHUB_RUN_ID" => "7")
    inputs.each { |name, value| base["CI_DEPLOY_IN_#{name.to_s.upcase}"] = value }
    Open3.capture2e(clean_env(base.merge(env)), RbConfig.ruby, File.join(ROOT, "bin/ci-deploy"), "report-setup-failure", **spawn_options)
  end

  def test_reports_a_failed_deploy_and_a_critical_item_with_the_token_from_the_secrets_json
    output, status = report(report_destination: "staging", secrets: JSON.generate("ROLLBAR_SERVER_TOKEN" => TOKEN, "OTHER" => "x"))
    assert status.success?, output
    deploy, item = @rollbar.requests
    assert_equal ["/api/1/deploy", "/api/1/item/"], @rollbar.requests.map { |request| request[:path] }
    assert_equal TOKEN, deploy[:token]
    assert_equal({ "environment" => "staging", "revision" => "abc123", "status" => "failed" }, deploy[:body].slice("environment", "revision", "status"))
    assert_equal TOKEN, item[:body]["access_token"]
    assert_equal "critical", item[:body]["data"]["level"]
    assert_includes item[:body]["data"]["body"]["message"]["body"], "setup-failed"
    refute_includes output, TOKEN
  end

  def test_the_explicit_token_and_environment_name_win_and_an_environment_name_alone_reports
    _output, status = report(report_destination: "staging", report_environment_name: "stage-eu", rollbar_token: "explicit",
                             secrets: JSON.generate("ROLLBAR_TOKEN" => TOKEN))
    assert status.success?
    assert_equal "explicit", @rollbar.requests.first[:token]
    assert_equal "stage-eu", @rollbar.requests.first[:body]["environment"]

    _output, status = report(report_environment_name: "production", secrets: JSON.generate("ROLLBAR_TOKEN" => TOKEN))
    assert status.success?
    assert_equal "production", @rollbar.requests.last[:body]["data"]["environment"]
  end

  def test_silent_without_a_destination_or_environment_to_report
    output, status = report(secrets: JSON.generate("ROLLBAR_TOKEN" => TOKEN))
    assert status.success?, output
    assert_empty output
    assert_empty @rollbar.requests
  end

  def test_without_a_token_it_only_notes_that_it_skipped
    output, status = report({ report_destination: "staging", secrets: "not json" }, "ROLLBAR_TOKEN" => nil)
    assert status.success?, output
    assert_includes output, "::notice::No Rollbar token configured; the setup failure is not reported to Rollbar."
    assert_empty @rollbar.requests

    _output, status = report({ report_destination: "staging", secrets: "not json" }, "ROLLBAR_TOKEN" => "from-env")
    assert status.success?
    assert_equal "from-env", @rollbar.requests.first[:token]
  end

  def test_a_rollbar_error_or_an_unreachable_rollbar_is_swallowed
    @rollbar.stop
    @rollbar = FakeRollbar.new(status: 500)
    output, status = report(report_destination: "staging", secrets: JSON.generate("ROLLBAR_TOKEN" => TOKEN))
    assert status.success?, output
    assert_includes output, "::warning::Rollbar answered HTTP 500 to the deploy report"
    assert_includes output, "::warning::Rollbar answered HTTP 500 to the item report"

    output, status = report({ report_destination: "staging", secrets: JSON.generate("ROLLBAR_TOKEN" => TOKEN) },
                            "CI_DEPLOY_ROLLBAR_ENDPOINT" => "http://127.0.0.1:9")
    assert status.success?, output
    assert_includes output, "::warning::Could not report the deploy to Rollbar"
    refute_includes output, TOKEN
  end
end
