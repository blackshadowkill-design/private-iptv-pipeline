[CmdletBinding()]
param([int]$TargetHours = 72)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$MaxR2StorageGB      = 8.5
$MaxR2ClassAMonth    = 800000
$MaxR2ClassBMonth    = 8000000
$MaxR2ClassAPerRun   = 50
$MaxGitHubBlobMB     = 45
$MaxGitHubRuntimeSec = 240

$Repo               = if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { "blackshadowkill-design/private-iptv-pipeline" }
$Branch             = "main"
$MasterBackupBranch = "backup/master-20261209-final"
$MasterBackupTag    = "v2026.12.09-master-final"
$FallbackShaPrefix  = "503ad9c"
$DefaultEndpoint    = "https://d27aade677793b4f11a3974afcebde33.r2.cloudflarestorage.com"
$DefaultBucket      = "iptv-epg-bucket"
$DefaultPublicUrl   = "https://pub-c1d62a5a7f694bbcbda73acbd19bf04c.r2.dev"

$SeedEpgUrls = @(
  "https://raw.githubusercontent.com/dhasap/dhanytv/main/epg.xml",
  "https://epgshare01.online/epgshare01/epg_ripper_IN1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_MY1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_ID1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_SG1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_US1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_US2.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_US_LOCALS2.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_US_SPORTS1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_UK1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_BR1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_RU1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_NL1.xml.gz",
  "https://epgshare01.online/epgshare01/epg_ripper_CH1.xml.gz"
)

function Clean-SecretText([string]$Val) {
  if ([string]::IsNullOrWhiteSpace($Val)) { return "" }
  ([regex]::Replace($Val, '[\x00-\x1F\x7F\s]+', '')).Trim()
}

function Normalize-R2Endpoint([string]$RawUrl, [string]$FallbackUrl, [string]$BucketName) {
  $c = Clean-SecretText $RawUrl
  if ([string]::IsNullOrWhiteSpace($c)) { $c = $FallbackUrl }
  if ($c -notmatch '^https?://') { $c = "https://" + $c }
  if ($c -like "http://*") { $c = "https://" + $c.Substring(7) }
  $c = $c.TrimEnd('/')
  if (-not [string]::IsNullOrWhiteSpace($BucketName)) {
    $suffix = "/" + $BucketName.Trim('/')
    if ($c.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
      $c = $c.Substring(0, $c.Length - $suffix.Length).TrimEnd('/')
    }
  }
  $c
}

function Normalize-HttpsBaseUrl([string]$RawUrl, [string]$FallbackUrl) {
  $c = Clean-SecretText $RawUrl
  if ([string]::IsNullOrWhiteSpace($c)) { $c = $FallbackUrl }
  if ($c -notmatch '^https?://') { $c = "https://" + $c }
  if ($c -like "http://*") { $c = "https://" + $c.Substring(7) }
  $c.TrimEnd('/')
}

function Get-FullErrorChain([System.Management.Automation.ErrorRecord]$ErrRec) {
  $msgs = New-Object System.Collections.Generic.List[string]
  if ($ErrRec -and $ErrRec.Exception) {
    [void]$msgs.Add($ErrRec.Exception.Message)
    $inner = $ErrRec.Exception.InnerException
    $depth = 0
    while ($null -ne $inner -and $depth -lt 6) {
      [void]$msgs.Add($inner.Message)
      $inner = $inner.InnerException
      $depth++
    }
  }
  ($msgs -join " -> ")
}

function Normalize-Key([string]$Raw) {
  if ([string]::IsNullOrWhiteSpace($Raw)) { return "" }
  $s = [regex]::Replace($Raw.ToLowerInvariant(), '^\s*\d+[\.\)\-:\s]+', '')
  $s = [regex]::Replace($s, '\([^\)]*\)|\[[^\]]*\]', '')
  $s = [regex]::Replace($s, '\b(1080p|720p|576p|480p|360p|576i|1080i|hd|fhd|uhd|4k|aac|hevc|h264|h265|iptv|ott)\b', '')
  ([regex]::Replace($s, '[^a-z0-9]+', '')).Trim()
}

function Get-SlotMinutesForChannel([string]$ChannelName, [string]$GroupTitle) {
  $combined = ("$ChannelName $GroupTitle").ToLowerInvariant()
  if ($combined -match '\b(news|berita|kabar|sports|bola|kids|cartoon|animasi|music|musik|lagu|talk|documentary|docu|weather)\b') { return 30 }
  return 60
}

function Get-UniqueProgramTitle([string]$ChannelName, [string]$GroupTitle, [int]$Index, [int]$StepMin, [DateTimeOffset]$SlotStartSgt) {
  $topics = @(
    "World Desk & Headlines", "Regional Dispatch", "Live Studio Roundtable", "Cultural Panorama",
    "Cinema Spotlight", "Prime Feature", "Deep Dive Special", "Arts & Heritage",
    "Science & Discovery", "City & Community", "Soundstage Sessions", "Midnight Chronicle",
    "Morning Horizon", "Market & Enterprise", "Afternoon Encore", "Evening Forum",
    "Heritage Vault", "Global Currents", "Field Report", "Signature Showcase"
  )
  $formats = @("Briefing", "Feature", "Edition", "Chronicle", "Special", "Digest", "Report", "Anthology")
  $dayPart = if ($SlotStartSgt.Hour -lt 6) { "Overnight" } elseif ($SlotStartSgt.Hour -lt 12) { "Morning" } elseif ($SlotStartSgt.Hour -lt 18) { "Afternoon" } else { "Prime" }

  $chHash = 0
  foreach ($ch in $ChannelName.ToCharArray()) { $chHash = (($chHash * 31) + [int]$ch) -band 0x7FFFFFFF }
  $tIdx = ($chHash + ($Index * 7) + ($SlotStartSgt.DayOfYear * 3)) % $topics.Count
  $fIdx = ($chHash + ($Index * 13) + $SlotStartSgt.Hour) % $formats.Count
  $epNum = 101 + (($chHash % 900) + $Index)
  "$dayPart $($topics[$tIdx]) — $($formats[$fIdx]) #$epNum ($($StepMin)m)"
}

