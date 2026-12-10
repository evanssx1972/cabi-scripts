# Laptop Estate – single source of truth (Grafana /d/cabi-laptops)

The collector joins seven sources into **one row per physical laptop**, matching on hostname and also on serial number, so a renamed laptop still lines up:

| Source | How | Gives |
|---|---|---|
| AD | LDAPS (`ad.env`) | computer object, OU, last logon, created date; users' office/department |
| PDQ Connect | REST API (`pdq.env`) | serial, make/model, chassis, last user, last online |
| Xensam | API v2 or CSV (`xensam.env`) | serial, model, chassis, user, last scan |
| FortiClient EMS | existing `ems.env` | user, IP, last seen |
| Trend Vision One | existing `tv1.env` | last connected |
| Intune | existing `mssecurity.env` | serial, chassis type, primary user, last sync, enrol date |
| Freshservice | assets API (`freshservice.env`) | register record: asset tag, state, location, assigned user, purchase date |

**Laptop or not**: chassis type (Intune → PDQ → Xensam → Freshservice asset type), then model name (Latitude, ThinkPad…), then AD OU, then hostname pattern. Servers/VMs are dropped; anything with no evidence shows as *unknown*.
**Who**: most recent logged-on user from the agents, with the register/Intune assigned user alongside. **Where**: register location → user's AD office → Xensam → IP subnet → AD OU.
**Status**: Active (any tool saw it in 30 days), Stale (30–90), Dormant (90+), Not seen (register only).

## CABI specifics (from the PDQ check, 21 Nov 2026)
- PDQ API: 560 devices; fields `name`, `serialNumber` (= Dell service tag), `manufacturer`, `model`, `chassis` (Notebook/Desktop/Other/Rack Mount), `lastUser`, `lastSeenAt`; `includes=activeDirectory,networking` adds the AD OU, AD description ("Ruth Douglas, Wallingford") and internal IP. **No warranty fields.**
- Hostnames follow `<site>-<service tag>-L` (laptop) / `-D` (desktop). The collector uses the `-L`/`-D` suffix to classify, the prefix as a last-resort location, and flags laptops whose name doesn't follow the pattern or whose tag doesn't match the serial.
- Lenovo models come through as machine types (20VX…, 21AH…) – age is estimated from the machine-type prefix (±1 year).

## Xensam (checked 21 Nov 2026)
- Xupervisor 'Computers' list: 664 non-archived computers (618 active), **489 active laptops** (`is_portable`), and **warranty start/end dates for 487 of them** – Xensam pulls these from Dell/Lenovo itself, so this is the main age source (warranty start ≈ ship date).
- Also gives the site (`org_name`: Wallingford, Pakistan, Switzerland… – 'Africa'/'CABI' are regions, so the hostname prefix is used for those), primary user email and last logged-on user.
- API: DreamFactory at `https://cabiapi.xupervisor.com:444/api/v2/…` – Xensam support must enable it and allow our IP. Until then use a Computers export (`XENSAM_CSV`).
- Combined PDQ + Xensam test: 516 laptops (464 active); 453 active in both; 59 laptops only Xensam knows (mostly stale/dormant); 7 Xensam duplicates (laptops renamed HQ-/UK-).

## Age and replacement
Dell service tags and Lenovo serials don't contain the build date, so age comes from (best first):
1. **Xensam warranty start date** (~99% of active laptops). Then **PDQ Connect warranty data** if added – ship date or warranty start (and warranty end), read from the PDQ device API, from PDQ custom fields named like *Warranty end* / *Ship date*, or from a PDQ report export (`PDQ_WARRANTY_CSV` in `pdq.env`).
2. *Optional* Dell TechDirect / Lenovo warranty APIs for anything PDQ has no date for (`dell.env`, `lenovo.env`; cached on a PVC).
3. Freshservice acquisition date.
4. **Estimated from model** – e.g. Latitude 5420 → 2021, 7490 → 2018, ThinkPad T14 Gen 2 → 2021, X1 Carbon Gen 9 → 2021.
5. PDQ warranty end minus `WARRANTY_TERM_YEARS` (default 3), then first seen (AD created / Intune enrolled).

