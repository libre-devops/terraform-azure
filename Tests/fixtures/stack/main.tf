# A stack that needs no cloud, which CI runs the main action on.
terraform {
  required_version = ">= 1.5.0"
}

resource "terraform_data" "this" {
  input = "planned without Azure"
}
