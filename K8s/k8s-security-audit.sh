#!/usr/bin/env bash
# k8s-security-audit.sh - READ-ONLY security evidence collector, CABI on-prem Kubernetes
#
# Run on kubernetes-master-01 as `its`:
#     bash k8s-security-audit.sh                 # everything (needs internet for scanners)
#     bash k8s-security-audit.sh --no-scanners   # skip kube-bench + Kubescape
#     options: --no-kube-bench  --no-kubescape  --no-ssh
#
# What it changes: NOTHING on the cluster except a temporary namespace
# `kube-bench-audit` (one short-lived Job per node, deleted at the end).
# Tools are downloaded to ~/k8s-audit-tools. Secret VALUES are never collected:
# Secrets/ConfigMaps are metadata + key names only; env values and
# password-like args are redacted before anything is written to disk.
#
# Output: ~/k8s-sec-audit-<timestamp>.tgz (chmod 600). Copy it to your PC, e.g.
#     scp its@kubernetes-master-01:~/k8s-sec-audit-*.tgz C:\scripts\K8s\
# then delete it from master-01. Treat it as CONFIDENTIAL (it maps the cluster).

set -uo pipefail
TS=$(date +%Y%m%d-%H%M)
NAME="k8s-sec-audit-$TS"
OUT="$HOME/$NAME"
TOOLS="$HOME/k8s-audit-tools"
RUN_KB=1; RUN_KS=1; RUN_SSH=1
for a in "$@"; do
  case $a in
    --no-scanners)  RUN_KB=0; RUN_KS=0 ;;
    --no-kube-bench) RUN_KB=0 ;;
    --no-kubescape) RUN_KS=0 ;;
    --no-ssh)       RUN_SSH=0 ;;
    -h|--help)      sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option $a"; exit 1 ;;
  esac
done

umask 077
mkdir -p "$OUT"/{cluster,controlplane,rbac,workloads,network,addons,host,probes,scanners} "$TOOLS"
LOG="$OUT/collector.log"
log(){ echo "[$(date +%T)] $*" | tee -a "$LOG"; }
# cap FILE 'shell command'  -> run, capture stdout+stderr and exit code
cap(){ local f=$1; shift; { echo "### $*"; eval "$*"; echo "### exit=$?"; } >"$f" 2>&1; }

# ---------------------------------------------------------------- preflight
command -v kubectl >/dev/null || { echo "kubectl not found"; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }
kubectl get --raw=/readyz >/dev/null 2>&1 || { echo "Cannot reach the API server with the current kubeconfig"; exit 1; }
log "Output: $OUT"
echo "sudo is used for read-only checks on this host (manifests, cert expiry, file permissions)."
if sudo -v; then SUDO=1; ( while true; do sudo -n true; sleep 50; done ) 2>/dev/null & KEEPALIVE=$!; else SUDO=0; log "WARN: no sudo - host checks on master-01 will be partial"; fi
trap '[ -n "${KEEPALIVE:-}" ] && kill $KEEPALIVE 2>/dev/null' EXIT

# ---------------------------------------------------------------- sanitiser
cat > "$TOOLS/sanitize.py" <<'PY'
import json, re, sys
mode = sys.argv[1]
SECRETISH = re.compile(r'(pass|pwd|secret|token|apikey|api_key|key|credential|connectionstring|conn_str|auth)', re.I)
CRED_IN_VALUE = re.compile(r'(://[^/\s:@]+:[^@\s]+@|password=|pwd=|accountkey=|sharedaccesskey=)', re.I)
ARG_RX = re.compile(r'(?i)((?:pass(?:word)?|pwd|token|secret|api[-_]?key|key)\s*[=:]\s*)(\S+)')
SAFE_ENV = {'CATTLE_SERVER','CATTLE_CLUSTER','CATTLE_FEATURES','KUBERNETES_SERVICE_HOST','POD_NAMESPACE','NODE_NAME','LOG_LEVEL','ASPNETCORE_ENVIRONMENT'}
def clean_meta(m):
    if not isinstance(m, dict): return
    m.pop('managedFields', None)
    a = m.get('annotations') or {}
    for k in list(a):
        if 'last-applied' in k or len(str(a[k])) > 2000:
            a[k] = '<removed>'
