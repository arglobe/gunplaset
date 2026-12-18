param(
    [string]$BaseUrl = "https://gunplaset.arglobe.workers.dev",
    [string]$ExpectedBuildId = "",
    [switch]$OpenReport
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Continue"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir
$BaseUrl = $BaseUrl.TrimEnd('/')

if (-not $ExpectedBuildId) {
    $idFile = Join-Path $scriptDir ".latest_build_id.txt"
    if (Test-Path $idFile) {
        $ExpectedBuildId = (Get-Content $idFile -Raw -Encoding UTF8).Trim()
    }
}

$ua = "GunplaSet-LiveQA/1.0"
$checks = New-Object System.Collections.Generic.List[object]

function Add-Check {
    param([string]$Group, [string]$Id, [string]$Title, [string]$Status, [string]$Detail)
    $checks.Add([PSCustomObject]@{
        Group  = $Group
        Id     = $Id
        Title  = $Title
        Status = $Status  # PASS | WARN | FAIL
        Detail = $Detail
    })
    $icon = switch ($Status) { "PASS" { "✅" } "WARN" { "⚠️" } default { "❌" } }
    Write-Output "$icon [$Id] $Title — $Detail"
}

function Invoke-RawHttp {
    param([string]$Url, [string]$Method = "GET", [hashtable]$Headers = @{}, [string]$Body = $null)
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($Url)
            $req.Method = $Method
            $req.UserAgent = $ua
            $req.Timeout = 12000
            $req.AllowAutoRedirect = $true
            foreach ($k in $Headers.Keys) {
                if ($k -eq "Content-Type") { $req.ContentType = $Headers[$k] }
                else { $req.Headers.Add($k, $Headers[$k]) }
            }
            if ($Method -ne "GET" -and $Method -ne "HEAD" -and -not [string]::IsNullOrEmpty($Body)) {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
                $req.ContentLength = $bytes.Length
                $stream = $req.GetRequestStream()
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Close()
            }
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $txt = $sr.ReadToEnd()
            $sr.Close()
            $hdrMap = @{}
            foreach ($hk in $resp.Headers.AllKeys) { $hdrMap[$hk.ToLower()] = $resp.Headers[$hk] }
            $code = [int]$resp.StatusCode
            $resp.Close()
            return @{ Status = $code; Headers = $hdrMap; Body = $txt }
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $resp = $_.Exception.Response
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $txt = $sr.ReadToEnd()
                $sr.Close()
                $hdrMap = @{}
                foreach ($hk in $resp.Headers.AllKeys) { $hdrMap[$hk.ToLower()] = $resp.Headers[$hk] }
                $code = [int]$resp.StatusCode
                $resp.Close()
                return @{ Status = $code; Headers = $hdrMap; Body = $txt }
            }
            if ($attempt -eq 1) {
                Start-Sleep -Seconds 1
                continue
            }
            return @{ Status = 0; Headers = @{}; Body = $_.Exception.Message }
        }
    }
}

Write-Output "=================================================================="
Write-Output "🧪 GunplaSet Live QA Suite v2.0 — Target: $BaseUrl"
Write-Output "=================================================================="

# ------------------------------------------------------------------------------
# 1. Root HTML, BUILD_ID & Security Headers
# ------------------------------------------------------------------------------
$rootResp = Invoke-RawHttp -Url "$BaseUrl/"
$liveBuildId = ""
if ($rootResp.Body -match '<meta\s+name="gs-build"\s+content="([^"]+)"') {
    $liveBuildId = $Matches[1]
}
$buildMatch = ($rootResp.Status -eq 200) -and ($rootResp.Body.Contains("</html>")) -and (-not $ExpectedBuildId -or $liveBuildId -eq $ExpectedBuildId)
Add-Check "DEPLOY" "P0-08" "최신 버전(BUILD_ID) 라이브 반영" $(if ($buildMatch) { "PASS" } else { "FAIL" }) "HTTP $($rootResp.Status), live=$liveBuildId (expected=$ExpectedBuildId)"

