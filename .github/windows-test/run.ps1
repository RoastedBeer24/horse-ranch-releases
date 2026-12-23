# Windows 실기 시험. .github/workflows/windows-test.yml 이 단계별로 부른다.
#   prepare  시험할 판과 한 판 이전 판을 정하고 묶음을 받는다(엔진 묶음은 sha256 확인)
#   install  처음 설치 시험: 게임 묶음 + 엔진 묶음을 풀고 헤드리스로 새 목장 → 몇 주 → 출주·패독·중계 → 결과
#   shots    창 모드로 띄워 스크린샷(되면). 실패해도 작업은 실패로 치지 않는다
#   update   업데이트·엔진 교체 시험: 이전 판을 깔고 시험용 판 목록(엔진 판을 일부러 다르게)으로
#            엔진 묶음 받기 → ranch.exe.new → 다시 시작 때 교체 → 판이 올랐는지, .old 가 치워졌는지 본다
# 게임 쪽 시험 도우미 문법은 개발 레포 game/core/tester.gd. 시험 화면은 늘 기본 설정으로 뜬다.
param([Parameter(Mandatory = $true)][string]$Phase)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Repo = $env:GITHUB_REPOSITORY
$Work = Join-Path $env:GITHUB_WORKSPACE 'wt'
$Out = Join-Path $Work 'out'
New-Item -ItemType Directory -Force $Work, $Out | Out-Null

# 새 목장을 만들고 몇 주 넘긴 뒤 출주 → 패독(0.10.0부터, '출발') → 중계 → 결과 확인 → 상태.
$NewRanch = 'wait:1;state;click:새 목장;click:칸1;click:지역:jp;click:다음;click:다음;click:다음;click:목장을 연다;wait:0.5;click:안내 끄기;call:skip:24;call:enter;click:다음 주 ▶;wait:0.5;click:출발;wait:6;call:skip;wait:1;click:확인;wait:0.5;click?:나중에;wait:0.5;click?:나중에;wait:0.5;state'
# 시험 실패로 치는 줄
$BadPattern = 'SCRIPT ERROR|Parse Error|Failed loading|Cannot open|TEST 단추를 못 찾았다|TEST 모르는 단계|TEST 이 장면에는 test_call 이 없다'

function Summary([string]$s) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $s -Encoding utf8; Write-Host $s }
function Info { Get-Content (Join-Path $Work 'info.json') -Raw -Encoding utf8 | ConvertFrom-Json }
function V([string]$s) { [version]($s.TrimStart('v')) }

# 게임 묶음과 엔진 묶음을 한 폴더에 푼다(둘 다 horse-ranch/ 로 풀린다). 실행 파일 경로를 돌려준다.
function Install-Game([string]$gameZip, [string]$engineZip, [string]$dir) {
  if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
  Expand-Archive -Path $gameZip -DestinationPath $dir
  Expand-Archive -Path $engineZip -DestinationPath $dir -Force
  $exe = Join-Path $dir 'horse-ranch\ranch.exe'
  if (-not (Test-Path $exe) -or -not (Test-Path (Join-Path $dir 'horse-ranch\ranch.pck'))) { throw "설치 폴더에 ranch.exe 나 ranch.pck 가 없다: $dir" }
  return $exe
}

# 게임을 띄워 끝날 때까지(또는 제한 시간까지) 기다린다. 표준 출력 + 게임이 남긴 로그(user://logs)를 합쳐 돌려준다.
# user:// 는 %APPDATA%\horse-ranch 라서 APPDATA 를 시험마다 따로 둔다(다시 시작한 프로세스도 물려받는다).
function Run-Game([string]$exe, [string]$argLine, [string]$appdata, [int]$timeout, [string]$name) {
  New-Item -ItemType Directory -Force $appdata | Out-Null
  $env:APPDATA = $appdata
  $so = Join-Path $Out "$name.stdout.txt"; $se = Join-Path $Out "$name.stderr.txt"
  Write-Host "실행: $exe $argLine"
  $p = Start-Process -FilePath $exe -ArgumentList $argLine -RedirectStandardOutput $so -RedirectStandardError $se -PassThru -NoNewWindow
  $null = $p.Handle
  $timedOut = -not $p.WaitForExit($timeout * 1000)
  if ($timedOut) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; Start-Sleep 2 }
  $code = if ($timedOut) { 'timeout' } else { $p.ExitCode }
  $text = ''
  # 다시 시작한 프로세스가 출력 파일을 물려받아 잡고 있을 수 있어 읽기 실패는 넘긴다.
  foreach ($f in @($so, $se)) { if (Test-Path $f) { try { $text += [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) + "`n" } catch { Write-Host "읽지 못함: $f" } } }
  Save-Logs $appdata $name
  $log = Join-Path $appdata 'horse-ranch\logs\godot.log'
  if (Test-Path $log) { try { $text += "`n# godot.log`n" + (Get-Content $log -Raw -Encoding utf8) } catch { Write-Host "읽지 못함: $log" } }
  Write-Host "끝: $name (종료 코드 $code)"
  Write-Host $text
  return [pscustomobject]@{ Code = $code; TimedOut = $timedOut; Text = $text }
}

