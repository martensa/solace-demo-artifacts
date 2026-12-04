# =============================================================
# ssk-deployment Terraform root -- the Solace side of SSK on
# solace-2: Message VPN ssk, its two queues and the Kafka bridge
# (sender to-ssk, receiver from-ssk) to the broker ssk.
# start.sh applies it with a local state in this directory.
# stop.sh never runs terraform destroy: it deletes VPN ssk
# bottom-up through SEMP, checks that it is gone, then removes the
# state files. SEMP URL and admin login only as TF_VAR_* from the
# event-mesh tfvars, set at runtime by the `tf` wrapper in
# scripts/lib.sh -- never a tfvars file here.
#
# The provider creates every object with a SEMP PUT that carries
# only the attributes set here. solace-2 runs SEMP 2.48: never set
# an attribute that is newer (for example the queue attribute
# respect_dmq_eligible_enabled, 2.49).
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
  alias    = "solace_2"
  url      = var.solace_2_url
  username = var.solace_2_username
  password = var.solace_2_password
}