$hasNoSniff = ($rootResp.Headers["x-content-type-options"] -match "nosniff")
$hasXfo = ($rootResp.Headers["x-frame-options"] -match "DENY|SAMEORIGIN")
$hasRef = [bool]$rootResp.Headers["referrer-policy"]
$hasNoCache = ($rootResp.Headers["cache-control"] -match "no-cache")
Add-Check "SECURITY" "P1-05A" "메인 페이지 보안·캐시 헤더(_headers)" $(if ($hasNoSniff -and $hasXfo -and $hasRef -and $hasNoCache) { "PASS" } else { "WARN" }) "nosniff=$hasNoSniff, xfo=$hasXfo, ref=$hasRef, no-cache=$hasNoCache"

# ------------------------------------------------------------------------------
# 2. Service Worker (sw.js) & Manifest
# ------------------------------------------------------------------------------
$swResp = Invoke-RawHttp -Url "$BaseUrl/sw.js"
$swJsOk = ($swResp.Status -eq 200) -and ($swResp.Headers["content-type"] -match "javascript") -and (-not $liveBuildId -or $swResp.Body.Contains($liveBuildId))
Add-Check "CACHE" "P2-02" "PWA 서비스워커(sw.js) 자동 캐시 갱신" $(if ($swJsOk) { "PASS" } else { "FAIL" }) "HTTP $($swResp.Status), buildMatch=$($swResp.Body.Contains($liveBuildId))"

# ------------------------------------------------------------------------------
# 3. API Health & D1 Binding
# ------------------------------------------------------------------------------
$healthResp = Invoke-RawHttp -Url "$BaseUrl/api/health"
$healthJson = $null
try { $healthJson = $healthResp.Body | ConvertFrom-Json } catch {}
$healthOk = ($healthResp.Status -eq 200 -and $healthJson -and $healthJson.status -eq "ok" -and $healthJson.dbBound -eq $true)
Add-Check "SERVER" "P0-05" "서버 API 및 Cloudflare D1 DB 연결" $(if ($healthOk) { "PASS" } else { "FAIL" }) "HTTP $($healthResp.Status), dbBound=$($healthJson.dbBound), policy=$($healthJson.policyVersion)"

# ------------------------------------------------------------------------------
# 4. Non-Destructive Security Battery (~18 paced probes)
# ------------------------------------------------------------------------------
$blockedPaths = @(
    "/worker.js", "/wrangler.jsonc", "/schema.sql", "/master_kits.json",
    "/kit_image_db.js.bak", "/my_collection.js", "/visual_audit_report.html",
    "/.github/workflows/weekly_radar_pipeline.yml", "/.git/HEAD", "/.env"
)
$leakedPaths = @()
foreach ($bp in $blockedPaths) {
    $r = Invoke-RawHttp -Url "$BaseUrl$bp"
    if ($r.Status -ne 404) { $leakedPaths += "$bp($($r.Status))" }
    Start-Sleep -Milliseconds 120
}
Add-Check "SECURITY" "P0-07A" "내부 소스·설정 파일 10종 외부 노출 차단" $(if ($leakedPaths.Count -eq 0) { "PASS" } else { "FAIL" }) $(if ($leakedPaths.Count -eq 0) { "10/10 전부 404 차단 완료" } else { "노출 감지: $($leakedPaths -join ', ')" })

# Protected & Admin endpoints without auth -> 401
$authProbes = @(
    @{ m = "GET";    p = "/api/admin/subscribers" },
    @{ m = "GET";    p = "/api/admin/stats" },
    @{ m = "GET";    p = "/api/collection" },
    @{ m = "POST";   p = "/api/user/preferences" },
    @{ m = "POST";   p = "/api/collection/sync" },
    @{ m = "DELETE"; p = "/api/user/delete" }
)
$authFails = @()
foreach ($ap in $authProbes) {
    $r = Invoke-RawHttp -Url "$BaseUrl$($ap.p)" -Method $ap.m -Headers @{ "Content-Type" = "application/json" } -Body $(if ($ap.m -eq "POST") { "{}" } else { $null })
    if ($r.Status -ne 401) { $authFails += "$($ap.m) $($ap.p)=>$($r.Status)" }
    Start-Sleep -Milliseconds 120
}
Add-Check "SECURITY" "P0-06A" "비로그인 보호·관리자 API 401 차단" $(if ($authFails.Count -eq 0) { "PASS" } else { "FAIL" }) $(if ($authFails.Count -eq 0) { "5/5 전부 401 차단" } else { "실패: $($authFails -join ', ')" })

