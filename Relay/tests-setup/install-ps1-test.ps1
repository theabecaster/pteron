# Tests Relay/install.ps1 and Relay/install-bootstrap.ps1 without installing anything: that each
# is pure ASCII and parses, that install.ps1's Ed25519 check takes RFC 8032's test vectors and
# the committed fixtures and refuses every altered one, that it hashes with Windows's validated
# (FIPS) implementations, and its small rules. Needs no Pester, no network and no administrator.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File Relay/tests-setup/install-ps1-test.ps1
#
# Windows PowerShell 5.1 is the one that matters (the one every Windows has); PowerShell 7 runs
# it too. Ends with exit code 0 when everything passed, 1 when anything failed.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$relay = Split-Path -Parent $PSScriptRoot
$script:failed = 0
$script:passed = 0
function Check([string]$What, [bool]$Ok) {
    if ($Ok) { $script:passed++; Write-Host "ok    $What" } else { $script:failed++; Write-Host "FAIL  $What" }
}
function Hex([string]$h) {
    $b = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }
    , $b
}
function Flip([byte[]]$b, [int]$i) { $c = [byte[]]$b.Clone(); $c[$i] = $c[$i] -bxor 1; , $c }

# Each file: ASCII only, no parse error.
foreach ($name in 'install.ps1', 'install-bootstrap.ps1') {
    $path = Join-Path $relay $name
    $bytes = [System.IO.File]::ReadAllBytes($path)
    Check "$name is pure ASCII" (-not ($bytes | Where-Object { $_ -gt 127 }))
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    Check "$name parses with no error" ($errors.Count -eq 0)
}

# install.ps1's functions, without the last line, which is the one that runs anything.
$text = [System.IO.File]::ReadAllText((Join-Path $relay 'install.ps1'))
$last = $text.TrimEnd().Substring($text.TrimEnd().LastIndexOf("`n") + 1)
Check 'install.ps1 ends with the one line that runs it' ($last -ceq 'Invoke-BeaconSetup')
. ([scriptblock]::Create($text.Substring(0, $text.TrimEnd().LastIndexOf("`n"))))

# RFC 8032, 7.1: tests 1, 2, 3 and SHA(abc): key, message, signature.
$vectors = @(
    @('d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a', '', 'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b'),
    @('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c', '72', '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00'),
    @('fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025', 'af82', '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a'),
    @('ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf', 'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f', 'dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b58909351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704')
)
$n = 0
$clock = [Diagnostics.Stopwatch]::StartNew()
foreach ($v in $vectors) {
    $n++
    $key, $msg, $sig = (Hex $v[0]), (Hex $v[1]), (Hex $v[2])
    Check "RFC 8032 vector $n verifies" (Test-BeaconSignature $key $msg $sig)
    Check "RFC 8032 vector $n with a bit of R changed is refused" (-not (Test-BeaconSignature $key $msg (Flip $sig 3)))
    Check "RFC 8032 vector $n with a bit of S changed is refused" (-not (Test-BeaconSignature $key $msg (Flip $sig 40)))
    Check "RFC 8032 vector $n with a bit of the key changed is refused" (-not (Test-BeaconSignature (Flip $key 0) $msg $sig))
    if ($msg.Length -gt 0) { Check "RFC 8032 vector $n with a bit of the message changed is refused" (-not (Test-BeaconSignature $key (Flip $msg 0) $sig)) }
    Check "RFC 8032 vector $n with a byte more of message is refused" (-not (Test-BeaconSignature $key ([byte[]]($msg + 0)) $sig))
}
$each = $clock.Elapsed.TotalSeconds / ($n * 6)
Check ("one check takes {0:N2} s, under 3 s" -f $each) ($each -lt 3)
# S + L is the same signature to a careless check; RFC 8032 refuses S >= L.
$key, $msg, $sig = (Hex $vectors[1][0]), (Hex $vectors[1][1]), (Hex $vectors[1][2])
$c = Get-BeaconCurve
$s = New-Object byte[] 32
[Array]::Copy($sig, 32, $s, 0, 32)
$bigS = ConvertTo-BeaconBytes32 ([System.Numerics.BigInteger]::Add((ConvertTo-BeaconInt $s), $c.L))
$malleable = New-Object byte[] 64
[Array]::Copy($sig, 0, $malleable, 0, 32)
[Array]::Copy($bigS, 0, $malleable, 32, 32)
Check 'a signature with S + L is refused' (-not (Test-BeaconSignature $key $msg $malleable))
# A key that is no point (y = 2 has no x), a short key, a short signature, a key of all ones.
Check 'a key that is no point on the curve is refused' (-not (Test-BeaconSignature (Hex ('02' + '00' * 31)) $msg $sig))
Check 'a key of 31 bytes is refused' (-not (Test-BeaconSignature (Hex $vectors[1][0].Substring(2)) $msg $sig))
Check 'a signature of 63 bytes is refused' (-not (Test-BeaconSignature $key $msg (Hex $vectors[1][2].Substring(2))))
Check 'a key of 0xff bytes (y >= p) is refused' (-not (Test-BeaconSignature (Hex ('ff' * 32)) $msg $sig))

