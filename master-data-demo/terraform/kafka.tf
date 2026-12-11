# Kafka sender mdd-to-ssk in VPN ssk -> the broker ssk (plaintext, no
# auth, no TLS); a third Kafka bridge beside SSK's to-ssk and from-ssk.
# install.sh creates the three Kafka topics before it applies this root:
# the broker runs with AUTO_CREATE_TOPICS_ENABLE=false.
#
# Idempotence on: the broker stores a retried batch only once, so a
# produce timeout cannot duplicate or reorder master data (it needs
# ack_mode all). Compression off.
resource "solacebroker_msg_vpn_kafka_sender" "mdd" {
  provider                      = solacebroker.solace_2
  msg_vpn_name                  = local.vpn
  kafka_sender_name             = local.kafka_sender
  bootstrap_address_list        = local.kafka_bootstrap
  authentication_scheme         = "none"
  transport_tls_enabled         = false
  transport_compression_enabled = false
  idempotence_enabled           = true
  enabled                       = true
}

# Bridge queue -> Kafka topic, partition 0 (every topic has one), acks
# from all replicas. The payload becomes the record value unchanged, the
# sender timestamp the record timestamp.
resource "solacebroker_msg_vpn_kafka_sender_queue_binding" "bridge" {
  for_each                  = local.bridges
  provider                  = solacebroker.solace_2
  msg_vpn_name              = local.vpn
  kafka_sender_name         = solacebroker_msg_vpn_kafka_sender.mdd.kafka_sender_name
  queue_name                = solacebroker_msg_vpn_queue.bridge[each.key].queue_name
  remote_topic              = each.value.topic
  remote_key                = each.value.key
  ack_mode                  = "all"
  partition_scheme          = "explicit"
  partition_explicit_number = 0
  enabled                   = true
}
