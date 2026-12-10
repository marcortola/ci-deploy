resource "terraform_data" "invalid" {
  input = var.undeclared
}
