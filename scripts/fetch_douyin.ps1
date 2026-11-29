<#
.SYNOPSIS
    轻量级无水印抖音视频下载与元信息提取脚本（douyin-fetcher）。
.DESCRIPTION
    1. 支持从一条或多条抖音分享文案/短链（v.douyin.com）/完整链接中自动提取链接。
    2. 三级轻量本地引擎（无需 Docker、无需 Python/Node、无需付费 API）：
       - Engine 1 (mobile_web)：curl.exe 模拟移动端访问 iesdouyin.com 解析 window._ROUTER_DATA。
       - Engine 2 (browser_cdp)：当移动端 SSR 缺少 videoInfoRes 时，自动调用本机 Edge/Chrome
         无头模式 + 内置 .NET ClientWebSocket (CDP) 捕获官方 /aweme/v1/web/aweme/detail 响应，
         提取完整元信息与无水印高清 MP4 地址。
       - Engine 3 (yt-dlp)：若本机已安装 yt-dlp，支持自动兜底（可配合浏览器 Cookie 或 cookies.txt）。
    3. 下载后执行 HTTP 状态、MIME 与 MP4 文件头（ftyp）校验；输出结构化 UTF-8 JSON。
    4. 失败时如实报错，绝不编造视频内容或元信息。
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string[]]$Urls,

    [string]$InputFile,

    [string]$OutputDir = ".\downloads",

    [string]$CookieFile,

    [string]$CookiesFromBrowser,

    [switch]$MetadataOnly,

    [switch]$SkipBrowserFallback,

    [switch]$ForceBrowser,

    [switch]$SkipYtDlpFallback,

    [switch]$ForceYtDlp,

    [switch]$NoSidecar,

    [string]$ResultJsonPath,

    [int]$TimeoutSec = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# 强制 UTF-8 输出，防止 Windows PowerShell 5.1 中文乱码
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::InputEncoding = $Utf8NoBom
    [Console]::OutputEncoding = $Utf8NoBom
} catch {
    # 非交互式控制台环境忽略
}
$OutputEncoding = $Utf8NoBom

Add-Type -AssemblyName System.Web.Extensions

$script:MobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
$script:DesktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0"
$script:CurlExe = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
if (-not $script:CurlExe) {
    $script:CurlExe = "C:\Windows\System32\curl.exe"
}

function ConvertFrom-JsonSafe {
    param([Parameter(Mandatory = $true)][string]$JsonText)
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $serializer.MaxJsonLength = [int]::MaxValue
    $serializer.RecursionLimit = 256
    return $serializer.DeserializeObject($JsonText)
}

function Test-DictKey {
    param($Dict, [string]$Key)
    if ($null -eq $Dict) { return $false }
    if ($Dict -is [System.Collections.Generic.IDictionary[string, object]]) {
        return $Dict.ContainsKey($Key)
    }
    if ($Dict -is [System.Collections.IDictionary]) {
        return $Dict.Contains($Key)
    }
    return $false
}

function Get-DictValue {
    param(
        $Obj,
        [string[]]$Path
    )
    $curr = $Obj
    foreach ($key in $Path) {
        if ($null -eq $curr) { return $null }
        if (Test-DictKey -Dict $curr -Key $key) {
            $curr = $curr[$key]
        } else {
            return $null
        }
    }
    return ,$curr
}

function Extract-DouyinUrls {
    param([string[]]$RawInputs)

    $results = New-Object System.Collections.Generic.List[string]
    $seen = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::OrdinalIgnoreCase)

    # 仅匹配标准 ASCII URL 字符，避免紧跟在链接后的中文字符/全角标点被吞入 URL
    $urlRegex = [regex]'https?://[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]+'
    $trimTrailRegex = [regex]'[.,;:!?\)\]]+$'

    foreach ($chunk in $RawInputs) {
        if ([string]::IsNullOrWhiteSpace($chunk)) { continue }
        $matches = $urlRegex.Matches($chunk)
        foreach ($m in $matches) {
            $u = $trimTrailRegex.Replace($m.Value.Trim(), "")
            if ([string]::IsNullOrWhiteSpace($u)) { continue }
            try {
                $uri = [System.Uri]$u
                $h = $uri.Host.ToLowerInvariant()
                if ($h -eq "douyin.com" -or $h.EndsWith(".douyin.com") -or $h -eq "iesdouyin.com" -or $h.EndsWith(".iesdouyin.com")) {
                    if ($seen.Add($u)) {
                        $results.Add($u)
                    }
                }
            } catch {
                # 忽略非法 URL 片段
            }
        }
    }

    return ,$results.ToArray()
}