# Forged JWT probes (alg:none, alg:HS256, expired exp, wrong aud) -> 401
function New-FakeJwt($hdrObj, $payObj) {
    $h = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($hdrObj | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+','-').Replace('/','_')
    $p = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($payObj | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+','-').Replace('/','_')
    return "$h.$p.invalid_sig"
}
$fakeJwts = @(
    (New-FakeJwt @{ alg = "none"; kid = "x" } @{ sub = "0"; aud = "x"; iss = "https://accounts.google.com"; exp = 9999999999; email_verified = $true }),
    (New-FakeJwt @{ alg = "HS256"; kid = "x" } @{ sub = "0"; aud = "x"; iss = "https://accounts.google.com"; exp = 9999999999; email_verified = $true }),
    (New-FakeJwt @{ alg = "RS256"; kid = "x" } @{ sub = "0"; aud = "60160807090-q7io7t68gef3k64hd9pcdfsl5hc2pnhi.apps.googleusercontent.com"; iss = "https://accounts.google.com"; exp = 1000000000; email_verified = $true }),
    (New-FakeJwt @{ alg = "RS256"; kid = "x" } @{ sub = "0"; aud = "wrong-client-id"; iss = "https://accounts.google.com"; exp = 9999999999; email_verified = $true })
)
$jwtFails = @()
foreach ($fj in $fakeJwts) {
    $r = Invoke-RawHttp -Url "$BaseUrl/api/auth/google" -Method "POST" -Headers @{ "Content-Type" = "application/json" } -Body (@{ id_token = $fj } | ConvertTo-Json -Compress)
    if ($r.Status -ne 401) { $jwtFails += "HTTP $($r.Status)" }
    Start-Sleep -Milliseconds 120
}
Add-Check "SECURITY" "P0-06B" "위조·만료·타앱 JWT 토큰 4종 401 차단" $(if ($jwtFails.Count -eq 0) { "PASS" } else { "FAIL" }) $(if ($jwtFails.Count -eq 0) { "4/4 위조 토큰 전부 차단" } else { "실패: $($jwtFails -join ', ')" })

# CORS & Evil Origin CSRF block (403)
$corsBad = Invoke-RawHttp -Url "$BaseUrl/api/auth/google" -Method "POST" -Headers @{ "Content-Type" = "application/json"; "Origin" = "https://evil.example" } -Body "{}"
$corsBadOk = ($corsBad.Status -eq 403 -and -not $corsBad.Headers["access-control-allow-origin"])
Add-Check "SECURITY" "P0-07B" "외부 악성 Origin CSRF 요청 403 차단" $(if ($corsBadOk) { "PASS" } else { "FAIL" }) "HTTP $($corsBad.Status), ACAO=$($corsBad.Headers['access-control-allow-origin'])"

# 413 Payload Too Large cap (9KB > 8KB on /api/auth/google)
$bigBody = '{"id_token":"' + ('a' * 9000) + '"}'
$capResp = Invoke-RawHttp -Url "$BaseUrl/api/auth/google" -Method "POST" -Headers @{ "Content-Type" = "application/json" } -Body $bigBody
Add-Check "SECURITY" "P1-05B" "대용량 페이로드 DoS 413 차단" $(if ($capResp.Status -eq 413) { "PASS" } else { "FAIL" }) "9KB 요청 → HTTP $($capResp.Status)"

# Public stats PII leak check
$statsResp = Invoke-RawHttp -Url "$BaseUrl/api/stats/rankings"
$statsClean = ($statsResp.Status -eq 200 -and -not $statsResp.Body.Contains("@") -and -not $statsResp.Body.Contains("user_id"))
Add-Check "SECURITY" "P1-05C" "공개 통계 API 개인정보(PII) 0바이트 검증" $(if ($statsClean) { "PASS" } else { "FAIL" }) "HTTP $($statsResp.Status), zeroEmailPII=$statsClean"

# Public 24/7 Radar Overlay API check (P1-05D)
$overlayResp = Invoke-RawHttp -Url "$BaseUrl/api/radar-overlay"
$overlayJsonOk = $false
$overlayPiiClean = $false
$overlayBadUrls = 0
$overlayNoticesCnt = 0
$overlayStatusCnt = 0
if ($overlayResp.Status -eq 200 -and $overlayResp.Body) {
    $overlayPiiClean = (-not $overlayResp.Body.Contains("@") -and -not $overlayResp.Body.Contains("user_id"))
    try {
        $ovObj = $overlayResp.Body | ConvertFrom-Json
        $hasNotices = ($null -ne $ovObj.storeNotices)
        $hasStatuses = ($null -ne $ovObj.statusOverrides)
        $overlayJsonOk = ($ovObj.success -eq $true -and $hasNotices -and $hasStatuses)
        $overlayNoticesCnt = @($ovObj.storeNotices).Count
        $overlayStatusCnt = @($ovObj.statusOverrides.PSObject.Properties).Count
        $urlHits = [regex]::Matches($overlayResp.Body, 'https?://[^\s"''<>]+')
        foreach ($uh in $urlHits) {
            $uStr = $uh.Value
            if ($uStr -notmatch '^https://cafe\.naver\.com/gbasekorea/\d{1,10}$' -and $uStr -notmatch '^https://www\.bnkrmall\.co\.kr/goods/detail\.do\?gno=\d{1,12}$') {
                $overlayBadUrls++
            }
        }
    } catch {
        $overlayJsonOk = $false
    }
}
$overlayPass = ($overlayResp.Status -eq 200 -and $overlayJsonOk -and $overlayPiiClean -and $overlayBadUrls -eq 0)
Add-Check "SECURITY" "P1-05D" "공개 레이더 오버레이 API 무결성·Zero-PII·화이트리스트 검증" $(if ($overlayPass) { "PASS" } else { "FAIL" }) "HTTP $($overlayResp.Status), jsonOk=$overlayJsonOk, zeroPII=$overlayPiiClean, badUrls=$overlayBadUrls, notices=$overlayNoticesCnt, statuses=$overlayStatusCnt"

# ------------------------------------------------------------------------------
# 5. Wire Size (Brotli/Gzip), TTFB, 15-Image Sampling & Free-Tier CDN Check
# ------------------------------------------------------------------------------
$wireMB = 0; $ttfbMs = 0; $encType = "none"
try {
    $curlOut = & curl.exe -s -o NUL --compressed -w "%{http_code} %{time_starttransfer} %{size_download}" -D "$env:TEMP\gs_qa_hdr.txt" "$BaseUrl/"
    $parts = $curlOut.Trim() -split "\s+"
    $ttfbMs = [math]::Round([double]$parts[1] * 1000, 0)
    $wireMB = [math]::Round([double]$parts[2] / 1MB, 2)
    $hdrTxt = Get-Content "$env:TEMP\gs_qa_hdr.txt" -Raw -ErrorAction SilentlyContinue
    if ($hdrTxt -match "(?i)content-encoding:\s*(\S+)") { $encType = $Matches[1].Trim() }
} catch {}
$perfStatus = if ($wireMB -gt 0 -and $wireMB -lt 2.5 -and $ttfbMs -lt 800 -and $encType -match "br|gzip") { "PASS" } elseif ($wireMB -lt 3.5 -and $ttfbMs -lt 1500) { "WARN" } else { "FAIL" }
Add-Check "PERF" "P1-06A" "압축 전송 용량 및 첫 응답 속도(TTFB)" $perfStatus "압축($encType)=${wireMB}MB, TTFB=${ttfbMs}ms"

# Image sampling (3 PWA icons + 9 local kit images + 3 self-hosted WebP media assets)
$mediaBaseQa = "https://gunplaset-media.arglobe.workers.dev"
$imgList = @("$BaseUrl/images/icon-192.png", "$BaseUrl/images/icon-512.png", "$BaseUrl/images/apple-touch-icon.png")
$imgMatches = [regex]::Matches($rootResp.Body, '"images/([0-9_]+\.jpg)"') | ForEach-Object { "$BaseUrl/images/" + $_.Groups[1].Value } | Select-Object -Unique
if ($imgMatches.Count -gt 9) {
    $imgList += ($imgMatches | Get-Random -Count 9)
} else {
    $imgList += $imgMatches
}
$imgList += @("$mediaBaseQa/products/1.webp", "$mediaBaseQa/boxarts/1.webp", "$mediaBaseQa/extras/2616_1.webp")
$brokenImgs = @()
foreach ($im in $imgList) {
    $imgOk = $false
    $lastStatus = 0
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $ir = Invoke-RawHttp -Url $im -Method "HEAD"
        $lastStatus = $ir.Status
        $lenRaw = $ir.Headers["content-length"]
        $lenOk = (-not $lenRaw) -or ([int]$lenRaw -ge 1000)
        if ($ir.Status -eq 200 -and ($ir.Headers["content-type"] -match "^image/") -and $lenOk) {
            $imgOk = $true
            break
        }
        if ($attempt -eq 1) {
            Start-Sleep -Seconds 1
        }
    }
    if (-not $imgOk) {
        $brokenImgs += "$im($lastStatus)"
    }
}
$wranglerRaw = Get-Content (Join-Path $rootDir "wrangler.jsonc") -Raw -Encoding UTF8
$freeTierSafe = $wranglerRaw.Contains('"/api/*"') -and -not $wranglerRaw.Contains('"run_worker_first": true')
Add-Check "PERF" "P1-06B" "라이브 이미지(로컬+자체WebP) 샘플링 & 무료 CDN 직서빙" $(if ($brokenImgs.Count -eq 0 -and $freeTierSafe) { "PASS" } else { "FAIL" }) "정상=$($imgList.Count - $brokenImgs.Count)/$($imgList.Count), 무료쿼터안전=$freeTierSafe"

# ------------------------------------------------------------------------------
# 5B. P0-07C: 100% Local Image <-> GitHub main Tree Sync & Live Edge Regression Gate
# ------------------------------------------------------------------------------
$p07cMissing = New-Object System.Collections.Generic.List[string]
$p07cTotalLocal = 0
$p07cTreeOk = $false
$p07cErrDetail = ""
try {
    $imgDbPathQa = Join-Path $rootDir "src\kit_image_db.js"
    if (-not (Test-Path $imgDbPathQa)) { $imgDbPathQa = Join-Path $rootDir "kit_image_db.js" }
    $imgDbRawQa = [System.IO.File]::ReadAllText($imgDbPathQa, [System.Text.Encoding]::UTF8)
    $imgDbObjQa = $imgDbRawQa.Substring($imgDbRawQa.IndexOf('{')).Trim().TrimEnd(';') | ConvertFrom-Json

    $localRefSetQa = New-Object System.Collections.Generic.HashSet[string]
    foreach ($p in $imgDbObjQa.PSObject.Properties) {
        $e = $p.Value
        if ($null -eq $e) { continue }
        $cUrls = @($e.product_url, $e.product_cdn_url, $e.boxart_url, $e.boxart_cdn_url)
        if ($e.gallery) {
            foreach ($g in $e.gallery) {
                if ($g -is [string]) { $cUrls += $g }
                elseif ($null -ne $g) {
                    if ($g.url) { $cUrls += [string]$g.url }
                    if ($g.cdn_url) { $cUrls += [string]$g.cdn_url }
                }
            }
        }
        foreach ($cu in $cUrls) {
            $uStr = [string]$cu
            if ($uStr -match '^images/[A-Za-z0-9_.\-/]+$' -and -not $uStr.Contains('..')) {
                [void]$localRefSetQa.Add($uStr)
            }
        }
    }
    $p07cTotalLocal = $localRefSetQa.Count

    $ghHeadersQa = @{ "Accept" = "application/vnd.github+json"; "User-Agent" = $ua }
    $ghTokQa = ""
    if ($env:GUNPLASET_GH_TOKEN) {
        $ghTokQa = $env:GUNPLASET_GH_TOKEN.Trim()
    } else {
        $dpapiQa = Join-Path $env:LOCALAPPDATA "GunplaSet\gh_token.clixml"
        if (Test-Path $dpapiQa) {
            try {
                $secQa = Import-Clixml -Path $dpapiQa
                $bstrQa = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secQa)
                try { $ghTokQa = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstrQa).Trim() } finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstrQa) }
            } catch {}
        }
    }
    if ($ghTokQa) { $ghHeadersQa["Authorization"] = "Bearer $ghTokQa" }

    $ghReq = [System.Net.HttpWebRequest]::Create("https://api.github.com/repos/arglobe/gunplaset/git/trees/main?recursive=1")
    $ghReq.Method = "GET"
    $ghReq.UserAgent = $ua
    $ghReq.Timeout = 15000
    $ghReq.AllowAutoRedirect = $false
    foreach ($hk in $ghHeadersQa.Keys) {
        if ($hk -eq "Accept") { $ghReq.Accept = $ghHeadersQa[$hk] }
        elseif ($hk -ne "User-Agent") { $ghReq.Headers.Add($hk, $ghHeadersQa[$hk]) }
    }
    $ghResp = $ghReq.GetResponse()
    $ghSr = New-Object System.IO.StreamReader($ghResp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $ghBody = $ghSr.ReadToEnd()
    $ghSr.Close()
    $ghResp.Close()

    $ghTreeObj = $ghBody | ConvertFrom-Json
    if ($ghTreeObj.truncated -ne $true -and $ghTreeObj.tree) {
        $p07cTreeOk = $true
        $ghBlobSetQa = New-Object System.Collections.Generic.HashSet[string]
        foreach ($ti in $ghTreeObj.tree) {
            if ($ti.type -eq "blob") { [void]$ghBlobSetQa.Add([string]$ti.path) }
        }
        foreach ($lr in $localRefSetQa) {
            if (-not $ghBlobSetQa.Contains($lr)) { $p07cMissing.Add($lr) }
        }
    } else {
        $p07cErrDetail = "GitHub tree truncated or empty"
    }
} catch {
    $p07cErrDetail = $_.Exception.Message
}

