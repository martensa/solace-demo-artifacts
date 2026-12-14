# Names and sizes of the demo objects on solace-2. The names are fixed:
# install.sh, uninstall.sh, scripts/lib.sh and the app use the same
# literals.
#
# solace-2 runs PubSub+ Standard: at most 3 Message VPNs, and default,
# amartens-test and ssk use them all. The demo therefore adds its objects
# to VPN ssk of ssk-deployment, each under a name of its own (prefix mdd),
# and never changes an attribute of the VPN or deletes it. The spool
# limits below add up to 570 MB of the VPN's 1000 MB quota; SSK's own
# queues need at most 110 MB of the rest.
locals {
  vpn     = "ssk" # owned by ssk-deployment
  profile = "mdd" # client profile and ACL profile

  # The demo's own dead message queue: #DEAD_MSG_QUEUE of VPN ssk is SSK's.
  dmq    = "mdd.dmq"
  dmq_mb = 10

  # Topic roots of the demo. Its ACL profile allows publishing and
  # subscribing below them only, so it cannot reach SSK's smoke/ topics.
  topic_roots = ["mdm/>", "mdd-replay/>", "mdd-probe/>"]

  # One durable exclusive queue mdd.<system> per subscribing system.
  # Every system also attracts mdd-replay/<system>/>: a replay from
  # Nisshi is published there, outside mdm/, so neither the bridge
  # queues nor the replay log copy it a second time.
  systems = {
    "ecommerce"   = ["mdm/material/*/v1/FIN/>"]
    "procurement" = ["mdm/material/*/v1/RAW/>", "mdm/material/*/v1/TRD/>"]
    "plant-de01"  = ["mdm/material-site/*/v1/EU/DE01/>"]
    "americas"    = ["mdm/material-site/*/v1/AM/>"]
    "analytics"   = ["mdm/>"]
  }
  system_queue_mb = 40 # 6 queues, the new system included

  # The new system of demo step 4: no subscription until the app adds
  # one (permission modify-topic lets the bound client change them).
  new_system = "new-system"

  # Kafka bridge to the broker ssk (Service ssk in ssk-solace-lab: a
  # fixed ClusterIP that is also its advertised listener; plaintext, no
  # authentication).
  kafka_bootstrap = "10.43.0.92:9092"
  kafka_sender    = "mdd-to-ssk"
  bridge_queue_mb = 40 # 3 queues, normally empty

  # Bridge queue mdd.nisshi.<name> -> Kafka topic. The key is a
  # substitution expression: the change log keeps the whole Solace topic
  # (a replay rebuilds the topic from it); the lake topics take a JSON
  # string (Nisshi parses a lake key as JSON), the id levels of the topic
  # in quotes. $${ is the Terraform escape for a literal ${. No
  # userPropertyAsString in a key: broker 10.25.0.208 has a known
  # corrupt-key bug that 10.26.5 fixed.
  bridges = {
    "changes" = {
      subscription = "mdm/>"
      topic        = "mdm.changes.v1"
      key          = "$${topic()}"
    }
    "material" = {
      subscription = "mdm/material/>"
      topic        = "mdm.material.v1"
      key          = "\"$${topic(-1)}\""
    }
    "material-site" = {
      subscription = "mdm/material-site/>"
      topic        = "mdm.material-site.v1"
      key          = "\"$${topic(-2)}/$${topic(-1)}\""
    }
  }

  # Replay log mdd: the recent changes on mdm/>, broker-native. A VPN has
  # at most one replay log; VPN ssk had none (install.sh checks it).
  replay_log        = "mdd"
  replay_log_mb     = 200
  replay_log_filter = "mdm/>"
}
