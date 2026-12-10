#!/usr/bin/env python3
"""Turns Chris Parker's Master Products workbook into cert-targets.csv - the list of websites whose HTTPS certificate
the cert collector checks (Certificates tab of the NOC hub).

   pip install openpyxl                      (once)
   python build_cert_targets.py "Master Products.xlsx"        -> writes cert-targets.csv next to this script

Where the targets come from:
  * Master List           - Live URL of every product whose Status is LIVE / Redirect / moved to cabi.org /
                            Temporarily Disabled (host name only; paths are ignored, so www.cabi.org/PRA-Tool -> www.cabi.org)
  * Domain names and SSL  - every domain we still hold (Status: Keeping until further notice, Redirect, Expiring)
Rows that are NOT checked are still written (check=no, with the reason) so the dashboard can list them:
  decommissioned / killed / transferred products, expired or transferred domains, and third-party services whose
  certificate is not ours (Google Play, Twitter, SharePoint, Ciphr...).
Re-run this whenever the workbook changes, then ./install-certs.sh --targets on the master."""
import csv, os, re, sys
from datetime import datetime
from urllib.parse import urlparse

try:
    import openpyxl
except ImportError:
    sys.exit("openpyxl is missing: pip install openpyxl")

SRC = sys.argv[1] if len(sys.argv) > 1 else "Master_Products.xlsx"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cert-targets.csv")

# products whose site we still serve
LIVE_STATUS = {"live": "Website", "temporariliy disabled": "Website", "temporarily disabled": "Website",
               "redirect": "Redirect", "moved to cabi.org": "Redirect"}
# hosts whose certificate belongs to someone else - nothing CABI can renew
THIRD_PARTY = [r"(^|\.)google\.com$", r"(^|\.)twitter\.com$", r"(^|\.)x\.com$", r"(^|\.)microsoft\.com$", r"\.sharepoint\.com$",
               r"(^|\.)bibliolive\.com$", r"\.ciphr-irecruit\.com$", r"\.ciphr\.com$", r"\.typepad\.com$"]
SECOND_LEVEL = {"co.uk", "org.uk", "ac.uk", "gov.uk", "com.au", "co.in", "co.za"}


def clean(v):
    return "" if v is None else str(v).replace("\xa0", " ").strip()


def day(v):
    if isinstance(v, datetime): return v.strftime("%Y-%m-%d")
    return ""


def host_of(u):
    u = clean(u)
    if not u or u.lower() in ("n/a", "link", "none", "tbd", "?"): return ""
    if "://" not in u: u = "https://" + u
    h = (urlparse(u).hostname or "").lower().rstrip(".")
    return h if re.fullmatch(r"[a-z0-9.-]+\.[a-z]{2,}", h) else ""


def domain_of(h):
    p = h.split(".")
    return ".".join(p[-3:]) if ".".join(p[-2:]) in SECOND_LEVEL else ".".join(p[-2:])


def third_party(h): return any(re.search(rx, h) for rx in THIRD_PARTY)


wb = openpyxl.load_workbook(SRC, data_only=True, read_only=True)
T = {}            # host -> record
RANK = {"Website": 3, "Redirect": 2, "Parked": 1}


def add(host, role, check, reason="", **kw):
    r = T.setdefault(host, {"host": host, "domain": domain_of(host), "role": role, "check": check, "reason": reason,
                            "products": [], "product_keys": [], "owner": "", "hosting": "", "supported_by": "",
                            "ssl_supplier": "", "ssl_process": "", "workbook_ssl_expiry": "", "workbook_domain_expiry": "",
                            "domain_status": ""})
    # a host we check wins over one we skip; a website wins over a redirect over a parked domain
    if check == "yes" and r["check"] == "no": r.update(check="yes", reason="", role=role)
    elif check == r["check"] and RANK.get(role, 0) > RANK.get(r["role"], 0): r["role"] = role
    for k, v in kw.items():
        if not v: continue
        if k in ("products", "product_keys"):
            if v not in r[k]: r[k].append(v)
        elif not r[k]: r[k] = v