# The committed fixtures (Relay/fixtures): a release list and a Linux signature by a test key.
$fixtures = Join-Path $relay 'fixtures'
$testKey = ((Get-Content -LiteralPath (Join-Path $fixtures 'test-key.pub') | Where-Object { $_ -match '^primary\s' }) -split '\s+')[1]
$list = [System.IO.File]::ReadAllBytes((Join-Path $fixtures 'manifest.json'))
$listSig = [System.IO.File]::ReadAllText((Join-Path $fixtures 'manifest.json.sig'))
Check 'the fixture release list verifies with its test key' (Test-BeaconSignatureFile $list $listSig @($testKey))
Check 'the fixture release list does not verify with the release keys' (-not (Test-BeaconSignatureFile $list $listSig (Get-BeaconKeys)))
Check 'a signature by another key is refused' (-not (Test-BeaconSignatureFile $list ([System.IO.File]::ReadAllText((Join-Path $fixtures 'manifest-untrusted.json.sig'))) @($testKey)))
Check 'the release list with a byte changed is refused' (-not (Test-BeaconSignatureFile ([byte[]]($list[0..($list.Length - 2)] + 0x20)) $listSig @($testKey)))
Check 'a signature line among junk lines is found' (Test-BeaconSignatureFile $list ("junk`r`n`r`n!!`r`n" + $listSig) @($testKey))
Check 'a key that is the all-zero placeholder is no key' ($null -eq (ConvertFrom-BeaconKey 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='))
$m = [Text.Encoding]::UTF8.GetString($list) | ConvertFrom-Json
$linux = [Text.Encoding]::ASCII.GetBytes("rex-duo-helper|$($m.version)|linux-x86_64|$($m.assets.'linux-x86_64'.sha256)")
$linuxSig = [System.IO.File]::ReadAllText((Join-Path $fixtures 'rex-duo-helper-linux-x86_64.sig'))
Check 'a binary signature covers rex-duo-helper|<version>|<entry>|<sha256>' (Test-BeaconSignatureFile $linux $linuxSig @($testKey))
Check 'a binary signature is not one for another entry' (-not (Test-BeaconSignatureFile ([Text.Encoding]::ASCII.GetBytes("rex-duo-helper|$($m.version)|windows-x86_64|$($m.assets.'linux-x86_64'.sha256)")) $linuxSig @($testKey)))
Check 'the fixture list expires in 2099, so it is not past' (-not (Test-BeaconPast (ConvertTo-BeaconStamp $m.expires_at)))
$expired = [System.IO.File]::ReadAllText((Join-Path $fixtures 'manifest-expired.json')) | ConvertFrom-Json
Check 'the expired fixture list is past' (Test-BeaconPast (ConvertTo-BeaconStamp $expired.expires_at))

# The keys install.ps1 trusts are the ones in update-key.pub.
$pub = Get-Content -LiteralPath (Join-Path $relay 'update-key.pub') | Where-Object { $_ -match '^(primary|recovery)\s' } | ForEach-Object { ($_ -split '\s+')[1] }
Check 'install.ps1 trusts the keys of update-key.pub' ((@(Get-BeaconKeys) -join ',') -ceq (@($pub) -join ','))

# Hashing: Windows's own implementations, which FIPS mode leaves on.
$isDesktop = $PSVersionTable.PSEdition -ne 'Core'
foreach ($name in 'SHA256', 'SHA512') {
    $alg = New-BeaconHash $name
    $type = $alg.GetType().Name
    $alg.Dispose()
    Check "$name is $type" ((-not $isDesktop) -or $type -eq "$($name)CryptoServiceProvider")
}
Check 'SHA-256 of abc' ((Get-BeaconBytesSha256 ([Text.Encoding]::ASCII.GetBytes('abc'))) -eq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
Check 'SHA-512 of abc' ((-join ((Get-BeaconSha512 ([Text.Encoding]::ASCII.GetBytes('abc'))) | ForEach-Object { $_.ToString('x2') })).StartsWith('ddaf35a193617aba'))
Write-Host "      (FIPS mode on this computer: $([System.Security.Cryptography.CryptoConfig]::AllowOnlyFipsAlgorithms))"
# FIPS mode for this process alone: .NET Framework keeps the policy in two private fields, read
# once. Nothing of the computer's changes.
$cc = [System.Security.Cryptography.CryptoConfig]
$policy = $cc.GetField('s_fipsAlgorithmPolicy', [Reflection.BindingFlags]'NonPublic,Static')
$known = $cc.GetField('s_haveFipsAlgorithmPolicy', [Reflection.BindingFlags]'NonPublic,Static')
if ($isDesktop -and $policy -and $known) {
    $was = @($policy.GetValue($null), $known.GetValue($null))
    try {
        $policy.SetValue($null, $true)
        $known.SetValue($null, $true)
        Check 'FIPS mode is on in this process' ($cc::AllowOnlyFipsAlgorithms)
        Check 'with FIPS mode on, a signature verifies' (Test-BeaconSignature (Hex $vectors[2][0]) (Hex $vectors[2][1]) (Hex $vectors[2][2]))
        Check 'with FIPS mode on, a release list verifies' (Test-BeaconSignatureFile $list $listSig @($testKey))
        Check 'with FIPS mode on, SHA-256 works' ((Get-BeaconBytesSha256 ([Text.Encoding]::ASCII.GetBytes('abc'))) -eq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
        $managed = try { (New-Object System.Security.Cryptography.SHA512Managed).Dispose(); 'allowed' } catch { 'refused' }
        Write-Host "      (with FIPS mode on, .NET's managed SHA-512 is $managed here)"
    } finally {
        $policy.SetValue($null, $was[0])
        $known.SetValue($null, $was[1])
    }
}

# Small rules.
Check 'versions compare as numbers' ((Get-BeaconVersionNumber '0.10.0') -gt (Get-BeaconVersionNumber '0.9.99'))
Check 'a version with a leading zero is none' (-not (Test-BeaconVersion '0.08.0'))
Check 'a hash in capitals is none' (-not (Test-BeaconHex64 ('AB' * 32)))
Check 'a stamp with another time zone is none' ($null -eq (ConvertTo-BeaconStamp '2026-01-01T00:00:00+01:00'))
Check 'a stamp a second ago is past' (Test-BeaconPast ([DateTime]::UtcNow.AddSeconds(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')))
Check 'a stamp a minute ahead is not past' (-not (Test-BeaconPast ([DateTime]::UtcNow.AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ssZ'))))
Check 'a date PowerShell 7 read is written back as the list had it' ((ConvertTo-BeaconStamp ([datetime]::SpecifyKind([datetime]'2027-05-01 10:20:30', 'Utc'))) -eq '2027-05-01T10:20:30Z')
Check 'virus errors are told apart' ((Test-BeaconVirusError (New-Object System.ComponentModel.Win32Exception 225)) -and -not (Test-BeaconVirusError (New-Object System.ComponentModel.Win32Exception 5)))

# What an uninstall deletes from the programs' folder, and that it never follows a link.
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
$outside = "$box-outside"
try {
    [void](New-Item -ItemType Directory -Path $box, $outside)
    $ours = 'rex-duo-helper.exe', 'rex-duo-helperw.exe', 'rex-duo-helper.exe.previous', 'rex-duo-helperw.exe.failed-123', 'rex-duo-helperw.exe.new', 'rex-duo-helper.exe.restore', '.rex-duo-helper.exe.download-42', '.rex-duo-helperw.exe.setup-7', '.rex-duo-helper.exe.kept-9'
    $theirs = 'notes.txt', 'rex-duo-helper.exe.failed-', 'rex-duo-helper.exe.bak', 'other.exe'
    foreach ($f in $ours + $theirs) { [System.IO.File]::WriteAllText((Join-Path $box $f), 'x') }
    $found = @(Get-BeaconProgramFiles $box | ForEach-Object { $_.Name } | Sort-Object)
    Check 'the programs and what updates leave are found, nothing else' (($found -join '|') -ceq ((@($ours) | Sort-Object) -join '|'))
    [System.IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'keep')
    $state = Join-Path $box 'state'
    [void](New-Item -ItemType Directory -Path $state)
    [void](New-Item -ItemType Junction -Path (Join-Path $state 'link') -Value $outside)
    Check 'a junction is a link' (Test-BeaconLink (Join-Path $state 'link'))
    Check 'a folder with a junction in it is deleted' (Remove-BeaconItem $state)
    Check 'what the junction pointed to is left as it was' (Test-Path -LiteralPath (Join-Path $outside 'keep.txt'))
} finally {
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
    if (Test-Path -LiteralPath $outside) { Remove-Item -LiteralPath $outside -Recurse -Force }
}

# Beacon's update lock (update.lock, src/update.rs UpdateLock): taken as an update takes it,
# waited for while a live process holds it or an update's finisher runs, taken over when stale.
$names = Get-BeaconNames
$names.UpdateSeconds = 2
$run = @{ Mode = 'manual'; Records = $false }
function CodeOf([scriptblock]$Block) { try { & $Block; 'none' } catch { [string]$_.Exception.Data['BeaconCode'] } }
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
$waiter = $null
$finisher = $null
try {
    $places = @{ Programs = Join-Path $box 'programs'; State = Join-Path $box 'state' }
    [void](New-Item -ItemType Directory -Path $places.Programs)
    Check 'with no state folder there is no lock to take' ((Enter-BeaconUpdateLock $places) -eq '')
    [void](New-Item -ItemType Directory -Path $places.State)
    $lock = Join-Path $places.State 'update.lock'
    $got = Enter-BeaconUpdateLock $places
    Check 'the lock is taken and names this process' ($got -eq $lock -and [System.IO.File]::ReadAllText($lock) -ceq [string]$PID)
    Check 'a lock that names this process is held' ((CodeOf { Assert-BeaconUpdateLock $lock }) -eq 'none')
    Exit-BeaconUpdateLock $lock
    Check 'letting go removes it' (-not (Test-Path -LiteralPath $lock))
    $waiter = Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'ping.exe') -ArgumentList '-n', '60', '127.0.0.1' -WindowStyle Hidden -PassThru
    [System.IO.File]::WriteAllText($lock, [string]$waiter.Id)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Check 'a lock a live process holds is waited for, then the run stops as busy' ((CodeOf { Enter-BeaconUpdateLock $places }) -eq 'BUSY' -and $clock.Elapsed.TotalSeconds -ge 1.5)
    Check 'and is left as it was' ([System.IO.File]::ReadAllText($lock) -ceq [string]$waiter.Id)
    Exit-BeaconUpdateLock $lock
    Check 'letting go leaves a lock another process holds' (Test-Path -LiteralPath $lock)
    Check 'a lock another process made its own stops the run' ((CodeOf { Assert-BeaconUpdateLock $lock }) -eq 'BUSY')
    (Get-Item -LiteralPath $lock).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-31)
    Check 'a lock older than 30 minutes is taken over' ((Enter-BeaconUpdateLock $places) -eq $lock -and [System.IO.File]::ReadAllText($lock) -ceq [string]$PID)
    $waiter.Kill()
    $waiter.WaitForExit()
    [System.IO.File]::WriteAllText($lock, [string]$waiter.Id)
    Check 'a lock whose process is gone is taken over' ((Enter-BeaconUpdateLock $places) -eq $lock -and [System.IO.File]::ReadAllText($lock) -ceq [string]$PID)
    [System.IO.File]::WriteAllText($lock, 'not a process')
    Check 'a lock with no process id in it is taken over' ((Enter-BeaconUpdateLock $places) -eq $lock -and [System.IO.File]::ReadAllText($lock) -ceq [string]$PID)
    Check 'a lock this PowerShell left from an earlier run is taken over' ((Enter-BeaconUpdateLock $places) -eq $lock)
    Exit-BeaconUpdateLock $lock
    # An update's finisher, `rex-duo-helper.exe finish-update ...` in the programs' folder,
    # before it took the lock over: a copy of cmd.exe under that name that waits.
    $fake = Join-Path $places.Programs $names.Console
    Copy-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') -Destination $fake
    $finisher = Start-Process -FilePath $fake -ArgumentList '/d', '/c', 'ping -n 60 127.0.0.1 >nul & rem', 'finish-update', '--version', '9.9.9' -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 500
    Check 'a finisher that runs is seen' (Test-BeaconFinishing $places.Programs)
    Check 'the lock is not taken while a finisher runs' ((CodeOf { Enter-BeaconUpdateLock $places }) -eq 'BUSY' -and -not (Test-Path -LiteralPath $lock))
    Check 'a finisher in another folder is not this Beacon''s' (-not (Test-BeaconFinishing $box) -and -not (Test-BeaconFinishing (Join-Path $box 'other')))
    $finisher.Kill()
    $finisher.WaitForExit()
    Check 'once it ended the lock is taken' ((Enter-BeaconUpdateLock $places) -eq $lock)
    Exit-BeaconUpdateLock $lock
} finally {
    foreach ($p in $waiter, $finisher) { if ($null -ne $p -and -not $p.HasExited) { $p.Kill(); $p.WaitForExit() } }
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
}

# Replacing the programs: the arguments the installed Beacon is set up to start with again, the
# copies made and checked while it runs, and a failed replacement put back as it was.
Check 'a run line with no --dry-run gives install nothing' (@(ConvertFrom-BeaconRunLine 'run --log-file').Count -eq 0)
Check 'a dry run and its sessions are given again' ((@(ConvertFrom-BeaconRunLine 'run --log-file --dry-run --session session:01a2-b --session session:c') -join ' ') -ceq '--dry-run --session session:01a2-b --session session:c')
Check 'a session that is no session id is left out' ((@(ConvertFrom-BeaconRunLine 'run --log-file --dry-run --session x;y --session') -join ' ') -ceq '--dry-run')
Check 'sessions without a dry run are left out' (@(ConvertFrom-BeaconRunLine 'run --log-file --session session:c').Count -eq 0)
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
$held = $null
try {
    $dir = Join-Path $box 'programs'
    $down = Join-Path $box 'download'
    [void](New-Item -ItemType Directory -Path $dir, $down)
    $console = Join-Path $dir $names.Console
    $runner = Join-Path $dir $names.Runner
    [System.IO.File]::WriteAllText($console, 'old console')
    [System.IO.File]::WriteAllText($runner, 'old runner')
    $files = @{ $names.ConsoleEntry = (Join-Path $down 'c.exe'); $names.RunnerEntry = (Join-Path $down 'r.exe') }
    [System.IO.File]::WriteAllText($files[$names.ConsoleEntry], 'new console')
    [System.IO.File]::WriteAllText($files[$names.RunnerEntry], 'new runner')
    $release = @{ Version = '9.9.9'; Entries = @{
            $names.ConsoleEntry = @{ Sha256 = (Get-BeaconFileSha256 $files[$names.ConsoleEntry]) }
            $names.RunnerEntry = @{ Sha256 = (Get-BeaconFileSha256 $files[$names.RunnerEntry]) }
        }
    }
    $installed = { ([System.IO.File]::ReadAllText($console) -ceq 'old console') -and ([System.IO.File]::ReadAllText($runner) -ceq 'old runner') }
    $only = { param($want) ((@(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object { $_.Name } | Sort-Object)) -join '|') -ceq ((@($want) | Sort-Object) -join '|') }
    # A copy that can't be made: the runner's name is held open by another program.
    $runnerCopy = Join-Path $dir ".$($names.Runner).setup-$PID"
    $held = [System.IO.File]::Open($runnerCopy, 'Create', 'ReadWrite', 'None')
    Check 'a copy that fails stops the run' ((CodeOf { Copy-BeaconStaged $dir $files $release }) -eq 'WRITE')
    $held.Dispose()
    $held = $null
    [void](Remove-BeaconItem $runnerCopy)
    Check 'and leaves the installed programs, and no copy' ((& $installed) -and (& $only @($names.Console, $names.Runner)))
    $wrong = @{ Version = '9.9.9'; Entries = @{ $names.ConsoleEntry = @{ Sha256 = '0' * 64 }; $names.RunnerEntry = $release.Entries[$names.RunnerEntry] } }
    Check 'a copy that is not the file checked stops the run' ((CodeOf { Copy-BeaconStaged $dir $files $wrong }) -eq 'VERIFY' -and (& $installed) -and (& $only @($names.Console, $names.Runner)))
    $staged = Copy-BeaconStaged $dir $files $release
    Check 'both copies are made beside the programs, which stay' ((& $installed) -and [System.IO.File]::ReadAllText($staged[$names.Runner]) -ceq 'new runner' -and (Split-Path -Parent $staged[$names.Console]) -eq $dir)
    # The runner can't be moved aside: its place aside is held open. The console was replaced.
    $aside = Join-Path $dir ".$($names.Runner).kept-$PID"
    $held = [System.IO.File]::Open($aside, 'Create', 'ReadWrite', 'None')
    $kept = @{}
    Check 'a replacement that fails half way stops the run' ((CodeOf { Switch-BeaconPrograms $dir $staged $kept }) -eq 'WRITE')
    Check 'the console was replaced, the runner not' ([System.IO.File]::ReadAllText($console) -ceq 'new console' -and [System.IO.File]::ReadAllText($runner) -ceq 'old runner' -and $kept.Count -eq 1)
    $held.Dispose()
    $held = $null
    $problems = @(Restore-BeaconInstalled @{ Programs = $dir; State = $box } $kept @{ Registered = $false; Args = @() })
    Check 'putting back reports no problem' ($problems.Count -eq 0)
    Check 'the installed programs are back in their places' (& $installed)
    foreach ($copy in $staged.Values) { [void](Remove-BeaconItem $copy) }
    [void](Remove-BeaconItem $aside)
    Check 'and nothing else is left' (& $only @($names.Console, $names.Runner))
    # A replacement that goes through, then a put back of both.
    $staged = Copy-BeaconStaged $dir $files $release
    $kept = @{}
    Switch-BeaconPrograms $dir $staged $kept
    Check 'a replacement puts both copies in place and keeps both programs aside' ([System.IO.File]::ReadAllText($console) -ceq 'new console' -and [System.IO.File]::ReadAllText($runner) -ceq 'new runner' -and $kept.Count -eq 2 -and [System.IO.File]::ReadAllText($kept[$names.Runner]) -ceq 'old runner')
    $problems = @(Restore-BeaconInstalled @{ Programs = $dir; State = $box } $kept @{ Registered = $false; Args = @() })
    Check 'both are put back' ($problems.Count -eq 0 -and (& $installed) -and (& $only @($names.Console, $names.Runner)))
    $message = try { Stop-BeaconRestored (New-Object System.Management.Automation.ErrorRecord ((New-Object System.Exception 'x could not be replaced.')), 'x', 'NotSpecified', $null) @() @{ Registered = $true } '9.9.9' @{ State = $box } } catch { $_.Exception }
    Check 'a put back says so, with the code of what failed' ($message.Message -like 'Installing Pteron Beacon 9.9.9 failed: the installer stopped: x could not be replaced. * is back in its place and runs again.' -and $message.Data['BeaconCode'] -eq 'OTHER')
    $message = try { Stop-BeaconRestored (New-Object System.Management.Automation.ErrorRecord ((New-Object System.Exception 'x')), 'x', 'NotSpecified', $null) @('y could not be deleted') @{ Registered = $true } '9.9.9' @{ State = $box } } catch { $_.Exception }
    Check 'one that could not be put back in full says what and to run the installer again' ($message.Message -like '*could not be put back in full: y could not be deleted. Run the installer again.')
} finally {
    if ($null -ne $held) { $held.Dispose() }
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
}

# Never an older version: not older than the newest release list Beacon took here
# (update_high_water.json). The installed program's own version is checked on a PC.
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
try {
    $places = @{ Programs = Join-Path $box 'programs'; State = Join-Path $box 'state' }
    [void](New-Item -ItemType Directory -Path $places.Programs, $places.State)
    Check 'with nothing installed any version goes in' ((CodeOf { Assert-BeaconNotOlder $places '0.0.1' }) -eq 'none')
    [System.IO.File]::WriteAllText((Join-Path $places.State 'update_high_water.json'), '{"version":"0.9.0"}')
    Check 'the newest list taken is read' ((Get-BeaconHighWater $places.State) -eq '0.9.0')
    $refused = try { Assert-BeaconNotOlder $places '0.8.9'; $null } catch { $_.Exception }
    Check 'a version older than the newest list taken is refused' ($null -ne $refused -and $refused.Data['BeaconCode'] -eq 'VERIFY' -and $refused.Message -like '*already taken the release list of version 0.9.0, and 0.8.9 is older*Nothing was changed*-Uninstall*')
    Check 'the same version goes in' ((CodeOf { Assert-BeaconNotOlder $places '0.9.0' }) -eq 'none')
    Check 'a newer one goes in (0.10.0 after 0.9.0)' ((CodeOf { Assert-BeaconNotOlder $places '0.10.0' }) -eq 'none')
    [System.IO.File]::WriteAllText((Join-Path $places.State 'update_high_water.json'), '{"version":"0.09.0"}')
    Check 'a file that names no version says nothing' ((Get-BeaconHighWater $places.State) -eq '' -and (CodeOf { Assert-BeaconNotOlder $places '0.0.1' }) -eq 'none')
} finally {
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
}

# The bootstrap: with every value filled in at its longest, the command the app sends is far
# under Windows's 32,767 characters, and it still parses.
$boot = [System.IO.File]::ReadAllText((Join-Path $relay 'install-bootstrap.ps1'))
$filled = $boot.Replace('@URL@', 'https://github.com/theabecaster/rexduo/releases/download/helper-v999999999.999999999.999999999/install.ps1').Replace('@SHA256@', 'f' * 64).Replace('@ARGS@', ("-Version '999999999.999999999.999999999' -ConsoleSha256 '" + 'a' * 64 + "' -ConsoleSize '67108864' -RunnerSha256 '" + 'b' * 64 + "' -RunnerSize '67108864' -Keys '" + ((1..6 | ForEach-Object { 'A' * 43 + '=' }) -join ',') + "'"))
Check 'the bootstrap has the three values to fill in, once each' (([regex]::Matches($boot, '@URL@|@SHA256@|@ARGS@')).Count -eq 3)
$command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($filled))
Check ("the app's command is {0} characters, under 16,000" -f $command.Length) ($command.Length -lt 16000)
$errors = $null
[void][System.Management.Automation.PSParser]::Tokenize($filled, [ref]$errors)
Check 'the filled-in bootstrap parses' ($errors.Count -eq 0)

# From the app, Beacon writes the request for the code (the step `code`) itself, once its echo
# is off and what was typed before is thrown away: the installer writes no `code` step, and
# writes `start` only once Beacon has the code. By hand, `start` comes first. Last here, since
# it puts stand-ins in place of the installer's own functions.
$steps = New-Object System.Collections.Generic.List[string]
function Write-BeaconStep([string]$Title, [int]$Percent, [string]$Text) { $steps.Add("step:$Title") }
function Invoke-BeaconCommand([string]$Program, [string[]]$Arguments, [switch]$Quiet) { $steps.Add('beacon:' + ($Arguments -join ' ')); @{ Code = 0; Lines = @() } }
function Test-BeaconRunning($places, [string]$Want) { $true }
function Get-BeaconServer { '' }
$somewhere = @{ Programs = 'C:\programs'; State = 'C:\state' }
$run.Mode = 'app'
Start-BeaconInstalled $somewhere @{ Version = '1.2.3' }
Check 'from the app, Beacon reads the code and the installer writes no code step, then start' (($steps -join '|') -ceq 'beacon:install --setup-nonce-console|step:start')
$steps.Clear()
$run.Mode = 'manual'
Start-BeaconInstalled $somewhere @{ Version = '1.2.3' }
Check 'by hand, start comes before Beacon runs, with no setup code' (($steps -join '|') -ceq 'step:start|beacon:install')
Check 'install.ps1 writes no code step of its own' (-not ($text -match 'Write-BeaconStep\s+code\b'))

# Putting the earlier Beacon back after a failed install from the app (a wrong code, say): the
# new program's `uninstall`, then the earlier one's `install` with the arguments it ran with.
# Neither reads a setup code, so nothing it starts asks the app for one, and the request the app
# answered was the failed Beacon's alone. Only Start-BeaconInstalled passes the console's code.
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
try {
    $dir = Join-Path $box 'programs'
    [void](New-Item -ItemType Directory -Path $dir)
    [System.IO.File]::WriteAllText((Join-Path $dir $names.Console), 'new console')
    $aside = Join-Path $dir ".$($names.Console).kept-$PID"
    [System.IO.File]::WriteAllText($aside, 'old console')
    $steps.Clear()
    $run.Mode = 'app'
    $problems = @(Restore-BeaconInstalled @{ Programs = $dir; State = $box } @{ $names.Console = $aside } @{ Registered = $true; Args = @('--dry-run', '--session', 'session:01a2-b') })
    Check 'putting back after a failed install from the app runs uninstall, then install as it ran' ($problems.Count -eq 0 -and ($steps -join '|') -ceq 'beacon:uninstall|beacon:install --dry-run --session session:01a2-b')
    Check 'and nothing it runs reads a setup code' (-not ($steps | Where-Object { $_ -like '*--setup-nonce*' }))
    Check 'and the earlier program is back' ([System.IO.File]::ReadAllText((Join-Path $dir $names.Console)) -ceq 'old console')
} finally {
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
}

# A removal that leaves a hook in an agent's settings fails and names the file, and the note of it
# stays. Once the hook is gone the same removal goes through.
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('pteron-install-test-' + [guid]::NewGuid().ToString('n'))
function Remove-BeaconLogon { $true }
try {
    $places = @{ Programs = Join-Path $box 'programs'; State = Join-Path $box 'state' }
    [void](New-Item -ItemType Directory -Path $places.Programs, $places.State)
    $settings = Join-Path $box 'settings.json'
    [System.IO.File]::WriteAllText($settings, '{"hooks":{"PermissionRequest":[{"hooks":[{"command":"x","args":["agent-event","claude-code"]}]}]}}')
    $note = ConvertTo-Json -Compress @(@{ agent = 'claude-code'; path = "\\?\$settings"; state = 'there' })
    [System.IO.File]::WriteAllText((Join-Path $places.State 'hooks.json'), $note)
    [System.IO.File]::WriteAllText((Join-Path $places.State 'devices.json'), '[]')
    $run.Mode = 'remove'
    $lock = Enter-BeaconUpdateLock $places
    $refused = try { Remove-BeaconFiles $places $lock; $null } catch { $_.Exception } finally { Exit-BeaconUpdateLock $lock }
    Check 'a removal that leaves a hook fails and names its file' ($null -ne $refused -and $refused.Data['BeaconCode'] -eq 'WRITE' -and $refused.Message.Contains("the agent-event hook in $settings"))
    Check 'and keeps the note of it alone' ((@(Get-ChildItem -LiteralPath $places.State -Force | ForEach-Object { $_.Name }) -join '|') -ceq 'hooks.json')
    [System.IO.File]::WriteAllText($settings, '{}')
    $noteFile = Join-Path $places.State 'hooks.json'
    foreach ($bad in '', '[{"agent":', '[{"agent":"claude-code","state":"there"}]', $note.Replace('there', 'later')) {
        [System.IO.File]::WriteAllText($noteFile, $bad)
        $lock = Enter-BeaconUpdateLock $places
        $refused = try { Remove-BeaconFiles $places $lock; $null } catch { $_.Exception } finally { Exit-BeaconUpdateLock $lock }
        Check "a note of the hooks that can't be read stays and is named: $bad" ($null -ne $refused -and $refused.Message.Contains($noteFile) -and [System.IO.File]::ReadAllText($noteFile) -ceq $bad)
    }
    [System.IO.File]::WriteAllText($noteFile, $note)
    $lock = Enter-BeaconUpdateLock $places
    try { $code = CodeOf { Remove-BeaconFiles $places $lock } } finally { Exit-BeaconUpdateLock $lock }
    Check 'once the hook is gone the removal goes through' ($code -eq 'none' -and -not (Test-Path -LiteralPath $places.State))
} finally {
    if (Test-Path -LiteralPath $box) { Remove-Item -LiteralPath $box -Recurse -Force }
}
$nonceLines = @($text -split "`n" | Where-Object { $_ -like '*--setup-nonce*' -and $_.TrimStart() -notlike '#*' })
Check 'only Start-BeaconInstalled gives Beacon --setup-nonce-console' ($nonceLines.Count -eq 1 -and ${function:Start-BeaconInstalled}.ToString().Contains($nonceLines[0].Trim()))

Write-Host ''
Write-Host "$script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 }
exit 0
