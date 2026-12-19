#
# CABI Zabbix configuration - the data that Invoke-ZabbixConfig.ps1 applies.
# Edit this file, then re-run the script; every stage is safe to re-run.
# Regexes are PowerShell -match (case-insensitive). NameRules/EnvRules are tested against the
# host's SHORT name (domain and " _iOmart_" removed); SiteNameRules against the full host and
# visible names as well.
#
@{
    ZabbixUrl = 'http://10.10.5.54/api_jsonrpc.php'

    # ------------------------------------------------------------------ Groups
    HostGroups = @(
        'CABI/Servers/Windows'
        'CABI/Servers/Domain controllers'
        'CABI/Servers/Hyper-V hosts'
        'CABI/Servers/ESXi hosts'
        'CABI/Servers/SQL'
        'CABI/Servers/Kubernetes'
        'CABI/Servers/Linux'
        'CABI/Servers/Ping only'
        'CABI/Network/Firewalls'
        'CABI/Network/Switches'
        'CABI/Network/Wireless'
        'CABI/Network/WAN'
        'CABI/Network/Load balancers'
        'CABI/Network/Other'
        'CABI/Storage'
        'CABI/Security'
        'CABI/External'
        'CABI/Hardware/iDRAC'
        'CABI/Hardware/UPS'
        'CABI/Hardware/Other'
        'CABI/Other'
        'Site/HQ'
        'Site/UK'
        'Site/UK-iOmart'
        'Site/AS'
        'Site/CH'
        'Site/CN'
        'Site/GH'
        'Site/IN'
        'Site/KE'
        'Site/MY'
        'Site/PK'
        'Site/UG'
        'Site/ZM'
        'Site/Cloud'
        'Discovered/To review'
    )

    # ---------------------------------------------------------- Classification
    TemplateTypeMap = @{
        'Windows by Zabbix agent'        = 'CABI/Servers/Windows'
        'Windows by Zabbix agent active' = 'CABI/Servers/Windows'
        'CABI Windows server'            = 'CABI/Servers/Windows'
        'Linux by Zabbix agent'          = 'CABI/Servers/Linux'
        'Dell iDRAC by SNMP'             = 'CABI/Hardware/iDRAC'
    }

    # Regex on the groups the WUG import created
    ImportGroupMap = @(
        @{ Match = 'firewall|fortigate';   Group = 'CABI/Network/Firewalls' }
        @{ Match = 'switch';               Group = 'CABI/Network/Switches' }
        @{ Match = 'flowmon|router';       Group = 'CABI/Network/Other' }
        @{ Match = 'wifi|wireless|access point'; Group = 'CABI/Network/Wireless' }
        @{ Match = '\bSAN\b|\bNAS\b|storage'; Group = 'CABI/Storage' }
        @{ Match = '\bUPS';                Group = 'CABI/Hardware/UPS' }
        @{ Match = 'idrac';                Group = 'CABI/Hardware/iDRAC' }
    )

    # Every matching rule adds its group; the FIRST matching rule with a Role sets the role tag.
    NameRules = @(
        # out-of-band and hardware first, so "idrac-HQ-DC002" is not treated as a DC
        @{ Match = '^idrac';               Group = 'CABI/Hardware/iDRAC';             Role = 'oob' }
        @{ Match = '^cmc-';                Group = 'CABI/Hardware/iDRAC';             Role = 'oob' }
        @{ Match = '^apc';                 Group = 'CABI/Hardware/UPS';               Role = 'ups' }
        @{ Match = '^MOXA';                Group = 'CABI/Hardware/Other';             Role = 'serial' }
        # storage (incl. ESXi iSCSI interfaces, which also land in ESXi hosts below)
        @{ Match = 'SCv3020|EMC SAN|^UNITY|NAS\d|iSCSI'; Group = 'CABI/Storage';      Role = 'storage' }
        # network
        @{ Match = 'FortiGate WAN|Circuit Gateway|Internet (gateway )?VIP|^ext-sp-rt'; Group = 'CABI/Network/WAN'; Role = 'wan' }
        @{ Match = 'FortiGate|NSX Firewall|Meraki-MX|-MX\d';  Group = 'CABI/Network/Firewalls'; Role = 'firewall' }
        @{ Match = '-SW\d|_MS\d{3}|^IOM_'; Group = 'CABI/Network/Switches';           Role = 'switch' }   # IOM_ = FX2 chassis IO modules
        @{ Match = '^AP-\d|-AP\d|-AP-|^Cabi-ap|^CH-(First|Ground|Library)|^GH-(Conference|Lab|Martha)'; Group = 'CABI/Network/Wireless'; Role = 'ap' }
        @{ Match = '^lb-|CABILB|Jetnexus|NLB'; Group = 'CABI/Network/Load balancers'; Role = 'lb' }
        @{ Match = 'FlowMon|Cisco Meraki'; Group = 'CABI/Network/Other';              Role = 'network' }
        @{ Match = 'esvacloud';            Group = 'CABI/External';                   Role = 'external'; FullName = $true }   # FullName: match the whole host name, not just the part before the first dot
        # security tooling (owned by the security engineers)
        @{ Match = 'FAZ|TrendSG|nessus|-EMS\d'; Group = 'CABI/Security';              Role = 'security' }
        # servers (the (?!idrac) look-ahead keeps iDRACs named after their server out of these groups)
        @{ Match = '^(?!idrac).*(^|-)DC\d'; Group = 'CABI/Servers/Domain controllers'; Role = 'dc' }
        @{ Match = '^(?!idrac).*((^|-)HV\d|hvcluster)'; Group = 'CABI/Servers/Hyper-V hosts';      Role = 'hyperv' }
        @{ Match = '^(?!idrac)(?!.*iSCSI).*ESXi'; Group = 'CABI/Servers/ESXi hosts';         Role = 'esxi' }
        @{ Match = 'kubernetes|aks-nodepool'; Group = 'CABI/Servers/Kubernetes';      Role = 'k8s' }
        @{ Match = 'SQL|DB(\d|$)';         Group = 'CABI/Servers/SQL';                Role = 'sql' }
        @{ Match = '-EX\d';                Role = 'exchange' }
        @{ Match = 'VEEAM';                Role = 'backup' }
        @{ Match = 'NPS';                  Role = 'nps' }
        @{ Match = 'RDS|RDG';              Role = 'rds' }
        @{ Match = '(^|-)FS\d*$|^CABIFS|-FS\d'; Role = 'file' }
        @{ Match = 'PRINT|^UK-PS\d';       Role = 'print' }
        @{ Match = 'FTP';                  Role = 'ftp' }
        @{ Match = 'WEB';                  Role = 'web' }
        @{ Match = 'LIMS|EFEED|QMS|KOFAX|APP|EAPPS|(^|-)AS\d|(^|-)BS\d|GATEWAY|LISTEN|BUILD|ARCHIVE|DARCA|IMAGE|STORE|OEPROD|compendia|dataprep|Biolomics|-CT\d|ML\d|CKAN|CIPHR|Miseq|BIGW|spSingle|DesignStudio'; Role = 'app' }
    )

    # Site: first match wins; name rules before IP rules.
    SiteNameRules = @(
        @{ Match = '^Zabbix server$';      Site = 'HQ' }
        @{ Match = '^IO-|iomart';          Site = 'UK-iOmart' }
        @{ Match = '_Silwood_';            Site = 'AS' }       # Silwood Park, Ascot (same 10.11.5.x LAN as AS-DC001)
        @{ Match = '^Wallingford';         Site = 'HQ' }
        @{ Match = '^HQ[- ]';              Site = 'HQ' }
        @{ Match = '^(UK-|CABIUK-|UKDATA)'; Site = 'UK' }
        @{ Match = '^AS-';                 Site = 'AS' }
        @{ Match = '^(CH-|CH\d_|CHBAS_|CABICH-)'; Site = 'CH' }
        @{ Match = '^CN-';                 Site = 'CN' }
        @{ Match = '^GH-';                 Site = 'GH' }
        @{ Match = '^IN-';                 Site = 'IN' }
        @{ Match = '^(KE-|CABIKE-)';       Site = 'KE' }
        @{ Match = '^MY-';                 Site = 'MY' }
        @{ Match = '^(PK-|CABIPK-)';       Site = 'PK' }
        @{ Match = '^UG-';                 Site = 'UG' }
        @{ Match = '^ZM-';                 Site = 'ZM' }
        @{ Match = 'aks-nodepool|Kubernetes HTTP Monitor|esvacloud|^Cisco Meraki'; Site = 'Cloud' }
    )
    IOmartNameMarker = '_iOmart_'
    SiteIpRules = @(
        @{ Match = '^172\.2[05]\.';           Site = 'UK-iOmart' }
        @{ Match = '^10\.11\.5\.';            Site = 'AS' }
        @{ Match = '^192\.168\.13[01]\.';     Site = 'HQ' }      # SAN iSCSI networks
        @{ Match = '^192\.168\.16\.';         Site = 'KE' }
        @{ Match = '^192\.168\.20\.';         Site = 'CH' }
        @{ Match = '^192\.168\.24\.';         Site = 'IN' }
        @{ Match = '^192\.168\.(63|100)\.';   Site = 'ZM' }
        @{ Match = '^10\.1\.3[23]\.';         Site = 'Cloud' }   # AKS node subnet
        @{ Match = '^10\.10\.';               Site = 'HQ' }      # ASSUMPTION: 10.10.x.x is HQ - check the CSV
    )

    EnvRules = @(
        @{ Match = '(^|cabi|-|esxi)dev';   Env = 'dev' }
        @{ Match = 'stag';                 Env = 'staging' }
    )
    DefaultEnv = 'prod'

    # Hosts with a role but no type group (servers monitored by ping only) go here instead of CABI/Other
    RoleFallbackGroup = 'CABI/Servers/Ping only'

    SecurityOwnedGroups = @('CABI/Network/Firewalls', 'CABI/Security')

    # Remote sites over VPN/WAN: higher ping response threshold
    SiteHostMacros = @{
        'AS' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'CH' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'CN' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'GH' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'IN' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'KE' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'MY' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'PK' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'UG' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
        'ZM' = @{ '{$ICMP_RESPONSE_TIME_WARN}' = '0.4' }
    }

    # Per-host fixes: optional CSV next to this file (Host,AddGroups,Site,Env,Role,Owner)
    OverridesCsv = 'host-overrides.csv'

    # --------------------------------------------------------------- Templates
    TemplateGroup = 'Templates/CABI'
    WrapperTemplates = @(
        @{
            Name   = 'CABI Windows server'
            Base   = 'Windows by Zabbix agent'
            Macros = @{
                '{$VFS.FS.PUSED.MAX.WARN}' = '85'
                '{$VFS.FS.PUSED.MAX.CRIT}' = '95'
                '{$CPU.UTIL.CRIT}'         = '95'
                '{$MEMORY.UTIL.MAX}'       = '95'
            }
            ServiceExclusions = @(
                'gupdate', 'gupdatem', 'GoogleUpdater.*', 'edgeupdate', 'edgeupdatem',
                'MicrosoftEdgeElevationService', 'sppsvc', 'RemoteRegistry', 'MapsBroker',
                'CDPSvc', 'tiledatamodelsvc', 'WbioSrvc', 'clr_optimization_.*', 'ShellHWDetection',
                'BITS', 'TrustedInstaller', 'wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'sedsvc'
            )
            KeepWith = @('ICMP Ping')
        }
    )

    # ---------------------------------------------------------------- Ping only
    # Hosts matching any rule lose their SNMP templates and are monitored by ICMP Ping only.
    # A rule matches when ALL of its filled keys match: Site (site tag), Groups (any of), Match (name regex).
    PingOnlyRules = @(
        @{ Site = @('KE'); Groups = @('CABI/Network/Switches', 'CABI/Network/Wireless', 'CABI/Hardware/iDRAC') }
        # Meraki kit at every site could be: @{ Match = 'Meraki|_MS\d{3}|^AP-\d|-AP' }
    )

    # --------------------------------------------------------------- Discovery
    SnmpDiscoveryMacro = '{$SNMP_COMMUNITY}'
    DiscoveryRules = @(
        @{ Name = 'HQ servers'; IpRange = '10.10.5.1-254,10.10.4.1-254'; Interval = '1d'; MaxConcurrent = 10; Enabled = $true }
    )

    # --------------------------------------------------------------- Dashboard
    Dashboard = @{
        Name             = 'CABI - Operations'
        Columns          = 72
        IncludeHoneycomb = $false
        HoneycombItem    = 'FS *: Space: Used, in %'
    }
}
