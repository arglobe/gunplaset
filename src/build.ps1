$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$rootDir = Split-Path -Parent $scriptDir

if (Test-Path (Join-Path $rootDir "src\template_header.html")) {
    $srcSub = Join-Path $rootDir "src"
    foreach ($syncFile in @("template_header.html", "template_footer.html", "kit_image_db.js", "kit_price_db.js", "master_kits.json", "lqa_glossary.json")) {
        $pRoot = Join-Path $rootDir $syncFile
        $pSrc  = Join-Path $srcSub $syncFile
        if ((Test-Path $pRoot) -and (Test-Path $pSrc)) {
            $tRoot = (Get-Item $pRoot).LastWriteTimeUtc
            $tSrc  = (Get-Item $pSrc).LastWriteTimeUtc
            if ($tRoot -gt $tSrc) {
                Copy-Item $pRoot $pSrc -Force
            } elseif ($tSrc -gt $tRoot) {
                Copy-Item $pSrc $pRoot -Force
            }
        }
    }
    $srcDir = $srcSub
} elseif (Test-Path (Join-Path $rootDir "template_header.html")) {
    $srcDir = $rootDir
} else {
    $srcDir = $scriptDir
}

$headerPath = Join-Path $srcDir "template_header.html"
$footerPath = Join-Path $srcDir "template_footer.html"
$imgDbPath = Join-Path $srcDir "kit_image_db.js"
$priceDbPath = Join-Path $srcDir "kit_price_db.js"
$masterKitsPath = Join-Path $srcDir "master_kits.json"
$lqaPath = Join-Path $srcDir "lqa_glossary.json"
$outPath = Join-Path $rootDir "index.html"

if (Test-Path (Join-Path $rootDir "table1_both_jp_kr_all.csv")) {
    $table1Path = Join-Path $rootDir "table1_both_jp_kr_all.csv"
    $table2Path = Join-Path $rootDir "table2_jp_only_all.csv"
} else {
    $table1Path = "G:\내 드라이브\GunplaSet\table1_both_jp_kr_all.csv"
    $table2Path = "G:\내 드라이브\GunplaSet\table2_jp_only_all.csv"
}

# ==============================================================================
# 🛡️ ARCHITECTURAL INTEGRITY GATE: MASTER AUDIT PRICE VERIFICATION
# ==============================================================================
Write-Output "🔍 Verifying kits price integrity against Master Audit Tables..."

$table1 = Import-Csv $table1Path -Encoding UTF8
$table2 = Import-Csv $table2Path -Encoding UTF8
$masterAuditMap = @{}

foreach ($row in $table1) {
    if ($row.OfficialJPY) {
        $masterAuditMap[$row.ID] = [int]$row.OfficialJPY
    }
}
foreach ($row in $table2) {
    if ($row.OfficialJPY) {
        $masterAuditMap[$row.ID] = [int]$row.OfficialJPY
    }
}

$priceContent = [System.IO.File]::ReadAllText($priceDbPath, [System.Text.Encoding]::UTF8)
$prefix = "window.KIT_PRICE_DB = "
if (-not $priceContent.TrimStart().StartsWith($prefix)) {
    Write-Error "🚨 BUILD REJECTED: kit_price_db.js must start with 'window.KIT_PRICE_DB = '!"
    exit 1
}
if ($priceContent -match '(?i)<script|</script|javascript:|onerror\s*=|onload\s*=|data:') {
    Write-Error "🚨 BUILD REJECTED: Prohibited script/URI/event-handler pattern detected in kit_price_db.js!"
    exit 1
}
$rawPriceJson = $priceContent.TrimStart().Substring($prefix.Length).TrimEnd("`r`n; ")
$livePriceObj = $rawPriceJson | ConvertFrom-Json

$mismatchCount = 0
$mismatchList = @()

foreach ($kitId in $masterAuditMap.Keys) {
    $expectedPrice = $masterAuditMap[$kitId]
    $livePrice = $livePriceObj.$kitId
    
    if ($null -ne $livePrice -and $livePrice -ne $expectedPrice) {
        $mismatchCount++
        $mismatchList += [PSCustomObject]@{
            Id = $kitId
            LivePrice = $livePrice
            MasterPrice = $expectedPrice
        }
    }
}

if ($mismatchCount -gt 0) {
    Write-Error "🚨 BUILD REJECTED: $mismatchCount price discrepancies detected against Master Audit Table!"
    $mismatchList | Format-Table -AutoSize | Out-String | Write-Host
    exit 1
}

Write-Output "✅ 100% Price Integrity Passed: All kits perfectly match Master Audit Tables (0 discrepancies)."

# ==============================================================================
# BUILD PACKAGING
# ==============================================================================
$headerContent = [System.IO.File]::ReadAllText($headerPath, [System.Text.Encoding]::UTF8)
$footerContent = [System.IO.File]::ReadAllText($footerPath, [System.Text.Encoding]::UTF8)
$imgDbContent = [System.IO.File]::ReadAllText($imgDbPath, [System.Text.Encoding]::UTF8)
$priceDbContent = [System.IO.File]::ReadAllText($priceDbPath, [System.Text.Encoding]::UTF8)
$masterKitsJson = [System.IO.File]::ReadAllText($masterKitsPath, [System.Text.Encoding]::UTF8)

# 🛡️ JSON & Structure Integrity Gate
try {
    $kitsObj = $masterKitsJson | ConvertFrom-Json
    if ($kitsObj.Count -lt 2716) {
        Write-Error "🚨 BUILD REJECTED: master_kits.json kit count ($($kitsObj.Count)) is below 2,716!"
        exit 1
    }
    Write-Output "✅ Master Catalog JSON Parsed Cleanly: $($kitsObj.Count) kits confirmed."
} catch {
    Write-Error "🚨 BUILD REJECTED: master_kits.json is not valid JSON! Error: $_"
    exit 1
}

# 🛡️ Master Audit Price Verification (1:1 Cross-Gate: kit_price_db.js <-> master_kits.json yenTaxIn)
$mkYenMap = @{}
$priceDbCrossViolations = @()
foreach ($k in $kitsObj) {
    $kId = [string]$k.id
    if (-not ($k.yenTaxIn -is [int] -or $k.yenTaxIn -is [long])) {
        $priceDbCrossViolations += "#${kId}: master_kits.json yenTaxIn is not a strict integer ($($k.yenTaxIn))"
        continue
    }
    $mYenVal = [int64]$k.yenTaxIn
    if ($mYenVal -lt 0) {
        $priceDbCrossViolations += "#${kId}: master_kits.json has negative yenTaxIn ($mYenVal)"
        continue
    }
    $mkYenMap[$kId] = $mYenVal
}
$livePriceProps = @($livePriceObj.PSObject.Properties)
foreach ($pProp in $livePriceProps) {
    $priceKitId = [string]$pProp.Name
    if (-not ($priceKitId -match '^\d+$')) {
        $priceDbCrossViolations += "'${priceKitId}': non-numeric key in kit_price_db.js"
        continue
    }
    if (-not ($pProp.Value -is [int] -or $pProp.Value -is [long])) {
        $priceDbCrossViolations += "#${priceKitId}: kit_price_db.js value is not a strict integer ($($pProp.Value))"
        continue
    }
    $pVal = [int64]$pProp.Value
    if ($pVal -lt 0) {
        $priceDbCrossViolations += "#${priceKitId}: negative price ($pVal) prohibited in kit_price_db.js"
        continue
    }
    if (-not $mkYenMap.ContainsKey($priceKitId)) {
        $priceDbCrossViolations += "#${priceKitId}: orphan key in kit_price_db.js (not in master_kits.json)"
    } else {
        $mYen = $mkYenMap[$priceKitId]
        if ($pVal -ne $mYen) {
            $priceDbCrossViolations += "#${priceKitId}: kit_price_db.js ($pVal) != master_kits.json yenTaxIn ($mYen)"
        } elseif ($mYen -eq 0 -and $priceKitId -ne '1101') {
            $priceDbCrossViolations += "#${priceKitId}: unverified zero-yen kit must not exist in kit_price_db.js (db=$pVal, master=$mYen)"
        }
    }
}
foreach ($k in $kitsObj) {
    $kId = [string]$k.id
    if (-not $mkYenMap.ContainsKey($kId)) { continue }
    $mYen = $mkYenMap[$kId]
    if ($mYen -gt 0 -and $null -eq $livePriceObj.PSObject.Properties[$kId]) {
        $priceDbCrossViolations += "#${kId}: master_kits.json yenTaxIn=$mYen (>0) missing in kit_price_db.js"
    }
}
if ($priceDbCrossViolations.Count -gt 0) {
    $previewPrice = ($priceDbCrossViolations | Select-Object -First 20) -join "`n"
    Write-Error "🚨 BUILD REJECTED: $($priceDbCrossViolations.Count) kit_price_db.js <-> master_kits.json (yenTaxIn) cross-mismatch(es) detected!`n$previewPrice"
    exit 1
}
Write-Output "✅ 100% Price DB <-> Master Catalog (yenTaxIn) 1:1 Cross-Gate Passed: $($livePriceProps.Count) keys verified against $($kitsObj.Count) kits (0 mismatches, 0 missing, 0 type/sign/unverified violations)."

