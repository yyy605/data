# Entry point for the Windows scheduled task.
#
# Runs one daily report with the project virtualenv and appends every line of
# output to logs/scheduled-run.log, because Task Scheduler discards stdout.
# Extra arguments are passed through to main.py, so the same script can be
# exercised manually:  run-scheduled.ps1 --dry-run
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]] $ExtraArgs = @()
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$logDir = Join-Path $root 'logs'
if (-not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$log = Join-Path $logDir 'scheduled-run.log'

# Keep one previous generation so the log cannot grow without bound.
if ((Test-Path $log) -and (Get-Item $log).Length -gt 5MB) {
    Move-Item -Path $log -Destination "$log.1" -Force
}

$started = Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'
Add-Content -Path $log -Value "===== $started start (args: $($ExtraArgs -join ' ')) ====="

$python = Join-Path $root '.venv\Scripts\python.exe'
if (-not (Test-Path $python)) {
    Add-Content -Path $log -Value "FATAL: virtualenv interpreter not found at $python"
    Add-Content -Path $log -Value '===== exit=1 ====='
    exit 1
}

& $python main.py @ExtraArgs 2>&1 | Out-File -FilePath $log -Append -Encoding utf8
$code = $LASTEXITCODE

Add-Content -Path $log -Value "===== exit=$code at $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz') ====="
exit $code
