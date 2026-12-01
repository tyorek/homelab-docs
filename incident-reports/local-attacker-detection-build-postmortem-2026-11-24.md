# Local attacker-behavior detection build (P1-P13): project postmortem

**Window:** 2026-11-20 (plan) to 2026-11-24 10:00 CST (published) · **Scope:** the 13-item board in
`HTML Mockups & Images/Local attacker-behavior detection plan.png` · **Detailed record:**
`Runbooks & Setup Guides/syslog-collector-build-record-2026-11-23.md` · **Status:** built and running; the anomaly engine
stays learn-only until 2026-12-07 (P10). Sanitized code is public on GitHub (see Artifacts).

## Summary

Before this build the SIEM could only see what Wazuh agents and the router's existing syslog feed gave it: alerts, mostly
one at a time, with no raw history behind them and nothing that said "this is unusual for this host". The goal was local
attacker-behavior detection that does not lean on an LLM to find anything: statistics find the anomalies, rules tag them
with ATT&CK, and the local model (Gemma on the LLM container) only explains what was already found.

What exists now: a dedicated rsyslog/nfcapd collector on the management VLAN holding 30 days of raw logs and flows from
the RB5009, the three AG switches, fw-edge (filterlog, audit, Suricata alerts, full eve.json incl. HTTP/TLS, NetFlow) and
all six DNS servers (system logs plus every Technitium query); ATT&CK IDs on every custom Wazuh rule; RouterOS and
OPNsense config and user-change detection; 249 Wazuh rules converted from 183 Sigma rules; a Python anomaly engine with
per-entity SQLite baselines (first-seen, count z-score, time of day, beaconing, new source into the DMZ, resolver-share
imbalance) that emits ATT&CK-tagged findings back into Wazuh; and an attack-stories agent that chains alerts and findings
into stories, scores them, has Claude audit the high and critical ones, pushes to Discord through Uptime Kuma, and draws
each story as an ATT&CK chain on a drill-down dashboard. Coverage is 286 custom rules over 86 techniques. The supervisor
chat can now render Mermaid diagrams, so asking it for an attack chain gives a picture, not a table.

Nothing in the build caused a security incident or an outage beyond two planned Suricata restarts of about 15 seconds
each. The real costs were quiet breakages from an address drift and three rounds of false "critical" stories, all
covered below.

## Final state

| Area | As built |
|---|---|
| Collector (P2) | CT 112 `syslog` on VLAN 99, rsyslog + nfcapd, per-device and per-stream files via lookup tables (reload on HUP, no restarts to add sources), nftables allow-sets, 30-day retention, freshness check pushing to Kuma |
| Sources (P3) | RB5009 + AG01-03 dual-send and 10-min heartbeats, RB5009 IPFIX on six bridges, fw-edge syslog (filterlog/audit/suricata) + NetFlow v9 on the DMZ + logging on 20 rules + eve.json via a syslog-ng file source, six DNS servers via rsyslog, Technitium query logs via Log Exporter |
| Detection content (P4-P6) | config-change decoders/rules 100530-100550 (RouterOS + OPNsense audit), ATT&CK IDs on 100500-100527, Sigma rules 101000-101248 |
| Anomaly engine (P7-P10) | CT 107, every 5 min, flows/DNS/eve from the read-only collector mount, findings to Wazuh rules 100600-100620; learn-only until 2026-12-07; DNS-share investigator with LLM triage |
| Stories + dashboard (P11-P13) | attack-stories hourly at :17, Claude audit for high/critical, Kuma `attack-stories` -> Discord, digest section, `attack.html` with tiles, drill-down ATT&CK chain, matrix position, timeline, Navigator layer download |
| Monitoring | Kuma push monitors for attack-stories (75 min), anomaly-engine (15 min) and syslog freshness (15 min) |
| DNS | zones at parity on primenodetls and buauth; per-query round robin for VLANs 20/25/30 with a 30-second self-healing check |
| Publishing | 10 sanitized public repos under MIT with an as-is disclaimer; Sigma-derived rules kept under DRL 1.1 |

## Timeline (CST)