# 🛡️ Permanent Price Anomaly & Unverified KRW Zero-Tolerance Gate
$krwAnomalyViolations = @()
foreach ($k in $kitsObj) {
    $kId = [string]$k.id
    $isVer = [bool]$k.isVerifiedKrw
    $krwVal = if ($null -ne $k.krw) { [int64]$k.krw } else { 0 }
    $yenVal = if ($null -ne $k.yenTaxIn) { [int64]$k.yenTaxIn } else { 0 }
    if ((-not $isVer) -and ($krwVal -gt 0)) {
        $krwAnomalyViolations += "#${kId}: isVerifiedKrw=false but krw=$krwVal (>0 prohibited)"
    } elseif ($isVer -and ($krwVal -le 0)) {
        $krwAnomalyViolations += "#${kId}: isVerifiedKrw=true but krw=$krwVal (<=0 prohibited)"
    } elseif ($isVer -and ($krwVal -gt 0) -and ($yenVal -gt 0)) {
        $ratio = [double]$krwVal / [double]$yenVal
        if ($ratio -lt 8.0 -or $ratio -gt 15.0) {
            $krwAnomalyViolations += "#${kId}: KRW/JPY ratio out of [8.0, 15.0] bounds (krw=$krwVal, yen=$yenVal, ratio=$([Math]::Round($ratio, 2)))"
        }
    }
    if ($kId -ne '1101' -and $yenVal -le 0) {
        $krwAnomalyViolations += "#${kId}: non-promo kit has yenTaxIn=$yenVal (<=0 prohibited; only #1101 promo kit allowed)"
    }
}
if ($krwAnomalyViolations.Count -gt 0) {
    $previewAnom = ($krwAnomalyViolations | Select-Object -First 20) -join "`n"
    Write-Error "🚨 BUILD REJECTED (Price Anomaly Gate): $($krwAnomalyViolations.Count) KRW/JPY anomaly violation(s) detected!`n$previewAnom"
    exit 1
}
Write-Output "✅ 100% Permanent Price Anomaly Gate Passed: $($kitsObj.Count) kits verified (0 unverified krw>0, 0 verified krw<=0, 0 KRW/JPY ratio outliers outside [8.0, 15.0], 0 non-promo yenTaxIn<=0)."

# ==============================================================================
# 🛡️ MASTER CATALOG 3-LANGUAGE AIR-GAP & LOCALIZATION GATE
# ==============================================================================
Write-Output "🔍 Verifying 3-Language Air-Gap isolation across $($kitsObj.Count) master kits..."

$jpRegex = "[\u3040-\u309F\u30A0-\u30FF]"
$krRegex = "[\uAC00-\uD7AF]"

$krwLocalizationViolations = @()
$jpyLocalizationViolations = @()
$usdLocalizationViolations = @()

foreach ($k in $kitsObj) {
    # 1. KRW mode simulation:
    $krwName = if ($k.nameKo) { $k.nameKo } else { $k.name }
    if ($krwName -match $jpRegex) {
        $krwLocalizationViolations += "Kit $($k.id) violates KRW Air-Gap: '$krwName'"
    }

    # 2. JPY mode simulation:
    $jpyName = if ($k.nameJp) { $k.nameJp } else { $k.name }
    if ($jpyName -match $krRegex) {
        $jpyLocalizationViolations += "Kit $($k.id) violates JPY Air-Gap: '$jpyName'"
    }

    # 3. USD mode simulation:
    $usdName = if ($k.nameEn) { $k.nameEn } else { $k.name }
    if ($usdName -match $jpRegex) {
        $usdLocalizationViolations += "Kit $($k.id) violates USD Air-Gap: '$usdName'"
    }
}

if ($krwLocalizationViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: $($krwLocalizationViolations.Count) kits contain Japanese Kana in KRW view!`n" + ($krwLocalizationViolations -join "`n")
    exit 1
}

if ($jpyLocalizationViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: $($jpyLocalizationViolations.Count) kits contain Korean Hangul in JPY view!`n" + ($jpyLocalizationViolations -join "`n")
    exit 1
}

if ($usdLocalizationViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: $($usdLocalizationViolations.Count) kits contain Japanese Kana in USD view!`n" + ($usdLocalizationViolations -join "`n")
    exit 1
}

Write-Output "✅ 100% Master Catalog Air-Gap Passed: All $($kitsObj.Count) kits strictly adhere to 3-Language isolation (0 language leaks)."