def walk(o):
    if isinstance(o, dict):
        if 'metadata' in o: clean_meta(o['metadata'])
        o.pop('caBundle', None)
        for k, v in list(o.items()):
            if k == 'env' and isinstance(v, list):
                for e in v:
                    if isinstance(e, dict) and 'value' in e:
                        val = str(e['value']); n = str(e.get('name',''))
                        e['_literal'] = True
                        e['_secretish_name'] = bool(SECRETISH.search(n))
                        e['_cred_in_value'] = bool(CRED_IN_VALUE.search(val))
                        e['_len'] = len(val)
                        if n not in SAFE_ENV: e['value'] = '<redacted>'
            elif k in ('args', 'command') and isinstance(v, list):
                o[k] = [ARG_RX.sub(r'\1<redacted>', s) if isinstance(s, str) else s for s in v]
            else:
                walk(v)
    elif isinstance(o, list):
        for i in o: walk(i)
d = json.load(sys.stdin)
items = d.get('items', [d]) if isinstance(d, dict) else d
if mode == 'secrets':
    out = []
    for s in items:
        md = s.get('metadata', {})
        out.append({'namespace': md.get('namespace'), 'name': md.get('name'), 'type': s.get('type'),
                    'created': md.get('creationTimestamp'),
                    'keys': sorted((s.get('data') or {}).keys()),
                    'sa': (md.get('annotations') or {}).get('kubernetes.io/service-account.name'),
                    'owner': [o.get('kind') + '/' + o.get('name') for o in md.get('ownerReferences', [])],
                    'helm': (md.get('labels') or {}).get('owner') == 'helm'})
    json.dump(out, sys.stdout, indent=1)
elif mode == 'configmaps':
    out = []
    for c in items:
        md = c.get('metadata', {}); data = c.get('data') or {}
        out.append({'namespace': md.get('namespace'), 'name': md.get('name'),
                    'keys': sorted(data.keys()),
                    'secretish_keys': [k for k in data if SECRETISH.search(k) and k not in ('ca.crt',)],
                    'keys_with_cred_pattern': [k for k, v in data.items() if CRED_IN_VALUE.search(str(v))]})
    json.dump(out, sys.stdout, indent=1)
else:
    walk(d)
    json.dump(d, sys.stdout, indent=1)
PY
kj(){ local f=$1 mode=$2; shift 2
  kubectl get "$@" -o json 2>>"$LOG" | python3 "$TOOLS/sanitize.py" "$mode" > "$f" 2>>"$LOG" || log "WARN: $f failed"; }

# ---------------------------------------------------------------- 1 cluster
log "1/9 Cluster inventory"
cap "$OUT/cluster/version.txt"        'kubectl version -o yaml'
cap "$OUT/cluster/nodes-wide.txt"     'kubectl get nodes -o wide --show-labels'
kj  "$OUT/cluster/nodes.json" generic nodes
kj  "$OUT/cluster/namespaces.json" generic namespaces
cap "$OUT/cluster/api-resources.txt"  'kubectl api-resources -o wide'
cap "$OUT/cluster/crds.txt"           'kubectl get crd'
cap "$OUT/cluster/apiservices.txt"    'kubectl get apiservices'
cap "$OUT/cluster/helm.txt"           'helm version; echo; helm list -A --max 2000'
cap "$OUT/cluster/kube-system.txt"    'kubectl -n kube-system get ds,deploy,pods -o wide'

