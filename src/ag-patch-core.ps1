# ag_patch core patcher (Windows)
#
# Finds ag's client binaries under the given root directories
# and rewrites the ASCII field name "ineligible" to "inexigible" (same
# length, so file size and every other byte offset stay untouched).
# That field is what the client uses to decide whether to show an
# "account/location ineligible" state; renaming it removes the
# client-side gate.
#
# This does NOT touch networking, proxies, DNS, telemetry or licensing.
# It never makes a network request itself.
#
# Usage:
#   ag-patch-core.ps1 -Roots <paths>              patch (default)
#   ag-patch-core.ps1 -Roots <paths> -DryRun       report only, no writes
#   ag-patch-core.ps1 -Roots <paths> -Restore      restore from .ag-original
#   ag-patch-core.ps1 -Roots <paths> -Restore -Force  restore even if changed
#   ag-patch-core.ps1 -Roots <paths> -NoKill       do not stop running processes
#   ag-patch-core.ps1 -Roots <paths> -Status       report state, no writes
#   ag-patch-core.ps1 -Version                     print version and exit
#
# Deliberately NOT colorized: this script's real-world output is almost
# always captured via `*>&1 | Tee-Object` (see ag-patch-run.ps1), and
# [Console]::IsOutputRedirected does not reliably detect that - it
# reflects the OS-level console handle, which Tee-Object's in-process
# pipeline never touches. Verified concretely (not assumed): running a
# script through a real pty, piped through `*>&1 | Tee-Object`, still
# reports IsOutputRedirected = False. Colorizing based on that signal
# would leak ANSI escape codes into the log file in the single most
# common real-world invocation path. Unlike Unix (where isatty() does
# correctly reflect `| tee`), there's no reliable signal here, so this
# script stays plain text rather than risk it.

param(
    [string[]]$Roots,
    [switch]$DryRun,
    [switch]$Restore,
    [switch]$Force,
    [switch]$NoKill,
    [switch]$Status,
    [switch]$Version
)

$AgPatchVersion = "2.2.4"
if ($Version) {
    Write-Host "ag_patch $AgPatchVersion"
    exit 0
}

$Needle = "ineligible"
$Replacement = "inexigible"
$Encoding = [System.Text.Encoding]::GetEncoding("ISO-8859-1")  # 1 byte <-> 1 char, lossless round-trip
$NeedleBytes = $Encoding.GetBytes($Needle)
$ReplacementBytes = $Encoding.GetBytes($Replacement)

function Write-Log {
    # Every line is timestamped and leveled, since this runs unattended
    # from the Scheduled Task most of the time - the only record of
    # what happened is whatever got written to the log file.
    param([string]$Level, [string]$Message)
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$ts] [$Level] $Message"
}

function Stop-AgProcesses {
    # Windows locks an executable while it's running; patching in place
    # requires it to be closed first. Only processes whose executable lives
    # under one of the roots we are about to patch are touched, and only
    # when the caller has already established that something needs patching
    # (see the dry scan in the main patch path). -NoKill disables it fully.
    param([string[]]$Roots, [switch]$NoKill)
    if ($NoKill) { return }

    $dirPrefixes = @()
    $exactFiles = @()
    foreach ($r in $Roots) {
        if ([string]::IsNullOrWhiteSpace($r) -or -not (Test-Path -LiteralPath $r)) { continue }
        $full = [System.IO.Path]::GetFullPath($r)
        if (Test-Path -LiteralPath $r -PathType Container) {
            $dirPrefixes += $full.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        } else {
            $exactFiles += $full
        }
    }
    if ($dirPrefixes.Count -eq 0 -and $exactFiles.Count -eq 0) { return }

    $names = @("Antigravity", "Antigravity IDE", "language_server", "agy")
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            $procPath = $null
            try { $procPath = $_.Path } catch {}
            if (-not $procPath) { return }  # cannot inspect it, so leave it alone
            $fullProc = [System.IO.Path]::GetFullPath($procPath)

            $under = $false
            foreach ($p in $dirPrefixes) {
                if ($fullProc.StartsWith($p, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $under = $true; break
                }
            }
            if (-not $under) {
                foreach ($p in $exactFiles) {
                    if ([string]::Equals($fullProc, $p, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $under = $true; break
                    }
                }
            }
            if (-not $under) { return }

            try { $_.Kill(); $_.WaitForExit(3000) } catch {}
        }
    }
}

