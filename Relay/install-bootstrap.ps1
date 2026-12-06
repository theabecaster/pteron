# The bootstrap with which the phone app runs install.ps1 (docs/helper.md, "The app's bootstrap").
# The app fills in its three placeholders, each written once below: the address and the SHA-256
# of install.ps1 (the release list's windows_install_url and windows_install_sha256), and
# install.ps1's arguments. It starts the result in a Rex tab as
# powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand <UTF-16LE, base64>.
# Pure ASCII; every value it gets is letters, digits and + / = . : - only.
$ProgressPreference = 'SilentlyContinue'
if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host 'PowerShell runs in Constrained Language mode here (a policy of this computer''s), and the installer needs Full Language mode. Nothing was changed.'
    exit 23
}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
try {
    $bytes = (Invoke-WebRequest -Uri '@URL@' -UseBasicParsing -TimeoutSec 120 -MaximumRedirection 5 -ErrorAction Stop).RawContentStream.ToArray()
} catch {
    Write-Host 'This computer could not download the installer. Check its internet connection and try again.'
    exit 13
}
$alg = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
$got = -join ($alg.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') })
if ($bytes.Length -gt 262144 -or $got -ne '@SHA256@') {
    Write-Host 'The installer that was downloaded is not the one the release list names. Nothing was changed.'
    exit 14
}
try { $installer = [scriptblock]::Create([Text.Encoding]::ASCII.GetString($bytes)) } catch {
    Write-Host 'Windows security blocked the installer (Microsoft Defender or another antivirus program). Nothing was changed.'
    exit 22
}
& $installer @ARGS@ -Exit
exit 21
