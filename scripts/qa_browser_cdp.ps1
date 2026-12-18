param(
    [ValidateSet("local", "live")]
    [string]$Mode = "local",
    [string]$LiveUrl = "https://gunplaset.arglobe.workers.dev/",
    [switch]$CaptureScreenshots
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir
$edgePath = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
if (-not (Test-Path $edgePath)) {
    $edgePath = "${env:ProgramFiles}\Microsoft\Edge\Application\msedge.exe"
}
if (-not (Test-Path $edgePath)) {
    Write-Error "Microsoft Edge executable not found."
    exit 1
}

# Find free TCP port for CDP
$tcpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcpListener.Start()
$cdpPort = ($tcpListener.LocalEndpoint).Port
$tcpListener.Stop()

$localServerJob = $null
$targetUrl = $LiveUrl

if ($Mode -eq "local") {
    $httpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $httpListener.Start()
    $httpPort = ($httpListener.LocalEndpoint).Port
    $httpListener.Stop()
    $targetUrl = "http://127.0.0.1:$httpPort/"
    $localServerJob = Start-Job -ScriptBlock {
        param($baseDir, $port)
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://127.0.0.1:$port/")
        $listener.Start()
        $mimeMap = @{
            ".html" = "text/html; charset=utf-8"
            ".js"   = "application/javascript; charset=utf-8"
            ".json" = "application/json; charset=utf-8"
            ".css"  = "text/css; charset=utf-8"
            ".jpg"  = "image/jpeg"
            ".jpeg" = "image/jpeg"
            ".png"  = "image/png"
            ".webp" = "image/webp"
            ".svg"  = "image/svg+xml"
            ".ico"  = "image/x-icon"
        }
        $mockCloudJson = "{}"
        $mockCloudUpdatedAt = $null
        $mockSyncCalls = 0
        $mockIgnoreSyncUntilGet = $false
        try {
            while ($listener.IsListening) {
                $ctx = $listener.GetContext()
                $reqPath = $ctx.Request.Url.AbsolutePath
                $reqMethod = $ctx.Request.HttpMethod
                if ($reqPath -eq "/__shutdown") {
                    $ctx.Response.StatusCode = 200
                    $ctx.Response.Close()
                    break
                }
                if ($reqPath -eq "/") { $reqPath = "/index.html" }

                # Local-QA-only Stateful Mock API & Cloud State Inspector (Zero Production Backdoor)
                if ($reqPath -eq "/__qa/cloud_state") {
                    if ($reqMethod -eq "POST") {
                        $reader = New-Object System.IO.StreamReader($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
                        $rawBody = $reader.ReadToEnd()
                        $reader.Close()
                        try {
                            $parsed = $rawBody | ConvertFrom-Json
                            if ($null -ne $parsed.collection) {
                                $colJson = $parsed.collection | ConvertTo-Json -Depth 10 -Compress
                                if (-not $colJson -or $colJson -eq "null") { $colJson = "{}" }
                                $mockCloudJson = $colJson
                            } else {
                                $mockCloudJson = "{}"
                            }
                            if ($parsed.resetSyncCalls -eq $true) { $mockSyncCalls = 0 }
                            $mockIgnoreSyncUntilGet = ($parsed.ignoreSyncUntilGet -eq $true)
                            $mockCloudUpdatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                        } catch {}
                    }
                    $updPart = if ($mockCloudUpdatedAt) { '"' + $mockCloudUpdatedAt + '"' } else { "null" }
                    $respJson = '{"success":true,"collection":' + $mockCloudJson + ',"updatedAt":' + $updPart + ',"syncCalls":' + $mockSyncCalls + '}'
                    $ctx.Response.StatusCode = 200
                    $ctx.Response.ContentType = "application/json; charset=utf-8"
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($respJson)
                    $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
                    $ctx.Response.Close()
                    continue
                }

                if ($reqPath.StartsWith("/api/")) {
                    $ctx.Response.ContentType = "application/json; charset=utf-8"
                    if ($reqPath -eq "/api/auth/google" -and $reqMethod -eq "POST") {
                        $respJson = '{"success":true,"mode":"local_qa","isAdmin":false,"profile":{"user_id":"qa_user_001","email":"qa@gunplaset.local","country":"KR","region":"서울특별시","age_group":"30s","gender":"U","privacy_agreed_at":"2026-12-16T00:00:00Z","privacy_policy_version":"v2.0","email_opt_in":0,"supporter_note":""},"user":{"userId":"qa_user_001","email":"qa@gunplaset.local","name":"QA Builder","picture":""}}'
                        $ctx.Response.StatusCode = 200
                    } elseif ($reqPath -eq "/api/collection" -and $reqMethod -eq "GET") {
                        $authH = $ctx.Request.Headers["Authorization"]
                        if (-not $authH -or -not $authH.StartsWith("Bearer ")) {
                            $ctx.Response.StatusCode = 401
                            $respJson = '{"error":"Unauthorized"}'
                        } else {
                            $mockIgnoreSyncUntilGet = $false
                            $updPart = if ($mockCloudUpdatedAt) { '"' + $mockCloudUpdatedAt + '"' } else { "null" }
                            $ctx.Response.StatusCode = 200
                            $respJson = '{"success":true,"collection":' + $mockCloudJson + ',"updatedAt":' + $updPart + '}'
                        }
                    } elseif ($reqPath -eq "/api/collection/sync" -and $reqMethod -eq "POST") {
                        $authH = $ctx.Request.Headers["Authorization"]
                        if (-not $authH -or -not $authH.StartsWith("Bearer ")) {
                            $ctx.Response.StatusCode = 401
                            $respJson = '{"error":"Unauthorized"}'
                        } else {
                            $reader = New-Object System.IO.StreamReader($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
                            $rawBody = $reader.ReadToEnd()
                            $reader.Close()
                            if (-not $mockIgnoreSyncUntilGet) {
                                try {
                                    $parsed = $rawBody | ConvertFrom-Json
                                    if ($null -ne $parsed.collection) {
                                        $colJson = $parsed.collection | ConvertTo-Json -Depth 10 -Compress
                                        if (-not $colJson -or $colJson -eq "null") { $colJson = "{}" }
                                        $mockCloudJson = $colJson
                                    } else {
                                        $mockCloudJson = "{}"
                                    }
                                } catch {}
                                $mockSyncCalls++
                                $mockCloudUpdatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
                            }
                            $ctx.Response.StatusCode = 200
                            $respJson = '{"success":true,"updatedAt":"' + $mockCloudUpdatedAt + '","syncCalls":' + $mockSyncCalls + '}'
                        }
                    } elseif ($reqPath -eq "/api/radar-overlay") {
                        $ctx.Response.StatusCode = 200
                        $respJson = '{"success":true,"empty":true,"schemaVersion":1,"generatedAt":null,"storeNotices":[],"statusOverrides":{}}'
                    } else {
                        $ctx.Response.StatusCode = 200
                        $respJson = '{"success":true,"mode":"local_qa","totalUsers":1,"countryDistribution":[{"country":"KR","count":1}],"ageDistribution":[{"age_group":"30s","count":1}]}'
                    }
                    $buf = [System.Text.Encoding]::UTF8.GetBytes($respJson)
                    $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
                    $ctx.Response.Close()
                    continue
                }
                $rel = $reqPath.TrimStart('/').Replace('/', '\')
                $full = Join-Path $baseDir $rel
                if ((Test-Path $full) -and -not (Get-Item $full).PSIsContainer) {
                    $ext = [System.IO.Path]::GetExtension($full).ToLower()
                    $ctx.Response.StatusCode = 200
                    $ctx.Response.ContentType = if ($mimeMap.ContainsKey($ext)) { $mimeMap[$ext] } else { "application/octet-stream" }
                    $bytes = [System.IO.File]::ReadAllBytes($full)
                    $ctx.Response.ContentLength64 = $bytes.Length
                    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                } else {
                    $ctx.Response.StatusCode = 404
                    $buf = [System.Text.Encoding]::UTF8.GetBytes("Not Found")
                    $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
                }
                $ctx.Response.Close()
            }
        } catch {} finally {
            if ($listener.IsListening) { $listener.Stop() }
        }
    } -ArgumentList $rootDir, $httpPort
    Start-Sleep -Milliseconds 700
}

$tempProfile = Join-Path $env:TEMP ("gunplaset_cdp_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $tempProfile -Force | Out-Null

$edgeArgs = @(
    "--headless=new",
    "--remote-debugging-port=$cdpPort",
    "--user-data-dir=`"$tempProfile`"",
    "--disable-gpu",
    "--no-first-run",
    "--no-default-browser-check",
    "--window-size=1440,900",
    "about:blank"
)
$edgeProc = Start-Process -FilePath $edgePath -ArgumentList $edgeArgs -PassThru -WindowStyle Hidden

$ws = $null
$results = [ordered]@{
    mode              = $Mode
    targetUrl         = $targetUrl
    passed            = $false
    buildId           = ""
    jsExceptions      = @()
    consoleErrors     = @()
    sameOriginHttpErr = @()
    checks            = @()
    pcOverflow        = $false
    mobileOverflow    = $false
}

function Send-Cdp {
    param($socket, [int]$id, [string]$method, $paramsObj = @{})
    $payload = @{ id = $id; method = $method; params = $paramsObj } | ConvertTo-Json -Depth 6 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    $seg = New-Object System.ArraySegment[byte](,$bytes)
    $socket.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None).Wait()
}

function Receive-CdpUntilId {
    param($socket, [int]$targetId, [string]$originHost, [ref]$resRef, [int]$timeoutMs = 15000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $buf = New-Object byte[] 65536
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $ms = New-Object System.IO.MemoryStream
        do {
            $seg = New-Object System.ArraySegment[byte](,$buf)
            $cts = New-Object System.Threading.CancellationTokenSource($timeoutMs)
            $task = $socket.ReceiveAsync($seg, $cts.Token)
            $task.Wait()
            $r = $task.Result
            $ms.Write($buf, 0, $r.Count)
        } while (-not $r.EndOfMessage)
        $txt = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        $ms.Dispose()
        if (-not $txt) { continue }
        $msg = $txt | ConvertFrom-Json

        if ($msg.method -eq "Runtime.exceptionThrown") {
            $desc = $msg.params.exceptionDetails.text
            if ($msg.params.exceptionDetails.exception.description) { $desc = $msg.params.exceptionDetails.exception.description }
            $resRef.Value.jsExceptions += $desc
        } elseif ($msg.method -eq "Runtime.consoleAPICalled" -and $msg.params.type -eq "error") {
            $argText = ($msg.params.args | ForEach-Object { if ($_.value) { $_.value } elseif ($_.description) { $_.description } else { "" } }) -join " "
            if ($argText -and -not ($argText -match "accounts\.google\.com|gsi/client|Failed to load resource.*403")) {
                $resRef.Value.consoleErrors += $argText
            }
        } elseif ($msg.method -eq "Network.responseReceived") {
            $respUrl = $msg.params.response.url
            $st = [int]$msg.params.response.status
            if ($st -ge 400 -and $respUrl -and $respUrl.Contains($originHost)) {
                $resRef.Value.sameOriginHttpErr += "$st $respUrl"
            }
        }

        if ($msg.id -eq $targetId) {
            return $msg
        }
    }
    throw "CDP timeout waiting for id=$targetId"
}

try {
    # Wait for Edge CDP HTTP endpoint
    $wsUrl = $null
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 250
        try {
            $pages = Invoke-RestMethod -Uri "http://127.0.0.1:$cdpPort/json" -TimeoutSec 2
            $pageTarget = $pages | Where-Object { $_.type -eq "page" } | Select-Object -First 1
            if ($pageTarget -and $pageTarget.webSocketDebuggerUrl) {
                $wsUrl = $pageTarget.webSocketDebuggerUrl
                break
            }
        } catch {}
    }
    if (-not $wsUrl) { throw "Could not connect to Edge CDP on port $cdpPort" }

    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ws.ConnectAsync([Uri]$wsUrl, [System.Threading.CancellationToken]::None).Wait()

    $originHost = ([Uri]$targetUrl).Host
    $cmdId = 1

    foreach ($m in @("Page.enable", "Runtime.enable", "Network.enable")) {
        Send-Cdp $ws $cmdId $m @{}
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++
    }

    # Navigate to Target URL
    Send-Cdp $ws $cmdId "Page.navigate" @{ url = $targetUrl }
    [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
    $cmdId++

    # Deterministic poll until GUNPLA_MASTER_DATA is loaded and cards rendered (max 10s)
    $ready = $false
    for ($w = 0; $w -lt 50; $w++) {
        Start-Sleep -Milliseconds 200
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = "Boolean(window.GUNPLA_MASTER_DATA && document.getElementById('kits-grid') && document.getElementById('kits-grid').children.length > 0)"; returnByValue = $true }
        $eval = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        if ($eval.result.result.value -eq $true) { $ready = $true; break }
    }
    $results.checks += [ordered]@{ id = "BOOT"; pass = $ready; detail = if ($ready) { "App booted & kit cards rendered" } else { "Timeout waiting for app boot" } }

    # Run comprehensive in-page functional assertions in one clean JS harness
    $qaJs = @"
(async function() {
  const out = {};
  out.buildId = window.__GUNPLASET_BUILD_ID__ || (document.querySelector('meta[name="gs-build"]')?.content || '');
  out.totalKits = window.GUNPLA_MASTER_DATA ? window.GUNPLA_MASTER_DATA.length : 0;

  // 1. Logged-out clean state (P0-03)
  const ownedText = (document.getElementById('header-total-all')?.textContent || '').trim();
  const valText = (document.getElementById('header-total-value')?.textContent || '').trim();
  const loginVisible = !document.getElementById('btn-login')?.classList.contains('hidden');
  const profileHidden = Boolean(document.getElementById('user-profile-btn')?.classList.contains('hidden'));
  out.loggedOutClean = (ownedText.includes('0') && valText.includes('0') && loginVisible && profileHidden);
  out.loggedOutDetail = 'owned=' + ownedText + ', val=' + valText + ', loginVis=' + loginVisible;

  // 2. Category switcher (P1-01)
  const gunplaCount = (document.getElementById('filtered-count')?.textContent || '').trim();
  if (typeof window.switchMainCategory === 'function') {
    window.switchMainCategory('30m');
    out.cat30m = (document.getElementById('filtered-count')?.textContent || '').trim();
    window.switchMainCategory('pokemon');
    out.catPoke = (document.getElementById('filtered-count')?.textContent || '').trim();
    window.switchMainCategory('all');
    out.catAll = (document.getElementById('filtered-count')?.textContent || '').trim();
    window.switchMainCategory('gunpla');
  }
  out.catGunpla = gunplaCount;
  out.catOk = (out.catGunpla !== out.cat30m && out.cat30m !== out.catPoke && out.catAll !== out.catPoke);

  // 3. Korean alias search & clear (P1-02)
  const sInput = document.getElementById('search-input');
  if (sInput) {
    sInput.value = '퍼건';
    sInput.dispatchEvent(new Event('input', { bubbles: true }));
    await new Promise(r => setTimeout(r, 350));
    out.searchCount = (document.getElementById('filtered-count')?.textContent || '').trim();
    const clearBtn = document.getElementById('btn-search-clear');
    if (clearBtn) clearBtn.click();
    await new Promise(r => setTimeout(r, 350));
    out.afterClearCount = (document.getElementById('filtered-count')?.textContent || '').trim();
  }
  out.searchOk = (out.searchCount !== out.afterClearCount);

  // 4. 3-Language Currency Switch (P1-03)
  if (typeof window.setCurrency === 'function') {
    window.setCurrency('JPY');
    const jpyGrid = (document.getElementById('kits-grid')?.textContent || '').slice(0, 600);
    window.setCurrency('USD');
    const usdGrid = (document.getElementById('kits-grid')?.textContent || '').slice(0, 600);
    window.setCurrency('KRW');
    out.langOk = (jpyGrid.includes('¥') && usdGrid.includes('$'));
  }

  // 5. Policy Modal v2.0 & Profile Edit handler check (P1-04)
  out.hasOpenOnboarding = (typeof window.openOnboardingModal === 'function');
  out.hasCloseOnboarding = (typeof window.closeOnboardingModal === 'function');
  if (typeof window.openPolicyModal === 'function' && typeof window.closePolicyModal === 'function') {
    window.openPolicyModal('privacy');
    const pText = document.getElementById('policy-modal-content')?.textContent || '';
    const pVisible = !document.getElementById('policy-modal')?.classList.contains('hidden');
    window.closePolicyModal();
    out.policyOk = (pVisible && pText.includes('v2.0') && pText.includes('Cloudflare'));
  }

  // 6. PC Horizontal Overflow (P2-01)
  out.pcScrollW = document.documentElement.scrollWidth;
  out.pcInnerW = window.innerWidth;
  out.pcOverflow = (out.pcScrollW > out.pcInnerW + 2);

  // 7. Radar & Store/Restock Real Rendering + Visible Broken Image Check (P1-05)
  const radarEl = document.getElementById('radar-list-container');
  const restockEl = document.getElementById('restock-radar-list');
  out.radarCount = radarEl ? radarEl.children.length : 0;
  out.restockCount = restockEl ? restockEl.children.length : 0;
  out.radarOk = (out.radarCount > 0 && out.restockCount > 0);

  await new Promise(r => setTimeout(r, 400));
  const brokenImgs = Array.from(document.querySelectorAll('img')).filter(img => {
    const rect = img.getBoundingClientRect();
    const st = window.getComputedStyle(img);
    const inViewport = rect.width > 0 && rect.height > 0 && rect.bottom > 0 && rect.top < window.innerHeight;
    return inViewport && st.display !== 'none' && st.visibility !== 'hidden' && img.complete && img.naturalWidth === 0;
  }).map(i => i.getAttribute('src') || '(no-src)');
  out.brokenVisibleImgCount = brokenImgs.length;
  out.brokenVisibleImgs = brokenImgs.slice(0, 5);

  return out;
})();
"@

    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $qaJs; returnByValue = $true; awaitPromise = $true }
    $qaRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $v = $qaRes.result.result.value

    $results.buildId = $v.buildId
    $results.pcOverflow = [bool]$v.pcOverflow
    $results.checks += [ordered]@{ id = "P0-03_LOGGED_OUT"; pass = [bool]$v.loggedOutClean; detail = $v.loggedOutDetail }
    $results.checks += [ordered]@{ id = "P1-01_CATEGORIES"; pass = [bool]$v.catOk; detail = "gunpla=$($v.catGunpla), 30m=$($v.cat30m), poke=$($v.catPoke), all=$($v.catAll)" }
    $results.checks += [ordered]@{ id = "P1-02_SEARCH"; pass = [bool]$v.searchOk; detail = "search=$($v.searchCount), cleared=$($v.afterClearCount)" }
    $results.checks += [ordered]@{ id = "P1-03_3LANG"; pass = [bool]$v.langOk; detail = "JPY/USD/KRW switch verified" }
    $results.checks += [ordered]@{ id = "P1-04_MODALS"; pass = ([bool]$v.policyOk -and [bool]$v.hasOpenOnboarding -and [bool]$v.hasCloseOnboarding); detail = "policyV2=$($v.policyOk), profileEditExposed=$($v.hasOpenOnboarding)" }
    $results.checks += [ordered]@{ id = "P2-01_PC_LAYOUT"; pass = (-not [bool]$v.pcOverflow); detail = "scrollW=$($v.pcScrollW) <= innerW=$($v.pcInnerW)" }
    $results.checks += [ordered]@{ id = "P1-05_RADAR_RENDER"; pass = [bool]$v.radarOk; detail = "radarList=$($v.radarCount), restockList=$($v.restockCount)" }
    $results.checks += [ordered]@{ id = "P1-06_VISIBLE_IMGS"; pass = ([int]$v.brokenVisibleImgCount -eq 0); detail = "brokenVisibleImgs=$($v.brokenVisibleImgCount)" + $(if ([int]$v.brokenVisibleImgCount -gt 0) { " [$($v.brokenVisibleImgs -join ', ')]" } else { "" }) }

    # 8. Search Canonical Normalization, Zero False Positives & Relevance Sort UX Regression Suite
    $searchQaJs = @"
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const sInput = document.getElementById('search-input');
  const sortSel = document.getElementById('sort-by');
  const clearBtn = document.getElementById('btn-search-clear');

  const runSearch = async (q) => {
    sInput.value = q;
    sInput.dispatchEvent(new Event('input', { bubbles: true }));
    await sleep(180);
    const cards = Array.from(document.querySelectorAll('#kits-grid [data-kit-id]'));
    const ids = cards.map(c => c.getAttribute('data-kit-id'));
    const titles = cards.slice(0, 5).map(c => {
      const id = c.getAttribute('data-kit-id');
      const h = c.querySelector('h3');
      return '#' + id + ' ' + (h ? h.textContent.trim() : '');
    });
    const cntText = (document.getElementById('filtered-count')?.textContent || '').trim();
    return { ids, titles, count: cards.length, cntText };
  };

  const clearSearch = async () => {
    if (clearBtn && !clearBtn.classList.contains('hidden')) {
      clearBtn.click();
    } else {
      sInput.value = '';
      sInput.dispatchEvent(new Event('input', { bubbles: true }));
    }
    await sleep(180);
  };

  // --- Check A: Canonical Recall (Mk-II, Zaku II, Mk-III, Mk-V, ZZ) ---
  const recallFailures = [];
  const samples = {};

  const rMk2 = await runSearch('mk2');
  if (!rMk2.ids.includes('537') || !rMk2.ids.includes('824') || !rMk2.ids.includes('1072')) recallFailures.push('mk2 missing 537/824/1072');

  const rMark2 = await runSearch('마크2');
  samples['마크2'] = rMark2.titles;
  if (!rMark2.ids.includes('537') || !rMark2.ids.includes('824')) recallFailures.push('마크2 missing 537/824');

  const rMkII = await runSearch('mk-II');
  if (!rMkII.ids.includes('537') || !rMkII.ids.includes('824')) recallFailures.push('mk-II missing 537/824');

  const rConcat = await runSearch('건담마크2');
  if (!rConcat.ids.includes('537') || !rConcat.ids.includes('824')) recallFailures.push('건담마크2 missing 537/824');

  const rMark2Mg = await runSearch('마크2 mg');
  if (!rMark2Mg.ids.includes('537') || !rMark2Mg.ids.includes('824') || !rMark2Mg.ids.includes('1072')) recallFailures.push('마크2 mg missing 537/824/1072');

  const rMk2Mg = await runSearch('mk2 mg');
  samples['mk2 mg'] = rMk2Mg.titles;
  if (!rMk2Mg.ids.includes('537') || !rMk2Mg.ids.includes('824') || !rMk2Mg.ids.includes('1072')) recallFailures.push('mk2 mg missing 537/824/1072');

  const rAeug = await runSearch('마크2 에우고');
  samples['마크2 에우고'] = rAeug.titles;
  if (!rAeug.ids.includes('537') || !rAeug.ids.includes('1072')) recallFailures.push('마크2 에우고 missing 537/1072');

  const rZaku2 = await runSearch('자쿠2');
  samples['자쿠2'] = rZaku2.titles;
  const zaku2Total = parseInt((rZaku2.cntText || '').replace(/[^0-9]/g, ''), 10) || 0;
  if (zaku2Total < 70) recallFailures.push('자쿠2 total hits < 70: ' + zaku2Total);
  const rZaku2Tri = await runSearch('자쿠2 검은');
  if (!rZaku2Tri.ids.includes('2136') || !rZaku2Tri.ids.includes('865')) recallFailures.push('자쿠2 검은 missing #2136/#865');
  const rZaku2Tb = await runSearch('자쿠2 썬더볼트');
  if (!rZaku2Tb.ids.includes('971')) recallFailures.push('자쿠2 썬더볼트 missing #971');
  const rGm2Uni = await runSearch('짐2 유니콘');
  if (!rGm2Uni.ids.includes('2684')) recallFailures.push('짐2 유니콘 missing #2684');
  const rGm3Uni = await runSearch('짐3 유니콘');
  if (!rGm3Uni.ids.includes('2128')) recallFailures.push('짐3 유니콘 missing #2128');

  const rMark3 = await runSearch('마크3');
  if (!rMark3.ids.includes('2332') || !rMark3.ids.includes('3137')) recallFailures.push('마크3 missing 2332/3137');

  const rMark5 = await runSearch('마크5');
  if (!rMark5.ids.includes('2314')) recallFailures.push('마크5 missing 2314');

  const rZZ = await runSearch('zz');
  samples['zz'] = rZZ.titles;
  const firstZzTitle = (rZZ.titles[0] || '').toUpperCase();
  if (!(firstZzTitle.includes('ZZ') || firstZzTitle.includes('더블 제타') || firstZzTitle.includes('더블제타'))) recallFailures.push('zz top1 not ZZ body kit: ' + firstZzTitle);

  // --- Check B: Zero False Positives & ReDoS Guard ---
  const fpFailures = [];
  const rMkSpace2 = await runSearch('mk 2');
  if (rMkSpace2.ids.includes('5284')) fpFailures.push('mk 2 falsely matched #5284 Kyrios');
  if (rMkSpace2.ids.includes('2314')) fpFailures.push('mk 2 falsely matched #2314 Mk-V');

  // Roman numeral false positive guard: mk-Ⅱ / mk-II must NEVER match Mk-III, mk-I must NEVER match Mk-II/Mk-III
  const mk3Ids = ['2332', '2711', '3137', '746'];
  const rMkUnicode2 = await runSearch('mk-Ⅱ');
  const badMk3FromUnicode = mk3Ids.filter(id => rMkUnicode2.ids.includes(id));
  if (badMk3FromUnicode.length > 0) fpFailures.push('mk-Ⅱ falsely matched Mk-III: ' + badMk3FromUnicode.join(','));
  const rMkAscii2 = await runSearch('mk-II');
  const badMk3FromAscii = mk3Ids.filter(id => rMkAscii2.ids.includes(id));
  if (badMk3FromAscii.length > 0) fpFailures.push('mk-II falsely matched Mk-III: ' + badMk3FromAscii.join(','));
  const rMkAscii1 = await runSearch('mk-I');
  if (rMkAscii1.ids.includes('537') || rMkAscii1.ids.includes('2332')) fpFailures.push('mk-I falsely matched Mk-II/Mk-III');

  const rDoubleO = await runSearch('더블오');
  const kitMap = new Map((window.GUNPLA_MASTER_DATA || []).map(k => [String(k.id), k]));
  const bad00 = rDoubleO.ids.filter(id => {
    const k = kitMap.get(String(id));
    if (!k) return false;
    const blob = ((k.nameKo || '') + ' ' + (k.nameEn || '') + ' ' + (k.nameJp || '') + ' ' + (k.series || '')).toLowerCase();
    return !(blob.includes('더블오') || blob.includes('ダブルオー') || /(?:^|[^0-9])00(?=$|[^0-9])/.test(blob));
  });
  if (bad00.length > 0) fpFailures.push('더블오 false 1/100 hits: ' + bad00.slice(0, 5).join(','));

  const rDiver = await runSearch('diver');
  if (rDiver.count === 0) fpFailures.push('diver returned 0 hits (iv corruption?)');

  const rRevive = await runSearch('revive');
  if (!rRevive.ids.includes('1004')) fpFailures.push('revive missing #1004 (iv corruption?)');

  // ReDoS / Adversarial Input DoS Guard (<100ms linear-time completion)
  const maxLenAttr = sInput.getAttribute('maxlength');
  if (maxLenAttr !== '120') fpFailures.push('search-input maxlength != 120: ' + maxLenAttr);
  const tAdversarial1 = performance.now();
  sInput.value = 'mk' + ' '.repeat(5000) + 'x';
  sInput.dispatchEvent(new Event('input', { bubbles: true }));
  await sleep(160);
  const dt1 = performance.now() - tAdversarial1 - 160;
  const tAdversarial2 = performance.now();
  sInput.value = 'a '.repeat(100);
  sInput.dispatchEvent(new Event('input', { bubbles: true }));
  await sleep(160);
  const dt2 = performance.now() - tAdversarial2 - 160;
  if (dt1 > 100 || dt2 > 100) fpFailures.push('adversarial search slow: dt1=' + Math.round(dt1) + 'ms, dt2=' + Math.round(dt2) + 'ms');

  // --- Check C: Option B Relevance Sort UX + 3-Language Labels ---
  await clearSearch();
  const sortFailures = [];
  const relOpt0 = sortSel?.querySelector('option[value="relevance"]');
  if (!relOpt0 || !relOpt0.hidden) sortFailures.push('relevance option not hidden when search empty');
  if (sortSel?.value !== 'release_desc') sortFailures.push('initial sort not release_desc: ' + sortSel?.value);

  await runSearch('마크2');
  const relOpt1 = sortSel?.querySelector('option[value="relevance"]');
  if (!relOpt1 || relOpt1.hidden) sortFailures.push('relevance option still hidden on search');
  if (sortSel?.value !== 'relevance') sortFailures.push('sort did not auto-switch to relevance: ' + sortSel?.value);

  // Verify 3-language relevance option labels while search is active
  window.setCurrency('KRW');
  const lblKrw = sortSel?.querySelector('option[value="relevance"]')?.textContent?.trim();
  window.setCurrency('JPY');
  const lblJpy = sortSel?.querySelector('option[value="relevance"]')?.textContent?.trim();
  window.setCurrency('USD');
  const lblUsd = sortSel?.querySelector('option[value="relevance"]')?.textContent?.trim();
  window.setCurrency('KRW');
  if (lblKrw !== '검색 관련도순 (Relevance)') sortFailures.push('KRW label mismatch: ' + lblKrw);
  if (lblJpy !== '関連度順 (Relevance)') sortFailures.push('JPY label mismatch: ' + lblJpy);
  if (lblUsd !== 'Relevance') sortFailures.push('USD label mismatch: ' + lblUsd);

  // Manual override to msrp_asc -> edit search query -> must preserve msrp_asc
  sortSel.value = 'msrp_asc';
  sortSel.dispatchEvent(new Event('change', { bubbles: true }));
  await sleep(100);
  await runSearch('마크2 mg');
  if (sortSel?.value !== 'msrp_asc') sortFailures.push('manual msrp_asc overwritten on query edit: ' + sortSel?.value);

  // Clear search -> relevance hidden & restore release_desc
  await clearSearch();
  const relOptEnd = sortSel?.querySelector('option[value="relevance"]');
  if (!relOptEnd || !relOptEnd.hidden) sortFailures.push('relevance option not re-hidden after clear');
  if (sortSel?.value !== 'release_desc') sortFailures.push('sort did not restore release_desc after clear: ' + sortSel?.value);

  return {
    recallPass: recallFailures.length === 0,
    recallDetail: recallFailures.length === 0 ? 'mk2/마크2/mk-II/건담마크2/마크2 mg/mk2 mg/에우고/자쿠2(' + zaku2Total + ', #2136/#865/#971)/짐2·3/마크3/마크5/zz all PASS' : recallFailures.join('; '),
    fpPass: fpFailures.length === 0,
    fpDetail: fpFailures.length === 0 ? 'mk 2(0 Kyrios/Mk-V), mk-II/Ⅱ(0 Mk-III), mk-I(0 Mk-II/III), 더블오(0 non-00 1/100), diver/revive intact, ReDoS<' + Math.max(0, Math.round(dt1)) + '/' + Math.max(0, Math.round(dt2)) + 'ms' : fpFailures.join('; '),
    sortPass: sortFailures.length === 0,
    sortDetail: sortFailures.length === 0 ? 'auto->relevance, 3-lang labels exact, manual msrp_asc preserved, clear->release_desc restored' : sortFailures.join('; '),
    samples
  };
})();
"@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $searchQaJs; returnByValue = $true; awaitPromise = $true }
    $searchQaRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $sv = $searchQaRes.result.result.value
    $results.checks += [ordered]@{ id = "P1-08_SEARCH_CANONICAL_RECALL"; pass = [bool]$sv.recallPass; detail = $sv.recallDetail }
    $results.checks += [ordered]@{ id = "P1-09_SEARCH_ZERO_FALSE_POS"; pass = [bool]$sv.fpPass; detail = $sv.fpDetail }
    $results.checks += [ordered]@{ id = "P1-10_SEARCH_RELEVANCE_SORT_UX"; pass = [bool]$sv.sortPass; detail = $sv.sortDetail }
    $results.searchSamples = $sv.samples

    # 9. Modal Gallery Scroll Preservation, Unsaved Memo Guard & BOX Badge Check (P1-11)
    $modalGalleryQaJs = @'
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const fails = [];
  const kits = window.GUNPLA_MASTER_DATA || [];
  let targetKit = kits.find(k => String(k.id) === '2284');
  if (!targetKit || !Array.isArray(targetKit.gallery) || targetKit.gallery.length < 7) {
    targetKit = kits.find(k => Array.isArray(k.gallery) && k.gallery.length >= 8) || kits[0];
  }
  if (!targetKit) {
    return { pass: false, detail: 'No kit found for modal gallery test' };
  }

  const targetId = String(targetKit.id);
  const expectedLen = Array.isArray(targetKit.gallery) && targetKit.gallery.length > 0 ? targetKit.gallery.length : 1;
  const draftMemo = 'QA_UNSAVED_MEMO_' + targetId;

  window.openKitModal(targetId);
  await sleep(120);

  const stripBefore = document.getElementById('modal-thumb-strip');
  const noteBefore = document.getElementById('modal-notes');
  const mainImg = document.getElementById('modal-main-img');
  const counterEl = document.getElementById('modal-img-counter');

  if (!mainImg) fails.push('missing #modal-main-img');
  if (!document.getElementById('modal-main-fallback')) fails.push('missing #modal-main-fallback');
  if (!counterEl) fails.push('missing #modal-img-counter');
  if (!stripBefore) fails.push('missing #modal-thumb-strip');
  if (!noteBefore) fails.push('missing #modal-notes');

  let scrollBefore = 0;
  let scrollAfterClick = 0;
  let scrollAfterRerender = 0;
  let counterAfterClick = '';
  let counterAfterWrap = '';
  let memoAfterClick = '';
  let memoAfterRerender = '';
  let sameStripNode = false;
  let checkedFyiKits = 0;
  let badBoxBadges = 0;

  if (stripBefore && noteBefore) {
    // 1. Enter unsaved draft memo
    noteBefore.value = draftMemo;
    noteBefore.dispatchEvent(new Event('input', { bubbles: true }));

    // 2. Scroll thumbnail strip to far right & click last thumbnail
    stripBefore.scrollLeft = stripBefore.scrollWidth;
    await sleep(60);
    scrollBefore = Math.round(stripBefore.scrollLeft);
    if (scrollBefore <= 40) fails.push('thumb strip did not scroll >40px: ' + scrollBefore);

    const thumbBtns = Array.from(stripBefore.querySelectorAll('[data-thumb-idx]'));
    if (thumbBtns.length !== expectedLen) {
      fails.push('thumb count mismatch: ' + thumbBtns.length + ' vs ' + expectedLen);
    } else {
      thumbBtns[thumbBtns.length - 1].click();
      await sleep(180);

      const stripAfter = document.getElementById('modal-thumb-strip');
      sameStripNode = (stripAfter === stripBefore);
      scrollAfterClick = stripAfter ? Math.round(stripAfter.scrollLeft) : -1;
      counterAfterClick = (document.getElementById('modal-img-counter')?.textContent || '').trim();
      memoAfterClick = document.getElementById('modal-notes')?.value || '';

      if (!sameStripNode) fails.push('#modal-thumb-strip DOM was destroyed on thumb click');
      if (scrollAfterClick <= 20) fails.push('scrollLeft reset on thumb click: ' + scrollAfterClick);
      if (counterAfterClick !== (expectedLen + ' / ' + expectedLen)) {
        fails.push('counter mismatch after last thumb click: ' + counterAfterClick + ' (expected ' + expectedLen + ' / ' + expectedLen + ')');
      }
      if (memoAfterClick !== draftMemo) fails.push('unsaved memo lost on thumb click: ' + JSON.stringify(memoAfterClick));

      // 3. Re-render via currency switch while modal is open -> must preserve scrollLeft & unsaved memo
      if (typeof window.setCurrency === 'function') {
        window.setCurrency('JPY');
        window.setCurrency('KRW');
        await sleep(80);
        scrollAfterRerender = Math.round(document.getElementById('modal-thumb-strip')?.scrollLeft || 0);
        memoAfterRerender = document.getElementById('modal-notes')?.value || '';
        if (scrollAfterRerender <= 20) fails.push('scrollLeft lost on renderModalContent re-render: ' + scrollAfterRerender);
        if (memoAfterRerender !== draftMemo) fails.push('unsaved memo lost on renderModalContent re-render: ' + JSON.stringify(memoAfterRerender));
      }

      // 4. Arrow wrap-around (last -> first) keeps unsaved memo and updates counter to 1 / N
      if (typeof window.nextModalImage === 'function') {
        window.nextModalImage(1);
        await sleep(180);
        counterAfterWrap = (document.getElementById('modal-img-counter')?.textContent || '').trim();
        const memoAfterWrap = document.getElementById('modal-notes')?.value || '';
        if (counterAfterWrap !== ('1 / ' + expectedLen)) fails.push('counter mismatch on wrap-around: ' + counterAfterWrap);
        if (memoAfterWrap !== draftMemo) fails.push('unsaved memo lost on arrow wrap: ' + JSON.stringify(memoAfterWrap));
      }
    }
  }

  // 5. Verify retired gunpla.fyi cuts are completely eliminated (0 remaining)
  const mediaBase = 'https://gunplaset-media.arglobe.workers.dev';
  const fyiKits = kits.filter(k =>
    Array.isArray(k.gallery) &&
    k.gallery.some(g => String((g && g.url) || g || '').toLowerCase().includes('gunpla.fyi'))
  );
  if (fyiKits.length > 0) {
    fails.push('retired gunpla.fyi still present in runtime gallery: ' + fyiKits.length + ' (e.g. #' + fyiKits[0].id + ')');
  }

  // 6. Verify 4 reported kits live DOM (#615, #824, #4503, #1006)
  window.openKitModal('615');
  await sleep(60);
  const t615 = Array.from(document.querySelectorAll('#modal-thumb-strip [data-thumb-idx]'));
  const has154_615 = t615.some(b => (b.querySelector('img')?.getAttribute('src') || '').includes('bandai-hobby.net/images/154_'));
  if (t615.length !== 6) fails.push('#615 gallery count != 6: ' + t615.length);
  if (has154_615) fails.push('#615 still contains 154_ image');

  window.openKitModal('824');
  await sleep(60);
  const t824 = Array.from(document.querySelectorAll('#modal-thumb-strip [data-thumb-idx]'));
  const has154_824 = t824.some(b => (b.querySelector('img')?.getAttribute('src') || '').includes('bandai-hobby.net/images/154_'));
  if (t824.length !== 4) fails.push('#824 gallery count != 4: ' + t824.length);
  if (has154_824) fails.push('#824 still contains 154_ image');

  window.openKitModal('4503');
  await sleep(60);
  const t4503 = Array.from(document.querySelectorAll('#modal-thumb-strip [data-thumb-idx]'));
  const body4503 = document.getElementById('modal-body')?.textContent || '';
  if (t4503.length !== 6) fails.push('#4503 gallery count != 6: ' + t4503.length);
  if (t4503.length === 6) {
    const boxAt5 = t4503[5].textContent.trim().includes('BOX');
    const badEarlierBox = t4503.slice(0, 5).some(b => b.textContent.trim().includes('BOX'));
    if (!boxAt5 || badEarlierBox) fails.push('#4503 BOX badge mismatch (at6=' + boxAt5 + ', earlier=' + badEarlierBox + ')');
  }
  if (!body4503.includes('115,200')) fails.push('#4503 modal price missing 115,200');

  const imgDbRef = window.KIT_IMAGE_DB || {};
  window.openKitModal('1006');
  await sleep(60);
  const main1006 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn1006 = String(imgDbRef['1006']?.product_cdn_url || '');
  if (main1006 !== mediaBase + '/products/1006.webp' || !cdn1006.endsWith('1000100813_1.jpg')) {
    fails.push('#1006 main/cdn mismatch: src=' + main1006 + ', cdn=' + cdn1006);
  }

  // 7. Permanent Regression Guard (P-Bandai 111 cover promotions, 5 ClubG flags, #4516/#4361 & Group B blindspot + self-hosted WebP)
  window.openKitModal('2467');
  await sleep(60);
  const main2467 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn2467 = String(imgDbRef['2467']?.product_cdn_url || '');
  const body2467 = document.getElementById('modal-body')?.textContent || '';
  if (main2467 !== mediaBase + '/products/2467.webp' || !cdn2467.endsWith('1000183863_2.jpg')) {
    fails.push('#2467 main/cdn mismatch: src=' + main2467 + ', cdn=' + cdn2467);
  }
  if (!body2467.includes('한정판/클럽G')) fails.push('#2467 modal missing 한정판/클럽G edition');

  window.openKitModal('4516');
  await sleep(60);
  const main4516 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn4516 = String(imgDbRef['4516']?.product_cdn_url || '');
  const t4516 = Array.from(document.querySelectorAll('#modal-thumb-strip [data-thumb-idx]'));
  const hasBox4516 = t4516.some(b => b.textContent.trim().includes('BOX'));
  if (main4516 !== mediaBase + '/products/4516.webp' || cdn4516 !== 'images/4516_main_pair.jpg') {
    fails.push('#4516 main/cdn mismatch: src=' + main4516 + ', cdn=' + cdn4516);
  }
  if (!hasBox4516) fails.push('#4516 missing BOX badge');

  window.openKitModal('4361');
  await sleep(60);
  const main4361 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn4361 = String(imgDbRef['4361']?.product_cdn_url || '');
  const t4361 = Array.from(document.querySelectorAll('#modal-thumb-strip [data-thumb-idx]'));
  const hasBad4361 = t4361.some(b => (b.querySelector('img')?.getAttribute('src') || '').includes('s20_4361_5'));
  if (main4361 !== mediaBase + '/products/4361.webp' || cdn4361 !== 'images/s20_4361_0.jpg') {
    fails.push('#4361 main/cdn mismatch: src=' + main4361 + ', cdn=' + cdn4361);
  }
  if (t4361.length !== 4 || hasBad4361) fails.push('#4361 gallery invalid (len=' + t4361.length + ', has5=' + hasBad4361 + ')');

  window.openKitModal('4472');
  await sleep(60);
  const main4472 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn4472 = String(imgDbRef['4472']?.product_cdn_url || '');
  if (main4472 !== mediaBase + '/products/4472.webp' || !cdn4472.endsWith('190_4520_s_5x5tci8n5wzb1yaj7vig5ebyjwnf.jpg')) {
    fails.push('#4472 main/cdn mismatch: src=' + main4472 + ', cdn=' + cdn4472);
  }

  window.openKitModal('4505');
  await sleep(60);
  const main4505 = document.getElementById('modal-main-img')?.getAttribute('src') || '';
  const cdn4505 = String(imgDbRef['4505']?.product_cdn_url || '');
  if (main4505 !== mediaBase + '/products/4505.webp' || !cdn4505.endsWith('1000180983_8.jpg')) {
    fails.push('#4505 main/cdn mismatch: src=' + main4505 + ', cdn=' + cdn4505);
  }

  window.closeKitModal();
  await sleep(60);

  return {
    pass: fails.length === 0,
    detail: fails.length === 0
      ? ('kit=#' + targetId + '(' + expectedLen + 'cuts), scroll(' + scrollBefore + '->click:' + scrollAfterClick + '->rerender:' + scrollAfterRerender + '), counter=' + counterAfterClick + '->wrap:' + counterAfterWrap + ', memoPreserved=true, fyiBoxAudit=' + checkedFyiKits + 'kits/0bad, reported4=(#615:6,#824:4,#4503:6+BOX+115200,#1006:_1.jpg), reg5=(#2467:PB+_2,#4516:pair+BOX,#4361:4cuts,#4472:190_4520,#4505:_8)')
      : fails.join('; ')
  };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $modalGalleryQaJs; returnByValue = $true; awaitPromise = $true }
    $mgRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $mgv = $mgRes.result.result.value
    $results.checks += [ordered]@{ id = "P1-11_MODAL_GALLERY_SCROLL_AND_MEMO"; pass = [bool]$mgv.pass; detail = $mgv.detail }

    # 10. Official Price Integrity (526 Track 2) & Zero-Price Bottom Sort Check (P1-12)
    $priceSortQaJs = @'
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const fails = [];

  // 1. #4426 (official ¥11,000 / ₩120,000)
  window.setCurrency('KRW');
  window.openKitModal('4426');
  await sleep(70);
  const b4426 = document.getElementById('modal-body')?.textContent || '';
  if (!b4426.includes('120,000') || !b4426.includes('11,000')) {
    fails.push('#4426 expected 120,000 & 11,000 in modal');
  }

  // 2. #128 (authentic ¥1,760 / ₩19,200 preserved)
  window.openKitModal('128');
  await sleep(70);
  const b128 = document.getElementById('modal-body')?.textContent || '';
  if (!b128.includes('19,200') || !b128.includes('1,760')) {
    fails.push('#128 authentic 19,200 & 1,760 missing');
  }

  // 3. #3495 (recovered ¥3,960), #4699 (recovered ¥836 + unverified KRW) & #1101 (sole promo kit across 3 languages)
  window.openKitModal('3495');
  await sleep(70);
  const b3495JpRec = document.getElementById('modal-body')?.textContent || '';
  if (!b3495JpRec.includes('3,960')) {
    fails.push('#3495 expected recovered JPY 3,960 in modal');
  }
  window.openKitModal('4699');
  await sleep(70);
  const b4699Kr = document.getElementById('modal-body')?.textContent || '';
  if (!b4699Kr.includes('국내 공식가 미확인') || !b4699Kr.includes('836') || b4699Kr.includes('NaN')) {
    fails.push('#4699 expected KRW unverified & JPY 836');
  }
  window.openKitModal('1101');
  await sleep(70);
  const b1101Kr = document.getElementById('modal-body')?.textContent || '';
  if (!b1101Kr.includes('비매품') || b1101Kr.includes('NaN')) {
    fails.push('#1101 KRW promo display invalid');
  }
  window.setCurrency('JPY');
  await sleep(60);
  const b1101Jp = document.getElementById('modal-body')?.textContent || '';
  if (!b1101Jp.includes('非売品') || b1101Jp.includes('NaN')) {
    fails.push('#1101 JPY promo display invalid');
  }
  window.setCurrency('USD');
  await sleep(60);
  const b1101Us = document.getElementById('modal-body')?.textContent || '';
  if (!b1101Us.includes('Not for Sale') || b1101Us.includes('NaN')) {
    fails.push('#1101 USD promo display invalid');
  }
  window.setCurrency('KRW');
  window.closeKitModal();
  await sleep(60);

  // 4. msrp_asc sort must push 0-price/unlisted kits to the bottom (first card must have msrp_jpy > 0)
  if (typeof window.switchMainCategory === 'function') window.switchMainCategory('all');
  const sortSel = document.getElementById('sort-by');
  let firstAscId = '';
  let firstAscPrice = 0;
  if (sortSel) {
    sortSel.value = 'msrp_asc';
    sortSel.dispatchEvent(new Event('change', { bubbles: true }));
    await sleep(160);
    const firstCard = document.querySelector('#kits-grid [data-kit-id]');
    firstAscId = firstCard ? (firstCard.getAttribute('data-kit-id') || '') : '';
    const firstTxt = firstCard ? (firstCard.textContent || '') : '';
    const firstKit = (window.GUNPLA_MASTER_DATA || []).find(k => String(k.id) === firstAscId);
    firstAscPrice = firstKit ? Number(firstKit.msrp_jpy || firstKit.yenTaxIn || 0) : 0;
    if (!firstCard || firstAscPrice <= 0 || firstTxt.includes('공식가 미확인') || firstTxt.includes('비매품')) {
      fails.push('msrp_asc first card is zero/unlisted: #' + firstAscId + ' (msrp_jpy=' + firstAscPrice + ')');
    }
    // Restore default view
    sortSel.value = 'release_desc';
    sortSel.dispatchEvent(new Event('change', { bubbles: true }));
    if (typeof window.switchMainCategory === 'function') window.switchMainCategory('gunpla');
    await sleep(120);
  } else {
    fails.push('missing #sort-by');
  }

  return {
    pass: fails.length === 0,
    detail: fails.length === 0
      ? ('#4426=120000/11000, #128=19200/1760, #3495=¥3960, #4699=¥836, #1101=3lang-promo(0 NaN), msrp_asc_top1=#' + firstAscId + '(¥' + firstAscPrice + '>0)')
      : fails.join('; ')
  };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $priceSortQaJs; returnByValue = $true; awaitPromise = $true }
    $psRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $psv = $psRes.result.result.value
    $results.checks += [ordered]@{ id = "P1-12_PRICE_INTEGRITY_AND_ZERO_SORT"; pass = [bool]$psv.pass; detail = $psv.detail }

    # 10-B. Permanent Regression Guard: nameKo LQA 5 Representative Kits & Zero-Hangul Runtime Check (P1-14)
    $nameKoLqaJs = @'
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const fails = [];
  window.setCurrency('KRW');
  if (typeof window.switchMainCategory === 'function') window.switchMainCategory('all');
  await sleep(100);

  const kits = window.GUNPLA_MASTER_DATA || [];
  const zeroHangul = kits.filter(k => !/[가-힣]/.test(String(k.nameKo || '')));
  if (zeroHangul.length > 0) {
    fails.push('zero-Hangul nameKo=' + zeroHangul.length + ' (e.g. #' + zeroHangul[0].id + ')');
  }

  const targets = [
    { id: '2484', query: '캠퍼 슈베어', expected: '캠퍼 슈베어' },
    { id: '2501', query: '아녹타', expected: '아녹타' },
    { id: '2504', query: '데미 개리슨', expected: '데미 개리슨' },
    { id: '2739', query: '리도 울프', expected: '짐 스나이퍼 II (리도 울프 전용기)' },
    { id: '4457', query: '범용 행거', expected: '범용 행거' }
  ];

  const sInput = document.getElementById('search-input');
  for (const tgt of targets) {
    const k = kits.find(x => String(x.id) === tgt.id);
    if (!k || !String(k.nameKo || '').includes(tgt.expected)) {
      fails.push('data #' + tgt.id + ' missing "' + tgt.expected + '" (actual=' + (k ? k.nameKo : 'null') + ')');
      continue;
    }
    if (sInput) {
      sInput.value = tgt.query;
      sInput.dispatchEvent(new Event('input', { bubbles: true }));
      await sleep(160);
      const card = document.querySelector('#kits-grid [data-kit-id="' + tgt.id + '"]');
      const h3Txt = card ? (card.querySelector('h3')?.textContent || '').trim() : '';
      if (!card || !h3Txt.includes(tgt.expected)) {
        fails.push('DOM search "' + tgt.query + '" missing #' + tgt.id + ' "' + tgt.expected + '" (h3=' + h3Txt + ')');
      }
    }
  }

  if (sInput) {
    sInput.value = '';
    sInput.dispatchEvent(new Event('input', { bubbles: true }));
    await sleep(120);
  }
  if (typeof window.switchMainCategory === 'function') window.switchMainCategory('gunpla');
  await sleep(100);

  return {
    pass: fails.length === 0,
    detail: fails.length === 0
      ? ('0 zero-Hangul across ' + kits.length + ' kits; DOM search verified #2484/#2501/#2504/#2739/#4457')
      : fails.join('; ')
  };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $nameKoLqaJs; returnByValue = $true; awaitPromise = $true }
    $nkRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $nkv = $nkRes.result.result.value
    $results.checks += [ordered]@{ id = "P1-14_NAMEKO_LQA_REGRESSION"; pass = [bool]$nkv.pass; detail = $nkv.detail }

    # 10-B2. Permanent Regression Guard: M1-DATA-01 + Policy A Boxart Guard (P1-15)
    $m1Data01Js = @'
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const fails = [];
  const kits = window.GUNPLA_MASTER_DATA || [];
  const imgDb = window.KIT_IMAGE_DB || {};
  const byId = (id) => kits.find(k => String(k.id) === String(id));

  // 1. Runtime (!isVerifiedKrw && krw > 0) == 0
  const badUnverKrw = kits.filter(k => !k.isVerifiedKrw && Number(k.krw || 0) > 0);
  if (badUnverKrw.length > 0) {
    fails.push('unverified krw>0 count=' + badUnverKrw.length + ' (e.g. #' + badUnverKrw[0].id + ')');
  }

  // 2. #4724 self-hosted WebP + pid=926 provenance (not 927)
  const mediaBase = 'https://gunplaset-media.arglobe.workers.dev';
  const db4724 = imgDb['4724'];
  const url4724 = db4724 ? String(db4724.product_url || '') : '';
  const cdn4724 = db4724 ? String(db4724.product_cdn_url || '') : '';
  if (url4724 !== mediaBase + '/products/4724.webp' || !cdn4724.includes('_926_') || cdn4724.includes('_927_')) {
    fails.push('#4724 product_url/cdn invalid: url=' + url4724 + ', cdn=' + cdn4724);
  }

  // 3. #4410 (WebP cover + 5 local cuts = 6 cuts) & #4466 (WebP cover + 4 local cuts + 1 official Bandai boxart = 6 cuts)
  const db4410 = imgDb['4410'];
  const db4466 = imgDb['4466'];
  const g4410 = (db4410 && Array.isArray(db4410.gallery)) ? db4410.gallery : [];
  const g4466 = (db4466 && Array.isArray(db4466.gallery)) ? db4466.gallery : [];
  const g4410Ok = g4410.length === 6 && g4410[0].url === mediaBase + '/products/4410.webp' && g4410[0].cdn_url === 'images/4410_1.jpg' && [1,2,3,4,5].every(i => g4410[i].url === 'images/4410_' + (i + 1) + '.jpg');
  if (!g4410Ok) {
    fails.push('#4410 gallery mismatch: ' + JSON.stringify(g4410.map(x => x.url)));
  }
  const g4466LocalOk = g4466.length === 6 && g4466[0].url === mediaBase + '/products/4466.webp' && g4466[0].cdn_url === 'images/4466_1.jpg' && [1,2,3,4].every(i => g4466[i].url === 'images/4466_' + (i + 1) + '.jpg') && g4466[5].is_boxart === true && String(g4466[5].url || '').includes('159_4528_');
  if (!g4466LocalOk) {
    fails.push('#4466 gallery mismatch: ' + JSON.stringify(g4466.map(x => x.url)));
  }

  // 4. LQA 4 kits (#564, #4656, #4401, #2613)
  const k564 = byId('564');
  if (!k564 || !String(k564.nameKo).includes('Ver.Ka') || !String(k564.nameEn).includes('Ver.Ka')) {
    fails.push('#564 Ver.Ka LQA mismatch');
  }
  const k4656 = byId('4656');
  if (!k4656 || !String(k4656.nameEn).includes('ν') || String(k4656.nameEn).includes('館')) {
    fails.push('#4656 nu LQA mismatch: ' + (k4656 ? k4656.nameEn : 'null'));
  }
  const k4401 = byId('4401');
  if (!k4401 || !String(k4401.nameKo).includes('G-3 건담') || Number(k4401.yenTaxIn) !== 1100) {
    fails.push('#4401 LQA/yen mismatch');
  }
  const k2613 = byId('2613');
  if (!k2613 || !String(k2613.nameKo).includes('신 마츠나가 전용')) {
    fails.push('#2613 LQA mismatch');
  }

  // 5. Cleared boxart_url==="" kits (#2048, #4695, #2910, #3932, #4921) must NOT revive gunpla.fyi + zero boxart===product globally + #4709=¥628
  const clearedSampleIds = ['2048', '4695', '2910', '3932', '4921'];
  for (const cid of clearedSampleIds) {
    const dbE = imgDb[cid];
    const mk = byId(cid);
    if (!dbE || dbE.boxart_url !== '') {
      fails.push('#' + cid + ' expected db boxart_url===""');
      continue;
    }
    if (mk && String(mk.boxart_url || '').includes('gunpla.fyi')) {
      fails.push('#' + cid + ' revived gunpla.fyi in runtime kit.boxart_url: ' + mk.boxart_url);
    }
  }
  const dupBoxEqProd = Object.keys(imgDb).filter(id => {
    const e = imgDb[id];
    return e && e.boxart_url && e.boxart_url === e.product_url;
  });
  if (dupBoxEqProd.length > 0) {
    fails.push('boxart_url===product_url count=' + dupBoxEqProd.length + ' (e.g. #' + dupBoxEqProd[0] + ')');
  }
  const k4709 = byId('4709');
  if (!k4709 || Number(k4709.yenTaxIn) !== 628) {
    fails.push('#4709 expected yenTaxIn=628, got ' + (k4709 ? k4709.yenTaxIn : 'null'));
  }

  // 6. M1-DATA-02 Permanent Regression Guards (#3445, #3494, #2531, 0 '표정 표정' dup)
  const db3445 = imgDb['3445'];
  const g3445 = (db3445 && Array.isArray(db3445.gallery)) ? db3445.gallery : [];
  if (!db3445 || db3445.product_url !== mediaBase + '/products/3445.webp' || db3445.product_cdn_url !== 'images/3445_1.jpg' || g3445.length !== 5 || db3445.boxart_url !== mediaBase + '/boxarts/3445.webp' || g3445[4]?.is_boxart !== true) {
    fails.push('#3445 M1-DATA-02 mismatch: prod=' + (db3445 ? db3445.product_url : 'null') + ', cdn=' + (db3445 ? db3445.product_cdn_url : 'null') + ', gal=' + g3445.length);
  }
  const db3494 = imgDb['3494'];
  const g3494 = (db3494 && Array.isArray(db3494.gallery)) ? db3494.gallery : [];
  if (!db3494 || db3494.product_url !== mediaBase + '/products/3494.webp' || !String(db3494.product_cdn_url || '').endsWith('_2.jpg') || g3494.length < 7) {
    fails.push('#3494 cover/gallery mismatch: prod=' + (db3494 ? db3494.product_url : 'null') + ', cdn=' + (db3494 ? db3494.product_cdn_url : 'null') + ', gal=' + g3494.length);
  }
  const db2531 = imgDb['2531'];
  const g2531 = (db2531 && Array.isArray(db2531.gallery)) ? db2531.gallery : [];
  if (!db2531 || g2531.length < 7 || g2531[0].url !== mediaBase + '/products/2531.webp' || !String(g2531[0].cdn_url || '').includes('bandai-a.akamaihd.net') || !g2531.slice(1).every(x => String(x.url || '').includes('bandai-a.akamaihd.net'))) {
    fails.push('#2531 P-Bandai Akamai gallery mismatch: len=' + g2531.length);
  }
  const dupFaceKits = kits.filter(k => String(k.nameKo || '').includes('표정 표정'));
  if (dupFaceKits.length > 0) {
    fails.push('duplicate "표정 표정" remaining: ' + dupFaceKits.length);
  }

  // 7. M1-DATA-03 Permanent Regression Guards (Mega Size 8 kits + DOM filter, Brand/Image/LQA checks)
  const expectedMegaIds = ['4394','4437','5023','5024','5025','5026','5027','5028'];
  const actualMegaIds = kits.filter(k => k.gradeKey === 'Mega').map(k => String(k.id)).sort();
  if (JSON.stringify(actualMegaIds) !== JSON.stringify(expectedMegaIds)) {
    fails.push('Mega gradeKey mismatch: ' + JSON.stringify(actualMegaIds));
  }
  const gradeSel = document.getElementById('filter-grade');
  if (gradeSel) {
    if (typeof window.switchMainCategory === 'function') window.switchMainCategory('all');
    gradeSel.value = 'Mega';
    gradeSel.dispatchEvent(new Event('change', { bubbles: true }));
    await sleep(160);
    const megaDomCards = document.querySelectorAll('#kits-grid [data-kit-id]').length;
    if (megaDomCards !== 8) {
      fails.push('Mega filter DOM card count != 8: ' + megaDomCards);
    }
    gradeSel.value = 'all';
    gradeSel.dispatchEvent(new Event('change', { bubbles: true }));
    await sleep(100);
  }
  const k4414 = byId('4414');
  if (!k4414 || k4414.brand !== 'RG' || k4414.gradeKey !== 'RG') fails.push('#4414 brand/gradeKey != RG');
  const k2554 = byId('2554');
  if (!k2554 || k2554.brand !== 'RE/100' || k2554.gradeKey !== 'FM') fails.push('#2554 brand/gradeKey != RE/100(FM)');
  const db748 = imgDb['748'];
  if (!db748 || db748.product_url !== mediaBase + '/products/748.webp' || !String(db748.product_cdn_url || '').includes('153_1617_')) fails.push('#748 product_url/cdn missing 153_1617_');
  const db2255 = imgDb['2255'];
  if (!db2255 || db2255.product_url !== mediaBase + '/products/2255.webp' || !String(db2255.product_cdn_url || '').endsWith('1000088350_1.jpg')) fails.push('#2255 product_url/cdn != 1000088350_1.jpg');
  const db4837 = imgDb['4837'];
  if (!db4837 || db4837.product_url !== mediaBase + '/products/4837.webp' || !String(db4837.product_cdn_url || '').includes('192_6241_')) fails.push('#4837 product_url/cdn missing 192_6241_');
  const k4483 = byId('4483');
  if (!k4483 || k4483.brand !== 'MG' || !String(k4483.nameEn || '').includes('BASE LIMITED') || String(k4483.nameEn || '').includes('BASS LIMITED')) {
    fails.push('#4483 MG/BASE LIMITED mismatch');
  }
  const db971 = imgDb['971'];
  if (!db971 || db971.product_url !== mediaBase + '/products/971.webp' || !String(db971.product_cdn_url || '').includes('153_1489_') || db971.boxart_url !== mediaBase + '/boxarts/971.webp' || !String(db971.boxart_cdn_url || '').includes('159_1489_')) {
    fails.push('#971 cover/boxart mismatch: prod=' + (db971 ? db971.product_url : 'null') + ', cdn=' + (db971 ? db971.product_cdn_url : 'null'));
  }
  const db927 = imgDb['927'];
  if (!db927 || db927.product_url !== mediaBase + '/products/927.webp' || !String(db927.product_cdn_url || '').includes('156_736_') || db927.boxart_url !== mediaBase + '/boxarts/927.webp' || !String(db927.boxart_cdn_url || '').includes('153_736_')) {
    fails.push('#927 cover/boxart mismatch: prod=' + (db927 ? db927.product_url : 'null') + ', cdn=' + (db927 ? db927.product_cdn_url : 'null'));
  }
  const k4466 = byId('4466');
  if (!k4466 || k4466.brand !== 'FULL MECHANICS' || k4466.gradeKey !== 'FM') {
    fails.push('#4466 brand/gradeKey != FULL MECHANICS(FM)');
  }

  // 8. M1-IMG-01 Permanent Self-Hosted WebP Migration & Zero Third-Party Guard
  const imgDbJsonStr = JSON.stringify(imgDb).toLowerCase();
  if (imgDbJsonStr.includes('gunpla.fyi') || imgDbJsonStr.includes('gunplacentral')) {
    fails.push('KIT_IMAGE_DB still contains gunpla.fyi or gunplacentral');
  }
  const allDbIds = Object.keys(imgDb);
  const webpProdRe = /^https:\/\/gunplaset-media\.arglobe\.workers\.dev\/products\/\d+\.webp$/;
  const nonSelfHostedProds = allDbIds.filter(id => !webpProdRe.test(String(imgDb[id]?.product_url || '')));
  if (allDbIds.length !== kits.length || nonSelfHostedProds.length > 0) {
    fails.push('self-hosted product_url coverage mismatch: total=' + allDbIds.length + '/' + kits.length + ', nonWebp=' + nonSelfHostedProds.length);
  }

  // Verify live card DOM for #2048 (P-Bandai cleared boxart) has zero gunpla.fyi in src or data-fallback
  window.setCurrency('KRW');
  if (typeof window.switchMainCategory === 'function') window.switchMainCategory('all');
  const sInput = document.getElementById('search-input');
  if (sInput) {
    sInput.value = '도쿠가와 이에야스';
    sInput.dispatchEvent(new Event('input', { bubbles: true }));
    await sleep(160);
    const card2048 = document.querySelector('#kits-grid [data-kit-id="2048"]');
    const img2048 = card2048 ? card2048.querySelector('img') : null;
    if (!img2048) {
      fails.push('#2048 card img not found in search DOM');
    } else {
      const s = img2048.getAttribute('src') || '';
      const fb = img2048.getAttribute('data-fallback') || '';
      if (s.includes('gunpla.fyi') || fb.includes('gunpla.fyi')) {
        fails.push('#2048 card revived gunpla.fyi (src=' + s + ', fb=' + fb + ')');
      }
    }
    sInput.value = '';
    sInput.dispatchEvent(new Event('input', { bubbles: true }));
    await sleep(120);
  }
  if (typeof window.switchMainCategory === 'function') window.switchMainCategory('gunpla');
  await sleep(100);

  return {
    pass: fails.length === 0,
    detail: fails.length === 0
      ? ('unverKrw>0=0, M1-01/02/03=OK, M1-IMG-01(selfHosted=' + allDbIds.length + '/' + kits.length + ', 0 gunpla.fyi/gunplacentral)=OK')
      : fails.join('; ')
  };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $m1Data01Js; returnByValue = $true; awaitPromise = $true }
    $m1Res = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $m1v = $m1Res.result.result.value
    $results.checks += [ordered]@{ id = "P1-15_M1_DATA_01_INTEGRITY"; pass = [bool]$m1v.pass; detail = $m1v.detail }

    # 10-C. Permanent Regression Guard: UX V5.1 Tactile Buttons PC Check (Dark & Light + Sold-out Flat)
    $uxV51PcJs = @'
(function() {
  const fails = [];
  const rootEl = document.documentElement;
  const wasLight = rootEl.classList.contains('theme-light');

  const checkMode = (modeName, isLight) => {
    rootEl.classList.toggle('theme-light', isLight);
    rootEl.classList.toggle('theme-dark', !isLight);
    rootEl.classList.toggle('dark', !isLight);

    const reqSelectors = [
      { label: 'nav-tab', sel: '.gs-nav-tab' },
      { label: 'accent-btn', sel: '.gs-accent-btn' },
      { label: 'qty-btn-active', sel: '.gs-qty-btn:not(:disabled)' }
    ];
    for (const r of reqSelectors) {
      const el = document.querySelector(r.sel);
      if (!el) {
        fails.push(modeName + ' missing ' + r.sel);
        continue;
      }
      const bgImg = getComputedStyle(el).backgroundImage || '';
      if (!bgImg.includes('linear-gradient')) {
        fails.push(modeName + ' ' + r.label + ' backgroundImage missing linear-gradient: ' + bgImg);
      }
    }

    const disQty = document.querySelector('.gs-qty-btn:disabled');
    if (disQty) {
      const disBg = getComputedStyle(disQty).backgroundImage || '';
      if (disBg !== 'none') fails.push(modeName + ' disabled .gs-qty-btn not flat: ' + disBg);
    }

    // Check .gs-radar-soldout flat rule (use live DOM element if present, else temporary detached-style probe in body)
    let soldEl = document.querySelector('.gs-radar-soldout');
    let tempSold = null;
    if (!soldEl) {
      tempSold = document.createElement('span');
      tempSold.className = 'gs-radar-action gs-radar-soldout';
      tempSold.style.position = 'fixed';
      tempSold.style.left = '-9999px';
      document.body.appendChild(tempSold);
      soldEl = tempSold;
    }
    const soldStyle = getComputedStyle(soldEl);
    if (soldStyle.backgroundImage !== 'none') fails.push(modeName + ' .gs-radar-soldout backgroundImage != none: ' + soldStyle.backgroundImage);
    if (soldStyle.boxShadow !== 'none') fails.push(modeName + ' .gs-radar-soldout boxShadow != none: ' + soldStyle.boxShadow);
    if (tempSold) tempSold.remove();
  };

  checkMode('dark', false);
  checkMode('light', true);

  // Restore original theme
  rootEl.classList.toggle('theme-light', wasLight);
  rootEl.classList.toggle('theme-dark', !wasLight);
  rootEl.classList.toggle('dark', !wasLight);

  return { pass: fails.length === 0, fails };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $uxV51PcJs; returnByValue = $true }
    $uxPcRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $uxPc = $uxPcRes.result.result.value

    if ($CaptureScreenshots) {
        Send-Cdp $ws $cmdId "Page.captureScreenshot" @{ format = "png" }
        $shotPc = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        if ($shotPc.result.data) {
            [System.IO.File]::WriteAllBytes((Join-Path $scriptDir "qa_shot_pc.png"), [System.Convert]::FromBase64String($shotPc.result.data))
        }
    }

    # Emulate Mobile (390x844) & check horizontal overflow
    Send-Cdp $ws $cmdId "Emulation.setDeviceMetricsOverride" @{ width = 390; height = 844; deviceScaleFactor = 2; mobile = $true }
    [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
    $cmdId++
    Start-Sleep -Milliseconds 300

    $mobLayoutJs = @"
(function() {
  const sw = document.documentElement.scrollWidth;
  const iw = window.innerWidth;
  const logo = document.getElementById('logo-brand-img');
  const krw = document.getElementById('curr-btn-KRW');
  const lr = logo ? logo.getBoundingClientRect() : null;
  const kr = krw ? krw.getBoundingClientRect() : null;
  const headerNoOverlap = (!lr || !kr) ? true : ((lr.right <= kr.left + 1) || (lr.bottom <= kr.top + 1));
  return {
    sw,
    iw,
    headerNoOverlap,
    logoRight: lr ? Math.round(lr.right) : 0,
    krwLeft: kr ? Math.round(kr.left) : 0
  };
})();
"@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $mobLayoutJs; returnByValue = $true }
    $mobRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $mv = $mobRes.result.result.value
    $results.mobileOverflow = ($mv.sw -gt ($mv.iw + 2))
    $mobPass = ((-not $results.mobileOverflow) -and [bool]$mv.headerNoOverlap)
    $results.checks += [ordered]@{ id = "P2-01_MOBILE_LAYOUT"; pass = $mobPass; detail = "scrollW=$($mv.sw) <= innerW=$($mv.iw), logoRight=$($mv.logoRight) <= krwLeft=$($mv.krwLeft) (noOverlap=$($mv.headerNoOverlap))" }

    # UX V5.1 Mobile 390px .gs-qty-btn 34x34px Guard (combined with PC Dark/Light tactile check -> P1-13)
    $uxV51MobJs = @'
(function() {
  const btn = document.querySelector('#kits-grid .gs-qty-btn:not(:disabled)');
  if (!btn) return { pass: false, detail: 'missing mobile .gs-qty-btn' };
  const r = btn.getBoundingClientRect();
  const w = Math.round(r.width);
  const h = Math.round(r.height);
  const ok = (h === 34 && w >= 32 && w <= 36);
  return { pass: ok, w, h, detail: 'mobileQtyBtn=' + w + 'x' + h + 'px' };
})();
'@
    Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $uxV51MobJs; returnByValue = $true }
    $uxMobRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
    $cmdId++
    $uxMob = $uxMobRes.result.result.value
    $uxAllFails = @()
    if ($uxPc.fails) { $uxAllFails += $uxPc.fails }
    if (-not $uxMob.pass) { $uxAllFails += ("mobile qty btn size mismatch: " + $uxMob.detail) }
    $uxPass = ([bool]$uxPc.pass -and [bool]$uxMob.pass)
    $results.checks += [ordered]@{
        id = "P1-13_UX_V5_1_TACTILE_BUTTONS"
        pass = $uxPass
        detail = if ($uxPass) { "Dark+Light linear-gradient verified (.gs-nav-tab/.gs-accent-btn/.gs-qty-btn), .gs-radar-soldout=none flat, $($uxMob.detail)" } else { ($uxAllFails -join '; ') }
    }

    if ($CaptureScreenshots) {
        Send-Cdp $ws $cmdId "Page.captureScreenshot" @{ format = "png" }
        $shotMob = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        if ($shotMob.result.data) {
            [System.IO.File]::WriteAllBytes((Join-Path $scriptDir "qa_shot_mobile.png"), [System.Convert]::FromBase64String($shotMob.result.data))
        }
    }

    # ==============================================================================
    # PHASE 2 (LOCAL MODE ONLY): AUTHENTICATED E2E CRUD, CLOUD MERGE & 3-LANG LABELS
    # ==============================================================================
    if ($Mode -eq "local") {
        # Restore Desktop Viewport (1440x900)
        Send-Cdp $ws $cmdId "Emulation.setDeviceMetricsOverride" @{ width = 1440; height = 900; deviceScaleFactor = 1; mobile = $false }
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++
        Start-Sleep -Milliseconds 200

        # Seed mock authenticated session in localStorage & reload
        $seedAuthJs = @"
(function() {
  const b64url = (obj) => btoa(unescape(encodeURIComponent(JSON.stringify(obj)))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  const exp = Math.floor(Date.now() / 1000) + 3600;
  const tok = b64url({ alg: 'RS256', typ: 'JWT' }) + '.' + b64url({ sub: 'qa_user_001', email: 'qa@gunplaset.local', name: 'QA Builder', picture: '', exp }) + '.qa_sig';
  localStorage.clear();
  localStorage.setItem('gunplaset_auth_token_v1', tok);
  localStorage.setItem('gunplaset_user_info_v1', JSON.stringify({ userId: 'qa_user_001', email: 'qa@gunplaset.local', name: 'QA Builder', picture: '' }));
  localStorage.setItem('gunplaset_user_profile_v1', JSON.stringify({ user_id: 'qa_user_001', country: 'KR', region: '서울특별시', age_group: '30s', gender: 'U', privacy_agreed_at: '2026-12-16T00:00:00Z' }));
  localStorage.setItem('gunpladex_active_currency', 'KRW');
  return true;
})();
"@
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $seedAuthJs; returnByValue = $true }
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++

        Send-Cdp $ws $cmdId "Page.reload" @{ ignoreCache = $true }
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++

        # Wait for authenticated session & cards to hydrate
        $authReady = $false
        for ($w = 0; $w -lt 50; $w++) {
            Start-Sleep -Milliseconds 200
            Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = "Boolean(document.getElementById('user-profile-btn') && !document.getElementById('user-profile-btn').classList.contains('hidden') && document.querySelectorAll('#kits-grid .gs-qty-grid').length >= 2)"; returnByValue = $true }
            $evalAuth = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
            $cmdId++
            if ($evalAuth.result.result.value -eq $true) { $authReady = $true; break }
        }
        Start-Sleep -Milliseconds 300

        # 2-1. P0-09_AUTH_CRUD_INCREMENT & P0-10_AUTH_CRUD_DECREMENT_ZERO
        $crudJs = @"
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const out = { incPass: false, incDetail: '', decPass: false, decDetail: '', kitA: '', kitB: '' };

  // Pick first two released kit cards (cards that have .gs-qty-grid)
  const grids = Array.from(document.querySelectorAll('#kits-grid .gs-qty-grid'));
  const cardA = grids[0] ? grids[0].closest('[data-kit-id]') : null;
  const cardB = grids[1] ? grids[1].closest('[data-kit-id]') : null;
  if (!cardA || !cardB) {
    out.incDetail = 'Could not find 2 released kit cards with .gs-qty-grid';
    return out;
  }
  const kitId = cardA.getAttribute('data-kit-id');
  out.kitA = kitId;
  out.kitB = cardB.getAttribute('data-kit-id');

  const getCard = (id) => document.querySelector('#kits-grid [data-kit-id="' + id + '"]');
  const clickBtn = (id, act) => {
    const btn = getCard(id)?.querySelector('[data-qty-action="' + act + '"]');
    if (btn) btn.click();
  };

  // --- P0-09: Increment backlog +1, inProgress +1, built +1 ---
  clickBtn(kitId, 'backlog-plus');
  clickBtn(kitId, 'inprogress-plus');
  clickBtn(kitId, 'built-plus');
  await sleep(100);

  const c1 = getCard(kitId);
  const cB = c1?.querySelector('[data-qty-role="backlog"]')?.textContent?.trim();
  const cP = c1?.querySelector('[data-qty-role="inprogress"]')?.textContent?.trim();
  const cU = c1?.querySelector('[data-qty-role="built"]')?.textContent?.trim();
  const badgeTxt = c1?.querySelector('.gs-owned-badge')?.textContent?.trim() || '';

  const hAll = document.getElementById('header-total-all')?.textContent?.trim() || '';
  const hB = document.getElementById('header-backlog-count')?.textContent?.trim() || '';
  const hP = document.getElementById('header-inprogress-count')?.textContent?.trim() || '';
  const hU = document.getElementById('header-built-count')?.textContent?.trim() || '';
  const stripVis = !document.getElementById('header-stats-strip')?.classList.contains('hidden');

  window.openKitModal(kitId);
  await sleep(80);
  const mB = document.getElementById('modal-qty-backlog')?.textContent?.trim();
  const mP = document.getElementById('modal-qty-inprogress')?.textContent?.trim();
  const mU = document.getElementById('modal-qty-built')?.textContent?.trim();
  const mTot = document.getElementById('modal-qty-total')?.textContent?.trim() || '';
  window.closeKitModal();

  await sleep(750);
  const cloud1 = await (await fetch('/__qa/cloud_state')).json();
  const clItem = cloud1?.collection?.[kitId];

  out.incPass = (
    cB === '1' && cP === '1' && cU === '1' && badgeTxt === '보유 3' &&
    stripVis && hAll === '3 개' && hB === '1 개' && hP === '1 개' && hU === '1 개' &&
    mB === '1' && mP === '1' && mU === '1' && mTot.includes('3') &&
    clItem && clItem.backlog === 1 && clItem.inProgress === 1 && clItem.built === 1
  );
  out.incDetail = 'card=(' + cB + ',' + cP + ',' + cU + ',badge=' + badgeTxt + '), hdr=(' + hAll + '/' + hB + '/' + hP + '/' + hU + '), modal=(' + mB + ',' + mP + ',' + mU + ',' + mTot + '), cloud=' + JSON.stringify(clItem || null);

  // --- P0-10: Decrement backlog -1 -> exact 0, then all -> 0 & delete ---
  clickBtn(kitId, 'backlog-minus');
  await sleep(80);
  const c2 = getCard(kitId);
  const bAfterMinus = c2?.querySelector('[data-qty-role="backlog"]')?.textContent?.trim();
  const bMinusDisabled = Boolean(c2?.querySelector('[data-qty-action="backlog-minus"]')?.disabled);
  const hAfterB = document.getElementById('header-total-all')?.textContent?.trim() || '';

  clickBtn(kitId, 'inprogress-minus');
  clickBtn(kitId, 'built-minus');
  await sleep(100);

  const c3 = getCard(kitId);
  const zB = c3?.querySelector('[data-qty-role="backlog"]')?.textContent?.trim();
  const zP = c3?.querySelector('[data-qty-role="inprogress"]')?.textContent?.trim();
  const zU = c3?.querySelector('[data-qty-role="built"]')?.textContent?.trim();
  const badgeGone = !c3?.querySelector('.gs-owned-badge');
  const stripHidden = Boolean(document.getElementById('header-stats-strip')?.classList.contains('hidden'));
  const storedRaw = JSON.parse(localStorage.getItem('gunplaset_col_v3_qa_user_001') || '{}');
  const localDeleted = !(storedRaw.collection && Object.prototype.hasOwnProperty.call(storedRaw.collection, kitId));

  await sleep(750);
  const cloud2 = await (await fetch('/__qa/cloud_state')).json();
  const cloudDeleted = !(cloud2.collection && Object.prototype.hasOwnProperty.call(cloud2.collection, kitId));

  out.decPass = (
    bAfterMinus === '0' && bMinusDisabled && hAfterB === '2 개' &&
    zB === '0' && zP === '0' && zU === '0' && badgeGone && stripHidden && localDeleted && cloudDeleted
  );
  out.decDetail = 'afterB0=(' + bAfterMinus + ',dis=' + bMinusDisabled + ',hdr=' + hAfterB + '), allZero=(' + zB + ',' + zP + ',' + zU + ',badgeGone=' + badgeGone + ',localDel=' + localDeleted + ',cloudDel=' + cloudDeleted + ')';

  return out;
})();
"@
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $crudJs; returnByValue = $true; awaitPromise = $true }
        $crudRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        $cv = $crudRes.result.result.value
        $results.checks += [ordered]@{ id = "P0-09_AUTH_CRUD_INCREMENT"; pass = ($authReady -and [bool]$cv.incPass); detail = $cv.incDetail }
        $results.checks += [ordered]@{ id = "P0-10_AUTH_CRUD_DECREMENT_ZERO"; pass = ($authReady -and [bool]$cv.decPass); detail = $cv.decDetail }

        # 2-2. P0-11_CLOUD_MERGE_NO_RESURRECT (Case A: delete->0 + Case B: wishlist+backlog->0 vs stale cloud 1 + Page.reload)
        $kitA = [string]$cv.kitA
        $kitB = [string]$cv.kitB
        $prepMergeJs = @"
(async function() {
  const sleep = (ms) => new Promise(r => setTimeout(r, ms));
  const kitA = '$kitA';
  const kitB = '$kitB';
  const getCard = (id) => document.querySelector('#kits-grid [data-kit-id="' + id + '"]');

  // Step 1: Set kitA backlog=1, kitB wishlist=true & backlog=1 and wait for sync
  getCard(kitA)?.querySelector('[data-qty-action="backlog-plus"]')?.click();
  window.toggleWishlist(kitB);
  getCard(kitB)?.querySelector('[data-qty-action="backlog-plus"]')?.click();
  await sleep(750);

  // Step 2: Decrement BOTH kitA and kitB to backlog=0 locally (creates pendingOps[kitA]=null and pendingOps[kitB]={backlog:0,wishlist:true})
  getCard(kitA)?.querySelector('[data-qty-action="backlog-minus"]')?.click();
  getCard(kitB)?.querySelector('[data-qty-action="backlog-minus"]')?.click();

  // Immediately inject STALE cloud=1 for BOTH kitA and kitB BEFORE debounce fires, then reload!
  const staleCloud = {};
  staleCloud[kitA] = { backlog: 1, inProgress: 0, built: 0, wishlist: false, notes: '', customPrice: null };
  staleCloud[kitB] = { backlog: 1, inProgress: 0, built: 0, wishlist: true, notes: '', customPrice: null };
  await fetch('/__qa/cloud_state', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ collection: staleCloud, resetSyncCalls: true, ignoreSyncUntilGet: true })
  });

  // Ensure local pendingOps are persisted before reload
  const v3 = JSON.parse(localStorage.getItem('gunplaset_col_v3_qa_user_001') || '{}');
  return {
    kitA_tombstone: v3.pendingOps && v3.pendingOps[kitA] === null,
    kitB_pendingZeroWish: Boolean(v3.pendingOps && v3.pendingOps[kitB] && v3.pendingOps[kitB].backlog === 0 && v3.pendingOps[kitB].wishlist === true)
  };
})();
"@
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $prepMergeJs; returnByValue = $true; awaitPromise = $true }
        $prepRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        $pv = $prepRes.result.result.value

        # Real Page.reload to test hydrateFromCloud() against stale cloud=1
        Send-Cdp $ws $cmdId "Page.reload" @{ ignoreCache = $true }
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++

        for ($w = 0; $w -lt 50; $w++) {
            Start-Sleep -Milliseconds 200
            Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = "Boolean(document.getElementById('user-profile-btn') && !document.getElementById('user-profile-btn').classList.contains('hidden') && document.querySelectorAll('#kits-grid .gs-qty-grid').length >= 2)"; returnByValue = $true }
            $evalReload = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
            $cmdId++
            if ($evalReload.result.result.value -eq $true) { break }
        }
        Start-Sleep -Milliseconds 900

        $verifyMergeJs = @"
(async function() {
  const kitA = '$kitA';
  const kitB = '$kitB';
  const getCard = (id) => document.querySelector('#kits-grid [data-kit-id="' + id + '"]');
  const aVal = getCard(kitA)?.querySelector('[data-qty-role="backlog"]')?.textContent?.trim();
  const aNoBadge = !getCard(kitA)?.querySelector('.gs-owned-badge');
  const bVal = getCard(kitB)?.querySelector('[data-qty-role="backlog"]')?.textContent?.trim();
  const bNoBadge = !getCard(kitB)?.querySelector('.gs-owned-badge');
  const bWishOn = Boolean(getCard(kitB)?.querySelector('button.bg-rose-500'));
  const cloud = await (await fetch('/__qa/cloud_state')).json();
  const clA = cloud?.collection?.[kitA] || null;
  const clB = cloud?.collection?.[kitB] || null;

  const pass = (
    aVal === '0' && aNoBadge && !clA &&
    bVal === '0' && bNoBadge && bWishOn &&
    clB && clB.backlog === 0 && clB.wishlist === true
  );
  return {
    pass,
    detail: 'kitA=(' + aVal + ',noBadge=' + aNoBadge + ',cloudA=' + JSON.stringify(clA) + '), kitB=(' + bVal + ',wish=' + bWishOn + ',cloudB=' + JSON.stringify(clB) + ')'
  };
})();
"@
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = $verifyMergeJs; returnByValue = $true; awaitPromise = $true }
        $vmRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        $vm = $vmRes.result.result.value
        $mergePass = ([bool]$pv.kitA_tombstone -and [bool]$pv.kitB_pendingZeroWish -and [bool]$vm.pass)
        $results.checks += [ordered]@{ id = "P0-11_CLOUD_MERGE_NO_RESURRECT"; pass = $mergePass; detail = "prep(A=$($pv.kitA_tombstone),B=$($pv.kitB_pendingZeroWish)), reload=$($vm.detail)" }

        # 2-3. P1-07_3LANG_CARD_LABELS_AND_SLANG (KRW/JPY/USD x PC & Mobile)
        $langCheckJs = @"
(function(viewportTag) {
  const expected = {
    KRW: ['새제품', '조립중', '완성'],
    JPY: ['未開封', '組立中', '完成'],
    USD: ['Unbuilt', 'Building', 'Built']
  };
  const issues = [];
  for (const lang of ['KRW', 'JPY', 'USD']) {
    window.setCurrency(lang);
    const grids = Array.from(document.querySelectorAll('#kits-grid .gs-qty-grid')).slice(0, 6);
    if (grids.length === 0) {
      issues.push(viewportTag + '/' + lang + ': no .gs-qty-grid');
      continue;
    }
    grids.forEach((g, idx) => {
      const labels = Array.from(g.querySelectorAll('.gs-qty-label'));
      const texts = labels.map(el => el.textContent.trim());
      if (JSON.stringify(texts) !== JSON.stringify(expected[lang])) {
        issues.push(viewportTag + '/' + lang + '/card' + idx + ' labels=' + JSON.stringify(texts));
      }
      labels.forEach(el => {
        if (el.scrollWidth > el.clientWidth + 1) {
          issues.push(viewportTag + '/' + lang + '/card' + idx + ' truncated:' + el.textContent + '(' + el.scrollWidth + '>' + el.clientWidth + ')');
        }
      });
    });
    const bodyTxt = document.body.innerText || '';
    if (bodyTxt.includes('프라탑') || bodyTxt.includes('積みプラ')) {
      issues.push(viewportTag + '/' + lang + ': prohibited slang found in DOM');
    }
  }
  window.setCurrency('KRW');
  return { pass: issues.length === 0, issues };
})
"@
        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = "($langCheckJs)('PC')"; returnByValue = $true }
        $langPcRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        $lpc = $langPcRes.result.result.value

        # Switch to Mobile (390x844) & check 3-lang labels + truncation + slang
        Send-Cdp $ws $cmdId "Emulation.setDeviceMetricsOverride" @{ width = 390; height = 844; deviceScaleFactor = 2; mobile = $true }
        [void](Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results))
        $cmdId++
        Start-Sleep -Milliseconds 250

        Send-Cdp $ws $cmdId "Runtime.evaluate" @{ expression = "($langCheckJs)('MOBILE')"; returnByValue = $true }
        $langMobRes = Receive-CdpUntilId $ws $cmdId $originHost ([ref]$results)
        $cmdId++
        $lmob = $langMobRes.result.result.value

        $allLangIssues = @()
        if ($lpc.issues) { $allLangIssues += $lpc.issues }
        if ($lmob.issues) { $allLangIssues += $lmob.issues }
        $langAllPass = ([bool]$lpc.pass -and [bool]$lmob.pass)
        $results.checks += [ordered]@{ id = "P1-07_3LANG_CARD_LABELS_AND_SLANG"; pass = $langAllPass; detail = if ($langAllPass) { "KRW/JPY/USD x PC/MOBILE 3-cell labels exact, 0 truncations, 0 slang" } else { ($allLangIssues -join '; ') } }
    }

    # Final Runtime / Network Zero-Error Checks (P0-02)
    $noJsErr = ($results.jsExceptions.Count -eq 0 -and $results.consoleErrors.Count -eq 0)
    $noHttpErr = ($results.sameOriginHttpErr.Count -eq 0)
    $results.checks += [ordered]@{ id = "P0-02_ZERO_JS_ERR"; pass = $noJsErr; detail = "exceptions=$($results.jsExceptions.Count), consoleErr=$($results.consoleErrors.Count)" }
    $results.checks += [ordered]@{ id = "P0-02_ZERO_404"; pass = $noHttpErr; detail = "sameOriginHttpErr=$($results.sameOriginHttpErr.Count)" }

    $allPassed = $true
    foreach ($c in $results.checks) {
        $icon = if ($c.pass) { "✅" } else { "❌"; $allPassed = $false }
        Write-Output "$icon [$($c.id)] $($c.detail)"
    }
    if (-not $noJsErr) { Write-Output "   JS Errors: $($results.jsExceptions -join ' | ') $($results.consoleErrors -join ' | ')" }
    if (-not $noHttpErr) { Write-Output "   HTTP Errors: $($results.sameOriginHttpErr -join ' | ')" }

    $results.passed = $allPassed
    $jsonOut = $results | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText((Join-Path $scriptDir ".last_cdp_qa.json"), $jsonOut, (New-Object System.Text.UTF8Encoding($false)))

    if (-not $allPassed) { exit 1 }
    Write-Output "🎉 CDP Browser QA ($Mode) PASSED 100% (BUILD_ID=$($results.buildId))"
} finally {
    if ($ws) { try { $ws.Dispose() } catch {} }
    if ($edgeProc -and -not $edgeProc.HasExited) { try { Stop-Process -Id $edgeProc.Id -Force } catch {} }
    if ($localServerJob) {
        try { Invoke-WebRequest -Uri "http://127.0.0.1:$httpPort/__shutdown" -UseBasicParsing -TimeoutSec 2 | Out-Null } catch {}
        try { Wait-Job $localServerJob -Timeout 3 | Out-Null; Stop-Job $localServerJob -ErrorAction SilentlyContinue; Remove-Job $localServerJob -Force -ErrorAction SilentlyContinue } catch {}
    }
    Start-Sleep -Milliseconds 300
    if (Test-Path $tempProfile) { try { Remove-Item $tempProfile -Recurse -Force -ErrorAction SilentlyContinue } catch {} }
}
