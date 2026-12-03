# The name list (../names.yaml) is the single source of truth for
# every SSK object name on the brokers.
locals {
  n   = yamldecode(file("${path.module}/../names.yaml"))
  vpn = local.n.solace.vpn
  t   = local.n.solace.terraform
  sm  = local.n.solace.smoke

  # Guard: VPN default is shared and the provider creates with SEMP PUT
  # (create-or-replace), so a Terraform-owned name that equals a protected
  # event-mesh name would be adopted silently. Every resource carries a
  # precondition on names_ok (a failed precondition stops the apply).
  # start.sh additionally refuses to create an object that already exists
  # on the broker but is not in this state.
  prot      = local.n.solace.protected
  tf_names  = [for k, v in local.t : v if k != "kafka_sender_bootstrap"]
  bad_names = [for v in local.tf_names : v if contains(local.prot.names, v) || anytrue([for p in local.prot.prefixes : startswith(v, p)])]
  names_ok  = local.vpn == "default" && length(local.bad_names) == 0
  names_msg = "names.yaml solace.terraform names collide with protected event-mesh names (${join(", ", local.bad_names)}) or solace.vpn is not default."
}
