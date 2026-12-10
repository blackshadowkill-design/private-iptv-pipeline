[CmdletBinding()]
param([int]$TargetHours = 72)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Free-tier hard-stop thresholds (Cloudflare R2 + GitHub Free)
$MaxR2StorageGB      = 8
$MaxR2ClassAMonth    = 800000
$MaxR2ClassBMonth    = 8000000
$MaxR2ClassAPerRun   = 200
$MaxGitHubBlobMB     = 45
$MaxGitHubRuntimeSec = 600
$MaxGitHubArtifactMB = 400
$MaxGitHubCacheGB    = 8

$Repo               = if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { "blackshadowkill-design/private-iptv-pipeline" }
$Branch             = "main"
$MasterBackupBranch = "backup/master-20261209-final"
$MasterBackupTag    = "v2026.12.09-master-final"
$FallbackShaPrefix  = "503ad9c"
$DefaultEndpoint    = "https://d27aade677793b4f11a3974afcebde33.r2.cloudflarestorage.com"
$DefaultBucket      = "iptv-epg-bucket"
$DefaultPublicUrl   = "https://pub-c1d62a5a7f694bbcbda73acbd19bf04c.r2.dev"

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
  "User-Agent"           = "pwsh-r2-epg-cloud-sync/1.6"
}

function Get-SgtNow {
  foreach ($tzId in @("Asia/Singapore", "Singapore Standard Time")) {
    try {
      $tz = [TimeZoneInfo]::FindSystemTimeZoneById($tzId)
      return [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $tz)
    } catch {}
  }
  [DateTime]::UtcNow.AddHours(8)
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
  [void]$req.Headers.TryAddWithoutValidation("User-Agent", "pwsh-r2-sni/1.6")

  try {
    $task = $httpClient.SendAsync($req)
    while (-not $task.IsCompleted) { Start-Sleep -Milliseconds 250 }
    $resp = $task.GetAwaiter().GetResult()
    try {
      if (-not $resp.IsSuccessStatusCode) {
        $errBody = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        throw "R2 PUT failed ($([int]$resp.StatusCode) $($resp.ReasonPhrase)): $errBody"
      }
    } finally {
      $resp.Dispose()
    }
  } finally {
    $req.Dispose()
    $content.Dispose()
    $httpClient.Dispose()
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
  $ids = New-Object System.Collections.Generic.List[string]
  $names = New-Object System.Collections.Generic.List[string]
  foreach ($ln in $lines) {
    if ($ln -like "#EXTINF:*") {
      $tid = if ($ln -match 'tvg-id="([^"]+)"') { $matches[1] } else { "ch-$($ids.Count + 1)" }
      $ci = $ln.LastIndexOf(',')
      $nm = if ($ci -ge 0 -and $ci + 1 -lt $ln.Length) { $ln.Substring($ci + 1).Trim() } else { $tid }
      [void]$ids.Add($tid); [void]$names.Add($nm)
    }
  }
  if ($ids.Count -lt 1) { throw "Zero channels found in playlist." }

  $step = "audit_build_epg_in_memory"
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('<?xml version="1.0" encoding="UTF-8"?>')
  [void]$sb.AppendLine('<tv generator-info-name="Cloud-Memory-EPG">')
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $eId = [System.Security.SecurityElement]::Escape($ids[$i])
    $eNm = [System.Security.SecurityElement]::Escape($names[$i])
    [void]$sb.AppendLine("  <channel id=`"$eId`"><display-name lang=`"en`">$eNm</display-name></channel>")
  }
  $sgt = Get-SgtNow
  $slots = [Math]::Max(1, [int]($TargetHours))
  for ($i = 0; $i -lt $ids.Count; $i++) {
    $eId = [System.Security.SecurityElement]::Escape($ids[$i])
    $eNm = [System.Security.SecurityElement]::Escape($names[$i])
    for ($s = 0; $s -lt $slots; $s++) {
      $st = $sgt.AddHours($s); $sp = $st.AddHours(1)
      $eTt = [System.Security.SecurityElement]::Escape("$eNm - Hour $($s + 1)")
      [void]$sb.AppendLine("  <programme start=`"$($st.ToString('yyyyMMddHHmmss')) +0800`" stop=`"$($sp.ToString('yyyyMMddHHmmss')) +0800`" channel=`"$eId`"><title lang=`"en`">$eTt</title></programme>")
    }
  }
  [void]$sb.AppendLine('</tv>')
  $epgBytes = $Utf8NoBom.GetBytes($sb.ToString())
  $sb.Clear() | Out-Null

  $epgGB = $epgBytes.Length / 1GB
  $estA = [Math]::Max(1, [int][Math]::Ceiling($epgBytes.Length / 100MB) * 2)
  if ($epgGB -gt $MaxR2StorageGB) { throw "R2 storage cap ($MaxR2StorageGB GB) exceeded: $([Math]::Round($epgGB,2)) GB." }
  if ($estA -gt $MaxR2ClassAPerRun) { throw "R2 Class A per-run cap ($MaxR2ClassAPerRun) exceeded: $estA." }

  $epgUrl = "$R2PublicBaseUrl/merged_epg.xml"
  $hdrLine = "#EXTM3U url-tvg=`"$epgUrl`" x-tvg-url=`"$epgUrl`""
  if ($lines[0] -like "#EXTM3U*") { $lines[0] = $hdrLine } else { $lines = @($hdrLine) + $lines }
  $m3uBytes = $Utf8NoBom.GetBytes((($lines -join "`n") + "`n"))
  $m3uMB = $m3uBytes.Length / 1MB
  if ($m3uMB -gt $MaxGitHubBlobMB) { throw "GitHub blob cap ($MaxGitHubBlobMB MB) exceeded: $([Math]::Round($m3uMB,2)) MB." }

  $step = "push_epg_r2"
  Invoke-R2PutBytes -Key "merged_epg.xml" -Bytes $epgBytes -ContentType "application/xml; charset=utf-8"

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
    message = "chore(epg): add R2_TARGET_AUDIT log & keep S3 PUT in memory"
    tree    = $tSha
    parents = @($preM)
  } | ConvertTo-Json -Depth 4 -Compress) -TimeoutSec 60).sha

  Set-Branch -B $Branch -S $nSha
  Set-Branch -B $MasterBackupBranch -S $nSha
  $tgState = Try-Tag -T $MasterBackupTag -S $nSha

  $step = "post_verify"
  Start-Sleep -Seconds 3
  $chk = [string](Invoke-RestMethod -Method Get -Uri "https://raw.githubusercontent.com/$Repo/$Branch/merged_playlist.m3u" -TimeoutSec 60)
  if ($chk -notlike "*x-tvg-url=`"$epgUrl`"*") { throw "Post-push check failed on merged_playlist.m3u." }

  $pushed = $true
  Write-Output "R2_CLOUD_SYNC_OK -> Hours: ${TargetHours}h | Channels: $($ids.Count) | R2_GB: $([Math]::Round($epgGB,3))/$MaxR2StorageGB | M3U_MB: $([Math]::Round($m3uMB,2))/$MaxGitHubBlobMB | Head: $($nSha.Substring(0,7)) | Tag: $tgState"
} catch {
  $fullErr = Get-FullErrorChain $_
  if (-not $pushed) { Invoke-Rollback -M $preM -Bk $preBk -Tg $preTg -Err "[$step] $fullErr" }
  throw
} finally {
  $epgBytes = $null; $m3uBytes = $null; $GhHeaders = $null
  [GC]::Collect()
}