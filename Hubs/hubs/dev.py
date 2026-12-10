"""Developers hub - is my app OK, can I deploy. Audience: everyone incl. developers and anonymous viewers (folder '4. Developers')."""
from cabi_dash import Hub

HUB = Hub("cabi-hub-dev", "Developers", folder="4. Developers", time="now-24h", refresh="1m", tags=["developers", "apps"],
          description="Developer hub: app status, releases, jobs, traffic, queues, logs and websites. Built by publish_hubs.py - do not edit in Grafana.")
HUB.annotate("releases", "deploys")
HUB.tab_from("Status", "cabi-dev-status", names={"cabi-dev-status": "Developer status"})
HUB.tab_from("Releases and jobs", "cabi-releases", "cabi-jobs", names={"cabi-releases": "Releases", "cabi-jobs": "Jobs and CronJobs"})
HUB.tab_from("Traffic and queues", "cabi-nginx", "cabi-rabbitmq", names={"cabi-nginx": "NGINX", "cabi-rabbitmq": "RabbitMQ"})
HUB.tab_from("Logs", "cabi-seq", names={"cabi-seq": "Seq application logs"})
HUB.tab_from("Websites", "cabi-uptimerobot", names={"cabi-uptimerobot": "External uptime"})
HUB.tab_from("SQL Server", "cabi-sqlserver", names={"cabi-sqlserver": "SQL Server"})
HUB.tab_from("MarkLogic", "cabi-linux", names={"cabi-linux": "MarkLogic"})      # also on the NOC hub (Servers tab)
