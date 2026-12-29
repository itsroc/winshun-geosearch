# GIS 索引构建（由 main.ps1 在后台 runspace 中运行；不向 stdout 写任何东西）
# 读 $env:WS_BUILD_CFG 指向的配置，产出：
#   <dataDir>\index.tsv            索引（TSV，每行一个资产）
#   <dataDir>\meta.json            构建信息（时间、计数）
#   <dataDir>\containers.tsv       容器目录缓存（按 mtime 复用，重建时不再解析没变的 gdb）
#   <dataDir>\build-progress.json  进度（查询时显示在结果行 / 插件卡片上）
#   <dataDir>\build.log            构建日志
$ErrorActionPreference = 'Stop'

$cfgPath = $env:WS_BUILD_CFG
if (-not $cfgPath -or -not (Test-Path -LiteralPath $cfgPath)) { return }
$cfg = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8) | ConvertFrom-Json

$dataDir = [string]$cfg.dataDir
$indexPath = Join-Path $dataDir 'index.tsv'
$indexTmp = Join-Path $dataDir 'index.tsv.tmp'
$metaPath = Join-Path $dataDir 'meta.json'
$cachePath = Join-Path $dataDir 'containers.tsv'
$progPath = Join-Path $dataDir 'build-progress.json'
$logPath = Join-Path $dataDir 'build.log'
$utf8 = New-Object Text.UTF8Encoding($false)
$script:truncated = $false

function Write-Text([string]$path, [string]$text) { [IO.File]::WriteAllText($path, $text, $utf8) }
function Write-Prog([string]$phase, [int]$scanned, [int]$total, [int]$items, [string]$note) {
    try {
        Write-Text $progPath (ConvertTo-Json ([ordered]@{
                    phase = $phase; scanned = $scanned; total = $total; items = $items
                    note = $note; when = (Get-Date).ToString('s')
                }) -Compress)
    } catch { }
}
function Write-Log([string]$text) {
    try { [IO.File]::AppendAllText($logPath, ((Get-Date).ToString('HH:mm:ss') + '  ' + $text + "`r`n"), $utf8) } catch { }
}
function Clean([string]$s) {
    if ($null -eq $s) { return '' }
    return ($s -replace "[`t`r`n]", ' ').Trim()
}
function Row([string]$kind, [string]$name, [string]$group, [string]$path, [string]$code, [string]$raw, [long]$size, [long]$ticks) {
    return (@($kind, (Clean $name), (Clean $group), (Clean $path), $code, (Clean $raw), [string]$size, [string]$ticks) -join "`t")
}

function Find-Ogr([string]$explicit) {
    if ($explicit) {
        $p = [Environment]::ExpandEnvironmentVariables($explicit)
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $cmd = Get-Command 'ogrinfo.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    # 直接列目录找 QGIS / OSGeo4W / GDAL（PowerShell 5.1 里 -Path 通配加 -Recurse 不可靠）
    $bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)
    $found = New-Object Collections.Generic.List[object]
    foreach ($base in $bases) {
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
        return ($found | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName)
    }
    return ''
}

function Start-Ogr([string]$ogr, [string]$target) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $ogr
    $psi.Arguments = '-ro -q -so "' + $target + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    try {
        $proc = [Diagnostics.Process]::Start($psi)
        return @{ proc = $proc; out = $proc.StandardOutput.ReadToEndAsync(); err = $proc.StandardError.ReadToEndAsync() }
    } catch {
        return @{ error = [string]$_.Exception.Message }
    }
}

