# frozen_string_literal: true

require_relative "../test_helper"

# The reader side of the inventory: test/fixtures/inventory/inventory.json is the map
# inventory-publish produces from tofu-output.json (InventoryPublishTest checks that side).
class InventoryTest < Minitest::Test
  FIXTURE = File.join(ROOT, "test/fixtures/inventory/inventory.json")
  LOCATION = "s3://example-inventory/inventory/production.json"
  Error = CiDeploy::Inventory::Error

  def map(text) = CiDeploy::Inventory.parse_map(text)
  def inventory(outputs = JSON.parse(File.read(FIXTURE))) = CiDeploy::Inventory.new(outputs, location: LOCATION)

  def test_parse_map_accepts_plain_first_and_optional_entries_and_comments
    entries = map("# hosts\nWEB_SERVER_IPS=web_server_ips\nDB_IP = db_private_ips[0]  # first only\n\nWORKER_SERVER_IPS=worker_server_ips?\n")
    assert_equal [["WEB_SERVER_IPS", "web_server_ips", false, false], ["DB_IP", "db_private_ips", true, false],
                  ["WORKER_SERVER_IPS", "worker_server_ips", false, true]], entries.map(&:to_a)
  end

  def test_parse_map_rejects_malformed_lines_and_duplicates
    assert_raises(Error) { map("WEB_SERVER_IPS") }
    assert_raises(Error) { map("WEB=$(id)") }
    assert_raises(Error) { map("A=x\nA=y") }
  end

  def test_resolves_the_published_fixture_with_both_suffixes
    values = inventory.resolve(map("WEB=web_server_ips\nFIRST=web_server_ips[0]\nDB=database_server_ips[0]\nDBS=database_server_ips\nPORT=database_port\nWORKERS=worker_server_ips?\nCACHE=cache_ips?"))
    assert_equal({ "WEB" => "192.0.2.10,192.0.2.11", "FIRST" => "192.0.2.10", "DB" => "192.0.2.30", "DBS" => "192.0.2.30", "PORT" => "5432", "WORKERS" => "", "CACHE" => "" }, values)
  end

  def test_a_missing_or_empty_output_is_an_error_naming_it_and_the_object
    { "WEB=web_ips" => "web_ips", "WORKERS=worker_server_ips" => "worker_server_ips" }.each do |line, output|
      error = assert_raises(Error) { inventory.resolve(map(line)) }
      assert_includes error.message, "'#{output}'"
      assert_includes error.message, LOCATION
    end
  end

  def test_elements_with_separators_or_nested_values_are_refused
    assert_raises(Error) { inventory("web" => ["192.0.2.10 192.0.2.11"]).resolve(map("WEB=web")) }
    assert_raises(Error) { inventory("web" => [{ "ip" => "192.0.2.10" }]).resolve(map("WEB=web")) }
    assert_raises(Error) { inventory("web" => "192.0.2.10").resolve(map("WEB=web[0]")) }
  end

  def test_known_hosts_from_a_list_or_a_string_output
    assert_equal 2, CiDeploy::KnownHosts.parse(inventory.known_hosts("known_hosts")).size
    assert_equal "a\nb", inventory("hosts" => "a\nb").known_hosts("hosts")
    assert_match(/missing or empty .*\(sensitive outputs are not published\)/, assert_raises(Error) { inventory.known_hosts("ssh_known_hosts") }.message)
    assert_match(/neither a string nor a list/, assert_raises(Error) { inventory("hosts" => [1]).known_hosts("hosts") }.message)
  end

  def test_settings_take_explicit_inputs_over_vars_and_name_every_missing_variable
    vars = { "INVENTORY_ROLE_ARN" => "arn:aws:iam::123456789012:role/example-reader", "INVENTORY_BUCKET" => "example-inventory",
             "INVENTORY_KEY" => "inventory/production.json" }
    assert_equal({ "role-arn" => vars["INVENTORY_ROLE_ARN"], "bucket" => "example-inventory", "key" => "inventory/staging.json" },
                 CiDeploy::Inventory.settings(inputs: { "key" => "inventory/staging.json" }, vars: vars))
    error = assert_raises(Error) { CiDeploy::Inventory.settings(inputs: { "bucket" => "example-inventory" }, vars: {}) }
    assert_includes error.message, "INVENTORY_ROLE_ARN, INVENTORY_KEY are not set"
  end

  def test_fetch_reads_the_object_with_the_aws_cli_and_loads_it
    path = File.join(tmpdir, "inventory.json")
    FileUtils.cp(FIXTURE, path)
    runner = TestSupport::FakeRunner.new
    loaded = CiDeploy::Inventory.fetch(runner: runner, bucket: "example-inventory", key: "inventory/production.json", path: path)
    assert_equal ["aws", "s3api", "get-object", "--bucket", "example-inventory", "--key", "inventory/production.json", path], runner.calls.first
    assert_equal 5, loaded.size
    assert_equal LOCATION, loaded.location
  end

  def test_fetch_failures_name_the_cause
    {
      { status: 254, output: "An error occurred (AccessDenied) when calling the GetObject operation: Access Denied" } => "was denied",
      { status: 254, output: "An error occurred (NoSuchKey) when calling the GetObject operation" } => "does not exist",
      { status: 254, output: "An error occurred (NoSuchBucket) when calling the GetObject operation" } => "bucket example-inventory does not exist",
      { status: 127 } => "aws CLI is not on PATH",
      { status: 1, output: "Unable to locate credentials" } => "exited with status 1"
    }.each do |response, message|
      runner = TestSupport::FakeRunner.new.on(%w[aws], response)
      error = assert_raises(Error) { CiDeploy::Inventory.fetch(runner: runner, bucket: "example-inventory", key: "inventory/production.json", path: File.join(tmpdir, "x")) }
      assert_includes error.message, message
    end
  end

  def test_load_refuses_what_is_not_an_object_of_outputs
    path = File.join(tmpdir, "inventory.json")
    File.write(path, "[]")
    assert_match(/not a JSON object/, assert_raises(Error) { CiDeploy::Inventory.load(path) }.message)
    File.write(path, "{")
    assert_match(/not JSON/, assert_raises(Error) { CiDeploy::Inventory.load(path) }.message)
    assert_match(/was not read/, assert_raises(Error) { CiDeploy::Inventory.load(File.join(tmpdir, "absent.json")) }.message)
  end
end
