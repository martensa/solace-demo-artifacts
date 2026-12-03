#!/bin/bash
set -euo pipefail

# =============================================================
# hosts.sh -- the /etc/hosts line of ssk-deployment
#   127.0.0.1 kafka.solace.lab lake.solace.lab # ssk-deployment
# =============================================================
# start.sh calls `--apply --yes` when stdin and stdout are a terminal
# (open decision O11, changed 2026-12-02), else it only prints the sudo
# command. --apply and --remove change /etc/hosts with sudo, only from
# a terminal and after a [y/N] question; --yes skips the question
# (sudo still asks for the password).
#
#   ./scripts/hosts.sh                # print the line and the sudo command
#   ./scripts/hosts.sh --check        # exit 0 when both hosts are mapped
#   ./scripts/hosts.sh --apply        # add the line (asks, sudo)
#   ./scripts/hosts.sh --apply --yes  # add the line without the question (sudo)
#   ./scripts/hosts.sh --remove       # remove the tagged line (asks, sudo)
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

HOSTS_FILE=/etc/hosts
MODE=print
YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --print) MODE=print ;;
    --check) MODE=check ;;
    --apply) MODE=apply ;;
    --remove) MODE=remove ;;
    --yes) YES=1 ;;
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done
check_fixed_names

ADD_CMD="$HOSTS_ADD_CMD"
REMOVE_CMD="sudo sed -i '' '/$HOSTS_MARKER\$/d' $HOSTS_FILE"

mapped() {   # mapped HOST -> 0 when a non-comment line maps it
  awk -v h="$1" '
    { sub(/#.*/, "") }
    { for (i = 2; i <= NF; i++) if ($i == h) found = 1 }
    END { exit found ? 0 : 1 }' "$HOSTS_FILE"
}

all_mapped() {
  local h missing=""
  for h in $NISSHI_HOSTS; do
    mapped "$h" || missing="$missing $h"
  done
  MISSING="${missing# }"
  [ -z "$missing" ]
}

is_tty() { [ -t 0 ] && [ -t 1 ]; }

confirm() {   # confirm QUESTION -> 0 with --yes or on y/yes
  local ans
  [ "$YES" = 0 ] || return 0
  read -r -p "$1 [y/N] " ans
  case "$ans" in
    y | Y | yes) return 0 ;;
    *) return 1 ;;
  esac
}

case "$MODE" in
  check)
    all_mapped
    ;;
  print)
    if all_mapped; then
      info "/etc/hosts: ok"
    else
      info "/etc/hosts misses: $MISSING -- add this line:"
      info "  $NISSHI_HOSTS_LINE"
      info "  $ADD_CMD"
    fi
    ;;
  apply)
    if all_mapped; then
      info "/etc/hosts: ok"
      exit 0
    fi
    if ! is_tty; then
      info "not a terminal -- run: $ADD_CMD"
      exit 1
    fi
    if confirm "Add '$NISSHI_HOSTS_LINE' to $HOSTS_FILE with sudo?"; then
      info "/etc/hosts misses: $MISSING -- adding the line with sudo (it may ask for your password)"
      # A file without a final newline would glue the line to its last one.
      if [ -z "$(tail -c 1 "$HOSTS_FILE")" ]; then
        printf '%s\n' "$NISSHI_HOSTS_LINE" | sudo tee -a "$HOSTS_FILE" >/dev/null
      else
        printf '\n%s\n' "$NISSHI_HOSTS_LINE" | sudo tee -a "$HOSTS_FILE" >/dev/null
      fi
      info "/etc/hosts: line added"
    else
      info "skipped -- run later: $ADD_CMD"
    fi
    ;;
  remove)
    if ! grep -q "$HOSTS_MARKER\$" "$HOSTS_FILE"; then
      info "/etc/hosts: no ssk-deployment line"
      exit 0
    fi
    if ! is_tty; then
      info "not a terminal -- run: $REMOVE_CMD"
      exit 0
    fi
    if confirm "Remove the '$HOSTS_MARKER' line from $HOSTS_FILE with sudo?"; then
      sudo sed -i '' "/$HOSTS_MARKER\$/d" "$HOSTS_FILE"
      info "/etc/hosts: line removed"
    else
      info "skipped -- run later: $REMOVE_CMD"
    fi
    ;;
esac
