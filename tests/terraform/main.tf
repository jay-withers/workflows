# The sample root module _self_ci.yml runs terraform.yml against. It uses only
# the built-in terraform provider, so init needs no registry download and the
# test needs no credentials or mocks.

terraform {
  required_version = ">= 1.9"
}

variable "name" {
  description = "A lowercase name, as a resource name would be."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,22}$", var.name))
    error_message = "name must be 2-23 lowercase letters, digits or hyphens, starting with a letter."
  }
}

resource "terraform_data" "sample" {
  input = upper(var.name)
}

output "upper_name" {
  description = "The name in upper case."
  value       = terraform_data.sample.input
}
