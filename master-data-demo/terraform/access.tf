# Client profile and ACL profile mdd of the app in VPN ssk. The VPN's
# own `default` profiles stay untouched: a PUT from Terraform would reset
# every attribute it does not set.

# Guaranteed messages in and out, no queues of its own (they all come
# from this root), no transactions.
resource "solacebroker_msg_vpn_client_profile" "mdd" {
  provider                                 = solacebroker.solace_2
  msg_vpn_name                             = local.vpn
  client_profile_name                      = local.profile
  allow_guaranteed_msg_send_enabled        = true
  allow_guaranteed_msg_receive_enabled     = true
  allow_guaranteed_endpoint_create_enabled = false
  allow_transacted_sessions_enabled        = false
}

# VPN ssk is shared with SSK: the app may connect, but publish and
# subscribe only below the demo's topic roots (local.topic_roots).
resource "solacebroker_msg_vpn_acl_profile" "mdd" {
  provider                            = solacebroker.solace_2
  msg_vpn_name                        = local.vpn
  acl_profile_name                    = local.profile
  client_connect_default_action       = "allow"
  publish_topic_default_action        = "disallow"
  subscribe_topic_default_action      = "disallow"
  subscribe_share_name_default_action = "disallow"
}

resource "solacebroker_msg_vpn_acl_profile_publish_topic_exception" "mdd" {
  for_each                       = toset(local.topic_roots)
  provider                       = solacebroker.solace_2
  msg_vpn_name                   = local.vpn
  acl_profile_name               = solacebroker_msg_vpn_acl_profile.mdd.acl_profile_name
  publish_topic_exception        = each.value
  publish_topic_exception_syntax = "smf"
}

resource "solacebroker_msg_vpn_acl_profile_subscribe_topic_exception" "mdd" {
  for_each                         = toset(local.topic_roots)
  provider                         = solacebroker.solace_2
  msg_vpn_name                     = local.vpn
  acl_profile_name                 = solacebroker_msg_vpn_acl_profile.mdd.acl_profile_name
  subscribe_topic_exception        = each.value
  subscribe_topic_exception_syntax = "smf"
}