| When | What |
|---|---|
| 11-20 | Wazuh fabric syslog, NPM logs and Suricata GeoIP rolled out; detection plan and P1-P13 board drawn |
| 11-23 08:15-08:31 | P2: collector CT 112 built; RB5009 lease and egress lockdown applied |
| 08:34-08:50 | P3: dual-send on RB5009 and AG01-03; fw-edge syslog, NetFlow, rule logging, Suricata eve (restart 1, 15 s) |
| 08:53-09:08 | eve.json forwarder; HTTP/TLS kept off the SIEM; duplicate Suricata ingestion removed (restart 2, 16 s) |
| 09:11-09:31 | DNS servers as sources; Technitium query logs; stream split on the collector |
| 09:36 | P1 decision: indexer anomaly plugin only for cheap detectors on existing alerts; custom engine for raw data |
| 09:41-10:05 | P7-P9: anomaly engine deployed learn-only; Wazuh rules for findings; burn-in clock starts |
| 10:00-10:50 | DNS zone parity and round robin; two hidden drop paths found and fixed |
| 23:17 | P4 config-change logging on the RB5009 (first real detections: my own changes) |
| 11-24 00:05 | wazuh-triage escalates to Claude: local model unreachable (CT 107 had drifted to .14) |
| 00:40-01:10 | P4 on the switches; P5, P6, P11-P13 deployed; Kuma monitors added |
| 01:00-01:40 | Loose ends: sssd Kerberos fix, pibox CLDAP, typo zone, CT 107 back on a static .3 |
| 03:17 | First false critical (anti-cheat driver install + VSS mount on the desktop) |
| 04:20 | Severity requires evidence volume; stories re-alert only when they get worse |
| 04:40-05:10 | Drill-down dashboard; blocked-attempt cap; Mermaid in the supervisor chat |
| 04:45 | Discord critical: my own 04:25 cleanup plus an uncapped internet scanner |
| 09:28-10:00 | Workspace sanitized and published as 10 GitHub repos; MIT license and disclaimer added |

## Issues and root causes

**1. OPNsense's "eve syslog output" sends alerts only.** The runbook assumed HTTP/TLS records would arrive by syslog;
the plugin's help text says otherwise, so the metadata existed only on fw-edge's disk. Fixed with a native syslog-ng
`file()` source that tails eve.json to the collector. It also carries drops, which syslog never had.

**2. The SIEM was reading Suricata twice and about to read everything.** The os-wazuh-agent plugin read all of eve.json,
and its syslog bridge also forwarded `program("suricata")`, so every alert reached the manager twice. With HTTP/TLS
logging on, that would have been about 80 MB/day into the indexer. The plugin toggle went off and a manager-side
`agent.conf` block now reads eve.json with an ignore on `http|tls`, which plugin updates can't undo.

**3. UDP and restarts.** About 340 eve records were lost in the startup burst, and every rsyslog restart cost a minute of
fw-edge syslog because syslog-ng marks a refused destination broken for 60 seconds. The collector was restructured
around rsyslog lookup tables and nftables named sets so adding a source or stream is a HUP, never a restart.

**4. Flow sessions split by the 1-minute active timeout.** First-seen order inside a flow file was unreliable, so the
engine's first pass raised 13 false "new source into the DMZ" findings (servers answering clients looked like servers
initiating). Initiator logic now decides by ports first (service to ephemeral is a reply). Only a real leak remained:
pibox sending IPv6 CLDAP to the DCs.

**5. NAT counters said the DNS round robin worked; the resolvers said it didn't.** Counters read 341/339, but buauth logged
about 5 % of in-scope queries. Old IPv6 fallback gates dropped every v6 query sent to buauth (822 drops, clients retried
until they hit primenodetls), and a device with an internet-block rule couldn't reach buauth because fw-edge's handoff
interface is in the WAN list. Gates narrowed and the device pinned. Checking the service's own logs, not the plumbing,
is what found both.

**6. Address drift broke two things silently.** CT 107 used DHCP through a client that takes one lease and never
renews. After the 08:25 reboot it came up on .14. Everything that allow-listed .3 failed without an alarm: the
supervisor chat behind NPM returned 502, and the LLM container's firewall dropped every agent's local-model call, so all
agents quietly escalated to Claude. Fixed by making CT 107 static in Proxmox plus a router reservation, then removing the
.14 workarounds.

**7. A month of Kerberos errors on primenodetls.** About 3,500 sssd GSSAPI errors a day since 10-25. The DCs' public IPv6
addresses reverse-resolve to the ISP's PTR names, and Kerberos's default reverse-DNS canonicalization asked for a service
principal under that name. Fixed with `rdns = false` and `dns_canonicalize_hostname = false`. It surfaced only because the
DNS servers started sending their logs somewhere a person reads.

**8. Story severity was too easy to inflate.**
- Three tactics from two level-5 Windows events (an anti-cheat driver install and a shadow-copy mount) made a "critical".
  Severity now needs evidence: three or more core events with one at level 8 or above for critical, two with one at
  level 7 or above for high.
- Internet scanners hitting nothing but 444/401 responses scored high or critical. Stories made only of failed attempts
  (proxy refusals, firewall blocks) are now capped at medium.
