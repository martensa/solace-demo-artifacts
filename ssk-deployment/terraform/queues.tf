# Dead message queue of the bridge queues (demo and smoke queues set
# deadMsgQueue to it; VPN default has no #DEAD_MSG_QUEUE).
resource "solacebroker_msg_vpn_queue" "dmq_bridge" {
  provider            = solacebroker.solace_1
  msg_vpn_name        = local.vpn
  queue_name          = local.t.dmq
  access_type         = "exclusive"
  ingress_enabled     = true
  egress_enabled      = true
  permission          = "consume"
  max_msg_spool_usage = 100
  respect_ttl_enabled = false

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}