function Try-ParseXmltvOffset([string]$RawXmltvTime, [ref]$DtoOut) {
  $DtoOut.Value = [DateTimeOffset]::MinValue
  if ([string]::IsNullOrWhiteSpace($RawXmltvTime)) { return $false }
  $t = ([regex]::Replace($RawXmltvTime.Trim(), '\s+', ' '))
  $m = [regex]::Match($t, '^(\d{14})(?:\s*([+-]\d{4}|UTC|GMT|Z))?$')
  if (-not $m.Success) { return $false }
  $dt = [DateTime]::MinValue
  if (-not [DateTime]::TryParseExact($m.Groups[1].Value, "yyyyMMddHHmmss", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) { return $false }
  $tzTok = $m.Groups[2].Value
  $offset = [TimeSpan]::Zero
  if (-not [string]::IsNullOrWhiteSpace($tzTok) -and $tzTok -notin @("UTC", "GMT", "Z")) {
    $sign = if ($tzTok.StartsWith("-")) { -1 } else { 1 }
    $digits = $tzTok.TrimStart('+', '-')
    if ($digits.Length -eq 4) {
      $hrs = [int]$digits.Substring(0, 2)
      $mins = [int]$digits.Substring(2, 2)
      $offset = New-Object TimeSpan(($sign * $hrs), ($sign * $mins), 0)
    }
  }
  $DtoOut.Value = New-Object DateTimeOffset($dt, $offset)
  return $true
}

function Decode-XmlBytesInMemory([byte[]]$RawBytes) {
  if ($null -eq $RawBytes -or $RawBytes.Length -eq 0) { return "" }
  if ($RawBytes.Length -ge 2 -and $RawBytes[0] -eq 0x1F -and $RawBytes[1] -eq 0x8B) {
    $inMs = New-Object System.IO.MemoryStream(,$RawBytes)
    $gz = New-Object System.IO.Compression.GZipStream($inMs, [System.IO.Compression.CompressionMode]::Decompress)
    $outMs = New-Object System.IO.MemoryStream
    try { $gz.CopyTo($outMs); return [System.Text.Encoding]::UTF8.GetString($outMs.ToArray()) }
    finally { $gz.Dispose(); $inMs.Dispose(); $outMs.Dispose() }
  }
  [System.Text.Encoding]::UTF8.GetString($RawBytes)
}

function Compress-GzipBytesInMemory([byte[]]$PlainBytes) {
  $outMs = New-Object System.IO.MemoryStream
  $gz = New-Object System.IO.Compression.GZipStream($outMs, [System.IO.Compression.CompressionLevel]::Optimal, $true)
  try {
    $gz.Write($PlainBytes, 0, $PlainBytes.Length)
    $gz.Dispose()
    $outMs.ToArray()
  } finally {
    $outMs.Dispose()
  }
}

function Discover-GitHubXmltvUrls([string]$GhTok, [int]$MaxUrls) {
  $urls = New-Object System.Collections.Generic.List[string]
  if ([string]::IsNullOrWhiteSpace($GhTok)) { return @() }
  $searchHdr = @{
    Authorization          = "Bearer $GhTok"
    Accept                 = "application/vnd.github+json"
    "X-GitHub-Api-Version" = "2022-11-28"
    "User-Agent"           = "pwsh-epg-github-search/4.5"
  }
  foreach ($q in @("filename:epg.xml+programme+channel", "filename:xmltv.xml+programme+channel")) {
    try {
      $resp = Invoke-RestMethod -Method Get -Uri "https://api.github.com/search/code?q=$q&per_page=15" -Headers $searchHdr -TimeoutSec 20
      foreach ($item in @($resp.items)) {
        if ($urls.Count -ge $MaxUrls) { break }
        if ($item.repository -and $item.repository.full_name -and $item.path) {
          $rawUrl = "https://raw.githubusercontent.com/$($item.repository.full_name)/HEAD/$($item.path)"
          if (-not $urls.Contains($rawUrl)) { [void]$urls.Add($rawUrl) }
        }
      }
    } catch {}
  }
  @($urls)
}

$R2Bucket        = Clean-SecretText $env:R2_BUCKET
if ([string]::IsNullOrWhiteSpace($R2Bucket)) { $R2Bucket = $DefaultBucket }
$R2Endpoint      = Normalize-R2Endpoint -RawUrl $env:R2_ENDPOINT -FallbackUrl $DefaultEndpoint -BucketName $R2Bucket
$R2PublicBaseUrl = Normalize-HttpsBaseUrl -RawUrl $env:R2_PUBLIC_BASE_URL -FallbackUrl $DefaultPublicUrl
$R2AccessKey     = Clean-SecretText $env:R2_ACCESS_KEY_ID
$R2SecretKey     = Clean-SecretText $env:R2_SECRET_ACCESS_KEY
$GitHubToken     = Clean-SecretText $env:GITHUB_TOKEN

$Sw         = [System.Diagnostics.Stopwatch]::StartNew()
$Utf8NoBom  = New-Object System.Text.UTF8Encoding($false)
$GhHeaders  = @{
  Authorization          = "Bearer $GitHubToken"
  Accept                 = "application/vnd.github+json"
  "X-GitHub-Api-Version" = "2022-11-28"
  "User-Agent"           = "pwsh-r2-epg-cloud-sync/4.5"
}

function Get-SgtOffset {
  foreach ($tzId in @("Asia/Singapore", "Singapore Standard Time")) {
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($tzId) } catch {}
  }
  [TimeZoneInfo]::CreateCustomTimeZone("SGT+0800", [TimeSpan]::FromHours(8), "Singapore Time", "Singapore Time")
}

