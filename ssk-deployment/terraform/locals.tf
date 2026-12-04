# Names and sizes of the SSK objects on solace-2. The names are fixed:
# start.sh, scripts/lib.sh and scripts/smoke.sh use the same literals.
locals {
  vpn          = "ssk"
  vpn_spool_mb = 1000 # spool quota of VPN ssk, MB

  dmq                = "#DEAD_MSG_QUEUE"
  smoke_queue        = "smoke"
  smoke_subscription = "smoke/>"
  smoke_solace_topic = "smoke/v1" # receiver from-ssk publishes here

  # Broker ssk: Service ssk with the fixed ClusterIP that is also its
  # advertised listener; plaintext, no auth.
  kafka_bootstrap = "10.43.0.92:9092"
  kafka_topic_in  = "smoke.in.v1"  # raw topic, read by receiver from-ssk
  kafka_topic_out = "smoke.out.v1" # raw topic, written by sender to-ssk
  kafka_sender    = "to-ssk"
  kafka_receiver  = "from-ssk" # also its consumer group id
}
