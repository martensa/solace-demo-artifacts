# =============================================================
# ssk-deployment Terraform root -- SSK objects in VPN default on
# solace-1. Own local state; event-mesh-deployment/terraform is
# never extended (owner decision 1). Credentials only as TF_VAR_*
# from the event-mesh tfvars, set at runtime by the `tf` wrapper in
# scripts/lib.sh -- never a tfvars file here.
# =============================================================

terraform {
  required_version = ">= 1.5"
  required_providers {
    solacebroker = {
      source  = "registry.terraform.io/solaceproducts/solacebroker"
      version = "= 1.3.0"
    }
  }
}

provider "solacebroker" {
  alias    = "solace_1"
  url      = var.solace_1_url
  username = var.solace_1_username
  password = var.solace_1_password
}