# Explicit live Edge HTTP 200 verification on key regression targets (#4361, #4516) + Self-Hosted Media Host (gunplaset-media) security & WebP probes
$p07cLiveProbes = @("/images/s20_4361_0.jpg", "/images/4516_main_pair.jpg", "/images/4516_boxart.jpg")
$p07cLiveFails = @()
foreach ($lp in $p07cLiveProbes) {
    $lOk = $false
    $lSt = 0
    for ($att = 1; $att -le 2; $att++) {
        $lrp = Invoke-RawHttp -Url "$BaseUrl$lp" -Method "HEAD"
        $lSt = $lrp.Status
        if ($lrp.Status -eq 200 -and ($lrp.Headers["content-type"] -match "^image/")) {
            $lOk = $true
            break
        }
        if ($att -eq 1) { Start-Sleep -Milliseconds 600 }
    }
    if (-not $lOk) { $p07cLiveFails += "$lp($lSt)" }
}

# Self-hosted media host (gunplaset-media.arglobe.workers.dev) security (404 on /api/health & /_headers) + WebP 200/headers probes
$mediaHostFails = @()
foreach ($m404 in @("/api/health", "/_headers")) {
    $mr404 = Invoke-RawHttp -Url "$mediaBaseQa$m404" -Method "GET"
    if ($mr404.Status -ne 404) { $mediaHostFails += "media$m404($($mr404.Status)!=404)" }
}
foreach ($mWebp in @("/products/1.webp", "/boxarts/1.webp", "/extras/2616_1.webp")) {
    $mwOk = $false
    $mwErr = ""
    for ($att = 1; $att -le 2; $att++) {
        $mrw = Invoke-RawHttp -Url "$mediaBaseQa$mWebp" -Method "HEAD"
        $ctOk  = ($mrw.Headers["content-type"] -match "^image/webp")
        $nsOk  = ($mrw.Headers["x-content-type-options"] -match "(?i)nosniff")
        $xfoOk = ($mrw.Headers["x-frame-options"] -match "(?i)^DENY$")
        $refOk = ($mrw.Headers["referrer-policy"] -match "(?i)^no-referrer$")
        $xrtOk = ($mrw.Headers["x-robots-tag"] -match "(?i)noindex")
        $ccOk  = ($mrw.Headers["cache-control"] -match "(?i)max-age=86400")
        if ($mrw.Status -eq 200 -and $ctOk -and $nsOk -and $xfoOk -and $refOk -and $xrtOk -and $ccOk) {
            $mwOk = $true
            break
        }
        $mwErr = "st=$($mrw.Status),ct=$($mrw.Headers['content-type']),ns=$nsOk,xfo=$xfoOk,ref=$refOk,xrt=$xrtOk,cc=$ccOk"
        if ($att -eq 1) { Start-Sleep -Milliseconds 600 }
    }
    if (-not $mwOk) { $mediaHostFails += "media$mWebp($mwErr)" }
}

