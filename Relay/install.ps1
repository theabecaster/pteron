# Installs Pteron Beacon, the program that sends the phone app's push notifications, on a Windows
# PC and starts it at logon, or removes it again. Windows PowerShell 5.1 or PowerShell 7; no
# administrator. This file is pure ASCII on purpose: `irm` hands a text asset to PowerShell as
# a string, and Windows PowerShell reads a file without a byte order mark as ANSI.
#
# Three ways to run it:
#
#   By hand, in PowerShell or a Rex tab:
#     irm https://github.com/theabecaster/rexduo/releases/download/helper-latest/install.ps1 | iex
#   It reads the signed release list itself and checks its Ed25519 signature against the two
#   keys below, with nothing but PowerShell (no openssl, no .NET Ed25519, which Windows
#   PowerShell 5.1 lacks), then refuses a list that expired, then downloads Windows's two
#   programs and checks each one's size, SHA-256 and signature before anything runs.
#
#   From the app on the phone, which checked the signed release list itself. It starts
#   PowerShell in a Rex tab with a short bootstrap (`-EncodedCommand`; docs/helper.md, "The
#   app's bootstrap"), which downloads this file from its versioned address, checks its SHA-256
#   against the one the signed list names (`windows_install_sha256`), and runs it from memory
#   ([scriptblock]::Create; it is never written to disk and run) with:
#     -Version <v> -ConsoleSha256 <hex> -ConsoleSize <n> -RunnerSha256 <hex> -RunnerSize <n>
#     -Keys <base64,base64,...> -Exit
#   The one-time setup code is no argument: Beacon's own `install --setup-nonce-console` reads
#   it from this console with the echo off. Beacon itself writes the `code` record once its
#   echo is off and what was typed before is thrown away, and the app types the code only
#   after that record and while Rex reports rex-duo-helper.exe as the tab's foreground program.
#
#   To remove Beacon: -Uninstall. By hand:
#     & ([scriptblock]::Create((irm https://github.com/theabecaster/rexduo/releases/download/helper-latest/install.ps1))) -Uninstall
#   It downloads nothing and asks for no setup code.
#
# Where it goes: both programs in %LOCALAPPDATA%\Programs\Pteron Beacon (Windows's folder for
# one user's programs: no administrator, never roamed, writable by the user, so Beacon can
# update itself there), Beacon's state and log in %LOCALAPPDATA%\Pteron Beacon, and a logon
# task (or a Run value) that `rex-duo-helper.exe install` registers.
#
# -DryRun [-Session <id>]... is for trying the installer on a computer: Beacon then runs as
# `run --dry-run` and sends nothing, watching only those Rex sessions when given.
#
# Progress goes to the console as plain sentences and, from the app, as OSC 7501 program-status
# records (id and app `rexduo-setup`), as Relay/setup.sh writes them. Exit codes (with -Exit;
# run by hand it never ends the PowerShell it runs in): 0 done, 10 arguments or setup code,
# 11 no build for this computer, 13 network, 14 a check failed, 15 could not write, stop or
# delete something, 16 another install or removal is running, or Beacon kept updating itself
# for 3 minutes (the installer takes Beacon's update lock before it changes anything),
# 17 installed but not started, 22 Windows security blocked or removed a download, 23 this
# PowerShell can't run the installer (Constrained Language mode, or older than 5.1).
#
# Everything is a function and the last line starts it, so a copy that broke off half way runs
# nothing. Relay/tests-setup/install-ps1-test.ps1 tests it.
param(
    [switch]$Uninstall,
    [string]$Version = '',
    [string]$ConsoleSha256 = '',
    [string]$ConsoleSize = '',
    [string]$RunnerSha256 = '',
    [string]$RunnerSize = '',
    [string]$Keys = '',
    [switch]$DryRun,
    [string[]]$Session = @(),
    [switch]$Exit
)

# Where releases are published. Files of version V are at $BeaconBase/helper-vV/<name>.
function Get-BeaconBase { 'https://github.com/theabecaster/rexduo/releases/download' }
# The keys releases are signed with (Ed25519, 32 raw bytes in base64): the primary key signs
# releases, the recovery key is kept apart. Relay/release.sh refuses to publish when these
# differ from Relay/update-key.pub, which Beacon checks its own updates with.
function Get-BeaconKeys {
    $PrimaryKey = 'Yn851QvA2ZzvkX/TkpqQcsiIOqUd2wi0jAFRbh+0OP0='
    $RecoveryKey = 'p6Uwh2Qc232RxSymb4uFSkx/A/4Czn+/+QTz16RbLGE='
    @($PrimaryKey, $RecoveryKey)
}

# What this program is called, and the names of its files. Relay/release.sh checks the name
# against the build's own (`rex-duo-helper brand`).
function Get-BeaconNames {
    $Beacon = 'Pteron Beacon'
    @{
        Beacon = $Beacon
        PhoneApp = $Beacon -replace ' Beacon$', ''
        # The release's files and the release list's entries for them.
        ConsoleAsset = 'rex-duo-helper-windows-x86_64.exe'
        RunnerAsset = 'rex-duo-helper-windows-x86_64-run.exe'
        ConsoleEntry = 'windows-x86_64'
        RunnerEntry = 'windows-x86_64-run'
        # Their names once installed: the logon task starts the second.
        Console = 'rex-duo-helper.exe'
        Runner = 'rex-duo-helperw.exe'
        MaxAsset = 67108864
        MaxList = 65536
        MaxSig = 2048
        # How long Beacon has to report that it runs, and an update of its own to end (a
        # background run gives the update's finisher 90 s to take over, then it finishes).
        WaitSeconds = 20
        UpdateSeconds = 180
    }
}

# MARK: Ed25519 (RFC 8032), for the signature checks

# x mod m, from 0 to m - 1.
function Get-BeaconMod($x, $m) {
    $r = [System.Numerics.BigInteger]::Remainder($x, $m)
    if ($r.Sign -lt 0) { $r = [System.Numerics.BigInteger]::Add($r, $m) }
    $r
}

# The unsigned little-endian number in the bytes.
function ConvertTo-BeaconInt([byte[]]$Bytes) {
    $b = New-Object byte[] ($Bytes.Length + 1)
    [Array]::Copy($Bytes, $b, $Bytes.Length)
    New-Object System.Numerics.BigInteger -ArgumentList (, $b)
}

# A number below 2^256 as 32 little-endian bytes.
function ConvertTo-BeaconBytes32($n) {
    $raw = $n.ToByteArray()
    $out = New-Object byte[] 32
    [Array]::Copy($raw, $out, [Math]::Min($raw.Length, 32))
    , $out
}

# SHA-512 and SHA-256 from Windows's own validated implementations (the CryptoServiceProvider
# classes), which stay available when Windows is in FIPS mode; .NET's managed ones do not.
function New-BeaconHash([string]$Name) {
    try {
        if ($Name -eq 'SHA512') { return New-Object System.Security.Cryptography.SHA512CryptoServiceProvider }
        return New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
    } catch {
        if ($Name -eq 'SHA512') { return [System.Security.Cryptography.SHA512]::Create() }
        return [System.Security.Cryptography.SHA256]::Create()
    }
}

function Get-BeaconSha512([byte[]]$Data) {
    $alg = New-BeaconHash 'SHA512'
    try { , $alg.ComputeHash($Data) } finally { $alg.Dispose() }
}

# The SHA-256 of a file's bytes, in lowercase hex.
function Get-BeaconFileSha256([string]$Path) {
    $alg = New-BeaconHash 'SHA256'
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try { $digest = $alg.ComputeHash($stream) } finally { $stream.Dispose(); $alg.Dispose() }
    -join ($digest | ForEach-Object { $_.ToString('x2') })
}

function Get-BeaconBytesSha256([byte[]]$Data) {
    $alg = New-BeaconHash 'SHA256'
    try { $digest = $alg.ComputeHash($Data) } finally { $alg.Dispose() }
    -join ($digest | ForEach-Object { $_.ToString('x2') })
}

