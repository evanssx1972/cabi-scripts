"""Service management hub - helpdesk, work plan, estate, lifecycle. Audience: IT Operations and managers (folder '6. Service management')."""
from cabi_dash import Hub

HUB = Hub("cabi-hub-service", "Service management", folder="6. Service management", time="now-30d", refresh="5m", tags=["service-management", "helpdesk"],
          description="Service management hub: helpdesk, team work plan, laptop / server / contractor estate, software lifecycle. Built by publish_hubs.py - do not edit in Grafana.")
HUB.tab_from("Helpdesk", "cabi-freshservice", names={"cabi-freshservice": "Helpdesk tickets"})
HUB.tab_from("Work plan", "cabi-workplan", "cabi-workplan-engineer", names={"cabi-workplan": "Work plan", "cabi-workplan-engineer": "By engineer"})
HUB.tab_from("Estate", "cabi-laptops", "cabi-servers111", "cabi-contractors",
             names={"cabi-laptops": "Laptops", "cabi-servers111": "Servers", "cabi-contractors": "Contractor accounts"})
HUB.tab_from("Lifecycle", "cabi-software-eol", names={"cabi-software-eol": "Software end of life"})
