# Message VPN ssk on solace-2, dedicated to SSK and owned by this root.
# No client can log in: the broker creates the client username default
# with the VPN, not enabled and without a password, and this root
# declares no client username, client profile or ACL profile. The Kafka
# bridge runs as internal clients (#kafka/rx/..., #kafka/tx/...) that
# the broker creates and removes with the sender and the receiver.
resource "solacebroker_msg_vpn" "ssk" {
  provider     = solacebroker.solace_2
  msg_vpn_name = local.vpn
  enabled      = true

  # Basic auth against the internal database (SEMP default: radius).
  authentication_basic_enabled       = true
  authentication_basic_type          = "internal"
  authentication_client_cert_enabled = false
  authentication_kerberos_enabled    = false
  authentication_oauth_enabled       = false
  authorization_type                 = "internal"

  max_msg_spool_usage          = local.vpn_spool_mb # SEMP default 0
  dmr_enabled                  = false
  replication_enabled          = false
  semp_over_msg_bus_enabled    = false # SEMP default true
  jndi_enabled                 = false
  export_subscriptions_enabled = false

  # Listeners with a per-VPN port: off, port 0 (unassigned, so no clash
  # with the ports of the other VPNs on solace-2).
  service_amqp_plain_text_enabled              = false
  service_amqp_plain_text_listen_port          = 0
  service_amqp_tls_enabled                     = false
  service_amqp_tls_listen_port                 = 0
  service_mqtt_plain_text_enabled              = false
  service_mqtt_plain_text_listen_port          = 0
  service_mqtt_tls_enabled                     = false
  service_mqtt_tls_listen_port                 = 0
  service_mqtt_web_socket_enabled              = false
  service_mqtt_web_socket_listen_port          = 0
  service_mqtt_tls_web_socket_enabled          = false
  service_mqtt_tls_web_socket_listen_port      = 0
  service_rest_incoming_plain_text_enabled     = false
  service_rest_incoming_plain_text_listen_port = 0
  service_rest_incoming_tls_enabled            = false
  service_rest_incoming_tls_listen_port        = 0

  # SMF and web transport listen broker-wide; their VPN switch keeps the
  # SEMP default (on). The Kafka bridge has never run in a VPN with SMF
  # off, and no client can log in anyway.
  service_smf_plain_text_enabled = true
  service_smf_tls_enabled        = true
  service_web_plain_text_enabled = true
  service_web_tls_enabled        = true
}
