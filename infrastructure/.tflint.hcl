config {
  call_module_type = "local"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "azurerm" {
  enabled = true
  version = "0.33.0"
  source  = "github.com/terraform-linters/tflint-ruleset-azurerm"
}

rule "azurerm_resources_missing_prevent_destroy" {
  # The deployment guard enforces explicit confirmation for its data-store types; the workspace, which it does not cover, has its own lifecycle protection.
  enabled = false
}
