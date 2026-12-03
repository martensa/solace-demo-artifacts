# All values come from TF_VAR_* (scripts/lib.sh `tf`); no defaults.

variable "solace_1_url" {
  description = "SEMP URL of solace-1 (event-mesh tfvars solace_1_url)."
  type        = string
  nullable    = false
  validation {
    condition     = length(var.solace_1_url) > 0
    error_message = "solace_1_url must not be empty."
  }
}

variable "solace_1_username" {
  description = "SEMP admin user of solace-1 (event-mesh tfvars)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = length(var.solace_1_username) > 0
    error_message = "solace_1_username must not be empty."
  }
}

variable "solace_1_password" {
  description = "SEMP admin password of solace-1 (event-mesh tfvars)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = length(var.solace_1_password) > 0
    error_message = "solace_1_password must not be empty."
  }
}

variable "ssk_smoke_password" {
  description = "Password of the Solace client username ssk-smoke (SSK_SMOKE_PASSWORD in .env, 48 hex)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = can(regex("^[0-9a-f]{48}$", var.ssk_smoke_password))
    error_message = "ssk_smoke_password must be 48 lowercase hex characters."
  }
}
