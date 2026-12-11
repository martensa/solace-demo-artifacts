# All values come from TF_VAR_* (the `tf` wrapper in scripts/lib.sh
# reads the event-mesh tfvars keys solace_2_url, solace_2_username and
# solace_2_password); no defaults.

variable "solace_2_url" {
  description = "SEMP URL of solace-2 (event-mesh tfvars solace_2_url)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = length(var.solace_2_url) > 0
    error_message = "solace_2_url must not be empty."
  }
}

variable "solace_2_username" {
  description = "SEMP admin user of solace-2 (event-mesh tfvars solace_2_username)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = length(var.solace_2_username) > 0
    error_message = "solace_2_username must not be empty."
  }
}

variable "solace_2_password" {
  description = "SEMP admin password of solace-2 (event-mesh tfvars solace_2_password)."
  type        = string
  sensitive   = true
  nullable    = false
  validation {
    condition     = length(var.solace_2_password) > 0
    error_message = "solace_2_password must not be empty."
  }
}