$p07cPass = ($p07cTreeOk -and $p07cMissing.Count -eq 0 -and $p07cLiveFails.Count -eq 0 -and $mediaHostFails.Count -eq 0)
$p07cDetail = if ($p07cTreeOk) {
    "로컬참조=$($p07cTotalLocal)장, GitHub미업로드=$($p07cMissing.Count)장, 로컬프로브=$($p07cLiveProbes.Count - $p07cLiveFails.Count)/$($p07cLiveProbes.Count), 자체WebP호스트=$(if ($mediaHostFails.Count -eq 0) { '5/5 PASS (api404+3WebP+5headers)' } else { 'FAIL [' + ($mediaHostFails -join ', ') + ']' })" + $(if ($p07cMissing.Count -gt 0) { " [누락샘플: $(($p07cMissing | Select-Object -First 5) -join ', ')]" } else { "" }) + $(if ($p07cLiveFails.Count -gt 0) { " [라이브실패: $($p07cLiveFails -join ', ')]" } else { "" })
} else {
    "GitHub 트리 조회 실패: $p07cErrDetail"
}
Add-Check "SECURITY" "P0-07C" "로컬 이미지·자체 WebP 호스트 100% 동기화 및 보안 게이트" $(if ($p07cPass) { "PASS" } else { "FAIL" }) $p07cDetail