function Test-FileLooksLikePE {
    # Cheap header-only check so huge non-PE files (logs, data blobs) are
    # never read fully into memory just to be discarded.
    param([string]$Path)
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            if ($fs.Length -lt 2) { return $false }
            $hdr = New-Object byte[] 2
            if ($fs.Read($hdr, 0, 2) -lt 2) { return $false }
            return ($hdr[0] -eq 0x4D -and $hdr[1] -eq 0x5A)
        } finally {
            $fs.Dispose()
        }
    } catch {
        return $false
    }
}

function Test-FileNeedsPatch {
    # Cheap pre-scan used only to decide whether it is worth stopping running
    # processes at all; the real patch pass re-reads the file afterwards.
    param([string]$Path)
    if (-not (Test-FileLooksLikePE $Path)) { return $false }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $false
    }
    if (-not (Test-LooksLikePE $bytes)) { return $false }
    return (Find-NextByteMatch -Bytes $bytes -Needle $NeedleBytes -Start 0) -ge 0
}

function Test-LooksLikePE {
    param([byte[]]$Bytes)
    return ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0x4D -and $Bytes[1] -eq 0x5A)
}

function Find-NextByteMatch {
    # Byte-level search instead of decoding the whole file to a string and
    # running a regex over it: the old string+regex path materialized several
    # full-size copies (two strings, plus a third byte array) and is much
    # slower. Array.IndexOf does the first-byte scan in native code; only
    # candidates get the short manual comparison.
    param([byte[]]$Bytes, [byte[]]$Needle, [int]$Start)
    $n = $Needle.Length
    $last = $Bytes.Length - $n
    if ($n -eq 0 -or $last -lt $Start) { return -1 }
    $first = $Needle[0]
    $i = $Start
    while ($true) {
        $idx = [Array]::IndexOf($Bytes, $first, $i)
        if ($idx -lt 0 -or $idx -gt $last) { return -1 }
        $match = $true
        for ($j = 1; $j -lt $n; $j++) {
            if ($Bytes[$idx + $j] -ne $Needle[$j]) { $match = $false; break }
        }
        if ($match) { return $idx }
        $i = $idx + 1
    }
}

function Test-ContainsBytes {
    param([byte[]]$Bytes, [byte[]]$Needle)
    if ($null -eq $Bytes -or $Bytes.Length -lt $Needle.Length) { return $false }
    return (Find-NextByteMatch -Bytes $Bytes -Needle $Needle -Start 0) -ge 0
}

function Move-IntoPlace {
    # File.Replace keeps the destination's ACLs and file attributes; a plain
    # Move-Item would give the result the temp file's defaults instead.
    # Some filesystems do not implement Replace, so fall back there.
    param([string]$Source, [string]$Destination)
    if ([System.IO.Directory]::Exists($Destination)) {
        # Move-Item would silently move the temp file *into* this directory.
        throw "destination is a directory"
    }
    try {
        [System.IO.File]::Replace($Source, $Destination, $null)
    } catch {
        # -ErrorAction Stop matters: Move-Item failures are non-terminating by
        # default, which would let the caller log a successful patch/restore
        # even though the destination was never updated.
        Move-Item -Force -ErrorAction Stop -LiteralPath $Source -Destination $Destination
    }
}

function Get-SiblingTempPath {
    param([string]$Path, [string]$Suffix)
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    $base = [System.IO.Path]::GetFileName($Path)
    if ($base.Length -gt 32) { $base = $base.Substring(0, 32) }
    $name = "." + $base + "." + [System.Guid]::NewGuid().ToString("N") + $Suffix
    return [System.IO.Path]::Combine($dir, $name)
}

function Write-NewFileBytes {
    # CreateNew refuses an existing path, so a planted symlink/reparse point
    # at the temp name is never followed.
    param([string]$Path, [byte[]]$Bytes)
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
    } finally {
        $stream.Dispose()
    }
}

function Write-AtomicBytes {
    param([string]$Path, [byte[]]$Bytes)
    $tmp = Get-SiblingTempPath -Path $Path -Suffix ".ag-patch.tmp"
    try {
        Write-NewFileBytes -Path $tmp -Bytes $Bytes
        Move-IntoPlace -Source $tmp -Destination $Path
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        throw
    }
}