# The curve's constants: p, the group order L, d (and 2d), sqrt(-1) and the base point.
function Get-BeaconCurve {
    $big = [System.Numerics.BigInteger]
    $p = $big::Subtract($big::Pow(2, 255), 19)
    $c = @{
        P = $p
        L = $big::Add($big::Pow(2, 252), $big::Parse('27742317777372353535851937790883648493'))
        D = Get-BeaconMod ($big::Multiply(-121665, $big::ModPow(121666, $big::Subtract($p, 2), $p))) $p
        I = $big::ModPow(2, $big::Divide($big::Subtract($p, 1), 4), $p)
    }
    $c.D2 = $big::Remainder($big::Multiply($c.D, 2), $p)
    # The base point: y = 4/5, x even.
    $y = $big::Remainder($big::Multiply(4, $big::ModPow(5, $big::Subtract($p, 2), $p)), $p)
    $c.B = ConvertFrom-BeaconPoint (ConvertTo-BeaconBytes32 $y) $c
    $c
}

# A point (extended coordinates X, Y, Z, T) from its 32-byte encoding, or $null when the bytes
# encode none.
function ConvertFrom-BeaconPoint([byte[]]$Bytes, $c) {
    $big = [System.Numerics.BigInteger]
    $b = [byte[]]$Bytes.Clone()
    $sign = ($b[31] -shr 7) -band 1
    $b[31] = $b[31] -band 0x7f
    $p = $c.P
    $y = ConvertTo-BeaconInt $b
    if ($y.CompareTo($p) -ge 0) { return $null }
    $y2 = $big::Remainder($big::Multiply($y, $y), $p)
    $u = Get-BeaconMod ($big::Subtract($y2, 1)) $p
    $v = Get-BeaconMod ($big::Add($big::Multiply($c.D, $y2), 1)) $p
    $x2 = $big::Remainder($big::Multiply($u, $big::ModPow($v, $big::Subtract($p, 2), $p)), $p)
    $x = $big::ModPow($x2, $big::Divide($big::Add($p, 3), 8), $p)
    if (-not (Get-BeaconMod ($big::Subtract($big::Multiply($x, $x), $x2)) $p).IsZero) {
        $x = $big::Remainder($big::Multiply($x, $c.I), $p)
    }
    if (-not (Get-BeaconMod ($big::Subtract($big::Multiply($x, $x), $x2)) $p).IsZero) { return $null }
    if ($x.IsZero -and $sign -eq 1) { return $null }
    if ([int]$big::Remainder($x, 2) -ne $sign) { $x = $big::Subtract($p, $x) }
    , @($x, $y, $big::One, $big::Remainder($big::Multiply($x, $y), $p))
}

# P + Q on the curve (a = -1). The same formula doubles a point.
function Add-BeaconPoint($A, $B, $c) {
    $big = [System.Numerics.BigInteger]
    $p = $c.P
    $a1 = $big::Remainder($big::Multiply($big::Subtract($A[1], $A[0]), $big::Subtract($B[1], $B[0])), $p)
    $b1 = $big::Remainder($big::Multiply($big::Add($A[1], $A[0]), $big::Add($B[1], $B[0])), $p)
    $c1 = $big::Remainder($big::Multiply($big::Remainder($big::Multiply($A[3], $c.D2), $p), $B[3]), $p)
    $d1 = $big::Remainder($big::Multiply($big::Multiply($A[2], 2), $B[2]), $p)
    $e = $big::Subtract($b1, $a1)
    $f = $big::Subtract($d1, $c1)
    $g = $big::Add($d1, $c1)
    $h = $big::Add($b1, $a1)
    , @($big::Remainder($big::Multiply($e, $f), $p), $big::Remainder($big::Multiply($g, $h), $p), $big::Remainder($big::Multiply($f, $g), $p), $big::Remainder($big::Multiply($e, $h), $p))
}

# k * P, for k as 32 little-endian bytes.
function Get-BeaconMultiple([byte[]]$K, $Pt, $c) {
    $big = [System.Numerics.BigInteger]
    $q = @($big::Zero, $big::One, $big::One, $big::Zero)
    for ($i = $K.Length * 8 - 1; $i -ge 0; $i--) {
        $q = Add-BeaconPoint $q $q $c
        if ((($K[$i -shr 3] -shr ($i -band 7)) -band 1) -eq 1) { $q = Add-BeaconPoint $q $Pt $c }
    }
    , $q
}

# A point's 32-byte encoding.
function ConvertTo-BeaconEncoding($Pt, $c) {
    $big = [System.Numerics.BigInteger]
    $p = $c.P
    $zi = $big::ModPow((Get-BeaconMod $Pt[2] $p), $big::Subtract($p, 2), $p)
    $x = Get-BeaconMod ($big::Multiply($Pt[0], $zi)) $p
    $y = Get-BeaconMod ($big::Multiply($Pt[1], $zi)) $p
    $out = ConvertTo-BeaconBytes32 $y
    if (-not $x.IsEven) { $out[31] = $out[31] -bor 0x80 }
    , $out
}

# True when the 64 bytes are an Ed25519 signature by the 32-byte key over the message, by
# RFC 8032's rule as ring and openssl apply it: S below L, the key a point, and the encoding of
# [S]B - [h]A equal to R byte for byte.
function Test-BeaconSignature([byte[]]$Key, [byte[]]$Message, [byte[]]$Signature) {
    if ($null -eq $Key -or $null -eq $Signature -or $Key.Length -ne 32 -or $Signature.Length -ne 64) { return $false }
    if ($null -eq $Message) { $Message = New-Object byte[] 0 }
    $c = Get-BeaconCurve
    $r = New-Object byte[] 32
    $s = New-Object byte[] 32
    [Array]::Copy($Signature, 0, $r, 0, 32)
    [Array]::Copy($Signature, 32, $s, 0, 32)
    if ((ConvertTo-BeaconInt $s).CompareTo($c.L) -ge 0) { return $false }
    $a = ConvertFrom-BeaconPoint $Key $c
    if ($null -eq $a) { return $false }
    $all = New-Object System.IO.MemoryStream
    $all.Write($r, 0, 32)
    $all.Write($Key, 0, 32)
    $all.Write($Message, 0, $Message.Length)
    $h = [System.Numerics.BigInteger]::Remainder((ConvertTo-BeaconInt (Get-BeaconSha512 $all.ToArray())), $c.L)
    $minusA = @((Get-BeaconMod ([System.Numerics.BigInteger]::Negate($a[0])) $c.P), $a[1], $a[2], (Get-BeaconMod ([System.Numerics.BigInteger]::Negate($a[3])) $c.P))
    $q = Add-BeaconPoint (Get-BeaconMultiple $s $c.B $c) (Get-BeaconMultiple (ConvertTo-BeaconBytes32 $h) $minusA $c) $c
    $seen = ConvertTo-BeaconEncoding $q $c
    for ($i = 0; $i -lt 32; $i++) { if ($seen[$i] -ne $r[$i]) { return $false } }
    $true
}

# A key in base64 as its 32 bytes, or $null. All zeros is the placeholder, which is no key.
function ConvertFrom-BeaconKey([string]$Text) {
    if ($Text -notmatch '^[A-Za-z0-9+/]{43}=$') { return $null }
    try { $k = [Convert]::FromBase64String($Text) } catch { return $null }
    if ($k.Length -ne 32 -or -not ($k | Where-Object { $_ -ne 0 })) { return $null }
    , $k
}

# True when one of the first 8 lines of a signature file (its text) is the base64 of a
# signature over the message by one of the keys (base64), as setup.sh reads one.
function Test-BeaconSignatureFile([byte[]]$Message, [string]$SignatureText, [string[]]$KeyList) {
    $lines = @($SignatureText -split "`n" | ForEach-Object { $_ -replace '[\r\t ]', '' } | Where-Object { $_ -ne '' } | Select-Object -First 8)
    foreach ($line in $lines) {
        try { $sig = [Convert]::FromBase64String($line) } catch { continue }
        if ($sig.Length -ne 64) { continue }
        foreach ($text in $KeyList) {
            $key = ConvertFrom-BeaconKey $text
            if ($null -ne $key -and (Test-BeaconSignature $key $Message $sig)) { return $true }
        }
    }
    $false
}

