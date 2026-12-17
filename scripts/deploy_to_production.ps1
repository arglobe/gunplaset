param(
    [string]$CommitMessage = "",
    [switch]$AutoRollbackOnFail,
    [switch]$AutonomousTier1Only
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Stop"

function Get-GunplaSetGhToken {
    if ($env:GUNPLASET_GH_TOKEN) {
        return $env:GUNPLASET_GH_TOKEN.Trim()
    }
    $dpapiPath = Join-Path $env:LOCALAPPDATA "GunplaSet\gh_token.clixml"
    if (Test-Path $dpapiPath) {
        try {
            $sec = Import-Clixml -Path $dpapiPath
            $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            try {
                $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
            } finally {
                [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
            }
            if ($plain) { return $plain.Trim() }
        } catch {
            Write-Error "DPAPI 토큰 복호화 실패 ($dpapiPath): $_"
            exit 1
        }
    }
    Write-Error "GitHub 토큰을 찾을 수 없습니다. 환경변수 GUNPLASET_GH_TOKEN을 설정하거나 'scripts\set_gh_token.ps1'을 실행해 DPAPI 토큰을 저장해 주세요."
    exit 1
}

$token = Get-GunplaSetGhToken
$owner = "arglobe"
$repo = "gunplaset"
$branch = "main"

$headers = @{
    "Authorization" = "Bearer $token"
    "Accept"        = "application/vnd.github+json"
    "User-Agent"    = "GunplaSetAutoDeployer"
}

# 1. Locate Google Drive GunplaSet folder
$gDrive = Get-ChildItem -Path "G:\" -Directory | Where-Object { Test-Path (Join-Path $_.FullName "GunplaSet\src\build.ps1") } | Select-Object -First 1
if ($null -eq $gDrive) {
    Write-Error "Could not locate GunplaSet on G:\"
    exit 1
}

$buildScript = Join-Path $gDrive.FullName "GunplaSet\src\build.ps1"
$srcHtml = Join-Path $gDrive.FullName "GunplaSet\index.html"
$gRoot = Join-Path $gDrive.FullName "GunplaSet"
$gSrc = Join-Path $gRoot "src"
$localBase = $gRoot
$localHtml = Join-Path $localBase "index.html"

Write-Output "[0/5] Syncing Source Files before Build..."
foreach ($f in @("template_header.html", "template_footer.html", "kit_image_db.js", "kit_price_db.js", "master_kits.json", "lqa_glossary.json", "sw.js")) {
    $pRoot = Join-Path $gRoot $f
    $pSrc  = Join-Path $gSrc $f
    if ($f -ne "sw.js" -and (Test-Path $pRoot) -and (Test-Path $pSrc)) {
        $tRoot = (Get-Item $pRoot).LastWriteTimeUtc
        $tSrc  = (Get-Item $pSrc).LastWriteTimeUtc
        if ($tRoot -gt $tSrc) {
            Copy-Item $pRoot $pSrc -Force
        } elseif ($tSrc -gt $tRoot) {
            Copy-Item $pSrc $pRoot -Force
        }
    }
}
# Keep src\build.ps1 as Single Source of Truth (sync src -> scripts, never overwrite src with older scripts copy)
if (Test-Path $buildScript) {
    Copy-Item $buildScript (Join-Path $localBase "scripts\build.ps1") -Force
}

Write-Output "[1/5] Executing Build Script on Google Drive..."
& powershell -ExecutionPolicy Bypass -File $buildScript
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $srcHtml)) {
    Write-Error "Build failed or did not produce index.html"
    exit 1
}

if ($srcHtml -ne $localHtml) {
    Write-Output "[2/5] Syncing index.html to Local Workspace..."
    Copy-Item $srcHtml $localHtml -Force
}

Write-Output "[2.5/5] Running Pre-Deploy Local Browser QA (Edge CDP)..."
$cdpScript = Join-Path $gRoot "scripts\qa_browser_cdp.ps1"
if (Test-Path $cdpScript) {
    & powershell -ExecutionPolicy Bypass -File $cdpScript -Mode local
    if ($LASTEXITCODE -ne 0) {
        Write-Error "🚨 DEPLOY REJECTED: Pre-Deploy Local Browser QA failed! Fix errors before pushing to production."
        exit 1
    }
}

