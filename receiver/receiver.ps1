# Video pipeline receiver: takes jobs from the dashboard and runs them on this PC.
#   script, storyboard -> a fresh Claude Code session (claude -p) in the yt-video-transcripts folder
#   gpt                -> gpt.py (one streamed ChatGPT call, key from env OPENAI_API_KEY)
#   render             -> py make_short.py projects/<name> in shorts-pipeline, one render at a time
# Reports progress and results back every loop (5 s).
#
# Keep this file plain ASCII: Windows PowerShell 5.1 reads a script without a BOM as ANSI.
# Every Russian instruction for Claude Code arrives from the server together with the job.
#
# Lives in one folder with settings.json, gpt.py, receiver.log and jobs\.
# The token is kept apart, in %LOCALAPPDATA%\video-pipeline-receiver\token.txt (written by install.ps1).
# The receiver restarts itself when this file or settings.json changes and no job is running.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root = $PSScriptRoot
$Self = $MyInvocation.MyCommand.Path
$SettingsFile = Join-Path $Root 'settings.json'
$JobsDir = Join-Path $Root 'jobs'
$LogFile = Join-Path $Root 'receiver.log'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Log([string]$msg) {
  try {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Move-Item -Force $LogFile "$LogFile.old" }
    Add-Content -Path $LogFile -Encoding UTF8 -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
  } catch {}
}

