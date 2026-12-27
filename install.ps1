[CmdletBinding()]
param([string]$InstallDir = '', [string]$ManifestUrl = '', [switch]$NoPath, [switch]$NoRegistry, [switch]$Uninstall)

& {
    param([string]$OptDir, [string]$OptUrl, [bool]$OptNoPath, [bool]$OptNoReg, [bool]$OptUninst)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $DefaultRepo = 'supeston/GigaCode'
    $DefaultManifestUrl = "https://github.com/$DefaultRepo/releases/latest/download/latest.json"
    $UninstReg = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\GigaCode'
    $MaxBytes = [int64]256 * 1024 * 1024
    $AppTargets = @('gigacode.exe', 'core', 'tui', 'builtin/skills', 'assets')
    $CleanItems = @('gigacode.exe', 'gigacode.exe.old', 'runtime\bun.exe', 'runtime\bun.exe.old', 'core', 'tui', 'builtin\skills', 'assets', 'update-cache.json', '.gc-stage', 'manifest.json', 'uninstall.ps1')

    function Test-Truthy([string]$v) { $v -and ($v.Trim().ToLowerInvariant() -in @('1', 'true', 'yes')) }
    function Has-Prop($o, [string]$n) { ($null -ne $o) -and ($null -ne $o.PSObject.Properties[$n]) }
    function Write-Step([string]$t, [string]$m) { Write-Host ("[{0}] {1}" -f $t, $m) }
    function Test-Sha256([string]$v) { $v -cmatch '^[0-9a-f]{64}$' }
    function Test-SemVer([string]$v) { $v -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$' }
    function Test-Reparse([string]$p) { (Test-Path -LiteralPath $p) -and (((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) }
    function Move-Entry([string]$a, [string]$b) { if ((Get-Item -LiteralPath $a -Force).PSIsContainer) { [IO.Directory]::Move($a, $b) } else { [IO.File]::Move($a, $b) } }
    function Format-Size([int64]$b) { $ic = [Globalization.CultureInfo]::InvariantCulture; if ($b -ge 1048576) { [string]::Format($ic, '{0:0.0} MB', ($b / 1048576.0)) } elseif ($b -ge 1024) { [string]::Format($ic, '{0:0.0} KB', ($b / 1024.0)) } else { "$b B" } }

    function Send-EnvChange {
        try {
            if (-not ('GCEnv.Win32' -as [type])) { Add-Type -Namespace GCEnv -Name Win32 -MemberDefinition '[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr SendMessageTimeoutW(IntPtr h,uint m,UIntPtr w,string l,uint f,uint t,out UIntPtr r);' -ErrorAction Stop | Out-Null }
            $r = [UIntPtr]::Zero; [void][GCEnv.Win32]::SendMessageTimeoutW([IntPtr]0xFFFF, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 1000, [ref]$r)
        } catch {}
    }

    function Resolve-Url([string]$base, [string]$rel) {
        $uri = if ($base) { New-Object Uri((New-Object Uri($base)), $rel) } else { New-Object Uri($rel) }
        if ($uri.UserInfo -or $uri.Fragment) { throw "Invalid URL: $($uri.AbsoluteUri)" }
        if ($uri.Scheme -ne 'https' -and (-not ($uri.Scheme -eq 'http' -and ($uri.Host -eq '127.0.0.1' -or $uri.Host -eq 'localhost')))) { throw "HTTPS is required for remote URLs: $($uri.AbsoluteUri)" }
        return $uri.AbsoluteUri
    }

    function Get-FileSha256([string]$p) {
        $sha = [Security.Cryptography.SHA256]::Create(); $s = [IO.File]::OpenRead($p)
        try { ([BitConverter]::ToString($sha.ComputeHash($s)) -replace '-', '').ToLowerInvariant() } finally { $s.Dispose(); $sha.Dispose() }
    }

    function Test-SafeAppPath([string]$rel) {
        if (-not $rel -or $rel.Contains('\') -or $rel.Contains(':') -or $rel.StartsWith('/') -or $rel.EndsWith('/')) { return $false }
        foreach ($seg in ($rel -split '/')) { if (-not $seg -or $seg.StartsWith('.') -or $seg.EndsWith('.') -or ($seg -notmatch '^[A-Za-z0-9._-]+$')) { return $false } }
        return ($rel -ceq 'gigacode.exe') -or ($rel -cmatch '^(core|tui|assets|builtin/skills)/')
    }

    function Get-ContentHash($filesObj) {
        [string[]]$ks = @($filesObj.PSObject.Properties | ForEach-Object { [string]$_.Name })
        [Array]::Sort($ks, [StringComparer]::Ordinal)
        $pairs = foreach ($k in $ks) { '["{0}","{1}"]' -f $k.Replace('\', '\\').Replace('"', '\"'), $filesObj.PSObject.Properties[$k].Value }
        $sha = [Security.Cryptography.SHA256]::Create()
        try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes('[' + ($pairs -join ',') + ']'))) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    }

    function Read-RemoteManifest([string]$path) {
        $d = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if (-not (Has-Prop $d 'version') -or -not (Has-Prop $d 'runtimeVersion') -or -not (Has-Prop $d 'modules') -or -not (Test-SemVer ([string]$d.version))) { throw 'Invalid latest.json format' }
        $keys = @($d.modules.PSObject.Properties | ForEach-Object { $_.Name })
        if ($keys.Count -ne 2 -or ($keys -notcontains 'runtime') -or ($keys -notcontains 'app')) { throw 'latest.json must contain runtime and app modules' }
        foreach ($name in @('runtime', 'app')) {
            $m = $d.modules.$name; $expFile = if ($name -eq 'runtime') { 'runtime-win-x64.zip' } else { 'gigacode-app.zip' }
            foreach ($f in @('version', 'file', 'url', 'sha256', 'hash', 'size', 'files')) { if (-not (Has-Prop $m $f)) { throw "Missing '$f' in module '$name'" } }
            if ([string]$m.file -ne $expFile -or -not (Test-SemVer ([string]$m.version)) -or -not [string]$m.url -or -not (Test-Sha256 ([string]$m.sha256)) -or -not (Test-Sha256 ([string]$m.hash)) -or [int64]$m.size -le 0 -or [int64]$m.size -gt $MaxBytes) { throw "Invalid metadata in module '$name'" }
            $props = @($m.files.PSObject.Properties); if ($props.Count -eq 0) { throw "Empty file list in module '$name'" }
            $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            foreach ($p in $props) {
                $rel = [string]$p.Name
                if (-not (Test-Sha256 ([string]$p.Value)) -or -not $seen.Add($rel)) { throw "Invalid file entry '$rel' in module '$name'" }
                if (($name -eq 'runtime' -and $rel -cne 'runtime/bun.exe') -or ($name -eq 'app' -and -not (Test-SafeAppPath $rel))) { throw "Disallowed path '$rel' in module '$name'" }
            }
            if ((Get-ContentHash $m.files) -ne [string]$m.hash) { throw "Content hash mismatch in module '$name'" }
        }
        if ([string]$d.modules.runtime.version -ne [string]$d.runtimeVersion) { throw 'runtimeVersion mismatch in latest.json' }
        $appFiles = @($d.modules.app.files.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($req in @('gigacode.exe', 'core/core.js', 'tui/tui.js', 'assets/icon.png')) { if ($appFiles -notcontains $req) { throw "Required file '$req' missing from app module" } }
        return $d
    }

    function Read-LocalManifest([string]$path) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        try {
            $d = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
            if (-not (Has-Prop $d 'version') -or -not (Has-Prop $d 'modules')) { return $null }
            $appSha = if ((Has-Prop $d.modules 'app') -and (Has-Prop $d.modules.app 'sha256')) { [string]$d.modules.app.sha256 } else { '' }
            $files = @(foreach ($mp in $d.modules.PSObject.Properties) {
                if (Has-Prop $mp.Value 'files') { foreach ($fp in $mp.Value.files.PSObject.Properties) { $n = [string]$fp.Name; if ($n -ceq 'runtime/bun.exe' -or (Test-SafeAppPath $n)) { $n } } }
            })
            return [pscustomobject]@{ Version = [string]$d.version; IsLegacy = (-not $appSha); AppSha = $appSha; Files = $files }
        } catch { return $null }
    }

    function Test-ModuleIntact([string]$root, $mod) {
        foreach ($p in $mod.files.PSObject.Properties) {
            $full = Join-Path $root (([string]$p.Name).Replace('/', '\'))
            if (-not (Test-Path -LiteralPath $full -PathType Leaf) -or (Test-Reparse $full) -or (Get-Item -LiteralPath $full -Force).Length -gt $MaxBytes -or (Get-FileSha256 $full) -ne [string]$p.Value) { return $false }
        }
        return $true
    }

    function Find-LocalBun([string]$wantSha) {
        $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $cands = @(Get-Command -Name 'bun.exe' -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
        if ($env:USERPROFILE) { $cands += (Join-Path $env:USERPROFILE '.bun\bin\bun.exe') }
        foreach ($c in $cands) {
            if (-not $c -or -not $seen.Add($c) -or -not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
            try { if ((Get-Item -LiteralPath $c -Force).Length -le $MaxBytes -and (Get-FileSha256 $c) -eq $wantSha) { return $c } } catch {}
        }
        return $null
    }

    function Get-RemoteFile([string]$url, [string]$outFile, [int64]$limit, [bool]$progress) {
        $safe = Resolve-Url '' $url; $sysCurl = Join-Path $env:SystemRoot 'System32\curl.exe'
        $curlCmd = Get-Command 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $curl = if (Test-Path -LiteralPath $sysCurl -PathType Leaf) { $sysCurl } elseif ($curlCmd) { $curlCmd.Source } else { $null }
        if ($curl) {
            $proto = if ($safe.StartsWith('https://', [StringComparison]::OrdinalIgnoreCase)) { '=https' } else { '=http,https' }
            $argsList = New-Object Collections.Generic.List[string]
            foreach ($a in @('--fail', '--location', '--retry', '3', '--retry-delay', '1', '--connect-timeout', '15', '--speed-limit', '10240', '--speed-time', '30', '--proto', $proto, '--proto-redir', $proto, '--user-agent', 'GigaCode-Installer/1.0')) { $argsList.Add($a) }
            if (-not ($env:HTTPS_PROXY -or $env:HTTP_PROXY -or $env:ALL_PROXY)) {
                try {
                    $u = New-Object Uri($safe)
                    if (-not $u.IsLoopback) { $wp = [Net.WebRequest]::GetSystemWebProxy(); if ($wp -and (-not $wp.IsBypassed($u))) { $p = $wp.GetProxy($u); if ($p -and $p.AbsoluteUri -and ($p.AbsoluteUri -ne $u.AbsoluteUri)) { $argsList.Add('--proxy'); $argsList.Add($p.AbsoluteUri) } } }
                } catch {}
            }
            $tty = $false; try { $tty = (-not [Console]::IsOutputRedirected) -and (-not [Console]::IsErrorRedirected) } catch {}
            if (-not ($progress -and $tty)) { $argsList.Add('--silent'); $argsList.Add('--show-error') }
            $argsList.Add('--output'); $argsList.Add($outFile); $argsList.Add('--'); $argsList.Add($safe)
            $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { if ($progress -and $tty) { & $curl @argsList } else { $null = & $curl @argsList 2>&1 }; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $prev }
            if ($code -eq 0 -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
                if ((Get-Item -LiteralPath $outFile -Force).Length -gt $limit) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue; throw "Download exceeds limit of $limit bytes" }
                return
            }
            if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
        }
        $err = $null
        for ($i = 1; $i -le 3; $i++) {
            try {
                if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }
                $req = [Net.HttpWebRequest]::Create($safe); $req.UserAgent = 'GigaCode-Installer/1.0'; $req.Timeout = 30000; $req.ReadWriteTimeout = 30000
                $req.AllowAutoRedirect = $true; $req.MaximumAutomaticRedirections = 10; $req.CachePolicy = New-Object Net.Cache.RequestCachePolicy([Net.Cache.RequestCacheLevel]::NoCacheNoStore)
                $resp = $req.GetResponse()
                try {
                    $null = Resolve-Url '' $resp.ResponseUri.AbsoluteUri; if ([int]$resp.StatusCode -ne 200) { throw "HTTP $([int]$resp.StatusCode)" }
                    $inS = $resp.GetResponseStream(); $outS = [IO.File]::Create($outFile)
                    try { $buf = New-Object byte[] 65536; $tot = [int64]0; while (($n = $inS.Read($buf, 0, $buf.Length)) -gt 0) { $tot += $n; if ($tot -gt $limit) { throw "Download exceeds limit of $limit bytes" }; $outS.Write($buf, 0, $n) } }
                    finally { $outS.Dispose(); $inS.Dispose() }
                } finally { $resp.Close() }
                return
            } catch {
                $err = $_; if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
                if (($_.Exception -is [Net.WebException]) -and $null -ne $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { break }
                if ($i -lt 3) { Start-Sleep -Seconds $i }
            }
        }
        throw "Failed to download ${safe}: $($err.Exception.Message)"
    }

    function Extract-VerifiedZip([string]$zipPath, [string]$stageDir, $mod, [string]$label) {
        if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf) -or (Get-Item -LiteralPath $zipPath -Force).Length -ne [int64]$mod.size) { throw "Archive size mismatch for $label" }
        if ((Get-FileSha256 $zipPath) -ne [string]$mod.sha256) { throw "SHA-256 mismatch for archive $label" }
        $exp = @{}; foreach ($p in $mod.files.PSObject.Properties) { $exp[[string]$p.Name] = [string]$p.Value }
        $prefix = [IO.Path]::GetFullPath($stageDir).TrimEnd('\') + '\'; $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            if ($zip.Entries.Count -ne $exp.Count) { throw "Unexpected entry count in archive $label" }
            $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase); $rem = $MaxBytes
            foreach ($e in $zip.Entries) {
                $raw = [string]$e.FullName
                if ($raw.Contains('\') -or $raw.StartsWith('/') -or $raw.EndsWith('/') -or $raw.Contains(':')) { throw "Unsafe path in ${label}: $raw" }
                foreach ($seg in ($raw -split '/')) { if (-not $seg -or $seg -eq '.' -or $seg -eq '..') { throw "Path traversal in ${label}: $raw" } }
                if (((([int64]$e.ExternalAttributes) -shr 16) -band 0xF000) -eq 0xA000) { throw "Symlink disallowed in ${label}: $raw" }
                if (-not $exp.ContainsKey($raw) -or -not $seen.Add($raw)) { throw "Unlisted or duplicate entry in ${label}: $raw" }
                $dst = [IO.Path]::GetFullPath((Join-Path $stageDir ($raw.Replace('/', '\')))); if (-not $dst.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw "Zip slip in ${label}: $raw" }
                $par = Split-Path -Parent $dst; if (-not (Test-Path -LiteralPath $par)) { New-Item -ItemType Directory -Path $par -Force | Out-Null }
                $sha = [Security.Cryptography.SHA256]::Create(); $inS = $e.Open(); $outS = [IO.File]::Create($dst)
                try {
                    $buf = New-Object byte[] 65536; while (($n = $inS.Read($buf, 0, $buf.Length)) -gt 0) { $rem -= $n; if ($rem -lt 0) { throw "Extracted size limit exceeded for $label" }; [void]$sha.TransformBlock($buf, 0, $n, $buf, 0); $outS.Write($buf, 0, $n) }
                    [void]$sha.TransformFinalBlock($buf, 0, 0); $got = ([BitConverter]::ToString($sha.Hash) -replace '-', '').ToLowerInvariant()
                } finally { $outS.Dispose(); $inS.Dispose(); $sha.Dispose() }
                if ($got -ne $exp[$raw]) { throw "SHA-256 mismatch for '$raw' in $label" }
            }
        } finally { $zip.Dispose() }
    }

    function Invoke-AtomicCommit([string]$root, [string]$stage, [string[]]$targets) {
        $done = New-Object Collections.Generic.List[hashtable]
        try {
            foreach ($rel in ($targets + @('manifest.json'))) {
                $w = $rel.Replace('/', '\'); $dst = Join-Path $root $w; $src = Join-Path $stage $w; $bak = "$dst.old"
                $par = Split-Path -Parent $dst; if (-not (Test-Path -LiteralPath $par)) { New-Item -ItemType Directory -Path $par -Force | Out-Null }
                if (Test-Path -LiteralPath $bak) { try { Remove-Item -LiteralPath $bak -Recurse -Force -ErrorAction Stop } catch { throw "Close running GigaCode processes before updating (locked backup: $bak)" } }
                $ex = Test-Path -LiteralPath $dst; if ($ex) { Move-Entry $dst $bak }; $done.Add(@{ Dst = $dst; Src = $src; Bak = $bak; Ex = $ex }); Move-Entry $src $dst
            }
        } catch {
            for ($i = $done.Count - 1; $i -ge 0; $i--) { $it = $done[$i]; try { if (Test-Path -LiteralPath $it.Dst) { Move-Entry $it.Dst $it.Src }; if ($it.Ex -and (Test-Path -LiteralPath $it.Bak)) { Move-Entry $it.Bak $it.Dst } } catch {} }
            throw
        }
        foreach ($it in $done) {
            if (-not $it.Ex -or -not (Test-Path -LiteralPath $it.Bak)) { continue }
            try { Remove-Item -LiteralPath $it.Bak -Recurse -Force -ErrorAction Stop } catch {
                if ($it.Bak.EndsWith('.exe.old', [StringComparison]::OrdinalIgnoreCase)) { Write-Step 'NOTE' "Running binary kept as $(Split-Path -Leaf $it.Bak); will clean on next launch." }
                else { Write-Step 'WARN' "Could not remove backup $($it.Bak): $($_.Exception.Message)" }
            }
        }
    }

    function Update-UserPath([string]$dir, [bool]$remove) {
        if ($dir.Contains(';')) { Write-Step 'WARN' "Skipping PATH update (path contains ';'): $dir"; return $false }
        $normFn = { param([string]$e) $t = $e.Trim().Trim('"').Replace('/', '\'); while ($t.Length -gt 3 -and $t.EndsWith('\')) { $t = $t.Substring(0, $t.Length - 1) }; $t.ToLowerInvariant() }
        $norm = & $normFn $dir; $sess = @(([string]$env:PATH -split ';') | Where-Object { $_ }); $inSess = @($sess | Where-Object { (& $normFn $_) -eq $norm }).Count -gt 0
        if ($remove -and $inSess) { $env:PATH = (@($sess | Where-Object { (& $normFn $_) -ne $norm }) -join ';') } elseif ((-not $remove) -and (-not $inSess)) { $env:PATH = (($sess + @($dir)) -join ';') }
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true); if ($null -eq $key) { throw 'Cannot open HKCU:\Environment' }
        try {
            $rawObj = $key.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $kind = if ($null -ne $rawObj) { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
            if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) { Write-Step 'WARN' "Skipping PATH update: unsupported registry type ($kind)."; return $false }
            $kept = New-Object Collections.Generic.List[string]; $present = $false; $added = $false
            foreach ($e in (([string]$rawObj) -split ';')) { $t = $e.Trim(); if (-not $t) { continue }; if ((& $normFn $t) -eq $norm) { $present = $true; if ($remove -or $added) { continue }; $added = $true }; $kept.Add($t) }
            if ($remove) { if (-not $present) { return $false }; $key.SetValue('Path', ($kept.ToArray() -join ';'), $kind); Send-EnvChange; return $true }
            if ($present) { return $false }
            $kept.Add($dir); $next = $kept.ToArray() -join ';'; if ($next.Length -ge 32767) { Write-Step 'WARN' 'Skipping PATH update: PATH exceeds 32767 chars.'; return $false }
            $key.SetValue('Path', $next, $kind); Send-EnvChange; return $true
        } finally { $key.Dispose() }
    }

    function Register-Uninstall([string]$root, [string]$ver, [bool]$skipPath) {
        $uPath = Join-Path $root 'uninstall.ps1'
        $uCode = @"
`$ErrorActionPreference='Stop';`$r=Split-Path -Parent `$PSCommandPath;`$reg='$UninstReg'
foreach(`$x in @('gigacode.exe','gigacode.exe.old','runtime\bun.exe','runtime\bun.exe.old','core','tui','builtin\skills','assets','update-cache.json','.gc-stage','manifest.json')){`$p=Join-Path `$r `$x;if(Test-Path -LiteralPath `$p){Remove-Item -LiteralPath `$p -Recurse -Force -EA SilentlyContinue}}
foreach(`$d in @('builtin','runtime')){`$p=Join-Path `$r `$d;if((Test-Path -LiteralPath `$p -PathType Container) -and @(Get-ChildItem -LiteralPath `$p -Force).Count -eq 0){Remove-Item -LiteralPath `$p -Force -EA SilentlyContinue}}
if($([int](-not $skipPath))){try{`$k=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment',`$true);if(`$k){try{`$v=`$k.GetValue('Path',`$null,'DoNotExpandEnvironmentNames');if(`$null -ne `$v){`$kd=`$k.GetValueKind('Path');if(`$kd -in @('String','ExpandString')){`$n=`$r.Trim().Trim('"').Replace('/','\').TrimEnd('\').ToLowerInvariant();`$kept=@((`$v -split ';')|Where-Object{`$e=`$_.Trim();`$e -and `$e.Trim('"').Replace('/','\').TrimEnd('\').ToLowerInvariant() -ne `$n});`$k.SetValue('Path',(`$kept -join ';'),`$kd);try{Add-Type -Namespace GCU -Name W -MemberDefinition '[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr SendMessageTimeoutW(IntPtr h,uint m,UIntPtr w,string l,uint f,uint t,out UIntPtr r);' -EA SilentlyContinue;`$z=[UIntPtr]::Zero;[void][GCU.W]::SendMessageTimeoutW([IntPtr]0xFFFF,0x1A,[UIntPtr]::Zero,'Environment',2,1000,[ref]`$z)}catch{}}}}finally{`$k.Dispose()}}}catch{}}
try{`$u=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$reg,`$false);if(`$u){`$loc=[string]`$u.GetValue('InstallLocation','');`$u.Dispose();if(`$loc.TrimEnd('\').Equals(`$r.TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase)){[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree(`$reg,`$false)}}}catch{}
Remove-Item -LiteralPath `$PSCommandPath -Force -EA SilentlyContinue
if((Test-Path -LiteralPath `$r -PathType Container) -and @(Get-ChildItem -LiteralPath `$r -Force).Count -eq 0){Remove-Item -LiteralPath `$r -Force -EA SilentlyContinue}
Write-Host "GigaCode removed. Preserved workspaces/ and `$env:USERPROFILE\.gigacode."
"@
        [IO.File]::WriteAllText($uPath, $uCode, (New-Object Text.UTF8Encoding($false)))
        $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$uPath`""; $ico = Join-Path $root 'assets\gigacode.ico'; if (-not (Test-Path -LiteralPath $ico -PathType Leaf)) { $ico = Join-Path $root 'gigacode.exe' }
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($UninstReg)
        try {
            $vals = @{ DisplayName = 'GigaCode'; DisplayVersion = $ver; Publisher = 'GigaCode Community'; InstallLocation = $root; DisplayIcon = $ico; UninstallString = $cmd; QuietUninstallString = $cmd }
            foreach ($k in $vals.Keys) { $key.SetValue($k, $vals[$k]) }; $key.SetValue('NoModify', 1, [Microsoft.Win32.RegistryValueKind]::DWord); $key.SetValue('NoRepair', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
        } finally { $key.Dispose() }
    }

    function Invoke-Uninstall([string]$root, [bool]$skipPath, [bool]$skipReg) {
        Write-Step 'GigaCode' "Uninstalling from $root"
        if (Test-Path -LiteralPath $root) {
            if (Test-Reparse $root) { throw "Refusing to uninstall from a symlink directory: $root" }
            $local = Read-LocalManifest (Join-Path $root 'manifest.json')
            if ($local) {
                foreach ($rel in $local.Files) {
                    $f = Join-Path $root ($rel.Replace('/', '\')); if (Test-Path -LiteralPath $f -PathType Leaf) { Remove-Item -LiteralPath $f -Force }
                    $p = Split-Path -Parent $f; while ($p -and (-not $p.TrimEnd('\').Equals($root.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) -and (Test-Path -LiteralPath $p -PathType Container) -and (@(Get-ChildItem -LiteralPath $p -Force).Count -eq 0)) { Remove-Item -LiteralPath $p -Force; $p = Split-Path -Parent $p }
                }
            }
            foreach ($rel in $CleanItems) { $p = Join-Path $root $rel; if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force } }
            foreach ($d in @('builtin', 'runtime')) { $p = Join-Path $root $d; if ((Test-Path -LiteralPath $p -PathType Container) -and (@(Get-ChildItem -LiteralPath $p -Force).Count -eq 0)) { Remove-Item -LiteralPath $p -Force } }
            if (@(Get-ChildItem -LiteralPath $root -Force).Count -eq 0) { Remove-Item -LiteralPath $root -Force } else { Write-Step 'KEEP' "Preserved user data in $root (such as workspaces/)." }
        } else { Write-Step 'INFO' "Install directory not found: $root" }
        if (-not $skipPath -and (Update-UserPath $root $true)) { Write-Step 'PATH' "Removed $root from user PATH." }
        if (-not $skipReg) {
            $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($UninstReg, $false)
            if ($null -ne $k) { $loc = [string]$k.GetValue('InstallLocation', ''); $k.Dispose(); if ($loc -and $loc.TrimEnd('\').Equals($root.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($UninstReg, $false); Write-Step 'REG' 'Removed Windows Uninstall registry entry.' } }
        }
        Write-Step 'DONE' "GigaCode uninstalled. Profile data in $env:USERPROFILE\.gigacode was preserved."
    }

    $win = ($env:OS -eq 'Windows_NT') -or ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT)
    $isWinVar = Get-Variable -Name IsWindows -ErrorAction SilentlyContinue; if ($null -ne $isWinVar -and (-not $isWinVar.Value)) { $win = $false }
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    if (-not $win -or (-not [Environment]::Is64BitOperatingSystem) -or ($arch -ne 'AMD64')) { throw "GigaCode supports 64-bit Windows (x64) only (detected: $arch)." }
    try { $tls = [Net.SecurityProtocolType]::Tls12; if ([Enum]::IsDefined([Net.SecurityProtocolType], 12288)) { $tls = $tls -bor ([Net.SecurityProtocolType]12288) }; [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor $tls } catch { try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {} }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

    $rawDir = if ($OptDir) { $OptDir } elseif ($env:GIGACODE_INSTALL_DIR) { $env:GIGACODE_INSTALL_DIR } else { if (-not $env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set. Specify GIGACODE_INSTALL_DIR.' }; Join-Path $env:LOCALAPPDATA 'GigaCode' }
    $root = [IO.Path]::GetFullPath($rawDir).TrimEnd('\')
    if (-not $root -or $root -eq [IO.Path]::GetPathRoot($root).TrimEnd('\')) { throw "Unsafe installation path: $root" }
    foreach ($seg in ($root -split '[\\/]')) { if ($seg.Equals('.gigacode', [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe installation path (cannot install inside .gigacode): $root" } }
    $skipPath = $OptNoPath -or (Test-Truthy $env:GIGACODE_NO_PATH); $skipReg = $OptNoReg -or (Test-Truthy $env:GIGACODE_NO_REGISTRY)
    if ($OptUninst -or (Test-Truthy $env:GIGACODE_UNINSTALL)) { Invoke-Uninstall $root $skipPath $skipReg; return }

    $rawUrl = if ($OptUrl) { $OptUrl } elseif ($env:GIGACODE_MANIFEST_URL) { $env:GIGACODE_MANIFEST_URL } else { $DefaultManifestUrl }
    $manifestUrl = Resolve-Url '' $rawUrl
    $tempDir = Join-Path ([IO.Path]::GetTempPath()) ('gigacode-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null; $stageDir = $null
    try {
        Write-Step '1/4' "Checking latest release ($manifestUrl)"
        $manifestFile = Join-Path $tempDir 'latest.json'; Get-RemoteFile $manifestUrl $manifestFile (1024 * 1024) $false
        $remote = Read-RemoteManifest $manifestFile; $localPath = Join-Path $root 'manifest.json'; $local = Read-LocalManifest $localPath
        $hadFiles = (Test-Path -LiteralPath $localPath -PathType Leaf) -or (Test-Path -LiteralPath (Join-Path $root 'gigacode.exe') -PathType Leaf)
        $rtMod = $remote.modules.runtime; $appMod = $remote.modules.app; $needRt = -not (Test-ModuleIntact $root $rtMod)
        $needApp = -not ($local -and (-not $local.IsLegacy) -and ($local.AppSha -eq [string]$appMod.sha256) -and (Test-ModuleIntact $root $appMod))
        $label = if (-not $hadFiles) { "Fresh install $($remote.version)" } elseif ($null -eq $local) { "Repairing $($remote.version) (manifest missing or invalid)" } elseif ($local.IsLegacy) { "Migrating $($local.Version) -> $($remote.version)" } elseif ($local.Version -ne [string]$remote.version) { "Updating $($local.Version) -> $($remote.version)" } elseif ($needRt -or $needApp) { "Repairing $($remote.version)" } else { "Already up to date ($($remote.version))" }
        Write-Step '2/4' "$label -> $root"

        if ($needRt -or $needApp) {
            if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
            foreach ($rel in @('', 'builtin', 'runtime', 'core', 'tui', 'assets', 'builtin/skills', 'gigacode.exe', 'runtime/bun.exe')) {
                $chk = if ($rel) { Join-Path $root ($rel.Replace('/', '\')) } else { $root }; if (Test-Reparse $chk) { throw "Refusing to install over symlink or junction: $chk" }
            }
            $localBun = $null; $rtZip = Join-Path $tempDir ([string]$rtMod.file); $appZip = Join-Path $tempDir ([string]$appMod.file); $wantBunSha = [string]$rtMod.files.'runtime/bun.exe'
            if ($needRt) {
                $localBun = Find-LocalBun $wantBunSha
                if ($localBun) { Write-Step 'SKIP' "Using matching local bun.exe (SHA-256 verified, skipping $(Format-Size ([int64]$rtMod.size)) download)." }
                else { Write-Step 'GET' "Downloading runtime ($($rtMod.file), $(Format-Size ([int64]$rtMod.size)))..."; Get-RemoteFile (Resolve-Url $manifestUrl ([string]$rtMod.url)) $rtZip ([int64]$rtMod.size) $true }
            } else { Write-Step 'SKIP' "Runtime matches SHA-256 (skipping $(Format-Size ([int64]$rtMod.size)) download)." }
            if ($needApp) { Write-Step 'GET' "Downloading app ($($appMod.file), $(Format-Size ([int64]$appMod.size)))..."; Get-RemoteFile (Resolve-Url $manifestUrl ([string]$appMod.url)) $appZip ([int64]$appMod.size) $true }
            else { Write-Step 'SKIP' 'App files already match SHA-256.' }

            Write-Step '3/4' 'Verifying SHA-256 and applying update atomically...'
            $stageDir = Join-Path $root '.gc-stage'; if (Test-Path -LiteralPath $stageDir) { Remove-Item -LiteralPath $stageDir -Recurse -Force }
            New-Item -ItemType Directory -Path $stageDir -Force | Out-Null; $changes = New-Object Collections.Generic.List[string]
            if ($needRt) {
                if ($localBun) { $stageBun = Join-Path $stageDir 'runtime\bun.exe'; New-Item -ItemType Directory -Path (Split-Path -Parent $stageBun) -Force | Out-Null; [IO.File]::Copy($localBun, $stageBun, $true); if ((Get-FileSha256 $stageBun) -ne $wantBunSha) { throw 'Local bun.exe SHA-256 changed during copy' } }
                else { Extract-VerifiedZip $rtZip $stageDir $rtMod 'runtime' }
                $changes.Add('runtime/bun.exe')
            }
            if ($needApp) { Extract-VerifiedZip $appZip $stageDir $appMod 'app'; foreach ($t in $AppTargets) { $changes.Add($t) } }
            Copy-Item -LiteralPath $manifestFile -Destination (Join-Path $stageDir 'manifest.json') -Force
            Invoke-AtomicCommit $root $stageDir $changes.ToArray()
        } else { Write-Step '3/4' 'All files verified intact; nothing to download.' }

        Write-Step '4/4' 'Configuring environment and verifying installation...'
        $pathAdded = if (-not $skipPath) { Update-UserPath $root $false } else { $false }
        if (-not $skipReg) { Register-Uninstall $root ([string]$remote.version) $skipPath }
        $exe = Join-Path $root 'gigacode.exe'; if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Verification failed: $exe not found" }
        $verOut = (& $exe --version 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $verOut -ne [string]$remote.version) { throw "Verification failed: gigacode.exe --version returned '$verOut' (exit $LASTEXITCODE), expected '$($remote.version)'" }
        Write-Step 'OK' "GigaCode $verOut is ready in $root"
        if (-not $skipPath) {
            if ($pathAdded -and $env:PROMPT) { Write-Step 'TIP' "PATH updated. Open a new CMD window to run 'gigacode', or run `"$exe`" now." }
            elseif ($pathAdded) { Write-Step 'TIP' "PATH updated for this PowerShell session and new terminals. Run 'gigacode' in any project folder." }
            else { Write-Step 'TIP' "Run 'gigacode' in any project folder." }
        }
    } finally {
        if ($stageDir -and (Test-Path -LiteralPath $stageDir)) { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
} $InstallDir $ManifestUrl $NoPath.IsPresent $NoRegistry.IsPresent $Uninstall.IsPresent
