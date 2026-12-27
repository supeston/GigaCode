& {
    $ErrorActionPreference = 'Stop'
    $base = 'https://github.com/supeston/GigaCode/releases/latest/download'
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('gc-setup-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $dir
    $setup = Join-Path $dir 'gigacode-setup.exe'
    try {
        $sums = Invoke-RestMethod -Uri "$base/SHA256SUMS.txt"
        if ($sums -notmatch '(?m)^([a-fA-F0-9]{64})  gigacode-setup\.exe\r?$') {
            throw 'Setup SHA-256 missing'
        }
        $expected = $Matches[1]
        Invoke-WebRequest -UseBasicParsing -Uri "$base/gigacode-setup.exe" -OutFile $setup
        if ((Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash -ne $expected) {
            throw 'Setup SHA-256 mismatch'
        }
        & $setup --yes
        if ($LASTEXITCODE -ne 0) { throw "Setup failed: $LASTEXITCODE" }
    } finally {
        if (Test-Path -LiteralPath $setup) { Remove-Item -LiteralPath $setup -Force }
        Remove-Item -LiteralPath $dir
    }
}