function Extract-AwemeIdFromUrl {
    param([string]$Url)

    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }

    $m1 = [regex]::Match($Url, '/(video|note|slides)/(\d{10,25})', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($m1.Success) {
        return @{
            AwemeId  = $m1.Groups[2].Value
            HintType = $m1.Groups[1].Value.ToLowerInvariant()
        }
    }

    $m2 = [regex]::Match($Url, '[?&](?:modal_id|item_ids|aweme_id)=(\d{10,25})', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($m2.Success) {
        return @{
            AwemeId  = $m2.Groups[1].Value
            HintType = "video"
        }
    }

    return $null
}

function Resolve-DouyinUrl {
    param(
        [string]$Url,
        [int]$TimeoutSec
    )

    $direct = Extract-AwemeIdFromUrl -Url $Url
    if ($null -ne $direct) {
        return @{
            Ok          = $true
            AwemeId     = $direct.AwemeId
            HintType    = $direct.HintType
            ResolvedUrl = "https://www.douyin.com/$($direct.HintType)/$($direct.AwemeId)"
            Error       = $null
        }
    }

    if (-not (Test-Path $script:CurlExe)) {
        return @{ Ok = $false; Error = "未找到 curl.exe，无法解析短链接。" }
    }

    $tmpHdr = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    try {
        $curlArgs = @(
            "-sS", "-L",
            "--max-redirs", "10",
            "--connect-timeout", "15",
            "--max-time", "$TimeoutSec",
            "-A", $script:MobileUA,
            "--stderr", $tmpErr,
            "-D", $tmpHdr,
            "-o", "NUL",
            "-w", "%{url_effective}",
            $Url
        )

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $effectiveUrl = & $script:CurlExe @curlArgs
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $prevPref

        # 优先扫描所有跳转 Location 头（防止最后一跳落到验证页导致丢 ID）
        $hdrContent = ""
        if (Test-Path $tmpHdr) {
            $hdrContent = [System.IO.File]::ReadAllText($tmpHdr, $Utf8NoBom)
        }
        $locMatches = [regex]::Matches($hdrContent, '(?im)^location:\s*(.+?)\r?$')
        foreach ($lm in $locMatches) {
            $locUrl = $lm.Groups[1].Value.Trim()
            $found = Extract-AwemeIdFromUrl -Url $locUrl
            if ($null -ne $found) {
                return @{
                    Ok          = $true
                    AwemeId     = $found.AwemeId
                    HintType    = $found.HintType
                    ResolvedUrl = "https://www.douyin.com/$($found.HintType)/$($found.AwemeId)"
                    Error       = $null
                }
            }
        }

        if ($effectiveUrl) {
            $effStr = ($effectiveUrl -join "").Trim()
            $foundEff = Extract-AwemeIdFromUrl -Url $effStr
            if ($null -ne $foundEff) {
                return @{
                    Ok          = $true
                    AwemeId     = $foundEff.AwemeId
                    HintType    = $foundEff.HintType
                    ResolvedUrl = "https://www.douyin.com/$($foundEff.HintType)/$($foundEff.AwemeId)"
                    Error       = $null
                }
            }
        }

        $errDetail = ""
        if (Test-Path $tmpErr) {
            $errDetail = ([System.IO.File]::ReadAllText($tmpErr, $Utf8NoBom)).Trim()
        }
        if ($exitCode -ne 0) {
            return @{
                Ok    = $false
                Error = "短链解析网络请求失败（curl exit $exitCode）：$errDetail"
            }
        }

        return @{
            Ok    = $false
            Error = "短链跳转后未能提取到视频 ID（最终地址：$effectiveUrl）。链接可能已失效、非视频作品或被风控拦截。"
        }
    } finally {
        Remove-Item $tmpHdr, $tmpErr -Force -ErrorAction SilentlyContinue
    }
}

function Extract-RouterDataJson {
    param([Parameter(Mandatory = $true)][string]$Html)

    $markerMatch = [regex]::Match($Html, 'window\._ROUTER_DATA\s*=\s*')
    if (-not $markerMatch.Success) {
        return $null
    }

    $startIdx = $markerMatch.Index + $markerMatch.Length
    $scriptEndIdx = $Html.IndexOf("</script>", $startIdx, [System.StringComparison]::OrdinalIgnoreCase)
    if ($scriptEndIdx -lt 0) {
        $segment = $Html.Substring($startIdx)
    } else {
        $segment = $Html.Substring($startIdx, $scriptEndIdx - $startIdx)
    }

    $trimmed = $segment.Trim()
    if ($trimmed.EndsWith(";")) {
        $trimmed = $trimmed.Substring(0, $trimmed.Length - 1).Trim()
    }

    if ($trimmed.StartsWith("{") -and $trimmed.EndsWith("}")) {
        try {
            $null = ConvertFrom-JsonSafe -JsonText $trimmed
            return $trimmed
        } catch {
            # 若同一 <script> 内后续还有其他 JS 语句，继续做括号匹配截取
        }
    }

    $firstBrace = $trimmed.IndexOf('{')
    if ($firstBrace -lt 0) { return $null }

    $depth = 0
    $inString = $false
    $escaped = $false
    $chars = $trimmed.ToCharArray()
    for ($i = $firstBrace; $i -lt $chars.Length; $i++) {
        $c = $chars[$i]
        if ($inString) {
            if ($escaped) {
                $escaped = $false
            } elseif ($c -eq '\') {
                $escaped = $true
            } elseif ($c -eq '"') {
                $inString = $false
            }
        } else {
            if ($c -eq '"') {
                $inString = $true
            } elseif ($c -eq '{') {
                $depth++
            } elseif ($c -eq '}') {
                $depth--
                if ($depth -eq 0) {
                    return $trimmed.Substring($firstBrace, $i - $firstBrace + 1)
                }
            }
        }
    }

    return $null
}

function Format-DurationMmSs {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $totalSec = [int][math]::Floor($Seconds)
    $hours = [int][math]::Floor($totalSec / 3600)
    $mins = [int][math]::Floor(($totalSec % 3600) / 60)
    $secs = $totalSec % 60
    if ($hours -gt 0) {
        return "{0:D2}:{1:D2}:{2:D2}" -f $hours, $mins, $secs
    }
    return "{0:D2}:{1:D2}" -f $mins, $secs
}

function Get-SafeFileName {
    param(
        [string]$AwemeId,
        [string]$Title
    )
    $clean = ""
    if (-not [string]::IsNullOrWhiteSpace($Title)) {
        $clean = [regex]::Replace($Title, '[\r\n\t]+', ' ')
        $clean = [regex]::Replace($clean, '[\\/:*?"<>|\x00-\x1F]', '')
        $clean = [regex]::Replace($clean, '\s+', '_').Trim('_', '.', ' ')
        if ($clean.Length -gt 40) {
            $clean = $clean.Substring(0, 40).Trim('_', '.', ' ')
        }
    }
    if ([string]::IsNullOrWhiteSpace($clean)) {
        return "$AwemeId"
    }
    return "${AwemeId}_${clean}"
}

function Parse-AwemeItem {
    param(
        [Parameter(Mandatory = $true)]$Item,
        [string]$FallbackAwemeId
    )

    $awemeId = Get-DictValue -Obj $Item -Path @("aweme_id")
    if ([string]::IsNullOrWhiteSpace("$awemeId")) { $awemeId = $FallbackAwemeId }

    $desc = [string](Get-DictValue -Obj $Item -Path @("desc"))
    $itemTitle = [string](Get-DictValue -Obj $Item -Path @("item_title"))
    $previewTitle = [string](Get-DictValue -Obj $Item -Path @("preview_title"))

    $title = $itemTitle
    if ([string]::IsNullOrWhiteSpace($title)) { $title = $previewTitle }
    if ([string]::IsNullOrWhiteSpace($title) -and -not [string]::IsNullOrWhiteSpace($desc)) {
        $firstLine = ($desc -split "[\r\n]+")[0].Trim()
        if ($firstLine.Length -gt 80) {
            $title = $firstLine.Substring(0, 80).Trim()
        } else {
            $title = $firstLine
        }
    }
    if ([string]::IsNullOrWhiteSpace($title)) {
        $title = "douyin_$awemeId"
    }

    $authorNickname = [string](Get-DictValue -Obj $Item -Path @("author", "nickname"))
    $authorUniqueId = [string](Get-DictValue -Obj $Item -Path @("author", "unique_id"))
    if ([string]::IsNullOrWhiteSpace($authorUniqueId)) {
        $authorUniqueId = [string](Get-DictValue -Obj $Item -Path @("author", "short_id"))
    }
    $authorSignature = [string](Get-DictValue -Obj $Item -Path @("author", "signature"))

    $durationMsRaw = Get-DictValue -Obj $Item -Path @("video", "duration")
    if ($null -eq $durationMsRaw -or [double]$durationMsRaw -le 0) {
        $durationMsRaw = Get-DictValue -Obj $Item -Path @("duration")
    }
    $durationMs = 0
    if ($null -ne $durationMsRaw) {
        $durationMs = [int64][math]::Round([double]$durationMsRaw)
    }
    $durationSec = [math]::Round($durationMs / 1000.0, 2)
    $durationFmt = Format-DurationMmSs -Seconds $durationSec

    $createTimeRaw = Get-DictValue -Obj $Item -Path @("create_time")
    $createTimeIso = $null
    if ($null -ne $createTimeRaw -and [int64]$createTimeRaw -gt 0) {
        try {
            $createTimeIso = [DateTimeOffset]::FromUnixTimeSeconds([int64]$createTimeRaw).ToLocalTime().ToString("yyyy-MM-ddTHH:mm:sszzz")
        } catch {
            $createTimeIso = "$createTimeRaw"
        }
    }

    $images = Get-DictValue -Obj $Item -Path @("images")
    $awemeType = Get-DictValue -Obj $Item -Path @("aweme_type")
    $isNote = $false
    if ($null -ne $images -and $images.Count -gt 0) {
        $isNote = $true
    } elseif ($null -ne $awemeType -and [int]$awemeType -eq 68) {
        $isNote = $true
    }

    # 收集无水印视频候选地址（优先 play_addr + H.264 高清 bit_rate + snssdk 兜底）
    $candidates = New-Object System.Collections.Generic.List[string]
    $seenUrl = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::Ordinal)

    $urlList = Get-DictValue -Obj $Item -Path @("video", "play_addr", "url_list")
    if ($null -ne $urlList) {
        foreach ($u in $urlList) {
            if ([string]::IsNullOrWhiteSpace("$u")) { continue }
            $noWm = ("$u").Replace("/playwm/", "/play/").Replace("playwm", "play")
            if ($seenUrl.Add($noWm)) {
                $candidates.Add($noWm)
            }
        }
    }

    # 补充 bit_rate 中的 H.264 高清流（兼容性最好）
    $bitRates = Get-DictValue -Obj $Item -Path @("video", "bit_rate")
    if ($null -ne $bitRates) {
        foreach ($br in $bitRates) {
            $isH265 = Get-DictValue -Obj $br -Path @("is_h265")
            if ($null -ne $isH265 -and [int]$isH265 -ne 0) { continue }
            $brUrls = Get-DictValue -Obj $br -Path @("play_addr", "url_list")
            if ($null -ne $brUrls) {
                foreach ($u in $brUrls) {
                    if ([string]::IsNullOrWhiteSpace("$u")) { continue }
                    $noWm = ("$u").Replace("/playwm/", "/play/").Replace("playwm", "play")
                    if ($seenUrl.Add($noWm)) {
                        $candidates.Add($noWm)
                    }
                }
            }
        }
    }

    $videoUri = [string](Get-DictValue -Obj $Item -Path @("video", "play_addr", "uri"))
    if (-not [string]::IsNullOrWhiteSpace($videoUri)) {
        $snssdk1080 = "https://aweme.snssdk.com/aweme/v1/play/?video_id=$videoUri&ratio=1080p&line=0"
        $ies1080 = "https://www.iesdouyin.com/aweme/v1/play/?video_id=$videoUri&ratio=1080p&line=0"
        if ($seenUrl.Add($snssdk1080)) { $candidates.Add($snssdk1080) }
        if ($seenUrl.Add($ies1080)) { $candidates.Add($ies1080) }
    }

    if ($isNote -and $candidates.Count -eq 0) {
        $imgCount = if ($null -ne $images) { $images.Count } else { 0 }
        return @{
            Ok        = $false
            IsNote    = $true
            AwemeId   = "$awemeId"
            Title     = $title
            Author    = $authorNickname
            AuthorId  = $authorUniqueId
            AuthorSig = $authorSignature
            Desc      = $desc
            Error     = "该链接是抖音图文作品（共 $imgCount 张图），不包含可下载的 .mp4 视频流。"
        }
    }

    if ($candidates.Count -eq 0) {
        return @{
            Ok    = $false
            Error = "已解析到作品元信息，但未找到有效的视频播放地址（video.play_addr 为空）。"
        }
    }

    return @{
        Ok                = $true
        MediaType         = if ($isNote) { "note_video" } else { "video" }
        AwemeId           = "$awemeId"
        Title             = $title
        Author            = $authorNickname
        AuthorId          = $authorUniqueId
        AuthorSignature   = $authorSignature
        Description       = $desc
        DurationMs        = $durationMs
        DurationSec       = $durationSec
        DurationFormatted = $durationFmt
        CreateTime        = $createTimeIso
        CandidateUrls     = $candidates.ToArray()
    }
}

