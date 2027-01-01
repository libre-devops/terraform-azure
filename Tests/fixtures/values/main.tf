# A stack that needs a value and has no default for it, which CI hands it in a variable file:
# a plan that was not given the file fails.
terraform {
  required_version = ">= 1.5.0"
}

variable "note" {
  description = "What the plan is to say, which only the variable file gives."
  type        = string
}

resource "terraform_data" "this" {
  input = var.note
}
