# Names only: neither the outputs nor the state hold a secret.
output "vpn" { value = local.vpn }
output "system_queues" { value = sort([for q in solacebroker_msg_vpn_queue.system : q.queue_name]) }
output "bridge_queues" { value = sort([for q in solacebroker_msg_vpn_queue.bridge : q.queue_name]) }
output "kafka_sender" { value = solacebroker_msg_vpn_kafka_sender.mdd.kafka_sender_name }
output "replay_log" { value = solacebroker_msg_vpn_replay_log.mdd.replay_log_name }
