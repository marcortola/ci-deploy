# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"

# Structural rules every composite action in this repository keeps.
class ActionsTest < Minitest::Test
  ACTIONS = Dir.glob(File.join(ROOT, "*/action.yml")).sort.to_h { |path| [File.basename(File.dirname(path)), YAML.safe_load_file(path)] }
  PINNED = /\A[\w.-]+\/[\w.\/-]+@[0-9a-f]{40}\z/

  def steps(name) = ACTIONS.fetch(name).dig("runs", "steps")
  def step(name, id_or_name) = steps(name).find { |s| s["id"] == id_or_name || s["name"] == id_or_name }

  def test_the_expected_actions_exist_and_are_composite
    assert_equal %w[dependabot-merge deploy inventory-publish operations revision-check setup tofu-check], ACTIONS.keys
    ACTIONS.each { |name, action| assert_equal "composite", action.dig("runs", "using"), name }
  end

  def test_third_party_actions_are_pinned_to_a_full_sha_with_a_release_comment
    ACTIONS.each_key do |name|
      text = File.read(File.join(ROOT, name, "action.yml"))
      text.scan(/^\s*(?:-\s+)?uses:\s*(\S+)(.*)$/).each do |ref, rest|
        refute ref.start_with?("./"), "#{name} uses a path in the consumer's checkout: #{ref}"
        assert_match PINNED, ref, "#{name}: #{ref}"
        assert_match(/\A\s*#\s*v?\d/, rest, "#{name}: #{ref} has no release comment")
      end
    end
  end

  def test_no_expression_is_interpolated_into_a_script
    ACTIONS.each do |name, action|
      action.dig("runs", "steps").each do |s|
        next unless s["run"]

        refute_includes s["run"], "${{", "#{name}/#{s['name'] || s['id']} interpolates an expression into its script; pass it through env"
      end
    end
  end

  def test_scripts_come_from_this_revision_never_from_the_consumers_checkout
    ACTIONS.each do |name, action|
      action.dig("runs", "steps").each do |s|
        next unless s["run"]

        s["run"].scan(%r{"\$GITHUB_ACTION_PATH/\.\./([^"]+)"}).flatten.each do |path|
          assert File.file?(File.join(ROOT, path)), "#{name} runs #{path}, which does not exist"
        end
        assert_match(/\$GITHUB_ACTION_PATH|\A\s*(cd|ruby) /, s["run"], "#{name}/#{s['name']} runs something outside this revision")
      end
    end
  end

  def test_every_referenced_input_is_declared
    ACTIONS.each do |name, action|
      declared = (action["inputs"] || {}).keys
      File.read(File.join(ROOT, name, "action.yml")).scan(/inputs\.([a-z0-9-]+)/).flatten.uniq.each do |input|
        assert_includes declared, input, "#{name} references undeclared input #{input}"
      end
    end
  end

  def test_deploy_cleanup_and_reporting_run_after_a_failure_and_the_result_is_re_raised_last
    deploy = step("deploy", "deploy")
    assert_equal true, deploy["continue-on-error"]
    names = steps("deploy").map { |s| s["name"] }
    index = names.index(deploy["name"])
    after = steps("deploy").drop(index + 1)
    assert_equal ["Clean up after the deploy", "Report the deploy outcome", "Re-raise the deploy result"], after.map { |s| s["name"] }
    after.each { |s| assert s["if"].to_s.start_with?("always()"), "#{s['name']} must run after a failure" }
    assert_includes after.last["run"], " finish"
    assert_equal "${{ steps.deploy.outputs.deploy-result }}", after.last.dig("env", "CI_DEPLOY_IN_RESULT")
  end

  # GitHub skips the deploy action (and its reporting) when setup fails, so setup reports a
  # failure itself, last, only after a failed step and only when told what it deploys.
  def test_setup_reports_its_own_failure_last_and_only_when_configured
    report = steps("setup").last
    assert_equal "Report a setup failure", report["name"]
    assert_equal "failure() && (inputs.report-destination != '' || inputs.report-environment-name != '')", report["if"]
    assert_equal true, report["continue-on-error"]
    assert_equal 'ruby "$GITHUB_ACTION_PATH/../bin/ci-deploy" report-setup-failure', report["run"]
    assert_equal({ "CI_DEPLOY_IN_REPORT_DESTINATION" => "${{ inputs.report-destination }}",
                   "CI_DEPLOY_IN_REPORT_ENVIRONMENT_NAME" => "${{ inputs.report-environment-name }}",
                   "CI_DEPLOY_IN_ROLLBAR_TOKEN" => "${{ inputs.rollbar-token }}",
                   "CI_DEPLOY_IN_SECRETS" => "${{ inputs.secrets }}" }, report["env"])
    inputs = ACTIONS["setup"]["inputs"]
    %w[report-destination report-environment-name rollbar-token].each do |name|
      assert_equal "", inputs.dig(name, "default"), name
      refute inputs.dig(name, "required"), name
    end
    steps("setup")[0...-1].each { |s| refute s["if"].to_s.match?(/always\(\)|failure\(\)/), "#{s['name']} runs after a failure" }
  end

  # Composite actions do not enforce `required`, so the pin step fails when neither known-hosts
  # nor known-hosts-output is given. It runs on the locked Ruby, after the only steps that make no
  # SSH connection (checkout over HTTPS, the paths, Ruby setup, the inventory read over HTTPS) and
  # before the SSH agent, so nothing reaches a host unpinned.
  def test_setup_pins_the_host_keys_after_ruby_and_the_inventory_and_before_anything_can_reach_a_host
    inputs = ACTIONS.dig("setup", "inputs")
    %w[known-hosts known-hosts-output].each do |name|
      refute inputs.dig(name, "required"), name
      assert_equal "", inputs.dig(name, "default"), name
    end
    names = steps("setup").map { |s| s["name"] }
    index = names.index("Pin the SSH host keys")
    assert_equal ["Check out the repository", "Point the job at this revision's tooling", "Set up Ruby and the locked Kamal bundle",
                  "Resolve the inventory inputs", "Assume the inventory reader role", "Fetch the inventory"], names.first(index)
    assert_equal "Load the SSH key", names[index + 1]
    pin = steps("setup")[index]
    assert_equal 'ruby "$CI_DEPLOY_HOME/bin/ci-deploy" known-hosts', pin["run"]
    assert_equal "${{ inputs.known-hosts }}", pin.dig("env", "CI_DEPLOY_IN_KNOWN_HOSTS")
    assert_equal "${{ inputs.known-hosts-output }}", pin.dig("env", "CI_DEPLOY_IN_KNOWN_HOSTS_OUTPUT")
    assert_equal "${{ steps.fetch.outputs.path }}", pin.dig("env", "CI_DEPLOY_IN_INVENTORY")
    assert_nil pin["if"]
  end

  # The reader role's session reaches the fetch step's own environment and nothing else: the
  # credentials action outputs it instead of exporting it, and no other step reads those outputs.
  # The step resolving the inputs runs unconditionally and decides whether anything is read.
  def test_setup_gives_the_inventory_credentials_to_the_fetch_step_only
    resolve = step("setup", "inventory")
    assert_nil resolve["if"]
    assert_equal 'ruby "$CI_DEPLOY_HOME/bin/ci-deploy" inventory-inputs', resolve["run"]
    %w[INVENTORY_ROLE_ARN INVENTORY_BUCKET INVENTORY_KEY VARS OUTPUTS_MAP KNOWN_HOSTS_OUTPUT].each do |name|
      assert resolve["env"].key?("CI_DEPLOY_IN_#{name}"), name
    end

    aws = step("setup", "aws")
    assert_equal "steps.inventory.outputs.read == 'true'", aws["if"]
    assert aws["uses"].start_with?("aws-actions/configure-aws-credentials@")
    assert_equal({ "role-to-assume" => "${{ steps.inventory.outputs.role-arn }}", "aws-region" => "${{ inputs.aws-region }}",
                   "output-credentials" => true, "output-env-credentials" => false, "translate-env-variables" => false },
                 aws["with"])

    fetch = step("setup", "fetch")
    assert_equal "steps.inventory.outputs.read == 'true'", fetch["if"]
    assert_equal({ "AWS_ACCESS_KEY_ID" => "${{ steps.aws.outputs.aws-access-key-id }}",
                   "AWS_SECRET_ACCESS_KEY" => "${{ steps.aws.outputs.aws-secret-access-key }}",
                   "AWS_SESSION_TOKEN" => "${{ steps.aws.outputs.aws-session-token }}" },
                 fetch["env"].select { |name, _| name.start_with?("AWS_") && name != "AWS_REGION" })
    others = steps("setup").reject { |s| s.equal?(fetch) }
    others.each { |s| refute_includes s.to_yaml, "steps.aws.outputs", "#{s['name']} reads the inventory credentials" }
    assert_equal "eu-central-1", ACTIONS.dig("setup", "inputs", "aws-region", "default")
  end

  # No action takes AWS keys: the reader assumes a role through OIDC, and inventory-publish uses
  # whatever credentials the caller's job already holds.
  def test_no_action_takes_an_access_key
    ACTIONS.each do |name, action|
      (action["inputs"] || {}).each_key { |input| refute_match(/access-key|secret-key|session-token/, input, "#{name} takes #{input}") }
    end
  end

  # inventory-publish runs in the caller's apply job with its credentials: nothing third-party
  # runs beside them.
  def test_inventory_publish_is_shell_steps_only
    steps("inventory-publish").each do |s|
      assert_nil s["uses"], s["name"]
      assert_equal "bash", s["shell"], s["name"]
    end
  end

  # Every SSH path checks host keys strictly; the trust-on-first-use option must not come back.
  def test_no_ssh_path_accepts_a_new_host_key
    output, status = Open3.capture2e("git", "-C", ROOT, "grep", "-n", "-i", "-e", "accept[-]new")
    assert_equal 1, status.exitstatus, "git grep failed or found matches:\n#{output}"
  end

  def test_deploy_and_operations_check_they_run_the_setup_revision
    assert_equal "${{ github.action_path }}/..", step("deploy", "deploy").dig("env", "CI_DEPLOY_ACTION_HOME")
    ops = steps("operations").find { |s| s["run"] }
    assert_equal "${{ github.action_path }}/..", ops.dig("env", "CI_DEPLOY_ACTION_HOME")
  end

  def test_defaults_that_must_stay_safe
    deploy = ACTIONS["deploy"]["inputs"]
    assert_equal true, deploy.dig("rollback", "required")
    refute deploy["rollback"].key?("default"), "rollback must be chosen by every consumer"
    assert_equal "false", deploy.dig("skip-hooks", "default")
    assert_equal "enforce", deploy.dig("branch-policy", "default")
    assert_equal "", ACTIONS.dig("operations", "inputs", "container-mode", "default")
  end

  def test_dependabot_covers_every_action_directory
    config = YAML.safe_load_file(File.join(ROOT, ".github/dependabot.yml"))
    directories = config["updates"].select { |u| u["package-ecosystem"] == "github-actions" }.flat_map { |u| u["directories"] || [u["directory"]] }
    ACTIONS.each_key { |name| assert_includes directories, "/#{name}", "Dependabot does not scan #{name}/action.yml" }
    assert_includes directories, "/"
    assert(config["updates"].any? { |u| u["package-ecosystem"] == "bundler" })

    docker = config["updates"].select { |u| u["package-ecosystem"] == "docker" }.flat_map { |u| u["directories"] || [u["directory"]] }
    dockerfiles.each_key { |dir| assert_includes docker, "/#{dir}", "Dependabot does not scan #{dir}/Dockerfile" }
  end

  def dockerfiles = Dir.glob("**/Dockerfile", base: ROOT).reject { |path| path.start_with?("vendor/") }.to_h { |path| [File.dirname(path), File.read(File.join(ROOT, path))] }

  # Images are pinned by digest, which Dependabot bumps in the Dockerfiles. The integration
  # accessory runs the app image's base from a Kamal file Dependabot does not read: it must name
  # the very same reference, so a bump of the Dockerfile fails here until the accessory follows.
  def test_integration_images_are_pinned_by_digest_and_the_accessory_follows_the_app_image
    froms = dockerfiles.transform_values { |text| text.scan(/^FROM\s+(\S+)/).flatten }
    froms.each { |dir, images| images.each { |image| assert_match(/\A[^@\s]+:[^@\s]+@sha256:\h{64}\z/, image, "#{dir}/Dockerfile") } }
    accessory = File.read(File.join(ROOT, "test/integration/apps/app-a/etc/kamal/deploy.yml"))[/^accessories:.*?^[ \t]+image:[ \t]*(\S+)/m, 1]
    assert_equal froms.fetch("test/integration/app").first, accessory
  end

  # An image the harness started by tag would escape both checks above: it runs only images it
  # builds from one of those Dockerfiles.
  def test_the_integration_harness_runs_only_images_it_builds_from_a_pinned_dockerfile
    script = File.read(File.join(ROOT, "test/integration/run.sh")).gsub("\\\n", " ")
    built = script.scan(/docker build\b[^\n]*?-t "([^"]+)" "\$IT\/([\w-]+)"/).to_h
    built.each_value { |dir| assert dockerfiles.key?("test/integration/#{dir}"), "run.sh builds test/integration/#{dir}, which has no Dockerfile" }
    started = script.scan(/^\s*docker run\b[^\n]*?\s(\S+)\s*>/).flatten.map { |image| image.delete('"') }
    refute_empty started
    started.each { |image| assert_includes built.keys, image, "run.sh runs #{image}, which it does not build" }
  end
end