Write-Output "[3/5] Uploading files to GitHub $owner/$repo ($branch) via Atomic Git Data API..."
$commitMsg = if ($CommitMessage) { $CommitMessage.Trim() } else { "Production: Automated GunplaSet update ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))" }
if ($commitMsg -match '\[skip ci\]') {
    Write-Error "🚨 DEPLOY REJECTED: Commit message contains [skip ci] which cancels Cloudflare Workers Builds!"
    exit 1
}

$refResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/ref/heads/$branch" -Headers $headers -Method GET
$headSha = $refResp.object.sha
$commitResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/commits/$headSha" -Headers $headers -Method GET
$baseTreeSha = $commitResp.tree.sha

$filesToSync = New-Object System.Collections.Generic.List[string]
if ($AutonomousTier1Only) {
    # Strict Least-Privilege Tier-1 Scope: NEVER include infrastructure/code files
    # (worker.js, schema.sql, wrangler.jsonc, .assetsignore, _headers, template_header.html, manifest.json, scripts/*)
    $tier1AllowedFiles = @(
        "index.html",
        "template_footer.html",
        "src/template_footer.html",
        "sw.js"
    )
    foreach ($tf in $tier1AllowedFiles) {
        if (Test-Path (Join-Path $localBase ($tf -replace '/', '\'))) {
            $filesToSync.Add($tf)
        }
    }
    Write-Output "🔒 [AutonomousTier1Only] Sync scope strictly restricted to Tier-1 artifacts: $($filesToSync -join ', ')"
} else {
    $coreFiles = @(
        "index.html",
        "template_header.html",
        "src/template_header.html",
        "template_footer.html",
        "src/template_footer.html",
        "src/build.ps1",
        "master_kits.json",
        "src/master_kits.json",
        "scripts/qa_browser_cdp.ps1",
        "scripts/live_qa_suite.ps1",
        "scripts/deploy_to_production.ps1",
        "kit_image_db.js",
        "src/kit_image_db.js",
        "kit_price_db.js",
        "src/kit_price_db.js",
        "table1_both_jp_kr_all.csv",
        "table2_jp_only_all.csv",
        "manifest.json",
        "images/5305_1.jpg",
        "sw.js",
        "worker.js",
        "schema.sql",
        "wrangler.jsonc",
        ".assetsignore",
        "_headers"
    )
    foreach ($cf in $coreFiles) {
        if (Test-Path (Join-Path $localBase ($cf -replace '/', '\'))) {
            $filesToSync.Add($cf)
        }
    }

    # 100% Deterministic Diff Sync: Compare ALL locally referenced images/ against GitHub main tree
    # (Replaces legacy 7-day LastWriteTime filter to permanently eliminate missing-on-live 404s)
    $assetsIgnoreSet = New-Object System.Collections.Generic.HashSet[string]
    $aiPath = Join-Path $localBase ".assetsignore"
    if (Test-Path $aiPath) {
        Get-Content $aiPath -Encoding UTF8 | ForEach-Object { $t = $_.Trim(); if ($t -and -not $t.StartsWith('#')) { [void]$assetsIgnoreSet.Add($t) } }
    }

    $remoteTreeResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/trees/${baseTreeSha}?recursive=1" -Headers $headers -Method GET
    if ($remoteTreeResp.truncated -eq $true) {
        Write-Error "🚨 DEPLOY REJECTED: GitHub recursive tree response was truncated; cannot guarantee 100% image diff sync!"
        exit 1
    }
    $remoteTreeShaMap = @{}
    foreach ($ti in $remoteTreeResp.tree) {
        if ($ti.type -eq "blob") {
            $remoteTreeShaMap[[string]$ti.path] = [string]$ti.sha
        }
    }

    function Get-GitBlobSha1 {
        param([byte[]]$FileBytes)
        $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes("blob $($FileBytes.Length)`0")
        $combined = New-Object byte[] ($hdrBytes.Length + $FileBytes.Length)
        [System.Buffer]::BlockCopy($hdrBytes, 0, $combined, 0, $hdrBytes.Length)
        [System.Buffer]::BlockCopy($FileBytes, 0, $combined, $hdrBytes.Length, $FileBytes.Length)
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $hashBytes = $sha1.ComputeHash($combined)
            return ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
        } finally {
            $sha1.Dispose()
        }
    }

    $referencedLocalImgs = New-Object System.Collections.Generic.HashSet[string]
    # 1) All local images/ referenced in src/kit_image_db.js
    $imgDbFile = Join-Path $localBase "src\kit_image_db.js"
    if (Test-Path $imgDbFile) {
        $imgDbRaw = [System.IO.File]::ReadAllText($imgDbFile, [System.Text.Encoding]::UTF8)
        $imgDbObj = $imgDbRaw.Substring($imgDbRaw.IndexOf('{')).Trim().TrimEnd(';') | ConvertFrom-Json
        foreach ($prop in $imgDbObj.PSObject.Properties) {
            $e = $prop.Value
            if ($null -eq $e) { continue }
            $candUrls = @($e.product_url, $e.product_cdn_url, $e.boxart_url, $e.boxart_cdn_url)
            if ($e.gallery) {
                foreach ($g in $e.gallery) {
                    if ($g -is [string]) { $candUrls += $g }
                    elseif ($null -ne $g) {
                        if ($g.url) { $candUrls += [string]$g.url }
                        if ($g.cdn_url) { $candUrls += [string]$g.cdn_url }
                    }
                }
            }
            foreach ($cu in $candUrls) {
                $uStr = [string]$cu
                if ($uStr -match '^images/[A-Za-z0-9_.\-/]+$' -and -not $uStr.Contains('..')) {
                    [void]$referencedLocalImgs.Add($uStr)
                }
            }
        }
    }
    # 2) All local images/ referenced in src/template_header.html & src/template_footer.html (UI logos, icons, radar)
    foreach ($tplRel in @("src\template_header.html", "src\template_footer.html")) {
        $tplFull = Join-Path $localBase $tplRel
        if (Test-Path $tplFull) {
            $tplTxt = [System.IO.File]::ReadAllText($tplFull, [System.Text.Encoding]::UTF8)
            foreach ($m in [regex]::Matches($tplTxt, '[\x22\x27](images/[A-Za-z0-9_.\-/]+\.(?:jpg|jpeg|png|webp|svg|ico))[\x22\x27]')) {
                $uStr = $m.Groups[1].Value
                if (-not $uStr.Contains('..')) { [void]$referencedLocalImgs.Add($uStr) }
            }
        }
    }

    $missingImgCount = 0
    $modifiedImgCount = 0
    $unchangedImgCount = 0
    $sortedRefImgs = New-Object System.Collections.Generic.List[string]
    foreach ($ri in $referencedLocalImgs) { $sortedRefImgs.Add($ri) }
    $sortedRefImgs.Sort([System.StringComparer]::Ordinal)

    foreach ($relImg in $sortedRefImgs) {
        if ($assetsIgnoreSet.Contains($relImg)) { continue }
        $fullImgPath = Join-Path $localBase ($relImg -replace '/', '\')
        if (-not (Test-Path $fullImgPath)) {
            Write-Error "🚨 DEPLOY REJECTED: Referenced local image missing on disk: $relImg"
            exit 1
        }
        if (-not $remoteTreeShaMap.ContainsKey($relImg)) {
            $missingImgCount++
            if (-not $filesToSync.Contains($relImg)) { $filesToSync.Add($relImg) }
        } else {
            $localBytes = [System.IO.File]::ReadAllBytes($fullImgPath)
            $localSha = Get-GitBlobSha1 -FileBytes $localBytes
            if ($localSha -ne $remoteTreeShaMap[$relImg]) {
                $modifiedImgCount++
                if (-not $filesToSync.Contains($relImg)) { $filesToSync.Add($relImg) }
            } else {
                $unchangedImgCount++
            }
        }
    }
    Write-Output "📦 [Image Diff Sync] Referenced=$($sortedRefImgs.Count) | MissingOnGitHub=$missingImgCount | Modified=$modifiedImgCount | AlreadySynced=$unchangedImgCount"
}

$treeItems = New-Object System.Collections.Generic.List[object]
$totalUploadCount = $filesToSync.Count
$uploadedIdx = 0
$isBulkUpload = ($totalUploadCount -gt 40)

foreach ($relPath in $filesToSync) {
    $uploadedIdx++
    $fullFile = Join-Path $localBase ($relPath -replace '/', '\')
    $bytes = [System.IO.File]::ReadAllBytes($fullFile)
    $b64 = [System.Convert]::ToBase64String($bytes)
    $blobBody = @{ content = $b64; encoding = "base64" } | ConvertTo-Json -Compress

    $blobResp = $null
    $lastErr = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $blobResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/blobs" -Headers $headers -Method POST -Body $blobBody -ContentType "application/json" -TimeoutSec 60
            if ($blobResp -and $blobResp.sha) { break }
        } catch {
            $lastErr = $_
            if ($attempt -lt 3) {
                $waitSec = [int][Math]::Pow(2, $attempt - 1)
                Write-Output "  ⏳ Blob retry ($attempt/3) for $relPath in ${waitSec}s..."
                Start-Sleep -Seconds $waitSec
            }
        }
    }
    if (-not $blobResp -or -not $blobResp.sha) {
        Write-Error "🚨 DEPLOY REJECTED (Fail-Fast): Failed to upload Git blob for $relPath after 3 attempts: $lastErr"
        exit 1
    }
    if (-not $isBulkUpload -or -not $relPath.StartsWith("images/") -or ($uploadedIdx % 50 -eq 0) -or ($uploadedIdx -eq $totalUploadCount)) {
        Write-Output "  [$uploadedIdx/$totalUploadCount] Created blob for $relPath ($($bytes.Length) bytes) -> $($blobResp.sha.Substring(0,7))"
    }
    $treeItems.Add(@{
        path = $relPath
        mode = "100644"
        type = "blob"
        sha  = $blobResp.sha
    })
}

# Chain POST /git/trees in chunks of 80 entries to avoid GitHub API Server Error on large bulk commits
$treeBatchSize = 80
$currentTreeSha = $baseTreeSha
$treeResp = $null
$totalTreeItems = $treeItems.Count
$totalBatches = [int][Math]::Ceiling($totalTreeItems / [double]$treeBatchSize)

for ($bIdx = 0; $bIdx -lt $totalBatches; $bIdx++) {
    $startIdx = $bIdx * $treeBatchSize
    $count = [Math]::Min($treeBatchSize, $totalTreeItems - $startIdx)
    $batchSlice = $treeItems.GetRange($startIdx, $count)
    $treeBodyObj = @{
        base_tree = $currentTreeSha
        tree      = @($batchSlice)
    }
    $treeJson = $treeBodyObj | ConvertTo-Json -Depth 5 -Compress

    $batchResp = $null
    $treeErr = $null
    for ($tAtt = 1; $tAtt -le 3; $tAtt++) {
        try {
            $batchResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/trees" -Headers $headers -Method POST -Body $treeJson -ContentType "application/json" -TimeoutSec 90
            if ($batchResp -and $batchResp.sha) { break }
        } catch {
            $treeErr = $_
            if ($tAtt -lt 3) {
                $wSec = [int][Math]::Pow(2, $tAtt)
                Write-Output "  ⏳ Tree batch ($($bIdx + 1)/$totalBatches) retry $tAtt/3 in ${wSec}s..."
                Start-Sleep -Seconds $wSec
            }
        }
    }
    if (-not $batchResp -or -not $batchResp.sha) {
        Write-Error "🚨 DEPLOY REJECTED (Fail-Fast): Git tree batch ($($bIdx + 1)/$totalBatches) failed after 3 attempts: $treeErr"
        exit 1
    }
    $currentTreeSha = [string]$batchResp.sha
    $treeResp = $batchResp
    if ($totalBatches -gt 1) {
        Write-Output "  🌳 Tree batch $($bIdx + 1)/$totalBatches ($count entries) -> $($currentTreeSha.Substring(0,7))"
    }
}

$commitBodyObj = @{
    message = $commitMsg
    tree    = $treeResp.sha
    parents = @($headSha)
}
$commitJson = [System.Text.Encoding]::UTF8.GetBytes(($commitBodyObj | ConvertTo-Json -Compress))
$newCommitResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/commits" -Headers $headers -Method POST -Body $commitJson -ContentType "application/json; charset=utf-8"

$refUpdateBody = @{ sha = $newCommitResp.sha; force = $false } | ConvertTo-Json -Compress
$refUpdateResp = Invoke-RestMethod -Uri "https://api.github.com/repos/$owner/$repo/git/refs/heads/$branch" -Headers $headers -Method PATCH -Body $refUpdateBody -ContentType "application/json"
Write-Output "✅ Atomic Commit Pushed -> $($refUpdateResp.object.sha)"

function Invoke-AutoRollbackAndLock {
    param([string]$FailReason)
    $lockPath = Join-Path $gRoot "scripts\.auto_deploy_paused.lock"
    $lockObj = @{
        pausedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss K")
        reason   = $FailReason
        failedSha = $newCommitResp.sha
    } | ConvertTo-Json
    [System.IO.File]::WriteAllText($lockPath, $lockObj, (New-Object System.Text.UTF8Encoding($false)))
    Write-Output "🔒 Created auto-deploy pause lock: $lockPath"

    $rbScript = Join-Path $gRoot "scripts\rollback_production.ps1"
    if (Test-Path $rbScript) {
        Write-Output "⏪ Triggering Automatic Non-Interactive Rollback..."
        & powershell -ExecutionPolicy Bypass -File $rbScript -NonInteractive -Reason $FailReason
    }
}

Write-Output "[4/5] Verifying Cloudflare Edge Live Propagation (Waiting for exact BUILD_ID)..."
$expectedBuildId = ""
$idFile = Join-Path $gRoot "scripts\.latest_build_id.txt"
if (Test-Path $idFile) { $expectedBuildId = (Get-Content $idFile -Raw -Encoding UTF8).Trim() }

$maxRetries = 30
$deployed = $false
for ($i = 1; $i -le $maxRetries; $i++) {
    Start-Sleep -Seconds 6
    try {
        $cacheBuster = [System.Guid]::NewGuid().ToString().Substring(0, 8)
        $verify = Invoke-WebRequest -Uri "https://gunplaset.arglobe.workers.dev/?v=$cacheBuster" -UseBasicParsing -TimeoutSec 15
        $rawHtml = [System.Text.Encoding]::UTF8.GetString($verify.RawContentStream.ToArray())
        $hasBuildId = (-not $expectedBuildId) -or $rawHtml.Contains($expectedBuildId)

        if ($verify.StatusCode -eq 200 -and $verify.RawContentLength -gt 3500000 -and $hasBuildId) {
            Write-Output "✅ Cloudflare Edge Propagated! (HTTP 200, $($verify.RawContentLength) bytes, BUILD_ID=$expectedBuildId)"
            $deployed = $true
            break
        } else {
            Write-Output "⏳ Waiting for edge propagation... (Attempt $i/$maxRetries, HTML: $($verify.RawContentLength) bytes, BuildIdMatch=$hasBuildId)"
        }
    } catch {
        Write-Output "⏳ Waiting for edge response... (Attempt $i/$maxRetries)"
    }
}

if (-not $deployed) {
    $msg = "Cloudflare Edge did not propagate BUILD_ID=$expectedBuildId within timeout"
    Write-Output "🚨 DEPLOY FAILED: $msg!"
    if ($AutoRollbackOnFail) {
        Invoke-AutoRollbackAndLock -FailReason $msg
    }
    exit 1
}

Write-Output "[5/5] Executing Automated Post-Deploy Live QA Suite..."
Start-Sleep -Seconds 5
$qaSuite = Join-Path $gRoot "scripts\live_qa_suite.ps1"
if (Test-Path $qaSuite) {
    & powershell -ExecutionPolicy Bypass -File $qaSuite -ExpectedBuildId $expectedBuildId
    if ($LASTEXITCODE -eq 0) {
        $lastGoodObj = @{
            sha       = $newCommitResp.sha
            treeSha   = $treeResp.sha
            buildId   = $expectedBuildId
            timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        } | ConvertTo-Json
        [System.IO.File]::WriteAllText((Join-Path $gRoot "scripts\.last_good_deploy.json"), $lastGoodObj, (New-Object System.Text.UTF8Encoding($false)))
        Write-Output "🟢 Saved Last-Known-Good Deploy Checkpoint ($expectedBuildId)"
    } else {
        $msg = "Post-Deploy Live QA Suite failed for BUILD_ID=$expectedBuildId"
        Write-Output "🔴 $msg! Check qa_report_latest.html!"
        if ($AutoRollbackOnFail) {
            Invoke-AutoRollbackAndLock -FailReason $msg
        }
        exit 1
    }
}
