# Turn on Secret encryption at rest - on-prem cluster (kubeadm)

Checked 9 Nov 2026: `--encryption-provider-config` NOT set, so Secrets sit in etcd (and in every etcd snapshot) only base64-encoded.
Provider: `secretbox` (local key, recommended over aescbc). Do it in a quiet window - the API server restarts (~1 min, running pods are not affected).

## 0. Before you start
```bash
kubectl get nodes -l node-role.kubernetes.io/control-plane     # every node listed needs steps 2-3, with the SAME key
```
Take a fresh etcd snapshot (your normal backup job) and note where it is.

## 1. Create the key and config (on kubernetes-master-01)
```bash
sudo mkdir -p /etc/kubernetes/enc && sudo chmod 700 /etc/kubernetes/enc
KEY=$(head -c 32 /dev/urandom | base64)
sudo tee /etc/kubernetes/enc/encryption-config.yaml >/dev/null <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - secretbox:
          keys:
            - name: key1
              secret: $KEY
      - identity: {}
EOF
unset KEY
sudo chmod 600 /etc/kubernetes/enc/encryption-config.yaml
```
**Store a copy of this file in the password vault NOW.** Without it, a restored etcd backup has unreadable Secrets. Never keep it next to the etcd snapshots.

## 2. Point the API server at it
Back up the manifest OUTSIDE the manifests folder (kubelet runs every file in that folder):
```bash
sudo cp /etc/kubernetes/manifests/kube-apiserver.yaml /root/kube-apiserver.yaml.bak-$(date +%F)
sudo nano /etc/kubernetes/manifests/kube-apiserver.yaml
```
Add three things:
```yaml
spec:
  containers:
  - command:
    - kube-apiserver
    - --encryption-provider-config=/etc/kubernetes/enc/encryption-config.yaml   # add with the other flags
    ...
    volumeMounts:
    - name: enc                                     # add
      mountPath: /etc/kubernetes/enc
      readOnly: true
  volumes:
  - name: enc                                       # add
    hostPath:
      path: /etc/kubernetes/enc
      type: DirectoryOrCreate
```
Save. kubelet restarts the API server by itself. Wait, then check:
```bash
sleep 60; kubectl get --raw='/readyz?verbose' | tail -3        # "readyz check passed"
sudo crictl ps | grep kube-apiserver                           # running, recent start time
```
**Rollback** if it doesn't come back within ~3 minutes:
```bash
sudo cp /root/kube-apiserver.yaml.bak-<date> /etc/kubernetes/manifests/kube-apiserver.yaml
sudo crictl logs $(sudo crictl ps -a --name kube-apiserver -q | head -1) 2>&1 | tail -20   # see why
```

## 3. Make it survive kubeadm upgrades (important before the 1.35 upgrade)
`kubeadm upgrade` rewrites the manifest from the kubeadm-config ConfigMap. If the flag isn't there too, the upgrade silently drops it and the API server can no longer read the encrypted Secrets.
```bash
kubectl -n kube-system edit configmap kubeadm-config
```
Under `ClusterConfiguration` > `apiServer:` add (v1beta4 format - check `apiVersion:` at the top; v1beta3 uses `extraArgs:` as a map `encryption-provider-config: /etc/...`):
```yaml
apiServer:
  extraArgs:
  - name: encryption-provider-config
    value: /etc/kubernetes/enc/encryption-config.yaml
  extraVolumes:
  - name: enc
    hostPath: /etc/kubernetes/enc
    mountPath: /etc/kubernetes/enc
    readOnly: true
    pathType: DirectoryOrCreate
```

## 4. Encrypt the Secrets that already exist
Only Secrets written from now on are encrypted, so rewrite them all:
```bash
kubectl get secrets -A -o json | kubectl replace -f - >/dev/null && echo rewritten
```

## 5. Prove it
```bash
kubectl -n kube-system exec etcd-kubernetes-master-01 -- etcdctl \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key \
  get /registry/secrets/monitoring/cabi-collector-creds | head -c 200 | od -c | head -5
```
Expect `k8s:enc:secretbox:v1:key1:` followed by unreadable bytes. Before the change you'd see `k8s` + readable `WUG_PASSWORD=...`.
`kubectl -n monitoring get secret cabi-collector-creds` still works normally (the API server decrypts it).

## Notes
- Etcd snapshots taken from now on hold encrypted Secrets; older snapshots still hold them in the clear - delete old ones once a new snapshot exists.
- Key rotation later: add `key2` first in the list, restart the API server, rerun step 4, then remove `key1`.
- This does not stop cluster admins (kubectl get secret); it protects etcd data and backups.
