# Names only -- never a secret.
output "vpn" { value = local.vpn }
output "client_profile" { value = solacebroker_msg_vpn_client_profile.ssk_client.client_profile_name }
output "acl_profile" { value = solacebroker_msg_vpn_acl_profile.ssk_smoke.acl_profile_name }
output "client_username" { value = solacebroker_msg_vpn_client_username.ssk_smoke.client_username }
output "dmq" { value = solacebroker_msg_vpn_queue.dmq_bridge.queue_name }
output "kafka_sender" { value = solacebroker_msg_vpn_kafka_sender.to_nisshi.kafka_sender_name }
output "kafka_sender_bootstrap" { value = solacebroker_msg_vpn_kafka_sender.to_nisshi.bootstrap_address_list }