# ---------------------------------------------------------------- 2 control plane
log "2/9 Control plane configuration"
if [ $SUDO = 1 ]; then
  for f in /etc/kubernetes/manifests/*.yaml; do
    cap "$OUT/controlplane/flags-$(basename "$f" .yaml).txt" "sudo -n grep -E '^\s*- (--|kube-|etcd)' '$f'; sudo -n grep -A3 -E 'hostPath:' '$f' | grep path"
  done
  cap "$OUT/controlplane/cert-expiry.txt" 'sudo -n kubeadm certs check-expiration'
  cap "$OUT/controlplane/encryption-config.txt" 'sudo -n ls -la /etc/kubernetes/enc 2>&1; sudo -n grep -c encryption-provider-config /etc/kubernetes/manifests/kube-apiserver.yaml'
  cap "$OUT/controlplane/audit-policy.txt" 'sudo -n grep -E "audit" /etc/kubernetes/manifests/kube-apiserver.yaml; sudo -n ls -la /etc/kubernetes/audit* /var/log/kubernetes 2>&1'
fi
cap "$OUT/controlplane/kubeadm-config.txt" 'kubectl -n kube-system get cm kubeadm-config -o yaml | grep -v -E "^\s*(token|certificateKey):"'
cap "$OUT/controlplane/kube-proxy-config.txt" 'kubectl -n kube-system get cm kube-proxy -o jsonpath="{.data.config\.conf}"'
cap "$OUT/controlplane/readyz.txt" 'kubectl get --raw="/readyz?verbose"'
for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
  cap "$OUT/controlplane/kubelet-configz-$n.json" "kubectl get --raw /api/v1/nodes/$n/proxy/configz"
done

# ---------------------------------------------------------------- 3 rbac
log "3/9 RBAC and identities"
kj "$OUT/rbac/clusterroles.json" generic clusterroles
kj "$OUT/rbac/clusterrolebindings.json" generic clusterrolebindings
kj "$OUT/rbac/roles.json" generic roles -A
kj "$OUT/rbac/rolebindings.json" generic rolebindings -A
kj "$OUT/rbac/serviceaccounts.json" generic serviceaccounts -A
cap "$OUT/rbac/can-i-anonymous.txt"     'kubectl auth can-i --list --as=system:anonymous'
cap "$OUT/rbac/can-i-authenticated.txt" 'kubectl auth can-i --list --as=audit-probe-user --as-group=system:authenticated'
cap "$OUT/rbac/can-i-default-sa.txt"    'for ns in $(kubectl get ns -o jsonpath="{.items[*].metadata.name}"); do echo "== $ns"; kubectl auth can-i --list --as=system:serviceaccount:$ns:default 2>&1 | grep -v -E "selfsubject|^\s*\[/(api|apis|healthz|livez|readyz|version|openapi)" | tail -n +2; done'
cap "$OUT/rbac/csr.txt" 'kubectl get csr'
cap "$OUT/rbac/kubeconfig-users.txt" 'kubectl config view -o jsonpath="{range .users[*]}{.name}{\"\n\"}{end}"; kubectl config get-contexts'
cap "$OUT/rbac/admin-cert-subject.txt" 'kubectl config view --raw --minify -o jsonpath="{.users[0].user.client-certificate-data}" | base64 -d 2>/dev/null | openssl x509 -noout -subject -enddate'

# ---------------------------------------------------------------- 4 workloads
log "4/9 Workloads (env values redacted)"
kj "$OUT/workloads/pods.json" generic pods -A
kj "$OUT/workloads/deployments.json" generic deployments -A
kj "$OUT/workloads/daemonsets.json" generic daemonsets -A
kj "$OUT/workloads/statefulsets.json" generic statefulsets -A
kj "$OUT/workloads/cronjobs.json" generic cronjobs -A
kj "$OUT/workloads/secrets-meta.json" secrets secrets -A
kj "$OUT/workloads/configmaps-meta.json" configmaps configmaps -A
kj "$OUT/workloads/limitranges.json" generic limitranges -A
kj "$OUT/workloads/resourcequotas.json" generic resourcequotas -A
kj "$OUT/workloads/pdbs.json" generic pdb -A
cap "$OUT/workloads/images.txt" 'kubectl get pods -A -o jsonpath="{range .items[*]}{range .status.containerStatuses[*]}{.image}{\"\t\"}{.imageID}{\"\n\"}{end}{end}" | sort | uniq -c | sort -rn'

# ---------------------------------------------------------------- 5 network
log "5/9 Network exposure"
kj "$OUT/network/networkpolicies.json" generic networkpolicies -A
kj "$OUT/network/services.json" generic services -A
kj "$OUT/network/ingresses.json" generic ingresses -A
kj "$OUT/network/ingressclasses.json" generic ingressclasses
kj "$OUT/network/validatingwebhooks.json" generic validatingwebhookconfigurations
kj "$OUT/network/mutatingwebhooks.json" generic mutatingwebhookconfigurations
cap "$OUT/network/calico-policies.txt" 'kubectl get globalnetworkpolicies.crd.projectcalico.org,networkpolicies.crd.projectcalico.org -A 2>&1'
cap "$OUT/network/metallb.txt" 'kubectl get ipaddresspools,l2advertisements,bgpadvertisements -A 2>&1; kubectl -n metallb-system get cm -o name 2>&1'
for cm in $(kubectl get cm -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | grep -E 'ingress-nginx-controller$|nginx-configuration$|nginx-ingress-controller$'); do
  cap "$OUT/network/ingress-nginx-cm-${cm//\//_}.txt" "kubectl -n ${cm%%/*} get cm ${cm##*/} -o yaml"
