run "servers_are_published" {
  command = plan

  variables {
    servers = ["192.0.2.10", "192.0.2.11"]
  }

  assert {
    condition     = length(terraform_data.servers.input) == 2
    error_message = "The servers input is not passed through."
  }
}
