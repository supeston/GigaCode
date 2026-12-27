[CmdletBinding()]
param(
    [string]$InstallDir = '',
    [string]$ManifestUrl = '',
    [switch]$NoPath,
    [switch]$NoRegistry,
    [switch]$Uninstall
)

& {
    param(
        [string]$OptInstallDir,
        [string]$OptManifestUrl,
        [bool]$OptNoPath,
        [bool]$OptNoRegistry,
        [bool]$OptUninstall
    )

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $DefaultRepo = 'supeston/GigaCode'
    $DefaultManifestUrl = "https://github.com/$DefaultRepo/releases/latest/download/latest.json"
    $UninstallRegPath = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\GigaCode'
    $MaxBytes = [int64]256 * 1024 * 1024
    $AppTargets = @('gigacode.exe', 'core', 'tui', 'builtin/skills', 'assets')
    $RuntimeTargets = @('runtime/bun.exe')
    $LegacyNames = @('launcher', 'runtime', 'core', 'tui', 'skills', 'assets')
    $AppStaticFiles = @(
        'gigacode.exe',
        'core/core.js',
        'core/GigaChat4-LICENSE.txt',
        'tui/tui.js',
        'assets/icon.png',
        'assets/gigacode.ico'
    )

    function Test-Truthy([string]$Value) {
        if (-not $Value) { return $false }
        $v = $Value.Trim().ToLowerInvariant()
        return ($v -eq '1' -or $v -eq 'true' -or $v -eq 'yes')
    }

    function Has-Prop($Obj, [string]$Name) {
        if ($null -eq $Obj) { return $false }
        return ($null -ne $Obj.PSObject.Properties[$Name])
    }

    function Format-Size([int64]$Bytes) {
        $ic = [System.Globalization.CultureInfo]::InvariantCulture
        if ($Bytes -ge 1048576) {
            return ([string]::Format($ic, '{0:0.0} MB', ($Bytes / 1048576.0)))
        }
        if ($Bytes -ge 1024) {
            return ([string]::Format($ic, '{0:0.0} KB', ($Bytes / 1024.0)))
        }
        return "$Bytes B"
    }

    function Write-Step([string]$Tag, [string]$Message) {
        Write-Host ("[{0}] {1}" -f $Tag, $Message)
    }

    function Ensure-NativeHelpers {
        if ('GigaCodeInstallerNative' -as [type]) { return $true }
        $code = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;

public static class GigaCodeInstallerNative
{
    private const uint TH32CS_SNAPPROCESS = 0x00000002;
    private static readonly IntPtr HWND_BROADCAST = new IntPtr(0xFFFF);
    private const uint WM_SETTINGCHANGE = 0x001A;
    private const uint SMTO_ABORTIFHUNG = 0x0002;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct PROCESSENTRY32W
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessageTimeoutW(
        IntPtr hWnd, uint msg, UIntPtr wParam, string lParam,
        uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool Process32FirstW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool Process32NextW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static void BroadcastEnvironmentChange()
    {
        UIntPtr result;
        SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, UIntPtr.Zero, "Environment", SMTO_ABORTIFHUNG, 1000, out result);
    }

    public static string GetParentProcessName()
    {
        IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap == IntPtr.Zero || snap == new IntPtr(-1)) return "";
        try
        {
            uint myPid = (uint)Process.GetCurrentProcess().Id;
            uint parentPid = 0;
            PROCESSENTRY32W entry = new PROCESSENTRY32W();
            entry.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
            if (Process32FirstW(snap, ref entry))
            {
                do
                {
                    if (entry.th32ProcessID == myPid)
                    {
                        parentPid = entry.th32ParentProcessID;
                        break;
                    }
                } while (Process32NextW(snap, ref entry));
            }
            if (parentPid == 0) return "";
            entry.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
            if (Process32FirstW(snap, ref entry))
            {
                do
                {
                    if (entry.th32ProcessID == parentPid)
                    {
                        return entry.szExeFile ?? "";
                    }
                } while (Process32NextW(snap, ref entry));
            }
        }
        finally
        {
            CloseHandle(snap);
        }
        return "";
    }
}
'@
        try {
            Add-Type -TypeDefinition $code -ErrorAction Stop | Out-Null
            return $true
        } catch {
            return $false
        }
    }

    function Test-LaunchedFromCmd {
        if (Ensure-NativeHelpers) {
            try {
                $parent = [GigaCodeInstallerNative]::GetParentProcessName()
                if ($parent -and $parent.ToLowerInvariant() -eq 'cmd.exe') {
                    return $true
                }
            } catch {}
        }
        return [bool]($env:PROMPT)
    }

    function Send-EnvironmentChange {
        if (Ensure-NativeHelpers) {
            try {
                [GigaCodeInstallerNative]::BroadcastEnvironmentChange()
            } catch {}
        }
    }

    function Assert-SupportedPlatform {
        $onWindows = ($env:OS -eq 'Windows_NT') -or ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
        $isWinVar = Get-Variable -Name IsWindows -ErrorAction SilentlyContinue
        if ($null -ne $isWinVar -and (-not $isWinVar.Value)) {
            $onWindows = $false
        }
        if (-not $onWindows) {
            throw 'GigaCode supports Windows x64 only.'
        }
        $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
        if ((-not [System.Environment]::Is64BitOperatingSystem) -or ($arch -ne 'AMD64')) {
            throw "GigaCode requires 64-bit Windows (x64). Detected architecture: $arch."
        }
    }

    function Enable-Tls12 {
        try {
            $tls = [Net.SecurityProtocolType]::Tls12
            if ([Enum]::IsDefined([Net.SecurityProtocolType], 12288)) {
                $tls = $tls -bor ([Net.SecurityProtocolType]12288)
            }
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor $tls
        } catch {
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            } catch {}
        }
    }

    function Resolve-SafeInstallDir([string]$RawDir) {
        $target = $RawDir
        if (-not $target) {
            if (-not $env:LOCALAPPDATA) {
                throw 'LOCALAPPDATA is not set. Specify GIGACODE_INSTALL_DIR.'
            }
            $target = Join-Path $env:LOCALAPPDATA 'GigaCode'
        }
        $full = [System.IO.Path]::GetFullPath($target).TrimEnd('\')
        $rootDrive = [System.IO.Path]::GetPathRoot($full).TrimEnd('\')
        if (-not $full -or $full -eq $rootDrive) {
            throw "Unsafe installation path: $full"
        }
        foreach ($seg in ($full -split '[\\/]')) {
            if ($seg.Equals('.gigacode', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Unsafe installation path (cannot install inside .gigacode): $full"
            }
        }
        return $full
    }

    function Resolve-TrustedUrl([string]$BaseUrl, [string]$RelativeOrFull) {
        $uri = $null
        if ($BaseUrl) {
            $uri = New-Object System.Uri((New-Object System.Uri($BaseUrl)), $RelativeOrFull)
        } else {
            $uri = New-Object System.Uri($RelativeOrFull)
        }
        if ($uri.UserInfo -or $uri.Fragment) {
            throw "Invalid URL: $($uri.AbsoluteUri)"
        }
        $isLocal = ($uri.Scheme -eq 'http' -and ($uri.Host -eq '127.0.0.1' -or $uri.Host -eq 'localhost'))
        if ($uri.Scheme -ne 'https' -and (-not $isLocal)) {
            throw "HTTPS is required for remote URLs: $($uri.AbsoluteUri)"
        }
        return $uri.AbsoluteUri
    }

    function Test-Sha256Hex([string]$Value) {
        return ($Value -cmatch '^[0-9a-f]{64}$')
    }

    function Test-SemVer([string]$Value) {
        return ($Value -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$')
    }

    function Get-BytesSha256([byte[]]$Bytes) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            return ([System.BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant()
        } finally {
            $sha.Dispose()
        }
    }

    function Get-FileSha256([string]$Path) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            return ([System.BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant()
        } finally {
            $stream.Dispose()
            $sha.Dispose()
        }
    }

    function Test-ValidSkillPath([string]$Rel) {
        if (-not $Rel.StartsWith('builtin/skills/')) { return $false }
        $rest = $Rel.Substring('builtin/skills/'.Length)
        if (-not $rest.Contains('/')) { return $false }
        foreach ($part in ($rest -split '/')) {
            if (-not $part -or $part.StartsWith('.') -or $part.EndsWith('.') -or ($part -notmatch '^[A-Za-z0-9._-]+$')) {
                return $false
            }
        }
        return $true
    }

    function Test-ValidAppPath([string]$Rel) {
        return ($AppStaticFiles -contains $Rel) -or (Test-ValidSkillPath $Rel)
    }

    function Get-ContentHash($FilesObj) {
        $namesList = New-Object System.Collections.Generic.List[string]
        foreach ($p in $FilesObj.PSObject.Properties) {
            $namesList.Add([string]$p.Name)
        }
        $namesArr = $namesList.ToArray()
        [System.Array]::Sort($namesArr, [System.StringComparer]::Ordinal)
        $pairs = New-Object System.Collections.Generic.List[string]
        foreach ($name in $namesArr) {
            $k = $name.Replace('\', '\\').Replace('"', '\"')
            $v = [string]$FilesObj.PSObject.Properties[$name].Value
            $pairs.Add("[`"$k`",`"$v`"]")
        }
        $json = '[' + ($pairs -join ',') + ']'
        return Get-BytesSha256 ([System.Text.Encoding]::UTF8.GetBytes($json))
    }

    function Assert-ModuleSchema([string]$ModuleName, $Mod) {
        if (-not (Has-Prop $Mod 'version') -or -not (Has-Prop $Mod 'url') -or -not (Has-Prop $Mod 'sha256') -or -not (Has-Prop $Mod 'hash') -or -not (Has-Prop $Mod 'size') -or -not (Has-Prop $Mod 'files')) {
            throw "Missing required fields in manifest module '$ModuleName'"
        }
        $ver = [string]$Mod.version
        $url = [string]$Mod.url
        $sha = [string]$Mod.sha256
        $chash = [string]$Mod.hash
        if (-not (Test-SemVer $ver) -or (-not $url) -or (-not (Test-Sha256Hex $sha)) -or (-not (Test-Sha256Hex $chash))) {
            throw "Invalid metadata in manifest module '$ModuleName'"
        }
        $size = [int64]$Mod.size
        if ($size -le 0 -or $size -gt $MaxBytes) {
            throw "Invalid archive size in manifest module '$ModuleName'"
        }
        $props = @($Mod.files.PSObject.Properties)
        if ($props.Count -eq 0) {
            throw "Empty file list in manifest module '$ModuleName'"
        }
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($p in $props) {
            $name = [string]$p.Name
            $fileHash = [string]$p.Value
            if ((-not (Test-Sha256Hex $fileHash)) -or (-not $seen.Add($name))) {
                throw "Invalid file entry '$name' in module '$ModuleName'"
            }
            $ok = switch ($ModuleName) {
                'runtime'  { $name -eq 'runtime/bun.exe' }
                'app'      { Test-ValidAppPath $name }
                'launcher' { $name -eq 'gigacode.exe' }
                'core'     { $name -eq 'core/core.js' -or $name -eq 'core/GigaChat4-LICENSE.txt' }
                'tui'      { $name -eq 'tui/tui.js' }
                'assets'   { $name -eq 'assets/icon.png' -or $name -eq 'assets/gigacode.ico' }
                'skills'   { Test-ValidSkillPath $name }
                default    { $false }
            }
            if (-not $ok) {
                throw "Disallowed path '$name' in module '$ModuleName'"
            }
        }
        if ((Get-ContentHash $Mod.files) -ne $chash) {
            throw "Content hash mismatch in manifest module '$ModuleName'"
        }
    }

    function Parse-RemoteManifest([string]$Path) {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        $data = $raw | ConvertFrom-Json
        if (-not (Has-Prop $data 'version') -or -not (Has-Prop $data 'runtimeVersion') -or -not (Has-Prop $data 'modules')) {
            throw 'Invalid latest.json format'
        }
        if (-not (Test-SemVer ([string]$data.version))) {
            throw "Invalid release version in latest.json: $($data.version)"
        }
        $keys = @($data.modules.PSObject.Properties | ForEach-Object { $_.Name })
        if ($keys.Count -ne 2 -or ($keys -notcontains 'runtime') -or ($keys -notcontains 'app')) {
            throw 'latest.json must contain exactly two modules: runtime and app'
        }
        $rt = $data.modules.runtime
        $app = $data.modules.app
        if ((-not (Has-Prop $rt 'file')) -or ([string]$rt.file -ne 'runtime-win-x64.zip')) {
            throw 'Invalid runtime archive name in latest.json'
        }
        if ((-not (Has-Prop $app 'file')) -or ([string]$app.file -ne 'gigacode-app.zip')) {
            throw 'Invalid app archive name in latest.json'
        }
        Assert-ModuleSchema 'runtime' $rt
        Assert-ModuleSchema 'app' $app
        if ([string]$rt.version -ne [string]$data.runtimeVersion) {
            throw 'runtimeVersion does not match runtime module version'
        }
        $appNames = @($app.files.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($req in @('gigacode.exe', 'core/core.js', 'tui/tui.js', 'assets/icon.png')) {
            if ($appNames -notcontains $req) {
                throw "Required file '$req' is missing from app module"
            }
        }
        return $data
    }

    function Try-ParseLocalManifest([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        try {
            $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
            $data = $raw | ConvertFrom-Json
            if (-not (Has-Prop $data 'modules') -or -not (Has-Prop $data 'version')) { return $null }
            $keys = @($data.modules.PSObject.Properties | ForEach-Object { $_.Name })
            $isLegacy = ($keys.Count -eq $LegacyNames.Count)
            if ($isLegacy) {
                foreach ($ln in $LegacyNames) {
                    if ($keys -notcontains $ln) { $isLegacy = $false; break }
                }
            }
            if ($isLegacy) {
                $allFiles = New-Object System.Collections.Generic.List[string]
                foreach ($ln in $LegacyNames) {
                    Assert-ModuleSchema $ln $data.modules.$ln
                    foreach ($p in $data.modules.$ln.files.PSObject.Properties) {
                        $allFiles.Add([string]$p.Name)
                    }
                }
                return [pscustomobject]@{
                    Version  = [string]$data.version
                    IsLegacy = $true
                    Runtime  = $data.modules.runtime
                    App      = $null
                    Files    = $allFiles.ToArray()
                }
            }
            $current = Parse-RemoteManifest $Path
            $allFiles = New-Object System.Collections.Generic.List[string]
            foreach ($m in @($current.modules.runtime, $current.modules.app)) {
                foreach ($p in $m.files.PSObject.Properties) {
                    $allFiles.Add([string]$p.Name)
                }
            }
            return [pscustomobject]@{
                Version  = [string]$current.version
                IsLegacy = $false
                Runtime  = $current.modules.runtime
                App      = $current.modules.app
                Files    = $allFiles.ToArray()
            }
        } catch {
            return $null
        }
    }

    function Test-ReparsePoint([string]$Target) {
        if (-not (Test-Path -LiteralPath $Target)) { return $false }
        $item = Get-Item -LiteralPath $Target -Force
        return (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    }

    function Test-ModuleIntact([string]$Root, $Mod) {
        foreach ($p in $Mod.files.PSObject.Properties) {
            $rel = [string]$p.Name
            $want = [string]$p.Value
            $full = Join-Path $Root ($rel.Replace('/', '\'))
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $false }
            if (Test-ReparsePoint $full) { return $false }
            $info = Get-Item -LiteralPath $full -Force
            if ($info.Length -gt $MaxBytes) { return $false }
            if ((Get-FileSha256 $full) -ne $want) { return $false }
        }
        return $true
    }

    function Find-CurlExe {
        $sysCurl = Join-Path $env:SystemRoot 'System32\curl.exe'
        if (Test-Path -LiteralPath $sysCurl -PathType Leaf) { return $sysCurl }
        $cmd = Get-Command -Name 'curl.exe' -CommandType Application -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        return $null
    }

    function Invoke-DotNetDownload([string]$Url, [string]$OutFile, [int64]$LimitBytes) {
        $lastErr = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
                $req = [System.Net.HttpWebRequest]::Create($Url)
                $req.Method = 'GET'
                $req.UserAgent = 'GigaCode-Installer/1.0'
                $req.Timeout = 30000
                $req.ReadWriteTimeout = 60000
                $req.AllowAutoRedirect = $true
                $req.MaximumAutomaticRedirections = 10
                $req.CachePolicy = New-Object System.Net.Cache.RequestCachePolicy([System.Net.Cache.RequestCacheLevel]::NoCacheNoStore)
                $resp = $req.GetResponse()
                try {
                    $null = Resolve-TrustedUrl '' $resp.ResponseUri.AbsoluteUri
                    if ([int]$resp.StatusCode -ne 200) {
                        throw "HTTP $([int]$resp.StatusCode) for $Url"
                    }
                    $inStream = $resp.GetResponseStream()
                    $outStream = [System.IO.File]::Create($OutFile)
                    try {
                        $buf = New-Object byte[] 65536
                        $total = [int64]0
                        while (($read = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
                            $total += $read
                            if ($total -gt $LimitBytes) {
                                throw "Download exceeds limit of $LimitBytes bytes"
                            }
                            $outStream.Write($buf, 0, $read)
                        }
                    } finally {
                        $outStream.Dispose()
                        $inStream.Dispose()
                    }
                } finally {
                    $resp.Close()
                }
                return
            } catch {
                $lastErr = $_
                if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }
                $is404 = ($_.Exception -is [System.Net.WebException]) -and ($null -ne $_.Exception.Response) -and ([int]$_.Exception.Response.StatusCode -eq 404)
                if ($is404 -or $attempt -ge 3) { break }
                Start-Sleep -Seconds $attempt
            }
        }
        throw "Failed to download ${Url}: $($lastErr.Exception.Message)"
    }

    function Invoke-DownloadFile([string]$Url, [string]$OutFile, [int64]$LimitBytes, [bool]$ShowProgress) {
        $safeUrl = Resolve-TrustedUrl '' $Url
        $curl = Find-CurlExe
        if ($curl) {
            $proto = if ($safeUrl.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) { '=https' } else { '=http,https' }
            $curlArgs = New-Object System.Collections.Generic.List[string]
            foreach ($a in @('--fail', '--location', '--retry', '3', '--retry-delay', '1', '--connect-timeout', '15', '--max-time', '300', '--proto', $proto, '--proto-redir', $proto, '--user-agent', 'GigaCode-Installer/1.0')) {
                $curlArgs.Add($a)
            }
            $interactive = $false
            try { $interactive = (-not [Console]::IsOutputRedirected) -and (-not [Console]::IsErrorRedirected) } catch {}
            if ($ShowProgress -and $interactive) {
                $curlArgs.Add('--progress-bar')
            } else {
                $curlArgs.Add('--silent')
                $curlArgs.Add('--show-error')
            }
            $curlArgs.Add('--output')
            $curlArgs.Add($OutFile)
            $curlArgs.Add('--')
            $curlArgs.Add($safeUrl)

            $prevPref = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                if ($ShowProgress -and $interactive) {
                    & $curl @curlArgs
                } else {
                    $null = & $curl @curlArgs 2>&1
                }
                $code = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevPref
            }
            if ($code -eq 0 -and (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
                $size = (Get-Item -LiteralPath $OutFile -Force).Length
                if ($size -gt $LimitBytes) {
                    Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
                    throw "Download exceeds limit of $LimitBytes bytes"
                }
                return
            }
            if (Test-Path -LiteralPath $OutFile) {
                Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            }
        }
        Invoke-DotNetDownload -Url $safeUrl -OutFile $OutFile -LimitBytes $LimitBytes
    }

    function Extract-VerifiedZip([string]$ZipPath, [string]$StageDir, $Mod, [string]$Label) {
        if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
            throw "Downloaded archive not found: $ZipPath"
        }
        $zipInfo = Get-Item -LiteralPath $ZipPath -Force
        if ($zipInfo.Length -ne [int64]$Mod.size) {
            throw "Archive size mismatch for ${Label}: got $($zipInfo.Length), expected $($Mod.size)"
        }
        $actualZipSha = Get-FileSha256 $ZipPath
        if ($actualZipSha -ne ([string]$Mod.sha256)) {
            throw "SHA-256 mismatch for archive $Label"
        }
        $expected = @{}
        foreach ($p in $Mod.files.PSObject.Properties) {
            $expected[[string]$p.Name] = [string]$p.Value
        }
        $stagePrefix = [System.IO.Path]::GetFullPath($StageDir).TrimEnd('\') + '\'
        $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            if ($archive.Entries.Count -ne $expected.Count) {
                throw "Unexpected entry count in archive $Label"
            }
            $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            $remaining = $MaxBytes
            foreach ($entry in $archive.Entries) {
                $rawName = [string]$entry.FullName
                if ($rawName.Contains('\') -or $rawName.StartsWith('/') -or $rawName.EndsWith('/') -or $rawName.Contains(':')) {
                    throw "Unsafe path in archive ${Label}: $rawName"
                }
                foreach ($seg in ($rawName -split '/')) {
                    if (-not $seg -or $seg -eq '.' -or $seg -eq '..') {
                        throw "Path traversal detected in archive ${Label}: $rawName"
                    }
                }
                $unixMode = (([int64]$entry.ExternalAttributes -shr 16) -band 0xF000)
                if ($unixMode -eq 0xA000) {
                    throw "Symlink entry disallowed in archive ${Label}: $rawName"
                }
                if ((-not $expected.ContainsKey($rawName)) -or (-not $seen.Add($rawName))) {
                    throw "Unlisted or duplicate entry in archive ${Label}: $rawName"
                }
                $dstFull = [System.IO.Path]::GetFullPath((Join-Path $StageDir ($rawName.Replace('/', '\'))))
                if (-not $dstFull.StartsWith($stagePrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "Zip slip detected in archive ${Label}: $rawName"
                }
                $parent = Split-Path -Parent $dstFull
                if (-not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                $sha = [System.Security.Cryptography.SHA256]::Create()
                $inStream = $entry.Open()
                $outStream = [System.IO.File]::Create($dstFull)
                try {
                    $buf = New-Object byte[] 65536
                    while (($read = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
                        $remaining -= $read
                        if ($remaining -lt 0) {
                            throw "Extracted size limit exceeded for $Label"
                        }
                        $sha.TransformBlock($buf, 0, $read, $buf, 0) | Out-Null
                        $outStream.Write($buf, 0, $read)
                    }
                    $sha.TransformFinalBlock($buf, 0, 0) | Out-Null
                    $fileSha = ([System.BitConverter]::ToString($sha.Hash) -replace '-', '').ToLowerInvariant()
                } finally {
                    $outStream.Dispose()
                    $inStream.Dispose()
                    $sha.Dispose()
                }
                if ($fileSha -ne $expected[$rawName]) {
                    throw "SHA-256 mismatch for extracted file '$rawName' in $Label"
                }
            }
        } finally {
            $archive.Dispose()
        }
    }

    function Move-PathItem([string]$From, [string]$To) {
        if ((Get-Item -LiteralPath $From -Force).PSIsContainer) {
            [System.IO.Directory]::Move($From, $To)
        } else {
            [System.IO.File]::Move($From, $To)
        }
    }

    function Invoke-AtomicCommit([string]$Root, [string]$StageDir, [string[]]$Targets) {
        $applied = New-Object System.Collections.Generic.List[hashtable]
        try {
            foreach ($rel in ($Targets + @('manifest.json'))) {
                $winRel = $rel.Replace('/', '\')
                $dest = Join-Path $Root $winRel
                $src = Join-Path $StageDir $winRel
                $backup = "$dest.old"
                $parent = Split-Path -Parent $dest
                if (-not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                if (Test-Path -LiteralPath $backup) {
                    try {
                        Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop
                    } catch {
                        throw "Close running GigaCode processes before updating (locked backup: $backup)"
                    }
                }
                $existed = Test-Path -LiteralPath $dest
                if ($existed) {
                    Move-PathItem $dest $backup
                }
                $applied.Add(@{ Dest = $dest; Src = $src; Backup = $backup; Existed = $existed })
                Move-PathItem $src $dest
            }
        } catch {
            for ($i = $applied.Count - 1; $i -ge 0; $i--) {
                $item = $applied[$i]
                try {
                    if (Test-Path -LiteralPath $item.Dest) {
                        Move-PathItem $item.Dest $item.Src
                    }
                    if ($item.Existed -and (Test-Path -LiteralPath $item.Backup)) {
                        Move-PathItem $item.Backup $item.Dest
                    }
                } catch {}
            }
            throw
        }

        foreach ($item in $applied) {
            if ((-not $item.Existed) -or (-not (Test-Path -LiteralPath $item.Backup))) { continue }
            try {
                Remove-Item -LiteralPath $item.Backup -Recurse -Force -ErrorAction Stop
            } catch {
                if ($item.Backup.EndsWith('.exe.old', [System.StringComparison]::OrdinalIgnoreCase)) {
                    Write-Step 'NOTE' "Running binary kept as $(Split-Path -Leaf $item.Backup) and will be cleaned on next launch."
                } else {
                    Write-Step 'WARN' "Could not remove backup $($item.Backup): $($_.Exception.Message)"
                }
            }
        }
    }

    function Normalize-PathEntry([string]$Entry) {
        if (-not $Entry) { return '' }
        $t = $Entry.Trim().Trim('"').Replace('/', '\')
        while ($t.Length -gt 3 -and $t.EndsWith('\')) {
            $t = $t.Substring(0, $t.Length - 1)
        }
        return $t.ToLowerInvariant()
    }

    function Update-SessionPath([string]$DirPath, [bool]$Remove) {
        $targetNorm = Normalize-PathEntry $DirPath
        $parts = New-Object System.Collections.Generic.List[string]
        $found = $false
        if ($env:PATH) {
            foreach ($entry in ($env:PATH -split ';')) {
                if (-not $entry) { continue }
                if ((Normalize-PathEntry $entry) -eq $targetNorm) {
                    $found = $true
                    if ($Remove) { continue }
                }
                $parts.Add($entry)
            }
        }
        if ((-not $Remove) -and (-not $found)) {
            $parts.Add($DirPath)
        }
        $env:PATH = ($parts.ToArray() -join ';')
    }

    function Update-UserPath([string]$DirPath, [bool]$Remove) {
        if ($DirPath.Contains(';')) {
            Write-Step 'WARN' "Skipping PATH update because install path contains ';': $DirPath"
            return [pscustomobject]@{ Updated = $false; AlreadyPresent = $false }
        }
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -eq $key) {
            throw 'Cannot open HKCU:\Environment registry key'
        }
        try {
            $rawObj = $key.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
            $raw = ''
            if ($null -ne $rawObj) {
                $kind = $key.GetValueKind('Path')
                if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                    Write-Step 'WARN' "Skipping PATH update: unsupported HKCU:\Environment\Path registry type ($kind)."
                    return [pscustomobject]@{ Updated = $false; AlreadyPresent = $false }
                }
                $raw = [string]$rawObj
            }
            $targetNorm = Normalize-PathEntry $DirPath
            $kept = New-Object System.Collections.Generic.List[string]
            $present = $false
            $addedTarget = $false
            foreach ($entry in ($raw -split ';')) {
                $trimmed = $entry.Trim()
                if (-not $trimmed) { continue }
                if ((Normalize-PathEntry $trimmed) -eq $targetNorm) {
                    $present = $true
                    if ($Remove -or $addedTarget) { continue }
                    $addedTarget = $true
                }
                $kept.Add($trimmed)
            }
            if ($Remove) {
                if (-not $present) {
                    Update-SessionPath $DirPath $true
                    return [pscustomobject]@{ Updated = $false; AlreadyPresent = $false }
                }
                $newVal = ($kept.ToArray() -join ';')
                $key.SetValue('Path', $newVal, $kind)
                Send-EnvironmentChange
                Update-SessionPath $DirPath $true
                return [pscustomobject]@{ Updated = $true; AlreadyPresent = $true }
            }
            if (-not $present) {
                $kept.Add($DirPath)
                $newVal = ($kept.ToArray() -join ';')
                if ($newVal.Length -ge 32767) {
                    Write-Step 'WARN' 'Skipping PATH update: user PATH exceeds 32767 characters.'
                    return [pscustomobject]@{ Updated = $false; AlreadyPresent = $false }
                }
                $key.SetValue('Path', $newVal, $kind)
                Send-EnvironmentChange
                Update-SessionPath $DirPath $false
                return [pscustomobject]@{ Updated = $true; AlreadyPresent = $false }
            }
            Update-SessionPath $DirPath $false
            return [pscustomobject]@{ Updated = $false; AlreadyPresent = $true }
        } finally {
            $key.Dispose()
        }
    }

    function Write-UninstallScript([string]$Root, [bool]$SkipPath) {
        $scriptPath = Join-Path $Root 'uninstall.ps1'
        $noPathInt = if ($SkipPath) { '1' } else { '0' }
        $body = @'
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$regPath = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\GigaCode'
$skipPath = (__SKIP_PATH__ -eq 1)

function Remove-IfExists([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$manifestPath = Join-Path $root 'manifest.json'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    try {
        $data = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($null -ne $data.modules) {
            foreach ($mp in $data.modules.PSObject.Properties) {
                if ($null -ne $mp.Value.files) {
                    foreach ($fp in $mp.Value.files.PSObject.Properties) {
                        $f = Join-Path $root (([string]$fp.Name).Replace('/', '\'))
                        if (Test-Path -LiteralPath $f -PathType Leaf) {
                            Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            }
        }
    } catch {}
}

foreach ($rel in @('gigacode.exe', 'gigacode.exe.old', 'runtime\bun.exe', 'runtime\bun.exe.old', 'core', 'tui', 'builtin\skills', 'assets', 'update-cache.json', '.gc-stage', 'manifest.json')) {
    Remove-IfExists (Join-Path $root $rel)
}
foreach ($dirRel in @('builtin', 'runtime')) {
    $d = Join-Path $root $dirRel
    if ((Test-Path -LiteralPath $d -PathType Container) -and (@(Get-ChildItem -LiteralPath $d -Force).Count -eq 0)) {
        Remove-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue
    }
}

if (-not $skipPath) {
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -ne $key) {
            try {
                $rawObj = $key.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                if ($null -ne $rawObj) {
                    $kind = $key.GetValueKind('Path')
                    if ($kind -eq [Microsoft.Win32.RegistryValueKind]::String -or $kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                        $normRoot = $root.Trim().Trim('"').Replace('/', '\').TrimEnd('\').ToLowerInvariant()
                        $kept = @(([string]$rawObj -split ';') | Where-Object {
                            $e = $_.Trim()
                            $e -and ($e.Trim('"').Replace('/', '\').TrimEnd('\').ToLowerInvariant() -ne $normRoot)
                        })
                        $key.SetValue('Path', ($kept -join ';'), $kind)
                        try {
                            Add-Type -Namespace GCUninst -Name Native -MemberDefinition '[DllImport("user32.dll",CharSet=CharSet.Unicode)]public static extern IntPtr SendMessageTimeoutW(IntPtr h,uint m,UIntPtr w,string l,uint f,uint t,out UIntPtr r);' -ErrorAction SilentlyContinue
                            $r = [UIntPtr]::Zero
                            [GCUninst.Native]::SendMessageTimeoutW([IntPtr]0xFFFF, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 1000, [ref]$r) | Out-Null
                        } catch {}
                    }
                }
            } finally { $key.Dispose() }
        }
    } catch {}
}

try {
    $u = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($regPath, $false)
    if ($null -ne $u) {
        $loc = [string]$u.GetValue('InstallLocation', '')
        $u.Dispose()
        if ($loc.TrimEnd('\').Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($regPath, $false)
        }
    }
} catch {}

Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
if ((Test-Path -LiteralPath $root -PathType Container) -and (@(Get-ChildItem -LiteralPath $root -Force).Count -eq 0)) {
    Remove-Item -LiteralPath $root -Force -ErrorAction SilentlyContinue
}
Write-Host "GigaCode removed. Preserved workspaces/ and $env:USERPROFILE\.gigacode."
'@
        $body = $body.Replace('__SKIP_PATH__', $noPathInt)
        [System.IO.File]::WriteAllText($scriptPath, $body, (New-Object System.Text.UTF8Encoding($false)))
        return $scriptPath
    }

    function Register-UninstallEntry([string]$Root, [string]$Version, [bool]$SkipPath) {
        $uninstallScript = Write-UninstallScript $Root $SkipPath
        $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$uninstallScript`""
        $iconPath = Join-Path $Root 'assets\gigacode.ico'
        if (-not (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
            $iconPath = Join-Path $Root 'gigacode.exe'
        }
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($UninstallRegPath)
        try {
            $key.SetValue('DisplayName', 'GigaCode', [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('DisplayVersion', $Version, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('Publisher', 'GigaCode Community', [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('InstallLocation', $Root, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('DisplayIcon', $iconPath, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('UninstallString', $cmd, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('QuietUninstallString', $cmd, [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('NoModify', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
            $key.SetValue('NoRepair', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
        } finally {
            $key.Dispose()
        }
    }

    function Unregister-UninstallEntry([string]$Root) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($UninstallRegPath, $false)
        if ($null -eq $key) { return }
        try {
            $loc = [string]$key.GetValue('InstallLocation', '')
        } finally {
            $key.Dispose()
        }
        if ($loc -and $loc.TrimEnd('\').Equals($Root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($UninstallRegPath, $false)
        }
    }

    function Invoke-Uninstall([string]$Root, [bool]$SkipPath, [bool]$SkipRegistry) {
        Write-Step 'GigaCode' "Uninstalling from $Root"
        if (Test-Path -LiteralPath $Root) {
            if (Test-ReparsePoint $Root) {
                throw "Refusing to uninstall from a symlink directory: $Root"
            }
            $manifestPath = Join-Path $Root 'manifest.json'
            $local = Try-ParseLocalManifest $manifestPath
            if ($local) {
                foreach ($rel in $local.Files) {
                    $file = Join-Path $Root ($rel.Replace('/', '\'))
                    if (Test-Path -LiteralPath $file -PathType Leaf) {
                        Remove-Item -LiteralPath $file -Force
                    }
                    $parent = Split-Path -Parent $file
                    while ($parent -and (-not $parent.TrimEnd('\').Equals($Root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase))) {
                        if ((Test-Path -LiteralPath $parent -PathType Container) -and (@(Get-ChildItem -LiteralPath $parent -Force).Count -eq 0)) {
                            Remove-Item -LiteralPath $parent -Force
                            $parent = Split-Path -Parent $parent
                        } else {
                            break
                        }
                    }
                }
            }
            foreach ($rel in @('gigacode.exe', 'gigacode.exe.old', 'runtime\bun.exe', 'runtime\bun.exe.old', 'core', 'tui', 'builtin\skills', 'assets', 'update-cache.json', '.gc-stage', 'manifest.json', 'uninstall.ps1')) {
                $p = Join-Path $Root $rel
                if (Test-Path -LiteralPath $p) {
                    Remove-Item -LiteralPath $p -Recurse -Force
                }
            }
            foreach ($dirRel in @('builtin', 'runtime')) {
                $d = Join-Path $Root $dirRel
                if ((Test-Path -LiteralPath $d -PathType Container) -and (@(Get-ChildItem -LiteralPath $d -Force).Count -eq 0)) {
                    Remove-Item -LiteralPath $d -Force
                }
            }
            if (@(Get-ChildItem -LiteralPath $Root -Force).Count -eq 0) {
                Remove-Item -LiteralPath $Root -Force
            } else {
                Write-Step 'KEEP' "Preserved user data in $Root (such as workspaces/)."
            }
        } else {
            Write-Step 'INFO' "Install directory not found: $Root"
        }
        if (-not $SkipPath) {
            $res = Update-UserPath $Root $true
            if ($res.Updated) {
                Write-Step 'PATH' "Removed $Root from user PATH."
            }
        }
        if (-not $SkipRegistry) {
            Unregister-UninstallEntry $Root
            Write-Step 'REG' 'Removed Windows Uninstall registry entry.'
        }
        Write-Step 'DONE' "GigaCode uninstalled. Profile data in $env:USERPROFILE\.gigacode was preserved."
    }

    # --- Main entrypoint ---
    Assert-SupportedPlatform
    Enable-Tls12
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $rawDir = if ($OptInstallDir) { $OptInstallDir } elseif ($env:GIGACODE_INSTALL_DIR) { $env:GIGACODE_INSTALL_DIR } else { '' }
    $rawUrl = if ($OptManifestUrl) { $OptManifestUrl } elseif ($env:GIGACODE_MANIFEST_URL) { $env:GIGACODE_MANIFEST_URL } else { $DefaultManifestUrl }
    $skipPath = $OptNoPath -or (Test-Truthy $env:GIGACODE_NO_PATH)
    $skipRegistry = $OptNoRegistry -or (Test-Truthy $env:GIGACODE_NO_REGISTRY)
    $doUninstall = $OptUninstall -or (Test-Truthy $env:GIGACODE_UNINSTALL)

    $root = Resolve-SafeInstallDir $rawDir
    if ($doUninstall) {
        Invoke-Uninstall $root $skipPath $skipRegistry
        return
    }

    $manifestUrl = Resolve-TrustedUrl '' $rawUrl
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('gigacode-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    $stageDir = $null

    try {
        Write-Step '1/4' "Checking latest release ($manifestUrl)"
        $manifestFile = Join-Path $tempDir 'latest.json'
        Invoke-DownloadFile -Url $manifestUrl -OutFile $manifestFile -LimitBytes (1024 * 1024) -ShowProgress $false
        $remote = Parse-RemoteManifest $manifestFile

        $localManifestPath = Join-Path $root 'manifest.json'
        $local = Try-ParseLocalManifest $localManifestPath
        $hadAnyFiles = (Test-Path -LiteralPath $localManifestPath -PathType Leaf) -or (Test-Path -LiteralPath (Join-Path $root 'gigacode.exe') -PathType Leaf)

        $rtMod = $remote.modules.runtime
        $appMod = $remote.modules.app

        $needRuntime = $true
        if (Test-ModuleIntact $root $rtMod) {
            $needRuntime = $false
        }
        $needApp = $true
        if ($local -and (-not $local.IsLegacy) -and ($null -ne $local.App) -and ([string]$local.App.sha256 -eq [string]$appMod.sha256) -and (Test-ModuleIntact $root $appMod)) {
            $needApp = $false
        }

        if (-not $hadAnyFiles) {
            $actionLabel = "Fresh install $($remote.version)"
        } elseif ($null -eq $local) {
            $actionLabel = "Repairing $($remote.version) (manifest missing or invalid)"
        } elseif ($local.IsLegacy) {
            $actionLabel = "Migrating $($local.Version) -> $($remote.version)"
        } elseif ($local.Version -ne [string]$remote.version) {
            $actionLabel = "Updating $($local.Version) -> $($remote.version)"
        } elseif ($needRuntime -or $needApp) {
            $actionLabel = "Repairing $($remote.version)"
        } else {
            $actionLabel = "Already up to date ($($remote.version))"
        }

        Write-Step '2/4' "$actionLabel -> $root"

        if ($needRuntime -or $needApp) {
            if (-not (Test-Path -LiteralPath $root)) {
                New-Item -ItemType Directory -Path $root -Force | Out-Null
            }
            foreach ($rel in @('', 'builtin', 'runtime', 'core', 'tui', 'assets', 'builtin/skills', 'gigacode.exe', 'runtime/bun.exe')) {
                $checkPath = if ($rel) { Join-Path $root ($rel.Replace('/', '\')) } else { $root }
                if (Test-ReparsePoint $checkPath) {
                    throw "Refusing to install over symlink or junction: $checkPath"
                }
            }

            $rtZip = Join-Path $tempDir ([string]$rtMod.file)
            $appZip = Join-Path $tempDir ([string]$appMod.file)

            if ($needRuntime) {
                $rtUrl = Resolve-TrustedUrl $manifestUrl ([string]$rtMod.url)
                Write-Step 'GET' "Downloading runtime ($($rtMod.file), $(Format-Size ([int64]$rtMod.size)))..."
                Invoke-DownloadFile -Url $rtUrl -OutFile $rtZip -LimitBytes ([int64]$rtMod.size) -ShowProgress $true
            } else {
                Write-Step 'SKIP' "Runtime matches SHA-256 (skipping $(Format-Size ([int64]$rtMod.size)) download)."
            }

            if ($needApp) {
                $appUrl = Resolve-TrustedUrl $manifestUrl ([string]$appMod.url)
                Write-Step 'GET' "Downloading app ($($appMod.file), $(Format-Size ([int64]$appMod.size)))..."
                Invoke-DownloadFile -Url $appUrl -OutFile $appZip -LimitBytes ([int64]$appMod.size) -ShowProgress $true
            } else {
                Write-Step 'SKIP' 'App files already match SHA-256.'
            }

            Write-Step '3/4' 'Verifying SHA-256 and applying update atomically...'
            $stageDir = Join-Path $root '.gc-stage'
            if (Test-Path -LiteralPath $stageDir) {
                Remove-Item -LiteralPath $stageDir -Recurse -Force
            }
            New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

            $changes = New-Object System.Collections.Generic.List[string]
            if ($needRuntime) {
                Extract-VerifiedZip -ZipPath $rtZip -StageDir $stageDir -Mod $rtMod -Label 'runtime'
                foreach ($t in $RuntimeTargets) { $changes.Add($t) }
            }
            if ($needApp) {
                Extract-VerifiedZip -ZipPath $appZip -StageDir $stageDir -Mod $appMod -Label 'app'
                foreach ($t in $AppTargets) { $changes.Add($t) }
            }
            Copy-Item -LiteralPath $manifestFile -Destination (Join-Path $stageDir 'manifest.json') -Force
            Invoke-AtomicCommit -Root $root -StageDir $stageDir -Targets $changes.ToArray()
        } else {
            Write-Step '3/4' 'All files verified intact; nothing to download.'
        }

        Write-Step '4/4' 'Configuring environment and verifying installation...'
        $pathAdded = $false
        if (-not $skipPath) {
            $pathRes = Update-UserPath $root $false
            $pathAdded = $pathRes.Updated
        }
        if (-not $skipRegistry) {
            Register-UninstallEntry -Root $root -Version ([string]$remote.version) -SkipPath $skipPath
        }

        $exe = Join-Path $root 'gigacode.exe'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
            throw "Verification failed: $exe not found"
        }
        $verOut = (& $exe --version 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $verOut -ne [string]$remote.version) {
            throw "Verification failed: gigacode.exe --version returned '$verOut' (exit $LASTEXITCODE), expected '$($remote.version)'"
        }

        Write-Step 'OK' "GigaCode $verOut is ready in $root"
        if (-not $skipPath) {
            if ($pathAdded -and (Test-LaunchedFromCmd)) {
                Write-Step 'TIP' "PATH was added. Restart your CMD window to run 'gigacode', or run `"$exe`" now."
            } elseif ($pathAdded) {
                Write-Step 'TIP' "PATH updated for new terminals and this PowerShell session. Run 'gigacode' in any project folder."
            } else {
                Write-Step 'TIP' "Run 'gigacode' in any project folder."
            }
        }
    } finally {
        if ($stageDir -and (Test-Path -LiteralPath $stageDir)) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $tempDir) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
} $InstallDir $ManifestUrl $NoPath.IsPresent $NoRegistry.IsPresent $Uninstall.IsPresent