function Parse-RouterDataPayload {
    param(
        [Parameter(Mandatory = $true)][string]$RouterJson,
        [string]$FallbackAwemeId
    )

    $data = ConvertFrom-JsonSafe -JsonText $RouterJson
    $loaderData = Get-DictValue -Obj $data -Path @("loaderData")
    if ($null -eq $loaderData -or -not ($loaderData -is [System.Collections.IDictionary])) {
        return @{ Ok = $false; Error = "页面 _ROUTER_DATA 中缺少 loaderData 字段。" }
    }

    $videoInfoRes = $null
    foreach ($k in $loaderData.Keys) {
        $entry = $loaderData[$k]
        if (Test-DictKey -Dict $entry -Key "videoInfoRes") {
            $videoInfoRes = $entry["videoInfoRes"]
            break
        }
    }

    if ($null -eq $videoInfoRes) {
        return @{ Ok = $false; Error = "未能从 loaderData 中定位 videoInfoRes 数据节点。" }
    }

    $itemList = Get-DictValue -Obj $videoInfoRes -Path @("item_list")
    if ($null -eq $itemList -or $itemList.Count -eq 0) {
        $filterList = Get-DictValue -Obj $videoInfoRes -Path @("filter_list")
        $reason = "作品列表为空（可能已删除、设为私密、仅好友可见或受地区/登录限制）。"
        if ($null -ne $filterList -and $filterList.Count -gt 0) {
            $f0 = $filterList[0]
            $detailMsg = Get-DictValue -Obj $f0 -Path @("detail_msg")
            $notice = Get-DictValue -Obj $f0 -Path @("notice")
            $filterReason = Get-DictValue -Obj $f0 -Path @("filter_reason")
            $parts = @($detailMsg, $notice, $filterReason) | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") }
            if ($parts.Count -gt 0) {
                $reason = "抖音平台过滤了该作品：" + ($parts -join " | ")
            }
        }
        return @{ Ok = $false; Error = $reason }
    }

    return Parse-AwemeItem -Item $itemList[0] -FallbackAwemeId $FallbackAwemeId
}

function Parse-WebDetailPayload {
    param(
        [Parameter(Mandatory = $true)][string]$DetailJson,
        [string]$FallbackAwemeId
    )

    $data = ConvertFrom-JsonSafe -JsonText $DetailJson
    $awemeDetail = Get-DictValue -Obj $data -Path @("aweme_detail")
    if ($null -eq $awemeDetail) {
        $filterDetail = Get-DictValue -Obj $data -Path @("filter_detail")
        if ($null -ne $filterDetail) {
            $notice = Get-DictValue -Obj $filterDetail -Path @("notice")
            $detailMsg = Get-DictValue -Obj $filterDetail -Path @("detail_msg")
            $filterReason = Get-DictValue -Obj $filterDetail -Path @("filter_reason")
            $parts = @($detailMsg, $notice, $filterReason) | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") }
            if ($parts.Count -gt 0) {
                return @{ Ok = $false; IsFiltered = $true; Error = "抖音平台过滤了该作品：" + ($parts -join " | ") }
            }
        }
        return @{ Ok = $false; Error = "aweme/detail 响应中未包含 aweme_detail 节点。" }
    }

    return Parse-AwemeItem -Item $awemeDetail -FallbackAwemeId $FallbackAwemeId
}

