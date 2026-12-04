# Dead message queue of VPN ssk (the default deadMsgQueue name of every
# queue). solace-2 moves only DMQ-eligible messages here.
resource "solacebroker_msg_vpn_queue" "dmq" {
  provider            = solacebroker.solace_2
  msg_vpn_name        = solacebroker_msg_vpn.ssk.msg_vpn_name
  queue_name          = local.dmq
  access_type         = "exclusive"
  permission          = "consume"
  ingress_enabled     = true
  egress_enabled      = true
  max_msg_spool_usage = 100
  respect_ttl_enabled = false
}

# Queue smoke attracts smoke/> (receiver from-ssk publishes to smoke/v1)
# and feeds sender to-ssk through its queue binding (kafka.tf). The
# sender drains it, so it is normally empty.
resource "solacebroker_msg_vpn_queue" "smoke" {
  provider            = solacebroker.solace_2
  msg_vpn_name        = solacebroker_msg_vpn.ssk.msg_vpn_name
  queue_name          = local.smoke_queue
  access_type         = "exclusive"
  permission          = "consume"
  ingress_enabled     = true
  egress_enabled      = true
  max_msg_spool_usage = 10
  dead_msg_queue      = solacebroker_msg_vpn_queue.dmq.queue_name
  respect_ttl_enabled = false
}

resource "solacebroker_msg_vpn_queue_subscription" "smoke" {
  provider           = solacebroker.solace_2
  msg_vpn_name       = solacebroker_msg_vpn.ssk.msg_vpn_name
  queue_name         = solacebroker_msg_vpn_queue.smoke.queue_name
  subscription_topic = local.smoke_subscription
}
