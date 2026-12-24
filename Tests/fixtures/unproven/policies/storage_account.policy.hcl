# tfpolicy test passes this folder. The policy action fails it, because no test breaks the policy.
policy {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 5.0.0, < 6.0.0"
    }
  }
}

resource_policy "azurerm_storage_account" "https_only" {
  enforcement_level = "advisory"

  enforce {
    condition     = attrs.https_traffic_only_enabled == true
    error_message = "Set https_traffic_only_enabled to true, so that the account refuses plain HTTP."
  }
}
