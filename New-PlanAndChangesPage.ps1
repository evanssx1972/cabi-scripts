<#
.SYNOPSIS
  Builds the "IT Operations: Plan and Changes" SharePoint page in code (PnP PowerShell), so the layout
  can be recreated or tweaked by re-running the script instead of clicking through the editor.

.DESCRIPTION
  Creates a NEW page (default name Plan-and-Changes.aspx) so your hand-built page is left alone. When you
  are happy with it, point the left-hand menu at the new page and delete the old one, or run again with
  -PageName for the old name and -Replace to rebuild it in place.

  The page:
    Title area   banner image, page title, topic header "IT Operations"
    Section 1    headline and introduction (soft background)
    Section 2    quick links as buttons in a text block (Helpdesk, Planner, catalogue, roadmap, tech note)
    Section 3    Upcoming changes list (Open changes view), full width
    Section 4    Planned work list, full width
    Section 5    footer note (neutral background)

  Needs PnP.PowerShell 2.x or later and an Entra app for interactive sign-in (one-off, see -RegisterApp).

.EXAMPLE
  # one-off: create the PnP sign-in app (needs Global Admin or Application Administrator)
  .\New-PlanAndChangesPage.ps1 -RegisterApp
  # build the page, using the client ID the step above printed
  .\New-PlanAndChangesPage.ps1 -ClientId 00000000-0000-0000-0000-000000000000 -BannerPath .\plan-and-changes-banner.png
#>
[CmdletBinding()]
param(
    [string] $SiteUrl = 'https://cabi852.sharepoint.com/sites/SystemsEngineering',
    [string] $ClientId,
    [string] $PageName = 'Plan-and-Changes',
    [string] $PageTitle = 'IT Operations: Plan and Changes',
    [string] $TopicHeader = 'IT Operations',
    [string] $BannerPath,
    [string] $Headline = "What's happening in IT Infrastructure",
    [string] $Intro = 'Our planned work for the next three months and the change requests behind it, kept up to date from Planner and Freshservice every evening. Questions? Contact the IT Operations team.',
    [string] $HelpdeskUrl = 'https://helpdesk.cabi.org',
    [string] $PlannerUrl = '',
    [string] $CatalogueUrl = '',
    [string] $RoadmapUrl = '',
    [string] $TechNoteUrl = 'https://claude.ai/artifact/AE71dhyP2qS8JLZUMLpw2N',
    [string] $PlannedList = 'Planned work',
    [string] $PlannedView = 'In progress',
    [string] $ChangesList = 'Upcoming changes',
    [string] $ChangesView = 'Open',
    [switch] $ViewsOnly,   # only (re)create the Open / In progress / Closed views on the changes list
    [switch] $Replace,
    [switch] $RegisterApp,
    [string] $Tenant = 'cabi852.onmicrosoft.com'
)
$ErrorActionPreference = 'Stop'
Import-Module PnP.PowerShell

if ($RegisterApp) {
    # Creates an Entra app "PnP PowerShell (IT Ops)" with delegated SharePoint and Graph permissions and consents it.
    # The -Interactive switch was removed in newer PnP.PowerShell versions; it now signs in with a browser by default
    $reg = Get-Command Register-PnPEntraIDAppForInteractiveLogin
    $args2 = @{ ApplicationName = 'PnP PowerShell (IT Ops)'; Tenant = $Tenant }
    if ($reg.Parameters.ContainsKey('Interactive')) { $args2.Interactive = $true }
    Register-PnPEntraIDAppForInteractiveLogin @args2
    Write-Host 'Copy the client ID (AzureAppId) above and run this script again with -ClientId <id>.'
    return
}
if (-not $ClientId) { throw 'Add -ClientId (run with -RegisterApp once to create the sign-in app).' }

Connect-PnPOnline -Url $SiteUrl -Interactive -ClientId $ClientId
$web = Get-PnPWeb

