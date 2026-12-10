# frozen_string_literal: true

require_relative "../test_helper"

# The shared scripts behind the dependabot-merge and setup actions, with a recording stub for gh.
class DependabotMergeTest < Minitest::Test
  SCRIPT = File.join(ROOT, "lib/sh/dependabot-merge.sh")

  def setup
    @stubs = TestSupport::Stubs.new(tmpdir)
    @stubs.add("gh", 'if [ "$1" = api ]; then echo "${ALERTS:-1}"; fi')
  end

  def merge(deps, env = {})
    base = { "PATH" => @stubs.path, "DEPS" => JSON.generate(deps), "GH_REPO" => "example/app", "PR_URL" => "https://github.example/pr/1",
             "HEAD_SHA" => "abc", "DEFAULT_BRANCH" => "main" }
    Open3.capture2e(clean_env(base.merge(env)), "bash", SCRIPT, **spawn_options)
  end

  def dep(prev, new, name = "example/lib") = { "dependencyName" => name, "prevVersion" => prev, "newVersion" => new }

  def test_caret_range_update_with_an_open_alert_is_merged_and_deploy_dispatched
    output, status = merge([dep("v1.2.3", "1.4.0")], "DEPLOY_WORKFLOW" => "deploy.yml")
    assert status.success?, output
    calls = @stubs.calls_to("gh")
    assert_equal ["api", "-X", "GET", "repos/example/app/dependabot/alerts", "-f", "state=open", "-f", "package=example/lib", "--jq", "length"], calls[0]
    assert_equal ["pr", "merge", "https://github.example/pr/1", "--squash", "--match-head-commit", "abc"], calls[1]
    assert_equal ["workflow", "run", "deploy.yml", "--ref", "main"], calls[2]
  end

  def test_without_a_deploy_workflow_nothing_is_dispatched
    merge([dep("0.3.1", "0.3.9")])
    assert_equal %w[api pr], @stubs.calls_to("gh").map(&:first)
  end

  def test_held_for_review
    {
      "major bump" => [[dep("1.9.0", "2.0.0")], {}],
      "0.x minor bump" => [[dep("0.3.1", "0.4.0")], {}],
      "0.0.x" => [[dep("0.0.1", "0.0.2")], {}],
      "unparseable" => [[dep("main", "dev-main")], {}],
      "empty" => [[], {}],
      "one of several outside the range" => [[dep("1.0.0", "1.1.0"), dep("2.0.0", "3.0.0", "other")], {}],
      "grouped" => [[dep("1.0.0", "1.1.0")], { "DEPENDENCY_GROUP" => "weekly" }],
      "github actions" => [[dep("1.0.0", "1.1.0")], { "ECOSYSTEM" => "github_actions" }]
    }.each do |label, (deps, env)|
      output, status = merge(deps, env)
      assert status.success?, label
      assert_includes output, "Held for review", label
      refute(@stubs.calls_to("gh").any? { |call| call.first == "pr" }, label)
    end
  end

  def test_no_open_alert_is_held_for_review
    output, status = merge([dep("1.0.0", "1.0.1")], "ALERTS" => "0")
    assert status.success?
    assert_includes output, "no open Dependabot alert"
    refute(@stubs.calls_to("gh").any? { |call| call.first == "pr" })
  end
end

