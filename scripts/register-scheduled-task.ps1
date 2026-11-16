# Registers the Windows scheduled task that sends the daily report.
#
# Run once per machine:   powershell -ExecutionPolicy Bypass -File .\scripts\register-scheduled-task.ps1
# Remove it:              Unregister-ScheduledTask -TaskName SmartDailyReport -Confirm:$false
#
# The trigger fires every day; whether a report is actually produced is decided
# by main.py (weekends and Chinese public holidays are skipped there), so the
# holiday calendar stays in one place.
param(
    [string] $Time = '18:00',
    [string] $TaskName = 'SmartDailyReport'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$runner = Join-Path $root 'scripts\run-scheduled.ps1'
$python = Join-Path $root '.venv\Scripts\python.exe'

if (-not (Test-Path $runner)) { throw "Runner script missing: $runner" }
if (-not (Test-Path $python)) { throw "Virtualenv missing: $python (run: uv sync)" }

$action = New-ScheduledTaskAction `
    -Execute 'powershell.exe' `
    -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $runner)

$trigger = New-ScheduledTaskTrigger -Daily -At $Time

$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 1)

# Interactive keeps the task runnable without storing the account password;
# it requires the user to be logged on, which is the normal laptop state.
$principal = New-ScheduledTaskPrincipal `
    -UserId "$env:USERDOMAIN\$env:USERNAME" `
    -LogonType Interactive `
    -RunLevel Limited

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description 'Sends the team daily report with the project virtualenv; logs to logs\scheduled-run.log' | Out-Null

Write-Host "Registered '$TaskName' for daily $Time"
Get-ScheduledTask -TaskName $TaskName |
    Select-Object TaskName, State,
        @{n = 'NextRun'; e = { (Get-ScheduledTaskInfo $_.TaskName).NextRunTime } } |
    Format-List
