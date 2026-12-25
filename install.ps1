# Kalai guest setup. Run in a normal Windows PowerShell window.
[CmdletBinding()]
param([string]$Target, [switch]$Verify)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not ($Target -or $Verify)) { throw 'Use the complete setup command from your host.' }
if (-not [Environment]::Is64BitProcess) { throw 'Use 64-bit PowerShell on Windows 10 or 11.' }
$arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    'ARM64' { 'arm64' }
    'AMD64' { 'amd64' }
    default { throw 'Use Windows x64 or ARM64.' }
}
$pythonHash = @{
    amd64='6151191bc5710e215e92edd214056313415330105e563c8028b78054539dabae'
    arm64='8cdefcf24ce2315a4c36d39a635fa89662d361abcf8a4f9409b45643d5e2742e'
}
$tailscaleHash = @{
    amd64='9b7bef47bc3b6eb717118fc591413321eb0737c59b801c5347ec71dd25cab38b'
    arm64='a1eee062b29e7cb4464e212d29aa7f2c7dad526ba2ac710d1d8070515e0b0e99'
}

function Get-KalaiFile($Url, $Path, $Hash, $Publisher) {
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash -ne $Hash) {
        throw "File verification failed for $Url"
    }
    if ($Publisher) {
        $sig = Get-AuthenticodeSignature -LiteralPath $Path
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch $Publisher) {
            throw "Publisher verification failed for $Url"
        }
    }
}

function Find-KalaiPython {
    $probe = 'import sys,ssl,zipfile;sys.exit(sys.version_info<(3,11))'
    $candidates = @("$env:LOCALAPPDATA\Programs\Python\Python314\python.exe",
                    "$env:LOCALAPPDATA\Programs\Python\Python314-arm64\python.exe")
    $candidates += @(Get-ItemProperty -Path 'HKCU:\Software\Python\PythonCore\3.*\InstallPath' -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty ExecutablePath -ErrorAction SilentlyContinue)
    $candidates += @(Get-Command python.exe,python3.exe -CommandType Application -All -ErrorAction SilentlyContinue |
        Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } |
        Select-Object -ExpandProperty Source)
    if (Get-Command py.exe -CommandType Application -ErrorAction SilentlyContinue) {
        try {
            $p = & py.exe -3 -I -c 'import sys;print(sys.executable)' 2>$null
            if ($LASTEXITCODE -eq 0) { $candidates += $p }
        } catch { }
    }
    foreach ($exe in $candidates) {
        if ($exe -and (Test-Path -PathType Leaf -LiteralPath $exe)) {
            & $exe -I -c $probe
            if ($LASTEXITCODE -eq 0) { return $exe }
        }
    }
}

function Find-KalaiTailscale {
    $file = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (Test-Path -LiteralPath $file) { return $file }
    $app = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($app) { return $app.Source }
}

function Test-KalaiSSH {
    return ((Get-Command ssh.exe -CommandType Application -ErrorAction SilentlyContinue) -and
            (Get-Command ssh-keygen.exe -CommandType Application -ErrorAction SilentlyContinue))
}

function Start-KalaiInstaller($File, $Arguments, [switch]$Admin) {
    $options = @{ FilePath=$File; ArgumentList=$Arguments; Wait=$true; PassThru=$true }
    if ($Admin) { $options.Verb = 'RunAs' }
    $job = Start-Process @options
    if ($job.ExitCode -eq 3010) { throw 'Restart Windows, then run the same setup command again.' }
    if ($job.ExitCode -ne 0) { throw "Installation failed (code $($job.ExitCode))." }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("kalai-" + [guid]::NewGuid())
$previousPath = $env:Path
$previousTLS = [Net.ServicePointManager]::SecurityProtocol
$previousSearch = $env:NoDefaultCurrentDirectoryInExePath
New-Item -ItemType Directory -Path $work | Out-Null
try {
    [Net.ServicePointManager]::SecurityProtocol = $previousTLS -bor [Net.SecurityProtocolType]::Tls12
    $env:NoDefaultCurrentDirectoryInExePath = '1'
    $env:Path = "$env:WINDIR\System32\OpenSSH;$previousPath"
    Write-Host 'Downloading and checking Kalai for Windows...'
    Get-KalaiFile 'https://nhannpl.github.io/kalai-setup/kalai.pyz?v=7adc3f57bcf9' "$work\kalai.pyz" '7adc3f57bcf9d93e25a5810451a4d11a7cf71b040f6f6b69bd55ea7ca2265d33'
    $python = Find-KalaiPython
    $tailscale = Find-KalaiTailscale
    $ssh = Test-KalaiSSH
    $missing = @()
    if (-not $python) { $missing += 'Python 3.14 for your user account' }
    if (-not $ssh) { $missing += 'Windows OpenSSH client' }
    if (-not $tailscale) { $missing += 'Tailscale VPN (https://tailscale.com/terms)' }
    if ($Verify) {
        Write-Host "Client verified. Missing prerequisites ($($missing.Count)): $($missing -join ', ')"
        if ($python) { & $python -I "$work\kalai.pyz" --help }
        return
    }
    if ($missing.Count) {
        Write-Host "Missing software: $($missing -join ', ')"
        if ((Read-Host 'Download and install these items? [y/N]') -notmatch '^y(es)?$') {
            throw 'Installation cancelled.'
        }
    }
    if (-not $python) {
        Get-KalaiFile "https://www.python.org/ftp/python/3.14.11/python-3.14.11-$arch.exe" `
            "$work\python.exe" $pythonHash[$arch] 'CN=Python Software Foundation(,|$)'
        Start-KalaiInstaller "$work\python.exe" '/passive InstallAllUsers=0 PrependPath=1 Include_test=0 Include_launcher=0 AssociateFiles=0 /norestart'
        $python = Find-KalaiPython
    }
    if (-not $ssh) {
        Start-KalaiInstaller "$env:WINDIR\System32\dism.exe" '/Online /Add-Capability /CapabilityName:OpenSSH.Client~~~~0.0.1.0 /NoRestart' -Admin
    }
    if (-not $tailscale) {
        Get-KalaiFile "https://pkgs.tailscale.com/stable/tailscale-setup-1.106.6-$arch.msi" `
            "$work\tailscale.msi" $tailscaleHash[$arch] 'CN=Tailscale Inc\.?(,|$)'
        Start-KalaiInstaller "$env:WINDIR\System32\msiexec.exe" ('/i "' + $work + '\tailscale.msi" /passive /norestart') -Admin
        $tailscale = Find-KalaiTailscale
    }
    if (-not ($python -and $tailscale -and (Test-KalaiSSH))) {
        throw 'A prerequisite could not be located. Reopen PowerShell and run the command again.'
    }
    $state = & $tailscale status --json | ConvertFrom-Json
    if ($state.BackendState -in @('Stopped','NeedsLogin')) {
        Write-Host 'Follow the Tailscale sign-in link and accept your device invitation.'
        if ((Read-Host 'Connect Tailscale now? [Y/n]') -notmatch '^n(o)?$') { & $tailscale up }
    }
    & $python -I "$work\kalai.pyz" --target $Target
    if ($LASTEXITCODE -notin 0,130) { throw 'Kalai stopped. Check the message above.' }
} finally {
    $env:Path = $previousPath
    $env:NoDefaultCurrentDirectoryInExePath = $previousSearch
    [Net.ServicePointManager]::SecurityProtocol = $previousTLS
    Remove-Item -LiteralPath $work -Recurse -Force
}
