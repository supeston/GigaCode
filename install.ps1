param([switch]$Update, [switch]$Uninstall)

$installGigaCode = {
    param([switch]$Update, [switch]$Uninstall)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $repo = 'supeston/GigaCode'
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { throw 'LOCALAPPDATA is not set.' }
    $programsDir = [Environment]::GetFolderPath('Programs')
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($programsDir)) { throw 'Start Menu Programs folder is unavailable.' }
    $root = Join-Path $env:LOCALAPPDATA 'GigaCode'
    $bin = [IO.Path]::GetFullPath((Join-Path $root 'bin')).TrimEnd('\')
    $exe = Join-Path $bin 'gigacode.exe'
    $fragment = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\GigaCode'
    $link = Join-Path $programsDir 'GigaCode.lnk'
    $removeScript = Join-Path $root 'uninstall.ps1'
    if ($Update -and $Uninstall) { throw 'Choose -Update or -Uninstall.' }
    if ($Update -and !(Test-Path -LiteralPath $exe)) { throw 'Install GigaCode first.' }

    function Test-BinPath([string]$entry, [bool]$expandVars) {
        $trimmed = $entry.Trim().Trim('"').Trim()
        if (!$trimmed) { return $false }
        $val = if ($expandVars) { [Environment]::ExpandEnvironmentVariables($trimmed) } else { $trimmed }
        $val = $val.Replace('/','\')
        if ($val.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { $val = '\\' + $val.Substring(8) }
        elseif ($val.StartsWith('\\?\')) { $val = $val.Substring(4) }
        if ($val -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)') { return $false }
        try {
            $norm = [IO.Path]::GetFullPath($val).TrimEnd('\')
            if ($norm -match '^[A-Za-z]:$') { $norm = $norm + '\' }
            return $norm -ieq $bin
        } catch { return $false }
    }
    function Remove-ManagedShortcut([string]$lnkPath, $shell) {
        if (!(Test-Path -LiteralPath $lnkPath)) { return }
        $sc = $shell.CreateShortcut($lnkPath)
        $isDirect = $sc.TargetPath -ieq $exe
        $isConhost = ($sc.TargetPath -ieq (Join-Path $env:SystemRoot 'System32\conhost.exe')) -and (([string]$sc.Arguments).Trim().Trim('"') -ieq $exe)
        if ($isDirect -or $isConhost) { [IO.File]::Delete($lnkPath) }
    }
    function Set-GigaPath([bool]$remove) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        try {
            $hasPath = $key.GetValueNames() -contains 'Path'
            $kind = if ($hasPath) { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
            if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                throw "Unsupported HKCU\Environment\Path registry type: $kind"
            }
            $raw = if ($hasPath) { [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') } else { '' }
            $expandVars = $kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString
            $rawEntries = $raw.Split(';')
            $entries = @($rawEntries | Where-Object { !(Test-BinPath $_ $expandVars) })
            $wrote = $false
            if (!$remove) {
                if ($entries.Count -eq $rawEntries.Count) {
                    $hasEntries = ($rawEntries | Where-Object { $_.Trim().Length -gt 0 }).Count -gt 0
                    $rawTrimEnd = $raw.TrimEnd()
                    $next = if (!$hasEntries) { $bin } elseif ($rawTrimEnd.EndsWith(';')) { "$rawTrimEnd$bin" } else { "$rawTrimEnd;$bin" }
                    $key.SetValue('Path', $next, $kind)
                    [IO.File]::WriteAllText("$root\path-added", $bin)
                    $wrote = $true
                }
            } elseif (Test-Path -LiteralPath "$root\path-added") {
                $clean = @($entries | Where-Object { $_.Trim().Length -gt 0 })
                if ($clean.Count -eq 0) {
                    if ($hasPath) { $key.DeleteValue('Path', $false); $wrote = $true }
                } else {
                    $next = $clean -join ';'
                    if ($next -cne $raw) { $key.SetValue('Path', $next, $kind); $wrote = $true }
                }
            } else { return }
        } finally { $key.Dispose() }
        $sessionRaw = [string]$env:Path
        $session = @($sessionRaw.Split(';') | Where-Object { $_.Trim().Length -gt 0 -and !(Test-BinPath $_ $true) })
        if (!$remove) { $session += $bin }
        $env:Path = $session -join ';'
        try {
            if (!('GigaCode.Settings' -as [type])) {
                Add-Type -Namespace GigaCode -Name Settings -MemberDefinition '
                    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
                    public static extern System.IntPtr SendMessageTimeout(System.IntPtr h, uint msg, System.IntPtr w, string l, uint flags, uint timeout, out System.IntPtr result);'
            }
            $result = [IntPtr]::Zero
            [void][GigaCode.Settings]::SendMessageTimeout([IntPtr]65535, 26, [IntPtr]::Zero, 'Environment', 2, 1500, [ref]$result)
        } catch {}
    }
    function Get-VerifiedFile($url, $file, $hash) {
        if ($hash -isnot [string] -or $hash -notmatch '\A[0-9a-f]{64}\z') { throw 'Invalid SHA-256 in latest.json' }
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file -TimeoutSec 300
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $hash) { throw "SHA-256 mismatch: $file" }
    }

    $shell = New-Object -ComObject WScript.Shell
    if ($Uninstall) {
        if (!(Test-Path -LiteralPath $removeScript)) { throw 'No managed GigaCode installation found.' }
        if (Test-Path -LiteralPath "$exe.new") { throw 'Finish the active update first.' }
        [IO.File]::Delete($exe)
        [IO.File]::Delete("$exe.old")
        [IO.File]::Delete("$bin\gigacode-launch.cmd")
        [IO.File]::Delete("$bin\update-cache.json")
        Remove-ManagedShortcut $link $shell
        if ($desktopDir) { Remove-ManagedShortcut (Join-Path $desktopDir 'GigaCode.lnk') $shell }
        [IO.File]::Delete("$fragment\gigacode.json")
        [IO.File]::Delete("$fragment\icon.png")
        Set-GigaPath $true
        [IO.File]::Delete("$root\path-added")
        [IO.File]::Delete($removeScript)
        foreach ($dir in @($fragment,$bin,$root)) {
            if ([IO.Directory]::Exists($dir) -and ![IO.Directory]::GetFileSystemEntries($dir).Length) { [IO.Directory]::Delete($dir) }
        }
        Write-Host 'Removed GigaCode. Kept your .gigacode directory.'
        return
    }

    $base = "https://github.com/$repo/releases"
    $tls = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $tls -bor [Net.SecurityProtocolType]::Tls12
        $meta = Invoke-RestMethod -UseBasicParsing -Uri "$base/latest/download/latest.json" -TimeoutSec 15
        if ($meta.version -isnot [string] -or $meta.version -notmatch '\A(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}\z') { throw 'Invalid release version' }
        $url = "$base/download/v$($meta.version)"
        [void][IO.Directory]::CreateDirectory($bin)
        [void][IO.Directory]::CreateDirectory($fragment)
        [IO.File]::Open("$exe.new", 'CreateNew').Dispose()
        $staged = $true
        try {
            Get-VerifiedFile "$url/gigacode.exe" "$exe.new" $meta.sha256
            Get-VerifiedFile "$url/icon.png" "$fragment\icon.png.new" $meta.iconSha256
            if (Test-Path -LiteralPath $exe) {
                [IO.File]::Delete("$exe.old")
                [IO.File]::Move($exe, "$exe.old")
            }
            try {
                [IO.File]::Move("$exe.new", $exe)
                $staged = $false
            }
            catch {
                if (Test-Path -LiteralPath "$exe.old") { [IO.File]::Move("$exe.old", $exe) }
                throw
            }
            Move-Item -LiteralPath "$fragment\icon.png.new" -Destination "$fragment\icon.png" -Force
        } finally {
            if ($staged) { [IO.File]::Delete("$exe.new") }
            [IO.File]::Delete("$fragment\icon.png.new")
        }
    } finally { [Net.ServicePointManager]::SecurityProtocol = $tls }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($removeScript, ('& {' + $MyInvocation.MyCommand.ScriptBlock.ToString() + '} -Uninstall'), $utf8)
    foreach ($name in 'skills','mcp') { [void][IO.Directory]::CreateDirectory("$env:USERPROFILE\.gigacode\$name") }
    $cmdLine = if ($exe -match '\s') { '"' + $exe + '"' } else { $exe }
    $profileData = @{ profiles = @(@{
        name = 'GigaCode'
        tabTitle = 'GigaCode'
        suppressApplicationTitle = $false
        commandline = $cmdLine
        icon = "$fragment\icon.png"
        startingDirectory = $env:USERPROFILE
    }) }
    [IO.File]::WriteAllText("$fragment\gigacode.json", ($profileData | ConvertTo-Json -Depth 4), $utf8)
    $shortcut = $shell.CreateShortcut($link)
    $shortcut.TargetPath = $exe
    $shortcut.WorkingDirectory = $env:USERPROFILE
    $shortcut.IconLocation = "$exe,0"
    $shortcut.Save()
    Set-GigaPath $false
    Write-Host "GigaCode $($meta.version) installed. Run gigacode in your project directory."
}
& $installGigaCode -Update:$Update -Uninstall:$Uninstall
