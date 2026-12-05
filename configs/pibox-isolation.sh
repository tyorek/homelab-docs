#!/bin/sh
# 2026-11-21: enforce the DMZ (br1) / VLAN 5 (eth1) split on pibox.
# 2026-12-01: NPM ports split by leg (the admin's intended design): 80/443 answer only on the DMZ (br1),
#   the admin UI 81 answers only on VLAN 5. Previous version: Archive/MikroTik & Service Configs/pibox-isolation.sh.2026-11-21
#  - Nothing else is routed in from or out to the VLAN 5 leg: not containers, not guests, not a DMZ
#    host using pibox as a router. pibox's own SMB/NFS/Kerberos/DNS traffic on eth1 is host
#    traffic (INPUT/OUTPUT) and is not affected.
#  - VLAN 5 -> NPM :81 is the one forwarded exception. New connections arriving on VLAN 5 for :81 get
#    ct mark 0x5; their replies from the container are routed by fwmark 0x5 -> table 200 (out eth1),
#    so they leave the leg they came in on (pibox-dmz-replies.service restores ct marks on packets).
#  - DMZ (br1) -> :81 is dropped (v4 DNAT path in forward, v6 docker-proxy path in input).
#  - New connections from the Docker networks use table 110 (default via br1), so every NPM
#    backend goes through fw-edge and its DMZ rules (1030-1036). DMZ-local peers stay on-link.
# Lives in its own nftables table so OMV firewall applies and Docker restarts never touch it.
# If the table-110 rule is ever missing, container traffic to VLAN 5 is dropped (fails closed).
# Rollback: systemctl disable --now pibox-isolation; nft delete table inet pibox_isolation;
#   ip rule del priority 138; ip rule del priority 139; ip rule del priority 140
set -e
nft -f - <<'NFT'
table inet pibox_isolation
delete table inet pibox_isolation
table inet pibox_isolation {
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname { "eth1", "enp1s0u1" } tcp dport 81 ct state new ct mark set 0x5 comment "VLAN 5 -> NPM admin: reply via eth1"
    iifname "br-*" ct mark 0x5 meta mark set ct mark comment "container replies for VLAN 5 admin flows"
  }
  chain forward {
    type filter hook forward priority -5; policy accept;
    iifname "br1" ct original proto-dst 81 counter drop comment "NPM admin is not reachable from the DMZ"
    iifname { "eth1", "enp1s0u1" } ct mark 0x5 ct original proto-dst 81 accept comment "VLAN 5 -> NPM admin (81)"
    oifname { "eth1", "enp1s0u1" } ct mark 0x5 ct state established,related accept comment "replies to VLAN 5 admin flows"
    iifname { "eth1", "enp1s0u1" } limit rate 6/minute burst 10 packets log prefix "pibox-iso fwd-in: " level info
    iifname { "eth1", "enp1s0u1" } counter drop comment "nothing else is routed in from VLAN 5"
    oifname { "eth1", "enp1s0u1" } limit rate 6/minute burst 10 packets log prefix "pibox-iso fwd-out: " level info
    oifname { "eth1", "enp1s0u1" } counter drop comment "nothing else is routed out to VLAN 5"
  }
  chain input {
    type filter hook input priority -5; policy accept;
    iifname "br1" tcp dport 81 counter drop comment "NPM admin is VLAN 5-only (v6 docker-proxy path)"
    iifname { "eth1", "enp1s0u1" } tcp dport { 80, 443 } limit rate 6/minute burst 10 packets log prefix "pibox-iso npm-port: " level info
    iifname { "eth1", "enp1s0u1" } tcp dport { 80, 443 } counter drop comment "NPM proxy ports are DMZ-only"
  }
}
NFT
ip rule show | grep -q 'fwmark 0x5 lookup 200' || ip rule add fwmark 0x5 table 200 priority 138
ip rule show | grep -q 'from 172.16.0.0/12 to 10.20.0.0/25 lookup main' || ip rule add from 172.16.0.0/12 to 10.20.0.0/25 table main priority 139
ip rule show | grep -q 'from 172.16.0.0/12 lookup 110' || ip rule add from 172.16.0.0/12 table 110 priority 140