done

# ---------------------------------------------------------------- 6 add-ons
log "6/9 Add-ons (Rancher, Longhorn, cert-manager, monitoring, dashboards)"
cap "$OUT/addons/rancher.txt" 'kubectl -n cattle-system get deploy,svc,ingress -o wide 2>&1; kubectl get settings.management.cattle.io server-version 2>&1; kubectl get clusterrolebinding -o name | grep -ci cattle'
cap "$OUT/addons/longhorn.txt" 'kubectl -n longhorn-system get deploy,ds,svc,ingress -o wide 2>&1; kubectl -n longhorn-system get settings.longhorn.io 2>&1 | head -80'
cap "$OUT/addons/cert-manager.txt" 'kubectl get clusterissuers,issuers -A -o wide 2>&1; kubectl get clusterissuers -o jsonpath="{range .items[*]}{.metadata.name}{\"\t\"}{.spec.acme.email}{\"\t\"}{.spec.acme.server}{\"\n\"}{end}" 2>&1'
cap "$OUT/addons/dashboards.txt" 'kubectl get svc,ingress -A 2>&1 | grep -i -E "dashboard|grafana|prometheus|alertmanager|longhorn|rabbit|seq|rancher|kibana|headlamp"'

# ---------------------------------------------------------------- 7 probes
log "7/9 Unauthenticated access probes (from master-01)"
API=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
{
  echo "API server: $API"
  for p in /version /api /api/v1/namespaces /apis /metrics; do
    printf '%-26s %s\n' "anon GET $p" "$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$API$p")"
  done
  echo
  echo "node              ip              kubelet-10250-/pods  kubelet-10255(ro)  etcd-2379-nocert  kube-proxy-10249"
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' |
  while read -r n ip; do
    k1=$(curl -sk -m 4 -o /dev/null -w '%{http_code}' "https://$ip:10250/pods")
    k2=$(curl -s  -m 4 -o /dev/null -w '%{http_code}' "http://$ip:10255/pods")
    e=$(curl -sk -m 4 -o /dev/null -w '%{http_code}' "https://$ip:2379/version" 2>/dev/null)
    kp=$(curl -s -m 4 -o /dev/null -w '%{http_code}' "http://$ip:10249/metrics")
    printf '%-17s %-15s %-20s %-18s %-17s %s\n' "$n" "$ip" "$k1" "$k2" "$e" "$kp"
  done
  echo "(000 = closed/refused/TLS rejected = good. 401/403 = auth enforced. 200 = OPEN.)"
  echo
  echo "Longhorn API/UI without auth (ClusterIP from host):"
  LH=$(kubectl -n longhorn-system get svc longhorn-frontend -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [ -n "$LH" ] && echo "longhorn-frontend $LH -> $(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$LH/v1/volumes")"
  LB=$(kubectl -n longhorn-system get svc longhorn-backend -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [ -n "$LB" ] && echo "longhorn-backend  $LB -> $(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$LB:9500/v1/volumes")"
} > "$OUT/probes/unauth-probes.txt" 2>&1

