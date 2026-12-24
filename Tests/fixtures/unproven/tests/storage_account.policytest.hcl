policytest {
  targets = ["storage_account.policy.hcl"]
}

resource "azurerm_storage_account" "https_only" {
  attrs = {
    https_traffic_only_enabled = true
  }
}