# ==============================================================================
# 🛡️ GATE 11: KOREAN NAME (nameKo) CONTAMINATION & ZERO-HANGUL GUARD
# ==============================================================================
Write-Output "🔍 Verifying Korean product names (nameKo) for translation/character contamination & zero-Hangul guard..."
$nameKoContaminations = @()
$nameKoZeroHangul = @()
$nameKoMistranslations = @()
$nameKoBadPattern = '1/1더블오|BASS\s*한정|[\u4E00-\u9FFF]|[\u3040-\u30FF]'
$nameKoMistransPattern = '장군\s*PURPOSE|장군\s*REVIL|(?<![가-힣A-Za-z0-9])갼(?![가-힣A-Za-z0-9])'
$nameEnTypoPattern = '(?i)\bBASS\s+LIMITED\b|\bAMAGING\b'
$nameEnTypos = @()
$nfcViolations = @()
$brandPrefixViolations = @()
$nfcCheckFields = @('brand', 'series', 'nameKo', 'nameEn', 'nameJp', 'name')
foreach ($k in $kitsObj) {
    $nk = [string]$k.nameKo
    $ne = [string]$k.nameEn
    $nm = [string]$k.name
    if ([string]::IsNullOrWhiteSpace($nk) -or -not ($nk -match '[\uAC00-\uD7AF]')) {
        $nameKoZeroHangul += "Kit #$($k.id): '$nk'"
    }
    if ($nk -match $nameKoBadPattern) {
        $nameKoContaminations += "Kit #$($k.id): '$nk'"
    }
    if ($nk -match $nameKoMistransPattern) {
        $nameKoMistranslations += "Kit #$($k.id): '$nk'"
    }
    if ($ne -match $nameEnTypoPattern -or $nm -match $nameEnTypoPattern) {
        $nameEnTypos += "Kit #$($k.id): '$ne'"
    }
    foreach ($nf in $nfcCheckFields) {
        $fv = [string]$k.$nf
        if ($fv -and -not $fv.IsNormalized([System.Text.NormalizationForm]::FormC)) {
            $nfcViolations += "Kit #$($k.id).$nf"
        }
    }
    $neTrim = $ne.Trim()
    $brTrim = ([string]$k.brand).Trim()
    $brUp = $brTrim.ToUpperInvariant()
    if ($neTrim -match '^RG\s') {
        if ($brUp -ne 'RG') { $brandPrefixViolations += "Kit #$($k.id): RG prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '^MG\s') {
        if ($brUp -notin @('MG','MGEX','MGSD')) { $brandPrefixViolations += "Kit #$($k.id): MG prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '^PG\s') {
        if ($brUp -ne 'PG') { $brandPrefixViolations += "Kit #$($k.id): PG prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '^RE/100\s') {
        if ($brUp -ne 'RE/100') { $brandPrefixViolations += "Kit #$($k.id): RE/100 prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '(?i)^ENTRY\s+GRADE\s') {
        if ($brUp -notin @('ENTRY GRADE','EG')) { $brandPrefixViolations += "Kit #$($k.id): ENTRY GRADE prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '(?i)^FULL\s*MECHANICS\s') {
        if ($brUp -notin @('FULL MECHANICS','FM')) { $brandPrefixViolations += "Kit #$($k.id): FULL MECHANICS prefix vs brand='$brTrim'" }
    } elseif ($neTrim -match '(?i)^MEGA\s+SIZE\s') {
        if (-not ($brUp.Contains('MEGA') -or $brTrim.Contains('メガサイズ'))) {
            $brandPrefixViolations += "Kit #$($k.id): MEGA SIZE prefix vs brand='$brTrim'"
        }
    }
}
if ($nameKoZeroHangul.Count -gt 0 -or $nameKoContaminations.Count -gt 0 -or $nameKoMistranslations.Count -gt 0 -or $nameEnTypos.Count -gt 0) {
    $g11Msg = "🚨 BUILD REJECTED (Gate 11): zeroHangul=$($nameKoZeroHangul.Count), contaminations=$($nameKoContaminations.Count), mistranslations=$($nameKoMistranslations.Count), nameEnTypos=$($nameEnTypos.Count)!"
    if ($nameKoZeroHangul.Count -gt 0) { $g11Msg += "`n[Zero-Hangul]: " + (($nameKoZeroHangul | Select-Object -First 15) -join ", ") }
    if ($nameKoContaminations.Count -gt 0) { $g11Msg += "`n[Contamination]: " + (($nameKoContaminations | Select-Object -First 15) -join ", ") }
    if ($nameKoMistranslations.Count -gt 0) { $g11Msg += "`n[Mistranslation]: " + (($nameKoMistranslations | Select-Object -First 15) -join ", ") }
    if ($nameEnTypos.Count -gt 0) { $g11Msg += "`n[NameEnTypo]: " + (($nameEnTypos | Select-Object -First 15) -join ", ") }
    Write-Error $g11Msg
    exit 1
}
if ($nfcViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (NFC Unicode Gate): $($nfcViolations.Count) non-NFC (NFD) string field(s) detected: $(($nfcViolations | Select-Object -First 20) -join ', ')"
    exit 1
}
if ($brandPrefixViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (Brand-Prefix Cross Gate): $($brandPrefixViolations.Count) brand/grade mismatch(es) detected: $(($brandPrefixViolations | Select-Object -First 20) -join '; ')"
    exit 1
}
Write-Output "✅ 100% Gate 11 (nameKo/nameEn LQA, NFC Unicode & Brand-Prefix Gate) Passed: $($kitsObj.Count) kits verified (0 zero-Hangul, 0 contaminations, 0 mistranslations, 0 nameEn typos, 0 NFD, 0 brand-prefix mismatches)."

# ==============================================================================
# 🛡️ AUTOMATED KIT COUNT & METADATA AUTO-SYNC GATE
# ==============================================================================
$kitCountFormatted = $kitsObj.Count.ToString("N0")
$headerClean = $headerContent.TrimEnd() -replace '\b\d{1,3}(,\d{3})*종 건프라', "$kitCountFormatted`종 건프라"
$headerClean = $headerClean -replace '\b\d{1,3}(,\d{3})*종 마스터', "$kitCountFormatted`종 마스터"
$footerClean = $footerContent -replace '\b\d{1,3}(,\d{3})*종 이상의 반다이 정품 건프라', "$kitCountFormatted`종 이상의 반다이 정품 건프라"
$footerClean = $footerClean -replace '\b\d{1,3}(,\d{3})*종 전 테마 반다이남코코리아', "$kitCountFormatted`종 전 테마 반다이남코코리아"

if ($masterKitsJson -match '(?i)</script|<script|[\x00-\x08\x0B\x0C\x0E-\x1F]') {
    Write-Error "🚨 BUILD REJECTED (Security Inline Guard): Prohibited script tag or control char detected inside master_kits.json!"
    exit 1
}

$fullHtml = $headerClean + "`n<script>`n" + $imgDbContent + "`n" + $priceDbContent + "`nwindow.GUNPLA_MASTER_DATA = " + $masterKitsJson + ";`n" + $footerClean

if ($fullHtml -match '2,716종') {
    Write-Error "🚨 BUILD REJECTED: Stale 2,716 count detected in generated HTML!"
    exit 1
}
Write-Output "✅ 100% Kit Count Auto-Sync Gate: All catalog descriptions dynamically synchronized to $kitCountFormatted kits."

# 🛡️ RADAR STRICT PROVENANCE & ZERO-FAKE DATA GATE
$masterIdSet = New-Object System.Collections.Generic.HashSet[string]
$masterKitMap = @{}
foreach ($k in $kitsObj) {
    [void]$masterIdSet.Add([string]$k.id)
    $masterKitMap[[string]$k.id] = $k
}

$radarPrefix = "window.GUNPLA_RELEASE_RADAR_DATA = "
$rIdx = $fullHtml.IndexOf($radarPrefix)
if ($rIdx -lt 0) {
    Write-Error "🚨 BUILD REJECTED: window.GUNPLA_RELEASE_RADAR_DATA block not found (Fail-Closed)!"
    exit 1
}
$jStart = $rIdx + $radarPrefix.Length
$oCount = 0
$jEnd = -1
for ($i = $jStart; $i -lt $fullHtml.Length; $i++) {
    if ($fullHtml[$i] -eq '{') { $oCount++ }
    elseif ($fullHtml[$i] -eq '}') {
        $oCount--
        if ($oCount -eq 0) { $jEnd = $i; break }
    }
}
if ($jEnd -le $jStart) {
    Write-Error "🚨 BUILD REJECTED: window.GUNPLA_RELEASE_RADAR_DATA JSON block is malformed/unterminated (Fail-Closed)!"
    exit 1
}

$radarRawJson = $fullHtml.Substring($jStart, $jEnd - $jStart + 1)
if ($radarRawJson -match '(?i)<script|javascript:|onerror\s*=|onload\s*=') {
    Write-Error "🚨 BUILD REJECTED: XSS pattern detected inside GUNPLA_RELEASE_RADAR_DATA!"
    exit 1
}

$radarObj = ConvertFrom-Json $radarRawJson
$missingRadarIds = @()
$unverifiedProvenance = @()
$airGapViolations = @()
$priceCrossViolations = @()
$whitelistedDomains = @("bandai-hobby.net", "bnkrmall.co.kr", "p-bandai.jp", "gundam-base.net", "gundam-side-f.net", "p-bandai.com", "bandai.com")
$totalItemsCount = 0

foreach ($lang in @('KRW', 'JPY', 'USD')) {
    $months = $radarObj.$lang.PSObject.Properties
    foreach ($m in $months) {
        foreach ($item in $m.Value.items) {
            $totalItemsCount++
            $kIdStr = [string]$item.id
            # 1. Master ID Existence Check
            if (-not $masterIdSet.Contains($kIdStr)) {
                $missingRadarIds += "$lang - $($m.Name): ID $kIdStr ($($item.name))"
            } else {
                # 1-B. Radar <-> Master Catalog Price Cross-Consistency Check
                $mkRef = $masterKitMap[$kIdStr]
                if ($mkRef.yenTaxIn -and $item.jpy -ne $mkRef.yenTaxIn) {
                    $priceCrossViolations += "$lang - $($m.Name) #$kIdStr ($($item.name)): Radar jpy=$($item.jpy) != Master yenTaxIn=$($mkRef.yenTaxIn)"
                }
                if ($mkRef.isVerifiedKrw -and $mkRef.krw -and $item.krw -ne $mkRef.krw) {
                    $priceCrossViolations += "$lang - $($m.Name) #$kIdStr ($($item.name)): Radar krw=$($item.krw) != Master krw=$($mkRef.krw)"
                }
                if ((-not $mkRef.isVerifiedKrw) -and $item.krw -and [int]$item.krw -gt 0) {
                    $priceCrossViolations += "$lang - $($m.Name) #$kIdStr ($($item.name)): Master isVerifiedKrw=false but Radar still has stale krw=$($item.krw) (must be null)"
                }
            }
            # 2. Strict Provenance Mandate: Strict URI parsing (HTTPS + exact host or subdomain match)
            if (-not $item.officialSourceUrl) {
                $unverifiedProvenance += "$lang - $($m.Name): '$($item.name)' missing officialSourceUrl (Zero-Fake Policy Violation)"
            } else {
                $parsedUri = $null
                $isOfficial = $false
                if ([Uri]::TryCreate([string]$item.officialSourceUrl, [UriKind]::Absolute, [ref]$parsedUri)) {
                    if ($parsedUri.Scheme -eq 'https') {
                        $hostLower = $parsedUri.Host.ToLowerInvariant()
                        foreach ($dom in $whitelistedDomains) {
                            if ($hostLower -eq $dom -or $hostLower.EndsWith("." + $dom)) {
                                $isOfficial = $true
                                break
                            }
                        }
                    }
                }
                if (-not $isOfficial) {
                    $unverifiedProvenance += "$lang - $($m.Name): '$($item.name)' invalid/non-whitelisted HTTPS source '$($item.officialSourceUrl)'"
                }
            }
            if (-not $item.verifiedAt) {
                $unverifiedProvenance += "$lang - $($m.Name): '$($item.name)' missing verifiedAt timestamp"
            }
            # 3. Air-Gap Language Gate
            if ($lang -eq 'KRW' -and $item.name -match '[\u3040-\u309F\u30A0-\u30FF]') {
                $airGapViolations += "KRW item contains Japanese kana: '$($item.name)'"
            }
            if ($lang -eq 'JPY' -and $item.name -match '[\uAC00-\uD7AF]') {
                $airGapViolations += "JPY item contains Korean hangul: '$($item.name)'"
            }
            if ($lang -eq 'USD' -and ($item.name -match '[\u3040-\u309F\u30A0-\u30FF]' -or $item.name -match '[\uAC00-\uD7AF]')) {
                $airGapViolations += "USD item contains Japanese or Korean characters: '$($item.name)'"
            }
        }
    }
}
if ($missingRadarIds.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Radar contains IDs not present in master_kits.json! Discrepancies: $($missingRadarIds -join ', ')"
    exit 1
}
if ($priceCrossViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Radar <-> Master Catalog price mismatch detected!`n$($priceCrossViolations -join "`n")"
    exit 1
}
if ($unverifiedProvenance.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Unverified/Mockup items detected without official provenance! Violations:`n$($unverifiedProvenance -join "`n")"
    exit 1
}
if ($airGapViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Air-Gap language isolation violated in Radar! Discrepancies: $($airGapViolations -join ', ')"
    exit 1
}

# 4. Baseline Regression Gate (prevent >30% sudden drop or 0 radar items)
if ($totalItemsCount -le 0) {
    Write-Error "🚨 BUILD REJECTED (Baseline Regression Gate): Active radar item count is 0!"
    exit 1
}
$baselinePath = Join-Path $rootDir "scripts\.last_radar_baseline.json"
if (Test-Path $baselinePath) {
    try {
        $baseObj = Get-Content $baselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $prevCount = [int]$baseObj.totalRadarItems
        if ($prevCount -gt 0) {
            $minAllowed = [int][Math]::Ceiling($prevCount * 0.70)
            if ($totalItemsCount -lt $minAllowed) {
                Write-Error "🚨 BUILD REJECTED (Baseline Regression Gate): Radar item count dropped >30% ($prevCount -> $totalItemsCount, minAllowed=$minAllowed)!"
                exit 1
            }
        }
    } catch {
        Write-Error "🚨 BUILD REJECTED (Baseline Regression Gate): Failed to parse $baselinePath! $_"
        exit 1
    }
}
$newBaseJson = @{
    totalRadarItems = $totalItemsCount
    updatedAt       = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
} | ConvertTo-Json -Compress
[System.IO.File]::WriteAllText($baselinePath, $newBaseJson, (New-Object System.Text.UTF8Encoding($false)))

# 5. GUNPLASET_STORE_NOTICES Strict URL & XSS Gate
$storeNoticesMatch = [regex]::Match($fullHtml, 'window\.GUNPLASET_STORE_NOTICES\s*=\s*(\[[\s\S]*?\]);')
if (-not $storeNoticesMatch.Success) {
    Write-Error "🚨 BUILD REJECTED: window.GUNPLASET_STORE_NOTICES block not found (Fail-Closed)!"
    exit 1
}
$storeNoticesBlock = $storeNoticesMatch.Groups[1].Value
if ($storeNoticesBlock -match '(?i)<script|javascript:|onerror\s*=|onload\s*=') {
    Write-Error "🚨 BUILD REJECTED: XSS pattern detected inside GUNPLASET_STORE_NOTICES!"
    exit 1
}
$noticeUrlMatches = [regex]::Matches($storeNoticesBlock, '(?:["'']?url["'']?)\s*:\s*["'']([^"'']+)["'']')
if ($noticeUrlMatches.Count -eq 0) {
    Write-Error "🚨 BUILD REJECTED: GUNPLASET_STORE_NOTICES contains 0 valid store notice URLs!"
    exit 1
}
$invalidStoreUrls = @()
foreach ($um in $noticeUrlMatches) {
    $uVal = $um.Groups[1].Value.Trim()
    if (-not ($uVal -match '^https://cafe\.naver\.com/gbasekorea/\d+$')) {
        $invalidStoreUrls += $uVal
    }
}
if ($invalidStoreUrls.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Non-whitelisted URL(s) in GUNPLASET_STORE_NOTICES: $($invalidStoreUrls -join ', ')"
    exit 1
}

Write-Output "✅ 100% Radar Strict Provenance, Store Notices ($($noticeUrlMatches.Count)) & Baseline Regression Gate: $totalItemsCount verified official items (0 XSS, 0 unverified/mockup, 0 price discrepancies)."

# 🛡️ Image Integrity & Zero-Mismatch Gate
Write-Output "🔍 Verifying Kit Image DB integrity and Zero-Mismatch compliance..."
$imgDbRaw = [System.IO.File]::ReadAllText($imgDbPath, [System.Text.Encoding]::UTF8)
if (-not $imgDbRaw.TrimStart().StartsWith("window.KIT_IMAGE_DB =")) {
    Write-Error "🚨 BUILD REJECTED: kit_image_db.js must start with 'window.KIT_IMAGE_DB ='!"
    exit 1
}
$imgDbJson = $imgDbRaw.Substring($imgDbRaw.IndexOf('{')).Trim().TrimEnd(';')
$imgDbObj = $imgDbJson | ConvertFrom-Json

$imgMissingKits = @()
$imgLocalMissing = @()
$imgFinishMismatches = @()
$imgPilotMismatches = @()
$imgUnverifiedFallbacks = @()
$imgMultiGalleryViolations = @()

$pilotConflictPairs = @(
    @("heine", "dearka"),
    @("dearka", "heine"),
    @("casval", "amuro"),
    @("quattro", "amuro"),
    @("shin-matsunaga", "johnny-ridden"),
    @("johnny-ridden", "shin-matsunaga"),
    @("tri-stars", "char")
)

$assetsIgnorePath = Join-Path $rootDir ".assetsignore"
$assetsIgnoreSet = New-Object System.Collections.Generic.HashSet[string]
if (Test-Path $assetsIgnorePath) {
    Get-Content $assetsIgnorePath -Encoding UTF8 | ForEach-Object {
        $t = $_.Trim()
        if ($t) { [void]$assetsIgnoreSet.Add($t) }
    }
}

foreach ($mk in $kitsObj) {
    $id = [string]$mk.id
    $entry = $imgDbObj.$id
    if (-not $entry -or -not $entry.product_url) {
        $imgMissingKits += $id
        continue
    }
    $pUrlLower = $entry.product_url.ToLower()
    $kNameLower = $mk.name.ToLower()

    # 1. Local Image verification (Strict Magic Bytes, Soft-404 & .assetsignore Gate across product_url, boxart_url & gallery)
    $allKitUrls = @($entry.product_url, $entry.product_cdn_url, $entry.boxart_url, $entry.boxart_cdn_url)
    if ($entry.gallery) {
        foreach ($gItem in $entry.gallery) {
            if ($gItem -is [string]) { $allKitUrls += $gItem }
            elseif ($gItem.url) { $allKitUrls += $gItem.url; if ($gItem.cdn_url) { $allKitUrls += $gItem.cdn_url } }
        }
    }
    $allKitUrls = $allKitUrls | Where-Object { $_ } | Select-Object -Unique

    foreach ($uCheck in $allKitUrls) {
        if ($uCheck.StartsWith("images/")) {
            if ($assetsIgnoreSet.Contains($uCheck)) {
                $imgLocalMissing += "$id ($uCheck is blocked by .assetsignore!)"
            }
            $localImgPath = Join-Path $rootDir ($uCheck -replace '/', '\')
            if (-not (Test-Path $localImgPath)) {
                $imgLocalMissing += "$id ($uCheck does not exist)"
            } else {
                $fileLen = (Get-Item $localImgPath).Length
                if ($fileLen -lt 3000) {
                    $imgLocalMissing += "$id ($uCheck too small: $fileLen bytes)"
                } elseif ($fileLen -eq 13464) {
                    $imgLocalMissing += "$id ($uCheck is Bandai Soft-404 HTML: 13,464 bytes)"
                } else {
                    # Validate Magic Bytes (JPEG: FF D8 FF, PNG: 89 50 4E 47, WEBP: 52 49 46 46)
                    $fs = [System.IO.File]::OpenRead($localImgPath)
                    $headerBytes = New-Object byte[] 4
                    $fs.Read($headerBytes, 0, 4) | Out-Null
                    $fs.Close()
                    
                    $isJpeg = ($headerBytes[0] -eq 0xFF -and $headerBytes[1] -eq 0xD8 -and $headerBytes[2] -eq 0xFF)
                    $isPng  = ($headerBytes[0] -eq 0x89 -and $headerBytes[1] -eq 0x50 -and $headerBytes[2] -eq 0x4E -and $headerBytes[3] -eq 0x47)
                    $isWebp = ($headerBytes[0] -eq 0x52 -and $headerBytes[1] -eq 0x49 -and $headerBytes[2] -eq 0x46 -and $headerBytes[3] -eq 0x46)
                    
                    if (-not ($isJpeg -or $isPng -or $isWebp)) {
                        $imgLocalMissing += "$id ($uCheck invalid magic bytes - not a valid image)"
                    }
                }
            }
        }
    }

    # 2. Strict Soft-404 & Unverified Fallback Elimination Gate
    # Any 2026 kit (ID >= 5280) or known broken/pruned kit MUST use verified local or high-res assets!
    $knownBrokenFyiIds = @("184", "4432", "4722", "4724", "4763", "4852", "4853", "4854", "4855", "4856", "4918", "4919", "4920", "4921", "4922", "4923", "4924")
    $idInt = 0
    [int]::TryParse($id, [ref]$idInt) | Out-Null
    if ($pUrlLower.Contains("gunpla.fyi/images/boxarts/$id.jpeg")) {
        if ($knownBrokenFyiIds -contains $id -or $idInt -ge 5280) {
            $imgUnverifiedFallbacks += "$id ($($mk.name)) points to unverified/broken gunpla.fyi fallback"
        }
    }

    # 3. Finish Mismatch (Zero-Mismatch Gate)
    $isStandard = (-not ($kNameLower -match 'clear|coating|titanium|metallic|pearl|deactive|base color'))
    if ($isStandard -and ($pUrlLower -match 'clear|coating|titanium|metallic-gloss|pearl-gloss|deactive')) {
        $imgFinishMismatches += "$id ($($mk.name)) -> $($entry.product_url)"
    }

    # 4. Pilot/Character Symmetry (Zero-Mismatch Gate)
    foreach ($pair in $pilotConflictPairs) {
        if ($kNameLower.Contains($pair[0]) -and $pUrlLower.Contains($pair[1])) {
            $imgPilotMismatches += "$id ($($mk.name)) -> character mismatch with '$($pair[1])': $($entry.product_url)"
        }
    }

    # 5. New Kit Multi-Gallery Gate (Gate 12: id >= 5295, excluding official teaser '(가칭)')
    if ($idInt -ge 5295) {
        $isTeaserKit = ($mk.nameKo -and ([string]$mk.nameKo).Contains('(가칭)'))
        if (-not $isTeaserKit) {
            $galCount = if ($entry.gallery) { @($entry.gallery).Count } else { 0 }
            if ($galCount -lt 2) {
                $imgMultiGalleryViolations += "#$id ($($mk.nameKo)): gallery.Count=$galCount (< 2)"
            }
        }
    }
}

if ($imgMissingKits.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Kit Image DB missing entries for $($imgMissingKits.Count) kits!"
    exit 1
}
if ($imgLocalMissing.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Local image files missing or corrupted for: $($imgLocalMissing -join ', ')!"
    exit 1
}
if ($imgUnverifiedFallbacks.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Kits using unverified/broken gunpla.fyi fallback (404/Soft-404 risk):`n$($imgUnverifiedFallbacks -join "`n")"
    exit 1
}
if ($imgFinishMismatches.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Finish mismatch detected (Zero-Mismatch violation):`n$($imgFinishMismatches -join "`n")"
    exit 1
}
if ($imgPilotMismatches.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Pilot/Character mismatch detected (Zero-Mismatch violation):`n$($imgPilotMismatches -join "`n")"
    exit 1
}
if ($imgMultiGalleryViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (Gate 12): New kit(s) (id >= 5295, non-teaser) have fewer than 2 gallery images:`n$($imgMultiGalleryViolations -join "`n")"
    exit 1
}
Write-Output "✅ 100% Image Integrity, Zero-Mismatch & Gate 12 (Multi-Gallery) Passed: All $($kitsObj.Count) kits verified (0 missing, 0 soft-404s, 0 fallbacks, 0 mismatches, 0 single-cut new kits)."

# 🛡️ Onerror Hardening Gate
$onerrorMatches = [regex]::Matches($fullHtml, '(?i)onerror="([^"]+)"')
foreach ($m in $onerrorMatches) {
    $code = $m.Groups[1].Value
    if (-not ($code.Contains("this.onerror=null") -or $code.Contains("this.onerror = null"))) {
        Write-Error "🚨 BUILD REJECTED: Unhardened onerror found: $code"
        exit 1
    }
}
Write-Output "✅ 100% Onerror Hardening: All $($onerrorMatches.Count) image error handlers have anti-infinite-loop guards."

# ==============================================================================
# 🛡️ GATE 09: LQA MASTER GLOSSARY, PROPER NOUN & STRUCTURAL INTEGRITY GATE
# ==============================================================================
Write-Output "🔍 Verifying LQA Master Glossary, proper noun casing, and structural HTML integrity..."

if (-not (Test-Path $lqaPath)) {
    $lqaPath = Join-Path $rootDir "lqa_glossary.json"
}

if (-not (Test-Path $lqaPath)) {
    Write-Error "🚨 BUILD REJECTED: lqa_glossary.json is missing! Single Source of Truth required for LQA Gate."
    exit 1
}

try {
    $lqaObj = Get-Content $lqaPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Write-Error "🚨 BUILD REJECTED: lqa_glossary.json is invalid JSON! Error: $_"
    exit 1
}

# 1. Master Catalog Proper Noun Immutability Check (e.g., Ver.Ka)
$vkaMatches = [regex]::Matches($masterKitsJson, '(?i)\bver[\.\s]?ka\b')
$invalidVka = @()
foreach ($m in $vkaMatches) {
    if ($m.Value -cne 'Ver.Ka') {
        $invalidVka += $m.Value
    }
}
if ($invalidVka.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Discrepant Ver.Ka casing in master catalog! Violations: $($invalidVka -join ', ')"
    exit 1
}

# 2. Immutable Trademarks Check across master catalog
$trademarkDict = @{
    're/100' = 'RE/100'
    'mgsd' = 'MGSD'
    'mgex' = 'MGEX'
    'sdcs' = 'SDCS'
}
$trademarkViolations = @()
foreach ($k in $kitsObj) {
    foreach ($prop in @('name', 'nameKo', 'nameJp', 'nameEn')) {
        $val = $k.$prop
        if ($val) {
            foreach ($key in $trademarkDict.Keys) {
                if ($val.ToLower().Contains($key)) {
                    $expected = $trademarkDict[$key]
                    if (-not $val.Contains($expected)) {
                        $trademarkViolations += "Kit $($k.id) ($prop): '$val' must contain '$expected'"
                    }
                }
            }
        }
    }
}
if ($trademarkViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Immutable trademark violation detected in master catalog:`n$($trademarkViolations -join "`n")"
    exit 1
}

# 3. Unique HTML ID Integrity Check
$idMatches = [regex]::Matches($fullHtml, 'id=[\x22\x27]([^\x22\x27\s>]+)[\x22\x27]')
$idSet = New-Object System.Collections.Generic.HashSet[string]
$duplicateIds = @()
foreach ($m in $idMatches) {
    $id = $m.Groups[1].Value
    if (-not $idSet.Add($id)) {
        $duplicateIds += $id
    }
}
if ($duplicateIds.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Duplicate HTML element IDs detected: $($duplicateIds -join ', ')"
    exit 1
}

# 4. Critical Layout Tag Balance Check
$tagViolations = @()
foreach ($tag in @('div', 'script', 'main', 'header', 'footer', 'section')) {
    $openCount = ([regex]::Matches($fullHtml, '(?i)<' + $tag + '(\s+[^>]*)?>')).Count
    $closeCount = ([regex]::Matches($fullHtml, '(?i)</' + $tag + '>')).Count
    if ($openCount -ne $closeCount) {
        $tagViolations += "<$tag>: open=$openCount, close=$closeCount (diff=$($openCount - $closeCount))"
    }
}
if ($tagViolations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED: Structural tag imbalance detected: $($tagViolations -join '; ')"
    exit 1
}

Write-Output "✅ 100% LQA Glossary & Proper Noun Gate Passed: All trademark standards, casing rules, unique IDs ($($idSet.Count)), and structural tag balances strictly verified."

# ==============================================================================
# 🛡️ GATE 10: INLINE HANDLERS, .ASSETSIGNORE CONFLICTS, SECRET SCAN & BUILD_ID STAMP
# ==============================================================================
Write-Output "🔍 Running Gate 10: Inline handler verification, .assetsignore conflict check, secret scan & BUILD_ID stamping..."

# 10.1 Verify every window.xxx() called in HTML event attributes is defined on window
$handlerCalls = [regex]::Matches($headerContent + "`n" + $footerContent, 'on(?:click|change|input|submit)="[^"]*window\.([A-Za-z0-9_]+)\s*\(') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
$missingHandlers = @()
foreach ($fnName in $handlerCalls) {
    if (-not ($footerContent -match ("window\." + [regex]::Escape($fnName) + "\s*="))) {
        $missingHandlers += $fnName
    }
}
if ($missingHandlers.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (Gate 10): Undefined window.* inline event handler(s): $($missingHandlers -join ', ')"
    exit 1
}

# 10.2 Verify local <script src> / <link href> in header are NOT blocked by .assetsignore
$localAssetRefs = [regex]::Matches($headerContent, '(?:src|href)="(?!https?://|data:|#|mailto:)([^"?#]+)"') | ForEach-Object { $_.Groups[1].Value.TrimStart('./') } | Select-Object -Unique
$blockedRefs = @()
foreach ($refPath in $localAssetRefs) {
    if ($assetsIgnoreSet.Contains($refPath)) {
        $blockedRefs += $refPath
    }
}
if ($blockedRefs.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (Gate 10): Local asset referenced in HTML is blocked by .assetsignore (causes live 404): $($blockedRefs -join ', ')"
    exit 1
}

# 10.3 Verify _headers exists and sets required security headers
$headersFilePath = Join-Path $rootDir "_headers"
if (-not (Test-Path $headersFilePath)) {
    Write-Error "🚨 BUILD REJECTED (Gate 10): Root _headers file is missing!"
    exit 1
}
$headersRaw = [System.IO.File]::ReadAllText($headersFilePath, [System.Text.Encoding]::UTF8)
if (-not ($headersRaw.Contains("X-Content-Type-Options: nosniff") -and $headersRaw.Contains("X-Frame-Options: DENY"))) {
    Write-Error "🚨 BUILD REJECTED (Gate 10): _headers is missing required security headers!"
    exit 1
}

# 10.4 Secret leak scan on public index.html, worker.js & deploy/rollback scripts
$workerPath = Join-Path $rootDir "worker.js"
$workerText = ""
if (Test-Path $workerPath) { $workerText = [System.IO.File]::ReadAllText($workerPath, [System.Text.Encoding]::UTF8) }
$deployScriptText = ""
$deployScriptPath = Join-Path $rootDir "scripts\deploy_to_production.ps1"
if (Test-Path $deployScriptPath) { $deployScriptText = [System.IO.File]::ReadAllText($deployScriptPath, [System.Text.Encoding]::UTF8) }
$rollbackScriptText = ""
$rollbackScriptPath = Join-Path $rootDir "scripts\rollback_production.ps1"
if (Test-Path $rollbackScriptPath) { $rollbackScriptText = [System.IO.File]::ReadAllText($rollbackScriptPath, [System.Text.Encoding]::UTF8) }
$publicScanText = $fullHtml + "`n" + $workerText + "`n" + $deployScriptText + "`n" + $rollbackScriptText
if ($publicScanText -match 'ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----') {
    Write-Error "🚨 BUILD REJECTED (Gate 10): Secret credential pattern detected in public bundle/worker/deploy scripts!"
    exit 1
}

# 10.5 Stamp unique BUILD_ID into index.html and sw.js
$buildId = (Get-Date).ToUniversalTime().ToString("yyyyMMdd-HHmmss") + "-" + ([System.Guid]::NewGuid().ToString("N").Substring(0, 6))
$fullHtml = $fullHtml.Replace('__GUNPLASET_BUILD_ID__', $buildId)
$fullHtml = $fullHtml.Replace('window.GUNPLA_MASTER_DATA =', "window.__GUNPLASET_BUILD_ID__ = '$buildId';`nwindow.GUNPLA_MASTER_DATA =")

$swPath = Join-Path $rootDir "sw.js"
if (Test-Path $swPath) {
    $swRaw = [System.IO.File]::ReadAllText($swPath, [System.Text.Encoding]::UTF8)
    $swUpdated = [regex]::Replace($swRaw, "const CACHE_NAME = '[^']+';", "const CACHE_NAME = 'gunplaset-core-$buildId';")
    $utf8NoBomTmp = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($swPath, $swUpdated, $utf8NoBomTmp)
}
$buildIdFile = Join-Path $rootDir "scripts\.latest_build_id.txt"
$utf8NoBomId = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($buildIdFile, $buildId, $utf8NoBomId)

Write-Output "✅ 100% Gate 10 Passed: $($handlerCalls.Count) inline handlers verified, 0 .assetsignore conflicts, 0 secret leaks, BUILD_ID=$buildId stamped into index.html & sw.js."

# ==============================================================================
# 🛡️ GATE 13: UI TERMINOLOGY STANDARDIZATION & 1-CHAR CARD LABEL GUARD
# ==============================================================================
Write-Output "🔍 Running Gate 13: UI slang prohibition & 3-cell card label abbreviation guard..."
$uiSourceCombined = $headerContent + "`n" + $footerContent
$gate13Violations = @()

if ($uiSourceCombined -match '프라탑|積みプラ') {
    $slangHits = [regex]::Matches($uiSourceCombined, '프라탑|積みプラ') | ForEach-Object { $_.Value } | Select-Object -Unique
    $gate13Violations += "Prohibited slang detected in UI source: $($slangHits -join ', ')"
}
if ($uiSourceCombined -match '새것\(미개봉\)|조립중/부품') {
    $legacyHits = [regex]::Matches($uiSourceCombined, '새것\(미개봉\)|조립중/부품') | ForEach-Object { $_.Value } | Select-Object -Unique
    $gate13Violations += "Legacy non-standard terminology detected in UI source: $($legacyHits -join ', ')"
}
$abbrLabelPattern = '(?:lbl[BPU]|qty(?:Backlog|InProgress|Built)|card(?:Backlog|InProgress|Built)|modal(?:Backlog|InProgress|Built))\s*[:=][^\r\n;]*[''"](?:새|중|완|未|中|完)[''"]'
$abbrMatches = [regex]::Matches($uiSourceCombined, $abbrLabelPattern)
if ($abbrMatches.Count -gt 0) {
    $abbrVals = $abbrMatches | ForEach-Object { $_.Value.Trim() } | Select-Object -Unique
    $gate13Violations += "1-char abbreviated card label(s) hardcoded: $($abbrVals -join ' | ')"
}

if ($gate13Violations.Count -gt 0) {
    Write-Error "🚨 BUILD REJECTED (Gate 13): UI terminology / card label standard violation!`n$($gate13Violations -join "`n")"
    exit 1
}
Write-Output "✅ 100% Gate 13 (UI Terminology & Card Label Guard) Passed: 0 slang ('프라탑'/'積みプラ'), 0 legacy terms, 0 1-char card abbreviations."

# ==============================================================================
# 🛡️ GATE 14: IMAGE CROSS-KIT CONTAMINATION GATE (154_ & CROSS-PID / AKAMAI ID GUARD)
# ==============================================================================
Write-Output "🔍 Running Gate 14: Image Cross-Kit Contamination Gate (154_ purge, Bandai pid & Akamai ID consistency)..."
$gate14Violations = @()
$imgDbProps = @($imgDbObj.PSObject.Properties)

foreach ($prop in $imgDbProps) {
    $kitId = [string]$prop.Name
    $entry = $prop.Value
    if ($null -eq $entry) { continue }

    # 14.1 Zero tolerance for bandai-hobby.net/images/154_* across all top-level & gallery URL/CDN fields
    foreach ($fName in @('product_url', 'product_cdn_url', 'boxart_url', 'boxart_cdn_url')) {
        $fVal = if ($null -ne $entry.PSObject.Properties[$fName]) { [string]$entry.$fName } else { '' }
        if ($fVal -match '(?i)bandai-hobby\.net/images/154_') {
            $gate14Violations += "#${kitId} ($fName): contaminated 154_ URL ($fVal)"
        }
    }

    $pUrl = if ($null -ne $entry.PSObject.Properties['product_url']) { [string]$entry.product_url } else { '' }
    $pCdnUrl = if ($null -ne $entry.PSObject.Properties['product_cdn_url']) { [string]$entry.product_cdn_url } else { '' }

    $kitBandaiPids = New-Object System.Collections.Generic.HashSet[string]
    $kitAkamaiIds = New-Object System.Collections.Generic.HashSet[string]

    foreach ($topU in @($pUrl, $pCdnUrl)) {
        if ($topU -match '(?i)bandai-hobby\.net/images/\d+_(\d+)_') { [void]$kitBandaiPids.Add($Matches[1]) }
        if ($topU -match '(?i)bandai-a\.akamaihd\.net/bc/img/model/xl/(\d+)_') { [void]$kitAkamaiIds.Add($Matches[1]) }
    }

    $galArr = if ($null -ne $entry.PSObject.Properties['gallery'] -and $null -ne $entry.gallery) { @($entry.gallery) } else { @() }
    for ($gi = 0; $gi -lt $galArr.Count; $gi++) {
        $gItem = $galArr[$gi]
        $gUrl = if ($gItem -is [string]) { $gItem } elseif ($null -ne $gItem -and $null -ne $gItem.PSObject.Properties['url']) { [string]$gItem.url } else { '' }
        $gCdn = if ($gItem -isnot [string] -and $null -ne $gItem -and $null -ne $gItem.PSObject.Properties['cdn_url']) { [string]$gItem.cdn_url } else { '' }

        foreach ($pair in @(@('url', $gUrl), @('cdn_url', $gCdn))) {
            $lbl = $pair[0]
            $uVal = $pair[1]
            if (-not $uVal) { continue }
            if ($uVal -match '(?i)bandai-hobby\.net/images/154_') {
                $gate14Violations += "#${kitId} (gallery[$gi].$lbl): contaminated 154_ URL ($uVal)"
            }
            if ($uVal -match '(?i)bandai-hobby\.net/images/\d+_(\d+)_') {
                [void]$kitBandaiPids.Add($Matches[1])
            }
            if ($uVal -match '(?i)bandai-a\.akamaihd\.net/bc/img/model/xl/(\d+)_') {
                [void]$kitAkamaiIds.Add($Matches[1])
            }
        }
    }

    if ($kitBandaiPids.Count -gt 1) {
        $gate14Violations += "#${kitId}: multiple Bandai pids within single kit ($($kitBandaiPids -join ', '))"
    }
    if ($kitAkamaiIds.Count -gt 1) {
        $gate14Violations += "#${kitId}: multiple Akamai xl IDs within single kit ($($kitAkamaiIds -join ', '))"
    }
}

if ($gate14Violations.Count -gt 0) {
    $preview14 = ($gate14Violations | Select-Object -First 20) -join "`n"
    Write-Error "🚨 BUILD REJECTED (Gate 14): $($gate14Violations.Count) cross-kit image contamination violation(s) detected!`n$preview14"
    exit 1
}
Write-Output "✅ 100% Gate 14 (Image Cross-Kit Contamination Gate) Passed: $($imgDbProps.Count) kits verified (0 '154_' leaks, 0 multi-pid / multi-akamai contaminations across url & cdn_url)."

# ==============================================================================
# 🛡️ GATE 15: IMAGE SCHEMA, HOST WHITELIST, XSS & DUPLICATE INTEGRITY GATE
# ==============================================================================
Write-Output "🔍 Running Gate 15: Image Schema, Host Whitelist, XSS & Duplicate Integrity Gate..."
$gate15Violations = @()
$globalProductUrlOwner = @{}
# Official Bandai hosts (subdomain match allowed) — third-party gunpla.fyi / gunplacentral permanently removed!
$allowedImageHosts = @('bandai-hobby.net', 'bandai-a.akamaihd.net', 'bnkrmall.co.kr')
# GunplaSet self-hosted media hosts — EXACT host match ONLY (wildcard *.workers.dev / *.pages.dev strictly prohibited) + strict WebP path!
$exactAllowedMediaHosts = @('gunplaset-media.arglobe.workers.dev', 'img.gunplaset.com')

# 15.0 Raw script/protocol/control-char injection & retired third-party host scan
$rawXssHits = [regex]::Matches($imgDbRaw, '(?i)</script|<script|javascript:|data:|[\x00-\x08\x0B\x0C\x0E-\x1F]')
if ($rawXssHits.Count -gt 0) {
    $samplesXss = ($rawXssHits | Select-Object -First 5 | ForEach-Object { $_.Value }) -join ', '
    $gate15Violations += "kit_image_db.js raw content contains prohibited script/URI pattern(s): $samplesXss"
}
if ($imgDbRaw -match '(?i)gunpla\.fyi|gunplacentral') {
    $gate15Violations += "kit_image_db.js contains retired third-party host (gunpla.fyi / gunplacentral)"
}
if ($headerContent -match '(?i)gunpla\.fyi|gunplacentral' -or $footerContent -match '(?i)gunpla\.fyi|gunplacentral') {
    $gate15Violations += "template_header/footer.html contains retired third-party host (gunpla.fyi / gunplacentral)"
}

function Test-AllowedImageDbUrl {
    param([string]$urlVal, [string[]]$hostWhitelist, [string[]]$exactMediaHosts)
    if ([string]::IsNullOrWhiteSpace($urlVal)) { return $true }
    $t = $urlVal.Trim()
    if ($t.Contains('..') -or $t.Contains('@') -or $t.Contains('\') -or ($t -match '\s')) { return $false }
    if ($t -match '^https://') {
        try {
            $uri = [Uri]$t
            if ($uri.Scheme -ne 'https' -or -not $uri.IsDefaultPort -or -not [string]::IsNullOrEmpty($uri.UserInfo)) { return $false }
            $h = $uri.Host.ToLowerInvariant()
            # Exact-host self-hosted media branch (NO wildcard *.workers.dev!)
            foreach ($eh in $exactMediaHosts) {
                if ($h -eq $eh) {
                    if ($uri.AbsolutePath -match '^/(products|boxarts|extras)/[A-Za-z0-9_.-]+\.webp$' -and [string]::IsNullOrEmpty($uri.Query) -and [string]::IsNullOrEmpty($uri.Fragment)) {
                        return $true
                    }
                    return $false
                }
            }
            # Official Bandai CDN whitelist branch
            foreach ($ah in $hostWhitelist) {
                if ($h -eq $ah -or $h.EndsWith('.' + $ah)) { return $true }
            }
            return $false
        } catch {
            return $false
        }
    }
    if ($t -match '^images/[A-Za-z0-9_.\-/]+$') { return $true }
    return $false
}

foreach ($prop in $imgDbProps) {
    $kitId = [string]$prop.Name
    $entry = $prop.Value
    if ($null -eq $entry) {
        $gate15Violations += "#${kitId}: null entry"
        continue
    }

    foreach ($fName in @('product_url', 'product_cdn_url', 'boxart_url', 'boxart_cdn_url')) {
        $fVal = if ($null -ne $entry.PSObject.Properties[$fName]) { [string]$entry.$fName } else { '' }
        if ($fVal -and -not (Test-AllowedImageDbUrl -urlVal $fVal -hostWhitelist $allowedImageHosts -exactMediaHosts $exactAllowedMediaHosts)) {
            $gate15Violations += "#${kitId} ($fName): non-whitelisted host or unsafe path ($fVal)"
        }
    }

    $pUrl = if ($null -ne $entry.PSObject.Properties['product_url']) { [string]$entry.product_url } else { '' }
    $bUrl = if ($null -ne $entry.PSObject.Properties['boxart_url']) { [string]$entry.boxart_url } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($bUrl) -and $bUrl -ceq $pUrl) {
        $gate15Violations += "#${kitId}: boxart_url equals product_url ($bUrl) — duplicate non-boxart prohibited"
    }
    if ([string]::IsNullOrWhiteSpace($pUrl)) {
        $gate15Violations += "#${kitId}: empty product_url"
    } else {
        if ($globalProductUrlOwner.ContainsKey($pUrl)) {
            $gate15Violations += "#${kitId}: duplicate product_url with #$($globalProductUrlOwner[$pUrl]) ($pUrl)"
        } else {
            $globalProductUrlOwner[$pUrl] = $kitId
        }
    }

    $galArr = if ($null -ne $entry.PSObject.Properties['gallery'] -and $null -ne $entry.gallery) { @($entry.gallery) } else { @() }
    if ($galArr.Count -eq 0) {
        $gate15Violations += "#${kitId}: empty gallery (0 images)"
        continue
    }

    $seenGalUrls = New-Object System.Collections.Generic.HashSet[string]
    $firstGalUrl = $null
    for ($gi = 0; $gi -lt $galArr.Count; $gi++) {
        $item = $galArr[$gi]
        if ($item -is [string] -or $null -eq $item -or $item -isnot [PSCustomObject]) {
            $gate15Violations += "#${kitId} gallery[$gi]: non-object schema (legacy string or invalid element)"
            continue
        }
        $hasUrl = ($null -ne $item.PSObject.Properties['url']) -and ($item.url -is [string]) -and (-not [string]::IsNullOrWhiteSpace($item.url))
        $hasBox = ($null -ne $item.PSObject.Properties['is_boxart']) -and ($item.is_boxart -is [bool])
        if (-not $hasUrl -or -not $hasBox) {
            $gate15Violations += "#${kitId} gallery[$gi]: missing required schema fields { url:string, is_boxart:bool }"
            continue
        }
        $uStr = [string]$item.url
        if (-not (Test-AllowedImageDbUrl -urlVal $uStr -hostWhitelist $allowedImageHosts -exactMediaHosts $exactAllowedMediaHosts)) {
            $gate15Violations += "#${kitId} gallery[$gi].url: non-whitelisted host or unsafe path ($uStr)"
        }
        $cdnStr = if ($null -ne $item.PSObject.Properties['cdn_url']) { [string]$item.cdn_url } else { '' }
        if ($cdnStr -and -not (Test-AllowedImageDbUrl -urlVal $cdnStr -hostWhitelist $allowedImageHosts -exactMediaHosts $exactAllowedMediaHosts)) {
            $gate15Violations += "#${kitId} gallery[$gi].cdn_url: non-whitelisted host or unsafe path ($cdnStr)"
        }
        if ($gi -eq 0) { $firstGalUrl = $uStr }
        if (-not $seenGalUrls.Add($uStr)) {
            $gate15Violations += "#${kitId} gallery[$gi]: duplicate URL within same kit gallery ($uStr)"
        }
    }

    if ($null -ne $firstGalUrl -and $pUrl -ne $firstGalUrl) {
        $gate15Violations += "#${kitId}: product_url ($pUrl) != gallery[0].url ($firstGalUrl)"
    }
}

if ($gate15Violations.Count -gt 0) {
    $preview15 = ($gate15Violations | Select-Object -First 20) -join "`n"
    Write-Error "🚨 BUILD REJECTED (Gate 15): $($gate15Violations.Count) image schema / security / duplicate integrity violation(s) detected!`n$preview15"
    exit 1
}
Write-Output "✅ 100% Gate 15 (Image Schema, Exact-Host Media Whitelist, XSS & Duplicate Gate) Passed: $($imgDbProps.Count) kits verified (0 XSS patterns, 0 retired gunpla.fyi/gunplacentral, 0 non-whitelisted hosts, 0 empty galleries, 0 legacy strings, 0 intra-kit dups, 0 duplicate product_urls, 100% product_url==gallery[0].url)."

if ($fullHtml.Length -lt 3500000) {
    Write-Error "🚨 BUILD REJECTED: Generated index.html size ($($fullHtml.Length) bytes) is below 3.5MB safety threshold!"
    exit 1
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($outPath, $fullHtml, $utf8NoBom)
Write-Output "🎉 Build Successful! Production asset created at: $outPath ($([System.IO.File]::ReadAllBytes($outPath).Length) bytes)"