#!/usr/bin/env pwsh
# ─── FlashForge failure experiments ──────────────────────────────────────────
#
# Steady load (loadtest/chaos.js) runs while one component is killed partway
# through and brought back later. Per-second request outcomes (k6 CSV), a
# per-second database sample (chaos-sampler.ts), the fault timeline and a
# Postgres invariant check land in loadtest/results/chaos/<scenario>.*
#
#   .\loadtest\chaos.ps1                          # all four (~8 min)
#   .\loadtest\chaos.ps1 -Only rabbitmq,worker    # a subset
#
# Scenarios (times are seconds into the load):
#   rabbitmq   docker kill RabbitMQ at 15s, start it again at 35s
#   redis      docker kill Redis at 15s, start it again at 35s
#   worker     hard-kill the worker (taskkill /F) at 20s, restart it at 30s
#              (gateway slowed to 2s so payments are in flight when it dies)
#   postgres   docker kill Postgres at 15s, start it again at 25s
#
# Like Docker's `restart: unless-stopped`, this script acts as the supervisor:
# if the API or worker process exits on its own, it is restarted after 2s.
#
# Prerequisites: docker compose up -d (infra only), k6 installed, port 3000 free.

param([string[]]$Only = @())

$ErrorActionPreference = "Continue"
Set-Location (Split-Path $PSScriptRoot -Parent)
if (-not (Get-Command k6 -ErrorAction SilentlyContinue)) { $env:PATH += ";C:\Program Files\k6" }

$out = "loadtest/results/chaos"
New-Item -ItemType Directory -Force $out | Out-Null
$OnlyList = @($Only | ForEach-Object { $_ -split "," } | Where-Object { $_ })
function Want($name) { return ($OnlyList.Count -eq 0) -or ($OnlyList -contains $name) }

$Base = [ordered]@{
    RATE_LIMIT_MAX                     = "1000000"
    RATE_LIMIT_WINDOW_MS               = "1000"
    PAYMENT_DELAY_MS                   = "200"
    PAYMENT_SUCCESS_RATE               = "1.0"
    PAYMENT_GATEWAY_TRANSIENT_FAILURES = "0"
    LOG_LEVEL                          = "warn"
    PRODUCT_CACHE_TTL_SECONDS          = "30"
    INVENTORY_STRATEGY                 = ""
    PAYMENT_MODE                       = ""
    REDIS_URL                          = "redis://localhost:6379"
}