function Receive-Ogr($job, [int]$timeoutMs) {
    if ($null -eq $job -or $job.error) {
        $msg = ''
        if ($job) { $msg = [string]$job.error }
        return @{ layers = @(); error = $msg }
    }
    $proc = $job.proc
    try {
        if (-not $proc.WaitForExit($timeoutMs)) {
            try { $proc.Kill() } catch { }
            return @{ layers = @(); error = '解析超时' }
        }
        $out = $job.out.Result
        $errText = $job.err.Result
        if ($proc.ExitCode -ne 0) {
            $msg = Clean $errText
            if (-not $msg) { $msg = 'ogrinfo 退出码 ' + $proc.ExitCode }
            return @{ layers = @(); error = $msg.Substring(0, [Math]::Min(160, $msg.Length)) }
        }
        $layers = New-Object Collections.Generic.List[object]
        $group = ''
        $numbered = New-Object Collections.Generic.List[object]
        foreach ($line in ($out -split "`r?`n")) {
            if ($line -match '^\s*Group\s+(.+?):\s*$') { $group = $Matches[1].Trim(); continue }
            if ($line -match '^\s*Layer:\s+(.+?)\s+\(([^()]+)\)\s*$') {
                [void]$layers.Add(@((Clean $Matches[1]), (Clean $Matches[2]), (Clean $group)))
                continue
            }
            # Personal GDB / 无 Layer: 前缀的驱动会输出 "1: GHZBB (None)"
            if ($line -match '^\s*\d+:\s+(.+?)\s+\(([^()]*)\)\s*$') {
                [void]$numbered.Add(@((Clean $Matches[1]), (Clean $Matches[2]), (Clean $group)))
            }
        }
        if ($layers.Count -eq 0 -and $numbered.Count -gt 0) { $layers = $numbered }
        return @{ layers = $layers; error = '' }
    } catch {
        return @{ layers = @(); error = [string]$_.Exception.Message }
    } finally {
        try { $proc.Dispose() } catch { }
    }
}

function Get-ShpGeom([string]$path) {
    try {
        $fs = [IO.File]::OpenRead($path)
        try {
            $buf = New-Object byte[] 100
            if ($fs.Read($buf, 0, 100) -lt 100) { return @{ code = 'N'; raw = '' } }
        } finally { $fs.Dispose() }
        # Shapefile：文件码是 big-endian，形状类型（偏移 32）是 little-endian
        $type = [BitConverter]::ToInt32($buf, 32)
        switch ($type) {
            1 { return @{ code = 'P'; raw = 'Point' } }
            11 { return @{ code = 'P'; raw = 'PointZ' } }
            21 { return @{ code = 'P'; raw = 'PointM' } }
            8 { return @{ code = 'P'; raw = 'MultiPoint' } }
            18 { return @{ code = 'P'; raw = 'MultiPointZ' } }
            28 { return @{ code = 'P'; raw = 'MultiPointM' } }
            3 { return @{ code = 'L'; raw = 'Polyline' } }
            13 { return @{ code = 'L'; raw = 'PolylineZ' } }
            23 { return @{ code = 'L'; raw = 'PolylineM' } }
            5 { return @{ code = 'A'; raw = 'Polygon' } }
            15 { return @{ code = 'A'; raw = 'PolygonZ' } }
            25 { return @{ code = 'A'; raw = 'PolygonM' } }
            default { return @{ code = 'N'; raw = '' } }
        }
    } catch { return @{ code = 'N'; raw = '' } }
}

function Get-DirSize([string]$path) {
    $sum = [long]0
    try {
        foreach ($f in [IO.Directory]::GetFiles($path)) {
            try {
                $fi = New-Object IO.FileInfo($f)
                if (Test-Reparse $fi) { continue }
                $sum += $fi.Length
            } catch { }
        }
    } catch { }
    return $sum
}

# ---------- 扫描 ----------
$assets = New-Object Collections.Generic.List[string]
$containers = New-Object Collections.Generic.List[object]
$maxItems = [int]$cfg.maxItems
if ($maxItems -le 0) { $maxItems = 20000 }
$includeProjects = [bool]$cfg.includeProjects
$excludes = @($cfg.exclude | Where-Object { $_ })
$projectExt = @('.mxd', '.aprx', '.qgz', '.qgs', '.lyr', '.lyrx', '.qml', '.mpk')
$rasterExt = @('.tif', '.tiff', '.img', '.dem', '.vrt', '.kmz', '.kml', '.mrf')
$started = Get-Date
$cntS = 0; $cntP = 0; $cntR = 0