# ---- changes list views: Open, In progress, Closed (they show as buttons above the list on the page)
# They filter on the Phase column, which the nightly sync fills: Closed when Freshservice says closed,
# In progress when the status says in progress or implementing, otherwise Open.
$cl = Get-PnPList -Identity $ChangesList
if (-not (Get-PnPField -List $cl -Identity 'Phase' -ErrorAction SilentlyContinue)) {
    $null = Add-PnPField -List $cl -DisplayName 'Phase' -InternalName 'Phase' -Type Text
    Write-Host "Added the Phase column to '$ChangesList' (filled on the next sync run)."
}
$viewFields = @('ChangeId', 'LinkTitle', 'WNumber', 'Status', 'Agent', 'AgentGroup', 'PlannedStart', 'PlannedEnd', 'Link')
foreach ($v in @(@{ t = 'Open'; ph = 'Open'; dir = 'TRUE' }, @{ t = 'In progress'; ph = 'In progress'; dir = 'TRUE' }, @{ t = 'Closed'; ph = 'Closed'; dir = 'FALSE' })) {
    $q = "<Where><Eq><FieldRef Name='Phase'/><Value Type='Text'>$($v.ph)</Value></Eq></Where>" +
         "<OrderBy><FieldRef Name='PlannedStart' Ascending='$($v.dir)'/></OrderBy>" +
         "<GroupBy Collapse='FALSE' GroupLimit='30'><FieldRef Name='Month' Ascending='$($v.dir)'/></GroupBy>"
    $existingView = Get-PnPView -List $cl -Identity $v.t -ErrorAction SilentlyContinue
    if ($existingView) { $null = Set-PnPView -List $cl -Identity $existingView.Id -Fields $viewFields -Values @{ ViewQuery = $q } }
    else { $null = Add-PnPView -List $cl -Title $v.t -Fields $viewFields -Query $q -RowLimit 100 }
    Write-Host "View '$($v.t)' ready on '$ChangesList'."
}
# ---- planned work views: Not started, In progress, Blocked, Done (last 30 days)
$pl = Get-PnPList -Identity $PlannedList
foreach ($f in @(@{ n = 'Phase'; t = 'Text' }, @{ n = 'Completed'; t = 'DateTime' })) {
    if (-not (Get-PnPField -List $pl -Identity $f.n -ErrorAction SilentlyContinue)) {
        $null = Add-PnPField -List $pl -DisplayName $f.n -InternalName $f.n -Type $f.t
        Write-Host "Added the $($f.n) column to '$PlannedList' (filled on the next sync run)."
    }
}
$pwFields = @('LinkTitle', 'WNumber', 'Owner', 'Workstream', 'Status', 'StartDate', 'DueDate', 'ChangeNeeded')
foreach ($v in @(@{ t = 'Not started'; sort = 'StartDate'; asc = 'TRUE' }, @{ t = 'In progress'; sort = 'DueDate'; asc = 'TRUE' },
                 @{ t = 'Blocked'; sort = 'DueDate'; asc = 'TRUE' }, @{ t = 'Done'; sort = 'Completed'; asc = 'FALSE' })) {
    $q = "<Where><Eq><FieldRef Name='Phase'/><Value Type='Text'>$($v.t)</Value></Eq></Where>" +
         "<OrderBy><FieldRef Name='Owner'/><FieldRef Name='$($v.sort)' Ascending='$($v.asc)'/></OrderBy>"   # by owner, then date
    if ($v.t -ne 'Done') { $q += "<GroupBy Collapse='FALSE' GroupLimit='30'><FieldRef Name='Month'/></GroupBy>" }
    $flds = if ($v.t -eq 'Done') { @('LinkTitle', 'WNumber', 'Owner', 'Workstream', 'Completed') } else { $pwFields }
    $ev = Get-PnPView -List $pl -Identity $v.t -ErrorAction SilentlyContinue
    if ($ev) { $null = Set-PnPView -List $pl -Identity $ev.Id -Fields $flds -Values @{ ViewQuery = $q } }
    else { $null = Add-PnPView -List $pl -Title $v.t -Fields $flds -Query $q -RowLimit 150 }
    Write-Host "View '$($v.t)' ready on '$PlannedList'."
}
# 'By owner': everything not done, grouped by owner, soonest due first
$q = "<Where><Neq><FieldRef Name='Phase'/><Value Type='Text'>Done</Value></Neq></Where>" +
     "<OrderBy><FieldRef Name='DueDate' Ascending='TRUE'/></OrderBy>" +
     "<GroupBy Collapse='FALSE' GroupLimit='30'><FieldRef Name='Owner'/></GroupBy>"
