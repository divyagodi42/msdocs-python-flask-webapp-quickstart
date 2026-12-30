output "resource_group" {
  description = "Existing Azure resource group that contains the environment."
  value       = data.azurerm_resource_group.environment.name
}

output "registry" {
  description = "Empty for this source-hosted application, which has no container registry."
  value       = ""
}

output "web_app" {
  description = "Azure App Service web app name."
  value       = azurerm_linux_web_app.app.name
}
