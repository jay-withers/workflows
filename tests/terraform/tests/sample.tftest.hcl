# Plan-only, so terraform.yml's test job proves `terraform test` runs without
# creating anything.

run "valid_name" {
  command = plan

  variables {
    name = "sample-app"
  }

  assert {
    condition     = output.upper_name == "SAMPLE-APP"
    error_message = "upper_name should be the name in upper case."
  }
}

run "rejects_invalid_name" {
  command = plan

  variables {
    name = "Not_Valid"
  }

  expect_failures = [var.name]
}