$flds = @('LinkTitle', 'WNumber', 'Workstream', 'Status', 'StartDate', 'DueDate', 'ChangeNeeded')
$ev = Get-PnPView -List $pl -Identity 'By owner' -ErrorAction SilentlyContinue
if ($ev) { $null = Set-PnPView -List $pl -Identity $ev.Id -Fields $flds -Values @{ ViewQuery = $q } }
else { $null = Add-PnPView -List $pl -Title 'By owner' -Fields $flds -Query $q -RowLimit 150 }
Write-Host "View 'By owner' ready on '$PlannedList'."
# ---- traffic lights (column formatting) and default views
# Planned work: Due = red overdue, amber due within 14 days, green on track (green when completed)
$dueFmt = @'
{"$schema":"https://developer.microsoft.com/json-schemas/sp/v2/column-formatting.schema.json","elmType":"div","txtContent":"=if(Number(@currentField) == 0, '', toLocaleDateString(@currentField))","style":{"padding":"2px 8px","border-radius":"10px","display":"inline-block","background-color":"=if(Number(@currentField) == 0, '', if([$Status] == 'Completed', '#E2F0D9', if(@currentField < @now, '#F8D7DA', if(@currentField <= @now + 1209600000, '#FFF2CC', '#E2F0D9'))))","color":"=if(Number(@currentField) == 0, '', if([$Status] == 'Completed', '#1F6B35', if(@currentField < @now, '#9B1C1C', if(@currentField <= @now + 1209600000, '#8A5A00', '#1F6B35'))))"}}
'@
# Planned work: Status pill
$pwStatusFmt = @'
{"$schema":"https://developer.microsoft.com/json-schemas/sp/v2/column-formatting.schema.json","elmType":"span","txtContent":"@currentField","style":{"padding":"2px 8px","border-radius":"10px","background-color":"=if(@currentField == 'Completed', '#E2F0D9', if(@currentField == 'In progress', '#DCE8F5', '#EEF0F2'))","color":"=if(@currentField == 'Completed', '#1F6B35', if(@currentField == 'In progress', '#2F6FA8', '#56656F'))"}}
'@
# Changes: Planned start = red if it has passed and the change isn't under way, amber if within 7 days, green otherwise
$startFmt = @'
{"$schema":"https://developer.microsoft.com/json-schemas/sp/v2/column-formatting.schema.json","elmType":"div","txtContent":"=if(Number(@currentField) == 0, '', toLocaleDateString(@currentField))","style":{"padding":"2px 8px","border-radius":"10px","display":"inline-block","background-color":"=if(Number(@currentField) == 0, '', if(indexOf(toLowerCase([$Status]), 'clos') > -1 || indexOf(toLowerCase([$Status]), 'complet') > -1 || indexOf(toLowerCase([$Status]), 'progress') > -1, '#E2F0D9', if(@currentField < @now, '#F8D7DA', if(@currentField <= @now + 604800000, '#FFF2CC', '#E2F0D9'))))","color":"=if(Number(@currentField) == 0, '', if(indexOf(toLowerCase([$Status]), 'clos') > -1 || indexOf(toLowerCase([$Status]), 'complet') > -1 || indexOf(toLowerCase([$Status]), 'progress') > -1, '#1F6B35', if(@currentField < @now, '#9B1C1C', if(@currentField <= @now + 604800000, '#8A5A00', '#1F6B35'))))"}}
'@
# Changes: Status pill = green closed, blue in progress, amber everything still to do
$chStatusFmt = @'
{"$schema":"https://developer.microsoft.com/json-schemas/sp/v2/column-formatting.schema.json","elmType":"span","txtContent":"@currentField","style":{"padding":"2px 8px","border-radius":"10px","background-color":"=if(indexOf(toLowerCase(@currentField), 'clos') > -1 || indexOf(toLowerCase(@currentField), 'complet') > -1, '#E2F0D9', if(indexOf(toLowerCase(@currentField), 'progress') > -1, '#DCE8F5', '#FFF2CC'))","color":"=if(indexOf(toLowerCase(@currentField), 'clos') > -1 || indexOf(toLowerCase(@currentField), 'complet') > -1, '#1F6B35', if(indexOf(toLowerCase(@currentField), 'progress') > -1, '#2F6FA8', '#8A5A00'))"}}
'@
foreach ($f in @(@{ l = $pl; n = 'DueDate'; j = $dueFmt }, @{ l = $pl; n = 'Status'; j = $pwStatusFmt },
                 @{ l = $cl; n = 'PlannedStart'; j = $startFmt }, @{ l = $cl; n = 'Status'; j = $chStatusFmt })) {
    try { $null = Set-PnPField -List $f.l -Identity $f.n -Values @{ CustomFormatter = $f.j }; Write-Host "Traffic-light formatting set on $($f.l.Title) > $($f.n)." }
    catch { Write-Warning "Couldn't format $($f.n): $($_.Exception.Message)" }
}
# the most useful view first: make it the list's default
try { $null = Set-PnPView -List $pl -Identity 'In progress' -Values @{ DefaultView = $true }; $null = Set-PnPView -List $cl -Identity 'Open' -Values @{ DefaultView = $true } } catch { Write-Warning "Couldn't set the default views: $($_.Exception.Message)" }
if ($ViewsOnly) { return }

# ---- page
$existing = Get-PnPPage -Identity $PageName -ErrorAction SilentlyContinue
if ($existing -and -not $Replace) { throw "A page called $PageName.aspx already exists. Use -Replace to rebuild it, or another -PageName." }
if ($existing) { Remove-PnPPage -Identity $PageName -Force }
$page = Add-PnPPage -Name $PageName -Title $PageTitle -LayoutType Article

