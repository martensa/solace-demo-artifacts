# Names only: neither the outputs nor the state hold a secret.
output "vpn" { value = solacebroker_msg_vpn.ssk.msg_vpn_name }
output "dmq" { value = solacebroker_msg_vpn_queue.dmq.queue_name }
output "smoke_queue" { value = solacebroker_msg_vpn_queue.smoke.queue_name }
output "kafka_sender" { value = solacebroker_msg_vpn_kafka_sender.to_ssk.kafka_sender_name }
output "kafka_receiver" { value = solacebroker_msg_vpn_kafka_receiver.from_ssk.kafka_receiver_name }
output "kafka_bootstrap" { value = solacebroker_msg_vpn_kafka_sender.to_ssk.bootstrap_address_list }