# ---------------------------------------------------------------- 8 hosts
log "8/9 Host checks (master-01 locally, other nodes over SSH)"
cat > "$TOOLS/hostcheck.sh" <<'HC'
S(){ if sudo -n true 2>/dev/null; then sudo -n "$@"; else echo "(skipped, needs sudo: $*)"; fi; }
sec(){ echo; echo "=== $* ==="; }
sec host;    hostname; date -u; uptime
sec os;      . /etc/os-release; echo "$PRETTY_NAME"; uname -r
sec versions; kubelet --version 2>&1; containerd --version 2>&1; runc --version 2>&1 | head -1; crictl --version 2>&1; kubeadm version -o short 2>&1
sec updates
  U=$(apt list --upgradable 2>/dev/null | tail -n +2)
  echo "upgradable: $(printf '%s\n' "$U" | grep -c .)  security: $(printf '%s\n' "$U" | grep -c -- '-security')"
  printf '%s\n' "$U" | grep -- '-security' | cut -d/ -f1 | head -60 | tr '\n' ' '; echo
  [ -f /var/run/reboot-required ] && { echo "REBOOT REQUIRED:"; cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' '; echo; }
  echo "held:"; apt-mark showhold
  echo "unattended-upgrades: $(dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null) / $(systemctl is-enabled unattended-upgrades 2>&1)"; cat /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null
  echo "last apt history:"; ls -l --time-style=+%F /var/log/apt/history.log 2>/dev/null
sec sshd
  if sudo -n true 2>/dev/null; then sudo -n sshd -T 2>/dev/null | grep -Ei '^(permitrootlogin|passwordauthentication|pubkeyauthentication|kbdinteractiveauthentication|permitemptypasswords|x11forwarding|maxauthtries|allowusers|allowgroups|denyusers|clientaliveinterval|logingracetime|ciphers|macs|kexalgorithms) '
  else grep -Ehv '^\s*(#|$)' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null; fi
sec firewall; S ufw status verbose 2>&1 | head -30; echo "firewalld: $(systemctl is-active firewalld 2>&1)"
sec listening; S ss -tlnp 2>/dev/null || ss -tln
sec accounts
  echo "uid0: $(awk -F: '$3==0{print $1}' /etc/passwd | tr '\n' ' ')"
  echo "login shells:"; awk -F: '$7 !~ /(nologin|false|sync|halt|shutdown)$/ {print "  "$1" uid="$3" "$7}' /etc/passwd
  echo "sudo/admin groups: $(getent group sudo admin wheel | tr '\n' ' ')"
  echo "sudoers NOPASSWD:"; S grep -rhE 'NOPASSWD' /etc/sudoers /etc/sudoers.d 2>/dev/null
  echo "password status:"; S passwd -S -a 2>/dev/null | awk '$2=="P"{print "  "$1" "$2" changed="$3}'
  echo "my sudo:"; sudo -n -l 2>&1 | tail -8
sec authorized_keys
  for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    echo "-- $f"
    S cat "$f" 2>/dev/null | grep -E '(^|\s)(ssh-|ecdsa-|sk-)' | while read -r l; do echo "$l" | ssh-keygen -lf - 2>/dev/null | sed 's/^/   /'; done
  done
sec hardening
  echo "apparmor: $(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)"; S aa-status 2>/dev/null | head -3
  echo "auditd: $(systemctl is-active auditd 2>&1)"
  echo "swap: $(swapon --show --noheadings | wc -l) devices"
  timedatectl 2>/dev/null | grep -Ei 'synchronized|NTP service'
  sysctl kernel.kptr_restrict kernel.dmesg_restrict kernel.unprivileged_bpf_disabled net.ipv4.conf.all.send_redirects net.ipv4.conf.all.accept_redirects 2>/dev/null
sec k8s-file-perms
  S stat -c '%a %U:%G %n' /etc/kubernetes /etc/kubernetes/*.conf /etc/kubernetes/manifests/* /etc/kubernetes/pki /etc/kubernetes/pki/*.key /etc/kubernetes/pki/etcd/*.key /var/lib/kubelet/config.yaml /var/lib/kubelet/pki/*.pem /var/lib/etcd /etc/kubernetes/enc /etc/kubernetes/enc/* 2>/dev/null
sec backups-and-kubeconfigs
  S ls -la /var/backups/k8s 2>/dev/null | head -40; S stat -c '%a %U:%G %n' /var/backups/k8s 2>/dev/null
  S find /root /home -maxdepth 3 \( -path '*/.kube/config' -o -name 'admin.conf' -o -name '*.kubeconfig' \) -exec stat -c '%a %U:%G %n' {} \; 2>/dev/null
  S find / -xdev -maxdepth 4 \( -name 'snapshot*.db' -o -name 'pki-*.tgz' \) -exec stat -c '%a %U:%G %s %n' {} \; 2>/dev/null | head -40
