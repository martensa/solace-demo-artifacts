# =============================================================
# Client profile, ACL profile and client username for the smoke
# test (REST publish into VPN default). Every attribute is set
# explicitly: SEMP defaults are restrictive, and the username
# defaults would point at the event-mesh `default` profiles.
# Never declared here: VPN default, profiles/users default and
# trace, telemetry, DMR, queue q (the provider creates with PUT and
# would take them over silently).
# =============================================================

resource "solacebroker_msg_vpn_client_profile" "ssk_client" {
  provider                                 = solacebroker.solace_1
  msg_vpn_name                             = local.vpn
  client_profile_name                      = local.t.client_profile
  allow_guaranteed_msg_send_enabled        = true
  allow_guaranteed_msg_receive_enabled     = true
  allow_guaranteed_endpoint_create_enabled = false
  allow_transacted_sessions_enabled        = false
  allow_bridge_connections_enabled         = false

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}

resource "solacebroker_msg_vpn_acl_profile" "ssk_smoke" {
  provider                       = solacebroker.solace_1
  msg_vpn_name                   = local.vpn
  acl_profile_name               = local.t.acl_profile
  client_connect_default_action  = "allow"
  publish_topic_default_action   = "disallow"
  subscribe_topic_default_action = "disallow"

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}

resource "solacebroker_msg_vpn_acl_profile_publish_topic_exception" "smoke_in" {
  provider                       = solacebroker.solace_1
  msg_vpn_name                   = local.vpn
  acl_profile_name               = solacebroker_msg_vpn_acl_profile.ssk_smoke.acl_profile_name
  publish_topic_exception        = local.sm.publish_exception
  publish_topic_exception_syntax = "smf"

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}

resource "solacebroker_msg_vpn_acl_profile_subscribe_topic_exception" "smoke" {
  provider                         = solacebroker.solace_1
  msg_vpn_name                     = local.vpn
  acl_profile_name                 = solacebroker_msg_vpn_acl_profile.ssk_smoke.acl_profile_name
  subscribe_topic_exception        = local.sm.subscribe_exception
  subscribe_topic_exception_syntax = "smf"

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}

resource "solacebroker_msg_vpn_client_username" "ssk_smoke" {
  provider            = solacebroker.solace_1
  msg_vpn_name        = local.vpn
  client_username     = local.t.client_username
  enabled             = true
  password            = var.ssk_smoke_password
  acl_profile_name    = solacebroker_msg_vpn_acl_profile.ssk_smoke.acl_profile_name
  client_profile_name = solacebroker_msg_vpn_client_profile.ssk_client.client_profile_name

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}