# ------------------------------------------------------------------------------
# 6. Live Headless Edge Browser Smoke Test (CDP)
# ------------------------------------------------------------------------------
Write-Output "`n🌐 Running Live Edge CDP Browser Smoke Test..."
& powershell -ExecutionPolicy Bypass -File (Join-Path $scriptDir "qa_browser_cdp.ps1") -Mode live -LiveUrl "$BaseUrl/" -CaptureScreenshots
$cdpPass = ($LASTEXITCODE -eq 0)
Add-Check "BROWSER" "P0-02" "실제 Edge 브라우저 라이브 렌더링·콘솔 0에러·모바일 검증" $(if ($cdpPass) { "PASS" } else { "FAIL" }) $(if ($cdpPass) { "JS에러 0건, 404 0건, PC/모바일 레이아웃 정상" } else { "브라우저 QA 오류 감지 (.last_cdp_qa.json 확인)" })

# ------------------------------------------------------------------------------
# 7. Generate Traffic-Light HTML Report & Append QA History CSV
# ------------------------------------------------------------------------------
$failCount = @($checks | Where-Object { $_.Status -eq "FAIL" }).Count
$warnCount = @($checks | Where-Object { $_.Status -eq "WARN" }).Count
$passCount = @($checks | Where-Object { $_.Status -eq "PASS" }).Count
$overall = if ($failCount -gt 0) { "FAIL" } elseif ($warnCount -gt 0) { "WARN" } else { "PASS" }
$bannerColor = switch ($overall) { "PASS" { "#10b981" } "WARN" { "#f59e0b" } default { "#ef4444" } }
$bannerText = switch ($overall) {
    "PASS" { "🟢 배포 정상 (LIVE OK) — 모든 자동 QA 통과!" }
    "WARN" { "🟡 주의 필요 (WARN) — 일부 성능/헤더 항목을 확인하세요." }
    default { "🔴 장애 감지 (FAIL) — ROLLBACK_PREVIOUS.bat 실행 또는 Cloudflare 롤백 권장!" }
}
$actionText = switch ($overall) {
    "PASS" { "조치 불필요! 지금 바로 사이트를 안심하고 운영하셔도 됩니다. (인증 수정 시 30초 수동 로그인만 확인)" }
    "WARN" { "치명적 장애는 없으나 노란색 항목을 추후 점검해 주세요." }
    default { "빨간색 실패 항목을 확인하시고, 필요 시 폴더의 ROLLBACK_PREVIOUS.bat을 더블클릭하여 직전 정상 버전으로 복구하세요." }
}

