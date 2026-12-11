# Replay log mdd in VPN ssk: every message on mdm/> is kept here as well,
# until 200 MB are used; then the oldest are trimmed. Its usage counts
# against the spool quota of VPN ssk. A client replays it into an
# exclusive durable queue (demo step 5, the broker tier).
resource "solacebroker_msg_vpn_replay_log" "mdd" {
  provider             = solacebroker.solace_2
  msg_vpn_name         = local.vpn
  replay_log_name      = local.replay_log
  max_spool_usage      = local.replay_log_mb
  ingress_enabled      = true
  egress_enabled       = true
  topic_filter_enabled = true
}

resource "solacebroker_msg_vpn_replay_log_topic_filter_subscription" "mdd" {
  provider                  = solacebroker.solace_2
  msg_vpn_name              = local.vpn
  replay_log_name           = solacebroker_msg_vpn_replay_log.mdd.replay_log_name
  topic_filter_subscription = local.replay_log_filter
}