# One receiver per PC.
$mutex = New-Object System.Threading.Mutex($false, 'video-pipeline-receiver')
$owned = $false
try { $owned = $mutex.WaitOne(8000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { exit 0 }

try {
  $Cfg = [IO.File]::ReadAllText($SettingsFile, $Utf8) | ConvertFrom-Json
  $Token = ([IO.File]::ReadAllText((Join-Path $env:LOCALAPPDATA 'video-pipeline-receiver\token.txt'))).Trim()
  $VideoRoot = [string]$Cfg.videoRoot
  $Pipeline = Join-Path $VideoRoot 'shorts-pipeline'
  if (-not (Test-Path (Join-Path $Pipeline 'make_short.py'))) { throw "make_short.py not found in $Pipeline (check videoRoot in settings.json)" }
  New-Item -ItemType Directory -Force -Path $JobsDir | Out-Null
} catch { Log "cannot start: $($_.Exception.Message)"; exit 1 }

function Stamp { return ((Get-Item $Self).LastWriteTimeUtc.Ticks.ToString() + '/' + (Get-Item $SettingsFile).LastWriteTimeUtc.Ticks.ToString()) }
$StartStamp = Stamp

function Find-Claude {
  $c = Get-Command ([string]$Cfg.claude) -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($p in @((Join-Path $env:USERPROFILE '.local\bin\claude.exe'), (Join-Path $env:APPDATA 'npm\claude.cmd'))) { if (Test-Path $p) { return $p } }
  return $null
}

function Find-Py {
  foreach ($n in @('py', 'python')) { $c = Get-Command $n -ErrorAction SilentlyContinue; if ($c) { return $c.Source } }
  return $null
}

function Api([string]$path, $body) {
  $wc = New-Object System.Net.WebClient
  $wc.Encoding = [Text.Encoding]::UTF8
  $wc.Headers.Add('Authorization', 'Bearer ' + $Token)
  $wc.Headers.Add('Content-Type', 'application/json')
  try { return $wc.UploadString(([string]$Cfg.url).TrimEnd('/') + $path, 'POST', ($body | ConvertTo-Json -Depth 6 -Compress)) | ConvertFrom-Json }
  finally { $wc.Dispose() }
}

function Report([int]$id, [string]$kind, [hashtable]$body) {
  $body.kind = $kind
  try { Api "/api/agent/videos/$id" $body | Out-Null } catch { Log "report $id failed: $($_.Exception.Message)" }
}

# GPU load in percent from nvidia-smi, or $null when it is not there.
function Gpu-Load {
  try {
    $smi = Get-Command 'nvidia-smi' -ErrorAction SilentlyContinue
    if (-not $smi) { $p = 'C:\Windows\System32\nvidia-smi.exe'; if (Test-Path $p) { $smi = $p } else { return $null } } else { $smi = $smi.Source }
    $v = (& $smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
    if ($v -match '^\s*(\d+)') { return [int]$Matches[1] }
  } catch {}
  return $null
}

$Jobs = @{}   # video id -> @{ kind; proc; dir; started; pos; act; todo; tasks; sig; sent; project }

# Runs a command line through cmd.exe so stdin/stdout/stderr go to files and no text passes through a code page.
function Start-Cmd([string]$line, [string]$cwd) {
  $p = Start-Process -FilePath $env:ComSpec -ArgumentList ('/d /c "' + $line + '"') -WorkingDirectory $cwd -WindowStyle Hidden -PassThru
  $null = $p.Handle   # keeps ExitCode readable after the process ends
  return $p
}

function Start-Job2($job) {
  $id = [int]$job.id; $kind = [string]$job.kind
  $dir = Join-Path $JobsDir $id
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
  $j = @{ kind = $kind; dir = $dir; started = Get-Date; pos = [long]0; act = ''; turns = 0; todo = $null; tasks = @{ made = 0; done = @{}; gone = @{} }; sig = ''; sent = [datetime]::MinValue; project = [string]$job.project }

  if ($kind -eq 'script' -or $kind -eq 'storyboard') {
    $claude = Find-Claude
    if (-not $claude) { throw 'Claude Code CLI (claude) is not installed or not on PATH' }
    $prompt = Join-Path $dir 'prompt.txt'
    [IO.File]::WriteAllText($prompt, [string]$job.prompt, $Utf8)
    $cargs = @('-p', '--output-format', 'stream-json', '--verbose') + @($Cfg.claudeArgs)
    # Per-step extras from settings.json, e.g. scriptArgs: --model claude-opus-5-5 --effort medium
    $extra = $Cfg.($kind + 'Args')
    if ($extra) { $cargs += @($extra) }
    $env:PLAYWRIGHT_MCP_HEADLESS = 'true'
    # Never fall back to another model: the session, its helper agents and anything it starts use this one.
    if ($Cfg.model) { $env:ANTHROPIC_MODEL = [string]$Cfg.model; $env:CLAUDE_CODE_SUBAGENT_MODEL = [string]$Cfg.model }
    $line = '"' + $claude + '" ' + ($cargs -join ' ') + ' < "' + $prompt + '" > "' + (Join-Path $dir 'out.json') + '" 2> "' + (Join-Path $dir 'err.txt') + '"'
    $j.proc = Start-Cmd $line $VideoRoot
  }
  elseif ($kind -eq 'gpt') {
    $py = Find-Py
    if (-not $py) { throw 'Python (py) is not installed or not on PATH' }
    $spec = @{ system = [string]$job.system; user = [string]$job.user }
    if ($Cfg.gptModel) { $spec.model = [string]$Cfg.gptModel }
    [IO.File]::WriteAllText((Join-Path $dir 'job.json'), ($spec | ConvertTo-Json -Compress), $Utf8)
    $line = '"' + $py + '" "' + (Join-Path $Root 'gpt.py') + '" "' + $dir + '" > "' + (Join-Path $dir 'log.txt') + '" 2>&1'
    $j.proc = Start-Cmd $line $Root
  }
  elseif ($kind -eq 'render') {
    $py = Find-Py
    if (-not $py) { throw 'Python (py) is not installed or not on PATH' }
    $n = [int]$job.jobs; if ($Cfg.renderJobs) { $n = [int]$Cfg.renderJobs }; if ($n -lt 1) { $n = 1 }
    $env:PYTHONUNBUFFERED = '1'
    $env:PYTHONIOENCODING = 'utf-8'
    $line = '"' + $py + '" make_short.py "projects/' + $j.project + '" --jobs ' + $n + ' > "' + (Join-Path $dir 'render.log') + '" 2>&1'
    $j.proc = Start-Cmd $line $Pipeline
  }
  else { throw "unknown job kind $kind" }
  $Jobs[$id] = $j
  Log "job $id $kind started (pid $($j.proc.Id))"
}

function Stop-Job2([int]$id, [string]$why) {
  $j = $Jobs[$id]; if (-not $j) { return }
  try { & taskkill.exe /PID $j.proc.Id /T /F 2>&1 | Out-Null } catch {}
  $Jobs.Remove($id)
  Log "job $id stopped: $why"
}

# The short argument shown next to a tool name: the file, command or address it works on.
function Tool-Arg($inp) {
  if (-not $inp) { return '' }
  foreach ($k in @('file_path', 'command', 'pattern', 'url', 'path', 'description', 'subject')) {
    $v = $inp.$k
    if ($v -is [string] -and $v.Trim()) {
      $v = ($v -replace '\s+', ' ').Trim()
      if ($k -eq 'file_path' -or $k -eq 'path') { $v = Split-Path -Leaf $v }
      if ($v.Length -gt 90) { $v = $v.Substring(0, 90) }
      return $v
    }
  }
  return ''
}

# Reads the new complete lines of a Claude Code stream: what it does now and how much of its plan is done.
function Read-Stream($j) {
  $file = Join-Path $j.dir 'out.json'
  if (-not (Test-Path $file)) { return }
  $fs = $null
  try {
    $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    if ($fs.Length -le $j.pos) { return }
    $n = [int][math]::Min($fs.Length - $j.pos, 64MB)
    $buf = New-Object byte[] $n
    [void]$fs.Seek($j.pos, [IO.SeekOrigin]::Begin)
    $got = 0
    while ($got -lt $n) { $r = $fs.Read($buf, $got, $n - $got); if ($r -le 0) { break }; $got += $r }
  } finally { if ($fs) { $fs.Dispose() } }
  if ($got -le 0) { return }
  $end = [Array]::LastIndexOf($buf, [byte]10, $got - 1)
  if ($end -lt 0) { return }
  $j.pos += $end + 1
  foreach ($line in $Utf8.GetString($buf, 0, $end).Split("`n")) {
    $line = $line.Trim()
    # The CLI does not keep "type" first in the object: look for it anywhere, then check the parsed value.
    if (-not $line.Contains('"type":"assistant"')) { continue }
    try { $ev = $line | ConvertFrom-Json } catch { continue }
    if ($ev.type -ne 'assistant') { continue }
    $j.turns++
    $sub = [bool]$ev.parent_tool_use_id
    foreach ($c in @($ev.message.content)) {
      if (-not $c -or $c.type -ne 'tool_use') { continue }
      $j.act = [string]$c.name + '|' + (Tool-Arg $c.input)
      if ($sub) { continue }
      if ($c.name -eq 'TodoWrite' -and $c.input.todos) {
        $all = @($c.input.todos)
        $j.todo = @{ total = $all.Count; done = @($all | Where-Object { $_.status -eq 'completed' }).Count }
      } elseif ($c.name -eq 'TaskCreate') { $j.tasks.made++ }
      elseif ($c.name -eq 'TaskUpdate' -and $c.input.taskId) {
        $k = [string]$c.input.taskId
        if ($c.input.status -eq 'completed') { $j.tasks.done[$k] = 1 }
        elseif ($c.input.status -eq 'deleted') { $j.tasks.gone[$k] = 1; $j.tasks.done.Remove($k) }
        elseif ($c.input.status) { $j.tasks.done.Remove($k) }
      }
    }
  }
}

function Claude-Progress($j) {
  Read-Stream $j
  $total = 0; $done = 0
  if ($j.todo) { $total = [int]$j.todo.total; $done = [int]$j.todo.done }
  elseif ($j.tasks.made -gt 0) { $total = [int]($j.tasks.made - $j.tasks.gone.Count); $done = [int]$j.tasks.done.Count }
  if ($total -le 0) {
    # No plan list in this session: a curve on elapsed time that nears 95 and never reaches it.
    $typical = if ($j.kind -eq 'storyboard') { 1500 } else { 90 }
    $t = ((Get-Date) - $j.started).TotalSeconds
    return [math]::Min(95, [math]::Round(3 + 92 * (1 - [math]::Exp(-$t / $typical))))
  }
  if ($done -gt $total) { $done = $total }
  return [math]::Min(95, [math]::Round(5 + 90 * $done / $total))
}

function Gpt-Progress($j) {
  $f = Join-Path $j.dir 'progress.json'
  if (-not (Test-Path $f)) { $j.act = 'gpt|0'; return 3 }
  try { $chars = [int](([IO.File]::ReadAllText($f, $Utf8) | ConvertFrom-Json).chars) } catch { return 3 }
  $j.act = 'gpt|' + $chars
  return [math]::Min(95, [math]::Round(5 + 90 * $chars / 5000))
}

# make_short.py prints "[plan] N shots", then "[blender] <shot> <fn>: F frames" when a shot starts
# or ": cached" when it is skipped. A started shot writes frames into build/frames/<shot>/ and becomes
# build/clips/<shot>.mp4 when it is done. Progress = finished shots plus the frames of the ones in work.
function Render-Progress($j) {
  $log = Join-Path $j.dir 'render.log'
  if (-not (Test-Path $log)) { $j.act = 'render-prep'; return 1 }
  $text = ''
  try {
    $fs = New-Object IO.FileStream($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $sr = New-Object IO.StreamReader($fs, $Utf8); $text = $sr.ReadToEnd() } finally { $fs.Dispose() }
  } catch { return $null }
  if ($text -match 'DONE ->') { $j.act = 'render-asm'; return 99 }
  if ($text -notmatch '\[plan\] (\d+) shots') { $j.act = 'render-prep'; return 2 }
  $total = [int]$Matches[1]
  $started = @{}
  $cached = 0
  foreach ($m in [regex]::Matches($text, '\[blender\] (\S+) \S+: (\d+) frames')) { $started[$m.Groups[1].Value] = [int]$m.Groups[2].Value }
  $cached = [regex]::Matches($text, '\[blender\] \S+ \S+: cached').Count
  $proj = Join-Path $Pipeline ('projects\' + $j.project)
  $done = 0.0
  foreach ($shot in $started.Keys) {
    $clipFile = Join-Path $proj ('build\clips\' + $shot + '.mp4')
    if ((Test-Path $clipFile) -and (Get-Item $clipFile).LastWriteTime -ge $j.started) { $done += 1; continue }
    $fd = Join-Path $proj ('build\frames\' + $shot)
    if ((Test-Path $fd) -and $started[$shot] -gt 0) { $done += [math]::Min(1.0, @(Get-ChildItem -Path $fd -File).Count / $started[$shot]) }
  }
  $finished = $cached + $done
  if ($finished -ge $total) { $j.act = 'render-asm' } else { $j.act = 'render-shot|' + [math]::Min($total, [math]::Floor($finished) + 1) + '|' + $total }
  return [math]::Min(98, [math]::Round(3 + 95 * $finished / $total))
}

# Every loop: send progress when it changed, and at least every 30 s so the server knows the job is alive.
function Update-Progress([int]$id) {
  $j = $Jobs[$id]
  $p = $null
  try {
    if ($j.kind -eq 'gpt') { $p = Gpt-Progress $j }
    elseif ($j.kind -eq 'render') { $p = Render-Progress $j }
    else { $p = Claude-Progress $j }
  } catch { Log "job $id progress read failed: $($_.Exception.Message)" }
  if ($null -eq $p) { return }
  $sig = "$p|$($j.act)"
  if ($sig -eq $j.sig -and ((Get-Date) - $j.sent).TotalSeconds -lt 30) { return }
  $j.sig = $sig; $j.sent = Get-Date
  Report $id $j.kind @{ status = 'work'; progress = $p; act = $j.act }
}

function Read-Text([string]$path, [int]$tail) {
  if (-not (Test-Path $path)) { return '' }
  $t = [IO.File]::ReadAllText($path, $Utf8).Trim()
  if ($tail -gt 0 -and $t.Length -gt $tail) { $t = $t.Substring($t.Length - $tail) }
  return $t
}

# A finished process: read its answer and tell the dashboard.
function Finish-Job([int]$id) {
  $j = $Jobs[$id]; $Jobs.Remove($id)
  $mins = [math]::Max(1, [int]((Get-Date) - $j.started).TotalMinutes)
  $code = $j.proc.ExitCode
  if ($j.kind -eq 'gpt') {
    $out = Join-Path $j.dir 'out.md'
    if ($code -eq 0 -and (Test-Path $out)) { Report $id 'gpt' @{ status = 'done'; result = (Read-Text $out 0) } }
    else { Report $id 'gpt' @{ status = 'fail'; note = 'ChatGPT did not answer'; result = ((Read-Text (Join-Path $j.dir 'err.txt') 1500) + "`n" + (Read-Text (Join-Path $j.dir 'log.txt') 1500)).Trim() } }
  }
  elseif ($j.kind -eq 'render') {
    $mp4 = Join-Path $Pipeline ('projects\' + $j.project + '\output\' + $j.project + '.mp4')
    $log = Read-Text (Join-Path $j.dir 'render.log') 1500
    if ($code -eq 0 -and (Test-Path $mp4) -and (Get-Item $mp4).LastWriteTime -ge $j.started) { Report $id 'render' @{ status = 'done'; result = $mp4; note = "$mins min" } }
    else { Report $id 'render' @{ status = 'fail'; note = "Render stopped (exit $code)"; result = $log } }
  }
  else {
    $raw = Read-Text (Join-Path $j.dir 'out.json') 0
    $res = $null
    $lines = $raw -split "`r?`n"
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
      if (-not $lines[$i].Contains('"type":"result"')) { continue }
      try { $o = $lines[$i] | ConvertFrom-Json; if ($o.type -eq 'result') { $res = $o; break } } catch {}
    }
    if (-not $res -or $null -eq $res.result -or $res.is_error) {
      $tail = ((Read-Text (Join-Path $j.dir 'err.txt') 1000) + "`n" + $(if ($res) { [string]$res.result } else { $raw.Substring([math]::Max(0, $raw.Length - 1000)) })).Trim()
      Report $id $j.kind @{ status = 'fail'; note = "Claude Code stopped (exit $code)"; result = $tail }
    } else {
      Report $id $j.kind @{ status = 'done'; result = [string]$res.result; note = "$mins min" }
    }
  }
  Log "job $id $($j.kind) finished (exit $code, $mins min)"
}

Log "receiver started, claude = $(Find-Claude), python = $(Find-Py), videoRoot = $VideoRoot"
$lastError = ''; $connected = $false
while ($true) {
  try {
    foreach ($id in @($Jobs.Keys)) {
      $j = $Jobs[$id]
      $limit = if ($j.kind -eq 'render') { [int]$Cfg.renderMaxMinutes } else { [int]$Cfg.maxMinutes }
      if ($j.proc.HasExited) { Finish-Job $id }
      elseif (((Get-Date) - $j.started).TotalMinutes -gt $limit) {
        Stop-Job2 $id 'time limit'
        Report $id $j.kind @{ status = 'fail'; note = "Stopped after $limit min" }
      }
      else { Update-Progress $id }
    }
    if ($Jobs.Count -eq 0 -and (Stamp) -ne $StartStamp) {
      Log 'script or settings changed, restarting'
      $mutex.ReleaseMutex()
      Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Self + '"')
      exit 0
    }
    $renderBusy = @($Jobs.Values | Where-Object { $_.kind -eq 'render' }).Count -gt 0
    $poll = Api '/api/agent/poll' @{
      host = $env:COMPUTERNAME; running = @($Jobs.Keys | ForEach-Object { [int]$_ }); capacity = [int]($Cfg.maxParallel - $Jobs.Count)
      renderBusy = $renderBusy; gpu = (Gpu-Load); gpuLimit = [int]$Cfg.gpuLimit; renderJobs = [int]$Cfg.renderJobs
    }
    if ($lastError -ne '' -or -not $connected) { Log 'connected to the dashboard'; $connected = $true }
    $lastError = ''
    foreach ($id in @($poll.cancel)) { if ($null -ne $id) { Stop-Job2 ([int]$id) 'removed on the dashboard' } }
    if ($poll.job) {
      try { Start-Job2 $poll.job } catch { Report ([int]$poll.job.id) ([string]$poll.job.kind) @{ status = 'fail'; note = 'Could not start the job'; result = $_.Exception.Message } }
    }
    Start-Sleep -Seconds 5
  } catch {
    $m = $_.Exception.Message
    if ($m -ne $lastError) { Log "loop error: $m"; $lastError = $m }   # one line per distinct problem
    Start-Sleep -Seconds 20
  }
}