function Write-AtomicText {
    param([string]$Path, [string]$Text)
    $tmp = Get-SiblingTempPath -Path $Path -Suffix ".ag-patch.tmp"
    try {
        $encoding = New-Object System.Text.UTF8Encoding($false)
        Write-NewFileBytes -Path $tmp -Bytes $encoding.GetBytes($Text)
        Move-IntoPlace -Source $tmp -Destination $Path
    } catch {
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        throw
    }
}

function Get-FileSha256 {
    # Used for the .ag-patched sidecar. Hashing the written file (rather
    # than trusting mtimes) is what lets restore tell a normal patched
    # binary apart from one the vendor replaced after patching.
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $hash = $sha.ComputeHash($stream)
            return ([System.BitConverter]::ToString($hash)).Replace("-", "").ToLowerInvariant()
        } finally {
            $stream.Dispose()
        }
    } finally {
        $sha.Dispose()
    }
}

function Test-SameFileBytes {
    # Only consulted on the "would refuse" path. A repeat restore (or one
    # after a manual Copy-Item of the backup over the target) leaves the
    # target byte-identical to its backup, which is already the desired
    # state and must not be reported as a stale-backup refusal.
    param([string]$A, [string]$B)
    try {
        if ((Get-Item -LiteralPath $A).Length -ne (Get-Item -LiteralPath $B).Length) {
            return $false
        }
        return (Get-FileSha256 $A) -eq (Get-FileSha256 $B)
    } catch {
        return $false
    }
}

function Get-FilesUnder {
    # Manual walk instead of Get-ChildItem -Recurse: that follows directory
    # junctions/symlinks without any cycle detection, so a single link cycle
    # can recurse forever (the Python core guards this with a visited-inode
    # set). Skipping nested reparse points keeps cycles impossible; the root
    # itself is still traversed, matching a symlinked-root argument.
    param([string]$Root)
    $stack = New-Object System.Collections.Stack
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $entries = $null
        try { $entries = [System.IO.Directory]::GetFileSystemEntries($dir) } catch { continue }
        foreach ($entry in $entries) {
            $attr = $null
            try { $attr = [System.IO.File]::GetAttributes($entry) } catch { continue }
            if ($attr -band [System.IO.FileAttributes]::Directory) {
                if (-not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) {
                    $stack.Push($entry)
                }
            } elseif (-not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) {
                # Skip file links too: a harmless-looking name pointing at a
                # .ag-original/.ag-patched sidecar would otherwise bypass the
                # suffix checks below and patch our own backup.
                $entry
            }
        }
    }
}

function Get-CandidateFiles {
    # Mirrors patch_core.py's iter_candidate_files: a root may be a
    # single file (the CLI binary passed directly) or a directory to
    # recurse into; backup/temp files are never yielded. With
    # -IncludeBackups, a .ag-original whose target is gone is yielded as
    # the target path so restore can recreate the original binary.
    param([string]$Root, [switch]$IncludeBackups)
    if ([string]::IsNullOrWhiteSpace($Root)) { return @() }
    if (-not (Test-Path -LiteralPath $Root)) { return @() }
    $item = Get-Item -LiteralPath $Root
    if ($item.PSIsContainer) {
        return Get-FilesUnder -Root $item.FullName | ForEach-Object {
            $name = [System.IO.Path]::GetFileName($_)
            if ($name.EndsWith(".ag-original")) {
                if ($IncludeBackups) {
                    $target = $_.Substring(0, $_.Length - ".ag-original".Length)
                    if (-not (Test-Path -LiteralPath $target)) { $target }
                }
            } elseif (-not ($name.EndsWith(".ag-patch.tmp") -or $name.EndsWith(".ag-restore.tmp") -or $name.EndsWith(".ag-patched"))) {
                $_
            }
        }
    } else {
        if ($IncludeBackups -and $item.Name.EndsWith(".ag-original")) {
            $target = $item.FullName.Substring(0, $item.FullName.Length - ".ag-original".Length)
            return @($target)
        }
        if ($item.Name.EndsWith(".ag-original") -or $item.Name.EndsWith(".ag-patch.tmp") -or
            $item.Name.EndsWith(".ag-restore.tmp") -or $item.Name.EndsWith(".ag-patched")) {
            # An explicit backup/temp/sidecar root is not a patch target.
            return @()
        }
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            # A harmless-looking file symlink must not smuggle one of our
            # internal files in as a patch target.
            return @()
        }
        return @($item.FullName)
    }
}

