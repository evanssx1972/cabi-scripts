# IT Operations team meeting agenda (automatic)

`New-OpsTeamAgenda.ps1` builds the Friday team meeting agenda as a Word document and saves it to
`Team Planning\Team Meetings\<year>\OPs Team Meetings\OPs team meeting agenda <date>.docx`.

Team: Steve Evans, Shawn Steele, Jamie Brown, Kieran Duffy, Manu Sharma, Ed Robinson (edit `$Team` at the top of the script).

## Where the data comes from

| Agenda item | Source |
|---|---|
| 2. Actions from the previous meeting | Action log table of the previous agenda in the same folder (fill it in during the meeting) |
| 3-5. Team summary, blockers/overdue/due this week, round the table | Work plan workbook, `Planner import` tab (refreshed nightly by the Azure Automation job), `Work plan` tab for task leads |
| 6. Open helpdesk tickets by engineer | Freshservice API, read-only: tickets assigned to each engineer, IT workspace (4), any status except Resolved/Closed |
| 7. Change requests needing action, 8. Maintenance this month | Workbook `Changes import` tab (Freshservice change requests) |

Nothing is written to the workbook, Planner or Freshservice. No Microsoft 365 connector, no Excel/Word needed.

## Set up (once, on your PC)

```powershell
cd C:\scripts\TeamMeetings
.\New-OpsTeamAgenda.ps1 -SaveApiKey     # optional: store the Freshservice key encrypted (otherwise it reads C:\scripts\Freshservice Key.txt)
.\New-OpsTeamAgenda.ps1                 # build the agenda for the next Friday now
.\New-OpsTeamAgenda.ps1 -Install        # Windows scheduled task: every Thursday 13:30
```

The template is `Team Meetings\Templates\OPs team meeting agenda template.docx` (based on the Ops meeting template:
item 6 added for helpdesk tickets, wider team removed). Change wording/styling there; keep the `{{...}}` markers.

## Options

| | |
|---|---|
| `-MeetingDate 2026-11-20 -Force` | Build (or rebuild) a specific date. Without `-Force` an existing agenda is never overwritten |
| `-MeetingTime`, `-Location`, `-Chair`, `-Cio`, `-CioTitle` | Header details (defaults: 09:30 to 10:30, Microsoft Teams, Steve Evans, Chris Parker) |
| `-NoFreshservice` | Skip item 6 |
| `-InstallDay Wednesday -InstallTime 16:00 -Install` | Different schedule |

Log of the last run: `%LOCALAPPDATA%\CABI\ops-team-agenda.log`.

## Definitions

Blocked = Planner bucket *Blocked / waiting*. Overdue = not completed and due date passed. Item 4 lists blocked, overdue
and due in the next 7 days; item 5 lists each lead's other tasks that are in progress, starting within 14 days (or
whose start date has passed), and tasks closed in the last 7 days. Counts in the summary include shared tasks for each
person assigned.