sec cron; ls /etc/cron.d 2>/dev/null; crontab -l 2>/dev/null | grep -v '^#'
HC
cap "$OUT/host/$(hostname).txt" "bash '$TOOLS/hostcheck.sh'"
if [ $RUN_SSH = 1 ]; then
  for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    [ "$n" = "$(hostname)" ] && continue
    cap "$OUT/host/$n.txt" "timeout 120 ssh -o BatchMode=yes -o ConnectTimeout=6 $n 'bash -s' < '$TOOLS/hostcheck.sh'"
  done
fi

# ---------------------------------------------------------------- 9 scanners
log "9/9 Scanners"
gh_asset(){ # repo, python filter -> prints "tag url"
  curl -fsSL -m 30 "https://api.github.com/repos/$1/releases/latest" | python3 -c '
import json,sys,re
r=json.load(sys.stdin); bad=re.compile(r"(sha256|sbom|\.sig|\.pem|\.json|arm|darwin|windows|macos|\.txt|checksums|\.deb|\.rpm|\.apk)",re.I)
c=[a["browser_download_url"] for a in r.get("assets",[]) if re.search(r"(linux|ubuntu)",a["name"],re.I) and re.search(r"(amd64|x86_64|latest)",a["name"],re.I) and not bad.search(a["name"])]
c.sort(key=lambda u:(not u.endswith(".tar.gz"),len(u)))
print(r.get("tag_name",""), c[0] if c else "")'
}

if [ $RUN_KB = 1 ]; then
  read -r KBTAG _ < <(gh_asset aquasecurity/kube-bench 2>>"$LOG") ; KBTAG=${KBTAG:-latest}
  log "kube-bench image tag: $KBTAG (one Job per node in namespace kube-bench-audit)"
  kubectl create ns kube-bench-audit >/dev/null 2>&1
  kubectl label ns kube-bench-audit pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
  for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    cat <<EOF | kubectl apply -f - >>"$LOG" 2>&1
apiVersion: batch/v1
kind: Job
metadata: {name: "kb-$n", namespace: kube-bench-audit}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 600
  template:
    spec:
      nodeName: "$n"
      hostPID: true
      restartPolicy: Never
      tolerations: [{operator: Exists}]
      containers:
      - name: kube-bench
        image: docker.io/aquasec/kube-bench:$KBTAG
        command: ["/bin/sh","-c"]
        args:
        - |
          kube-bench run --json > /tmp/o.json 2>/tmp/e.txt || { B=\$(ls /opt/kube-bench/cfg | grep '^cis-1' | sort -V | tail -1); echo "auto-detect failed, using \$B" >> /tmp/e.txt; kube-bench run --json --benchmark \$B > /tmp/o.json 2>>/tmp/e.txt; }
          echo '===KB-JSON==='; cat /tmp/o.json; echo; echo '===KB-STDERR==='; tail -20 /tmp/e.txt
        volumeMounts:
        - {name: var-lib-etcd, mountPath: /var/lib/etcd, readOnly: true}
        - {name: var-lib-kubelet, mountPath: /var/lib/kubelet, readOnly: true}
        - {name: etc-systemd, mountPath: /etc/systemd, readOnly: true}
        - {name: lib-systemd, mountPath: /lib/systemd/, readOnly: true}
        - {name: etc-kubernetes, mountPath: /etc/kubernetes, readOnly: true}
        - {name: usr-bin, mountPath: /usr/local/mount-from-host/bin, readOnly: true}
        - {name: etc-cni-netd, mountPath: /etc/cni/net.d/, readOnly: true}
        - {name: opt-cni-bin, mountPath: /opt/cni/bin/, readOnly: true}
      volumes:
      - {name: var-lib-etcd, hostPath: {path: /var/lib/etcd}}
      - {name: var-lib-kubelet, hostPath: {path: /var/lib/kubelet}}
      - {name: etc-systemd, hostPath: {path: /etc/systemd}}
      - {name: lib-systemd, hostPath: {path: /lib/systemd}}
      - {name: etc-kubernetes, hostPath: {path: /etc/kubernetes}}
      - {name: usr-bin, hostPath: {path: /usr/bin}}
      - {name: etc-cni-netd, hostPath: {path: /etc/cni/net.d/}}
      - {name: opt-cni-bin, hostPath: {path: /opt/cni/bin/}}
