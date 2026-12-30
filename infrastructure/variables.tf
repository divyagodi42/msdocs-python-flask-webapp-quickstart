variable "resource_group_name" {
  description = "Name of the existing Azure resource group; its suffix supplies the shared resource name pattern."
  type        = string
  nullable    = false
}

variable "region" {
  description = "Programmatic Azure region name for the environment's resources."
  type        = string
  nullable    = false
}

variable "tags" {
  description = "Exact environment tags applied to resources whose Azure resource type supports tags."
  type        = map(string)
  nullable    = false
}

variable "monthly_budget_usd" {
  description = "Monthly resource-group budget amount; the subscription must bill in USD."
  type        = number
  nullable    = false

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "The monthly budget must be positive."
  }
}

variable "budget_contact_emails" {
  description = "Team-approved email addresses for the resource-group budget alert."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for email in var.budget_contact_emails : can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", email))
    ])
    error_message = "Each budget contact email must be a nonempty email address."
  }
}

variable "budget_contact_groups" {
  description = "Azure resource IDs of existing, team-approved action groups for the budget alert."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for id in var.budget_contact_groups : can(regex("^/subscriptions/[^/]+/resourcegroups/[^/]+/providers/microsoft[.]insights/actiongroups/[^/]+$", lower(id)))
    ])
    error_message = "Each budget contact group must be a full Azure Monitor action group resource ID."
  }
}
