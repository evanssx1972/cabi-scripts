"""Kubernetes and cloud hub - on-prem Kubernetes and AKS. Audience: platform team (folder '3. Kubernetes and cloud')."""
from cabi_dash import Hub

HUB = Hub("cabi-hub-k8s", "Kubernetes and cloud", folder="3. Kubernetes and cloud", time="now-24h", refresh="1m", tags=["kubernetes", "aks"],
          description="Kubernetes platform hub (on-prem cluster and AKS). Built by publish_hubs.py - do not edit in Grafana.")
HUB.annotate("releases", "deploys", "reboots", "critical")
HUB.tab_from("Overview", "cabi-k8s-health", names={"cabi-k8s-health": "Kubernetes health"})
HUB.tab_from("Map", "cabi-k8s-map", names={"cabi-k8s-map": "Infrastructure map"})
HUB.tab_from("On-prem", "k8s-maintenance", names={"k8s-maintenance": "Maintenance"})
HUB.tab_from("AKS", "cabi-aks-network-map", "cabi-aks-health", "cabi-aks-perf",
             names={"cabi-aks-network-map": "Network map", "cabi-aks-health": "Health", "cabi-aks-perf": "Performance"})
HUB.tab_from("Changes and upgrades", "cabi-aks-changes", "cabi-upgrade", names={"cabi-aks-changes": "Changes", "cabi-upgrade": "Upgrade readiness"})