EOF
  done
  for i in $(seq 1 60); do   # up to 10 minutes
    left=$(kubectl -n kube-bench-audit get jobs -o jsonpath='{range .items[*]}{.status.succeeded}{.status.failed}{"\n"}{end}' | grep -c '^$')
    [ "$left" = 0 ] && break; sleep 10
  done
  for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    kubectl -n kube-bench-audit logs "job/kb-$n" > "$OUT/scanners/kube-bench-$n.txt" 2>&1
  done
  kubectl -n kube-bench-audit get jobs,pods -o wide > "$OUT/scanners/kube-bench-jobs.txt" 2>&1
  kubectl delete ns kube-bench-audit --wait=false >>"$LOG" 2>&1
  log "kube-bench done, namespace deleted"
fi

if [ $RUN_KS = 1 ]; then
  KS="$TOOLS/kubescape"
  if [ ! -x "$KS" ]; then
    read -r KSTAG KSURL < <(gh_asset kubescape/kubescape 2>>"$LOG")
    if [ -n "${KSURL:-}" ]; then
      log "Downloading Kubescape $KSTAG"
      if [[ $KSURL == *.tar.gz ]]; then
        mkdir -p "$TOOLS/ks" && curl -fsSL -m 180 "$KSURL" | tar xz -C "$TOOLS/ks" && mv "$(find "$TOOLS/ks" -type f -name 'kubescape*' | head -1)" "$KS"
      else curl -fsSL -m 180 -o "$KS" "$KSURL"; fi
      chmod +x "$KS" 2>/dev/null
    fi
  fi
  if [ -x "$KS" ]; then
    "$KS" version > "$OUT/scanners/kubescape-version.txt" 2>&1
    log "Kubescape: NSA + MITRE + CIS (several minutes)"
    "$KS" scan framework nsa,mitre --format json --output "$OUT/scanners/kubescape-nsa-mitre.json" >"$OUT/scanners/kubescape-nsa-mitre.log" 2>&1 || log "WARN: kubescape nsa/mitre scan failed (see log)"
    "$KS" scan framework nsa,mitre > "$OUT/scanners/kubescape-nsa-mitre-summary.txt" 2>&1
    CIS=$("$KS" list frameworks 2>/dev/null | grep -oE 'cis-v1\.[0-9.]+' | sort -V | tail -1)
    [ -n "$CIS" ] && "$KS" scan framework "$CIS" --format json --output "$OUT/scanners/kubescape-$CIS.json" >"$OUT/scanners/kubescape-cis.log" 2>&1
  else
    log "WARN: Kubescape not available (no internet to GitHub?) - skipped"
  fi
fi

# ---------------------------------------------------------------- package
grep -rl -E 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY' "$OUT" > "$OUT/LEAK-CHECK.txt" 2>/dev/null && log "WARN: private key text found in output - see LEAK-CHECK.txt, review before sharing"
find "$OUT" -type f -printf '%s\t%P\n' | sort -k2 > "$OUT/MANIFEST.txt"
tar czf "$HOME/$NAME.tgz" -C "$HOME" "$NAME" && chmod 600 "$HOME/$NAME.tgz"
log "DONE: $HOME/$NAME.tgz ($(du -h "$HOME/$NAME.tgz" | cut -f1))"
echo
echo "Copy to your PC (PowerShell):  scp its@$(hostname):~/$NAME.tgz C:\\scripts\\K8s\\"
echo "Then remove from master-01:    rm -rf ~/$NAME ~/$NAME.tgz"