function Invoke-PatchFile {
    param([string]$Path, [bool]$IsDryRun)

    if (-not (Test-FileLooksLikePE $Path)) { return $false }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $false  # unreadable (permissions, in-use, etc.) - skip quietly
    }

    if (-not (Test-LooksLikePE $bytes)) {
        return $false
    }

    $offsets = New-Object System.Collections.Generic.List[int]
    $pos = 0
    while (($idx = Find-NextByteMatch -Bytes $bytes -Needle $NeedleBytes -Start $pos) -ge 0) {
        $offsets.Add($idx)
        $pos = $idx + $NeedleBytes.Length
    }
    $count = $offsets.Count
    if ($count -eq 0) {
        return $false  # already patched, or nothing to do
    }

    if ($IsDryRun) {
        Write-Log "INFO" "would patch $count occurrence(s): $Path"
        return $true
    }

    $backup = "$Path.ag-original"
    try {
        Write-AtomicBytes -Path $backup -Bytes $bytes
    } catch {
        Write-Log "WARN" "skip: $Path`: cannot write backup: $($_.Exception.Message)"
        return $false
    }

    # Overwrite the loaded bytes in place (the backup above already captured
    # the original). Cloning first would hold two full copies of a binary that
    # can be hundreds of MB; needle and replacement are the same length, so
    # no offset after a match moves.
    foreach ($idx in $offsets) {
        [Array]::Copy($ReplacementBytes, 0, $bytes, $idx, $ReplacementBytes.Length)
    }

    $tmp = Get-SiblingTempPath -Path $Path -Suffix ".ag-patch.tmp"
    try {
        Write-NewFileBytes -Path $tmp -Bytes $bytes
        Move-IntoPlace -Source $tmp -Destination $Path
    } catch {
        Write-Log "WARN" "skip: $Path`: write failed, file may still be running: $($_.Exception.Message)"
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return $false
    }

    Write-Log "INFO" "patched $count occurrence(s): $Path"
    $marker = "$Path.ag-patched"
    try {
        Write-AtomicText -Path $marker -Text (Get-FileSha256 $Path)
    } catch {
        # Never leave an older sidecar behind to poison restore; without one
        # restore falls back to the legacy content check.
        Remove-Item -Force -LiteralPath $marker -ErrorAction SilentlyContinue
    }
    return $true
}

