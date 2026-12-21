# Windows の動作確認 (#108)。GitHub Actions の windows-latest で動かす
#   (Windows は大文字・小文字を区別しないので、Core は weave-core.exe。コマンドは weave.exe)
#   1. weave-core.exe で kusa デモ: チャットの「草」で OBS への要求が出る (プラグインは Wasm の中で動く)
#   2. weave.exe topic echo で WebSocket につながり、稼働状態が届く
#   3. パネル (weave.exe gui) から WEAVE を起動し、止める。静かに止まり、WEAVE.exe が残らない
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$bin = Join-Path $repo "zig-out\bin"
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("weave-win-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $dir | Out-Null
$procs = @()
function Fail($m) {
  Write-Host "FAIL: $m"
  foreach ($f in Get-ChildItem $dir -Recurse -File -Include *.out, *.err, *.log) { Write-Host "--- $($f.FullName)"; Get-Content $f.FullName | Where-Object { $_ -notmatch "subscribed to topic" } | Select-Object -Last 80 }
  foreach ($f in Get-ChildItem $dir -Recurse -File -Include *.err) { Write-Host "--- traps in $($f.Name)"; Select-String -Path $f.FullName -Pattern "TRAP|Exception|panic" | Select-Object -First 10 | ForEach-Object { $_.Line } }
  foreach ($p in $procs) { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
  exit 1
}
function WaitFor($what, $seconds, [scriptblock]$cond) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    try { if (& $cond) { return } } catch {}
    Start-Sleep -Milliseconds 200
  }
  Fail "timed out: $what"
}

# --- 1 ---
$core = Start-Process -FilePath "$bin\weave-core.exe" -WorkingDirectory $dir -PassThru -NoNewWindow `
  -RedirectStandardOutput "$dir\core.out" -RedirectStandardError "$dir\core.err" `
  -ArgumentList @("--mock-twitch", "$repo\demo\scenarios\kusa.jsonl", "--mock-obs", "--mock-obs-file", "$dir\obs.jsonl",
    "--dash-port", "3190", "--node-port", "8190", "--gate-port", "4490", "--dashboard-token", "wintok", "$repo\wasm-apps\kusa_node.wasm")
$procs += $core
WaitFor "weave-core.exe ready" 30 { (Get-Content "$dir\core.err", "$dir\core.out" -Raw -ErrorAction SilentlyContinue) -match "Ready in" }
WaitFor "kusa shows the overlay in OBS" 30 { (Get-Content "$dir\obs.jsonl" -Raw) -match '"sceneItemEnabled":true' }
Write-Host "ok 1: kusa demo on Windows (plugin in Wasm, OBS request sent)"

# --- 2 ---
$echo = Start-Process -FilePath "$bin\weave.exe" -PassThru -NoNewWindow -RedirectStandardOutput "$dir\echo.out" -RedirectStandardError "$dir\echo.err" `
  -ArgumentList @("topic", "echo", "--url", "ws://127.0.0.1:3190/ws", "--token", "wintok")
$procs += $echo
WaitFor "health summary over WebSocket" 20 { (Get-Content "$dir\echo.out" -Raw) -match "core.health.summary" }
Stop-Process -Id $echo.Id -Force
Stop-Process -Id $core.Id -Force
Write-Host "ok 2: WebSocket client and server work"

# --- 3 ---
$work = Join-Path $dir "work"
New-Item -ItemType Directory -Force $work | Out-Null
Set-Content -Path "$work\weave.json" -Encoding utf8 -Value '{"dashboard_port": 3192, "node_ws_port": 8192, "gate_port": 4492, "no_twitch": true, "mock_obs": true, "mock_obs_filepath": "obs.jsonl", "plugins": []}'
$gui = Start-Process -FilePath "$bin\weave.exe" -WorkingDirectory $work -PassThru -NoNewWindow `
  -RedirectStandardOutput "$dir\gui.out" -RedirectStandardError "$dir\gui.err" -ArgumentList @("gui", "--no-open", "--port", "3191")
$procs += $gui
WaitFor "panel URL" 20 { (Get-Content "$dir\gui.out", "$dir\gui.err" -Raw -ErrorAction SilentlyContinue) -match "#t=([0-9a-f]+)" }
$all = (Get-Content "$dir\gui.out", "$dir\gui.err" -Raw -ErrorAction SilentlyContinue)
$tok = [regex]::Match($all, "#t=([0-9a-f]+)").Groups[1].Value
$h = @{ "X-WEAVE-Token" = $tok }
$u = "http://127.0.0.1:3191"
$r = Invoke-RestMethod -Method Post -Uri "$u/api/start" -Headers $h -ContentType "application/json" -Body "{}"
if (-not $r.ok) { Fail "start was refused: $($r | ConvertTo-Json -Compress)" }
WaitFor "WEAVE started from the panel is running" 40 { (Invoke-RestMethod -Uri "$u/api/state" -Headers $h).running }
$r = Invoke-RestMethod -Method Post -Uri "$u/api/stop" -Headers $h -ContentType "application/json" -Body "{}" -TimeoutSec 20
if (-not $r.ok) { Fail "stop was refused" }
if ($r.forced) { Fail "WEAVE did not stop by itself (had to be killed)" }
WaitFor "the panel shows it stopped" 15 { $s = Invoke-RestMethod -Uri "$u/api/state" -Headers $h; (-not $s.managed) -and ($s.last_exit -eq "止めました") }
WaitFor "no weave-core.exe left" 15 { -not (Get-Process -Name weave-core -ErrorAction SilentlyContinue) }
Stop-Process -Id $gui.Id -Force
Write-Host "ok 3: the panel starts and stops WEAVE cleanly; nothing is left running"
Write-Host "PASS"