function Get-Sha256Hex([byte[]]$Bytes) {
  $h = [System.Security.Cryptography.SHA256]::Create()
  try { ($h.ComputeHash($Bytes) | ForEach-Object { $_.ToString("x2") }) -join "" } finally { $h.Dispose() }
}

function Get-HmacSha256([byte[]]$KeyBytes, [string]$Data) {
  $m = New-Object System.Security.Cryptography.HMACSHA256(,$KeyBytes)
  try { $m.ComputeHash($Utf8NoBom.GetBytes($Data)) } finally { $m.Dispose() }
}

function Invoke-R2PutBytes([string]$Key, [byte[]]$Bytes, [string]$ContentType) {
  Start-Sleep -Seconds 2
  $uri = [Uri]("$R2Endpoint/$R2Bucket/$Key")
  if ([string]::IsNullOrWhiteSpace($uri.Host) -or ($uri.Host -notlike "*.r2.cloudflarestorage.com")) {
    throw "Unexpected R2 endpoint host '$($uri.Host)'."
  }
  Write-Output "R2_TARGET_AUDIT -> Host: $($uri.Host) | Bucket: $R2Bucket | Key: $Key | Bytes: $($Bytes.Length)"
  $now = [DateTime]::UtcNow
  $amzDate = $now.ToString("yyyyMMddTHHmmssZ")
  $dateStamp = $now.ToString("yyyyMMdd")
  $region = "auto"; $service = "s3"
  $payloadHash = Get-Sha256Hex -Bytes $Bytes
  $canonUri = "/" + (($uri.AbsolutePath.TrimStart('/') -split '/' | ForEach-Object { [Uri]::EscapeDataString($_) }) -join "/")
  if (-not $canonUri.StartsWith("/")) { $canonUri = "/" + $canonUri }
  $canonHeaders = "host:$($uri.Host)`nx-amz-content-sha256:$payloadHash`nx-amz-date:$amzDate`n"
  $signedHeaders = "host;x-amz-content-sha256;x-amz-date"
  $canonReq = "PUT`n$canonUri`n`n$canonHeaders`n$signedHeaders`n$payloadHash"
  $scope = "$dateStamp/$region/$service/aws4_request"
  $strToSign = "AWS4-HMAC-SHA256`n$amzDate`n$scope`n" + (Get-Sha256Hex -Bytes $Utf8NoBom.GetBytes($canonReq))
  $kDate = Get-HmacSha256 -KeyBytes $Utf8NoBom.GetBytes("AWS4" + $R2SecretKey) -Data $dateStamp
  $kReg  = Get-HmacSha256 -KeyBytes $kDate -Data $region
  $kSvc  = Get-HmacSha256 -KeyBytes $kReg -Data $service
  $kSign = Get-HmacSha256 -KeyBytes $kSvc -Data "aws4_request"
  $sig   = ((Get-HmacSha256 -KeyBytes $kSign -Data $strToSign) | ForEach-Object { $_.ToString("x2") }) -join ""
  $authHeader = "AWS4-HMAC-SHA256 Credential=$R2AccessKey/$scope, SignedHeaders=$signedHeaders, Signature=$sig"

  $handler = New-Object System.Net.Http.SocketsHttpHandler
  $handler.SslOptions.TargetHost = $uri.Host
  $handler.SslOptions.EnabledSslProtocols = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
  $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::None

  $httpClient = New-Object System.Net.Http.HttpClient($handler, $true)
  $httpClient.Timeout = [TimeSpan]::FromSeconds(240)
  $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Put, $uri)
  $content = New-Object System.Net.Http.ByteArrayContent(,$Bytes)
  $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($ContentType)
  $req.Content = $content
  [void]$req.Headers.TryAddWithoutValidation("Authorization", $authHeader)
  [void]$req.Headers.TryAddWithoutValidation("x-amz-date", $amzDate)
  [void]$req.Headers.TryAddWithoutValidation("x-amz-content-sha256", $payloadHash)
  [void]$req.Headers.TryAddWithoutValidation("User-Agent", "pwsh-r2-sni/4.5")

  try {
    $task = $httpClient.SendAsync($req)
    while (-not $task.IsCompleted) { Start-Sleep -Milliseconds 250 }
    $resp = $task.GetAwaiter().GetResult()
    try {
      if (-not $resp.IsSuccessStatusCode) {
        $errBody = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        throw "R2 PUT failed ($([int]$resp.StatusCode) $($resp.ReasonPhrase)): $errBody"
      }
    } finally { $resp.Dispose() }
  } finally {
    $req.Dispose(); $content.Dispose(); $httpClient.Dispose()
  }
}