class SetupPathsTest < Minitest::Test
  SCRIPT = File.join(ROOT, "lib/sh/setup-paths.sh")

  def setup
    @gh = TestSupport::GithubFiles.new
    @workspace = File.join(tmpdir, "workspace")
    FileUtils.mkdir_p(File.join(@workspace, "services/api/etc/kamal"))
    File.write(File.join(@workspace, "services/api/etc/kamal/deploy-production.yml"), "service: example\n")
  end

  def teardown = @gh.cleanup

  def setup_paths(project, config)
    env = @gh.env.merge("GITHUB_ACTION_PATH" => File.join(ROOT, "setup"), "GITHUB_WORKSPACE" => @workspace,
                        "PROJECT_DIRECTORY" => project, "CONFIG" => config)
    Open3.capture2e(clean_env(env), "sh", SCRIPT, **spawn_options)
  end

  def test_records_this_revision_and_the_project
    output, status = setup_paths("services/api", "etc/kamal/deploy-production.yml")
    assert status.success?, output
    home = File.realpath(ROOT)
    project = File.realpath(File.join(@workspace, "services/api"))
    exported = @gh.exported
    assert_equal home, exported["CI_DEPLOY_HOME"]
    assert_equal "#{home}/lib/sh", exported["CI_DEPLOY_HOOKS_LIB"]
    assert_equal project, exported["CI_DEPLOY_PROJECT_DIR"]
    assert_equal "etc/kamal/deploy-production.yml", exported["CI_DEPLOY_CONFIG"]
    assert_equal "#{home}/Gemfile", exported["BUNDLE_GEMFILE"]
    assert exported["RUBYLIB"].start_with?("#{home}/lib")
    assert_equal "#{home}/bin\n", File.read(@gh.env["GITHUB_PATH"])
    assert_equal({ "home" => home, "project-directory" => project }, @gh.outputs)
  end

  def test_a_missing_project_or_configuration_fails
    output, status = setup_paths("services/missing", "etc/kamal/deploy.yml")
    refute status.success?
    assert_includes output, "project-directory 'services/missing' does not exist"
    output, status = setup_paths("services/api", "etc/kamal/deploy.yml")
    refute status.success?
    assert_includes output, "Kamal configuration 'etc/kamal/deploy.yml' not found"
  end

  def test_multiline_paths_are_refused
    _output, status = setup_paths("services/api\nINJECTED=1", "etc/kamal/deploy-production.yml")
    refute status.success?
    assert_empty @gh.exported
  end
end

