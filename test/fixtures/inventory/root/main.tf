# A root of outputs only, applied with the local backend by the remote-consumption workflow's
# inventory-publish-wrapped job: real OpenTofu, behind setup-opentofu's default wrapper, must
# publish exactly the reader's fixture (../inventory.json), the sensitive output dropped.

output "database_password" {
  value     = "fixture-sensitive-value-never-published"
  sensitive = true
}

output "database_port" {
  value = 5432
}

output "database_server_ips" {
  value = ["192.0.2.30"]
}

output "known_hosts" {
  value = [
    "192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ",
    "192.0.2.11 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlRvqIG+gCKJf6b+U+ZEwfLVDuHsL5unsVEwzASTKlJ",
  ]
}

output "web_server_ips" {
  value = ["192.0.2.10", "192.0.2.11"]
}

output "worker_server_ips" {
  value = []
}
