# Windows backup runner for the US pre-market email.
# Task Scheduler "DSA-Premarket" runs this on weekdays at 05:00 PT, right after it triggers
# the GitHub workflow. It runs the same analysis locally and sends at 05:20 PT only if
# GitHub has not already sent the email for this close (checked in Gmail Sent).
#
# Layout (one-time setup):
#   %USERPROFILE%\projects\daily-stock-analysis   this repo, .env with GENERATION_BACKEND=opencode_cli,
#                                                 OPENCODE_CLI_MODEL, TAVILY_API_KEYS
#   npm i -g opencode-ai, Copilot login in %USERPROFILE%\.local\share\opencode\auth.json
#   %USERPROFILE%\projects\automation-email       template service + send.py (npm ci done)
#   %USERPROFILE%\.gmail-mcp\                     Gmail OAuth files
param([switch]$DryRun)
# Not "Stop": Windows PowerShell 5.1 turns any native stderr line (e.g. Node deprecation
# warnings) into a terminating error. Failures are checked with $LASTEXITCODE instead.
$ErrorActionPreference = "Continue"
$Repo = Join-Path $env:USERPROFILE "projects\daily-stock-analysis"
$Mail = Join-Path $env:USERPROFILE "projects\automation-email"
$Gh = "C:\Program Files\GitHub CLI\gh.exe"
$Py = Join-Path $Repo ".venv\Scripts\python.exe"
$SendAfter = (Get-Date).Date.AddHours(5).AddMinutes(20)
$Log = Join-Path $env:USERPROFILE "scripts\dsa-local.log"
$AnalyzeLog = Join-Path $env:TEMP "dsa-analyze.log"
Remove-Item $AnalyzeLog -ErrorAction SilentlyContinue

function Log($msg) { "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg | Tee-Object -FilePath $Log -Append }

function Alert($step, $detail) {
    $err = Join-Path $env:TEMP "dsa-local-error.txt"
    "Windows backup run failed at $step`n$detail`nLog: $Log" | Set-Content -Encoding utf8 $err
    & $Py (Join-Path $Mail "send.py") --failure-alert --pipeline "美股盘前分析 (Windows)" --run-date (Get-Date -Format "yyyy-MM-dd") --step "windows_$step" --error-file $err 2>&1 | Out-File -Append $Log
}

Set-Location $Repo
$env:PYTHONUTF8 = "1"
# Windows analyzes with the user's GitHub Copilot through OpenCode (GENERATION_BACKEND=opencode_cli
# in .env), so it does not spend DeepSeek credit. Put the real opencode.exe first on PATH:
# shutil.which would otherwise pick npm's opencode.cmd shim, which mangles long arguments.
$OcBin = Join-Path $env:APPDATA "npm\node_modules\opencode-ai\node_modules\opencode-windows-x64\bin"
if (-not (Test-Path (Join-Path $OcBin "opencode.exe"))) {
    Log "opencode.exe not found at $OcBin; local run skipped (npm i -g opencode-ai)"
    exit 0
}
$env:PATH = "$OcBin;$env:PATH"
if (-not (Test-Path (Join-Path $env:USERPROFILE ".local\share\opencode\auth.json"))) {
    Log "OpenCode has no Copilot login; local run skipped"
    exit 0
}
try {
    git pull -q --ff-only 2>&1 | Out-File -Append $Log
    git -C $Mail pull -q --ff-only 2>&1 | Out-File -Append $Log

    # Same watchlist and model as the GitHub run.
    $env:STOCK_LIST = (& $Gh variable get STOCK_LIST -R weiwenlan/daily_stock_analysis).Trim()
    $model = (Select-String -Path .env -Pattern "^OPENCODE_CLI_MODEL=(.+)").Matches.Groups[1].Value

    # DSA writes created_at in local time (datetime.now), so filter in local time too.
    $start = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Log "analyze $env:STOCK_LIST with $model (Copilot via OpenCode)"
    & $Py main.py --no-notify 2>&1 | Out-File -Append -Encoding utf8 $AnalyzeLog
    if ((Get-Content $AnalyzeLog -Raw) -match "markets are closed today, skipping run") {
        Log "US market closed today; nothing to send"
        exit 0
    }

    $failed = & $Py personal\build_payload.py --db data\stock_analysis.db --since $start --stocks $env:STOCK_LIST --list-failed
    if ($failed) {
        Log "retry $failed"
        & $Py main.py --no-notify --no-market-review --force-run --stocks $failed 2>&1 | Out-File -Append -Encoding utf8 $AnalyzeLog
    }

    New-Item -ItemType Directory -Force email | Out-Null
    & $Py personal\build_payload.py --db data\stock_analysis.db --since $start --stocks $env:STOCK_LIST `
        --run-url "https://github.com/weiwenlan/daily_stock_analysis/actions/workflows/personal-us-daily.yml" --out email\payload.json `
        --model "$($model -replace '^github-copilot/','') (Copilot)"
    if ($LASTEXITCODE -ne 0) { throw "build_payload failed" }
    Push-Location $Mail
    npx.cmd tsx src/render.tsx --template stock-premarket --payload "$Repo\email\payload.json" --out-dir "$Repo\email" 2>&1 | Out-File -Append $Log
    $renderExit = $LASTEXITCODE
    Pop-Location
    if ($renderExit -ne 0) { throw "render failed" }

    if ($DryRun) { Log "dry run: rendered email\stock-premarket.html, not sent"; exit 0 }

    # Give the GitHub run first chance to send.
    $wait = ($SendAfter - (Get-Date)).TotalSeconds
    if ($wait -gt 0) { Log "rendered; waiting $([int]$wait)s for GitHub"; Start-Sleep -Seconds ([int]$wait) }

    & $Py personal\already_sent.py email\payload.json $Mail 2>&1 | Out-File -Append $Log
    if ($LASTEXITCODE -eq 0) { Log "GitHub already sent; done"; exit 0 }
    Log "GitHub has not sent; sending from Windows"
    & $Py (Join-Path $Mail "send.py") email\stock-premarket.json 2>&1 | Out-File -Append $Log
    if ($LASTEXITCODE -ne 0) { throw "send failed" }
    Log "sent"
} catch {
    Log "error: $_"
    if (-not $DryRun) { Alert "run" "$_" }
    exit 1
}