$nowStr = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
$rowsHtml = ($checks | ForEach-Object {
    $badge = switch ($_.Status) {
        "PASS" { '<span style="background:#064e3b;color:#34d399;padding:2px 8px;border-radius:99px;font-weight:700;font-size:12px;">PASS</span>' }
        "WARN" { '<span style="background:#78350f;color:#fbbf24;padding:2px 8px;border-radius:99px;font-weight:700;font-size:12px;">WARN</span>' }
        default { '<span style="background:#7f1d1d;color:#f87171;padding:2px 8px;border-radius:99px;font-weight:700;font-size:12px;">FAIL</span>' }
    }
    "<tr><td style='padding:10px;border-bottom:1px solid #1e293b;font-family:monospace;color:#94a3b8;'>$($_.Id)</td><td style='padding:10px;border-bottom:1px solid #1e293b;font-weight:600;'>$($_.Title)</td><td style='padding:10px;border-bottom:1px solid #1e293b;'>$badge</td><td style='padding:10px;border-bottom:1px solid #1e293b;color:#cbd5e1;font-size:13px;'>$($_.Detail)</td></tr>"
}) -join "`n"

$reportHtml = @"
<!DOCTYPE html>
<html lang="ko"><head><meta charset="UTF-8"><title>GunplaSet Live QA 리포트</title></head>
<body style="background:#020617;color:#f8fafc;font-family:'Malgun Gothic',sans-serif;margin:0;padding:28px;">
  <div style="max-width:960px;margin:0 auto;">
    <div style="background:#0f172a;border:2px solid $bannerColor;border-radius:20px;padding:24px;margin-bottom:20px;">
      <div style="font-size:24px;font-weight:800;color:$bannerColor;">$bannerText</div>
      <div style="margin-top:8px;color:#cbd5e1;font-size:14px;">$actionText</div>
      <div style="margin-top:12px;font-size:12px;color:#94a3b8;font-family:monospace;">점검 시각: $nowStr | 대상: $BaseUrl | BUILD_ID: $liveBuildId | PASS: $passCount / WARN: $warnCount / FAIL: $failCount</div>
    </div>
    <table style="width:100%;border-collapse:collapse;background:#0f172a;border-radius:16px;overflow:hidden;">
      <thead><tr style="background:#1e293b;text-align:left;font-size:13px;color:#94a3b8;"><th style="padding:12px;">ID</th><th style="padding:12px;">점검 항목</th><th style="padding:12px;">결과</th><th style="padding:12px;">상세 내역</th></tr></thead>
      <tbody>$rowsHtml</tbody>
    </table>
  </div>
</body></html>
"@

$reportPath = Join-Path $rootDir "qa_report_latest.html"
[System.IO.File]::WriteAllText($reportPath, $reportHtml, (New-Object System.Text.UTF8Encoding($false)))

$histPath = Join-Path $scriptDir "qa_history.csv"
if (-not (Test-Path $histPath)) {
    [System.IO.File]::WriteAllText($histPath, "timestamp,buildId,status,wireMB,ttfbMs,failCount,warnCount`r`n", (New-Object System.Text.UTF8Encoding($false)))
}
Add-Content -Path $histPath -Value "$nowStr,$liveBuildId,$overall,$wireMB,$ttfbMs,$failCount,$warnCount" -Encoding UTF8

Write-Output "=================================================================="
Write-Output "$bannerText"
Write-Output "📄 신호등 리포트 저장됨: $reportPath"
Write-Output "=================================================================="

if ($OpenReport) {
    Start-Process $reportPath
}
if ($overall -eq "FAIL") { exit 1 }
exit 0