# ---- title area: banner + topic header
if ($BannerPath) {
    $folder = 'SiteAssets/PlanAndChanges'
    $file = Add-PnPFile -Path $BannerPath -Folder $folder
    $imgUrl = "$($web.ServerRelativeUrl.TrimEnd('/'))/$folder/$(Split-Path $BannerPath -Leaf)"
    Set-PnPPage -Identity $PageName -HeaderType Custom -ServerRelativeImageUrl $imgUrl -TranslateX 0 -TranslateY 0
}
$page = Get-PnPPage -Identity $PageName
try {
    $page.PageHeader.LayoutType = 'FullWidthImage'
    $page.PageHeader.ShowTopicHeader = $true
    $page.PageHeader.TopicHeader = $TopicHeader
    $page.PageHeader.ShowPublishDate = $false
    $page.Save()
} catch { Write-Warning "Couldn't set the title layout or topic header in code; set them in the editor (title area > pencil). $($_.Exception.Message)" }

# ---- sections (ZoneEmphasis: 0 none, 1 neutral, 2 soft, 3 strong)
Add-PnPPageSection -Page $page -SectionTemplate OneColumn -Order 1 -ZoneEmphasis 2
Add-PnPPageSection -Page $page -SectionTemplate OneColumn -Order 2
Add-PnPPageSection -Page $page -SectionTemplate OneColumn -Order 3
Add-PnPPageSection -Page $page -SectionTemplate OneColumn -Order 4
Add-PnPPageSection -Page $page -SectionTemplate OneColumn -Order 5 -ZoneEmphasis 1

# 1: headline + intro
Add-PnPPageTextPart -Page $page -Section 1 -Column 1 -Text "<h2>$([Net.WebUtility]::HtmlEncode($Headline))</h2><p>$([Net.WebUtility]::HtmlEncode($Intro))</p>"

# 2: quick links (a text block of links; swap for a Quick links web part in the editor if you want icons)
$links = @(
    @{ t = 'Raise a ticket'; u = $HelpdeskUrl },
    @{ t = 'Team Planner board'; u = $PlannerUrl },
    @{ t = 'Service catalogue'; u = $CatalogueUrl },
    @{ t = 'Operations roadmap'; u = $RoadmapUrl },
    @{ t = 'How this page works'; u = $TechNoteUrl }
) | Where-Object { $_.u }
$html = '<p>' + (($links | ForEach-Object { "<a href=""$($_.u)"" data-interception=""off"" target=""_blank""><strong>$([Net.WebUtility]::HtmlEncode($_.t))</strong></a>" }) -join ' &nbsp;|&nbsp; ') + '</p>'
Add-PnPPageTextPart -Page $page -Section 2 -Column 1 -Text ($html + '<p><span style="color:#9B1C1C">&#9679;</span> Overdue &nbsp; <span style="color:#8A5A00">&#9679;</span> Due soon (tasks 14 days, changes 7 days) &nbsp; <span style="color:#1F6B35">&#9679;</span> On track or done</p>')

# 3: the two lists
function Add-ListPart([string] $ListName, [string] $ViewName, [int] $Section, [int] $Height) {
    $list = Get-PnPList -Identity $ListName
    $view = Get-PnPView -List $list -Identity $ViewName -ErrorAction SilentlyContinue
    if (-not $view) { Write-Warning "No view '$ViewName' on '$ListName'; using its default view."; $view = Get-PnPView -List $list | Where-Object DefaultView | Select-Object -First 1 }
    $props = @{
        isDocumentLibrary  = $false
        selectedListId     = $list.Id.ToString()
        listTitle          = $list.Title
        selectedListUrl    = $list.RootFolder.ServerRelativeUrl
        webRelativeListUrl = '/' + ($list.RootFolder.ServerRelativeUrl.Substring($web.ServerRelativeUrl.TrimEnd('/').Length).TrimStart('/'))
        selectedViewId     = $view.Id.ToString()
        webpartHeightKey   = $Height   # 1 small ... 4 large, 5 full list
    }
    Add-PnPPageWebPart -Page $page -DefaultWebPartType List -Section $Section -Column 1 -WebPartProperties $props | Out-Null
}
# full width, changes first (shorter list); the web parts show the list names as their titles
Add-ListPart $ChangesList $ChangesView 3 3
Add-ListPart $PlannedList $PlannedView 4 4

# 4: footer
Add-PnPPageTextPart -Page $page -Section 5 -Column 1 -Text "<p>Need something scheduled or have a question? <a href=""$HelpdeskUrl"" data-interception=""off"" target=""_blank"">Raise a ticket in the Helpdesk</a>. This page updates every evening at 7pm.</p>"

Set-PnPPage -Identity $PageName -Publish
Write-Host "Published: $SiteUrl/SitePages/$PageName.aspx"
Write-Host 'In the editor you may still want to: expand groups and hide the command bar on each list web part, and add the Planner web part.'