- The cap first matched nothing because the indexer query never fetched the response status field (`data.id`).
- Stories re-alerted every time more events of the same kind joined; they now re-alert only on a higher level or a new
  tactic.

**9. My own changes looked like attacks.** Router and switch logging changes at 23:17 and 00:40, and the 04:25 cleanup,
all produced stories. That is correct behavior (config changes on network gear are T1562 territory) and they are
labeled "probably you, confirm", but every change window now needs a digest note so the audit agents don't treat it as
drift.

**10. One local model, two consumers.** A supervisor-chat diagram request took 141 seconds because the nightly OSINT
digest was holding Ollama's single request slot. Expected, but worth scheduling around.

**11. Publishing.** The Claude GitHub app was authorized but never installed on the account, so new private repos were
invisible to it; it is now installed with access to the 16 existing repos only. Sanitizing found the WAN address and
gateway, the delegated IPv6 prefix and ULA, Wi-Fi SSIDs, a router serial and an SSD serial, an SSH public key, MACs,
hostnames, names and the domain. The OPNsense config backups (password hashes) and a dashboard screenshot with the
domain baked into the pixels were left out entirely.

## What went well

Statistics-first design held up: the engine runs in about 1.5 seconds per pass on CPU, the LLM never decides what is
suspicious, and every finding lands in Wazuh with an ATT&CK tag like any other alert. Keeping raw HTTP/TLS, flows and DNS
queries on the collector instead of in the indexer kept SIEM load flat while adding roughly 400 MB/day of raw data.
Every config change was diffed before and after (20 fw-edge rule log flags, nothing else), every file has a backup and a
rollback line, and the read-only collector mount means the agent box can read everything and change nothing. The new
feeds paid for themselves on day one: the pibox CLDAP leak, the Kerberos misconfiguration and the round-robin drop paths
were all found by data that didn't exist the day before.

## What went poorly / lessons

- **Anything other systems allow-list by IP must be static.** DHCP for infrastructure turned one reboot into three
  unrelated-looking failures.
- **Verify a service by its own logs.** NAT counters, plugin toggles and green checkmarks all lied at least once.
- **Read the vendor's help text before the runbook's assumption.** The eve syslog limitation cost a redesign.
- **Severity needs evidence volume, not tactic count.** Two weak events can span three tactics.
- **Test a filter against a known-positive before trusting it.** The blocked cap shipped matching nothing because a
  field wasn't in the query.
- **Announce your own change windows.** Detection that works will flag you first.
- **Sanitize by inventory, not by eye.** Listing every IP, prefix, MAC, domain and name, then rescanning the published
  copy, caught things a read-through would have missed (serials and SSIDs).

## Verification

Each source was confirmed end to end by its own test line or first heartbeat in its collector file; the engine's test
finding reached Wazuh at level 7; every Wazuh rule file passed `wazuh-analysisd -t` and logtest; the config-change rules
fired live from all four MikroTik devices and fw-edge; the dashboard drill-down was clicked through in a browser (a
scanner story drew Reconnaissance -> Initial Access -> Credential Access -> Discovery); a Mermaid chain rendered in
the supervisor chat under its live CSP; and the published repos were cloned back from GitHub and rescanned (no
identifiers found, every repo detected as MIT, all ten public).

## Open items

1. 2026-12-07: end of burn-in; review baselines and set detector thresholds before findings go live.
2. About 2026-11-30: sizing check (`du -sh /srv/syslog/*`, the queries logs, RB5009 traffic-flow cache).
3. Sigma false-positive watch on real traffic.
4. Confirm the nightly fw-edge config push (20:05) lands on the agent box.
5. Rotate the password that showed up in the RB5009 log; check the AG01 22:57 login failure.
6. Re-check pibox's `/etc/hosts` pin after the next OMV network apply.
7. Optional: Wazuh agent on CT 112; move the OSINT digest or allow two parallel Ollama requests; remap RFC 1918
   addresses in the public repos.

## Artifacts

- Build record: `Runbooks & Setup Guides/syslog-collector-build-record-2026-11-23.md`; runbook:
  `rsyslog-collector-standup-runbook.md`; plan: `Local attacker-behavior detection plan.png`.
- Configs: `MikroTik & Service Configs/` (syslog-collector-ct112, dns-syslog-forwarding, fw-edge-eve-forwarder, .rsc
  records, Wazuh decoders and rules).
- Code: `Scripts - Monitoring & Audit/` (anomaly-engine, attack-stories, sigma2wazuh).
- Public: github.com/tyorek/homelab-siem, attack-stories, anomaly-engine, sigma2wazuh, lab-agents, lab-monitoring,
  osint-digest, daily-digest, opnsense-edge-firewall, homelab-docs.
