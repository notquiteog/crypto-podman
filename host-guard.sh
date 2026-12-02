#!/usr/bin/env bash
# Keeps this bundle's containers away from services on the host itself.
#
# Podman gives each bridge a gateway address that the host holds, so without
# this a container can connect to everything on the host that listens on
# 0.0.0.0 -- sshd, a database, a panel -- and the internal network is no
# exception: "internal" stops traffic leaving the host, not traffic to it.
# Nothing in this bundle needs a host service: no container asks one for a name
# (both networks have container DNS off) and every RPC is container to
# container.  Connections the HOST opens to a container keep working; that is
# how update.sh reaches Arti.
#
# The rules are one nftables table of our own, crypto_host_guard.  It names only
# the two bridges and subnets of this bundle, and no other table, chain or rule
# on the host is read or changed.  An accept in another table cannot undo a drop
# here, and a drop here touches nobody else's containers.
#
# Installed as /usr/local/libexec/crypto-host-guard and run by
# crypto-host-guard.service:
#   apply   put the table in place, replacing an earlier copy in one step
#   watch   stay, and put it back the moment something removes it: a reload of
#           nftables.service starts with "flush ruleset"
#   remove  delete the table
set -Eeuo pipefail

readonly TABLE=crypto_host_guard
readonly NETWORKS=(crypto crypto-egress)
# The same subnets as quadlet/*.network.  Written here too, so that the rules
# hold for IPv4 while podman cannot be asked.
readonly SUBNETS='10.89.0.0/24, 10.89.1.0/24'

ruleset() {
  local net info bridge dns gateway bridges='' by_bridge='' dns_rules=''
  for net in "${NETWORKS[@]}"; do
    info=$(podman network inspect "$net" \
      --format '{{.NetworkInterface}} {{.DNSEnabled}} {{range .Subnets}}{{.Gateway}} {{end}}' 2>/dev/null) || continue
    read -r bridge dns gateway _ <<<"$info"
    [[ $bridge =~ ^[A-Za-z0-9_.-]+$ ]] || continue
    bridges+="${bridges:+, }\"$bridge\""
    # Only a network that podman itself gives a resolver, which neither of ours
    # has when this bundle made it; a host from before that may still have one.
    if [[ $dns == true && $gateway =~ ^[0-9.]+$ ]]; then
      dns_rules+="    ip daddr $gateway meta l4proto { tcp, udp } th dport 53 return"$'\n'
    fi
  done
  [[ -z $bridges ]] || by_bridge="    iifname { $bridges } jump from_containers"$'\n'
  # The empty table first: deleting one that does not exist is an error, and
  # nft runs the whole file as one transaction.
  cat <<RULES
table inet $TABLE {}
delete table inet $TABLE
table inet $TABLE {
  chain input {
    type filter hook input priority filter - 10; policy accept;
    iifname "lo" return
$by_bridge    ip saddr { $SUBNETS } jump from_containers
  }
  chain from_containers {
    ct state established,related return
$dns_rules    counter drop
  }
}
RULES
}

apply() { ruleset | nft -f -; }

present() { nft list table inet "$TABLE" >/dev/null 2>&1; }

watch() {
  local _
  # The monitor is started before the first look, so nothing is missed between
  # the two.  It reports every table that comes or goes, ours put back included;
  # the look at whether ours is there is what keeps that from going round.
  exec 3< <(exec nft monitor tables)
  present || apply
  while read -r _ <&3; do
    present || { apply; echo 'The rules had been removed (a firewall reload?); they are back.'; }
  done
  # The monitor ended; systemd starts this again.
  exit 1
}

case ${1:-} in
  apply)  apply ;;
  watch)  watch ;;
  remove) if present; then nft delete table inet "$TABLE"; fi ;;
  show)   ruleset ;;
  *) echo "Usage: ${0##*/} apply|watch|remove|show" >&2; exit 64 ;;
esac