The dashboard shows the age bands, "older than policy" (`REPLACE_YEARS`, default 5), how many are due in the next 12 months, and a quarterly replacement forecast for the next 5 years.

## Install (kubernetes-master-01)
1. Copy the new env files from `env-examples/` into `~/.config/cabi/` and fill them in (ad, pdq, xensam, freshservice; dell/lenovo/laptops optional).
2. FortiGate: allow K8s-Nodes 10.10.4.0/24 → domain controllers TCP 636 (LDAPS).
3. `~/scripts/install-laptop-collector.sh --discover` – prints each source's record count and field names. If PDQ or Xensam show different field names than the script expects, add them to the `pick(...)` list for that source.
4. `~/scripts/install-laptop-collector.sh` – installs the hourly CronJob (minute 17) and runs it once.
5. Import `laptop-estate-dashboard.json` into folder **3. Infrastructure** (uid `cabi-laptops`).

Local test without the cluster: `python3 laptop-estate.py --debug --csv estate.csv` (with `CRED_DIR=~/.config/cabi`) writes the full joined list to CSV for Excel.

## Required agents
Every laptop must have **Trend XDR, PDQ, FortiClient and Heimdal** (`REQUIRED_AGENTS=trend,pdq,ems,heimdal` in laptops.env; Heimdal reuses heimdal.env). For each laptop in use each agent is
OK (checked in within 30 days), Silent (in the console but quiet), Missing (not in that console) or Unknown (console not read this run).
The dashboard shows a donut of gap combinations, one donut per agent, an 'in one console, missing from another' table, and the list of laptops to fix.

## Helpdesk section (bottom of the dashboard)
The standard: Windows 11 24H2+ (`MIN_WIN_BUILD=26100`), Trend XDR, FortiClient (current, AV on), PDQ agent, Freshservice record, domain joined,
standard name. Every laptop gets a list of actions with a priority (P1 security, P2 agents/management, P3 records, P4 tidy-up), shown as a worklist
with a how-to panel. 'Aligned' = laptop in use with no P1-P3 actions.

## Windows compliance (laptop dashboard)
- Edition-aware support: Enterprise/Education 24H2, 25H2, 26H2 supported; Pro needs 25H2/26H2 (Pro 24H2 ended 13 Oct 2026, Enterprise 23H2 ended 10 Nov 2026).
  New releases: add `WIN_EOS_EXTRA=<build>=<ent date>/<pro date>` to laptops.env.
- Monthly patch level from PDQ's build revision (UBR). 24H2/25H2/26H2 share one servicing branch. 'This month' = newest update held by 3+ laptops;
  one behind = due within 14 days (P2); two or more behind = over the Cyber Essentials 14-day limit (P1). Reboot pending 7d+ from PDQ.

## Cyber Essentials Plus dashboard (cyber-essentials-dashboard.json, uid cabi-cyber-essentials)
Built by build_ce_dashboard.py from data already collected (laptops, FortiGate, Nessus, windows_exporter, EMS, Trend, Microsoft, AD, failed logins).
Five control tiles (items failing now), scope, then detail per control and the manual evidence list. MFA coverage is not collected yet
(needs an Entra collector with AuditLog.Read.All + UserAuthenticationMethod.Read.All).

## Using it next week
- **Laptops in use** = the real number. The *Each tool's view* table explains why each tool's count differs (desktops/servers in its records, duplicates, laptops it's missing).
- Issue drop-down lists the laptops behind each problem: not in register, register-only, lost (register says in use, nothing seen 90d), missing FortiClient/Trend, leaver's account disabled, named differently between tools, out of warranty, older than policy.
- Table menu → Inspect → Data → Download CSV for the full list.
