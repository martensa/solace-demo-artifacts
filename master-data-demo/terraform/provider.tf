# =============================================================
# master-data-demo Terraform root -- the Solace side of the demo on
# solace-2, inside VPN ssk of ssk-deployment (PubSub+ Standard allows 3
# VPNs, all in use): client and ACL profile mdd, the queues mdd.*, the
# replay log mdd and the Kafka sender mdd-to-ssk to the Nisshi broker
# ssk. No resource of this root is the VPN or one of SSK's objects.
# install.sh applies it with a local state in this directory.
# uninstall.sh deletes these objects by name through SEMP (never the
# VPN) and removes the state files. SEMP URL and admin login only as
# TF_VAR_* from the event-mesh tfvars, set at runtime by the `tf`
# wrapper in scripts/lib.sh -- never a tfvars file here.
#
# The client username mdd-app is not in this root: install.sh
# creates it through SEMP with the password of the Kubernetes Secret
# mdd-solace, so the state holds no secret.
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