function Now { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

$script:events = New-Object System.Collections.ArrayList
function Log-Event([string]$What) {
    $t = Now
    [void]$script:events.Add([ordered]@{ t = $t; event = $What })
    Write-Host ("    [{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $What) -ForegroundColor DarkGray
}

$script:procs = @{ api = $null; worker = $null }
$script:supervise = @{ api = $true; worker = $true }
$script:restartAt = @{ api = 0; worker = 0 }
$script:label = ""

function Stop-Tree($proc) {
    if ($proc -and -not $proc.HasExited) { taskkill /PID $proc.Id /T /F 2>&1 | Out-Null }
}

function Start-Proc([string]$Name) {
    $entry = if ($Name -eq "api") { "src/server.ts" } else { "src/worker.ts" }
    $n = (Get-ChildItem "$out/$($script:label).$Name.*.err.log" -ErrorAction SilentlyContinue).Count
    $script:procs[$Name] = Start-Process -FilePath "npx.cmd" -ArgumentList "tsx", $entry -PassThru -NoNewWindow `
        -RedirectStandardOutput "$out/$($script:label).$Name.$n.out.log" -RedirectStandardError "$out/$($script:label).$Name.$n.err.log"
}

# The supervisor tick: restart a process that exited on its own.
function Supervise {
    foreach ($name in @("api", "worker")) {
        $p = $script:procs[$name]
        if (-not $script:supervise[$name] -or -not $p -or -not $p.HasExited) { continue }
        if ($script:restartAt[$name] -eq 0) {
            Log-Event "$name process exited (code $($p.ExitCode)); supervisor restarts it in 2s"
            $script:restartAt[$name] = (Now) + 2000
        }
        elseif ((Now) -ge $script:restartAt[$name]) {
            $script:restartAt[$name] = 0
            Start-Proc $name
            Log-Event "$name restarted by supervisor"
        }
    }
}

function Stop-App {
    Stop-Tree $script:procs.api; Stop-Tree $script:procs.worker
    $script:procs.api = $null; $script:procs.worker = $null
    Start-Sleep -Seconds 1
}

function Start-App([hashtable]$Overrides = @{}) {
    Stop-App
    foreach ($k in $Base.Keys) {
        $v = $Base[$k]
        if ($Overrides.ContainsKey($k)) { $v = $Overrides[$k] }
        if ($v -eq "") { Remove-Item "env:$k" -ErrorAction SilentlyContinue } else { Set-Item "env:$k" $v }
    }
    Start-Proc "api"; Start-Proc "worker"
    for ($i = 0; $i -lt 40; $i++) {
        $body = curl.exe -s -m 3 http://127.0.0.1:3000/health
        $up = $false
        if ($LASTEXITCODE -eq 0 -and $body) {
            try { $up = (($body | ConvertFrom-Json).postgres -eq "up") } catch { $up = $false }
        }
        if ($up) { Start-Sleep -Seconds 3; return }
        Start-Sleep -Seconds 1
    }
    throw "API did not start"
}

function Wait-Healthy([string]$Container) {
    for ($i = 0; $i -lt 60; $i++) {
        if ((docker inspect -f "{{.State.Health.Status}}" $Container) -eq "healthy") { return }
        Start-Sleep -Seconds 1
    }
}

function Last-Sample([string]$File) {
    $line = Get-Content $File -Tail 1 -ErrorAction SilentlyContinue
    if ($line) { return $line | ConvertFrom-Json } else { return $null }
}

# Runs one experiment. $Faults: ordered list of @{ at = <seconds>; do = { ... } }.
function Run-Scenario([string]$Label, [hashtable]$Overrides, [array]$Faults, [int]$DurationSec = 60) {
    Write-Host "`n[$Label]" -ForegroundColor Yellow
    $script:label = $Label
    $script:events = New-Object System.Collections.ArrayList
    $script:supervise = @{ api = $true; worker = $true }
    Remove-Item "$out/$Label.*" -ErrorAction SilentlyContinue
    Start-App $Overrides

    $runId = "$Label-$(Get-Date -Format 'yyyyMMddHHmmss')"
    $stop = "$out/$Label.stop"
    $sampler = Start-Process -FilePath "npx.cmd" -ArgumentList "tsx", "loadtest/chaos-sampler.ts", "--run", $runId, "--out", "$out/$Label.samples.ndjson", "--stop", $stop `
        -PassThru -NoNewWindow -RedirectStandardOutput "$out/$Label.sampler.out.log" -RedirectStandardError "$out/$Label.sampler.err.log"
    Start-Sleep -Seconds 2

    Log-Event "load start"
    $k6 = Start-Process -FilePath "k6" -PassThru -NoNewWindow `
        -ArgumentList "run", "-e", "RUN_ID=$runId", "-e", "DURATION=${DurationSec}s", "--out", "csv=$out/$Label.k6.csv", `
        "--summary-export", "$out/$Label.k6.json", "loadtest/chaos.js" `
        -RedirectStandardOutput "$out/$Label.k6.txt" -RedirectStandardError "$out/$Label.k6.err.txt"
    $t0 = Now
    $pending = [System.Collections.ArrayList]@($Faults)

    while (-not $k6.HasExited) {
        $elapsed = ((Now) - $t0) / 1000
        while ($pending.Count -gt 0 -and $elapsed -ge $pending[0].at) {
            & $pending[0].do
            $pending.RemoveAt(0)
        }
        Supervise
        Start-Sleep -Milliseconds 250
    }
    foreach ($f in $pending) { & $f.do }   # never leave a component down
    Log-Event "load end"

    # Let the system drain: nothing left in the outbox, no order mid-payment.
    $drainStart = Now
    while (((Now) - $drainStart) -lt 180000) {
        Supervise
        $s = Last-Sample "$out/$Label.samples.ndjson"
        if ($s -and $s.dbUp -and $s.outboxPending -eq 0 -and $s.processing -eq 0 -and $s.reserved -eq 0) { break }
        Start-Sleep -Seconds 1
    }
    Log-Event "drained"
    New-Item -ItemType File -Force $stop | Out-Null
    Start-Sleep -Seconds 2

    & npx.cmd tsx loadtest/verify-db.ts --prefix "Chaos $runId" --stock 100000 --out "$out/$Label.verify.json" *> "$out/$Label.verify.txt"
    $queues = docker exec flashforge-rabbitmq rabbitmqctl list_queues name messages --quiet --formatter json 2>$null
    $queues | Set-Content "$out/$Label.queues.json"

    [ordered]@{ label = $Label; runId = $runId; loadStart = $t0; durationSec = $DurationSec; overrides = $Overrides; events = $script:events } |
        ConvertTo-Json -Depth 6 | Set-Content "$out/$Label.events.json"
    Stop-App
    Remove-Item $stop -ErrorAction SilentlyContinue
}

try {
    if (Want "rabbitmq") {
        Run-Scenario "rabbitmq" @{} @(
            @{ at = 15; do = { Log-Event "FAULT rabbitmq killing"; docker kill flashforge-rabbitmq | Out-Null; Log-Event "rabbitmq killed" } },
            @{ at = 35; do = { Log-Event "RECOVER rabbitmq starting"; docker start flashforge-rabbitmq | Out-Null; Log-Event "rabbitmq started" } }
        ) 70
        Wait-Healthy "flashforge-rabbitmq"
    }
    if (Want "redis") {
        Run-Scenario "redis" @{} @(
            @{ at = 15; do = { Log-Event "FAULT redis killing"; docker kill flashforge-redis | Out-Null; Log-Event "redis killed" } },
            @{ at = 35; do = { Log-Event "RECOVER redis starting"; docker start flashforge-redis | Out-Null; Log-Event "redis started" } }
        ) 60
        Wait-Healthy "flashforge-redis"
    }
    if (Want "worker") {
        Run-Scenario "worker" @{ PAYMENT_DELAY_MS = "2000" } @(
            @{ at = 20; do = {
                    $script:supervise.worker = $false
                    Log-Event "FAULT worker hard-killed (taskkill /F)"
                    Stop-Tree $script:procs.worker
                } },
            @{ at = 30; do = {
                    Start-Proc "worker"; $script:supervise.worker = $true
                    Log-Event "RECOVER worker restarted"
                } }
        ) 60
    }
    if (Want "postgres") {
        Run-Scenario "postgres" @{} @(
            @{ at = 15; do = { Log-Event "FAULT postgres killing"; docker kill flashforge-postgres | Out-Null; Log-Event "postgres killed" } },
            @{ at = 25; do = { Log-Event "RECOVER postgres starting"; docker start flashforge-postgres | Out-Null; Log-Event "postgres started" } }
        ) 60
        Wait-Healthy "flashforge-postgres"
    }
}
finally {
    Stop-App
    foreach ($c in @("flashforge-postgres", "flashforge-redis", "flashforge-rabbitmq")) { docker start $c | Out-Null }
}

Write-Host "`nDone. Raw results in $out. Summarise with: node loadtest/chaos-report.mjs`n" -ForegroundColor Green
