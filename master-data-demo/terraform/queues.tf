# Dead message queue mdd.dmq of the demo's queues (#DEAD_MSG_QUEUE of
# VPN ssk is SSK's). solace-2 moves only DMQ-eligible messages here.
resource "solacebroker_msg_vpn_queue" "dmq" {
  provider            = solacebroker.solace_2
  msg_vpn_name        = local.vpn
  queue_name          = local.dmq
  access_type         = "exclusive"
  permission          = "consume"
  ingress_enabled     = true
  egress_enabled      = true
  max_msg_spool_usage = local.dmq_mb
  respect_ttl_enabled = false
}

locals {
  # Every system queue, the new system included, with its subscriptions:
  # the live slice of mdm/ plus its own replay topic.
  system_subscriptions = merge(
    { for s, subs in local.systems : s => concat(subs, ["mdd-replay/${s}/>"]) },
    { (local.new_system) = ["mdd-replay/${local.new_system}/>"] },
  )
  system_subscription_pairs = merge([
    for s, subs in local.system_subscriptions : {
      for t in subs : "${s} ${t}" => { system = s, topic = t }
    }
  ]...)
}

# Queue mdd.<system>: durable and exclusive, so the broker keeps the
# slice of an offline system (demo step 3) and a client can replay the
# replay log into it (demo step 5). A full system queue drops only its
# own copy (no NACK): with the SEMP default when-queue-enabled the hub's
# publish would be refused, and the change would reach no system, no
# bridge queue and no replay log.
resource "solacebroker_msg_vpn_queue" "system" {
  for_each            = local.system_subscriptions
  provider            = solacebroker.solace_2
  msg_vpn_name        = local.vpn
  queue_name          = "mdd.${each.key}"
  access_type         = "exclusive"
  permission          = each.key == local.new_system ? "modify-topic" : "consume"
  ingress_enabled     = true
  egress_enabled      = true
  max_msg_spool_usage = local.system_queue_mb
  dead_msg_queue      = solacebroker_msg_vpn_queue.dmq.queue_name
  respect_ttl_enabled = false

  reject_msg_to_sender_on_discard_behavior = "never"
}

resource "solacebroker_msg_vpn_queue_subscription" "system" {
  for_each           = local.system_subscription_pairs
  provider           = solacebroker.solace_2
  msg_vpn_name       = local.vpn
  queue_name         = solacebroker_msg_vpn_queue.system[each.value.system].queue_name
  subscription_topic = each.value.topic
}

# Queue mdd.nisshi.<name>: feeds the Kafka sender (kafka.tf), which
# drains it, so it is normally empty. When one is full (Nisshi down for
# hours), the broker refuses the hub's publish (NACK, the SEMP default,
# set explicitly): the change then reaches no one, so the change log
# never lacks a change that a system got.
resource "solacebroker_msg_vpn_queue" "bridge" {
  for_each            = local.bridges
  provider            = solacebroker.solace_2
  msg_vpn_name        = local.vpn
  queue_name          = "mdd.nisshi.${each.key}"
  access_type         = "exclusive"
  permission          = "consume"
  ingress_enabled     = true
  egress_enabled      = true
  max_msg_spool_usage = local.bridge_queue_mb
  dead_msg_queue      = solacebroker_msg_vpn_queue.dmq.queue_name
  respect_ttl_enabled = false

  reject_msg_to_sender_on_discard_behavior = "when-queue-enabled"
}

resource "solacebroker_msg_vpn_queue_subscription" "bridge" {
  for_each           = local.bridges
  provider           = solacebroker.solace_2
  msg_vpn_name       = local.vpn
  queue_name         = solacebroker_msg_vpn_queue.bridge[each.key].queue_name
  subscription_topic = each.value.subscription
}