function Test-Reparse([IO.FileSystemInfo]$info) {
    return (($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Test-Excluded([string]$path) {
    $leaf = [IO.Path]::GetFileName($path).ToLowerInvariant()
    if ($leaf -eq '.git' -or $leaf -eq '.svn' -or $leaf -eq '.hg' -or $leaf -eq 'node_modules' -or $leaf -eq '$recycle.bin') { return $true }
    $lower = $path.ToLowerInvariant()
    foreach ($pat in $excludes) {
        $p = ([string]$pat).Trim()
        if (-not $p) { continue }
        $pl = $p.ToLowerInvariant()
        if ($leaf -eq $pl -or $lower.Contains($pl)) { return $true }
    }
    return $false
}

$stack = New-Object Collections.Generic.Stack[string]
foreach ($r in @($cfg.roots)) {
    if (-not $r) { continue }
    $p = ([string]$r).Trim()
    if (Test-Path -LiteralPath $p) { $stack.Push($p) }
}
$dirs = 0

while ($stack.Count -gt 0) {
    if ($assets.Count -ge $maxItems) { $script:truncated = $true; break }
    $dir = $stack.Pop()
    $dirs++
    if (($dirs % 500) -eq 0) { Write-Prog 'scan' $dirs 0 $assets.Count '' }

    $di = New-Object IO.DirectoryInfo($dir)
    if (-not $di.Exists) {
        $fi2 = New-Object IO.FileInfo($dir)
        if ($fi2.Exists) {
            if ((Test-Reparse $fi2) -or (Test-Excluded $fi2.FullName)) { continue }
            $ext0 = $fi2.Extension.ToLowerInvariant()
            if ($ext0 -eq '.mdb') {
                [void]$containers.Add(@{ path = $fi2.FullName; name = $fi2.Name; ticks = $fi2.LastWriteTimeUtc.Ticks; size = $fi2.Length })
            } elseif ($ext0 -eq '.shp') {
                $g = Get-ShpGeom $fi2.FullName
                [void]$assets.Add((Row 's' ([IO.Path]::GetFileNameWithoutExtension($fi2.Name)) '' $fi2.FullName $g.code $g.raw $fi2.Length $fi2.LastWriteTimeUtc.Ticks))
                $cntS++
            }
        }
        continue
    }
    if (Test-Reparse $di) { continue }
    if (Test-Excluded $di.FullName) { continue }

    if ($di.Name.EndsWith('.gdb', [StringComparison]::OrdinalIgnoreCase)) {
        [void]$containers.Add(@{ path = $di.FullName; name = $di.Name; ticks = $di.LastWriteTimeUtc.Ticks; size = (Get-DirSize $di.FullName) })
        continue
    }

    $subs = @(); $files = @()
    try { $subs = [IO.Directory]::GetDirectories($di.FullName) } catch { }
    try { $files = [IO.Directory]::GetFiles($di.FullName) } catch { }

    foreach ($sub in $subs) {
        $si = New-Object IO.DirectoryInfo($sub)
        if (-not $si.Exists) { continue }
        # 与出栈目录走同一套检查：跳过目录联接/符号链接与排除目录，避免读到联接目标或排除库
        if (Test-Reparse $si) { continue }
        if (Test-Excluded $si.FullName) { continue }
        if ($si.Name.EndsWith('.gdb', [StringComparison]::OrdinalIgnoreCase)) {
            [void]$containers.Add(@{ path = $si.FullName; name = $si.Name; ticks = $si.LastWriteTimeUtc.Ticks; size = (Get-DirSize $si.FullName) })
            continue
        }
        [void]$stack.Push($sub)
    }

    foreach ($f in $files) {
        if ($assets.Count -ge $maxItems) { $script:truncated = $true; break }
        $fi = New-Object IO.FileInfo($f)
        if (-not $fi.Exists) { continue }
        # 文件符号链接不跟随到目标：读头/取大小前先跳过
        if (Test-Reparse $fi) { continue }
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -eq '.mdb') {
            [void]$containers.Add(@{ path = $f; name = $fi.Name; ticks = $fi.LastWriteTimeUtc.Ticks; size = $fi.Length })
            continue
        }
        if ($ext -eq '.shp') {
            $g = Get-ShpGeom $f
            [void]$assets.Add((Row 's' ([IO.Path]::GetFileNameWithoutExtension($fi.Name)) '' $f $g.code $g.raw $fi.Length $fi.LastWriteTimeUtc.Ticks))
            $cntS++
            continue
        }
        if ($includeProjects -and ($projectExt -contains $ext -or $rasterExt -contains $ext)) {
            $kind = 'p'; if ($rasterExt -contains $ext) { $kind = 'r' }
            $code = 'N'; if ($ext -eq '.kml' -or $ext -eq '.kmz') { $code = 'A' }
            [void]$assets.Add((Row $kind $fi.Name '' $f $code $ext.TrimStart('.') $fi.Length $fi.LastWriteTimeUtc.Ticks))
            if ($kind -eq 'p') { $cntP++ } else { $cntR++ }
        }
    }
}

$containerRows = New-Object Collections.Generic.List[string]
foreach ($c in $containers) {
    $ext = [IO.Path]::GetExtension($c.name).ToLowerInvariant()
    [void]$containerRows.Add((Row 'c' $c.name '' $c.path 'N' $ext.TrimStart('.') $c.size $c.ticks))
}

# ---------- 容器目录（图层名，靠 ogrinfo 只读解析） ----------
$ogr = Find-Ogr ([string]$cfg.ogrinfo)
Write-Prog 'containers' 0 $containers.Count ($assets.Count + $containerRows.Count) ''

$cache = @{}
if (-not $cfg.clearCache -and (Test-Path -LiteralPath $cachePath)) {
    try {
        foreach ($line in [IO.File]::ReadAllLines($cachePath, [Text.Encoding]::UTF8)) {
            if (-not $line) { continue }
            $f = $line -split "`t"
            if ($f.Count -lt 5) { continue }
            $key = $f[0]
            if (-not $cache.ContainsKey($key)) {
                $cache[$key] = @{ mtime = [long]$f[1]; layers = (New-Object Collections.Generic.List[object]) }
            }
            if ($f[2]) { [void]$cache[$key].layers.Add(@($f[2], $f[3], $f[4])) }
        }
    } catch { Write-Log ('cache read failed: ' + $_.Exception.Message) }
}

$layerRows = New-Object Collections.Generic.List[string]
$containerErrors = 0
$errorSample = ''
$maxContainers = 2000
$pending = New-Object Collections.Generic.List[object]
$processed = 0
$batch = 4

function Add-Layers([object]$c, $layers) {
    foreach ($l in $layers) {
        if (($assets.Count + $layerRows.Count) -ge $maxItems) { $script:truncated = $true; return }
        $raw = Clean $l[1]
        $code = 'N'
        if ($raw -match 'Polygon') { $code = 'A' } elseif ($raw -match 'Line') { $code = 'L' } elseif ($raw -match 'Point') { $code = 'P' }
        [void]$layerRows.Add((Row 'v' $l[0] $l[2] $c.path $code $raw $c.size $c.ticks))
    }
}

foreach ($c in $containers) {
    if ($processed -ge $maxContainers) { $script:truncated = $true; break }
    $processed++
    $key = $c.path.ToLowerInvariant()
    if ($cache.ContainsKey($key) -and $cache[$key].mtime -eq $c.ticks) {
        Add-Layers $c $cache[$key].layers
        continue
    }
    if (-not $ogr) {
        $containerErrors++
        if (-not $errorSample) { $errorSample = (Clean ($c.name + ': 没找到 ogrinfo（可在插件设置里指定路径）')) }
        continue
    }
    $job = Start-Ogr $ogr $c.path
    [void]$pending.Add(@{ container = $c; key = $key; job = $job })
    if ($pending.Count -ge $batch) {
        foreach ($q in $pending) {
            $res = Receive-Ogr $q.job 30000
            if ($res.error) {
                $containerErrors++
                if (-not $errorSample) { $errorSample = (Clean ($q.container.name + ': ' + $res.error)) }
                Write-Log ('container failed: ' + $q.container.path + ' -> ' + $res.error)
            } else {
                $cache[$q.key] = @{ mtime = [long]$q.container.ticks; layers = $res.layers }
                Add-Layers $q.container $res.layers
            }
        }
        $pending.Clear()
        Write-Prog 'containers' $processed $containers.Count ($assets.Count + $layerRows.Count + $containerRows.Count) ''
    }
}
foreach ($q in $pending) {
    $res = Receive-Ogr $q.job 30000
    if ($res.error) {
        $containerErrors++
        if (-not $errorSample) { $errorSample = (Clean ($q.container.name + ': ' + $res.error)) }
        Write-Log ('container failed: ' + $q.container.path + ' -> ' + $res.error)
    } else {
        $cache[$q.key] = @{ mtime = [long]$q.container.ticks; layers = $res.layers }
        Add-Layers $q.container $res.layers
    }
}
Write-Prog 'containers' $processed $containers.Count ($assets.Count + $layerRows.Count + $containerRows.Count) ''

# ---------- 写索引 ----------
$sb = New-Object Text.StringBuilder
foreach ($row in $assets) { [void]$sb.AppendLine($row) }
foreach ($row in $layerRows) { [void]$sb.AppendLine($row) }
foreach ($row in $containerRows) { [void]$sb.AppendLine($row) }
$total = $assets.Count + $layerRows.Count + $containerRows.Count
Write-Text $indexTmp $sb.ToString()
try {
    if (Test-Path -LiteralPath $indexPath) { [IO.File]::Delete($indexPath) }
    [IO.File]::Move($indexTmp, $indexPath)
} catch {
    Write-Log ('index move failed: ' + $_.Exception.Message)
    Copy-Item -LiteralPath $indexTmp -Destination $indexPath -Force
}

# ---------- 写缓存 ----------
$csb = New-Object Text.StringBuilder
foreach ($key in $cache.Keys) {
    $entry = $cache[$key]
    if ($entry.layers.Count -eq 0) { [void]$csb.AppendLine(($key + "`t" + $entry.mtime + "`t`t`t")) ; continue }
    foreach ($l in $entry.layers) {
        [void]$csb.AppendLine(($key + "`t" + $entry.mtime + "`t" + (Clean $l[0]) + "`t" + (Clean $l[1]) + "`t" + (Clean $l[2])))
    }
}
Write-Text $cachePath $csb.ToString()

$counts = [ordered]@{ v = $layerRows.Count; c = $containerRows.Count; s = $cntS; p = $cntP; r = $cntR }
$meta = [ordered]@{
    when        = (Get-Date).ToString('s')
    roots       = @($cfg.roots)
    exclude     = @($cfg.exclude)
    ogrinfo     = $ogr
    counts      = $counts
    total       = $total
    truncated   = $script:truncated
    errors      = $containerErrors
    errorSample = $errorSample
    ms          = [int]((Get-Date) - $started).TotalMilliseconds
}
Write-Text $metaPath (ConvertTo-Json $meta -Depth 5 -Compress)
Write-Prog 'done' $processed $containers.Count $total ''
Write-Log ('done: ' + (ConvertTo-Json $counts -Compress) + ' errors=' + $containerErrors + ' ms=' + $meta.ms + ' ogr=' + $ogr)