# ---------------------------------------------------------------- Master List
ws = wb["Master List"]
rows = ws.iter_rows(values_only=True)
H = [clean(h) for h in next(rows)]
for row in rows:
    d = dict(zip(H, row))
    status = clean(d.get("Status")).lower()
    if not status and not clean(d.get("Product")): continue
    for u in re.split(r"[,\s]+", clean(d.get("Live URL"))):
        h = host_of(u)
        if not h: continue
        info = dict(products=clean(d.get("Product")), product_keys=clean(d.get("Product-Key")), owner=clean(d.get("Product Owner")),
                    hosting=clean(d.get("Website Hosting Location")), supported_by=clean(d.get("Supported by")).replace("\n", " "))
        if third_party(h):
            add(h, "Third party", "no", "third-party service - not our certificate", **info)
        elif status in LIVE_STATUS:
            add(h, LIVE_STATUS[status], "yes", **info)
        else:
            add(h, "Retired", "no", f"product status: {clean(d.get('Status')) or 'blank'}", **info)

# ---------------------------------------------------------------- Domain names and SSL
ws = wb["Domain names and SSL"]
rows = ws.iter_rows(values_only=True)
H = [clean(h) for h in next(rows)]
for row in rows:
    d = dict(zip(H, row))
    raw = clean(d.get("Active Domain Name"))
    if not raw: continue
    h = host_of(raw.split()[0].rstrip("*"))
    if not h: continue
    status = clean(d.get("Status"))
    purpose = clean(d.get("Purpose of domain name")).lower()
    info = dict(product_keys=clean(d.get("Product-Key")), owner=clean(d.get("Authoriser")), ssl_supplier=clean(d.get("SSL certificate supplied by?")),
                ssl_process=clean(d.get("SSL certificate process")), workbook_ssl_expiry=day(d.get("SSL certificate expiry date")),
                workbook_domain_expiry=day(d.get("Expires")), domain_status=status, hosting=clean(d.get("website Hosting")))
    sl = status.lower()
    if sl.startswith("keeping") or sl in ("redirect", "expiring"):
        role = "Parked" if "stop someone" in purpose else ("Redirect" if "redirect" in purpose or sl == "redirect" else "Website")
        add(h, role, "yes", **info)
    else:
        add(h, "Retired", "no", f"domain status: {status or 'blank'}", **info)

# a domain's renewal details also describe its subdomains (www.cabi.org gets cabi.org's SSL supplier and domain expiry)
for r in T.values():
    p = T.get(r["domain"])
    if p and p is not r:
        for k in ("ssl_supplier", "ssl_process", "workbook_domain_expiry", "domain_status"):
            r[k] = r[k] or p[k]

COLS = ["host", "check", "reason", "role", "domain", "products", "product_keys", "owner", "hosting", "supported_by",
        "ssl_supplier", "ssl_process", "workbook_ssl_expiry", "workbook_domain_expiry", "domain_status"]
with open(OUT, "w", newline="", encoding="utf-8") as f:
    w = csv.DictWriter(f, COLS)
    w.writeheader()
    for r in sorted(T.values(), key=lambda r: (r["check"] != "yes", r["domain"], r["host"])):
        w.writerow({**r, "products": "; ".join(r["products"]), "product_keys": "; ".join(r["product_keys"])})

chk = [r for r in T.values() if r["check"] == "yes"]
print(f"{len(T)} hosts in the workbook -> {OUT}")
print(f"  checked: {len(chk)}  (" + ", ".join(f"{k} {sum(r['role'] == k for r in chk)}" for k in ("Website", "Redirect", "Parked")) + ")")
print(f"  not checked: {len(T) - len(chk)}  (" + ", ".join(sorted({r['reason'].split(':')[0] for r in T.values() if r['check'] == 'no'})) + ")")
