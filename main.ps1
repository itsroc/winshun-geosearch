# GIS 资产检索 — Win顺 常驻插件（PowerShell）
# 把本地 GIS 资产（FileGDB / Personal GDB / Shapefile 图层、工程与影像）搬进 Win顺 搜索框：
#   gis 图斑          按名字 / 数据集 / 路径搜索
#   gis 面 开发边界    先按几何类型收窄，再按关键字
# 索引在后台构建并缓存，查询只读内存快照，绝不改任何源数据。
Import-Module "$PSScriptRoot\WinShun.psm1"

$script:Inited = $false
$script:DataDir = ''
$script:Lang = 'zh'
$script:Idx = $null
$script:IdxStamp = [datetime]::MinValue
$script:IdxMeta = $null
$script:BuildPs = $null
$script:BuildAsync = $null
$script:BuildError = ''
$script:StatusSent = ''
$script:StatusAt = [datetime]::MinValue
$script:OgrCache = $null

# ---------------- 文案 ----------------
$script:Strings = @{
    'noRoots'    = @{ zh = '还没有设置索引目录'; en = 'No index folders yet' }
    'noRootsSub' = @{ zh = '在插件设置里填 GIS 数据目录（每行一个）'; en = 'Add GIS folders in the plugin settings (one per line)' }
    'openSet'    = @{ zh = '打开插件设置'; en = 'Open plugin settings' }
    'building'   = @{ zh = '正在建立索引…'; en = 'Building index…' }
    'buildFail'  = @{ zh = '索引建立失败'; en = 'Index build failed' }
    'empty'      = @{ zh = '索引里没有 GIS 数据'; en = 'No GIS assets indexed' }
    'emptySub'   = @{ zh = '支持 .gdb / .mdb / .shp，以及工程与影像文件'; en = 'Looks for .gdb / .mdb / .shp and project/raster files' }
    'none'       = @{ zh = '没有匹配的资产'; en = 'No matching assets' }
    'noneSub'    = @{ zh = '换个词，或用「面 / 线 / 点 / 表」收窄几何'; en = 'Try another word, or narrow by 面 / 线 / 点 / 表' }
    'allSub'     = @{ zh = '查看全部 GIS 资产'; en = 'Show all GIS assets' }
    'summary'    = @{ zh = '已索引 {0} 个图层 · {1} 个容器'; en = '{0} layers · {1} containers indexed' }
    'summarySub' = @{ zh = '目录：{0} · 更新 {1}'; en = 'Folders: {0} · updated {1}' }
    'renaming'   = @{ zh = '重建索引'; en = 'Rebuild index' }
    'rebuildSub' = @{ zh = '复用缓存，只解析变过的容器'; en = 'Reuses cache; only changed containers are re-read' }
    'rebuildAll' = @{ zh = '清空缓存重建'; en = 'Rebuild without cache' }
    'rebuildAllSub' = @{ zh = '重新解析每个 gdb / mdb 的目录'; en = 'Re-reads every gdb / mdb catalog' }
    'layer'      = @{ zh = '图层'; en = 'layers' }
    'container'  = @{ zh = '容器'; en = 'Container' }
    'polygon'    = @{ zh = '面'; en = 'Polygon' }
    'polyline'   = @{ zh = '线'; en = 'Polyline' }
    'point'      = @{ zh = '点'; en = 'Point' }
    'table'      = @{ zh = '表'; en = 'Table' }
    'containerTag' = @{ zh = 'GIS 容器'; en = 'GIS container' }
    'shapefile'  = @{ zh = 'Shapefile'; en = 'Shapefile' }
    'project'    = @{ zh = '工程'; en = 'Project' }
    'raster'     = @{ zh = '影像'; en = 'Raster' }
    'reveal'     = @{ zh = '定位'; en = 'Reveal' }
    'open'       = @{ zh = '打开'; en = 'Open' }
    'copyPath'   = @{ zh = '复制路径'; en = 'Copy path' }
    'openFolder' = @{ zh = '打开所在文件夹'; en = 'Open folder' }
    'copied'     = @{ zh = '已复制路径'; en = 'Path copied' }
    'gone'       = @{ zh = '文件已经不在这个位置了'; en = 'That file is no longer there' }
    'rebuilding' = @{ zh = '正在重建 GIS 索引…'; en = 'Rebuilding the GIS index…' }
    'statusBuild' = @{ zh = '正在建立 GIS 索引：{0} / {1} 个容器'; en = 'Building the GIS index: {0} / {1} containers' }
    'statusDone' = @{ zh = 'GIS 索引已更新：{0} 个图层、{1} 个容器'; en = 'GIS index updated: {0} layers, {1} containers' }
    'scanning'   = @{ zh = '正在扫描目录…'; en = 'Scanning folders…' }
    'fName'      = @{ zh = '名称：'; en = 'Name: ' }
    'fType'      = @{ zh = '类型：'; en = 'Type: ' }
    'fGroup'     = @{ zh = '数据集：'; en = 'Dataset: ' }
    'fPath'      = @{ zh = '位置：'; en = 'Path: ' }
    'fSize'      = @{ zh = '大小：'; en = 'Size: ' }
    'fMod'       = @{ zh = '修改：'; en = 'Modified: ' }
    'hintKeys'   = @{ zh = '在搜索框里 Enter 定位，Ctrl+Enter 复制路径，Shift+Enter 打开所在文件夹。'; en = 'In the search box: Enter reveals, Ctrl+Enter copies the path, Shift+Enter opens the containing folder.' }
}

