resource "terraform_data" "network" {
  input = "192.0.2.0/24"
}

output "network_cidr" {
  value = terraform_data.network.output
}