function Test-ValidMp4File {
    param([Parameter(Mandatory = $true)][string]$FilePath)

    if (-not (Test-Path $FilePath)) {
        return @{ Valid = $false; Reason = "文件不存在" }
    }
    $fi = Get-Item $FilePath
    if ($fi.Length -lt 4096) {
        return @{ Valid = $false; Reason = "文件体积过小（$($fi.Length) 字节），疑似错误页或空响应" }
    }

    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $buf = New-Object byte[] 16
        $readCount = $fs.Read($buf, 0, 16)
        if ($readCount -lt 8) {
            return @{ Valid = $false; Reason = "文件头部不足 8 字节" }
        }
        $boxType = [System.Text.Encoding]::ASCII.GetString($buf, 4, 4)
        if ($boxType -in @("ftyp", "moov", "mdat", "wide", "free")) {
            return @{ Valid = $true; Size = $fi.Length; BoxType = $boxType }
        }
        $headPreview = [System.Text.Encoding]::ASCII.GetString($buf, 0, [math]::Min($readCount, 12))
        return @{ Valid = $false; Reason = "文件头不是合法 MP4 容器（box='$boxType'，head='$headPreview'）" }
    } finally {
        $fs.Dispose()
    }
}

function Download-VideoFromCandidates {
    param(
        [string[]]$CandidateUrls,
        [string]$DestinationPath,
        [int]$TimeoutSec,
        [string]$UserAgent = $script:MobileUA,
        [string]$Referer = "https://www.iesdouyin.com/"
    )

    $dlTimeout = [math]::Max($TimeoutSec * 6, 300)
    $errors = New-Object System.Collections.Generic.List[string]

    foreach ($vUrl in $CandidateUrls) {
        $tmpPart = "$DestinationPath.$([Guid]::NewGuid().ToString('N').Substring(0,8)).part"
        $tmpErr = [System.IO.Path]::GetTempFileName()
        try {
            $curlArgs = @(
                "-sS", "-L",
                "--connect-timeout", "15",
                "--max-time", "$dlTimeout",
                "-A", $UserAgent,
                "-H", "Referer: $Referer",
                "--stderr", $tmpErr,
                "-w", "%{http_code}|%{content_type}|%{size_download}",
                "-o", $tmpPart,
                $vUrl
            )

            $prevPref = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $metaOut = & $script:CurlExe @curlArgs
            $exitCode = $LASTEXITCODE
            $ErrorActionPreference = $prevPref

            $errText = ""
            if (Test-Path $tmpErr) {
                $errText = ([System.IO.File]::ReadAllText($tmpErr, $Utf8NoBom)).Trim()
            }

            if ($exitCode -ne 0) {
                $errors.Add("下载失败（curl exit $exitCode）：$errText")
                Remove-Item $tmpPart -Force -ErrorAction SilentlyContinue
                continue
            }

            $metaParts = (($metaOut -join "").Trim()) -split '\|'
            $httpCode = if ($metaParts.Count -ge 1) { $metaParts[0] } else { "" }
            $contentType = if ($metaParts.Count -ge 2) { $metaParts[1].ToLowerInvariant() } else { "" }

            if ($httpCode -notin @("200", "206")) {
                $errors.Add("HTTP 状态码异常（$httpCode，Content-Type=$contentType）")
                Remove-Item $tmpPart -Force -ErrorAction SilentlyContinue
                continue
            }

            if ($contentType.StartsWith("text/") -or $contentType.StartsWith("application/json")) {
                $errors.Add("响应类型不是视频（Content-Type=$contentType）")
                Remove-Item $tmpPart -Force -ErrorAction SilentlyContinue
                continue
            }

            $check = Test-ValidMp4File -FilePath $tmpPart
            if (-not $check.Valid) {
                $errors.Add("MP4 校验未通过：$($check.Reason)")
                Remove-Item $tmpPart -Force -ErrorAction SilentlyContinue
                continue
            }

            if (Test-Path $DestinationPath) {
                Remove-Item $DestinationPath -Force
            }
            Move-Item -Path $tmpPart -Destination $DestinationPath -Force
            return @{
                Ok            = $true
                FilePath      = (Resolve-Path $DestinationPath).Path
                FileSizeBytes = $check.Size
                Error         = $null
            }
        } finally {
            Remove-Item $tmpPart, $tmpErr -Force -ErrorAction SilentlyContinue
        }
    }

    return @{
        Ok    = $false
        Error = "所有无水印候选流均下载失败：" + ($errors -join "；")
    }
}