# MARK: Small checks

function Test-BeaconVersion([string]$v) { $v -match '^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$' }
function Test-BeaconHex64([string]$v) { $v -cmatch '^[0-9a-f]{64}$' }

# A version as one number that compares as versions do.
function Get-BeaconVersionNumber([string]$v) {
    $parts = $v.Split('.')
    [decimal]$parts[0] * 1000000000000000000 + [decimal]$parts[1] * 1000000000 + [decimal]$parts[2]
}

# A time as the release list writes it: YYYY-MM-DDTHH:MM:SSZ, in UTC. PowerShell 7 reads such a
# JSON string as a date: it is written back the same way.
function ConvertTo-BeaconStamp($v) {
    if ($v -is [datetime]) { return $v.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }
    if ($v -is [string] -and $v -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$') { return $v }
    $null
}

# True from that second on, by this computer's clock. The digits alone compare as the times do.
function Test-BeaconPast([string]$Stamp) {
    $now = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture)
    [decimal]$now -ge [decimal]($Stamp -replace '[^0-9]', '')
}

# MARK: Output

# One OSC 7501 record, from the app only. Title and sentence travel in base64, as Rex reads them.
function Write-BeaconRecord([string]$State, [string]$Title, [string]$Text, [string]$Field = '') {
    if (-not $run.Records) { return }
    $t = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Title))
    $m = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
    $extra = if ($Field) { ":$Field" } else { '' }
    $esc = [char]27
    [Console]::Out.Write("$esc]7501;id=rexduo-setup:app=rexduo-setup:state=$State$($extra):title=$($t):msg=$m$esc\")
    [Console]::Out.Flush()
}

function Write-BeaconStep([string]$Title, [int]$Percent, [string]$Text) {
    Write-Host $Text
    Write-BeaconRecord working $Title $Text "progress=$Percent"
}

# Stops the run with one of the exit codes above and a sentence that says why.
function Stop-BeaconSetup([string]$Code, [string]$Text) {
    $e = New-Object System.Exception $Text
    $e.Data['BeaconCode'] = $Code
    throw $e
}

function Get-BeaconExitCode([string]$Code) {
    switch ($Code) {
        'ARGS' { 10 } 'ARCH' { 11 } 'NET' { 13 } 'VERIFY' { 14 } 'WRITE' { 15 } 'BUSY' { 16 } 'SERVICE' { 17 }
        'BLOCKED' { 22 } 'LANGUAGE' { 23 } default { 21 }
    }
}

# True when an error, or one it wraps, is Windows refusing a file it found malware in
# (ERROR_VIRUS_INFECTED, 225, or ERROR_VIRUS_DELETED, 226).
function Test-BeaconVirusError($ErrorRecord) {
    $e = if ($ErrorRecord -is [System.Management.automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    while ($null -ne $e) {
        $code = $e.HResult -band 0xFFFF
        if (($e.HResult -band 0xFFFF0000) -eq 0x80070000 -and ($code -eq 225 -or $code -eq 226)) { return $true }
        if ($e -is [System.ComponentModel.Win32Exception] -and ($e.NativeErrorCode -eq 225 -or $e.NativeErrorCode -eq 226)) { return $true }
        $e = $e.InnerException
    }
    $false
}

function Get-BeaconBlockedText([string]$What) {
    "Windows security removed or blocked $What as it was downloaded (Microsoft Defender or another antivirus program). Nothing was installed. Open Windows Security, Protection history, to see what it found. $($names.Beacon) is open source; if you trust this release, allow it there and try again."
}

# MARK: This computer

# Stops unless this PowerShell, this Windows and this processor can run Beacon. The language
# mode is checked first, with nothing Constrained Language refuses.
function Assert-BeaconComputer {
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        Stop-BeaconSetup LANGUAGE "PowerShell runs in $($ExecutionContext.SessionState.LanguageMode) mode here (a policy of this computer's), and the installer needs Full Language mode. Nothing was installed. Install $($names.Beacon) by hand: docs/helper.md, Windows."
    }
    if ($PSVersionTable.PSVersion -lt [Version]'5.1') {
        Stop-BeaconSetup LANGUAGE "The installer needs PowerShell 5.1 or later; this is $($PSVersionTable.PSVersion). Nothing was installed."
    }
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        Stop-BeaconSetup ARCH "This installer is for Windows. On a Mac or Linux, use install.sh. Nothing was installed."
    }
    $build = [Environment]::OSVersion.Version.Build
    if ([Environment]::OSVersion.Version.Major -lt 10 -or $build -lt 17763) {
        Stop-BeaconSetup ARCH "$($names.Beacon) needs Windows 10 version 1809 or later. Nothing was installed."
    }
    # The processor of Windows itself, not of this PowerShell (which may run emulated).
    $cpu = ''
    try { $cpu = [string](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop).PROCESSOR_ARCHITECTURE } catch { $cpu = '' }
    if (-not $cpu) { $cpu = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE } }
    switch ($cpu.ToUpperInvariant()) {
        'AMD64' { }
        # Windows 11 on Arm runs x64 programs under emulation; Windows 10 on Arm runs none.
        'ARM64' {
            if ($build -lt 22000) {
                Stop-BeaconSetup ARCH "This PC runs Windows 10 on Arm, which can't run x64 programs, and $($names.Beacon) has no Arm build yet. It runs on Windows 11 on Arm (under emulation) and on x64 PCs. Nothing was installed."
            }
        }
        default { Stop-BeaconSetup ARCH "$($names.Beacon) runs on 64-bit Windows only (x64, or Windows 11 on Arm). Nothing was installed." }
    }
}

function Get-BeaconPlaces {
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $local -or -not [System.IO.Path]::IsPathRooted($local)) {
        Stop-BeaconSetup WRITE "Windows did not say where this user's local application data is (%LOCALAPPDATA%). Nothing was changed."
    }
    @{
        Programs = Join-Path $local "Programs\$($names.Beacon)"
        State = Join-Path $local $names.Beacon
    }
}

