# Kafka sender to-nisshi -> broker nisshi (fixed ClusterIP
# 10.43.0.92:9092, plaintext, no auth), the one Nisshi broker (Kafka
# log in PostgreSQL, Delta lake on RustFS). Its targets are raw topics
# (no schema, never in the lake). Idempotence off (owner brief). No
# queue bindings here: the smoke test and the demo own theirs and
# remove them before this sender is destroyed.
resource "solacebroker_msg_vpn_kafka_sender" "to_nisshi" {
  provider                      = solacebroker.solace_1
  msg_vpn_name                  = local.vpn
  kafka_sender_name             = local.t.kafka_sender
  bootstrap_address_list        = local.t.kafka_sender_bootstrap
  authentication_scheme         = "none"
  transport_tls_enabled         = false
  transport_compression_enabled = false
  idempotence_enabled           = false
  enabled                       = true

  lifecycle {
    precondition {
      condition     = local.names_ok
      error_message = local.names_msg
    }
  }
}