# script/check-remote-pin, run from a copy inside a scratch repository.
class CheckRemotePinTest < Minitest::Test
  GIT_ENV = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t",
              "GIT_COMMITTER_EMAIL" => "t@example.com", "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1" }.freeze

  def setup
    @repo = File.join(tmpdir, "repo")
    write("script/check-remote-pin", File.read(File.join(ROOT, "script/check-remote-pin")))
    write("deploy/action.yml", "name: deploy\n")
    write("lib/ci_deploy/x.rb", "# v1\n")
    write("Gemfile.lock", "kamal (2.10.0)\n")
    git("init", "-q")
    @code = commit("action code")
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(File.join(@repo, path)))
    File.write(File.join(@repo, path), content)
  end

  def git(*args)
    output, status = Open3.capture2e(clean_env(GIT_ENV), "git", *args, chdir: @repo, **spawn_options)
    assert status.success?, output
    output
  end

  def commit(message)
    git("add", "-A")
    git("commit", "-q", "-m", message)
    git("rev-parse", "HEAD").strip
  end

  def pin_workflow(*shas)
    write(".github/workflows/remote-consumer.yml",
          shas.map { |sha| "      - uses: marcortola/ci-deploy/deploy@#{sha} # pin\n" }.join)
    commit("pin")
  end

  def check
    Open3.capture2e(clean_env(GIT_ENV), "sh", File.join(@repo, "script/check-remote-pin"), **spawn_options)
  end

  def test_a_pin_with_the_same_action_code_passes
    pin_workflow(@code)
    write("docs/notes.md", "docs only\n")
    commit("docs")
    output, status = check
    assert status.success?, output
    assert_includes output, "pins #{@code}"
  end

  def test_changed_action_code_after_the_pin_fails
    pin_workflow(@code)
    { "lib/ci_deploy/x.rb" => "# v2\n", "Gemfile.lock" => "kamal (2.10.1)\n", "deploy/action.yml" => "name: changed\n" }.each do |path, content|
      write(path, content)
      commit(path)
      output, status = check
      refute status.success?, path
      assert_includes output, "differs from the pinned #{@code}"
      assert_includes output, path
    end
  end

  # The compared paths are derived, never listed: every directory, at any depth, holding an
  # action.yml at HEAD or at the pin, so an action added or removed after the pin is caught too.
  def test_an_action_added_or_removed_after_the_pin_fails
    pin_workflow(@code)
    write("new-action/action.yml", "name: new\n")
    write("new-action/README.md", "docs\n")
    commit("new action")
    output, status = check
    refute status.success?, output
    assert_includes output, "new-action/action.yml"

    commit_pin_to_head
    write("new-action/run.sh", "echo changed\n")
    commit("change beside the new action")
    output, status = check
    refute status.success?, output
    assert_includes output, "new-action/run.sh"

    commit_pin_to_head
    FileUtils.rm_rf(File.join(@repo, "new-action"))
    commit("remove the action")
    output, status = check
    refute status.success?, output
    assert_includes output, "new-action/action.yml"
  end

  def test_a_nested_action_counts_and_a_directory_without_one_does_not
    pin_workflow(@code)
    write("docs/guide/action.md", "not an action\n")
    write("docs/guide/notes.md", "notes\n")
    commit("docs")
    output, status = check
    assert status.success?, output

    write("tools/lint/action.yaml", "name: nested\n")
    commit("nested action")
    output, status = check
    refute status.success?, output
    assert_includes output, "tools/lint/action.yaml"
  end

  # A root action's directory is the whole repository, pins included, so its action file counts.
  def test_a_root_action_counts
    pin_workflow(@code)
    write("action.yml", "name: root\n")
    commit("root action")
    output, status = check
    refute status.success?, output
    assert_includes output, "action.yml"

    commit_pin_to_head
    write("docs/notes.md", "docs only\n")
    commit("docs")
    output, status = check
    assert status.success?, output
  end

  def commit_pin_to_head =pin_workflow(git("rev-parse", "HEAD").strip)

  def test_several_pins_a_short_pin_or_an_unknown_commit_fail
    [[@code, "f" * 40], [@code[0, 7]], ["e" * 40]].each do |shas|
      pin_workflow(*shas)
      _output, status = check
      refute status.success?, shas.inspect
    end
  end

  def test_a_mixed_case_reference_is_read_too
    write(".github/workflows/remote-consumer.yml", "      - uses: MarcOrtola/CI-Deploy/deploy@#{'f' * 40}\n      - uses: marcortola/ci-deploy/setup@#{@code}\n")
    commit("pins")
    output, status = check
    refute status.success?
    assert_includes output, "several revisions"
  end
end