function Save-Logs([string]$appdata, [string]$name) {
  $logs = Join-Path $appdata 'horse-ranch\logs'
  if (Test-Path $logs) {
    $dst = Join-Path $Out "$name-logs"
    New-Item -ItemType Directory -Force $dst | Out-Null
    Copy-Item -Path (Join-Path $logs '*') -Destination $dst -Force
  }
}

function Bad-Lines([string]$text) { @($text -split "`n" | Where-Object { $_ -match $BadPattern } | ForEach-Object { $_.Trim() } | Select-Object -Unique) }

# 마지막 STATE 줄(목장 화면)을 읽는다.
function States([string]$text) {
  @($text -split "`n" | Where-Object { $_ -match '^STATE ' } | ForEach-Object { try { $_.Substring(6).Trim() | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
}

# 새 목장 시험을 돌리고 문제 목록을 돌려준다.
function Test-NewRanch([string]$exe, [string]$appdata, [string]$name) {
  $r = Run-Game $exe "--headless -- --test=`"$NewRanch`"" $appdata 240 $name
  $probs = @()
  if ($r.TimedOut) { $probs += '제한 시간(240초) 안에 끝나지 않았다' }
  $probs += Bad-Lines $r.Text
  $st = States $r.Text
  $ranch = @($st | Where-Object { $_.scene -eq 'ranch' -and $_.date })
  if ($st.Count -eq 0) { $probs += 'STATE 출력이 없다(시험 도우미가 돌지 않았거나 출력을 못 받았다)' }
  elseif ($ranch.Count -eq 0) { $probs += "목장 화면 STATE 가 없다(마지막: $(($st[-1] | ConvertTo-Json -Compress)))" }
  else { $last = $ranch[-1]; Summary "- 목장 상태: $($last.date), 자금 $($last.funds), 명성 $($last.fame), 말 $($last.horses)마리, 창 '$($last.window)'" }
  $title = @($st | Where-Object { $_.scene -eq 'title' })
  return [pscustomobject]@{ Problems = $probs; Title = $(if ($title.Count) { $title[0] } else { $null }); Result = $r }
}

switch ($Phase) {
  'prepare' {
    $target = if ($env:TARGET -and $env:TARGET -ne 'latest') { 'v' + $env:TARGET.TrimStart('v') } else { (gh release view -R $Repo --json tagName -q .tagName) }
    $rels = gh api "repos/$Repo/releases?per_page=100" | ConvertFrom-Json
    $t = $rels | Where-Object { $_.tag_name -eq $target }
    if (-not $t) { throw "릴리스 $target 가 없다" }
    $prev = $rels | Where-Object { (V $_.tag_name) -lt (V $target) -and ($_.assets.name -match '-game\.zip$') } | Sort-Object { V $_.tag_name } -Descending | Select-Object -First 1
    foreach ($r in @($t) + @($prev | Where-Object { $_ })) {
      $d = Join-Path $Work $r.tag_name
      gh release download $r.tag_name -R $Repo -D $d -p 'manifest.json' -p '*-game.zip' --clobber
      if ($LASTEXITCODE -ne 0) { throw "$($r.tag_name) 묶음을 받지 못했다" }
    }
    $m = Get-Content (Join-Path $Work "$target\manifest.json") -Raw -Encoding utf8 | ConvertFrom-Json
    $e = $m.engine_pkg
    if (-not $e.url) { throw '판 목록에 engine_pkg 가 없다' }
    $ez = Join-Path $Work "ranch-engine-$($e.version).zip"
    Invoke-WebRequest -Uri $e.url -OutFile $ez
    $h = (Get-FileHash $ez -Algorithm SHA256).Hash.ToLower()
    if ($e.sha256 -and $h -ne $e.sha256.ToLower()) { throw "엔진 묶음 체크섬이 다르다: $h" }
    $info = [ordered]@{ target = $target; version = $m.version; base = $m.base; engine = $m.engine; engine_zip = $ez
      game_zip = (Get-ChildItem (Join-Path $Work "$target\*-game.zip"))[0].FullName
      prev = $(if ($prev) { $prev.tag_name } else { '' })
      prev_zip = $(if ($prev) { (Get-ChildItem (Join-Path $Work "$($prev.tag_name)\*-game.zip"))[0].FullName } else { '' }) }
    $info | ConvertTo-Json | Set-Content (Join-Path $Work 'info.json') -Encoding utf8
    Summary "## Windows 실기 시험: $target"
    Summary "- 엔진 묶음: $($e.url) (sha256 확인)"
    Summary "- 업데이트 시험의 이전 판: $(if ($prev) { $prev.tag_name } else { '없음' })"
  }

  'install' {
    $i = Info
    $exe = Install-Game $i.game_zip $i.engine_zip (Join-Path $Work 'inst')
    Summary "### 처음 설치 시험"
    $res = Test-NewRanch $exe (Join-Path $Work 'appdata-inst') 'install'
    if ($res.Title -and $res.Title.version -and $res.Title.version -ne $i.version) { $res.Problems += "제목 화면 판이 $($res.Title.version) (기대 $($i.version))" }
    if ($res.Problems.Count) {
      Summary "- **실패**"; $res.Problems | ForEach-Object { Summary "  - $_" }
      exit 1
    }
    Summary "- 성공: 헤드리스로 새 목장 → 24주 넘기기 → 출주·패독·중계 → 결과, SCRIPT ERROR 없음"
  }

  'shots' {
    # 창 모드 스크린샷. 그래픽 카드가 없어도 Godot 의 호환 렌더러는 ANGLE(D3D11/WARP)로 넘어간다.
    # 안 되면 Mesa llvmpipe(opengl32.dll)를 실행 파일 옆에 두고 opengl3 로 다시 해 본다.
    $i = Info
    $exe = Install-Game $i.game_zip $i.engine_zip (Join-Path $Work 'inst-shot')
    $sd = ($Out -replace '\\', '/') + '/shots'
    New-Item -ItemType Directory -Force $sd | Out-Null
    $steps = "wait:1.5;shot:$sd/1-title.png;click:새 목장;click:칸1;click:지역:jp;click:다음;click:다음;click:다음;click:목장을 연다;wait:1;click:안내 끄기;wait:1;shot:$sd/2-ranch.png;call:skip:24;call:enter;click:다음 주 ▶;wait:1;shot:$sd/3-paddock.png;click:출발;wait:8;shot:$sd/4-race.png;call:skip;wait:1;shot:$sd/5-result.png"
    Summary "### 스크린샷(창 모드)"
    $r = Run-Game $exe "-- --size=1280x720 --test=`"$steps`"" (Join-Path $Work 'appdata-shot') 240 'shots'
    if ($r.Text -notmatch 'SHOT \S+ ok') {
      Write-Host '기본 렌더러로 찍지 못했다. Mesa llvmpipe 로 다시 해 본다'
      $rel = gh api repos/pal1000/mesa-dist-win/releases/latest | ConvertFrom-Json
      $a = $rel.assets | Where-Object { $_.name -match 'release-msvc\.7z$' } | Select-Object -First 1
      $mz = Join-Path $Work 'mesa.7z'
      Invoke-WebRequest -Uri $a.browser_download_url -OutFile $mz
      & 7z e $mz 'x64\opengl32.dll' 'x64\libgallium_wgl.dll' 'x64\libglapi.dll' "-o$(Split-Path $exe)" -y | Out-Null
      $env:GALLIUM_DRIVER = 'llvmpipe'
      $r = Run-Game $exe "--rendering-driver opengl3 -- --size=1280x720 --test=`"$steps`"" (Join-Path $Work 'appdata-shot2') 300 'shots-mesa'
      Summary "- Mesa llvmpipe ($($a.name)) 로 찍음"
    }
    $n = @(Get-ChildItem "$sd\*.png" -ErrorAction SilentlyContinue).Count
    Summary "- 찍은 화면 $n 장(artifact 의 shots/)"
    $bad = Bad-Lines $r.Text
    if ($bad.Count) { Summary "- 경고: $($bad -join ' / ')" }
    if ($n -eq 0) { exit 1 }
  }

  'update' {
    $i = Info
    Summary "### 업데이트·엔진 교체 시험"
    if (-not $i.prev) { Summary '- 이전 게임 묶음이 있는 판이 없어 건너뜀'; exit 0 }
    $exe = Install-Game $i.prev_zip $i.engine_zip (Join-Path $Work 'upd')
    $dir = Split-Path $exe
    # 시험용 판 목록: 시험할 판 그대로에 엔진 판만 일부러 다르게 둔다 → 엔진 묶음도 받고 다시 시작 때 갈아 끼운다.
    $srv = Join-Path $Work 'srv'
    New-Item -ItemType Directory -Force $srv | Out-Null
    $m = Get-Content (Join-Path $Work "$($i.target)\manifest.json") -Raw -Encoding utf8 | ConvertFrom-Json
    $m.engine = "$($m.engine)-test"
    $m | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $srv 'manifest.json') -Encoding utf8NoBOM
    $http = Start-Process python -ArgumentList '-m', 'http.server', '8765', '--bind', '127.0.0.1', '--directory', $srv -PassThru -WindowStyle Hidden
    Start-Sleep 2
    $appdata = Join-Path $Work 'appdata-upd'
    $t0 = Get-Date
    $probs = @(); $warns = @()
    # 제목 화면의 '받기' → (엔진 묶음 → ranch.exe.new, 패치) → '다시 시작'. 구판에도 있는 단추라 이전 판에서 그대로 돈다.
    $steps = 'wait:8;state;click:받기;wait:90;state;click:다시 시작;wait:2;state'
    $r = Run-Game $exe "--headless -- --update-url=http://127.0.0.1:8765/manifest.json --test=`"$steps`"" $appdata 200 'update-1'
    if ($r.TimedOut) { $probs += '받기 단계가 제한 시간 안에 끝나지 않았다' }
    $probs += Bad-Lines $r.Text
    # 다시 시작한 프로세스. 0.11.0 부터는 헤드리스·시험 인자를 이어받아 같은 단계를 돌고 스스로 끝난다.
    # 그 전 판은 창 모드의 보통 실행으로 뜨므로 잠시 기다렸다가 끈다.
    $carry = (V $i.prev) -ge [version]'0.11.0'
    $child = $null
    for ($k = 0; $k -lt 20 -and -not $child; $k++) { Start-Sleep 1; $child = Get-Process ranch -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe } | Select-Object -First 1 }
    if (-not $child) { $probs += '다시 시작한 게임 프로세스가 보이지 않는다' }
    else {
      if ($carry) { if (-not $child.WaitForExit(200000)) { $probs += '다시 시작한 게임이 시험 단계를 끝내지 않았다'; Stop-Process -Id $child.Id -Force } }
      else { Start-Sleep 25; Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue }
      Start-Sleep 2
    }
    Save-Logs $appdata 'update-2'
    $oldGone = -not (Test-Path "$exe.old")
    if (Test-Path "$exe.new") { $probs += 'ranch.exe.new 가 남아 있다(갈아 끼우지 못함)' }
    if ((Get-Item $exe).LastWriteTime -lt $t0) { $probs += 'ranch.exe 가 바뀌지 않았다(엔진 교체가 일어나지 않음)' } else { Summary '- 엔진 교체: 엔진 묶음 받기 → ranch.exe.new → 다시 시작 때 ranch.exe 로 갈아 끼움' }
    if (-not $oldGone) { if ($carry) { $probs += '다시 시작한 뒤 ranch.exe.old 가 남았다' } else { $warns += "다시 시작한 뒤 .old 가 남았다($($i.prev) 의 다시 시작은 창 모드로 떠서 확인을 다음 실행으로 미룸)" } }
    else { Summary '- 다시 시작한 게임이 ranch.exe.old 를 치움' }
    $pj = Join-Path $appdata 'horse-ranch\update\patch.json'
    if (-not (Test-Path $pj)) { $probs += 'user://update/patch.json 이 없다(패치를 받지 못함)' }
    else { $pv = (Get-Content $pj -Raw -Encoding utf8 | ConvertFrom-Json).version; if ($pv -ne $i.version) { $probs += "받은 패치 판이 $pv (기대 $($i.version))" } else { Summary "- 패치 받음: $($i.prev) → $pv" } }
    Stop-Process -Id $http.Id -Force -ErrorAction SilentlyContinue
    # 업데이트한 설치본으로 처음 설치 시험을 다시 돌린다(패치가 얹혀 새 판 화면이 떠야 한다. 이때도 .old 를 치운다).
    $res = Test-NewRanch $exe $appdata 'update-after'
    $probs += $res.Problems
    if ($res.Title -and $res.Title.version) { if ($res.Title.version -ne $i.version) { $probs += "업데이트 뒤 판이 $($res.Title.version) (기대 $($i.version))" } else { Summary "- 업데이트 뒤 제목 화면 판: $($res.Title.version)" } }
    if (Test-Path "$exe.old") { $probs += '업데이트 뒤 실행에서도 ranch.exe.old 가 남았다' }
    $warns | ForEach-Object { Summary "- 경고: $_" }
    if ($probs.Count) { Summary '- **실패**'; $probs | ForEach-Object { Summary "  - $_" }; exit 1 }
    Summary '- 성공: 업데이트한 설치본에서 새 목장 시험도 통과'
  }
}