function Fetch-ViaMobileWeb {
    param(
        [string]$SourceUrl,
        [hashtable]$Resolved,
        [string]$OutputDirFull,
        [bool]$MetadataOnly,
        [int]$TimeoutSec
    )

    $awemeId = $Resolved.AwemeId
    $hintType = $Resolved.HintType
    $ep = if ($hintType -eq "note") {
        "https://www.iesdouyin.com/share/note/$awemeId/"
    } else {
        "https://www.iesdouyin.com/share/video/$awemeId/"
    }

    $tmpHtml = [System.IO.Path]::GetTempFileName()
    $tmpErr = [System.IO.Path]::GetTempFileName()
    $parsed = $null
    $lastErr = "无法获取移动端分享页内容。"

    try {
        $curlArgs = @(
            "-sS", "-L", "--compressed",
            "--connect-timeout", "10",
            "--max-time", "$([math]::Min($TimeoutSec, 15))",
            "-A", $script:MobileUA,
            "-H", "Accept-Language: zh-CN,zh;q=0.9",
            "-H", "Referer: https://www.iesdouyin.com/",
            "--stderr", $tmpErr,
            "-w", "%{http_code}",
            "-o", $tmpHtml,
            $ep
        )

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $httpCode = (& $script:CurlExe @curlArgs) -join ""
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $prevPref

        if ($exitCode -ne 0) {
            $errDetail = if (Test-Path $tmpErr) { ([System.IO.File]::ReadAllText($tmpErr, $Utf8NoBom)).Trim() } else { "" }
            $lastErr = "请求移动端分享页失败（curl exit $exitCode）：$errDetail"
        } elseif ($httpCode.Trim() -ne "200") {
            $lastErr = "请求移动端分享页返回 HTTP $httpCode（$ep）"
        } else {
            $html = [System.IO.File]::ReadAllText($tmpHtml, $Utf8NoBom)
            $routerJson = Extract-RouterDataJson -Html $html
            if ([string]::IsNullOrWhiteSpace($routerJson)) {
                $lastErr = "分享页 HTML 中未包含 window._ROUTER_DATA。"
            } else {
                $attempt = Parse-RouterDataPayload -RouterJson $routerJson -FallbackAwemeId $awemeId
                if ($attempt.Ok) {
                    $parsed = $attempt
                } else {
                    $lastErr = $attempt.Error
                    if ($attempt.ContainsKey("IsNote") -and $attempt.IsNote) {
                        return @{
                            Ok          = $false
                            SourceUrl   = $SourceUrl
                            ResolvedUrl = $Resolved.ResolvedUrl
                            AwemeId     = $awemeId
                            MediaType   = "note"
                            Title       = $attempt.Title
                            Author      = $attempt.Author
                            AuthorId    = $attempt.AuthorId
                            Description = $attempt.Desc
                            Error       = $attempt.Error
                        }
                    }
                }
            }
        }
    } finally {
        Remove-Item $tmpHtml, $tmpErr -Force -ErrorAction SilentlyContinue
    }

    if ($null -eq $parsed) {
        return @{
            Ok          = $false
            SourceUrl   = $SourceUrl
            ResolvedUrl = $Resolved.ResolvedUrl
            AwemeId     = $awemeId
            Error       = $lastErr
        }
    }

    $filePath = $null
    $fileSize = 0
    if (-not $MetadataOnly) {
        $safeBase = Get-SafeFileName -AwemeId $parsed.AwemeId -Title $parsed.Title
        $destMp4 = Join-Path $OutputDirFull "$safeBase.mp4"
        $dl = Download-VideoFromCandidates -CandidateUrls $parsed.CandidateUrls -DestinationPath $destMp4 -TimeoutSec $TimeoutSec -UserAgent $script:MobileUA -Referer "https://www.iesdouyin.com/"
        if (-not $dl.Ok) {
            return @{
                Ok          = $false
                SourceUrl   = $SourceUrl
                ResolvedUrl = $Resolved.ResolvedUrl
                AwemeId     = $parsed.AwemeId
                Title       = $parsed.Title
                Author      = $parsed.Author
                Error       = $dl.Error
            }
        }
        $filePath = $dl.FilePath
        $fileSize = $dl.FileSizeBytes
    }

    return @{
        Ok                = $true
        SourceUrl         = $SourceUrl
        ResolvedUrl       = $Resolved.ResolvedUrl
        AwemeId           = $parsed.AwemeId
        MediaType         = $parsed.MediaType
        Title             = $parsed.Title
        Author            = $parsed.Author
        AuthorId          = $parsed.AuthorId
        AuthorSignature   = $parsed.AuthorSignature
        Description       = $parsed.Description
        DurationMs        = $parsed.DurationMs
        DurationSec       = $parsed.DurationSec
        DurationFormatted = $parsed.DurationFormatted
        CreateTime        = $parsed.CreateTime
        FilePath          = $filePath
        FileSizeBytes     = $fileSize
        Engine            = "mobile_web"
        Error             = $null
    }
}

function Find-LocalChromiumBrowser {
    $candidates = @(
        "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        "C:\Program Files\Microsoft\Edge\Application\msedge.exe",
        "C:\Program Files\Google\Chrome\Application\chrome.exe",
        "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
        (Join-Path $env:LOCALAPPDATA "Google\Chrome\Application\chrome.exe")
    )
    foreach ($p in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path $p)) {
            return $p
        }
    }
    foreach ($name in @("msedge", "chrome")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return $null
}