function L([string]$key) {
    $e = $script:Strings[$key]
    if ($e) { if ($script:Lang -eq 'zh') { return $e.zh } else { return $e.en } }
    return $key
}
function LF([string]$key, [object[]]$args2) { return ([string](L $key)).Replace('{0}', [string]$args2[0]).Replace('{1}', [string]$args2[1]) }

function Get-Setting($settings, [string]$key, $default) {
    if ($null -eq $settings) { return $default }
    $p = $settings.PSObject.Properties[$key]
    if ($null -eq $p -or $null -eq $p.Value) { return $default }
    return $p.Value
}

function Expand-Path([string]$p) {
    $v = $p.Trim()
    if ($v.StartsWith('~')) { $v = Join-Path $env:USERPROFILE $v.Substring(1).TrimStart('\', '/') }
    return [Environment]::ExpandEnvironmentVariables($v)
}

function Get-Roots($settings) {
    $raw = [string](Get-Setting $settings 'roots' '')
    $out = New-Object Collections.Generic.List[string]
    foreach ($line in ($raw -split "[`r`n;]+")) {
        $p = $line.Trim()
        if (-not $p) { continue }
        $p = Expand-Path $p
        if (Test-Path -LiteralPath $p) { [void]$out.Add($p) }
    }
    return , $out
}

function Get-Excludes($settings) {
    $raw = [string](Get-Setting $settings 'exclude' "Windows`nProgram Files`nProgram Files (x86)`nProgramData")
    $out = New-Object Collections.Generic.List[string]
    foreach ($line in ($raw -split "[`r`n]+")) { $p = $line.Trim(); if ($p) { [void]$out.Add($p) } }
    return $out
}

function Find-Ogr($settings) {
    if ($null -ne $script:OgrCache) { return $script:OgrCache }
    $explicit = [string](Get-Setting $settings 'ogrinfo' '')
    if ($explicit -and (Test-Path -LiteralPath (Expand-Path $explicit))) {
        $script:OgrCache = (Expand-Path $explicit); return $script:OgrCache
    }
    $cmd = Get-Command 'ogrinfo.exe' -ErrorAction SilentlyContinue
    if ($cmd) { $script:OgrCache = $cmd.Source; return $script:OgrCache }
    $found = New-Object Collections.Generic.List[object]
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if (-not $base -or -not (Test-Path -LiteralPath $base)) { continue }
        foreach ($pat in @('QGIS*', 'OSGeo4W*', 'GDAL*')) {
            try {
                Get-ChildItem -LiteralPath $base -Directory -Filter $pat -ErrorAction SilentlyContinue | ForEach-Object {
                    $bin = Join-Path $_.FullName 'bin\ogrinfo.exe'
                    if (Test-Path -LiteralPath $bin) { [void]$found.Add((New-Object IO.FileInfo($bin))) }
                }
            } catch { }
        }
    }
    if ($found.Count -gt 0) {
        $script:OgrCache = ($found | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName)
    }
    return $script:OgrCache
}

# ---------------- 状态行（宿主 0.46+ 的卡片进度） ----------------
function Send-Line($obj) {
    $line = ConvertTo-Json -InputObject $obj -Compress -Depth 8
    [Console]::Out.WriteLine($line)
    [Console]::Out.Flush()
}
function Send-Status([string]$text, $progress, [string]$tone, [array]$actions) {
    if ($text -eq $script:StatusSent -and ((Get-Date) - $script:StatusAt).TotalSeconds -lt 5) { return }
    $p = [ordered]@{ text = $text }
    if ($null -ne $progress) { $p.progress = [double]$progress }
    if ($tone) { $p.tone = $tone }
    if ($actions) { $p.actions = @($actions) }
    try {
        Send-Line @{ jsonrpc = '2.0'; method = 'winshun/status'; params = $p }
        $script:StatusSent = $text
        $script:StatusAt = Get-Date
    } catch { }
}

# ---------------- 索引加载 ----------------
function ConvertTo-Object($json, $default) {
    if ($json) { try { return ($json | ConvertFrom-Json) } catch { } }
    return $default
}

function Load-Index([switch]$Force) {
    $f = Join-Path $script:DataDir 'index.tsv'
    if (-not (Test-Path -LiteralPath $f)) {
        $script:Idx = $null; $script:IdxMeta = $null; return
    }
    $stamp = (Get-Item -LiteralPath $f).LastWriteTimeUtc
    if (-not $Force -and $script:Idx -and $stamp -eq $script:IdxStamp) { return }

    $K = New-Object Collections.Generic.List[string]
    $N = New-Object Collections.Generic.List[string]
    $NL = New-Object Collections.Generic.List[string]
    $G = New-Object Collections.Generic.List[string]
    $GL = New-Object Collections.Generic.List[string]
    $P = New-Object Collections.Generic.List[string]
    $PL = New-Object Collections.Generic.List[string]
    $C = New-Object Collections.Generic.List[string]
    $R = New-Object Collections.Generic.List[string]
    $S = New-Object Collections.Generic.List[long]
    $M = New-Object Collections.Generic.List[long]

    $cntV = 0; $cntC = 0; $cntS = 0; $cntP = 0; $cntR = 0
    $geoA = 0; $geoL = 0; $geoP = 0; $geoN = 0
    foreach ($line in [IO.File]::ReadAllLines($f, [Text.Encoding]::UTF8)) {
        if (-not $line) { continue }
        $fl = $line -split "`t"
        if ($fl.Count -lt 8) { continue }
        $kind = $fl[0]; $name = $fl[1]; $group = $fl[2]; $path = $fl[3]
        $code = $fl[4]; $raw = $fl[5]
        $size = 0; $ticks = 0
        [void][long]::TryParse($fl[6], [ref]$size)
        [void][long]::TryParse($fl[7], [ref]$ticks)
        [void]$K.Add($kind); [void]$N.Add($name); [void]$NL.Add($name.ToLowerInvariant())
        [void]$G.Add($group); [void]$GL.Add($group.ToLowerInvariant())
        [void]$P.Add($path); [void]$PL.Add($path.ToLowerInvariant())
        [void]$C.Add($code); [void]$R.Add($raw); [void]$S.Add($size); [void]$M.Add($ticks)
        switch ($kind) { 'v' { $cntV++ } 'c' { $cntC++ } 's' { $cntS++ } 'p' { $cntP++ } 'r' { $cntR++ } }
        # 几何计数只算真正的图层与 shapefile，容器目录和工程文件不算
        if ($kind -eq 'v' -or $kind -eq 's') {
            switch ($code) { 'A' { $geoA++ } 'L' { $geoL++ } 'P' { $geoP++ } default { $geoN++ } }
        }
    }
    $script:Idx = [pscustomobject]@{
        Count = $K.Count; K = $K; N = $N; NL = $NL; G = $G; GL = $GL; P = $P; PL = $PL; C = $C; R = $R; S = $S; M = $M
        V = $cntV; CV = $cntC; SV = $cntS; PV = $cntP; RV = $cntR
        GeoA = $geoA; GeoL = $geoL; GeoP = $geoP; GeoN = $geoN
    }
    $script:IdxStamp = $stamp
    $metaPath = Join-Path $script:DataDir 'meta.json'
    $script:IdxMeta = $null
    if (Test-Path -LiteralPath $metaPath) {
        try { $script:IdxMeta = [IO.File]::ReadAllText($metaPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
    }
}

function Get-ProgressInfo {
    $p = Join-Path $script:DataDir 'build-progress.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Test-BuildRunning { return ($null -ne $script:BuildPs) }

function Complete-Build {
    if ($null -eq $script:BuildPs) { return }
    $ar = $script:BuildAsync
    if ($null -eq $ar -or -not $ar.IsCompleted) { return }
    try { [void]$script:BuildPs.EndInvoke($ar) } catch { $script:BuildError = [string]$_.Exception.Message }
    try { $script:BuildPs.Dispose() } catch { }
    $script:BuildPs = $null
    $script:BuildAsync = $null
    Load-Index -Force
    if ($script:Idx) {
        Send-Status (LF 'statusDone' @($script:Idx.V, $script:Idx.CV)) $null 'ok' $null
    } elseif ($script:BuildError) {
        Send-Status ((L 'buildFail') + '：' + $script:BuildError) $null 'error' $null
    }
}

function Start-Build($settings, [bool]$clearCache) {
    if ($script:BuildPs) { try { $script:BuildPs.Stop() } catch { } ; $script:BuildPs = $null; $script:BuildAsync = $null }
    $roots = Get-Roots $settings
    if ($roots.Count -eq 0) { return $false }
    if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null }
    $cfg = [ordered]@{
        dataDir         = $script:DataDir
        roots           = @($roots)
        exclude         = @(Get-Excludes $settings)
        includeProjects = [bool](Get-Setting $settings 'includeProjects' $true)
        maxItems        = [int](Get-Setting $settings 'maxItems' 20000)
        ogrinfo         = [string](Find-Ogr $settings)
        clearCache      = [bool]$clearCache
    }
    $cfgPath = Join-Path $script:DataDir 'build-config.json'
    [IO.File]::WriteAllText($cfgPath, (ConvertTo-Json $cfg -Depth 5 -Compress), (New-Object Text.UTF8Encoding($false)))
    $buildPath = Join-Path $PSScriptRoot 'build.ps1'
    if (-not (Test-Path -LiteralPath $buildPath)) { $script:BuildError = 'build.ps1 缺失'; return $false }
    $env:WS_BUILD_CFG = $cfgPath
    try {
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript([IO.File]::ReadAllText($buildPath, [Text.Encoding]::UTF8))
        $script:BuildAsync = $ps.BeginInvoke()
        $script:BuildPs = $ps
        $script:BuildError = ''
        return $true
    } catch {
        $script:BuildError = [string]$_.Exception.Message
        $script:BuildPs = $null; $script:BuildAsync = $null
        return $false
    }
}

function Get-SettingsSignature($settings) {
    return (@((Get-Roots $settings) -join '|'), @(Get-Excludes $settings) -join '|',
        [string](Get-Setting $settings 'maxItems' 20000),
        [string](Get-Setting $settings 'includeProjects' $true), [string](Get-Setting $settings 'ogrinfo' '')) -join '~'
}

# ---------------- 查询 ----------------
$kindWords = @{}
foreach ($w in @('全部', '所有', '任意', 'all')) { $kindWords[$w] = 'all' }
foreach ($w in @('图层', '矢量', '要素', 'layer', 'vector', 'feature')) { $kindWords[$w] = 'vector' }
foreach ($w in @('容器', '数据库', 'container', 'dataset')) { $kindWords[$w] = 'container' }
foreach ($w in @('工程', '影像', '文档', 'project', 'raster', 'doc')) { $kindWords[$w] = 'project' }
$geomWords = @{}
foreach ($w in @('面', '多边形', 'polygon', 'area')) { $geomWords[$w] = 'A' }
foreach ($w in @('线', '线状', 'polyline', 'line')) { $geomWords[$w] = 'L' }
foreach ($w in @('点', '点状', 'point')) { $geomWords[$w] = 'P' }
foreach ($w in @('表', '属性表', '非空间', 'table')) { $geomWords[$w] = 'N' }

function Get-Synonyms($settings) {
    $d = @{}
    $d['图斑'] = @('dltb', '地类图斑')
    $d['地类图斑'] = @('dltb', '图斑')
    $d['开发边界'] = @('czkfbj', '城镇开发边界')
    $d['城镇开发边界'] = @('czkfbj', '开发边界')
    $d['永农'] = @('yjjbht', '永久基本农田')
    $d['永久基本农田'] = @('yjjbht', '永农')
    $d['生态红线'] = @('stbhhx', '生态保护红线')
    $d['生态保护红线'] = @('stbhhx', '生态红线')
    $d['用地用海'] = @('ydgh', '规划用地')
    $d['规划用地'] = @('ydgh', '用地用海')
    $d['行政区'] = @('xzq', '行政区划')
    $d['行政区划'] = @('xzq', '行政区')
    $raw = [string](Get-Setting $settings 'synonyms' '')
    foreach ($line in ($raw -split "[`r`n]+")) {
        $t = $line.Trim(); if (-not $t) { continue }
        $kv = $t -split '=', 2
        if ($kv.Count -lt 2) { continue }
        $key = $kv[0].Trim().ToLowerInvariant()
        $alts = @(($kv[1] -split '[,，]+') | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
        if ($key) { $d[$key] = $alts }
    }
    return $d
}

function Parse-Query([string]$text, $settings, [string]$keyword) {
    $kind = 'all'; $geom = ''
    $kw = @('gis', 'gdb', 'shp')
    if ($keyword) { $kw += $keyword.ToLowerInvariant() }
    $tokens = New-Object Collections.Generic.List[string]
    foreach ($tok in ($text -split '\s+')) {
        $t = $tok.Trim(); if (-not $t) { continue }
        $lower = $t.ToLowerInvariant()
        if ($kw -contains $lower) { continue }
        if ($kindWords.ContainsKey($lower)) { $kind = $kindWords[$lower]; continue }
        if ($geomWords.ContainsKey($lower)) { $geom = $geomWords[$lower]; continue }
        [void]$tokens.Add($lower)
    }
    $syn = Get-Synonyms $settings
    $req = @($tokens | Select-Object -First 8)
    $alt = New-Object Collections.Generic.List[string]
    foreach ($t in $req) {
        if ($syn.ContainsKey($t)) { foreach ($a in $syn[$t]) { if ($alt -notcontains $a) { [void]$alt.Add($a) } } }
    }
    return [pscustomobject]@{ Kind = $kind; Geom = $geom; Tokens = $req; Alts = $alt.ToArray() }
}

function Format-Size([long]$bytes) {
    if ($bytes -le 0) { return '' }
    if ($bytes -ge 1073741824) { return ('{0:N1} GB' -f ($bytes / 1073741824)) }
    if ($bytes -ge 1048576) { return ('{0:N1} MB' -f ($bytes / 1048576)) }
    if ($bytes -ge 1024) { return ('{0:N0} KB' -f ($bytes / 1024)) }
    return ('{0:N0} B' -f $bytes)
}

function Format-Time([long]$ticks) {
    if ($ticks -le 0) { return '' }
    # 不用 FromFileTimeUtc：部分运行时把它算多了 1600 年；自己按秒换算更稳妥
    $u = [long]([math]::Round($ticks / 10000000.0)) - 62135596800
    try { return ([datetime]'1970-01-01T00:00:00Z').AddSeconds($u).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } catch { return '' }
}

function Get-GeomLabel([string]$code, [string]$raw) {
    switch ($code) {
        'A' { return (L 'polygon') }
        'L' { return (L 'polyline') }
        'P' { return (L 'point') }
    }
    if ($raw) { return (L 'table') }
    return (L 'table')
}

function Test-Lens([string]$kind, [string]$code, [string]$kindWant, [string]$geomWant) {
    if ($geomWant) {
        # 容器目录本身不是几何资产，任何几何筛选都不该出现
        if ($kind -eq 'c' -or $kind -eq 'p' -or $kind -eq 'r') { return $false }
        if ($code -ne $geomWant) { return $false }
    }
    switch ($kindWant) {
        'vector' { return ($kind -eq 'v' -or $kind -eq 's') }
        'container' { return ($kind -eq 'c') }
        'project' { return ($kind -eq 'p' -or $kind -eq 'r') }
        default { return $true }
    }
}

function Get-ShortId([string]$kind, [string]$path, [string]$group, [string]$name) {
    $key = $kind + '|' + $path + '|' + $group + '|' + $name
    $md5 = [Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))
        $hex = [BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
        return ($kind + '-' + $hex.Substring(0, 10))
    } finally { $md5.Dispose() }
}

function Get-Subtitle([string]$kind, [string]$code, [string]$raw, [string]$path, [string]$group, [long]$size) {
    $leaf = [IO.Path]::GetFileName($path)
    $folder = [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($path))
    switch ($kind) {
        'v' {
            $s = (Get-GeomLabel $code $raw)
            if ($leaf) { $s = $s + ' · ' + $leaf }
            if ($group) { $s = $s + ' › ' + $group }
            if ($size -gt 0) { $s = $s + ' · ' + (Format-Size $size) }
            return $s
        }
        'c' { return ((L 'containerTag') + ' · ' + [IO.Path]::GetExtension($leaf).TrimStart('.').ToUpperInvariant() + $(if ($size -gt 0) { ' · ' + (Format-Size $size) } else { '' })) }
        's' { return ((L 'shapefile') + ' · ' + $folder + $(if ($size -gt 0) { ' · ' + (Format-Size $size) } else { '' })) }
        'p' { return ((L 'project') + ' · ' + [IO.Path]::GetExtension($leaf).TrimStart('.').ToUpperInvariant() + ' · ' + $folder) }
        'r' { return ((L 'raster') + ' · ' + [IO.Path]::GetExtension($leaf).TrimStart('.').ToUpperInvariant() + ' · ' + $folder) }
    }
    return $path
}

function New-AssetItem($idx, [int]$i, [int]$score) {
    $kind = $idx.K[$i]; $name = $idx.N[$i]; $group = $idx.G[$i]; $path = $idx.P[$i]
    $code = $idx.C[$i]; $raw = $idx.R[$i]; $size = $idx.S[$i]; $ticks = $idx.M[$i]
    $sub = Get-Subtitle $kind $code $raw $path $group $size
    $unix = 0
    if ($ticks -gt 0) { $unix = [long]([math]::Round($ticks / 10000000.0)) - 62135596800 }
    $data = @{ k = $kind; n = $name; g = $group; p = $path; y = $code; r = $raw; s = $size; m = $ticks }
    $id = Get-ShortId $kind $path $group $name
    $props = @{
        Id = $id; Title = $name; Subtitle = $sub; Score = [int][Math]::Max(0, [Math]::Min(100, $score))
        Data = $data; Copy = (Get-LogicalPath $kind $path $group $name)
    }
    if ($unix -gt 0) { $props['Modified'] = $unix }
    if ($size -gt 0) { $props['Size'] = $size }
    if ($kind -eq 'v') {
        $props['Details'] = $true
        $props['Actions'] = @(
            @{ id = 'reveal'; title = (L 'reveal'); key = 'Enter' },
            @{ id = 'copyPath'; title = (L 'copyPath'); key = 'Ctrl+Enter' },
            @{ id = 'openFolder'; title = (L 'openFolder'); key = 'Shift+Enter' }
        )
    } else {
        $props['Path'] = $path
    }
    return (New-WinShunItem @props)
}

function Get-LogicalPath([string]$kind, [string]$path, [string]$group, [string]$name) {
    if ($kind -eq 'v') {
        $parts = @($path.TrimEnd('\'))
        if ($group) { $parts += $group.Trim('\') }
        if ($name) { $parts += $name }
        return ($parts -join '\')
    }
    return $path
}

function Get-LensItems([object]$parsed, [int]$limit) {
    $idx = $script:Idx
    if (-not $idx) { return @() }
    $rows = New-Object Collections.Generic.List[object]
    $n = $idx.Count
    $keys = New-Object 'long[]' $n
    $idxs = New-Object 'int[]' $n
    for ($i = 0; $i -lt $n; $i++) {
        if (-not (Test-Lens $idx.K[$i] $idx.C[$i] $parsed.Kind $parsed.Geom)) { continue }
        $keys[$i] = $idx.M[$i]
        $idxs[$i] = $i
    }
    [Array]::Sort($keys, $idxs)
    $taken = 0
    for ($p = $n - 1; $p -ge 0 -and $taken -lt $limit; $p--) {
        if ($keys[$p] -le 0) { break }
        [void]$rows.Add((New-AssetItem $idx $idxs[$p] 60))
        $taken++
    }
    return $rows
}

function Get-SearchItems([object]$parsed, [int]$limit) {
    $idx = $script:Idx
    if (-not $idx) { return @() }
    $req = @($parsed.Tokens)
    $alts = @($parsed.Alts)
    $n = $idx.Count
    $keys = New-Object 'double[]' $n
    $idxs = New-Object 'int[]' $n
    $nl = $idx.NL; $gl = $idx.GL; $pl = $idx.PL

    for ($i = 0; $i -lt $n; $i++) {
        if (-not (Test-Lens $idx.K[$i] $idx.C[$i] $parsed.Kind $parsed.Geom)) { continue }
        $score = 0.0
        $ok = $true
        foreach ($t in $req) {
            $name = $nl[$i]
            if ($name -eq $t) { $score += 100; continue }
            if ($name.StartsWith($t, [StringComparison]::Ordinal)) { $score += 88; continue }
            if ($name.IndexOf($t, [StringComparison]::Ordinal) -ge 0) { $score += 72; continue }
            if ($gl[$i].IndexOf($t, [StringComparison]::Ordinal) -ge 0) { $score += 55; continue }
            if ($pl[$i].IndexOf($t, [StringComparison]::Ordinal) -ge 0) { $score += 45; continue }
            $ok = $false
            break
        }
        if (-not $ok) { continue }
        foreach ($a in $alts) {
            $name = $nl[$i]
            if ($name.IndexOf($a, [StringComparison]::Ordinal) -ge 0) { $score += 20; continue }
            if ($gl[$i].IndexOf($a, [StringComparison]::Ordinal) -ge 0) { $score += 8; continue }
            if ($pl[$i].IndexOf($a, [StringComparison]::Ordinal) -ge 0) { $score += 4 }
        }
        if ($idx.K[$i] -eq 'v') { $score += 4 } elseif ($idx.K[$i] -eq 'c') { $score += 1 }
        # 同分时让更新的资产靠前（mtime 只做尾数微调，不影响档位）
        if ($score -gt 0) { $score = $score + ([double]$idx.M[$i] / 1e19) }
        $keys[$i] = $score
        $idxs[$i] = $i
    }

    [Array]::Sort($keys, $idxs)
    $rows = New-Object Collections.Generic.List[object]
    $taken = 0
    for ($p = $n - 1; $p -ge 0 -and $taken -lt $limit; $p--) {
        if ($keys[$p] -le 0) { break }
        $sc = [int][Math]::Min(100, [Math]::Floor($keys[$p]))
        [void]$rows.Add((New-AssetItem $idx $idxs[$p] $sc))
        $taken++
    }
    return $rows
}

function Get-SettingsItem([string]$id, [string]$title, [string]$subtitle, [int]$score) {
    return (New-WinShunItem -Id $id -Title $title -Subtitle $subtitle -Score $score -Url 'winshun:settings')
}

function Get-DashboardItems([object]$parsed, [string]$keyword) {
    $idx = $script:Idx
    $kw = $keyword
    if (-not $kw) { $kw = 'gis' }
    $rows = New-Object Collections.Generic.List[object]
    $metaText = ''
    $when = ''
    if ($script:IdxMeta) {
        try { $when = ([datetime]$script:IdxMeta.when).ToString('MM-dd HH:mm') } catch { }
    }
    $rootsText = ''
    if ($script:IdxMeta -and $script:IdxMeta.roots) {
        $rootsText = (@($script:IdxMeta.roots) | ForEach-Object { [IO.Path]::GetFileName($_) } ) -join '、'
    }
    $score = 95
    if ($idx) {
        [void]$rows.Add((New-WinShunItem -Id 'info:counts' -Title (LF 'summary' @($idx.V, $idx.CV)) -Subtitle (LF 'summarySub' @($rootsText, $when)) -Score $score -Invalid))
        $score = 90
        $zh = ($script:Lang -eq 'zh')
        $lensRows = @(
            @{ id = 'lens:polygon'; title = (L 'polygon'); sub = $idx.GeoA; q = $(if ($zh) { '面' } else { 'polygon' }) },
            @{ id = 'lens:polyline'; title = (L 'polyline'); sub = $idx.GeoL; q = $(if ($zh) { '线' } else { 'polyline' }) },
            @{ id = 'lens:point'; title = (L 'point'); sub = $idx.GeoP; q = $(if ($zh) { '点' } else { 'point' }) },
            @{ id = 'lens:table'; title = (L 'table'); sub = $idx.GeoN; q = $(if ($zh) { '表' } else { 'table' }) },
            @{ id = 'lens:container'; title = (L 'container'); sub = $idx.CV; q = $(if ($zh) { '容器' } else { 'container' }) },
            @{ id = 'lens:project'; title = ((L 'project') + ' / ' + (L 'raster')); sub = ($idx.PV + $idx.RV); q = $(if ($zh) { '工程' } else { 'project' }) }
        )
        foreach ($r in $lensRows) {
            [void]$rows.Add(@{
                    id = $r.id; title = ('{0} · {1}' -f $r.title, $r.sub)
                    subtitle = (L 'allSub'); score = $score; setQuery = ($kw + ' ' + $r.q + ' ')
                })
            $score = $score - 5
        }
    } else {
        [void]$rows.Add((New-WinShunItem -Id 'info:empty' -Title (L 'empty') -Subtitle (L 'emptySub') -Score 90 -Invalid))
        $score = 80
    }
    [void]$rows.Add((New-WinShunItem -Id 'action:reindex' -Title (L 'renaming') -Subtitle (L 'rebuildSub') -Score 70 -Favorite -Data @{ cmd = 'reindex' }))
    [void]$rows.Add((New-WinShunItem -Id 'action:reindexAll' -Title (L 'rebuildAll') -Subtitle (L 'rebuildAllSub') -Score 60 -Data @{ cmd = 'reindexAll' }))
    [void]$rows.Add((Get-SettingsItem 'action:settings' (L 'openSet') '' 40))
    return $rows
}

$onQuery = {
    param($q, $plugin)
    $script:Inited = $true
    if ($plugin.locale -like 'zh*') { $script:Lang = 'zh' } else { $script:Lang = 'en' }
    if ($plugin.dataDir) { $script:DataDir = [string]$plugin.dataDir }
    if (-not $script:DataDir) { $script:DataDir = Join-Path $PSScriptRoot 'data' }
    if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null }

    Complete-Build
    Load-Index

    $settings = $plugin.settings
    $roots = Get-Roots $settings
    if (-not $script:LastSig) { $script:LastSig = Get-SettingsSignature $settings }
    $keyword = [string]$q.keyword
    if (-not $keyword) { $keyword = 'gis' }
    $text = [string]$q.text

    if ($roots.Count -eq 0) {
        $rows = @(
            (New-WinShunItem -Id 'info:noroots' -Title (L 'noRoots') -Subtitle (L 'noRootsSub') -Score 95 -Invalid -Url 'winshun:settings'),
            (Get-SettingsItem 'action:settings' (L 'openSet') '' 60)
        )
        return $rows
    }

    $willStart = $false
    if (-not $script:Idx) {
        if (-not (Test-BuildRunning)) {
            if (Start-Build $settings $false) { $willStart = $true }
        }
    } else {
        # 目录变了 / 索引太旧 → 后台重建，先用旧索引答
        $sig = Get-SettingsSignature $settings
        $metaSig = ''
        if ($script:IdxMeta) {
            $metaSig = (@($script:IdxMeta.roots) -join '|') + '~' + (@($script:IdxMeta.exclude) -join '|') + '~' + [string](Get-Setting $settings 'maxItems' 20000) + '~' + [string](Get-Setting $settings 'includeProjects' $true) + '~' + [string](Get-Setting $settings 'ogrinfo' '')
        }
        $old = $false
        if ($script:IdxMeta) {
            try { $old = ((Get-Date) - [datetime]$script:IdxMeta.when).TotalHours -ge 12 } catch { $old = $false }
        }
        $autoRefresh = [bool](Get-Setting $settings 'autoRefresh' $true)
        if ((-not (Test-BuildRunning)) -and ($sig -ne $metaSig -or ($autoRefresh -and $old))) { [void](Start-Build $settings $false) }
    }

    if ($willStart) {
        $prog = Get-ProgressInfo
        $line1 = (L 'building')
        $sub = ''
        if ($prog -and $prog.total -gt 0) { $sub = (LF 'statusBuild' @($prog.scanned, $prog.total)) }
        elseif ($roots.Count -gt 0) { $sub = ([string]$roots[0]) }
        Send-Status $line1 0.05 'busy' $null
        return @{
            items = @((New-WinShunItem -Id 'info:building' -Title $line1 -Subtitle $sub -Score 95 -Invalid))
            rerun = 2
        }
    }

    $building = Test-BuildRunning
    if ($building) {
        $prog = Get-ProgressInfo
        if ($prog -and $prog.total -gt 0) {
            Send-Status (LF 'statusBuild' @($prog.scanned, $prog.total)) ([double]$prog.scanned / [double]$prog.total) 'busy' $null
        }
    }

    if (-not $script:Idx) {
        $prog = Get-ProgressInfo
        $sub = ''
        if ($prog) {
            if ($prog.note) { $sub = [string]$prog.note }
            elseif ($prog.phase -eq 'scan') { $sub = (L 'scanning') }
            elseif ($prog.total -gt 0) { $sub = (LF 'statusBuild' @($prog.scanned, $prog.total)) }
        }
        if (-not $sub -and @($roots).Count -gt 0) { $sub = (@($roots)[0]) }
        if ($script:BuildError) { $sub = $script:BuildError }
        $buildItem = (New-WinShunItem -Id 'info:emptyIndex' -Title (L 'building') -Subtitle $sub -Score 95 -Invalid)
        if ($building) {
            # 构建仍在进行：持续返回 rerun，让宿主定时刷新；完成或失败后 $building 为假，不再续刷
            return @{ items = @($buildItem); rerun = 2 }
        }
        return @($buildItem)
    }

    $parsed = Parse-Query $text $settings $keyword
    $limit = 120
    if ($q.limit -gt 0 -and $q.limit -lt $limit) { $limit = [int]$q.limit }

    if ($parsed.Tokens.Count -eq 0 -and -not $parsed.Geom -and $parsed.Kind -eq 'all') {
        $res = @{ items = @(Get-DashboardItems $parsed $keyword); cache = 15 }
        if ($building) { $res.rerun = 2 }
        return $res
    }

    $items = @()
    if ($parsed.Tokens.Count -eq 0) { $items = @(Get-LensItems $parsed $limit) }
    else { $items = @(Get-SearchItems $parsed $limit) }

    if ($items.Count -eq 0) {
        $what = ($parsed.Tokens -join ' ')
        $rows = @(
            (New-WinShunItem -Id 'info:none' -Title ((L 'none') + '「' + $what + '」') -Subtitle (L 'noneSub') -Score 80 -Invalid),
            @{ id = 'info:all'; title = (L 'allSub'); subtitle = ''; score = 60; setQuery = ($keyword + ' ') }
        )
        if ($building) { return @{ items = $rows; rerun = 2 } }
        return $rows
    }
    $res = @{ items = $items; cache = 15 }
    if ($building) { $res.rerun = 2 }
    return $res
}

$onDetails = {
    param($d, $plugin)
    if ($plugin.locale -like 'zh*') { $script:Lang = 'zh' } else { $script:Lang = 'en' }
    $item = $d.item
    $data = $item.data
    if ($null -eq $data) { return @{ text = [string]$item.title } }
    $kind = [string]$data.k
    $typeText = ''
    switch ($kind) {
        'v' { $typeText = (L 'layer') + ' · ' + (Get-GeomLabel ([string]$data.y) ([string]$data.r)) }
        'c' { $typeText = (L 'containerTag') }
        's' { $typeText = (L 'shapefile') }
        'p' { $typeText = (L 'project') }
        'r' { $typeText = (L 'raster') }
    }
    $isZh = ($script:Lang -eq 'zh')
    $lines = New-Object Collections.Generic.List[string]
    [void]$lines.Add(((L 'fName') + [string]$data.n))
    [void]$lines.Add(((L 'fType') + $typeText))
    if ($data.g) { [void]$lines.Add(((L 'fGroup') + [string]$data.g)) }
    [void]$lines.Add(((L 'fPath') + [string]$data.p))
    if ($data.s -gt 0) { [void]$lines.Add(((L 'fSize') + (Format-Size ([long]$data.s)))) }
    if ($data.m -gt 0) { [void]$lines.Add(((L 'fMod') + (Format-Time ([long]$data.m)))) }
    if ($kind -eq 'v') { [void]$lines.Add(''); [void]$lines.Add((L 'hintKeys')) }
    return @{ text = ($lines -join "`r`n") }
}

$onAction = {
    param($a, $plugin)
    if ($plugin.locale -like 'zh*') { $script:Lang = 'zh' } else { $script:Lang = 'en' }
    $item = $a.item
    $data = $item.data
    $act = [string]$a.action
    if ($data -and $data.cmd -eq 'reindex') { $act = 'reindex' }
    if ($data -and $data.cmd -eq 'reindexAll') { $act = 'reindexAll' }

    switch ($act) {
        'reveal' {
            $p = [string]$data.p
            if ($p -and (Test-Path -LiteralPath $p)) { return @(@{ type = 'reveal'; path = $p }, @{ type = 'hide' }) }
            return @(@{ type = 'notify'; text = (L 'gone') }, @{ type = 'hide' })
        }
        'openFolder' {
            $p = [string]$data.p
            if (-not $p) { return @(@{ type = 'hide' }) }
            $parent = [IO.Path]::GetDirectoryName($p)
            if ($parent -and (Test-Path -LiteralPath $parent)) { return @(@{ type = 'open'; path = $parent }, @{ type = 'hide' }) }
            return @(@{ type = 'notify'; text = (L 'gone') }, @{ type = 'hide' })
        }
        'copyPath' {
            $p = [string]$item.copy
            if (-not $p -and $data) { $p = Get-LogicalPath ([string]$data.k) ([string]$data.p) ([string]$data.g) ([string]$data.n) }
            return @(@{ type = 'copy'; text = $p }, @{ type = 'notify'; text = (L 'copied') }, @{ type = 'hide' })
        }
        'open' {
            $p = [string]$data.p
            if ($p -and (Test-Path -LiteralPath $p)) { return @(@{ type = 'open'; path = $p }, @{ type = 'hide' }) }
            return @(@{ type = 'notify'; text = (L 'gone') }, @{ type = 'hide' })
        }
        'reindex' {
            [void](Start-Build $plugin.settings $false)
            return @(@{ type = 'notify'; text = (L 'rebuilding') }, @{ type = 'hide' })
        }
        'reindexAll' {
            [void](Start-Build $plugin.settings $true)
            return @(@{ type = 'notify'; text = (L 'rebuilding') }, @{ type = 'hide' })
        }
    }
    return @(@{ type = 'keep' })
}

$onSettings = {
    param($settings, $plugin)
    if ($plugin.locale -like 'zh*') { $script:Lang = 'zh' } else { $script:Lang = 'en' }
    $script:OgrCache = $null
    if ($plugin.dataDir) { $script:DataDir = [string]$plugin.dataDir }
    if (-not $script:DataDir) { return }
    $sigNew = Get-SettingsSignature $settings
    if ($sigNew -ne $script:LastSig) {
        $script:LastSig = $sigNew
        [void](Start-Build $settings $false)
    }
}

$script:LastSig = ''

Start-WinShunPlugin -Name 'sjzplaning.geosearch' -OnQuery $onQuery -OnAction $onAction -OnDetails $onDetails -OnSettings $onSettings
