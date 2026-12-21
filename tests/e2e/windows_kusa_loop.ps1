# #110 の調査用 (マージしない): kusa デモだけを何度も回し、落ちたらトラップの理由を出す
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$bin = Join-Path $repo "zig-out\bin"
$N = 30
$bad = 0
for ($i = 1; $i -le $N; $i++) {
  $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("kl-" + $i + "-" + [guid]::NewGuid().ToString("N").Substring(0, 6))
  New-Item -ItemType Directory -Force $dir | Out-Null
  $p = 3300 + $i
  $core = Start-Process -FilePath "$bin\weave-core.exe" -WorkingDirectory $dir -PassThru -NoNewWindow `
    -RedirectStandardOutput "$dir\core.out" -RedirectStandardError "$dir\core.err" `
    -ArgumentList @("--mock-twitch", "$repo\demo\scenarios\kusa.jsonl", "--mock-obs", "--mock-obs-file", "$dir\obs.jsonl",
      "--dash-port", "$p", "--node-port", "$($p + 1000)", "--gate-port", "$($p + 2000)", "--dashboard-token", "t", "$repo\wasm-apps\kusa_node.wasm")
  $ok = $false
  $deadline = (Get-Date).AddSeconds(25)
  while ((Get-Date) -lt $deadline) {
    if ((Test-Path "$dir\obs.jsonl") -and ((Get-Content "$dir\obs.jsonl" -Raw) -match '"sceneItemEnabled":true')) { $ok = $true; break }
    Start-Sleep -Milliseconds 200
  }
  Stop-Process -Id $core.Id -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300
  $traps = Select-String -Path "$dir\core.err" -Pattern "TRAP|Exception|panic|fault" -ErrorAction SilentlyContinue
  if (-not $ok -or $traps) {
    $bad++
    Write-Host "=== round $i : ok=$ok"
    $traps | Select-Object -First 12 | ForEach-Object { Write-Host "  $($_.Line)" }
    Get-Content "$dir\core.err" | Where-Object { $_ -notmatch "subscribed to topic" } | Select-Object -First 40 | ForEach-Object { Write-Host "  | $_" }
  } else { Write-Host "round $i : ok" }
}
Write-Host "bad rounds: $bad / $N"
