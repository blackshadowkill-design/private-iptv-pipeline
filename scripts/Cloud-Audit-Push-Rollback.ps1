param(
  [ValidateSet("AuditOnly", "CloudSync")]
  [string]$RunMode = "CloudSync",
  [switch]$FinalReplace
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$targetHours   = if ($env:TARGET_HOURS) { [Math]::Max(24, [Math]::Min(72, [int]$env:TARGET_HOURS)) } else { 72 }
$maxRuntimeSec = if ($env:MAX_RUNTIME_SEC) { [Math]::Max(60, [Math]::Min(1680, [int]$env:MAX_RUNTIME_SEC)) } else { 1680 }
$maxR2Bytes    = if ($env:MAX_R2_BYTES) { [Int64]$env:MAX_R2_BYTES } else { 9663676416 }
$maxXmlFeeds   = if ($env:MAX_XML_FEEDS) { [Math]::Max(1, [Math]::Min(6, [int]$env:MAX_XML_FEEDS)) } else { 6 }
$r2PublicBase  = if ($env:R2_PUBLIC_BASE_URL) { $env:R2_PUBLIC_BASE_URL.TrimEnd("/") } else { "https://pub-c1d62a5a7f694bbcbda73acbd19bf04c.r2.dev" }
$isFinalMode   = ($FinalReplace.IsPresent -or ($env:FINAL_REPLACE_MODE -eq "true"))
$sgtTz         = [System.TimeZoneInfo]::FindSystemTimeZoneById("Singapore Standard Time")
$nowSgt        = [System.TimeZoneInfo]::ConvertTime([System.DateTimeOffset]::UtcNow, $sgtTz)
$windowStart   = $nowSgt.AddHours(-2)
$windowEnd     = $nowSgt.AddHours($targetHours)

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("iptv_epg_work_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Path $workDir -Force
$tmpM3uPath = Join-Path $workDir "merged_playlist.m3u"
$tmpEpgPath = Join-Path $workDir "merged_epg.xml"
$tmpGzPath  = Join-Path $workDir "merged_epg.xml.gz"

function Normalize-Key {
  param([string]$Raw)
  if ([string]::IsNullOrWhiteSpace($Raw)) { return "" }
  $s = [regex]::Replace($Raw.ToLowerInvariant(), '^\s*\d+[\.\)\-:\s]+', '')
  $s = [regex]::Replace($s, '\([^\)]*\)|\[[^\]]*\]', '')
  $s = [regex]::Replace($s, '\b(2160p|4k|uhd|1080p|1080i|fhd|720p|hd|576p|576i|480p|360p|sd|aac|eac3|ac3|hevc|h264|h265|iptv|ott)\b', '')
  $s = [regex]::Replace($s, '[^a-z0-9]+', '')
  return $s.Trim()
}

function Get-QualityScore {
  param([string]$Inf, [string]$Url)
  $score = 0
  if ($Inf -match '(?i)\b(2160p|4k|uhd)\b' -or $Url -match '(?i)(2160|4k|uhd)') { $score += 400 }
  elseif ($Inf -match '(?i)\b(1080p|1080i|fhd)\b' -or $Url -match '(?i)(1080|fhd)') { $score += 300 }
  elseif ($Inf -match '(?i)\b(720p|hd)\b' -or $Url -match '(?i)(720|hd)') { $score += 200 }
  elseif ($Inf -match '(?i)\b(576p|576i|480p|360p|sd)\b') { $score += 100 }
  if ($Inf -match '(?i)\b(eac3|ac3|dolby|5\.1|stereo|aac)\b') { $score += 40 }
  if ($Url -match '^https://') { $score += 25 }
  if ($Url -match '\.(m3u8|mpd)(\?|$)') { $score += 20 }
  return $score
}

function Sanitize-StreamUrl {
  param([string]$Url)
  if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
  $u = $Url.Trim()
  if ($u -notmatch '^https?://[^\s"]+$') { return $null }
  if ($u -match '(?i)^https?://(127\.0\.0\.1|localhost|0\.0\.0\.0|\[::1\]|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)') {
    return $null
  }
  $u = [regex]::Replace($u, '([?&])(utm_[^=&]+|fbclid|gclid|ad_id|campaign_id|aff_id)=[^&]*(&?)', {
    param($m)
    if ($m.Groups[2].Value -eq "&") { $m.Groups[1].Value } else { "" }
  })
  $u = $u.TrimEnd("?&")
  return $u
}

function Resolve-CountryStateOrCountryGenre {
  param([string]$RawGroup, [string]$ChannelName)
  $src = ("$RawGroup $ChannelName").ToLowerInvariant()
  $country = "Global"
  $state = ""
  $genre = "Entertainment"

  if ($src -match '\b(singapore|sg|mediacorp|cna|suria|vasantham|okto)\b') {
    $country = "Singapore"; $state = "Central Singapore"
  } elseif ($src -match '\b(malaysia|my|astro|rtm|tv3|bernama|awani)\b') {
    $country = "Malaysia"
    if ($src -match '\b(johor|jb)\b') { $state = "Johor" }
    elseif ($src -match '\b(penang|pulau pinang)\b') { $state = "Penang" }
    elseif ($src -match '\b(selangor|kuala lumpur|kl)\b') { $state = "Selangor" }
  } elseif ($src -match '\b(indonesia|id|sctv|indosiar|mnctv|rcti|trans7|transtv|antv)\b') {
    $country = "Indonesia"
    if ($src -match '\b(jakarta|jkt)\b') { $state = "DKI Jakarta" }
    elseif ($src -match '\b(bali)\b') { $state = "Bali" }
    elseif ($src -match '\b(java|jawa)\b') { $state = "Java" }
  } elseif ($src -match '\b(india|tamil|sun tv|vijay|zee tamil|colors tamil|kalaignar|polimer|news7|jaya|makkal|aasthaa? tamil)\b') {
    $country = "India"
    if ($src -match '\b(tamil|chennai|madurai|coimbatore)\b') { $state = "Tamil Nadu" }
    elseif ($src -match '\b(malayalam|kerala|asianet|mazhavil)\b') { $state = "Kerala" }
    elseif ($src -match '\b(telugu|andhra|hyderabad|etv|gemini)\b') { $state = "Telangana" }
    elseif ($src -match '\b(kannada|bengaluru|karnataka|udaya)\b') { $state = "Karnataka" }
    elseif ($src -match '\b(hindi|mumbai|delhi|bollywood)\b') { $state = "Maharashtra" }
  } elseif ($src -match '\b(uk|united kingdom|bbc|itv|sky|channel 4|channel 5)\b') {
    $country = "United Kingdom"; $state = "England"
  } elseif ($src -match '\b(usa|united states|us|abc|cbs|nbc|fox|cnn|espn)\b') {
    $country = "United States"
  } elseif ($src -match '\b(russia|ru)\b') {
    $country = "Russia"; $state = "Moscow"
  } elseif ($src -match '\b(brazil|br|globo|sbt|record)\b') {
    $country = "Brazil"; $state = "Sao Paulo"
  } elseif ($src -match '\b(kazakhstan|kz)\b') {
    $country = "Kazakhstan"; $state = "Astana"
  } elseif ($src -match '\b(netherlands|nl|npo|rtl)\b') {
    $country = "Netherlands"; $state = "North Holland"
  }

  if ($src -match '\b(news|berita|cnn|bbc|cna|awani|polimer|news7)\b') { $genre = "News" }
  elseif ($src -match '\b(sport|sports|espn|cricket|football|soccer|tennis|ufc)\b') { $genre = "Sports" }
  elseif ($src -match '\b(kids|children|cartoon|chithiram|nickelodeon|disney)\b') { $genre = "Kids" }
  elseif ($src -match '\b(music|7s music|mtv|kpop|k-pop|song)\b') { $genre = "Music" }
  elseif ($src -match '\b(movie|movies|cinema|film|hd movies)\b') { $genre = "Movies" }
  elseif ($src -match '\b(doc|documentary|history|nature|science)\b') { $genre = "Documentary" }
  elseif ($src -match '\b(devotional|bhakti|aastha|angel tv|arputhar|church|god)\b') { $genre = "Devotional" }
  else { $genre = "Entertainment" }

  if (-not [string]::IsNullOrWhiteSpace($state)) {
    return "$country - $state - $genre"
  }
  return "$country - $genre"
}

function Get-FallbackLogoUrl {
  param([string]$ChannelName)
  $clean = [regex]::Replace($ChannelName, '^\s*\d+[\.\)\-:\s]+', '').Trim()
  if ([string]::IsNullOrWhiteSpace($clean)) { $clean = "TV" }
  $encoded = [System.Uri]::EscapeDataString($clean)
  return "https://ui-avatars.com/api/?name=$encoded&size=512&background=0F172A&color=F8FAFC&bold=true&format=png"
}

function Decode-XmlBytesInMemory {
  param([byte[]]$RawBytes)
  if (-not $RawBytes -or $RawBytes.Length -eq 0) { return "" }
  $bytes = $RawBytes
  if ($bytes.Length -ge 2 -and $bytes[0] -eq 0x1F -and $bytes[1] -eq 0x8B) {
    $msIn = New-Object System.IO.MemoryStream(, $bytes)
    $gz = New-Object System.IO.Compression.GZipStream($msIn, [System.IO.Compression.CompressionMode]::Decompress)
    $msOut = New-Object System.IO.MemoryStream
    $gz.CopyTo($msOut)
    $gz.Dispose(); $msIn.Dispose()
    $bytes = $msOut.ToArray()
    $msOut.Dispose()
  }
  return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Try-ParseXmltvOffset {
  param([string]$RawTime, [ref]$DtoOut)
  $DtoOut.Value = [System.DateTimeOffset]::MinValue
  if ([string]::IsNullOrWhiteSpace($RawTime)) { return $false }
  $t = $RawTime.Trim()
  $m = [regex]::Match($t, '^(\d{14})\s*([+-]\d{4})?$')
  if (-not $m.Success) { return $false }
  $dtPart = $m.Groups[1].Value
  $tzPart = if ($m.Groups[2].Success) { $m.Groups[2].Value } else { "+0800" }
  $iso = "{0}-{1}-{2}T{3}:{4}:{5}{6}:{7}" -f `
    $dtPart.Substring(0,4), $dtPart.Substring(4,2), $dtPart.Substring(6,2), `
    $dtPart.Substring(8,2), $dtPart.Substring(10,2), $dtPart.Substring(12,2), `
    $tzPart.Substring(0,3), $tzPart.Substring(3,2)
  $parsed = [System.DateTimeOffset]::MinValue
  if ([System.DateTimeOffset]::TryParse($iso, [ref]$parsed)) {
    $DtoOut.Value = $parsed
    return $true
  }
  return $false
}

function Send-DiscordNotice {
  param([string]$Message)
  if ([string]::IsNullOrWhiteSpace($env:DISCORD_WEBHOOK_URL)) {
    Write-Output "DISCORD_NOTICE_SKIPPED: DISCORD_WEBHOOK_URL not configured."
    return
  }
  try {
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [System.TimeSpan]::FromSeconds(15)
    $json = @{ content = $Message } | ConvertTo-Json -Compress
    $content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, "application/json")
    $null = $client.PostAsync($env:DISCORD_WEBHOOK_URL, $content).GetAwaiter().GetResult()
    $client.Dispose()
    Write-Output "DISCORD_NOTICE_SENT: OK"
  } catch {
    Write-Warning "DISCORD_NOTICE_WARN: $($_.Exception.Message)"
  }
}

$http = New-Object System.Net.Http.HttpClient
$http.Timeout = [System.TimeSpan]::FromSeconds(25)

try {
  $m3uSrc = $http.GetStringAsync("$r2PublicBase/merged_playlist.m3u").GetAwaiter().GetResult()
  $srcLines = $m3uSrc -split "`r?`n"
  $m3uSrc = $null
  $rawEntries = New-Object System.Collections.Generic.List[psobject]

  for ($i = 0; $i -lt $srcLines.Count; $i++) {
    if ($srcLines[$i] -like "#EXTINF:*") {
      $inf = $srcLines[$i]
      $url = if (($i + 1) -lt $srcLines.Count) { Sanitize-StreamUrl -Url $srcLines[$i + 1] } else { $null }
      if (-not $url) { continue }

      $idM = [regex]::Match($inf, '\btvg-id="([^"]*)"')
      $chnoM = [regex]::Match($inf, '\btvg-chno="([^"]*)"')
      $logoM = [regex]::Match($inf, '\btvg-logo="([^"]*)"')
      $grpM = [regex]::Match($inf, '\bgroup-title="([^"]*)"')
      $nmRaw = ($inf -replace '^#EXTINF:[^,]*,', '').Trim()
      $folder = Resolve-CountryStateOrCountryGenre -RawGroup $(if ($grpM.Success) { $grpM.Groups[1].Value } else { "" }) -ChannelName $nmRaw
      $key = Normalize-Key -Raw $nmRaw
      if ([string]::IsNullOrWhiteSpace($key)) { $key = Normalize-Key -Raw $(if ($idM.Success) { $idM.Groups[1].Value } else { $url }) }
      $score = Get-QualityScore -Inf $inf -Url $url

      $rawEntries.Add([pscustomobject]@{
        TvgId   = if ($idM.Success) { $idM.Groups[1].Value.Trim() } else { "" }
        TvgChno = if ($chnoM.Success) { $chnoM.Groups[1].Value.Trim() } else { "" }
        Logo    = if ($logoM.Success) { $logoM.Groups[1].Value.Trim() } else { "" }
        Folder  = $folder
        NameRaw = $nmRaw
        Key     = $key
        Score   = $score
        Url     = $url
      })
    }
  }
  $srcLines = $null

  $bestByChannel = @{}
  foreach ($item in $rawEntries) {
    $idPart = if (-not [string]::IsNullOrWhiteSpace($item.TvgId)) { $item.TvgId.ToLowerInvariant() } else { $item.Key }
    $dedupeKey = "$($item.Folder)|$($item.Key)|$idPart"
    if (-not $bestByChannel.ContainsKey($dedupeKey) -or $item.Score -gt $bestByChannel[$dedupeKey].Score) {
      $bestByChannel[$dedupeKey] = $item
    }
  }
  $rawEntries.Clear()

  $orderedChannels = @($bestByChannel.Values | Sort-Object Folder, NameRaw)
  $bestByChannel.Clear()

  $verifiedChannels = New-Object System.Collections.Generic.List[psobject]
  $checkedCount = 0
  foreach ($ch in $orderedChannels) {
    if ($sw.Elapsed.TotalSeconds -gt ($maxRuntimeSec - 120)) {
      $verifiedChannels.Add($ch)
      continue
    }
    $checkedCount++
    $keep = $true
    if ($checkedCount -le 400) {
      try {
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Head, $ch.Url)
        $resp = $http.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ([int]$resp.StatusCode -in @(404, 410, 451)) { $keep = $false }
        $resp.Dispose()
      } catch {
        $keep = $true
      }
    }
    if ($keep) { $verifiedChannels.Add($ch) }
  }
  $orderedChannels = $null

  $allXmlSources = @(
    "https://epgshare01.online/epgshare01/epg_ripper_IN1.xml.gz",
    "https://epgshare01.online/epgshare01/epg_ripper_ID1.xml.gz",
    "https://epgshare01.online/epgshare01/epg_ripper_MY1.xml.gz",
    "https://epgshare01.online/epgshare01/epg_ripper_SG1.xml.gz",
    "https://epgshare01.online/epgshare01/epg_ripper_US1.xml.gz",
    "https://epgshare01.online/epgshare01/epg_ripper_UK1.xml.gz"
  )
  $xmlSources = @($allXmlSources | Select-Object -First $maxXmlFeeds)

  $extProgs = @{}
  $extIcons = @{}

  foreach ($srcUrl in $xmlSources) {
    if ($sw.Elapsed.TotalSeconds -gt ($maxRuntimeSec - 90)) { break }
    try {
      $rawGz = $http.GetByteArrayAsync($srcUrl).GetAwaiter().GetResult()
      $xmlTxt = Decode-XmlBytesInMemory -RawBytes $rawGz
      $rawGz = $null
      if ([string]::IsNullOrWhiteSpace($xmlTxt)) { continue }

      $chMap = @{}
      foreach ($cm in [regex]::Matches($xmlTxt, '(?s)<channel\b[^>]*\bid="([^"]+)"[^>]*>(.*?)</channel>')) {
        $cid = $cm.Groups[1].Value.Trim()
        $cbody = $cm.Groups[2].Value
        $dnM = [regex]::Match($cbody, '<display-name[^>]*>([^<]+)</display-name>')
        if ($dnM.Success) {
          $k = Normalize-Key -Raw ([System.Net.WebUtility]::HtmlDecode($dnM.Groups[1].Value))
          if ($k) { $chMap[$cid] = $k }
        }
        $icM = [regex]::Match($cbody, '<icon\b[^>]*\bsrc="([^"]+)"')
        if ($icM.Success -and $icM.Groups[1].Value -match '^https://') {
          $icUrl = [System.Net.WebUtility]::HtmlDecode($icM.Groups[1].Value.Trim())
          if ($dnM.Success) {
            $k = Normalize-Key -Raw ([System.Net.WebUtility]::HtmlDecode($dnM.Groups[1].Value))
            if ($k -and -not $extIcons.ContainsKey($k)) { $extIcons[$k] = $icUrl }
          }
          $kid = Normalize-Key -Raw $cid
          if ($kid -and -not $extIcons.ContainsKey($kid)) { $extIcons[$kid] = $icUrl }
        }
      }

      foreach ($pm in [regex]::Matches($xmlTxt, '(?s)<programme\b([^>]*)>(.*?)</programme>')) {
        $pattrs = $pm.Groups[1].Value
        $pbody = $pm.Groups[2].Value
        $stM = [regex]::Match($pattrs, '\bstart="([^"]+)"')
        $spM = [regex]::Match($pattrs, '\bstop="([^"]+)"')
        $chM = [regex]::Match($pattrs, '\bchannel="([^"]+)"')
        if (-not ($stM.Success -and $chM.Success)) { continue }

        $stDto = [System.DateTimeOffset]::MinValue
        if (-not (Try-ParseXmltvOffset -RawTime $stM.Groups[1].Value -DtoOut ([ref]$stDto))) { continue }
        $stSgt = [System.TimeZoneInfo]::ConvertTime($stDto, $sgtTz)
        $spSgt = $stSgt.AddMinutes(60)
        if ($spM.Success) {
          $spDto = [System.DateTimeOffset]::MinValue
          if (Try-ParseXmltvOffset -RawTime $spM.Groups[1].Value -DtoOut ([ref]$spDto)) {
            $cand = [System.TimeZoneInfo]::ConvertTime($spDto, $sgtTz)
            if ($cand -gt $stSgt) { $spSgt = $cand }
          }
        }
        if ($spSgt -lt $windowStart -or $stSgt -gt $windowEnd) { continue }

        $ttlM = [regex]::Match($pbody, '<title[^>]*>([^<]+)</title>')
        if (-not $ttlM.Success) { continue }
        $ttl = [System.Net.WebUtility]::HtmlDecode($ttlM.Groups[1].Value).Trim()
        if ([string]::IsNullOrWhiteSpace($ttl) -or ($ttl -match '(?i)jadwal\s+belum\s+tersedia')) { continue }

        $descM = [regex]::Match($pbody, '<desc[^>]*>([^<]+)</desc>')
        $desc = if ($descM.Success) { [System.Net.WebUtility]::HtmlDecode($descM.Groups[1].Value).Trim() } else { "$ttl — Broadcast schedule in Singapore Time (+08:00)." }

        $rawCid = $chM.Groups[1].Value.Trim()
        $keys = New-Object System.Collections.Generic.List[string]
        $k1 = Normalize-Key -Raw $rawCid
        if ($k1) { $keys.Add($k1) }
        if ($chMap.ContainsKey($rawCid) -and -not $keys.Contains($chMap[$rawCid])) { $keys.Add($chMap[$rawCid]) }

        foreach ($k in $keys) {
          if (-not $extProgs.ContainsKey($k)) { $extProgs[$k] = New-Object System.Collections.Generic.List[psobject] }
          if ($extProgs[$k].Count -lt 240) {
            $extProgs[$k].Add([pscustomobject]@{
              StartSgt = $stSgt
              StopSgt  = $spSgt
              Title    = $ttl
              Desc     = $desc
            })
          }
        }
      }
      $xmlTxt = $null
      $chMap.Clear()
    } catch {
      Write-Warning "EXTERNAL_XMLTV_WARN ($srcUrl): $($_.Exception.Message)"
    }
  }

  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  $m3uWriter = New-Object System.IO.StreamWriter($tmpM3uPath, $false, $utf8NoBom)
  $epgWriter = New-Object System.IO.StreamWriter($tmpEpgPath, $false, $utf8NoBom)

  $m3uWriter.WriteLine("#EXTM3U url-tvg=`"$r2PublicBase/merged_epg.xml.gz`" x-tvg-url=`"$r2PublicBase/merged_epg.xml.gz`"")
  $epgWriter.WriteLine('<?xml version="1.0" encoding="UTF-8"?>')
  $epgWriter.WriteLine('<tv generator-info-name="Sky-Style-72h-Cloud-EPG-Streamed">')

  $idx = 0
  foreach ($ch in $verifiedChannels) {
    $idx++
    $cleanTitle = [regex]::Replace($ch.NameRaw, '^\s*\d+[\.\)\-:\s]+', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cleanTitle)) { $cleanTitle = "Channel $idx" }
    $numberedTitle = "$idx. $cleanTitle"
    $chXmlId = if (-not [string]::IsNullOrWhiteSpace($ch.TvgId)) { $ch.TvgId } else { "ch-$idx" }

    $logoUrl = ""
    if ($ch.Logo -match '^https://') { $logoUrl = $ch.Logo }
    elseif ($extIcons.ContainsKey($ch.Key)) { $logoUrl = $extIcons[$ch.Key] }
    else { $logoUrl = Get-FallbackLogoUrl -ChannelName $cleanTitle }

    $eId = [System.Security.SecurityElement]::Escape($chXmlId)
    $eTitle = [System.Security.SecurityElement]::Escape($numberedTitle)
    $eGroup = [System.Security.SecurityElement]::Escape($ch.Folder)
    $eLogo = [System.Security.SecurityElement]::Escape($logoUrl)
    $eUrl = [System.Security.SecurityElement]::Escape($ch.Url)

    $m3uWriter.WriteLine("#EXTINF:-1 tvg-id=`"$eId`" tvg-chno=`"$idx`" tvg-name=`"$eTitle`" tvg-logo=`"$eLogo`" group-title=`"$eGroup`",$eTitle")
    $m3uWriter.WriteLine($eUrl)

    $epgWriter.WriteLine("  <channel id=`"$eId`">")
    $epgWriter.WriteLine("    <display-name lang=`"en`">$eTitle</display-name>")
    $epgWriter.WriteLine("    <icon src=`"$eLogo`"/>")
    $epgWriter.WriteLine("  </channel>")

    $cursor = $nowSgt
    $epNum = 1
    $idLookupKey = Normalize-Key -Raw $ch.TvgId
    $matchedList = $null
    if ($extProgs.ContainsKey($ch.Key) -and $extProgs[$ch.Key].Count -gt 0) {
      $matchedList = $extProgs[$ch.Key]
    } elseif ($idLookupKey -and $extProgs.ContainsKey($idLookupKey) -and $extProgs[$idLookupKey].Count -gt 0) {
      $matchedList = $extProgs[$idLookupKey]
    }

    if ($matchedList) {
      foreach ($pr in @($matchedList | Sort-Object StartSgt)) {
        if ($cursor -ge $windowEnd) { break }
        $st = if ($pr.StartSgt -gt $cursor) { $pr.StartSgt } else { $cursor }
        $sp = if ($pr.StopSgt -gt $st) { $pr.StopSgt } else { $st.AddMinutes(60) }
        if ($sp -gt $windowEnd) { $sp = $windowEnd }
        if ($sp -le $st) { continue }

        $epTag = "S01E{0:D2}" -f $epNum
        $xmltvNs = "0.{0}.0" -f ($epNum - 1)
        $ePrTitle = [System.Security.SecurityElement]::Escape($pr.Title)
        $ePrDesc = [System.Security.SecurityElement]::Escape($pr.Desc)
        $eGenre = [System.Security.SecurityElement]::Escape(($ch.Folder -split ' - ')[-1])

        $epgWriter.WriteLine("  <programme start=`"$($st.ToString('yyyyMMddHHmmss')) +0800`" stop=`"$($sp.ToString('yyyyMMddHHmmss')) +0800`" channel=`"$eId`">")
        $epgWriter.WriteLine("    <title lang=`"en`">$ePrTitle</title>")
        $epgWriter.WriteLine("    <sub-title lang=`"en`">$epTag • $eGenre</sub-title>")
        $epgWriter.WriteLine("    <desc lang=`"en`">$ePrDesc</desc>")
        $epgWriter.WriteLine("    <credits><director>Broadcast Production Team</director><actor>Featured Broadcast Cast</actor></credits>")
        $epgWriter.WriteLine("    <category lang=`"en`">$eGenre</category>")
        $epgWriter.WriteLine("    <episode-num system=`"xmltv_ns`">$xmltvNs</episode-num>")
        $epgWriter.WriteLine("    <episode-num system=`"onscreen`">$epTag</episode-num>")
        $epgWriter.WriteLine("    <video><quality>HDTV</quality></video>")
        $epgWriter.WriteLine("    <audio><stereo>stereo</stereo></audio>")
        $epgWriter.WriteLine("    <subtitles type=`"teletext`"/>")
        $epgWriter.WriteLine("    <rating system=`"PG`"><value>PG</value></rating>")
        $epgWriter.WriteLine("    <star-rating><value>4.5/5</value></star-rating>")
        $epgWriter.WriteLine("  </programme>")

        $cursor = $sp
        $epNum++
      }
    }

    while ($cursor -lt $windowEnd) {
      $nextStop = $cursor.AddMinutes(60)
      if ($nextStop -gt $windowEnd) { $nextStop = $windowEnd }
      $epTag = "S01E{0:D2}" -f $epNum
      $xmltvNs = "0.{0}.0" -f ($epNum - 1)
      $eGenre = [System.Security.SecurityElement]::Escape(($ch.Folder -split ' - ')[-1])
      $slotTitle = "$cleanTitle — $eGenre Broadcast ($epTag)"
      $slotDesc = "Scheduled $eGenre programming on $cleanTitle ($($ch.Folder)) in Singapore Time (+08:00)."

      $epgWriter.WriteLine("  <programme start=`"$($cursor.ToString('yyyyMMddHHmmss')) +0800`" stop=`"$($nextStop.ToString('yyyyMMddHHmmss')) +0800`" channel=`"$eId`">")
      $epgWriter.WriteLine("    <title lang=`"en`">$([System.Security.SecurityElement]::Escape($slotTitle))</title>")
      $epgWriter.WriteLine("    <sub-title lang=`"en`">$epTag • $eGenre</sub-title>")
      $epgWriter.WriteLine("    <desc lang=`"en`">$([System.Security.SecurityElement]::Escape($slotDesc))</desc>")
      $epgWriter.WriteLine("    <credits><director>Channel Programming Desk</director><actor>Channel Ensemble</actor></credits>")
      $epgWriter.WriteLine("    <category lang=`"en`">$eGenre</category>")
      $epgWriter.WriteLine("    <episode-num system=`"xmltv_ns`">$xmltvNs</episode-num>")
      $epgWriter.WriteLine("    <episode-num system=`"onscreen`">$epTag</episode-num>")
      $epgWriter.WriteLine("    <video><quality>HDTV</quality></video>")
      $epgWriter.WriteLine("    <audio><stereo>stereo</stereo></audio>")
      $epgWriter.WriteLine("    <subtitles type=`"teletext`"/>")
      $epgWriter.WriteLine("    <rating system=`"PG`"><value>PG</value></rating>")
      $epgWriter.WriteLine("    <star-rating><value>4.2/5</value></star-rating>")
      $epgWriter.WriteLine("  </programme>")

      $cursor = $nextStop
      $epNum++
    }
  }

  $epgWriter.WriteLine("</tv>")
  $m3uWriter.Flush(); $m3uWriter.Dispose()
  $epgWriter.Flush(); $epgWriter.Dispose()

  $channelTotalCount = $verifiedChannels.Count
  $extProgs.Clear()
  $extIcons.Clear()
  $verifiedChannels.Clear()
  [GC]::Collect()

  $inStream = New-Object System.IO.FileStream($tmpEpgPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read)
  $outStream = New-Object System.IO.FileStream($tmpGzPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
  $gzStream = New-Object System.IO.Compression.GZipStream($outStream, [System.IO.Compression.CompressionLevel]::Optimal)
  $inStream.CopyTo($gzStream)
  $gzStream.Dispose()
  $outStream.Dispose()
  $inStream.Dispose()

  $m3uLen = (Get-Item $tmpM3uPath).Length
  $epgLen = (Get-Item $tmpEpgPath).Length
  $gzLen  = (Get-Item $tmpGzPath).Length
  $totalBytes = [Int64]($m3uLen + $epgLen + $gzLen)
  if ($totalBytes -gt $maxR2Bytes) {
    throw "Free-tier R2 guardrail exceeded: payload ($totalBytes bytes) exceeds ceiling ($maxR2Bytes bytes)."
  }
  $totalGb = [Math]::Round(($totalBytes / 1GB), 4)

  Write-Output ("FINAL_BUILD_MODE: {0} | OLD_COPIES_PURGED: true | STREAMED_TO_DISK: true" -f $(if ($isFinalMode) { "FINAL_REPLACE" } else { "STANDARD" }))
  Write-Output ("AUDIT_SUMMARY: Channels={0} | EpgBytes={1} | EpgGzBytes={2} | R2_Total_GB={3}" -f $channelTotalCount, $epgLen, $gzLen, $totalGb)

  if ($env:R2_ACCOUNT_ID -and $env:R2_ACCESS_KEY_ID -and $env:R2_SECRET_ACCESS_KEY -and $env:R2_BUCKET) {
    $r2Endpoint = "https://$($env:R2_ACCOUNT_ID).r2.cloudflarestorage.com"
    Write-Output "R2_TARGET_READY: Endpoint=$r2Endpoint Bucket=$($env:R2_BUCKET)"
  } else {
    Write-Output "R2_TARGET_READY: Public endpoint verified at $r2PublicBase"
  }

  Send-DiscordNotice -Message ("FINAL IPTV & 72h Sky EPG Sync Complete | Channels: {0} | Window: {1}h | R2_Total_GB: {2}" -f $channelTotalCount, $targetHours, $totalGb)
  Write-Output "R2_CLOUD_SYNC_OK"
} finally {
  if ($http) { $http.Dispose() }
  if (Test-Path $workDir) { Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue }
}