# True for a path that is a link, a junction or another reparse point.
function Test-BeaconLink([string]$Path) {
    try { $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { return $false }
    [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

# The Rex server this tab belongs to, when Rex reaches it over https (Beacon finds Rex's own
# pipe on this computer by itself).
function Get-BeaconServer {
    $s = [string]$env:REX_SERVER
    if ($s.Length -le 512 -and $s -match '^https://[^\s"]+$' -and $s -notmatch '[\x00-\x1f\x7f]') { return $s }
    ''
}

# MARK: One install at a time

function Enter-BeaconLock {
    $m = New-Object System.Threading.Mutex($false, 'Local\PteronBeaconSetup')
    $mine = $false
    try { $mine = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $mine = $true }
    if (-not $mine) {
        $m.Dispose()
        Stop-BeaconSetup BUSY "Another install or removal of $($names.Beacon) is running. Let it finish, then try again."
    }
    $m
}

# MARK: Beacon's own updates

# Beacon updates itself under update.lock in its state folder (src/update.rs, UpdateLock): a
# file made only where there is none, which holds the id of the process that updates. One whose
# process is gone, that holds no id, or that is older than 30 minutes is stale, and the next
# update takes it over. The installer takes the same lock before it stops Beacon or touches its
# files, and holds it until the new Beacon runs: meanwhile no update begins, and no Beacon acts
# on what an update left (its finisher, its record update_pair.json, the copies beside the
# programs), as each of those takes the lock first.

# What holds the lock at $Path: 'free' (none, or a stale one), 'mine' (this process) or
# 'other'. Beacon's rule, but that one naming this process was left by an earlier run of the
# installer in this same PowerShell, and is stale too.
function Get-BeaconLockHolder([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'free' }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($Path).Trim() } catch { $text = '' }
    if ($text -notmatch '^[0-9]{1,10}$' -or [long]$text -gt [int]::MaxValue) { return 'free' }
    $age = 0
    try { $age = ([DateTime]::UtcNow - (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).LastWriteTimeUtc).TotalMinutes } catch { $age = 0 }
    if ($age -ge 30) { return 'free' }
    if ([int]$text -eq $PID) { return 'mine' }
    if ([int]$text -gt 0 -and (Get-Process -Id ([int]$text) -ErrorAction SilentlyContinue)) { return 'other' }
    'free'
}

# True while an update's finisher runs from the programs' folder (`finish-update`): it takes
# the lock over from the background run that started it, and may not have yet.
function Test-BeaconFinishing([string]$Dir) {
    $folder = [System.IO.Path]::GetFullPath($Dir).TrimEnd('\')
    $found = @()
    try { $found = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = '$($names.Console)'" -ErrorAction Stop) } catch { return $false }
    [bool]($found | Where-Object {
            $_.ExecutablePath -and [string]::Equals([System.IO.Path]::GetDirectoryName($_.ExecutablePath), $folder, [StringComparison]::OrdinalIgnoreCase) -and $_.CommandLine -match '(^|\s)finish-update(\s|$)'
        })
}

# Takes update.lock as an update of Beacon's does, waiting up to $names.UpdateSeconds while an
# update runs. Its path, or '' when there is no state folder (no Beacon ran here, so none
# updates).
function Enter-BeaconUpdateLock($places) {
    if (-not (Test-Path -LiteralPath $places.State -PathType Container)) { return '' }
    if (Test-BeaconLink $places.State) { Stop-BeaconSetup WRITE "$($places.State) is a link, not a folder, so it was left as it is. Nothing was changed." }
    $path = Join-Path $places.State 'update.lock'
    $until = [DateTime]::UtcNow.AddSeconds($names.UpdateSeconds)
    $said = $false
    while ($true) {
        if ((Get-BeaconLockHolder $path) -ne 'other' -and -not (Test-BeaconFinishing $places.Programs)) {
            # A stale lock is taken over: removed, then made again, as Beacon does.
            if (Test-Path -LiteralPath $path) { [void](Remove-BeaconItem $path) }
            $file = $null
            try { $file = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read) } catch { $file = $null }
            if ($null -ne $file) {
                try {
                    $bytes = [Text.Encoding]::ASCII.GetBytes([string]$PID)
                    $file.Write($bytes, 0, $bytes.Length)
                } finally { $file.Dispose() }
                return $path
            }
            # Made meanwhile by an update that started: it is looked at again.
        }
        if ([DateTime]::UtcNow -ge $until) { Stop-BeaconSetup BUSY "$($names.Beacon) is updating itself. Nothing was changed. Try again in a few minutes." }
        if (-not $said) {
            Write-BeaconStep wait 60 "$($names.Beacon) is updating itself; waiting for that to finish..."
            $said = $true
        }
        Start-Sleep -Milliseconds 500
    }
}

# Stops the run unless the lock still names this process: an update's finisher started before
# it was taken, and has made it its own since (it overwrites it). Nothing was stopped yet.
function Assert-BeaconUpdateLock([string]$Path) {
    if (-not $Path) { return }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($Path).Trim() } catch { $text = '' }
    if ($text -ne [string]$PID) { Stop-BeaconSetup BUSY "$($names.Beacon) began to update itself. Nothing was changed. Try again in a few minutes." }
}

# Lets go of the lock, unless something else has made it its own.
function Exit-BeaconUpdateLock([string]$Path) {
    if (-not $Path) { return }
    try { if ([System.IO.File]::ReadAllText($Path).Trim() -eq [string]$PID) { [System.IO.File]::Delete($Path) } } catch { }
}

# MARK: Downloads

# Downloads a file to a path, refusing more than $Max bytes. 'ok', 'big' or 'net'; a file
# Windows security removed stops the run.
function Get-BeaconDownload([string]$Url, [string]$Path, [long]$Max, [string]$What) {
    try {
        Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing -TimeoutSec 300 -MaximumRedirection 5 -ErrorAction Stop
    } catch {
        if (Test-BeaconVirusError $_) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $What) }
        return 'net'
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $What) }
    if ((Get-Item -LiteralPath $Path -Force).Length -gt $Max) { return 'big' }
    'ok'
}

function Read-BeaconBytes([string]$Path, [string]$What) {
    try { , [System.IO.File]::ReadAllBytes($Path) } catch {
        if ((Test-BeaconVirusError $_) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $What) }
        Stop-BeaconSetup WRITE "The installer couldn't read its own download ($What). Nothing was installed."
    }
}

# Run by hand: reads the release list and checks it as Beacon's updater does (signature,
# contents, then expiry). Returns the version and the two programs' entries.
function Read-BeaconRelease([string]$Stage) {
    $none = 'Nothing was installed.'
    $base = Get-BeaconBase
    Write-Host 'Getting the list of releases...'
    foreach ($name in 'manifest.json', 'manifest.json.sig') {
        $max = if ($name -eq 'manifest.json') { $names.MaxList } else { $names.MaxSig }
        switch (Get-BeaconDownload "$base/helper-latest/$name" (Join-Path $Stage $name) $max 'the release list') {
            'big' { Stop-BeaconSetup VERIFY "The release list is larger than a release list can be. $none" }
            'net' { Stop-BeaconSetup NET "This computer couldn't download the release list. Check its internet connection and try again." }
        }
    }
    $keys = Get-BeaconKeys
    Write-Host "Releases of $($names.Beacon) are signed with one of these keys (SHA-256 of the key):"
    Write-Host "  primary   $(Get-BeaconBytesSha256 ([Convert]::FromBase64String($keys[0])))"
    Write-Host "  recovery  $(Get-BeaconBytesSha256 ([Convert]::FromBase64String($keys[1])))"
    $data = Read-BeaconBytes (Join-Path $Stage 'manifest.json') 'the release list'
    $sigText = [Text.Encoding]::ASCII.GetString((Read-BeaconBytes (Join-Path $Stage 'manifest.json.sig') 'the release list'))
    if (-not (Test-BeaconSignatureFile $data $sigText $keys)) { Stop-BeaconSetup VERIFY "The release list's signature doesn't match. $none" }
    try { $m = [Text.Encoding]::UTF8.GetString($data) | ConvertFrom-Json } catch { $m = $null }
    if ($null -eq $m) { Stop-BeaconSetup VERIFY "The release list is not a release list. $none" }
    $v = [string]$m.version
    if (-not (Test-BeaconVersion $v)) { Stop-BeaconSetup VERIFY "The release list has no version. $none" }
    $min = [string]$m.min_version
    if (-not (Test-BeaconVersion $min)) { Stop-BeaconSetup VERIFY "The release list has no oldest supported version. $none" }
    if ((Get-BeaconVersionNumber $v) -lt (Get-BeaconVersionNumber $min)) { Stop-BeaconSetup VERIFY "The release list asks for a newer version than it names. $none" }
    $expires = ConvertTo-BeaconStamp $m.expires_at
    if (-not $expires) { Stop-BeaconSetup VERIFY "The release list doesn't say when it expires. $none" }
    if (Test-BeaconPast $expires) {
        $now = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        Stop-BeaconSetup VERIFY "The release list expired at $($expires -replace 'T', ' ' -replace 'Z', '') UTC, by this computer's clock, which says it is $now UTC. If that is not the time, check this computer's clock (Settings, Time and language, Date and time: Set time automatically, Sync now) and try again. Otherwise the list will be signed again soon. $none"
    }
    $entries = @{}
    foreach ($pair in @(@($names.ConsoleEntry, $names.ConsoleAsset), @($names.RunnerEntry, $names.RunnerAsset))) {
        $a = if ($null -ne $m.assets) { $m.assets.($pair[0]) } else { $null }
        if ($null -eq $a) { Stop-BeaconSetup ARCH "Version $v of $($names.Beacon) has no build for Windows. $none" }
        $sha = [string]$a.sha256
        $size = $a.size
        if ([string]$a.url -cne "$base/helper-v$v/$($pair[1])") { Stop-BeaconSetup VERIFY "The release list names another address for $($pair[1]). $none" }
        if (-not (Test-BeaconHex64 $sha.ToLowerInvariant())) { Stop-BeaconSetup VERIFY "The release list names no SHA-256 for $($pair[1]). $none" }
        if (-not ($size -is [int] -or $size -is [long]) -or $size -lt 1 -or $size -gt $names.MaxAsset) { Stop-BeaconSetup VERIFY "The release list names no size for $($pair[1]). $none" }
        $entries[$pair[0]] = @{ Sha256 = $sha.ToLowerInvariant(); Size = [long]$size }
    }
    @{ Version = $v; Entries = $entries; Keys = $keys }
}