function Invoke-RestoreFile {
    param([string]$Path, [switch]$Force)

    $backup = "$Path.ag-original"
    if (-not (Test-Path -LiteralPath $backup)) {
        return "none"
    }
    $backupItem = $null
    try { $backupItem = Get-Item -LiteralPath $backup -Force -ErrorAction Stop } catch {}
    if ($null -eq $backupItem -or $backupItem.PSIsContainer) {
        return "none"
    }

    # A directory/junction at the target path must never be replaced by a
    # file copy; -Force is about stale backups, not about file types.
    $targetItem = $null
    try { $targetItem = Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch {}
    if ($null -ne $targetItem -and $targetItem.PSIsContainer) {
        Write-Log "WARN" "refusing to restore: $Path`: target is not a regular file"
        return "refused"
    }

    # Never silently overwrite a binary that changed after patching: that
    # is usually a vendor update, and the sibling backup is then stale.
    # A missing target is different: there is nothing to clobber, and
    # recreating it from the backup is exactly what the user asked for.
    $marker = "$Path.ag-patched"
    if (-not $Force -and (Test-Path -LiteralPath $Path)) {
        if (Test-Path -LiteralPath $marker -PathType Leaf) {
            $expected = ""
            try { $expected = [System.IO.File]::ReadAllText($marker).Trim() } catch {}
            $actual = ""
            try { $actual = Get-FileSha256 $Path } catch {}
            if (-not $expected -or $actual -ne $expected) {
                if (Test-SameFileBytes $Path $backup) {
                    # Already restored (repeat restore, or the backup was
                    # copied over the target manually). Succeed rather than
                    # warning about a "changed" file.
                    Remove-Item -Force -LiteralPath $marker -ErrorAction SilentlyContinue
                    Write-Log "INFO" "already restored: $Path"
                    return "restored"
                }
                Write-Log "WARN" "refusing to restore: $Path`: current file changed since it was patched (use -Force to override)"
                return "refused"
            }
        } else {
            # Legacy install without a sidecar. If the current file is
            # byte-identical to the backup it is already restored. If it
            # still contains the original needle it is an unpatched (newer)
            # vendor build, so the backup is stale. If it contains neither
            # marker, it is not clearly our patched build either (the vendor
            # may have renamed the field), so refuse rather than clobber it.
            if (Test-SameFileBytes $Path $backup) {
                Write-Log "INFO" "already restored: $Path"
                return "restored"
            }
            if (-not (Test-FileLooksLikePE $Path)) {
                Write-Log "WARN" "refusing to restore: $Path`: current file is not a recognized binary (use -Force to override)"
                return "refused"
            }
            try {
                $bytes = [System.IO.File]::ReadAllBytes($Path)
            } catch {
                # Previously this fell through with a null array and then
                # replaced the unreadable/unsuitable target anyway.
                Write-Log "WARN" "refusing to restore: $Path`: cannot read current file (use -Force to override)"
                return "refused"
            }
            if (Test-ContainsBytes -Bytes $bytes -Needle $NeedleBytes) {
                Write-Log "WARN" "refusing to restore: $Path`: backup looks stale (current file is unpatched; use -Force to override)"
                return "refused"
            }
            if (-not (Test-ContainsBytes -Bytes $bytes -Needle $ReplacementBytes)) {
                Write-Log "WARN" "refusing to restore: $Path`: current file does not look patched (use -Force to override)"
                return "refused"
            }
        }
    }

    $tmp = Get-SiblingTempPath -Path $Path -Suffix ".ag-restore.tmp"
    try {
        # Stream the copy instead of ReadAllBytes + WriteAllBytes: backups are
        # full binaries and loading one whole into memory is avoidable.
        [System.IO.File]::Copy($backup, $tmp, $false)
        Move-IntoPlace -Source $tmp -Destination $Path
    } catch {
        Write-Log "WARN" "skip restore: $Path`: $($_.Exception.Message)"
        Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
        return "error"
    }

    Write-Log "INFO" "restored original: $Path"
    Remove-Item -Force -LiteralPath $marker -ErrorAction SilentlyContinue
    return "restored"
}

function Get-FileStatus {
    param([string]$Path)

    if (-not (Test-FileLooksLikePE $Path)) { return $null }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $null
    }

    if (Test-ContainsBytes -Bytes $bytes -Needle $NeedleBytes) {
        $state = "UNPATCHED"
    } elseif (Test-ContainsBytes -Bytes $bytes -Needle $ReplacementBytes) {
        $state = "PATCHED"
    } else {
        $state = "UNKNOWN"
    }

    return [PSCustomObject]@{
        Path   = $Path
        State  = $state
        Backup = Test-Path -LiteralPath "$Path.ag-original"
    }
}