# tofu-check's loop with a stub tofu: the real OpenTofu runs on the fixtures in the remote
# consumption workflow, where setup-opentofu installs it.
class TofuCheckTest < Minitest::Test
  SCRIPT = File.join(ROOT, "lib/sh/tofu-check.sh")

  def setup
    @gh = TestSupport::GithubFiles.new
    @stubs = TestSupport::Stubs.new(tmpdir)
    @stubs.add("sleep")
    @code = File.join(tmpdir, "code")
    %w[app network modules/shared].each { |dir| FileUtils.mkdir_p(File.join(@code, "infra", dir)) }
    %w[app network].each { |dir| File.write(File.join(@code, "infra", dir, "backend.tf"), "") }
    FileUtils.mkdir_p(File.join(@code, "infra/app/tests"))
    FileUtils.mkdir_p(File.join(@code, "infra/app/.terraform/modules/vendored"))
    File.write(File.join(@code, "infra/app/.terraform/modules/vendored/backend.tf"), "")
  end

  def teardown = @gh.cleanup

  # FAIL names "subcommand root" pairs that fail, for example "validate infra/network"; FMT is
  # what `fmt -check` prints (it then exits 3).
  def stub_tofu
    @stubs.add("tofu", <<~'SH')
      case "$1" in
        fmt) [ -z "$FMT" ] && exit 0; printf '%s\n' "$FMT"; exit 3 ;;
        -chdir=*) root=${1#-chdir=}; sub=$2 ;;
      esac
      echo " $FAIL " | grep -q " $sub $root " && exit 1
      exit 0
    SH
  end

  def check(env = {})
    stub_tofu
    base = @gh.env.merge("PATH" => @stubs.path, "TOFU_CHECK_PATH" => "infra", "FMT" => "", "FAIL" => "",
                         "TF_PLUGIN_CACHE_DIR" => File.join(tmpdir, "plugins"))
    Open3.capture2e(clean_env(base.merge(env)), "bash", SCRIPT, chdir: @code, **spawn_options)
  end

  def tofu_calls = @stubs.calls_to("tofu").map { |call| call.first(2).join(" ") }

  def test_discovers_the_roots_by_backend_and_checks_each_without_a_backend
    output, status = check
    assert status.success?, output
    assert_equal ["fmt -check", "-chdir=infra/app init", "-chdir=infra/app validate", "-chdir=infra/app test",
                  "-chdir=infra/network init", "-chdir=infra/network validate"], tofu_calls
    init = @stubs.calls_to("tofu").find { |call| call[1] == "init" }
    assert_includes init, "-backend=false"
    assert_includes init, "-lockfile=readonly"
    assert_includes @stubs.calls_to("tofu").first, "-recursive"
    assert File.directory?(File.join(tmpdir, "plugins"))
    assert_equal "", @gh.outputs["failed"]
  end

  def test_roots_input_overrides_discovery
    output, status = check("TOFU_CHECK_ROOTS" => "network\n")
    assert status.success?, output
    assert_equal ["fmt -check", "-chdir=infra/network init", "-chdir=infra/network validate"], tofu_calls
  end

  def test_reports_every_unformatted_file_and_failed_root_then_fails
    output, status = check("FMT" => "infra/app/main.tf\ninfra/network/variables.tf", "FAIL" => "validate infra/app test infra/app")
    refute status.success?
    assert_includes output, "::error file=infra/app/main.tf::"
    assert_includes output, "::error::infra/app: tofu validate failed"
    assert_includes tofu_calls, "-chdir=infra/network validate"
    assert_equal "infra/app/main.tf\ninfra/network/variables.tf\ninfra/app", @gh.outputs["failed"]
  end

  def test_init_is_retried_three_times
    output, status = check("FAIL" => "init infra/network")
    refute status.success?
    assert_equal 3, tofu_calls.count("-chdir=infra/network init")
    assert_equal [["20"], ["40"]], @stubs.calls_to("sleep")
    assert_includes output, "infra/network: tofu init failed three times"
  end

  def test_a_path_without_roots_fails
    output, status = check("TOFU_CHECK_PATH" => "infra/modules")
    refute status.success?
    assert_includes output, "no root under infra/modules"
  end
end

# inventory-publish with a stub tofu printing the shared fixture and a stub aws that keeps the
# uploaded file, so the published map is compared with the reader's fixture.
class InventoryPublishTest < Minitest::Test
  SCRIPT = File.join(ROOT, "lib/sh/inventory-publish.sh")
  FIXTURES = File.join(ROOT, "test/fixtures/inventory")
  SENSITIVE = "fixture-sensitive-value-never-published"

  def setup
    @stubs = TestSupport::Stubs.new(tmpdir)
    @temp = File.join(tmpdir, "runner-temp")
    @uploaded = File.join(tmpdir, "uploaded.json")
    FileUtils.mkdir_p([@temp, File.join(tmpdir, "infra/app")])
    @stubs.add("aws", %(cp "$3" "#{@uploaded}"))
  end

  def publish(outputs = File.read(File.join(FIXTURES, "tofu-output.json")), binary: "tofu", env: {})
    File.write(File.join(tmpdir, "outputs.json"), outputs)
    @stubs.add(binary, %(cat "#{File.join(tmpdir, 'outputs.json')}"))
    base = { "PATH" => @stubs.path, "RUNNER_TEMP" => @temp, "INVENTORY_ROOT" => "infra/app", "INVENTORY_BUCKET" => "example-inventory",
             "INVENTORY_KEY" => "inventory/production.json" }
    Open3.capture2e(clean_env(base.merge(env)), "bash", SCRIPT, chdir: tmpdir, **spawn_options)
  end

  # setup-opentofu's default wrapper: `tofu` runs tofu-bin, prints its stdout and sets it as the
  # step output `stdout`, which a debug re-run logs.
  def test_runs_the_unwrapped_binary_so_no_output_reaches_the_step_outputs
    github_output = File.join(tmpdir, "github-output")
    File.write(github_output, "")
    @stubs.add("tofu", <<~'SH')
      out=$(tofu-bin "$@")
      printf 'stdout<<EOF\n%s\nEOF\n' "$out" >> "$GITHUB_OUTPUT"
      printf '%s\n' "$out"
    SH
    output, status = publish(binary: "tofu-bin", env: { "GITHUB_OUTPUT" => github_output })
    assert status.success?, output
    assert_equal JSON.parse(File.read(File.join(FIXTURES, "inventory.json"))), JSON.parse(File.read(@uploaded))
    refute_includes File.read(github_output), SENSITIVE
    refute_includes output, SENSITIVE
    assert_empty @stubs.calls_to("tofu")
    assert_equal 1, @stubs.calls_to("tofu-bin").size
  end

  def test_a_root_without_non_sensitive_outputs_publishes_nothing
    ["{}", %({"database_password": {"sensitive": true, "type": "string", "value": "#{SENSITIVE}"}})].each do |outputs|
      output, status = publish(outputs)
      refute status.success?
      assert_includes output, "infra/app has no non-sensitive output"
      refute_includes output, SENSITIVE
    end
    assert_empty @stubs.calls_to("aws")
  end

  def test_publishes_the_non_sensitive_outputs_as_the_readers_fixture
    output, status = publish
    assert status.success?, output
    assert_equal JSON.parse(File.read(File.join(FIXTURES, "inventory.json"))), JSON.parse(File.read(@uploaded))
    assert_equal [["output", "-json", "-no-color"]], @stubs.calls_to("tofu").map { |call| call.drop(1) }
    upload = @stubs.calls_to("aws").first
    assert_equal ["s3", "cp"], upload.first(2)
    assert_equal "s3://example-inventory/inventory/production.json", upload[3]
    assert upload[2].start_with?("#{@temp}/"), "the map is written under RUNNER_TEMP"
    assert_empty Dir.children(@temp), "the work directory is removed"
    refute_includes output, SENSITIVE
    refute_includes File.read(@uploaded), "database_password"
  end

  def test_a_malformed_known_hosts_output_refuses_naming_the_line
    outputs = JSON.parse(File.read(File.join(FIXTURES, "tofu-output.json")))
    outputs["known_hosts"]["value"] << "SHA256:0123456789abcdef"
    output, status = publish(JSON.generate(outputs))
    refute status.success?
    assert_includes output, "known_hosts line 3"
    assert_empty @stubs.calls_to("aws")
    refute_includes output, "SHA256:0123456789abcdef"
    refute_includes output, SENSITIVE
  end

  def test_a_known_hosts_output_of_another_type_refuses
    outputs = JSON.parse(File.read(File.join(FIXTURES, "tofu-output.json")))
    outputs["web_known_hosts"] = { "sensitive" => false, "type" => "number", "value" => 1 }
    output, status = publish(JSON.generate(outputs))
    refute status.success?
    assert_includes output, "web_known_hosts: neither a string nor a list of strings"
    assert_empty @stubs.calls_to("aws")
  end

  def test_unreadable_outputs_publish_nothing_and_print_nothing_of_them
    output, status = publish(%({"database_password": {"sensitive": true, "value": "#{SENSITIVE}"}))
    refute status.success?
    assert_includes output, "nothing was published"
    refute_includes output, SENSITIVE
    assert_empty @stubs.calls_to("aws")
  end
end