# From the app: what it checked in the signed release list, and the keys it trusts.
function Read-BeaconArguments {
    $bad = 'The installer was started with arguments it does not accept. Nothing was installed.'
    if (-not (Test-BeaconVersion $Version)) { Stop-BeaconSetup ARGS $bad }
    foreach ($h in $ConsoleSha256, $RunnerSha256) { if (-not (Test-BeaconHex64 $h)) { Stop-BeaconSetup ARGS $bad } }
    $sizes = foreach ($s in $ConsoleSize, $RunnerSize) {
        if ($s -notmatch '^[1-9][0-9]{0,9}$' -or [long]$s -gt $names.MaxAsset) { Stop-BeaconSetup ARGS $bad }
        [long]$s
    }
    $keyList = @($Keys -split ',')
    if ($keyList.Count -lt 1 -or $keyList.Count -gt 6) { Stop-BeaconSetup ARGS $bad }
    foreach ($k in $keyList) { if ($null -eq (ConvertFrom-BeaconKey $k)) { Stop-BeaconSetup ARGS $bad } }
    @{
        Version = $Version
        Entries = @{
            $names.ConsoleEntry = @{ Sha256 = $ConsoleSha256; Size = $sizes[0] }
            $names.RunnerEntry = @{ Sha256 = $RunnerSha256; Size = $sizes[1] }
        }
        Keys = $keyList
    }
}

# Downloads both programs and checks each: size, SHA-256, then the signature over
# `rex-duo-helper|<version>|<entry>|<sha256>`. Returns the two checked files.
function Get-BeaconPrograms($release, [string]$Stage) {
    $none = 'Nothing was installed.'
    $base = Get-BeaconBase
    $v = $release.Version
    Write-BeaconStep download 10 "Downloading $($names.Beacon) $v..."
    $files = @{}
    foreach ($pair in @(@($names.ConsoleEntry, $names.ConsoleAsset), @($names.RunnerEntry, $names.RunnerAsset))) {
        $entry, $asset = $pair
        $want = $release.Entries[$entry]
        $path = Join-Path $Stage $asset
        switch (Get-BeaconDownload "$base/helper-v$v/$asset" $path $want.Size $asset) {
            'big' { Stop-BeaconSetup VERIFY "The download of $asset is larger than the release list says. $none" }
            'net' { Stop-BeaconSetup NET "This computer couldn't download $($names.Beacon). Check its internet connection and try again." }
        }
        switch (Get-BeaconDownload "$base/helper-v$v/$asset.sig" "$path.sig" $names.MaxSig "the signature of $asset") {
            'big' { Stop-BeaconSetup VERIFY "The signature of $asset is larger than a signature can be. $none" }
            'net' { Stop-BeaconSetup NET "This computer couldn't download the signature of $asset. Check its internet connection and try again." }
        }
        $files[$entry] = $path
    }
    foreach ($entry in $names.ConsoleEntry, $names.RunnerEntry) {
        $want = $release.Entries[$entry]
        $path = $files[$entry]
        $asset = Split-Path -Leaf $path
        Write-BeaconStep verify 50 "Checking it's the real $($names.Beacon) ($asset, SHA-256 $($want.Sha256.Substring(0, 12))...)..."
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $asset) }
        if ((Get-Item -LiteralPath $path -Force).Length -ne $want.Size) { Stop-BeaconSetup VERIFY "The download of $asset is not the size the release list says. $none" }
        try { $sha = Get-BeaconFileSha256 $path } catch {
            if ((Test-BeaconVirusError $_) -or -not (Test-Path -LiteralPath $path)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $asset) }
            Stop-BeaconSetup WRITE "The installer couldn't read its own download ($asset). $none"
        }
        if ($sha -ne $want.Sha256) { Stop-BeaconSetup VERIFY "The download of $asset is not the file the release list names (SHA-256). $none" }
        $text = [Text.Encoding]::ASCII.GetBytes("rex-duo-helper|$v|$entry|$sha")
        $sigText = [Text.Encoding]::ASCII.GetString((Read-BeaconBytes "$path.sig" "the signature of $asset"))
        if (-not (Test-BeaconSignatureFile $text $sigText $release.Keys)) { Stop-BeaconSetup VERIFY "The signature of $asset doesn't match. $none" }
    }
    $files
}

# MARK: The programs

# The files an install, an update or a failed update leaves in the programs' folder: both
# programs, a version set aside or on its way in or back, one that did not start, a download
# and the installer's own copies (new ones on their way in, and installed ones moved aside).
function Get-BeaconProgramFiles([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return @() }
    $programs = '(rex-duo-helper|rex-duo-helperw)\.exe'
    $pattern = "^($programs(\.previous|\.new|\.restore|\.failed-[0-9]+)?|\.$programs\.(download|setup|kept)-[0-9]+)$"
    @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer -and $_.Name -match $pattern })
}

# Deletes a file or a folder without following a link inside it: a link is removed, never
# what it points to. False when something stayed.
function Remove-BeaconItem([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.PSIsContainer -and -not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)) { [void](Remove-BeaconItem $child.FullName) }
            [System.IO.Directory]::Delete($Path, $false)
        } elseif ($item.PSIsContainer) {
            [System.IO.Directory]::Delete($Path, $false)
        } else {
            if ($item.Attributes -band [System.IO.FileAttributes]::ReadOnly) { $item.Attributes = $item.Attributes -band -bnot [System.IO.FileAttributes]::ReadOnly }
            [System.IO.File]::Delete($Path)
        }
    } catch { }
    -not (Test-Path -LiteralPath $Path)
}

# Runs one of Beacon's commands and shows what it says (-Quiet: nothing). Its exit code and its
# lines.
function Invoke-BeaconCommand([string]$Program, [string[]]$Arguments, [switch]$Quiet) {
    $lines = New-Object System.Collections.Generic.List[string]
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Program @Arguments 2>&1 | ForEach-Object {
            $line = "$_"
            $lines.Add($line)
            if (-not $Quiet) { Write-Host $line }
        }
        $code = $LASTEXITCODE
    } catch {
        if (Test-BeaconVirusError $_) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText (Split-Path -Leaf $Program)) }
        Stop-BeaconSetup WRITE "$Program could not be started: $($_.Exception.Message)"
    } finally {
        $ErrorActionPreference = $before
    }
    @{ Code = $code; Lines = $lines }
}

# This user's Beacons that run from the programs' folder.
function Get-BeaconProcesses([string]$Dir) {
    $prefix = [System.IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
    @(Get-Process -Name 'rex-duo-helper', 'rex-duo-helperw' -ErrorAction SilentlyContinue | Where-Object {
            $p = $null
            try { $p = $_.Path } catch { }
            $p -and $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
        })
}

# Stops the Beacon that is installed, with its own `uninstall` (which also takes away the logon
# task and the Run value; `install` puts them back), and ends what still runs from its folder.
# Before an install what it says is shown only when it failed.
function Stop-BeaconInstalled($places) {
    $console = Join-Path $places.Programs $names.Console
    if (Test-Path -LiteralPath $console -PathType Leaf) {
        $done = Invoke-BeaconCommand $console @('uninstall') -Quiet
        # A removal shows what it did, but for the line that says the state folder stays: it
        # goes below.
        $shown = if ($done.Code -ne 0) { $done.Lines } elseif ($run.Mode -eq 'remove') { $done.Lines | Where-Object { $_ -notlike '*Registered phones stay in*' } } else { @() }
        $shown | ForEach-Object { Write-Host $_ }
    }
    foreach ($p in Get-BeaconProcesses $places.Programs) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
    }
    for ($left = 10; (Get-BeaconProcesses $places.Programs).Count -gt 0; $left--) {
        if ($left -le 0) { Stop-BeaconSetup WRITE "$($names.Beacon) is still running and could not be stopped. End it in Task Manager, then try again." }
        Start-Sleep -Seconds 1
    }
}

