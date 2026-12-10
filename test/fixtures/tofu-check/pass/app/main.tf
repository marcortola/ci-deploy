variable "servers" {
  description = "Server addresses."
  type        = list(string)
  default     = ["192.0.2.10"]
}

resource "terraform_data" "servers" {
  input = var.servers
}

output "web_server_ips" {
  value = terraform_data.servers.output
}
