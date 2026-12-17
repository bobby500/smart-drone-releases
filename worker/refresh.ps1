# Smart Drone worker refresh: pull the newest worker script from the public release feed (no
# credentials needed; CI republishes it there on every build, with its SHA-256 beside it) and
# install it only when its SHA-256 matches the published one, then clear anything wedged, start
# ONE fresh worker and show the log tail. The feed is the only source; nothing is read from or
# written to S3. No secrets in this file.
#
# Canonical one-liner (this same file lives as a raw file on the releases repo — NOT a release
# asset; a rolling release hijacked the app's update feed):
#   irm https://raw.githubusercontent.com/bobby500/smart-drone-releases/main/worker/refresh.ps1 | iex
# (The old s3://smartdrone-maps…/tiles/setup/refresh.ps1 copy is not kept current and does not
#  check the SHA-256 — use the raw URL.)
#
# It will NOT kill a job that is still working. The whole point of this script is to unstick a
# machine, and it used to do that by force-killing RealityScan on sight — which twice destroyed
# a render that was minutes from finishing, because "waiting on a dialog" and "hard at work"
# look identical from outside. Installing the new script is always safe on its own: the running
# worker self-updates at its next start, so a refresh during a live job still lands, it just
# lands when the job is done.

$ErrorActionPreference = 'Stop'

# The scheduled task only fires at logon, so the worker came back after a reboot but NOT after
# it stopped for any other reason - closing its PowerShell window, an unhandled error, a crash.
# The machine then sat there running, costing money, ignoring the queue, and every job in the
# app hung on "waiting for the GPU worker to claim the job" until someone started it by hand.
# A five-minute repeating trigger closes that gap. It cannot start a second worker: the script
# takes a machine-wide mutex at startup and any extra copy logs that it is exiting and does.
function Ensure-KeepAlive {
    $task = Get-ScheduledTask -TaskName SmartDroneWorker -ErrorAction SilentlyContinue
    if (-not $task) { return }
    if (@($task.Triggers | Where-Object { $_.Repetition -and $_.Repetition.Interval }).Count) { return }
    try {
        $tick = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddMinutes(1) `
            -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
        Set-ScheduledTask -TaskName SmartDroneWorker -Trigger (@($task.Triggers) + $tick) | Out-Null
        Write-Host 'Added a 5-minute keep-alive trigger - the worker now restarts itself if it stops.' -ForegroundColor Green
    } catch {
        Write-Host "Could not add the keep-alive trigger: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# The script and its published SHA-256 are both fetched to a temporary folder; the script replaces
# the installed one only when its SHA-256 matches. Otherwise the installed script stays as it is
# and the rest of the refresh carries on with it.
$installed = 'C:\SmartDroneWorker\smartdrone-worker.ps1'
$feed = 'https://raw.githubusercontent.com/bobby500/smart-drone-releases/main/worker/smartdrone-worker.ps1'
$tmp = Join-Path $env:TEMP ('smartdrone-worker-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$newScript = Join-Path $tmp 'smartdrone-worker.ps1'
$newSha = Join-Path $tmp 'smartdrone-worker.ps1.sha256'
try {
    Invoke-WebRequest $feed -OutFile $newScript -UseBasicParsing -TimeoutSec 60
    Invoke-WebRequest ($feed + '.sha256') -OutFile $newSha -UseBasicParsing -TimeoutSec 60
    $m = [regex]::Match((Get-Content -LiteralPath $newSha -Raw), '(?<![0-9A-Fa-f])[0-9A-Fa-f]{64}(?![0-9A-Fa-f])')
    $want = if ($m.Success) { $m.Value.ToLowerInvariant() } else { $null }
    $got = (Get-FileHash -LiteralPath $newScript -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($want -and $got -eq $want) {
        Copy-Item $newScript $installed -Force
        Write-Host "Installed the worker script from the release feed (SHA-256 $got matches the published one)" -ForegroundColor Green
    } else {
        Write-Host "The release feed's worker script was NOT installed: its SHA-256 is $got, the published SHA-256 is $(if ($want) { $want } else { 'missing' }). Keeping the installed script." -ForegroundColor Yellow
    }
} catch {
    Write-Host "Could not download the worker script and its SHA-256 from the release feed ($($_.Exception.Message)) - keeping the installed script" -ForegroundColor Yellow
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
$version = (Select-String -Path $installed -Pattern "ScriptVersion = '([^']+)'" |
    Select-Object -First 1).Matches.Groups[1].Value
Write-Host "Installed worker script: $version" -ForegroundColor Green

# Safe to do whether or not a job is running - it only changes when the task fires.
Ensure-KeepAlive

# The remote command channel is deliberately NOT installed from here. It has to run as
# Administrator (RealityScan will not sign in as SYSTEM), so installing it needs a password
# prompt, and a refresh that suddenly asks for a password is a bad surprise in the middle of
# getting a render going. Install it on its own when it is wanted:
#   irm https://smartdrone-maps-232812966415.s3.ap-southeast-2.amazonaws.com/tiles/setup/agent-shell.ps1 | iex
if (Get-ScheduledTask -TaskName SmartDroneAgentShell -ErrorAction SilentlyContinue) {
    Write-Host 'Remote command channel: installed.' -ForegroundColor DarkGray
}

# Is a job actually being worked on right now? Anything written under the scratch job folder in
# the last two minutes means yes — RealityScan writing its cache, or an export growing on disk.
$busy = $null
foreach ($root in @('Z:\SmartDroneJobs', 'C:\SmartDroneJobs')) {
    if (-not (Test-Path $root)) { continue }
    $recent = Get-ChildItem $root -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($recent) { $busy = $recent; break }
}

if ($busy) {
    Write-Host ''
    Write-Host 'A job is still working on this machine.' -ForegroundColor Yellow
    Write-Host "  last file written: $($busy.FullName)"
    Write-Host "  at: $($busy.LastWriteTime)"
    Write-Host ''
    Write-Host "The installed script ($version) is what the worker runs from its next start, as soon as"
    Write-Host 'this job finishes. Nothing has been killed.'
    Write-Host ''
    $answer = Read-Host 'Kill the job and restart the worker anyway? Type YES to force'
    if ($answer -ne 'YES') {
        Write-Host 'Left the job running.' -ForegroundColor Green
        Get-Content C:\SmartDroneWorker\worker.log -Tail 5
        return
    }
    Write-Host 'Forcing a restart — the current job will fail.' -ForegroundColor Red
}

Stop-ScheduledTask -TaskName SmartDroneWorker -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name like 'powershell%'" |
  Where-Object { $_.CommandLine -like '*smartdrone-worker.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
# A RealityScan left sitting on an error dialog holds the GPU and the job's files — clear it too.
Get-Process -Name 'RealityScan', 'RealityCapture' -ErrorAction SilentlyContinue |
  ForEach-Object { Write-Host "Closing a stuck $($_.ProcessName) (pid $($_.Id))"; Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue }
Start-ScheduledTask -TaskName SmartDroneWorker
Start-Sleep 8
Get-Content C:\SmartDroneWorker\worker.log -Tail 5