# The logon task and the Run value, removed whatever `uninstall` did. False when one stayed.
function Remove-BeaconLogon {
    $ok = $true
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $task = "$($names.Beacon)-$sid"
    $schtasks = Join-Path ([Environment]::SystemDirectory) 'schtasks.exe'
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $schtasks /query /tn $task 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            & $schtasks /delete /tn $task /f 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Host "Removed the scheduled task `"$task`"." } else { $ok = $false; Write-Host "Could not remove the scheduled task `"$task`". Remove it in Task Scheduler." }
        }
    } finally { $ErrorActionPreference = $before }
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    if ($null -ne (Get-ItemProperty -LiteralPath $runKey -Name $names.Beacon -ErrorAction SilentlyContinue)) {
        try {
            Remove-ItemProperty -LiteralPath $runKey -Name $names.Beacon -ErrorAction Stop
            Write-Host "Removed the Run value `"$($names.Beacon)`"."
        } catch { $ok = $false; Write-Host "Could not remove the Run value `"$($names.Beacon)`" in HKCU\Software\Microsoft\Windows\CurrentVersion\Run." }
    }
    $ok
}

# The way the installed Beacon starts at logon, noted before the installer stops it with its own
# `uninstall` (which takes the task and the Run value away): whether it was set up to start, and
# the arguments its `install` takes to set it up so again. Those come from the task's or the Run
# value's arguments, `run --log-file [--dry-run [--session ID]...]`, which `install` writes.
function Get-BeaconLogon {
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $task = "$($names.Beacon)-$sid"
    $schtasks = Join-Path ([Environment]::SystemDirectory) 'schtasks.exe'
    $line = $null
    $before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $xml = @(& $schtasks /query /tn $task /xml 2>$null)
        if ($LASTEXITCODE -eq 0) {
            $line = ''
            if (($xml -join "`n") -match '<Arguments>([^<]*)</Arguments>') { $line = $Matches[1] }
        }
    } catch { } finally { $ErrorActionPreference = $before }
    if ($null -eq $line) {
        $value = $null
        try { $value = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name $names.Beacon -ErrorAction Stop).($names.Beacon) } catch { $value = $null }
        if ($null -ne $value) { $line = if ([string]$value -match '^"[^"]*"\s*(.*)$') { $Matches[1] } else { '' } }
    }
    @{ Registered = ($null -ne $line); Args = @(ConvertFrom-BeaconRunLine ([string]$line)) }
}

# What `install` takes again from the background run's arguments: --dry-run and its sessions.
function ConvertFrom-BeaconRunLine([string]$Line) {
    $words = @($Line -split '\s+' | Where-Object { $_ })
    if ($words -cnotcontains '--dry-run') { return }
    '--dry-run'
    for ($i = 0; $i -lt $words.Count - 1; $i++) {
        if ($words[$i] -ceq '--session' -and $words[$i + 1] -cmatch '^session:[A-Za-z0-9-]{1,64}$') {
            '--session'
            $words[$i + 1]
            $i++
        }
    }
}

# Copies the two checked programs into their folder beside their places, under names of their
# own, and checks each copy again there, while the installed Beacon still runs. A copy that
# fails is removed with the other and stops the run with nothing else changed. Name to copy.
function Copy-BeaconStaged([string]$Dir, $files, $release) {
    $full = "The installer couldn't write to $Dir. Nothing was changed."
    $staged = @{}
    try {
        foreach ($pair in @(@($names.ConsoleEntry, $names.Console), @($names.RunnerEntry, $names.Runner))) {
            $entry, $name = $pair
            $copy = Join-Path $Dir ".$name.setup-$PID"
            $staged[$name] = $copy
            try { Copy-Item -LiteralPath $files[$entry] -Destination $copy -Force -ErrorAction Stop } catch {
                if (Test-BeaconVirusError $_) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $name) }
                Stop-BeaconSetup WRITE $full
            }
            $sha = ''
            try { $sha = Get-BeaconFileSha256 $copy } catch { $sha = '' }
            if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $name) }
            if ($sha -ne $release.Entries[$entry].Sha256) { Stop-BeaconSetup VERIFY "The copy of $name in $Dir is not the file that was checked. Nothing was changed." }
        }
    } catch {
        foreach ($copy in $staged.Values) { [void](Remove-BeaconItem $copy) }
        throw
    }
    $staged
}

# Puts the copies in their places. Each installed program is moved aside first, to
# .<name>.kept-<pid> in the same folder, and $kept says where (name to path) as it goes, so a
# failure part way can put back what moved.
function Switch-BeaconPrograms([string]$Dir, $staged, $kept) {
    foreach ($name in $names.Console, $names.Runner) {
        $target = Join-Path $Dir $name
        if (Test-Path -LiteralPath $target) {
            $aside = Join-Path $Dir ".$name.kept-$PID"
            if (-not (Remove-BeaconItem $aside)) { Stop-BeaconSetup WRITE "$aside is in the way and could not be deleted." }
            try { [System.IO.File]::Move($target, $aside) } catch { Stop-BeaconSetup WRITE "$target could not be moved aside: $($_.Exception.GetBaseException().Message)" }
            $kept[$name] = $aside
        }
        try { [System.IO.File]::Move($staged[$name], $target) } catch {
            if ((Test-BeaconVirusError $_) -or -not (Test-Path -LiteralPath $staged[$name] -PathType Leaf)) { Stop-BeaconSetup BLOCKED (Get-BeaconBlockedText $name) }
            Stop-BeaconSetup WRITE "$target could not be replaced: $($_.Exception.GetBaseException().Message)"
        }
    }
}

# After a failed replacement: stops whatever of the new Beacon runs, puts the programs that were
# moved aside back in their places and, when the installed Beacon was set up to start at logon,
# sets it up so again with its own `install` and the arguments it had, which starts it. What
# could not be done, as phrases (none when all was).
function Restore-BeaconInstalled($places, $kept, $logon) {
    $dir = $places.Programs
    $console = Join-Path $dir $names.Console
    # The new program's `uninstall` stops it and takes away the task its `install` may have made.
    if ($kept.ContainsKey($names.Console) -and (Test-Path -LiteralPath $console -PathType Leaf)) {
        try { [void](Invoke-BeaconCommand $console @('uninstall') -Quiet) } catch { }
    }
    foreach ($p in Get-BeaconProcesses $dir) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
    }
    for ($left = 10; $left -gt 0 -and (Get-BeaconProcesses $dir).Count -gt 0; $left--) { Start-Sleep -Seconds 1 }
    foreach ($name in $names.Console, $names.Runner) {
        if (-not $kept.ContainsKey($name)) { continue }
        $target = Join-Path $dir $name
        if (-not (Remove-BeaconItem $target)) { "$target could not be deleted"; continue }
        try { [System.IO.File]::Move($kept[$name], $target) } catch { "$($kept[$name]) could not be moved back to $target" }
    }
    if ($logon.Registered -and -not ($kept.Keys | Where-Object { Test-Path -LiteralPath $kept[$_] })) {
        $done = $null
        try { $done = Invoke-BeaconCommand $console (@('install') + $logon.Args) -Quiet } catch { $done = $null }
        if ($null -eq $done -or $done.Code -ne 0) { "it did not start again (to start it: & '$console' install)" }
    }
}