function Fetch-ViaBrowserCdp {
    param(
        [string]$SourceUrl,
        [hashtable]$Resolved,
        [string]$OutputDirFull,
        [bool]$MetadataOnly,
        [int]$TimeoutSec
    )

    $browserExe = Find-LocalChromiumBrowser
    if (-not $browserExe) {
        return @{
            Ok        = $false
            Available = $false
            Error     = "本机未找到 Edge/Chrome 浏览器，无法启动浏览器 CDP 解析引擎。"
        }
    }

    $awemeId = $Resolved.AwemeId
    $hintType = if ($Resolved.HintType -eq "note") { "note" } else { "video" }
    $targetPageUrl = "https://www.douyin.com/$hintType/$awemeId"

    # 分配空闲本地调试端口
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()

    $profileDir = Join-Path ([System.IO.Path]::GetTempPath()) ("dy_cdp_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null

    $proc = $null
    $ws = $null
    $cts = $null
    $parsed = $null
    $cdpErr = "浏览器在超时时间内未捕获到抖音作品详情接口（/aweme/v1/web/aweme/detail），可能触发验证或网络异常。"

    try {
        $proc = Start-Process -FilePath $browserExe -ArgumentList @(
            "--headless=new",
            "--disable-gpu",
            "--no-first-run",
            "--no-default-browser-check",
            "--mute-audio",
            "--remote-debugging-port=$port",
            "--user-data-dir=`"$profileDir`"",
            "about:blank"
        ) -PassThru -WindowStyle Hidden

        # 等待 CDP HTTP endpoint 就绪
        $wsUrl = $null
        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 250
            try {
                $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/json" -TimeoutSec 2
                $page = $resp | Where-Object { $_.type -eq "page" } | Select-Object -First 1
                if ($page -and $page.webSocketDebuggerUrl) {
                    $wsUrl = $page.webSocketDebuggerUrl
                    break
                }
            } catch {}
        }

        if (-not $wsUrl) {
            return @{
                Ok        = $false
                Available = $true
                Error     = "无头浏览器 CDP 调试端口启动超时。"
            }
        }

        $ws = New-Object System.Net.WebSockets.ClientWebSocket
        $navTimeoutMs = [math]::Max($TimeoutSec * 1000, 25000)
        $cts = New-Object System.Threading.CancellationTokenSource($navTimeoutMs)
        $ws.ConnectAsync([Uri]$wsUrl, $cts.Token).GetAwaiter().GetResult() | Out-Null

        $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $serializer.MaxJsonLength = [int]::MaxValue

        $cmdCounter = [ref]0
        $sendCdp = {
            param([string]$Method, [hashtable]$Params)
            $cmdCounter.Value++
            $id = $cmdCounter.Value
            $payload = @{ id = $id; method = $Method; params = $Params } | ConvertTo-Json -Depth 10 -Compress
            $bytes = $Utf8NoBom.GetBytes($payload)
            $seg = New-Object "System.ArraySegment[byte]" (,$bytes)
            $ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult() | Out-Null
            return $id
        }

        $recvCdp = {
            param([int]$ReadTimeoutMs)
            $ms = New-Object System.IO.MemoryStream
            $buf = New-Object byte[] 65536
            $seg = New-Object "System.ArraySegment[byte]" (,$buf)
            $tCts = New-Object System.Threading.CancellationTokenSource($ReadTimeoutMs)
            try {
                do {
                    $res = $ws.ReceiveAsync($seg, $tCts.Token).GetAwaiter().GetResult()
                    if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { return $null }
                    $ms.Write($buf, 0, $res.Count)
                } while (-not $res.EndOfMessage)
                $txt = $Utf8NoBom.GetString($ms.ToArray())
                return $serializer.DeserializeObject($txt)
            } finally {
                $ms.Dispose()
                $tCts.Dispose()
            }
        }

        $null = & $sendCdp "Network.enable" @{}
        $null = & $sendCdp "Page.enable" @{}
        $null = & $sendCdp "Page.navigate" @{ url = $targetPageUrl }

        $matchedReqIds = New-Object "System.Collections.Generic.HashSet[string]" ([System.StringComparer]::Ordinal)
        $pendingBodyCmds = New-Object "System.Collections.Generic.HashSet[int]"
        $deadline = (Get-Date).AddSeconds([math]::Max($TimeoutSec, 22))

        while ((Get-Date) -lt $deadline) {
            $remMs = [int][math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds)
            $msg = $null
            try {
                $msg = & $recvCdp ([math]::Min($remMs, 5000))
            } catch {
                if ((Get-Date) -ge $deadline) { break }
                continue
            }
            if ($null -eq $msg) { break }

            if (Test-DictKey -Dict $msg -Key "id") {
                $mid = [int]$msg["id"]
                if ($pendingBodyCmds.Contains($mid)) {
                    $null = $pendingBodyCmds.Remove($mid)
                    $resNode = Get-DictValue -Obj $msg -Path @("result")
                    if ($null -ne $resNode -and (Test-DictKey -Dict $resNode -Key "body")) {
                        $rawBody = [string]$resNode["body"]
                        if ((Test-DictKey -Dict $resNode -Key "base64Encoded") -and $resNode["base64Encoded"] -eq $true) {
                            $rawBody = $Utf8NoBom.GetString([Convert]::FromBase64String($rawBody))
                        }
                        if (-not [string]::IsNullOrWhiteSpace($rawBody)) {
                            try {
                                $attempt = Parse-WebDetailPayload -DetailJson $rawBody -FallbackAwemeId $awemeId
                                if ($attempt.Ok) {
                                    $parsed = $attempt
                                    break
                                } else {
                                    $cdpErr = $attempt.Error
                                    if (($attempt.ContainsKey("IsNote") -and $attempt.IsNote) -or ($attempt.ContainsKey("IsFiltered") -and $attempt.IsFiltered)) {
                                        $parsed = $attempt
                                        break
                                    }
                                }
                            } catch {
                                $cdpErr = "解析 aweme/detail JSON 失败：$($_.Exception.Message)"
                            }
                        }
                    }
                }
            }

            if (Test-DictKey -Dict $msg -Key "method") {
                $mName = [string]$msg["method"]
                if ($mName -eq "Network.responseReceived") {
                    $rUrl = [string](Get-DictValue -Obj $msg -Path @("params", "response", "url"))
                    $rStatus = Get-DictValue -Obj $msg -Path @("params", "response", "status")
                    if ($rUrl -match "/aweme/v1/web/aweme/detail" -and ($null -eq $rStatus -or [int]$rStatus -eq 200)) {
                        $rid = [string](Get-DictValue -Obj $msg -Path @("params", "requestId"))
                        if (-not [string]::IsNullOrWhiteSpace($rid)) {
                            $null = $matchedReqIds.Add($rid)
                        }
                    }
                } elseif ($mName -eq "Network.loadingFinished") {
                    $rid = [string](Get-DictValue -Obj $msg -Path @("params", "requestId"))
                    if ($matchedReqIds.Contains($rid)) {
                        $cid = & $sendCdp "Network.getResponseBody" @{ requestId = $rid }
                        $null = $pendingBodyCmds.Add([int]$cid)
                    }
                }
            }
        }

        try { $null = & $sendCdp "Browser.close" @{} } catch {}
    } finally {
        if ($ws) { try { $ws.Dispose() } catch {} }
        if ($cts) { try { $cts.Dispose() } catch {} }
        if ($proc -and -not $proc.HasExited) {
            try {
                $null = $proc.WaitForExit(1500)
                if (-not $proc.HasExited) {
                    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 300
        Remove-Item $profileDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    if ($null -eq $parsed -or -not $parsed.Ok) {
        if ($null -ne $parsed -and $parsed.ContainsKey("IsNote") -and $parsed.IsNote) {
            return @{
                Ok          = $false
                Available   = $true
                SourceUrl   = $SourceUrl
                ResolvedUrl = $Resolved.ResolvedUrl
                AwemeId     = $awemeId
                MediaType   = "note"
                Title       = $parsed.Title
                Author      = $parsed.Author
                AuthorId    = $parsed.AuthorId
                Description = $parsed.Desc
                Error       = $parsed.Error
            }
        }
        return @{
            Ok          = $false
            Available   = $true
            SourceUrl   = $SourceUrl
            ResolvedUrl = $Resolved.ResolvedUrl
            AwemeId     = $awemeId
            Error       = $cdpErr
        }
    }

    $filePath = $null
    $fileSize = 0
    if (-not $MetadataOnly) {
        $safeBase = Get-SafeFileName -AwemeId $parsed.AwemeId -Title $parsed.Title
        $destMp4 = Join-Path $OutputDirFull "$safeBase.mp4"
        $dl = Download-VideoFromCandidates -CandidateUrls $parsed.CandidateUrls -DestinationPath $destMp4 -TimeoutSec $TimeoutSec -UserAgent $script:DesktopUA -Referer "https://www.douyin.com/"
        if (-not $dl.Ok) {
            return @{
                Ok          = $false
                Available   = $true
                SourceUrl   = $SourceUrl
                ResolvedUrl = $Resolved.ResolvedUrl
                AwemeId     = $parsed.AwemeId
                Title       = $parsed.Title
                Author      = $parsed.Author
                Error       = $dl.Error
            }
        }
        $filePath = $dl.FilePath
        $fileSize = $dl.FileSizeBytes
    }

    return @{
        Ok                = $true
        Available         = $true
        SourceUrl         = $SourceUrl
        ResolvedUrl       = $Resolved.ResolvedUrl
        AwemeId           = $parsed.AwemeId
        MediaType         = $parsed.MediaType
        Title             = $parsed.Title
        Author            = $parsed.Author
        AuthorId          = $parsed.AuthorId
        AuthorSignature   = $parsed.AuthorSignature
        Description       = $parsed.Description
        DurationMs        = $parsed.DurationMs
        DurationSec       = $parsed.DurationSec
        DurationFormatted = $parsed.DurationFormatted
        CreateTime        = $parsed.CreateTime
        FilePath          = $filePath
        FileSizeBytes     = $fileSize
        Engine            = "browser_cdp"
        Error             = $null
    }
}

function Find-YtDlpPath {
    $cmd = Get-Command yt-dlp -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $localBin = Join-Path $PSScriptRoot "bin\yt-dlp.exe"
    if (Test-Path $localBin) { return $localBin }

    $wingetLink = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\yt-dlp.exe"
    if (Test-Path $wingetLink) { return $wingetLink }

    return $null
}

function Fetch-ViaYtDlp {
    param(
        [string]$SourceUrl,
        [string]$OutputDirFull,
        [bool]$MetadataOnly,
        [string]$CookieFile,
        [string]$CookiesFromBrowser
    )

    $ytDlpExe = Find-YtDlpPath
    if (-not $ytDlpExe) {
        return @{
            Ok        = $false
            Available = $false
            Error     = "本机未检测到 yt-dlp（可安装 yt-dlp 并配合浏览器 Cookie 作为兜底方案）。"
        }
    }

    $workDir = Join-Path $OutputDirFull (".ytdlp_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
    $tmpErr = [System.IO.Path]::GetTempFileName()

    try {
        $argsList = New-Object System.Collections.Generic.List[string]
        $argsList.Add("--no-playlist")
        $argsList.Add("--write-info-json")
        $argsList.Add("--no-warnings")
        $argsList.Add("--encoding")
        $argsList.Add("utf-8")
        if ($MetadataOnly) {
            $argsList.Add("--skip-download")
        } else {
            $argsList.Add("-f")
            $argsList.Add("bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b")
            $argsList.Add("--merge-output-format")
            $argsList.Add("mp4")
        }
        if (-not [string]::IsNullOrWhiteSpace($CookieFile)) {
            $argsList.Add("--cookies")
            $argsList.Add($CookieFile)
        } elseif (-not [string]::IsNullOrWhiteSpace($CookiesFromBrowser)) {
            $argsList.Add("--cookies-from-browser")
            $argsList.Add($CookiesFromBrowser)
        }
        $argsList.Add("-o")
        $argsList.Add((Join-Path $workDir "%(id)s.%(ext)s"))
        $argsList.Add($SourceUrl)

        $prevPref = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $null = & $ytDlpExe @($argsList.ToArray()) 2> $tmpErr
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $prevPref

        $errText = if (Test-Path $tmpErr) { ([System.IO.File]::ReadAllText($tmpErr, $Utf8NoBom)).Trim() } else { "" }

        if ($exitCode -ne 0) {
            return @{
                Ok        = $false
                Available = $true
                Error     = "yt-dlp 执行失败（exit $exitCode）：$errText"
            }
        }

        $infoFile = Get-ChildItem -Path $workDir -Filter "*.info.json" | Select-Object -First 1
        if (-not $infoFile) {
            return @{
                Ok        = $false
                Available = $true
                Error     = "yt-dlp 未生成 .info.json 元信息文件。"
            }
        }

        $infoJson = [System.IO.File]::ReadAllText($infoFile.FullName, $Utf8NoBom)
        $info = ConvertFrom-JsonSafe -JsonText $infoJson

        $awemeId = [string](Get-DictValue -Obj $info -Path @("id"))
        $title = [string](Get-DictValue -Obj $info -Path @("title"))
        $desc = [string](Get-DictValue -Obj $info -Path @("description"))
        if ([string]::IsNullOrWhiteSpace($desc)) { $desc = $title }
        if ([string]::IsNullOrWhiteSpace($title)) { $title = "douyin_$awemeId" }

        $author = [string](Get-DictValue -Obj $info -Path @("uploader"))
        if ([string]::IsNullOrWhiteSpace($author)) {
            $author = [string](Get-DictValue -Obj $info -Path @("channel"))
        }
        $authorId = [string](Get-DictValue -Obj $info -Path @("uploader_id"))

        $durSecRaw = Get-DictValue -Obj $info -Path @("duration")
        $durSec = if ($null -ne $durSecRaw) { [math]::Round([double]$durSecRaw, 2) } else { 0.0 }
        $durMs = [int64][math]::Round($durSec * 1000)

        $tsRaw = Get-DictValue -Obj $info -Path @("timestamp")
        $createTimeIso = $null
        if ($null -ne $tsRaw -and [int64]$tsRaw -gt 0) {
            $createTimeIso = [DateTimeOffset]::FromUnixTimeSeconds([int64]$tsRaw).ToLocalTime().ToString("yyyy-MM-ddTHH:mm:sszzz")
        }

        $webpageUrl = [string](Get-DictValue -Obj $info -Path @("webpage_url"))
        if ([string]::IsNullOrWhiteSpace($webpageUrl)) {
            $webpageUrl = "https://www.douyin.com/video/$awemeId"
        }

        $filePath = $null
        $fileSize = 0
        if (-not $MetadataOnly) {
            $mp4File = Get-ChildItem -Path $workDir -Filter "*.mp4" | Select-Object -First 1
            if (-not $mp4File) {
                return @{
                    Ok        = $false
                    Available = $true
                    Error     = "yt-dlp 执行结束但未产出 .mp4 文件。"
                }
            }
            $check = Test-ValidMp4File -FilePath $mp4File.FullName
            if (-not $check.Valid) {
                return @{
                    Ok        = $false
                    Available = $true
                    Error     = "yt-dlp 下载的文件未通过 MP4 校验：$($check.Reason)"
                }
            }
            $safeBase = Get-SafeFileName -AwemeId $awemeId -Title $title
            $destMp4 = Join-Path $OutputDirFull "$safeBase.mp4"
            if (Test-Path $destMp4) { Remove-Item $destMp4 -Force }
            Move-Item -Path $mp4File.FullName -Destination $destMp4 -Force
            $filePath = (Resolve-Path $destMp4).Path
            $fileSize = $check.Size
        }

        return @{
            Ok                = $true
            Available         = $true
            SourceUrl         = $SourceUrl
            ResolvedUrl       = $webpageUrl
            AwemeId           = $awemeId
            MediaType         = "video"
            Title             = $title
            Author            = $author
            AuthorId          = $authorId
            AuthorSignature   = $null
            Description       = $desc
            DurationMs        = $durMs
            DurationSec       = $durSec
            DurationFormatted = Format-DurationMmSs -Seconds $durSec
            CreateTime        = $createTimeIso
            FilePath          = $filePath
            FileSizeBytes     = $fileSize
            Engine            = "yt-dlp"
            Error             = $null
        }
    } finally {
        Remove-Item $workDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item $tmpErr -Force -ErrorAction SilentlyContinue
    }
}

function Write-FinalReport {
    param(
        [System.Collections.IDictionary]$Report,
        [string]$ResultJsonPath
    )
    $json = $Report | ConvertTo-Json -Depth 10
    if (-not [string]::IsNullOrWhiteSpace($ResultJsonPath)) {
        $parentDir = Split-Path -Parent $ResultJsonPath
        if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($ResultJsonPath, $json, $Utf8NoBom)
    }
    Write-Output $json
}

# ==================== 主执行入口 ====================

$rawInputs = New-Object System.Collections.Generic.List[string]
if ($Urls) {
    foreach ($u in $Urls) { $rawInputs.Add($u) }
}
if (-not [string]::IsNullOrWhiteSpace($InputFile)) {
    if (-not (Test-Path $InputFile)) {
        $errReport = [ordered]@{
            total      = 0
            succeeded  = 0
            failed     = 1
            output_dir = $OutputDir
            error      = "指定的输入文件不存在：$InputFile"
            items      = @()
        }
        Write-FinalReport -Report $errReport -ResultJsonPath $ResultJsonPath
        exit 2
    }
    $fileText = [System.IO.File]::ReadAllText($InputFile, $Utf8NoBom)
    $rawInputs.Add($fileText)
}

$targetUrls = Extract-DouyinUrls -RawInputs $rawInputs.ToArray()
if ($targetUrls.Count -eq 0) {
    $emptyReport = [ordered]@{
        total      = 0
        succeeded  = 0
        failed     = 0
        output_dir = $OutputDir
        error      = "输入中未提取到有效的抖音链接（支持 v.douyin.com / douyin.com / iesdouyin.com）。"
        items      = @()
    }
    Write-FinalReport -Report $emptyReport -ResultJsonPath $ResultJsonPath
    exit 2
}

if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
}
$outputDirFull = (Resolve-Path $OutputDir).Path

$resultItems = New-Object System.Collections.Generic.List[object]
$succeededCount = 0
$failedCount = 0

foreach ($srcUrl in $targetUrls) {
    $res = $null
    $errTrail = New-Object System.Collections.Generic.List[string]
    $isPureNote = $false

    if (-not $ForceYtDlp) {
        $resolved = Resolve-DouyinUrl -Url $srcUrl -TimeoutSec $TimeoutSec
        if (-not $resolved.Ok) {
            $res = @{
                Ok          = $false
                SourceUrl   = $srcUrl
                ResolvedUrl = $null
                AwemeId     = $null
                Error       = $resolved.Error
            }
            $errTrail.Add($resolved.Error)
        } else {
            # Engine 1: 快速移动端 SSR 解析
            if (-not $ForceBrowser) {
                $res = Fetch-ViaMobileWeb -SourceUrl $srcUrl -Resolved $resolved -OutputDirFull $outputDirFull -MetadataOnly ([bool]$MetadataOnly) -TimeoutSec $TimeoutSec
                if (-not $res.Ok) {
                    $errTrail.Add("mobile_web: $($res.Error)")
                    if ($res.ContainsKey("MediaType") -and $res.MediaType -eq "note") {
                        $isPureNote = $true
                    }
                }
            }

            # Engine 2: 本机无头 Edge/Chrome CDP 捕获官方 aweme/detail
            if (($ForceBrowser -or $null -eq $res -or -not $res.Ok) -and (-not $SkipBrowserFallback) -and (-not $isPureNote)) {
                $cdpRes = Fetch-ViaBrowserCdp -SourceUrl $srcUrl -Resolved $resolved -OutputDirFull $outputDirFull -MetadataOnly ([bool]$MetadataOnly) -TimeoutSec $TimeoutSec
                if ($cdpRes.Ok) {
                    $res = $cdpRes
                } else {
                    $errTrail.Add("browser_cdp: $($cdpRes.Error)")
                    if ($cdpRes.ContainsKey("MediaType") -and $cdpRes.MediaType -eq "note") {
                        $res = $cdpRes
                        $isPureNote = $true
                    } elseif ($null -eq $res) {
                        $res = $cdpRes
                    }
                }
            }
        }
    }

    # Engine 3: yt-dlp（支持 Cookie 文件或浏览器 Cookie）
    if (($ForceYtDlp -or ($null -eq $res -or -not $res.Ok)) -and (-not $SkipYtDlpFallback) -and (-not $isPureNote)) {
        $fallback = Fetch-ViaYtDlp -SourceUrl $srcUrl -OutputDirFull $outputDirFull -MetadataOnly ([bool]$MetadataOnly) -CookieFile $CookieFile -CookiesFromBrowser $CookiesFromBrowser
        if ($fallback.Ok) {
            $res = $fallback
        } elseif ($ForceYtDlp) {
            $res = $fallback
        } else {
            if ($fallback.Available) {
                $errTrail.Add("yt-dlp: $($fallback.Error)")
            } else {
                $errTrail.Add("提示: $($fallback.Error)")
            }
        }
    }

    if ($null -ne $res -and $res.Ok) {
        $succeededCount++
        $metaPath = $null
        if (-not $NoSidecar) {
            $sidecarBase = if ($res.FilePath) {
                [System.IO.Path]::ChangeExtension($res.FilePath, ".meta.json")
            } else {
                $safeName = Get-SafeFileName -AwemeId $res.AwemeId -Title $res.Title
                Join-Path $outputDirFull "$safeName.meta.json"
            }
            $metaPath = $sidecarBase
        }

        $itemObj = [ordered]@{
            status             = "ok"
            source_url         = $srcUrl
            resolved_url       = $res.ResolvedUrl
            aweme_id           = $res.AwemeId
            media_type         = $res.MediaType
            title              = $res.Title
            author             = $res.Author
            author_id          = $res.AuthorId
            author_signature   = $res.AuthorSignature
            description        = $res.Description
            duration_ms        = $res.DurationMs
            duration_sec       = $res.DurationSec
            duration_formatted = $res.DurationFormatted
            create_time        = $res.CreateTime
            file_path          = $res.FilePath
            file_size_bytes    = $res.FileSizeBytes
            metadata_path      = $metaPath
            engine             = $res.Engine
            error              = $null
        }

        if ($metaPath) {
            $sidecarJson = $itemObj | ConvertTo-Json -Depth 10
            [System.IO.File]::WriteAllText($metaPath, $sidecarJson, $Utf8NoBom)
        }

        $resultItems.Add($itemObj)
    } else {
        $failedCount++
        $finalErr = if ($errTrail.Count -gt 0) { $errTrail -join " | " } elseif ($null -ne $res) { $res.Error } else { "未知错误" }
        $itemObj = [ordered]@{
            status             = "error"
            source_url         = $srcUrl
            resolved_url       = if ($null -ne $res -and $res.ContainsKey("ResolvedUrl")) { $res.ResolvedUrl } else { $null }
            aweme_id           = if ($null -ne $res -and $res.ContainsKey("AwemeId")) { $res.AwemeId } else { $null }
            media_type         = if ($null -ne $res -and $res.ContainsKey("MediaType")) { $res.MediaType } else { $null }
            title              = if ($null -ne $res -and $res.ContainsKey("Title")) { $res.Title } else { $null }
            author             = if ($null -ne $res -and $res.ContainsKey("Author")) { $res.Author } else { $null }
            author_id          = if ($null -ne $res -and $res.ContainsKey("AuthorId")) { $res.AuthorId } else { $null }
            author_signature   = $null
            description        = if ($null -ne $res -and $res.ContainsKey("Description")) { $res.Description } else { $null }
            duration_ms        = $null
            duration_sec       = $null
            duration_formatted = $null
            create_time        = $null
            file_path          = $null
            file_size_bytes    = $null
            metadata_path      = $null
            engine             = if ($ForceYtDlp) { "yt-dlp" } elseif ($ForceBrowser) { "browser_cdp" } else { "mobile_web+browser_cdp" }
            error              = $finalErr
        }
        $resultItems.Add($itemObj)
    }
}

$finalReport = [ordered]@{
    total      = $targetUrls.Count
    succeeded  = $succeededCount
    failed     = $failedCount
    output_dir = $outputDirFull
    items      = @($resultItems.ToArray())
}

Write-FinalReport -Report $finalReport -ResultJsonPath $ResultJsonPath

if ($failedCount -gt 0) {
    exit 1
}
exit 0