if ($null -eq $Roots) {
    # -Roots was never supplied at all -- a real usage mistake.
    Write-Log "ERROR" "usage: ag-patch-core.ps1 [-DryRun] [-Restore] [-Status] -Roots <paths>"
    exit 2
}
if ($Roots.Count -eq 0) {
    # -Roots was explicitly an empty array: a legitimate "nothing found
    # yet" state (e.g. the generated runner calls this routinely, every
    # 30 minutes via the Scheduled Task, before ag is
    # installed) -- not an error, so it's logged at INFO, not ERROR.
    Write-Log "INFO" "ag not found under any of the given roots"
    exit 0
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

if ($Status) {
    $results = @()
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($root in $Roots) {
        foreach ($f in @(Get-CandidateFiles -Root $root)) {
            if ([string]::IsNullOrEmpty($f) -or -not $seen.Add($f)) { continue }
            $s = Get-FileStatus -Path $f
            if ($s) { $results += $s }
        }
    }
    foreach ($s in $results) {
        $backupNote = if ($s.Backup) { "(backup present)" } else { "(no backup)" }
        Write-Log "INFO" ("{0,-9} {1,-17} {2}" -f $s.State, $backupNote, $s.Path)
    }
    # Windows PowerShell 5.1 has no .Count on a single pipeline object;
    # @() keeps the count correct when exactly one result comes back.
    $patchedN = @($results | Where-Object { $_.State -eq "PATCHED" }).Count
    $unpatchedN = @($results | Where-Object { $_.State -eq "UNPATCHED" }).Count
    $unknownN = @($results | Where-Object { $_.State -eq "UNKNOWN" }).Count
    if ($unknownN -gt 0) {
        Write-Log "WARN" "$unknownN recognized binary/binaries had neither marker; the vendor may have renamed the field"
    }
    $elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
    Write-Log "INFO" "status: $patchedN patched, $unpatchedN unpatched, $unknownN unknown ($($results.Count) binaries checked) [${elapsedSec}s]"
    exit 0
}

if ($Restore) {
    $restoreTargets = @()
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($root in $Roots) {
        foreach ($f in @(Get-CandidateFiles -Root $root -IncludeBackups)) {
            if ([string]::IsNullOrEmpty($f) -or -not $seen.Add($f)) { continue }
            $restoreTargets += $f
        }
    }
    # Only stop running processes when there is actually something to revert.
    # A no-op restore must not kill the user's running ag.
    $anyBackup = $false
    foreach ($f in $restoreTargets) {
        if (Test-Path -LiteralPath "$f.ag-original") { $anyBackup = $true; break }
    }
    if ($anyBackup) {
        Stop-AgProcesses -Roots $Roots -NoKill:$NoKill
        Start-Sleep -Milliseconds 500
    }
    $restoredCount = 0
    $refusedCount = 0
    $errorCount = 0
    foreach ($f in $restoreTargets) {
        switch (Invoke-RestoreFile -Path $f -Force:$Force) {
            "restored" { $restoredCount++ }
            "refused"  { $refusedCount++ }
            "error"    { $errorCount++ }
        }
    }
    $elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
    if ($refusedCount -gt 0 -or $errorCount -gt 0) {
        Write-Log "WARN" "restore incomplete: $restoredCount restored, $refusedCount refused, $errorCount failed [${elapsedSec}s]"
        exit 3
    }
    if ($restoredCount -eq 0) {
        Write-Log "INFO" "nothing to restore (no backups found) [${elapsedSec}s]"
    } else {
        Write-Log "INFO" "done: restored $restoredCount file(s) in ${elapsedSec}s"
    }
    exit 0
}

$patchedCount = 0
$foundAnyPath = $false
$filesToPatch = @()
$seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($root in $Roots) {
    $files = @(Get-CandidateFiles -Root $root)
    if ($files.Count -gt 0 -or (Test-Path -LiteralPath $root)) { $foundAnyPath = $true }
    foreach ($f in $files) {
        if ([string]::IsNullOrEmpty($f) -or -not $seen.Add($f)) { continue }
        if ($DryRun) {
            if (Invoke-PatchFile -Path $f -IsDryRun:$true) { $patchedCount++ }
        } elseif (Test-FileNeedsPatch -Path $f) {
            # Collect first; only if this comes back non-empty do we stop
            # processes and do the real (writing) pass.
            $filesToPatch += $f
        }
    }
}

if (-not $DryRun -and $filesToPatch.Count -gt 0) {
    if (-not $NoKill) {
        Stop-AgProcesses -Roots $Roots
        Start-Sleep -Milliseconds 500  # give the OS a moment to release file handles
    }
    foreach ($f in $filesToPatch) {
        if (Invoke-PatchFile -Path $f -IsDryRun:$false) { $patchedCount++ }
    }
}
$elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
$verb = if ($DryRun) { "would patch" } else { "patched" }

if (-not $foundAnyPath) {
    Write-Log "INFO" "ag not found under any of the given roots"
} elseif ($patchedCount -eq 0) {
    Write-Log "INFO" "nothing to patch (already patched, or no matching binaries found) [${elapsedSec}s]"
} else {
    Write-Log "INFO" "done: $verb $patchedCount file(s) in ${elapsedSec}s"
}

exit 0
