data "azurerm_resource_group" "environment" {
  name = var.resource_group_name
}

locals {
  name_suffix = trimprefix(var.resource_group_name, "rg-")
}

resource "azurerm_service_plan" "app" {
  name                   = "asp-${local.name_suffix}"
  resource_group_name    = data.azurerm_resource_group.environment.name
  location               = var.region
  os_type                = "Linux"
  sku_name               = "P0v3"
  worker_count           = 1
  zone_balancing_enabled = false
  tags                   = var.tags
}

resource "azurerm_linux_web_app" "app" {
  name                                           = "app-${local.name_suffix}"
  resource_group_name                            = data.azurerm_resource_group.environment.name
  location                                       = var.region
  service_plan_id                                = azurerm_service_plan.app.id
  public_network_access_enabled                  = true
  https_only                                     = true
  end_to_end_tls_encryption_enabled              = true
  ftp_publish_basic_authentication_enabled       = false
  webdeploy_publish_basic_authentication_enabled = false
  client_affinity_enabled                        = false
  tags                                           = var.tags

  identity {
    type = "SystemAssigned"
  }

  site_config {
    always_on                         = true
    app_command_line                  = "gunicorn --bind 0.0.0.0:8000 app:app"
    ftps_state                        = "Disabled"
    health_check_path                 = "/"
    health_check_eviction_time_in_min = 5
    http2_enabled                     = true
    minimum_tls_version               = "1.3"
    scm_minimum_tls_version           = "1.3"
    remote_debugging_enabled          = false
    ip_restriction_default_action     = "Allow"
    scm_ip_restriction_default_action = "Deny"

    auto_heal_setting {
      action {
        action_type                    = "Recycle"
        minimum_process_execution_time = "00:05:00"
      }

      trigger {
        status_code {
          count             = 10
          interval          = "00:05:00"
          status_code_range = "500-599"
        }
      }
    }

    application_stack {
      python_version = "3.13"
    }
  }

  lifecycle {
    ignore_changes = [
      site_config[0].application_stack[0].docker_image_name,
      site_config[0].application_stack[0].docker_registry_url,
    ]
  }
}

resource "azurerm_log_analytics_workspace" "monitor" {
  name                                    = "law-${local.name_suffix}"
  resource_group_name                     = data.azurerm_resource_group.environment.name
  location                                = var.region
  sku                                     = "PerGB2018"
  retention_in_days                       = 31
  daily_quota_gb                          = 0.03
  allow_resource_only_permissions         = false
  immediate_data_purge_on_30_days_enabled = false
  internet_ingestion_access_type          = "Disabled"
  internet_query_access_type              = "Disabled"
  local_authentication_enabled            = false
  tags                                    = var.tags

  lifecycle {
    # The pipeline's data-store type list does not cover workspace deletion.
    prevent_destroy = true
  }
}

resource "azurerm_application_insights" "monitor" {
  name                         = "appi-${local.name_suffix}"
  resource_group_name          = data.azurerm_resource_group.environment.name
  location                     = var.region
  application_type             = "web"
  workspace_id                 = azurerm_log_analytics_workspace.monitor.id
  retention_in_days            = 30
  ip_masking_enabled           = true
  internet_ingestion_enabled   = false
  internet_query_enabled       = false
  local_authentication_enabled = false
  tags                         = var.tags
}

resource "azurerm_monitor_diagnostic_setting" "app" {
  name                           = "diag-${local.name_suffix}"
  target_resource_id             = azurerm_linux_web_app.app.id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.monitor.id
  log_analytics_destination_type = "Dedicated"

  # Use the platform's data channel, not Flask stdout/stderr or request bodies.
  enabled_log {
    category = "AppServicePlatformLogs"
  }

  enabled_log {
    category = "AppServiceHTTPLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}

resource "azurerm_consumption_budget_resource_group" "environment" {
  name              = "budget-${local.name_suffix}"
  resource_group_id = data.azurerm_resource_group.environment.id
  amount            = var.monthly_budget_usd
  time_grain        = "Monthly"

  time_period {
    start_date = "${formatdate("YYYY-MM", plantimestamp())}-01T00:00:00Z"
  }

  notification {
    enabled        = true
    operator       = "GreaterThanOrEqualTo"
    threshold      = 100
    threshold_type = "Actual"
    contact_emails = var.budget_contact_emails
    contact_groups = var.budget_contact_groups
  }

  lifecycle {
    ignore_changes = [time_period[0].start_date]

    precondition {
      condition     = length(var.budget_contact_emails) + length(var.budget_contact_groups) > 0
      error_message = "Set an approved budget contact email or existing action group ID in environments/dev.tfvars before deployment."
    }
  }
}
