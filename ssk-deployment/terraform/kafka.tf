# Kafka bridge between VPN ssk and the broker ssk (plaintext, no auth,
# no TLS). Both Kafka topics are raw topics (nisshi.schema.validation
# false, never in the lake). start.sh creates them before it applies
# this root: the broker runs with AUTO_CREATE_TOPICS_ENABLE=false.
#
# Smoke loop (scripts/smoke.sh): record on smoke.in.v1 -> receiver
# from-ssk -> Solace topic smoke/v1 -> queue smoke -> sender to-ssk ->
# smoke.out.v1. The record value passes through unchanged.

# Sender to-ssk: compression and idempotence off.
resource "solacebroker_msg_vpn_kafka_sender" "to_ssk" {
  provider                      = solacebroker.solace_2
  msg_vpn_name                  = solacebroker_msg_vpn.ssk.msg_vpn_name
  kafka_sender_name             = local.kafka_sender
  bootstrap_address_list        = local.kafka_bootstrap
  authentication_scheme         = "none"
  transport_tls_enabled         = false
  transport_compression_enabled = false
  idempotence_enabled           = false
  enabled                       = true
}

# Queue smoke -> Kafka topic smoke.out.v1, partition 0, acks from all
# replicas. remote_key is not set: the records carry no key.
resource "solacebroker_msg_vpn_kafka_sender_queue_binding" "smoke" {
  provider                  = solacebroker.solace_2
  msg_vpn_name              = solacebroker_msg_vpn.ssk.msg_vpn_name
  kafka_sender_name         = solacebroker_msg_vpn_kafka_sender.to_ssk.kafka_sender_name
  queue_name                = solacebroker_msg_vpn_queue.smoke.queue_name
  remote_topic              = local.kafka_topic_out
  ack_mode                  = "all"
  partition_scheme          = "explicit"
  partition_explicit_number = 0
  enabled                   = true
}

# Receiver from-ssk, consumer group from-ssk (dynamic membership; its
# offsets live in the broker's PostgreSQL database and go with it).
# batch_delay is fetch.max.wait.ms: the broker serves an idle fetch by
# re-reading PostgreSQL, so 5000 ms (SEMP default 500) keeps the idle
# load low and adds at most about 2.5 s of latency.
resource "solacebroker_msg_vpn_kafka_receiver" "from_ssk" {
  provider               = solacebroker.solace_2
  msg_vpn_name           = solacebroker_msg_vpn.ssk.msg_vpn_name
  kafka_receiver_name    = local.kafka_receiver
  bootstrap_address_list = local.kafka_bootstrap
  authentication_scheme  = "none"
  transport_tls_enabled  = false
  group_id               = local.kafka_receiver
  group_membership_type  = "dynamic"
  batch_delay            = 5000
  enabled                = true
}

# Kafka topic smoke.in.v1 -> Solace topic smoke/v1. A group without
# committed offsets starts at the first record.
resource "solacebroker_msg_vpn_kafka_receiver_topic_binding" "smoke" {
  provider            = solacebroker.solace_2
  msg_vpn_name        = solacebroker_msg_vpn.ssk.msg_vpn_name
  kafka_receiver_name = solacebroker_msg_vpn_kafka_receiver.from_ssk.kafka_receiver_name
  topic_name          = local.kafka_topic_in
  local_topic         = local.smoke_solace_topic
  initial_offset      = "beginning"
  enabled             = true
}
