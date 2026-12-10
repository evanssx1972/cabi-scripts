import json
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
J='job="aws"'
def stat(i,title,expr,x,y,w,steps,desc,unit="none",dec=0,nov="-",maps=None):
    return {"id":i,"type":"stat","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":4},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":nov,"mappings":maps or [],"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps}},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value","justifyMode":"center","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}}
def table(i,title,targets,x,y,w,h,desc,order,rename,ov,sort,nov="Nothing to show"):
    return {"id":i,"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+k),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for k,e in enumerate(targets)],
      "transformations":([{"id":"merge","options":{}}] if len(targets)>1 else [])+[{"id":"filterFieldsByName","options":{"include":{"names":order}}},
         {"id":"organize","options":{"renameByName":rename,"indexByName":{k:n for n,k in enumerate(order)}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort,"footer":{"show":False}},
      "fieldConfig":{"defaults":{"custom":{"align":"left","filterable":True},"noValue":nov},"overrides":ov}}
def col(n,p): return {"matcher":{"id":"byName","options":n},"properties":p}
row=lambda i,t,y: {"id":i,"type":"row","title":t,"collapsed":False,"gridPos":{"x":0,"y":y,"w":24,"h":1},"panels":[]}
AGE=f'(time() - max by (region, volume_id) (aws_ebs_snapshot_latest_timestamp{{{J}}})) / 3600'
TAGGED=f'max by (region, volume_id) (aws_ebs_volume_info{{{J},backup_tag!=""}})'
# ---------------- Backups dashboard: AWS section (ids 1201-1220)
B=[row(1201,"AWS - EBS snapshots (Juno-Compendium and other EC2 servers)",0),
 stat(1202,"Disks tagged for backup",f'count({TAGGED}) or vector(0)',0,1,4,[{"color":"blue","value":None}],"AWS disks with a Backup tag (the snapshot policy picks these up)."),
 stat(1203,"Backed up in last 26h",f'count(({AGE}) < 26 and on (region, volume_id) {TAGGED}) or vector(0)',4,1,4,[{"color":"blue","value":None}],"Tagged disks with a completed snapshot in the last 26 hours."),
 stat(1204,"Oldest latest snapshot",f'max(({AGE}) and on (region, volume_id) {TAGGED})',8,1,4,[{"color":"green","value":None},{"color":"orange","value":26},{"color":"red","value":50}],"Hours since the latest snapshot of the worst tagged disk. Daily policy at 01:00 UTC, so normally under 24.",unit="h",dec=1),
 stat(1205,"Snapshot policies enabled",f'sum(aws_dlm_policy_enabled{{{J}}}) / count(aws_dlm_policy_enabled{{{J}}})',12,1,4,[{"color":"red","value":None},{"color":"green","value":1}],"Data Lifecycle Manager policies that are enabled.",unit="percentunit"),
 stat(1206,"Recycle Bin keeps",f'max(aws_rbin_rule_retention_days{{{J}}})',16,1,4,[{"color":"red","value":None},{"color":"green","value":1}],"Days a deleted or expired snapshot can still be recovered from the Recycle Bin.",unit="d",nov="no rule"),
 stat(1207,"AWS data age",f'time() - max(aws_collector_last_run_timestamp{{{J}}})',20,1,4,[{"color":"green","value":None},{"color":"orange","value":1800},{"color":"red","value":3600}],"How long ago the AWS collector last ran (every 15 minutes).",unit="s",nov="no data"),
 table(1208,"AWS disks and their snapshots",[f'max by (region, volume_id, instance_id, device, backup_tag) (aws_ebs_volume_info{{{J}}})',
   f'max by (region, volume_id) (aws_ebs_snapshot_latest_timestamp{{{J}}}) * 1000',f'max by (region, volume_id) (aws_ebs_snapshot_count{{{J}}})',
   f'max by (instance_id, name) (aws_ec2_instance_info{{{J}}})'],0,5,24,7,
   "Every EBS disk: which server, its Backup tag, size, the latest completed snapshot and how many are kept. A tagged disk without a recent snapshot is not backed up.",
   ["name","instance_id","volume_id","device","backup_tag","Value #A","Value #B","Value #C","region"],
   {"name":"Server","instance_id":"Instance","volume_id":"Disk","device":"Device","backup_tag":"Backup tag","Value #A":"Size","Value #B":"Latest snapshot","Value #C":"Snapshots kept","region":"Region"},
   [col("Size",[{"id":"unit","value":"decgbytes"}]),col("Latest snapshot",[{"id":"unit","value":"dateTimeFromNow"}]),col("Backup tag",[{"id":"noValue","value":"none - not backed up"}])],
   [{"displayName":"Server","desc":False}])]
json.dump(B,open('aws-backup-panels.json','w'),indent=1)
# ---------------- Server Estate: AWS servers (ids 1301-1310)
S=[row(1301,"AWS servers (EC2)",0),
 stat(1302,"AWS servers",f'count(aws_ec2_instance_info{{{J}}}) or vector(0)',0,1,4,[{"color":"blue","value":None}],"EC2 instances in the monitored AWS account and regions."),
 stat(1303,"Running now",f'sum(aws_ec2_instance_running{{{J}}}) or vector(0)',4,1,4,[{"color":"blue","value":None}],"EC2 instances running right now (GPU servers cost about $1/hour while running)."),
 stat(1304,"Running over 24h",f'count((time() - aws_ec2_running_since_timestamp{{{J}}}) > 86400) or vector(0)',8,1,4,[{"color":"green","value":None},{"color":"orange","value":1}],"Instances running for more than a day - check they are meant to be."),
 stat(1305,"Disks not backed up",f'count(max by (region, volume_id) (aws_ebs_volume_info{{{J},backup_tag=""}})) or vector(0)',12,1,4,[{"color":"green","value":None},{"color":"orange","value":1}],"EBS disks without a Backup tag, so no snapshot policy covers them."),
 table(1306,"AWS servers",[f'aws_ec2_instance_info{{{J}}}',f'max by (instance_id) (aws_ec2_cpu_percent{{{J}}})',f'max by (instance_id) (aws_ec2_running_since_timestamp{{{J}}}) * 1000'],0,5,24,7,
   "EC2 servers with state, size, address, owner and cost code. Stopped is normal for servers started on demand (e.g. Juno-Compendium).",
   ["name","state","type","platform","region","az","public_ip","private_ip","owner","cost_code","Value #B","Value #C","instance_id"],
   {"name":"Server","state":"State","type":"Type","platform":"OS","region":"Region","az":"Zone","public_ip":"Public IP","private_ip":"Private IP","owner":"Owner","cost_code":"Cost code","Value #B":"CPU","Value #C":"Running since","instance_id":"Instance"},
   [col("State",[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"mappings","value":[{"type":"value","options":{"running":{"color":"green"},"stopped":{"color":"text"},"stopping":{"color":"orange"},"pending":{"color":"orange"},"terminated":{"color":"red"}}}]}]),
    col("CPU",[{"id":"unit","value":"percent"},{"id":"decimals","value":0}]),col("Running since",[{"id":"unit","value":"dateTimeFromNow"},{"id":"noValue","value":"-"}])],
   [{"displayName":"Server","desc":False}])]
json.dump(S,open('aws-server-panels.json','w'),indent=1)
print(len(B),len(S))
