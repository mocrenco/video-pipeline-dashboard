# Установка приёмщика видео-конвейера для текущего пользователя Windows. Можно запускать повторно: токен сохраняется.
# Запуск: двойной клик по install.cmd. Файл сохранён в UTF-8 с BOM, чтобы PowerShell 5.1 читал русский текст.

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = $PSScriptRoot
$LogFile = Join-Path $Root 'install-log.txt'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
function Say([string]$msg, [string]$color = 'Gray') {
  Write-Host $msg -ForegroundColor $color
  Add-Content -Path $LogFile -Encoding UTF8 -Value ('{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
}

try {
  Say "--- install, PowerShell $($PSVersionTable.PSVersion), $([Environment]::OSVersion.VersionString)"
  $Cfg = [IO.File]::ReadAllText((Join-Path $Root 'settings.json'), $Utf8) | ConvertFrom-Json
  $WorkDir = [string]$Cfg.videoRoot
  if (-not (Test-Path (Join-Path $WorkDir 'shorts-pipeline\make_short.py'))) { Say "0. Не нашёл shorts-pipeline\make_short.py в папке $WorkDir. Поправь videoRoot в settings.json." 'Yellow' }
  if (([string]$Cfg.url) -match 'CHANGE-ME') { Say '0. В settings.json в поле url ещё нет адреса сайта. Впиши адрес и запусти install.cmd ещё раз.' 'Yellow' }

  # 1. Токен: создаётся здесь и хранится вне этой папки. Кроме этого ПК он должен попасть только в Cloudflare.
  $TokenDir = Join-Path $env:LOCALAPPDATA 'video-pipeline-receiver'
  $TokenFile = Join-Path $TokenDir 'token.txt'
  New-Item -ItemType Directory -Force -Path $TokenDir | Out-Null
  if (-not (Test-Path $TokenFile)) {
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    [IO.File]::WriteAllText($TokenFile, (-join ($bytes | ForEach-Object { $_.ToString('x2') })), $Utf8)
    Say '1. Токен создан.' 'Green'
  } else { Say '1. Токен уже есть, оставляю прежний.' 'Green' }
  $Token = ([IO.File]::ReadAllText($TokenFile)).Trim()

  # 2. Claude Code CLI
  $claude = $null
  $c = Get-Command ([string]$Cfg.claude) -ErrorAction SilentlyContinue
  if ($c) { $claude = $c.Source }
  else { foreach ($p in @((Join-Path $env:USERPROFILE '.local\bin\claude.exe'), (Join-Path $env:APPDATA 'npm\claude.cmd'))) { if (Test-Path $p) { $claude = $p; break } } }
  $claudeOk = $false
  if (-not $claude) {
    Say '2. Claude Code CLI не найден. Поставь его по инструкции https://code.claude.com/docs/en/setup , запусти в терминале команду claude, войди в аккаунт и запусти install.cmd ещё раз.' 'Yellow'
  } else {
    Say "2. Claude Code CLI: $claude"
    $ver = ''; try { $ver = (& $claude --version 2>&1 | Out-String).Trim() } catch { $ver = $_.Exception.Message }
    Say "   версия: $ver"
    # Пробный запуск тем же способом, каким приёмщик запускает задачи.
    $t = Join-Path $Root 'jobs\selftest'
    New-Item -ItemType Directory -Force -Path $t | Out-Null
    $prompt = Join-Path $t 'prompt.txt'; $out = Join-Path $t 'out.json'; $err = Join-Path $t 'err.txt'
    [IO.File]::WriteAllText($prompt, 'Reply with the single word OK and nothing else.', $Utf8)
    Remove-Item -Force -ErrorAction SilentlyContinue $out, $err
    $line = '/d /c ""' + $claude + '" ' + ((@('-p', '--output-format', 'json') + @($Cfg.claudeArgs)) -join ' ') + ' < "' + $prompt + '" > "' + $out + '" 2> "' + $err + '""'
    Say '   пробный запуск Claude Code, до 3 минут...'
    $p = Start-Process -FilePath $env:ComSpec -ArgumentList $line -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(180000)) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null; Say '   пробный запуск не уложился в 3 минуты, остановлен.' 'Yellow' }
    $o = if (Test-Path $out) { [IO.File]::ReadAllText($out, $Utf8) } else { '' }
    $e = if (Test-Path $err) { [IO.File]::ReadAllText($err, $Utf8) } else { '' }
    Say "   код выхода: $($p.ExitCode)"
    Say ('   stdout: ' + $o.Substring(0, [math]::Min(700, $o.Length)))
    if ($e.Trim()) { Say ('   stderr: ' + $e.Substring(0, [math]::Min(700, $e.Length))) }
    try { $r = $o | ConvertFrom-Json; if ($r.result -and -not $r.is_error) { $claudeOk = $true } } catch {}
    if ($claudeOk) { Say '   Claude Code отвечает.' 'Green' }
    else { Say '   Claude Code не ответил как надо. Если он просит войти: открой терминал, набери claude, войди в аккаунт и запусти install.cmd ещё раз.' 'Yellow' }
  }

  # 2б. Python, ключ OpenAI, видеокарта
  if (Get-Command py -ErrorAction SilentlyContinue) { Say '   Python есть.' 'Green' } else { Say '   Python (py) не найден: шаги ChatGPT и рендер не заработают.' 'Yellow' }
  if ([Environment]::GetEnvironmentVariable('OPENAI_API_KEY', 'User') -or $env:OPENAI_API_KEY) { Say '   Ключ OPENAI_API_KEY есть.' 'Green' } else { Say '   Нет переменной OPENAI_API_KEY: шаг ChatGPT не заработает.' 'Yellow' }
  if ((Get-Command nvidia-smi -ErrorAction SilentlyContinue) -or (Test-Path 'C:\Windows\System32\nvidia-smi.exe')) { Say '   nvidia-smi есть: загрузка GPU будет видна на сайте.' 'Green' } else { Say '   nvidia-smi не найден: загрузку GPU сайт не покажет.' 'Yellow' }

  # 3. Автозапуск с Windows: ярлык в папке «Автозагрузка», права администратора не нужны.
  $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'video-pipeline-receiver.lnk'
  $s = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk)
  $s.TargetPath = (Get-Command powershell.exe).Source
  $s.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Root 'receiver.ps1') + '"'
  $s.WorkingDirectory = $Root
  $s.WindowStyle = 7
  $s.Save()
  Say "3. Автозапуск настроен: $lnk" 'Green'

  # 4. Связь с дешбордом
  $linked = $false
  try {
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('Authorization', 'Bearer ' + $Token); $wc.Headers.Add('Content-Type', 'application/json')
    $null = $wc.UploadString(([string]$Cfg.url).TrimEnd('/') + '/api/agent/poll', 'POST', '{"host":"install-check","running":[],"capacity":0}')
    $linked = $true
    Say '4. Дешборд принял токен.' 'Green'
  } catch {
    $code = 0; try { $code = [int]$_.Exception.InnerException.Response.StatusCode } catch {}
    if ($code -eq 0) { try { $code = [int]$_.Exception.Response.StatusCode } catch {} }
    Say "4. Дешборд пока не принимает токен (ответ $code)." 'Yellow'
    Set-Clipboard -Value $Token
    Say '   Токен скопирован в буфер обмена. Вставь его в Cloudflare: Worker video-pipeline-dashboard, Settings, Variables and Secrets,' 'Yellow'
    Say '   добавь секрет с именем AGENT_TOKEN, тип Secret, значение из буфера. В чаты токен не вставляй.' 'Yellow'
    Say '   После сохранения запусти install.cmd ещё раз.' 'Yellow'
  }

  # 5. Запуск приёмщика
  Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Root 'receiver.ps1') + '"')
  Say '5. Приёмщик запущен в фоне (если уже работал, второй экземпляр сам закроется).' 'Green'
  if ($claudeOk -and $linked) { Say 'ГОТОВО: всё работает. На сайте вверху должно появиться «ПК: на связи».' 'Green' }
  else { Say 'НЕ ВСЁ ГОТОВО: смотри жёлтые строки выше.' 'Yellow' }
} catch {
  Say "ОШИБКА: $($_.Exception.Message)" 'Red'
  Say $_.ScriptStackTrace 'Red'
}