# Replaces the installed Beacon with the two checked programs and starts it, so that a failure
# at any step leaves the Beacon that was installed in its place and running as it ran:
#   1. both are copied beside their places under names of their own and checked there, while
#      the installed Beacon still runs (Copy-BeaconStaged); a failure here changes nothing else;
#   2. how the installed Beacon starts at logon is noted (Get-BeaconLogon), and it is stopped;
#   3. each installed program is moved aside and its copy takes its name (Switch-BeaconPrograms);
#   4. the new Beacon is set up to start at logon, and started (Start-BeaconInstalled).
# After a failure in 2 to 4 the programs moved aside are put back and set up to start as they
# were (Restore-BeaconInstalled). With no Beacon installed before, a failure in 2 or 3 deletes
# what it put in place; a Beacon that did not start in 4 stays, for `doctor` to say why.
# Once the new Beacon runs, what the old programs and earlier updates left is deleted, with the
# record of an update that was ended half-way, which would make a start put the old ones back.
function Install-BeaconPrograms($places, $files, $release, [string]$Lock) {
    $dir = $places.Programs
    if (Test-BeaconLink $dir) { Stop-BeaconSetup WRITE "$dir is a link, not a folder, so it was left as it is. Nothing was installed." }
    try { [void](New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop) } catch { Stop-BeaconSetup WRITE "The installer couldn't write to $dir. Nothing was installed." }
    $staged = Copy-BeaconStaged $dir $files $release
    try {
        $had = (Test-Path -LiteralPath (Join-Path $dir $names.Console)) -or (Test-Path -LiteralPath (Join-Path $dir $names.Runner))
        $logon = Get-BeaconLogon
        Assert-BeaconUpdateLock $Lock
        $kept = @{}
        $started = $false
        try {
            Stop-BeaconInstalled $places
            Switch-BeaconPrograms $dir $staged $kept
            $started = $true
            Start-BeaconInstalled $places $release
        } catch {
            $failure = $_
            if ($had) { Stop-BeaconRestored $failure @(Restore-BeaconInstalled $places $kept $logon) $logon $release.Version $places }
            if (-not $started) {
                foreach ($name in $names.Console, $names.Runner) { [void](Remove-BeaconItem (Join-Path $dir $name)) }
            }
            throw
        }
    } finally {
        foreach ($copy in $staged.Values) { [void](Remove-BeaconItem $copy) }
    }
    foreach ($f in Get-BeaconProgramFiles $dir) {
        if ($f.Name -ne $names.Console -and $f.Name -ne $names.Runner) { [void](Remove-BeaconItem $f.FullName) }
    }
    [void](Remove-BeaconItem (Join-Path $places.State 'update_pair.json'))
}

# Stops the run after a failed replacement, saying what failed and whether the Beacon that was
# installed is back, with the failure's exit code.
function Stop-BeaconRestored($Failure, [string[]]$Problems, $logon, [string]$Version, $places) {
    $e = $Failure.Exception
    $code = if ($e.Data.Contains('BeaconCode')) { [string]$e.Data['BeaconCode'] } else { 'OTHER' }
    $what = switch ($code) {
        'OTHER' { "the installer stopped: $($e.Message)" }
        'SERVICE' { "it did not start (its log: $(Join-Path $places.State 'helper.log'))." }
        default { $e.Message }
    }
    $back = if ($Problems.Count -gt 0) {
        "The $($names.Beacon) that was installed before could not be put back in full: $($Problems -join '; '). Run the installer again."
    } elseif ($logon.Registered) {
        "The $($names.Beacon) that was installed before is back in its place and runs again."
    } else {
        "The $($names.Beacon) that was installed before is back in its place."
    }
    Stop-BeaconSetup $code "Installing $($names.Beacon) $Version failed: $what $back"
}

# True when status.json names a running Beacon of the version or a newer one.
function Test-BeaconRunning($places, [string]$Want) {
    $status = Join-Path $places.State 'status.json'
    if (-not (Test-Path -LiteralPath $status -PathType Leaf)) { return $false }
    try { $s = [System.IO.File]::ReadAllText($status) | ConvertFrom-Json } catch { return $false }
    $v = [string]$s.version
    if (-not (Test-BeaconVersion $v) -or (Get-BeaconVersionNumber $v) -lt (Get-BeaconVersionNumber $Want)) { return $false }
    $id = $s.pid
    if (-not ($id -is [int] -or $id -is [long]) -or $id -le 0) { return $false }
    [bool](Get-Process -Id $id -ErrorAction SilentlyContinue)
}

# `rex-duo-helper.exe install`, with the setup code from the app read by Beacon itself.
function Start-BeaconInstalled($places, $release) {
    $console = Join-Path $places.Programs $names.Console
    $argv = @('install')
    $server = Get-BeaconServer
    if ($server) { $argv += @('--server', $server) }
    # From the app, Beacon reads the code and writes the `code` record itself (step 75), so
    # `start` follows once it has the code.
    if ($run.Mode -eq 'app') { $argv += '--setup-nonce-console' }
    if ($DryRun) {
        $argv += '--dry-run'
        foreach ($id in $Session) { $argv += @('--session', $id) }
    }
    if ($run.Mode -ne 'app') { Write-BeaconStep start 85 "Starting $($names.Beacon)..." }
    $done = Invoke-BeaconCommand $console $argv
    switch ($done.Code) {
        0 { }
        2 {
            $why = if ($run.Mode -eq 'app') { "What arrived is not a setup code of $($names.PhoneApp)." } else { 'Beacon refused its arguments.' }
            Stop-BeaconSetup ARGS "$why $($names.Beacon) was not set up to start."
        }
        default {
            $could = @($done.Lines | Where-Object { $_ -like 'Could not install*' } | Select-Object -First 1)
            if ($could.Count -gt 0) { Stop-BeaconSetup WRITE $could[0] }
        }
    }
    if ($run.Mode -eq 'app') { Write-BeaconStep start 85 "Starting $($names.Beacon)..." }
    for ($left = $names.WaitSeconds; -not (Test-BeaconRunning $places $release.Version); $left--) {
        if ($left -le 0) { Stop-BeaconSetup SERVICE "$($names.Beacon) is installed but didn't start. See $(Join-Path $places.State 'helper.log'), or run: & '$console' doctor" }
        Start-Sleep -Seconds 1
    }
}

# MARK: Never an older version

# The version the installed console program says it is (`version --json`), or '' when there is
# none, or it says none.
function Get-BeaconInstalledVersion($places) {
    $console = Join-Path $places.Programs $names.Console
    if (-not (Test-Path -LiteralPath $console -PathType Leaf)) { return '' }
    $done = $null
    try { $done = Invoke-BeaconCommand $console @('version', '--json') -Quiet } catch { return '' }
    if ($done.Code -ne 0) { return '' }
    $line = @($done.Lines | Where-Object { $_ -match '^\s*\{.*\}\s*$' } | Select-Object -Last 1)
    if ($line.Count -eq 0) { return '' }
    $v = ''
    try { $v = [string]($line[0] | ConvertFrom-Json).version } catch { return '' }
    if (Test-BeaconVersion $v) { $v } else { '' }
}

# The newest release list Beacon accepted here, as its updater keeps it (update_high_water.json,
# `{"version":"..."}`), or ''. The updater refuses a list older than that one.
function Get-BeaconHighWater([string]$State) {
    $path = Join-Path $State 'update_high_water.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Test-BeaconLink $path)) { return '' }
    $v = ''
    try { $v = [string]([System.IO.File]::ReadAllText($path) | ConvertFrom-Json).version } catch { return '' }
    if (Test-BeaconVersion $v) { $v } else { '' }
}

# Stops the run when $Want is older than the Beacon that is installed, or than the newest
# release list it accepted: a list that is old but still signed and not expired, replayed, would
# otherwise put back a version Beacon's own updates refuse. The same version again is fine.
function Assert-BeaconNotOlder($places, [string]$Want) {
    $wanted = Get-BeaconVersionNumber $Want
    $installed = Get-BeaconInstalledVersion $places
    $seen = Get-BeaconHighWater $places.State
    $why = ''
    if ($installed -and (Get-BeaconVersionNumber $installed) -gt $wanted) {
        $why = "$($names.Beacon) $installed is installed here"
    } elseif ($seen -and (Get-BeaconVersionNumber $seen) -gt $wanted) {
        $why = "$($names.Beacon) here has already taken the release list of version $seen"
    }
    if ($why) {
        Stop-BeaconSetup VERIFY "$why, and $Want is older. The installer puts in the same version again or a newer one, never an older one, as Beacon's own updates do: an old release list that is still signed could otherwise put back a version with a known problem. Nothing was changed. To install $Want anyway, remove $($names.Beacon) first (-Uninstall), then install it."
    }
}

