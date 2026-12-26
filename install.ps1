param([switch]$Update, [switch]$Uninstall)

$installGigaCode = {
    param([switch]$Update, [switch]$Uninstall)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $repo = 'supeston/GigaCode'
    $root = Join-Path $env:LOCALAPPDATA 'GigaCode'
    $bin = Join-Path $root 'bin'
    $exe = Join-Path $bin 'gigacode.exe'
    $fragment = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\GigaCode'
    $link = Join-Path ([Environment]::GetFolderPath('Programs')) 'GigaCode.lnk'
    $removeScript = Join-Path $root 'uninstall.ps1'
    if ($Update -and $Uninstall) { throw 'Choose -Update or -Uninstall.' }
    if ($Update -and !(Test-Path -LiteralPath $exe)) { throw 'Install GigaCode first.' }

    function Test-BinPath([string]$entry) {
        [Environment]::ExpandEnvironmentVariables($entry.Trim().Trim('"')).Replace('/','\').TrimEnd('\') -ieq $bin
    }
    function Set-GigaPath([bool]$remove) {
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        try {
            $raw = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
            $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { 'ExpandString' }
            $entries = @($raw.Split(';') | Where-Object { !(Test-BinPath $_) })
            $next = $entries -join ';'
            if (!$remove) {
                if ($entries.Count -eq $raw.Split(';').Count) {
                    $next = if ($raw) { "$raw;$bin" } else { $bin }
                    [IO.File]::WriteAllText("$root\path-added", $bin)
                } else { $next = $raw }
            } elseif (!(Test-Path -LiteralPath "$root\path-added")) { return }
            if ($next -cne $raw) { $key.SetValue('Path', $next, $kind) }
        } finally { $key.Dispose() }
        $session = @($env:Path.Split(';') | Where-Object { !(Test-BinPath $_) })
        if (!$remove) { $session += $bin }
        $env:Path = $session -join ';'
        if (!('GigaCode.Settings' -as [type])) {
            Add-Type -Namespace GigaCode -Name Settings -MemberDefinition '
                [System.Runtime.InteropServices.DllImport("user32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
                public static extern System.IntPtr SendMessageTimeout(System.IntPtr h, uint msg, System.IntPtr w, string l, uint flags, uint timeout, out System.IntPtr result);'
        }
        $result = [IntPtr]::Zero
        [void][GigaCode.Settings]::SendMessageTimeout([IntPtr]65535, 26, [IntPtr]::Zero, 'Environment', 2, 1500, [ref]$result)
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
        [IO.File]::Delete("$bin\update-cache.json")
        if ((Test-Path -LiteralPath $link) -and $shell.CreateShortcut($link).TargetPath -eq $exe) { [IO.File]::Delete($link) }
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
    $profileData = @{ profiles = @(@{
        name = 'GigaCode'
        commandline = '"' + $exe + '"'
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