function Set-Branch([string]$B, [string]$S) {
  try { [void](Invoke-RestMethod -Method Patch -Uri "https://api.github.com/repos/$Repo/git/refs/heads/$B" -Headers $GhHeaders -Body (@{ sha = $S; force = $true } | ConvertTo-Json -Compress) -TimeoutSec 30) }
  catch { [void](Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/git/refs" -Headers $GhHeaders -Body (@{ ref = "refs/heads/$B"; sha = $S } | ConvertTo-Json -Compress) -TimeoutSec 30) }
}

function Try-Tag([string]$T, [string]$S) {
  try { [void](Invoke-RestMethod -Method Patch -Uri "https://api.github.com/repos/$Repo/git/refs/tags/$T" -Headers $GhHeaders -Body (@{ sha = $S; force = $true } | ConvertTo-Json -Compress) -TimeoutSec 30); return "updated" }
  catch { return "skipped_or_protected" }
}

function Invoke-Rollback([string]$M, [string]$Bk, [string]$Tg, [string]$Err) {
  $r = New-Object System.Collections.Generic.List[string]
  try {
    if ($M)  { Set-Branch -B $Branch -S $M; [void]$r.Add("$Branch->$($M.Substring(0,7))") }
    if ($Bk) { Set-Branch -B $MasterBackupBranch -S $Bk; [void]$r.Add("$MasterBackupBranch->$($Bk.Substring(0,7))") }
    if ($Tg) { $ts = Try-Tag -T $MasterBackupTag -S $Tg; [void]$r.Add("$MasterBackupTag->$($Tg.Substring(0,7))($ts)") }
    Write-Output "ROLLBACK_EXECUTED -> Reason: $Err | Restored: $($r -join ', ')"
  } catch {
    Write-Output "ROLLBACK_ERROR -> Reason: $Err | Partial: $($r -join ', ') | Error: $($_.Exception.Message)"
  }
}

$step = "init"; $preM = ""; $preBk = ""; $preTg = ""; $pushed = $false
try {
  $step = "audit_env_and_caps"
  if (-not $GitHubToken) { throw "Missing GITHUB_TOKEN." }
  if (-not $R2Endpoint -or ($R2Endpoint -notlike "https://*.*")) { throw "Invalid R2_ENDPOINT: '$R2Endpoint'." }
  if (-not $R2Bucket -or -not $R2AccessKey -or -not $R2SecretKey) { throw "Missing R2 bucket or API keys." }
  if (-not $R2PublicBaseUrl -or ($R2PublicBaseUrl -notlike "https://*.*")) { throw "Invalid R2_PUBLIC_BASE_URL: '$R2PublicBaseUrl'." }
  if ($TargetHours -lt 1 -or $TargetHours -gt 72) { throw "TargetHours must be between 1 and 72." }
  if ($Sw.Elapsed.TotalSeconds -gt $MaxGitHubRuntimeSec) { throw "GitHub runtime cap exceeded." }

  $step = "audit_refs"
  $preM = [string](Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/ref/heads/$Branch" -Headers $GhHeaders -TimeoutSec 30).object.sha
  if (-not $preM) { $preM = [string](Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/commits/$FallbackShaPrefix" -Headers $GhHeaders -TimeoutSec 30).sha }
  try { $preBk = [string](Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/ref/heads/$MasterBackupBranch" -Headers $GhHeaders -TimeoutSec 30).object.sha } catch { $preBk = $preM }
  try {
    $to = (Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/refs/tags/$MasterBackupTag" -Headers $GhHeaders -TimeoutSec 30).object
    $preTg = if ($to.type -eq "tag") { [string](Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/tags/$($to.sha)" -Headers $GhHeaders -TimeoutSec 30).object.sha } else { [string]$to.sha }
  } catch { $preTg = $preM }

  $step = "audit_playlist"
  $m3u = [string](Invoke-RestMethod -Method Get -Uri "https://raw.githubusercontent.com/$Repo/$Branch/merged_playlist.m3u" -TimeoutSec 60)
  if (-not $m3u -or ($m3u -notlike "#EXTM3U*")) { throw "Invalid merged_playlist.m3u." }
  $lines = @($m3u -split "`r?`n")
  $ids    = New-Object System.Collections.Generic.List[string]
  $names  = New-Object System.Collections.Generic.List[string]
  $groups = New-Object System.Collections.Generic.List[string]
  foreach ($ln in $lines) {
    if ($ln -like "#EXTINF:*") {
      $tid = if ($ln -match 'tvg-id="([^"]+)"') { $matches[1] } else { "ch-$($ids.Count + 1)" }
      $grp = if ($ln -match 'group-title="([^"]+)"') { $matches[1] } else { "General" }
      $ci = $ln.LastIndexOf(',')
      $nm = if ($ci -ge 0 -and $ci + 1 -lt $ln.Length) { $ln.Substring($ci + 1).Trim() } else { $tid }
      [void]$ids.Add($tid); [void]$names.Add($nm); [void]$groups.Add($grp)
    }
  }
  if ($ids.Count -lt 1) { throw "Zero channels found in playlist." }

  $step = "discover_and_fetch_xmltv_in_memory"
  $sgtTz = Get-SgtOffset
  $nowSgt = [TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow, $sgtTz)
  $windowStart = $nowSgt.AddMinutes(-30)
  $windowEnd   = $nowSgt.AddHours([Math]::Max(1, [int]$TargetHours))

  $allUrls = New-Object System.Collections.Generic.List[string]
  foreach ($u in $SeedEpgUrls) { if (-not $allUrls.Contains($u)) { [void]$allUrls.Add($u) } }
  foreach ($gu in (Discover-GitHubXmltvUrls -GhTok $GitHubToken -MaxUrls 10)) {
    if (-not $allUrls.Contains($gu)) { [void]$allUrls.Add($gu) }
  }

  $wantedKeys = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
foreach ($wid in $ids) {
  $wkId = Normalize-Key $wid
  if ($wkId) { [void]$wantedKeys.Add($wkId) }
}
foreach ($wnm in $names) {
  $wkNm = Normalize-Key $wnm
  if ($wkNm -and $wkNm.Length -ge 4) { [void]$wantedKeys.Add($wkNm) }
}

$extByKey = @{}
$iconByKey = @{}
  $loadedSources = 0
  $dlClient = New-Object System.Net.Http.HttpClient
  $dlClient.Timeout = [TimeSpan]::FromSeconds(20)
  try {
    foreach ($srcUrl in $allUrls) {
      if ($Sw.Elapsed.TotalSeconds -gt ($MaxGitHubRuntimeSec - 140)) { break }
      try {
        $rawBytes = $dlClient.GetByteArrayAsync([Uri]$srcUrl).GetAwaiter().GetResult()
        $xmlText  = Decode-XmlBytesInMemory -RawBytes $rawBytes
        $rawBytes = $null
        if ([string]::IsNullOrWhiteSpace($xmlText) -or ($xmlText -notlike "*<tv*")) { continue }

        $chNameById = @{}
        $chMatches = [regex]::Matches($xmlText, '<channel\b[^>]*\bid="([^"]+)"[^>]*>(.*?)</channel>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        foreach ($cm in $chMatches) {
          $cid = $cm.Groups[1].Value.Trim()
          $dnM = [regex]::Match($cm.Groups[2].Value, '<display-name[^>]*>([^<]+)</display-name>')
          if ($dnM.Success -and -not [string]::IsNullOrWhiteSpace($cid)) {
            $chNameById[$cid] = [System.Net.WebUtility]::HtmlDecode($dnM.Groups[1].Value.Trim())
        }
        $icM = [regex]::Match($cm.Groups[2].Value, '<icon\b[^>]*\bsrc="([^"]+)"')
        if ($icM.Success -and -not [string]::IsNullOrWhiteSpace($cid)) {
          $icUrl = [System.Net.WebUtility]::HtmlDecode($icM.Groups[1].Value.Trim()) -replace '^http://', 'https://'
          if ($icUrl -match '^https://') {
            $ik1 = Normalize-Key $cid
            if ($ik1 -and (-not $iconByKey.ContainsKey($ik1))) { $iconByKey[$ik1] = $icUrl }
            if ($chNameById.ContainsKey($cid)) {
              $ik2 = Normalize-Key $chNameById[$cid]
              if ($ik2 -and $ik2.Length -ge 4 -and (-not $iconByKey.ContainsKey($ik2))) { $iconByKey[$ik2] = $icUrl }
            }
          }
          }
        }

        $pMatches = [regex]::Matches($xmlText, '<programme\b([^>]*)>(.*?)</programme>', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        $srcAdded = 0
        foreach ($pm in $pMatches) {
          $attrs = $pm.Groups[1].Value
          $body  = $pm.Groups[2].Value
          $stM = [regex]::Match($attrs, '\bstart="([^"]+)"')
          $spM = [regex]::Match($attrs, '\bstop="([^"]+)"')
          $chM = [regex]::Match($attrs, '\bchannel="([^"]+)"')
          if (-not ($stM.Success -and $chM.Success)) { continue }

          $stDto = [DateTimeOffset]::MinValue
          if (-not (Try-ParseXmltvOffset -RawXmltvTime $stM.Groups[1].Value -DtoOut ([ref]$stDto))) { continue }
          $stSgt = [TimeZoneInfo]::ConvertTime($stDto, $sgtTz)

          $spSgt = $stSgt.AddMinutes(60)
          if ($spM.Success) {
            $spDto = [DateTimeOffset]::MinValue
            if (Try-ParseXmltvOffset -RawXmltvTime $spM.Groups[1].Value -DtoOut ([ref]$spDto)) {
              $candSp = [TimeZoneInfo]::ConvertTime($spDto, $sgtTz)
              if ($candSp -gt $stSgt) { $spSgt = $candSp }
            }
          }
          if ($spSgt -lt $windowStart -or $stSgt -gt $windowEnd) { continue }

          $ttlM = [regex]::Match($body, '<title[^>]*>([^<]+)</title>')
          if (-not $ttlM.Success) { continue }
          $ttl = [System.Net.WebUtility]::HtmlDecode($ttlM.Groups[1].Value.Trim())
    if ($ttl -match '(?i)jadwal\s+belum\s+tersedia') { continue }
          if ([string]::IsNullOrWhiteSpace($ttl)) { continue }

          $subM = [regex]::Match($body, '<sub-title[^>]*>([^<]+)</sub-title>')
          $dscM = [regex]::Match($body, '<desc[^>]*>([^<]+)</desc>')
          $catM = [regex]::Match($body, '<category[^>]*>([^<]+)</category>')

          $item = [pscustomobject]@{
            StartSgt = $stSgt
            StopSgt  = $spSgt
            Title    = $ttl
            SubTitle = if ($subM.Success) { [System.Net.WebUtility]::HtmlDecode($subM.Groups[1].Value.Trim()) } else { "" }
            Desc     = if ($dscM.Success) { [System.Net.WebUtility]::HtmlDecode($dscM.Groups[1].Value.Trim()) } else { "Broadcast programming in Singapore Time (+0800)." }
            Category = if ($catM.Success) { [System.Net.WebUtility]::HtmlDecode($catM.Groups[1].Value.Trim()) } else { "Television" }
          }

          $rawChId = $chM.Groups[1].Value.Trim()
          $keys = New-Object System.Collections.Generic.List[string]
          $k1 = Normalize-Key $rawChId
          if ($k1) { [void]$keys.Add($k1) }
          if ($chNameById.ContainsKey($rawChId)) {
            $k2 = Normalize-Key $chNameById[$rawChId]
            if ($k2 -and (-not $keys.Contains($k2))) { [void]$keys.Add($k2) }
          }

          foreach ($k in $keys) {
  if ($wantedKeys.Count -gt 0 -and (-not $wantedKeys.Contains($k))) { continue }
            if (-not $extByKey.ContainsKey($k)) { $extByKey[$k] = New-Object System.Collections.Generic.List[psobject] }
            if ($extByKey[$k].Count -lt 240) { [void]$extByKey[$k].Add($item); $srcAdded++ }
          }
        }

        $xmlText = $null
        if ($srcAdded -gt 0) { $loadedSources++; Write-Output "EXTERNAL_XMLTV_LOADED -> Source: $srcUrl | Entries: $srcAdded" }
      } catch {
        Write-Output "EXTERNAL_XMLTV_SKIP -> Source: $srcUrl | Reason: $($_.Exception.Message)"
      }
    }
  } finally { $dlClient.Dispose() }

  $step = "audit_build_full_72h_epg_in_memory"
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
  [void]$sb.AppendLine('<tv generator-info-name="Cloudflare-R2-Full-72h-EPG">')

  $resolvedLogoByKey = @{}
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $eId = [System.Security.SecurityElement]::Escape($ids[$i])
    $eNm = [System.Security.SecurityElement]::Escape($names[$i])
    $lkId = Normalize-Key $ids[$i]
  $lkNm = Normalize-Key $names[$i]
  $logoUrl = $null
  if ($lkId -and $iconByKey.ContainsKey($lkId)) { $logoUrl = $iconByKey[$lkId] }
  elseif ($lkNm -and $lkNm.Length -ge 4 -and $iconByKey.ContainsKey($lkNm)) { $logoUrl = $iconByKey[$lkNm] }
  if (-not $logoUrl) {
    $encName = [Uri]::EscapeDataString(($names[$i] -replace '\s*\([^)]*\)', '').Trim())
    if ([string]::IsNullOrWhiteSpace($encName)) { $encName = "TV" }
    $logoUrl = "https://ui-avatars.com/api/?name=$encName&size=512&background=0F172A&color=F8FAFC&bold=true&format=png"
  }
  if ($lkId) { $resolvedLogoByKey[$lkId] = $logoUrl }
  if ($lkNm) { $resolvedLogoByKey[$lkNm] = $logoUrl }
  $eIcon = [System.Security.SecurityElement]::Escape($logoUrl)
  [void]$sb.AppendLine("  <channel id=`"$eId`"><display-name lang=`"en`">$eNm</display-name><icon src=`"$eIcon`"/></channel>")
  }

  $slots = [Math]::Max(1, [int]$TargetHours)
  $liveMatchedChannels = 0

  $resolvedLogoByKey = @{}
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $rawId = $ids[$i]; $rawNm = $names[$i]; $rawGp = $groups[$i]
    $eId = [System.Security.SecurityElement]::Escape($rawId)
    $eGp = [System.Security.SecurityElement]::Escape($rawGp)
    $usedTitles = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)

    $kId = Normalize-Key $rawId; $kNm = Normalize-Key $rawNm
    $progList = $null
        if ($kId -and $extByKey.ContainsKey($kId)) { $progList = $extByKey[$kId] }
    elseif ($kNm -and $kNm.Length -ge 4 -and $extByKey.ContainsKey($kNm)) { $progList = $extByKey[$kNm] }

    $cursor = $nowSgt
    $endLimit = $nowSgt.AddHours($slots)
    $slotSeq = 0

    if ($null -ne $progList -and $progList.Count -gt 0) {
      $liveMatchedChannels++
      $sortedProg = @($progList | Sort-Object StartSgt)
      foreach ($pr in $sortedProg) {
        if ($cursor -ge $endLimit) { break }
        $st = if ($pr.StartSgt -gt $cursor) { $pr.StartSgt } else { $cursor }
        $sp = if ($pr.StopSgt -gt $st) { $pr.StopSgt } else { $st.AddMinutes(30) }
        if ($sp -gt $endLimit) { $sp = $endLimit }
        if ($sp -le $st) { continue }

        $titleCandidate = $pr.Title
        if ($usedTitles.Contains($titleCandidate)) { $titleCandidate = "$titleCandidate (Part $($slotSeq + 1))" }
        [void]$usedTitles.Add($titleCandidate)

        $eTt  = [System.Security.SecurityElement]::Escape($titleCandidate)
        $eDs  = [System.Security.SecurityElement]::Escape($pr.Desc)
        $eCat = [System.Security.SecurityElement]::Escape($pr.Category)
        [void]$sb.Append("  <programme start=`"$($st.ToString('yyyyMMddHHmmss')) +0800`" stop=`"$($sp.ToString('yyyyMMddHHmmss')) +0800`" channel=`"$eId`"><title lang=`"en`">$eTt</title>")
        if (-not [string]::IsNullOrWhiteSpace($pr.SubTitle)) {
          $eSub = [System.Security.SecurityElement]::Escape($pr.SubTitle)
          [void]$sb.Append("<sub-title lang=`"en`">$eSub</sub-title>")
        }
        [void]$sb.AppendLine("<desc lang=`"en`">$eDs</desc><category lang=`"en`">$eCat</category></programme>")
        $cursor = $sp
        $slotSeq++
      }
    }

    while ($false -and $cursor -lt $endLimit) {
      $stepMin = Get-SlotMinutesForChannel -ChannelName $rawNm -GroupTitle $rawGp
      $nextStop = $cursor.AddMinutes($stepMin)
      if ($nextStop -gt $endLimit) { $nextStop = $endLimit }
      if ($nextStop -le $cursor) { break }

# DISABLED_SYNTHETIC_FILLER:       $uniqueTitle = Get-UniqueProgramTitle -ChannelName $rawNm -GroupTitle $rawGp -Index $slotSeq -StepMin $stepMin -SlotStartSgt $cursor
      while ($usedTitles.Contains($uniqueTitle)) {
        $slotSeq++
# DISABLED_SYNTHETIC_FILLER:         $uniqueTitle = Get-UniqueProgramTitle -ChannelName $rawNm -GroupTitle $rawGp -Index $slotSeq -StepMin $stepMin -SlotStartSgt $cursor
      }
      [void]$usedTitles.Add($uniqueTitle)

# DISABLED_SYNTHETIC_FILLER:       $descTxt = "Full ${TargetHours}h SGT (+0800) schedule entry for $rawNm ($rawGp)."
      $eTt = [System.Security.SecurityElement]::Escape($uniqueTitle)
      $eDs = [System.Security.SecurityElement]::Escape($descTxt)
# DISABLED_SYNTHETIC_FILLER:       [void]$sb.AppendLine("  <programme start=`"$($cursor.ToString('yyyyMMddHHmmss')) +0800`" stop=`"$($nextStop.ToString('yyyyMMddHHmmss')) +0800`" channel=`"$eId`"><title lang=`"en`">$eTt</title><desc lang=`"en`">$eDs</desc><category lang=`"en`">$eGp</category></programme>")
      $cursor = $nextStop
      $slotSeq++
    }
  }

  [void]$sb.AppendLine('</tv>')
  $epgBytes = $Utf8NoBom.GetBytes($sb.ToString())
  $sb.Clear() | Out-Null
  $extByKey.Clear()

  $epgGzBytes = Compress-GzipBytesInMemory -PlainBytes $epgBytes

  $epgUrl   = "$R2PublicBaseUrl/merged_epg.xml"
  $epgGzUrl = "$R2PublicBaseUrl/merged_epg.xml.gz"
  $m3uR2Url = "$R2PublicBaseUrl/merged_playlist.m3u"
  $hdrLine  = "#EXTM3U url-tvg=`"$epgUrl`" x-tvg-url=`"$epgUrl`""
  for ($li = 0; $li -lt $lines.Count; $li++) {
  $mLine = $lines[$li]
  if ($mLine -like "#EXTINF:*") {
    $idM  = [regex]::Match($mLine, '\btvg-id="([^"]*)"')
    $lgM  = [regex]::Match($mLine, '\btvg-logo="([^"]*)"')
    $nmM  = [regex]::Match($mLine, ',(.*)$')
    $mId  = if ($idM.Success) { $idM.Groups[1].Value.Trim() } else { "" }
    $mNm  = if ($nmM.Success) { $nmM.Groups[1].Value.Trim() } else { "" }
    $curLg = if ($lgM.Success) { $lgM.Groups[1].Value.Trim() } else { "" }
    $mkId = Normalize-Key $mId
    $mkNm = Normalize-Key $mNm
    $bestLogo = $null
    if ($mkId -and $iconByKey.ContainsKey($mkId)) { $bestLogo = $iconByKey[$mkId] }
    elseif ($mkNm -and $mkNm.Length -ge 4 -and $iconByKey.ContainsKey($mkNm)) { $bestLogo = $iconByKey[$mkNm] }
    if (-not $bestLogo) {
      if ($curLg -match '^https?://') {
        $bestLogo = ($curLg -replace '^http://', 'https://')
      } elseif ($mkId -and $resolvedLogoByKey.ContainsKey($mkId)) {
        $bestLogo = $resolvedLogoByKey[$mkId]
      } elseif ($mkNm -and $resolvedLogoByKey.ContainsKey($mkNm)) {
        $bestLogo = $resolvedLogoByKey[$mkNm]
      }
    }
    if ($bestLogo) {
      if ($lgM.Success) {
        $lines[$li] = [regex]::Replace($mLine, '\btvg-logo="[^"]*"', "tvg-logo=`"$bestLogo`"")
      } else {
        $lines[$li] = [regex]::Replace($mLine, '^(#EXTINF:[^\s,]+)', "`$1 tvg-logo=`"$bestLogo`"")
      }
    }
  }
}
if ($lines[0] -like "#EXTM3U*") { $lines[0] = $hdrLine } else { $lines = @($hdrLine) + $lines }
  $m3uBytes = $Utf8NoBom.GetBytes((($lines -join "`n") + "`n"))

  $totalR2GB = ($epgBytes.Length + $epgGzBytes.Length + $m3uBytes.Length) / 1GB
  $estA = [Math]::Max(3, ([int][Math]::Ceiling($epgBytes.Length / 100MB) * 2) + 4)
  $m3uMB = $m3uBytes.Length / 1MB
  if ($totalR2GB -gt $MaxR2StorageGB) { throw "R2 storage cap ($MaxR2StorageGB GB) exceeded: $([Math]::Round($totalR2GB,3)) GB." }
  if ($estA -gt $MaxR2ClassAPerRun) { throw "R2 Class A per-run cap ($MaxR2ClassAPerRun) exceeded: $estA." }
  if ($m3uMB -gt $MaxGitHubBlobMB) { throw "GitHub blob cap ($MaxGitHubBlobMB MB) exceeded: $([Math]::Round($m3uMB,2)) MB." }

  $step = "push_epg_and_m3u_r2"
  Invoke-R2PutBytes -Key "merged_epg.xml" -Bytes $epgBytes -ContentType "application/xml; charset=utf-8"
  Invoke-R2PutBytes -Key "merged_epg.xml.gz" -Bytes $epgGzBytes -ContentType "application/gzip"
  Invoke-R2PutBytes -Key "merged_playlist.m3u" -Bytes $m3uBytes -ContentType "text/plain; charset=utf-8"

  $step = "push_m3u_github"
  $cObj = Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/commits/$preM" -Headers $GhHeaders -TimeoutSec 30
  $bTree = Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/git/trees/$($cObj.tree.sha)?recursive=1" -Headers $GhHeaders -TimeoutSec 30
  $ents = New-Object System.Collections.Generic.List[psobject]
  foreach ($it in $bTree.tree) {
    if ($it.type -eq "blob" -and $it.path -ne "merged_playlist.m3u") {
      [void]$ents.Add([pscustomobject]@{ path = $it.path; mode = $it.mode; type = "blob"; sha = $it.sha })
    }
  }
  $bSha = [string](Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/git/blobs" -Headers $GhHeaders -Body (@{ content = [Convert]::ToBase64String($m3uBytes); encoding = "base64" } | ConvertTo-Json -Compress) -TimeoutSec 90).sha
  [void]$ents.Add([pscustomobject]@{ path = "merged_playlist.m3u"; mode = "100644"; type = "blob"; sha = $bSha })
  $tSha = [string](Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/git/trees" -Headers $GhHeaders -Body (@{ tree = $ents } | ConvertTo-Json -Depth 6 -Compress) -TimeoutSec 60).sha
  $nSha = [string](Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/git/commits" -Headers $GhHeaders -Body (@{
    message = "chore(r2): add compressed merged_epg.xml.gz alongside merged_epg.xml (${TargetHours}h)"
    tree    = $tSha
    parents = @($preM)
  } | ConvertTo-Json -Depth 4 -Compress) -TimeoutSec 60).sha

  Set-Branch -B $Branch -S $nSha
  Set-Branch -B $MasterBackupBranch -S $nSha
  $tgState = Try-Tag -T $MasterBackupTag -S $nSha

  $step = "post_verify"
  Start-Sleep -Seconds 3
  $chk = [string](Invoke-RestMethod -Method Get -Uri $m3uR2Url -TimeoutSec 60)
  if (-not $chk.Contains("x-tvg-url=`"$epgUrl`"")) { throw "Post-push check failed on R2 merged_playlist.m3u." }
  $gzHead = Invoke-WebRequest -Method Head -Uri $epgGzUrl -TimeoutSec 30
  if ([int]$gzHead.StatusCode -ne 200) { throw "Post-push check failed on R2 merged_epg.xml.gz." }

  $pushed = $true
  Write-Output "R2_CLOUD_SYNC_OK -> Hours: ${TargetHours}h | Channels: $($ids.Count) | XML_MB: $([Math]::Round($epgBytes.Length/1MB,1)) | XML_GZ_MB: $([Math]::Round($epgGzBytes.Length/1MB,1)) | R2_Total_GB: $([Math]::Round($totalR2GB,3))/$MaxR2StorageGB | EPG_GZ: $epgGzUrl | Head: $($nSha.Substring(0,7)) | Tag: $tgState"
} catch {
  $fullErr = Get-FullErrorChain $_
  if (-not $pushed) { Invoke-Rollback -M $preM -Bk $preBk -Tg $preTg -Err "[$step] $fullErr" }
  throw
} finally {
  $epgBytes = $null; $epgGzBytes = $null; $m3uBytes = $null; $GhHeaders = $null
  [GC]::Collect()
}