# MARK: Install and remove

function Install-Beacon($places) {
    if ($run.Mode -eq 'app') { $release = Read-BeaconArguments }
    $stage = Join-Path ([System.IO.Path]::GetTempPath()) ("pteron-beacon-setup-" + [guid]::NewGuid().ToString('n'))
    try {
        [void](New-Item -ItemType Directory -Path $stage -Force -ErrorAction Stop)
    } catch { Stop-BeaconSetup WRITE "The installer couldn't make its own folder in $([System.IO.Path]::GetTempPath()). Nothing was installed." }
    try {
        if ($run.Mode -ne 'app') { $release = Read-BeaconRelease $stage }
        $files = Get-BeaconPrograms $release $stage
        # From here until the new Beacon runs, no update of Beacon's begins or carries on.
        $lock = Enter-BeaconUpdateLock $places
        try {
            Assert-BeaconNotOlder $places $release.Version
            Write-BeaconStep install 70 "Installing $($names.Beacon) $($release.Version) in $($places.Programs)..."
            Install-BeaconPrograms $places $files $release $lock
        } finally {
            Exit-BeaconUpdateLock $lock
        }
    } finally {
        [void](Remove-BeaconItem $stage)
    }
    $text = "$($names.Beacon) is installed and running ($($places.Programs))."
    Write-Host $text
    Write-BeaconRecord done done $text
    if ($run.Mode -ne 'app') { Write-Host "In $($names.PhoneApp) on your phone, turn on Settings > Notifications." }
}

function Remove-Beacon($places) {
    if (Test-BeaconLink $places.State) { Stop-BeaconSetup WRITE "$($places.State) is a link, not a folder, so it was left as it is. Nothing was removed." }
    if (Test-BeaconLink $places.Programs) { Stop-BeaconSetup WRITE "$($places.Programs) is a link, not a folder, so it was left as it is. Nothing was removed." }
    # Held until the state folder, the lock in it included, is deleted.
    $lock = Enter-BeaconUpdateLock $places
    try {
        Remove-BeaconFiles $places $lock
    } finally {
        Exit-BeaconUpdateLock $lock
    }
    $text = "$($names.Beacon) is removed from this computer."
    Write-Host $text
    Write-BeaconRecord done done $text
}

# The settings files that still have a hook of Beacon's, by its note of them (hooks.json): its
# `uninstall` took out what it could. A note that can't be read, or names no file, stands for them.
function Get-BeaconHooked([string]$State) {
    $note = Join-Path $State 'hooks.json'
    if (-not (Test-Path -LiteralPath $note -PathType Leaf)) { return }
    try { $notes = [System.IO.File]::ReadAllText($note) | ConvertFrom-Json } catch { return $note }
    if (-not $notes) { return $note }
    foreach ($n in $notes) {
        if ($n.state -eq 'away') { continue }
        $path = ([string]$n.path) -replace '^\\\\\?\\', ''
        if (-not $path -or ($n.state -ne 'there' -and $n.state -ne 'adding')) { $note; continue }
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $has = $true
        try { $has = [System.IO.File]::ReadAllText($path).Contains('agent-event') } catch { }
        if ($has) { $path }
    }
}

function Remove-BeaconFiles($places, [string]$Lock) {
    Write-BeaconStep stop 20 "Stopping $($names.Beacon)..."
    Assert-BeaconUpdateLock $Lock
    Stop-BeaconInstalled $places
    Write-BeaconStep remove 60 "Removing $($names.Beacon)..."
    $stayed = New-Object System.Collections.Generic.List[string]
    if (-not (Remove-BeaconLogon)) { $stayed.Add('its logon task or Run value') }
    foreach ($f in Get-BeaconProgramFiles $places.Programs) {
        if (-not (Remove-BeaconItem $f.FullName)) { $stayed.Add($f.FullName) }
    }
    if ((Test-Path -LiteralPath $places.Programs) -and -not (Get-ChildItem -LiteralPath $places.Programs -Force -ErrorAction SilentlyContinue)) {
        if (-not (Remove-BeaconItem $places.Programs)) { $stayed.Add($places.Programs) }
    }
    # The state folder: registered phones, Beacon's identity, its status and its log.
    $hooked = @(Get-BeaconHooked $places.State)
    if ($hooked.Count -gt 0) {
        # The note stays: by it the next install takes the hook out.
        foreach ($path in $hooked) { $stayed.Add("the agent-event hook in $path") }
        foreach ($f in @(Get-ChildItem -LiteralPath $places.State -Force -ErrorAction SilentlyContinue)) {
            if ($f.Name -ne 'hooks.json' -and -not (Remove-BeaconItem $f.FullName)) { $stayed.Add($f.FullName) }
        }
    } elseif (-not (Remove-BeaconItem $places.State)) { $stayed.Add($places.State) }
    # What earlier runs of this installer left in the temporary folder.
    Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Force -Filter 'pteron-beacon-setup-*' -ErrorAction SilentlyContinue | ForEach-Object { [void](Remove-BeaconItem $_.FullName) }
    if ($stayed.Count -gt 0) { Stop-BeaconSetup WRITE "$($names.Beacon) is stopped, but this could not be deleted: $($stayed -join ', ')." }
}

# MARK: Start

function Invoke-BeaconSetup {
    # Constrained Language mode refuses most of what follows, the way a failure is reported
    # included: it is told apart first, with nothing that mode refuses.
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        Write-Host "PowerShell runs in $($ExecutionContext.SessionState.LanguageMode) mode here (a policy of this computer's), and the installer needs Full Language mode. Nothing was changed. Install Pteron Beacon by hand instead: see docs/helper.md, Windows, at https://github.com/theabecaster/pteron."
        if ($Exit) { exit 23 }
        return
    }
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $names = Get-BeaconNames
    $mode = if ($Uninstall) { 'remove' } elseif ($Version -ne '') { 'app' } else { 'manual' }
    # Progress records go to the app, which starts the installer with -Exit.
    $run = @{ Mode = $mode; Records = [bool]$Exit }
    $code = 0
    $lock = $null
    try {
        Assert-BeaconComputer
        # Windows PowerShell 5.1 offers TLS 1.0 and 1.1 first unless told otherwise; GitHub takes
        # TLS 1.2 and later only.
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        if ($mode -eq 'remove' -and ($Version -ne '' -or $DryRun -or $Session.Count -gt 0)) {
            Stop-BeaconSetup ARGS 'The installer was started with arguments it does not accept. Nothing was removed.'
        }
        foreach ($id in $Session) { if ($id -notmatch '^session:[A-Za-z0-9-]{1,64}$') { Stop-BeaconSetup ARGS "-Session takes a Rex session id (session:<id>). Nothing was installed." } }
        if ($Session.Count -gt 0 -and -not $DryRun) { Stop-BeaconSetup ARGS '-Session is only for -DryRun. Nothing was installed.' }
        $lock = Enter-BeaconLock
        $places = Get-BeaconPlaces
        if ($mode -eq 'remove') { Remove-Beacon $places } else { Install-Beacon $places }
    } catch {
        $e = $_.Exception
        $tag = if ($e.Data.Contains('BeaconCode')) { [string]$e.Data['BeaconCode'] } else { 'OTHER' }
        $text = if ($tag -eq 'OTHER') { "The installer stopped: $($e.Message)" } else { $e.Message }
        $code = Get-BeaconExitCode $tag
        [Console]::Error.WriteLine($text)
        Write-BeaconRecord error "fail:E_$tag" $text
    } finally {
        if ($null -ne $lock) {
            try { $lock.ReleaseMutex() } catch { }
            $lock.Dispose()
        }
    }
    if ($Exit) { exit $code }
}

Invoke-BeaconSetup
