<#
.SYNOPSIS
    Cleans temporary files, browser caches and old logs to free disk space.

.DESCRIPTION
    Clears browser caches (cookies and sign-ins are kept), user and Windows temp folders,
    old logs, crash dumps and various application caches for every user profile on the machine.

    The more destructive steps (Downloads, Recycle Bin, C:\Temp, Windows Update cache,
    Windows.old, print queue, MEMORY.DMP) are optional. When run interactively you are asked
    about each one. When run with -NoPrompt, or from a non-interactive session such as an
    RMM agent running as SYSTEM, only the steps whose switches are passed are run.

    Run with -WhatIf first to see what would be deleted without deleting anything.

.PARAMETER NoPrompt
    Do not ask any questions. Optional steps run only when their switch is passed.

.PARAMETER DeleteOldDownloads
    Delete files older than -DownloadsAgeDays from every user's Downloads folder.

.PARAMETER EmptyRecycleBin
    Empty the Recycle Bin for all users on all fixed drives.

.PARAMETER CloseBrowsers
    Force-close Edge, Chrome, Firefox and Brave (for all users) before clearing caches.

.PARAMETER ClearPrintSpooler
    Stop the spooler, clear stuck print jobs and start it again.

.PARAMETER CleanCTemp
    Delete files older than -CTempAgeDays from C:\Temp.

.PARAMETER CleanWindowsUpdate
    Clear the Windows Update download cache (SoftwareDistribution\Download). Update history is kept.

.PARAMETER CleanWindowsOld
    Remove C:\Windows.old with Disk Clean-up (cleanmgr /autoclean). Prevents rolling back to the previous Windows version.

.PARAMETER DeleteMemoryDump
    Delete C:\Windows\MEMORY.DMP (the full crash dump from the last blue screen).

.PARAMETER CleanUpgradeFiles
    Remove Windows feature-upgrade leftovers ($WINDOWS.~BT, $Windows.~WS, ESD) with Disk Clean-up.
    Do not use while a feature update is downloading or waiting to install.

.PARAMETER DeleteEventLogArchives
    Delete archived event logs (Archive-*.evtx) older than -EventLogArchiveAgeDays.
    Check your log-retention requirements first. Live event logs are never touched.

.PARAMETER RunComponentCleanup
    Run DISM /StartComponentCleanup to remove superseded Windows components from WinSxS. Can take 10 minutes or more.

.PARAMETER DownloadsAgeDays
    Age in days for -DeleteOldDownloads. Default 90.

.PARAMETER CTempAgeDays
    Age in days for -CleanCTemp. Default 30.

.PARAMETER TempAgeDays
    Only clear items in temp folders that are older than this many days, so installers and
    services that are running are not disrupted. Default 1. Use 0 to clear everything.

.PARAMETER EventLogArchiveAgeDays
    Age in days for -DeleteEventLogArchives. Default 90.

.PARAMETER LogFolder
    Folder for the transcript log. Default C:\ProgramData\CleanTempFiles.

.PARAMETER Elevated
    Internal: set when the script relaunches itself as Administrator.

.EXAMPLE
    .\Clear-TempFiles.ps1 -WhatIf
    Dry run: shows what would be deleted and how much space it would free, without deleting anything.

.EXAMPLE
    .\Clear-TempFiles.ps1
    Interactive run: asks about each optional step.

.EXAMPLE
    .\Clear-TempFiles.ps1 -NoPrompt -EmptyRecycleBin -CleanWindowsUpdate
    Unattended run (for example from Action1): standard clean-up plus the Recycle Bin and Windows Update cache.
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [switch]$NoPrompt,
    [switch]$DeleteOldDownloads,
    [switch]$EmptyRecycleBin,
    [switch]$CloseBrowsers,
    [switch]$ClearPrintSpooler,
    [switch]$CleanCTemp,
    [switch]$CleanWindowsUpdate,
    [switch]$CleanWindowsOld,
    [switch]$DeleteMemoryDump,
    [switch]$CleanUpgradeFiles,
    [switch]$DeleteEventLogArchives,
    [switch]$RunComponentCleanup,

    [ValidateRange(1, 3650)]
    [int]$DownloadsAgeDays = 90,

    [ValidateRange(1, 3650)]
    [int]$CTempAgeDays = 30,

    [ValidateRange(0, 3650)]
    [int]$TempAgeDays = 1,

    [ValidateRange(1, 3650)]
    [int]$EventLogArchiveAgeDays = 90,

    [string]$LogFolder = (Join-Path $env:ProgramData 'CleanTempFiles'),

    [switch]$Elevated
)

#region Helper functions

function Test-IsAdmin {
    $Principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-YesNo {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Question,

        [ValidateSet('Y', 'N')]
        [string]$Default = 'N'
    )

    $Answer = Read-Host "$Question (Y/N) [Default: $Default]"

    if ([string]::IsNullOrWhiteSpace($Answer)) {
        $Answer = $Default
    }

    return ($Answer -match '^[Yy]')
}

function Resolve-Option {
    # $true when the matching switch was passed, $false when unattended, otherwise ask the user.
    param (
        [Parameter(Mandatory = $true)]
        [bool]$Preset,

        [Parameter(Mandatory = $true)]
        [string]$Question
    )

    if ($Preset) {
        return $true
    }

    if ($script:Unattended) {
        return $false
    }

    return (Read-YesNo -Question $Question)
}

function Confirm-Action {
    # Honours -WhatIf / -Confirm for steps that are not plain Remove-Item calls.
    param (
        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string]$Operation
    )

    return $script:ScriptCmdlet.ShouldProcess($Target, $Operation)
}

function Format-Size {
    param (
        [Parameter(Mandatory = $true)]
        [double]$Bytes
    )

    if ($Bytes -ge 1GB) {
        return ('{0:N2} GB' -f ($Bytes / 1GB))
    }
    elseif ($Bytes -ge 1MB) {
        return ('{0:N2} MB' -f ($Bytes / 1MB))
    }
    elseif ($Bytes -ge 1KB) {
        return ('{0:N2} KB' -f ($Bytes / 1KB))
    }
    else {
        return ('{0:N0} Bytes' -f $Bytes)
    }
}

function Get-FolderSizeBytes {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [double]0
    }

    $Size = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
            Measure-Object -Property Length -Sum).Sum

    if ($null -eq $Size) {
        return [double]0
    }

    return [double]$Size
}

function Get-SystemDriveFreeBytes {
    $Disk = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID = '$env:SystemDrive'" -ErrorAction SilentlyContinue
    if ($null -eq $Disk) {
        return [double]0
    }

    return [double]$Disk.FreeSpace
}

function Get-DiskReport {
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction SilentlyContinue |
        Select-Object SystemName,
        @{ Name = 'Drive'; Expression = { $_.DeviceID } },
        @{ Name = 'Size (GB)'; Expression = { '{0:N1}' -f ($_.Size / 1GB) } },
        @{ Name = 'FreeSpace (GB)'; Expression = { '{0:N1}' -f ($_.FreeSpace / 1GB) } },
        @{ Name = 'PercentFree'; Expression = { '{0:P1}' -f ($_.FreeSpace / $_.Size) } } |
            Format-Table -AutoSize |
                Out-String
}

function Get-UserProfilePaths {
    # Real profile paths from WMI, so profiles whose folder name differs from the user name
    # (or that live on another drive) are included. Falls back to the folders under C:\Users.
    $Paths = @()

    try {
        $Paths = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop |
                Where-Object { -not $_.Special -and $_.LocalPath } |
                    Select-Object -ExpandProperty LocalPath)
    }
    catch {
        Write-Warning "Could not read user profiles from WMI, falling back to the Users folder: $($_.Exception.Message)"
    }

    if ($Paths.Count -eq 0) {
        $ExcludedUsers = @('Public', 'Default', 'Default User', 'All Users', 'defaultuser0')

        $Paths = @(Get-ChildItem -LiteralPath "$env:SystemDrive\Users" -Directory -ErrorAction SilentlyContinue |
                Where-Object { $ExcludedUsers -notcontains $_.Name } |
                    Select-Object -ExpandProperty FullName)
    }

    $Paths | Where-Object { Test-Path -LiteralPath $_ } | Sort-Object -Unique
}

function Add-FreedBytes {
    param (
        [double]$Bytes
    )

    if ($Bytes -le 0 -or -not $script:CurrentSection) {
        return
    }

    $script:SectionFreed[$script:CurrentSection] += $Bytes
}

function Invoke-Section {
    # Runs one clean-up step, keeps going if it fails, and records the space it freed.
    param (
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Action
    )

    Write-Host -ForegroundColor Green $Title
    $script:CurrentSection = $Title

    if (-not $script:SectionFreed.Contains($Title)) {
        $script:SectionFreed[$Title] = [double]0
    }

    try {
        & $Action
    }
    catch {
        Write-Warning "$Title failed: $($_.Exception.Message)"
    }
    finally {
        $script:CurrentSection = $null
    }

    Write-Host -ForegroundColor Yellow "Done ($(Format-Size -Bytes $script:SectionFreed[$Title]))`n"
}

function Remove-ItemTracked {
    # Deletes one file or folder and records how much space that freed.
    [CmdletBinding(SupportsShouldProcess)]
    param (
        [Parameter(Mandatory = $true, ValueFromPipeline = $true)]
        [System.IO.FileSystemInfo]$Item
    )

    process {
        $IsDirectory = $Item -is [System.IO.DirectoryInfo]

        # desktop.ini sets a folder's icon and display name (e.g. Downloads, Recycle Bin). Keep it.
        if (-not $IsDirectory -and $Item.Name -eq 'desktop.ini') {
            return
        }
        $IsLink = ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0

        if ($IsDirectory -and $IsLink) {
            # Junction or symbolic link: remove the link only, never the contents of its target.
            if ($PSCmdlet.ShouldProcess($Item.FullName, 'Remove link')) {
                try {
                    $Item.Delete()
                }
                catch {
                    Write-Verbose "Could not remove link $($Item.FullName): $($_.Exception.Message)"
                }
            }
            return
        }

        if ($IsDirectory) {
            $Bytes = Get-FolderSizeBytes -Path $Item.FullName
        }
        else {
            $Bytes = [double]$Item.Length
        }

        if (-not $PSCmdlet.ShouldProcess($Item.FullName, 'Remove')) {
            if ($WhatIfPreference) {
                Add-FreedBytes -Bytes $Bytes
            }
            return
        }

        Remove-Item -LiteralPath $Item.FullName -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false -Verbose:$false

        if (-not (Test-Path -LiteralPath $Item.FullName)) {
            Add-FreedBytes -Bytes $Bytes
        }
        elseif ($IsDirectory) {
            # Partly removed (some files were in use): count what did go.
            Add-FreedBytes -Bytes ($Bytes - (Get-FolderSizeBytes -Path $Item.FullName))
        }
    }
}

function Remove-AgedFolderItems {
    # Removes files last changed before $OlderThan anywhere under $Directory, then removes
    # sub-folders that are left empty. A busy sub-folder (e.g. a remote desktop session's
    # Temp\1) is kept, but old files inside it are still cleaned.
    param (
        [Parameter(Mandatory = $true)]
        [System.IO.DirectoryInfo]$Directory,

        [Parameter(Mandatory = $true)]
        [datetime]$OlderThan
    )

    foreach ($Child in @(Get-ChildItem -LiteralPath $Directory.FullName -Force -ErrorAction SilentlyContinue)) {
        $IsLink = ($Child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0

        if ($Child -is [System.IO.DirectoryInfo] -and -not $IsLink) {
            # Note the folder's date before its contents change it.
            $FolderWasOld = $Child.LastWriteTime -lt $OlderThan

            Remove-AgedFolderItems -Directory $Child -OlderThan $OlderThan

            # Remove the folder only if it was already old and is now empty. Delete() is not
            # recursive, so anything created in the meantime keeps the folder.
            if ($FolderWasOld -and -not $WhatIfPreference -and
                @(Get-ChildItem -LiteralPath $Child.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                try {
                    $Child.Delete()
                }
                catch {
                    Write-Verbose "Could not remove empty folder $($Child.FullName): $($_.Exception.Message)"
                }
            }
        }
        elseif ($Child.LastWriteTime -lt $OlderThan) {
            # Files, and links (which Remove-ItemTracked removes as links only).
            $Child | Remove-ItemTracked
        }
    }
}

function Remove-FolderContents {
    # Empties a folder but keeps the folder itself. $Path may contain wildcards.
    # With -OlderThan, only files last changed before that date are removed (at any depth),
    # plus any sub-folders left empty.
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [datetime]$OlderThan
    )

    if (-not (Test-Path -Path $Path)) {
        return
    }

    # Resolve wildcards first: Get-ChildItem on a wildcard path returns the matching folders
    # themselves, not their contents, which would delete the folders (e.g. a service's Temp folder).
    $Folders = @(Resolve-Path -Path $Path -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath $_.ProviderPath -PathType Container } |
                ForEach-Object { Get-Item -LiteralPath $_.ProviderPath -Force -ErrorAction SilentlyContinue })

    foreach ($Folder in $Folders) {
        if ($PSBoundParameters.ContainsKey('OlderThan')) {
            Remove-AgedFolderItems -Directory $Folder -OlderThan $OlderThan
        }
        else {
            @(Get-ChildItem -LiteralPath $Folder.FullName -Force -ErrorAction SilentlyContinue) | Remove-ItemTracked
        }
    }
}

function Remove-OldFiles {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [datetime]$OlderThan,

        [string[]]$Extensions,

        [string[]]$NameLike,

        [switch]$Recurse
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    $Params = @{
        LiteralPath = $Path
        File        = $true
        Force       = $true
        ErrorAction = 'SilentlyContinue'
    }

    if ($Recurse) {
        $Params.Recurse = $true
    }

    $Files = @(Get-ChildItem @Params | Where-Object { $_.LastWriteTime -lt $OlderThan })

    if ($Extensions) {
        $Files = @($Files | Where-Object { $_.Extension -in $Extensions })
    }

    if ($NameLike) {
        $Files = @($Files | Where-Object {
                $FileName = $_.Name
                @($NameLike | Where-Object { $FileName -like $_ }).Count -gt 0
            })
    }

    $Files | Remove-ItemTracked
}

# Cache folders inside each Chromium-based browser profile (Default, Profile 1, ...).
# Cookies, history, passwords and local storage are deliberately not touched.
$ChromiumProfileCaches = @(
    'Cache',
    'Code Cache',
    'GPUCache',
    'Media Cache',
    'Service Worker\CacheStorage',
    'Service Worker\ScriptCache',
    'JumpListIconsOld'
)

# Cache folders shared by all profiles, directly under "User Data".
$ChromiumSharedCaches = @(
    'ShaderCache',
    'GrShaderCache',
    'GraphiteDawnCache'
)

function Clear-ChromiumCache {
    param (
        [Parameter(Mandatory = $true)]
        [string]$UserDataPath
    )

    if (-not (Test-Path -LiteralPath $UserDataPath)) {
        return
    }

    $ProfileFolders = Get-ChildItem -LiteralPath $UserDataPath -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile*' -or $_.Name -eq 'Guest Profile' }

    foreach ($ProfileFolder in $ProfileFolders) {
        foreach ($CacheFolder in $ChromiumProfileCaches) {
            Remove-FolderContents -Path (Join-Path $ProfileFolder.FullName $CacheFolder)
        }
    }

    foreach ($CacheFolder in $ChromiumSharedCaches) {
        Remove-FolderContents -Path (Join-Path $UserDataPath $CacheFolder)
    }
}

function Invoke-DiskCleanup {
    # Runs Disk Clean-up (cleanmgr /sagerun) for the given handlers only. Used for folders owned by
    # TrustedInstaller (Windows.old, $WINDOWS.~BT ...) that Remove-Item cannot delete.
    # The handler selection is written to the registry for the run and removed afterwards.
    param (
        [Parameter(Mandatory = $true)]
        [string]$Target,

        [Parameter(Mandatory = $true)]
        [string[]]$Handlers,

        [string[]]$EstimatePaths
    )

    $CleanMgr = Join-Path $env:windir 'System32\cleanmgr.exe'

    if (-not (Test-Path -LiteralPath $CleanMgr)) {
        Write-Warning "Disk Clean-up (cleanmgr.exe) is not installed, so $Target cannot be removed. Use Settings > System > Storage > Temporary files instead."
        return
    }

    if (-not (Confirm-Action -Target $Target -Operation "Disk Clean-up ($($Handlers -join ', '))")) {
        if ($WhatIfPreference) {
            foreach ($EstimatePath in $EstimatePaths) {
                Add-FreedBytes -Bytes (Get-FolderSizeBytes -Path $EstimatePath)
            }
        }
        return
    }

    $VolumeCaches = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    $StateFlag = 'StateFlags0042'
    $HandlerKeys = @()

    foreach ($Handler in $Handlers) {
        $Key = Join-Path $VolumeCaches $Handler

        if (Test-Path -LiteralPath $Key) {
            Set-ItemProperty -LiteralPath $Key -Name $StateFlag -Value 2 -Type DWord -WhatIf:$false -Confirm:$false
            $HandlerKeys += $Key
        }
        else {
            Write-Verbose "Disk Clean-up handler '$Handler' does not exist on this version of Windows."
        }
    }

    if ($HandlerKeys.Count -eq 0) {
        Write-Warning "None of the Disk Clean-up handlers for $Target exist on this version of Windows."
        return
    }

    try {
        $FreeBefore = Get-SystemDriveFreeBytes
        Start-Process -FilePath $CleanMgr -ArgumentList '/sagerun:42' -Wait -WindowStyle Hidden
        Add-FreedBytes -Bytes ((Get-SystemDriveFreeBytes) - $FreeBefore)
    }
    finally {
        foreach ($Key in $HandlerKeys) {
            Remove-ItemProperty -LiteralPath $Key -Name $StateFlag -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
        }
    }
}

#endregion

#region Elevation

$script:ScriptCmdlet = $PSCmdlet
$script:Unattended = $NoPrompt.IsPresent -or -not [Environment]::UserInteractive

if (-not (Test-IsAdmin)) {
    if ($Elevated -or $script:Unattended) {
        Write-Warning 'This script must run as Administrator. Elevation was declined or is not possible in this session, so nothing was cleaned.'

        if (-not $script:Unattended) {
            Read-Host 'Press Enter to exit' | Out-Null
        }

        exit 1
    }

    # Relaunch elevated, passing on every parameter (including -WhatIf and -Verbose).
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $PowerShellExe = 'pwsh.exe'
    }
    else {
        $PowerShellExe = 'powershell.exe'
    }

    $ArgumentList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")

    foreach ($Parameter in $PSBoundParameters.GetEnumerator()) {
        if ($Parameter.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($Parameter.Value.IsPresent) {
                $ArgumentList += "-$($Parameter.Key)"
            }
        }
        else {
            $ArgumentList += "-$($Parameter.Key)"
            $ArgumentList += "`"$($Parameter.Value.ToString().TrimEnd('\'))`""
        }
    }

    $ArgumentList += '-Elevated'

    # Start-Process has no -WhatIf in Windows PowerShell 5.1 but honours it in PowerShell 7,
    # so switch the preference off rather than passing -WhatIf:$false. The elevated copy
    # still gets -WhatIf through $ArgumentList.
    $SavedWhatIfPreference = $WhatIfPreference
    $WhatIfPreference = $false

    try {
        Start-Process -FilePath (Join-Path $PSHOME $PowerShellExe) -Verb RunAs -ArgumentList ($ArgumentList -join ' ') -ErrorAction Stop
    }
    catch {
        Write-Warning "Could not start PowerShell as Administrator (the elevation prompt may have been declined): $($_.Exception.Message)"
        exit 1
    }
    finally {
        $WhatIfPreference = $SavedWhatIfPreference
    }

    exit
}

#endregion

#region Main

# Load these up front with -WhatIf switched off: when a module auto-loads under -WhatIf,
# Windows PowerShell prints a "What if: Set Alias" line for each of its aliases.
# (Import-Module has no -WhatIf parameter, so the preference is switched off instead.)
$SavedWhatIfPreference = $WhatIfPreference
$WhatIfPreference = $false
Import-Module -Name CimCmdlets -ErrorAction SilentlyContinue
Import-Module -Name DeliveryOptimization -ErrorAction SilentlyContinue
$WhatIfPreference = $SavedWhatIfPreference

try {
    $host.UI.RawUI.WindowTitle = 'Clean Temp Files'
}
catch {
    # Not every host has a window title (e.g. RMM agents).
}

$script:SectionFreed = [ordered]@{}
$script:CurrentSection = $null

$Now = Get-Date
$LogDate = $Now.ToString('yyyy-MM-dd_HHmm')

# Deletion dates
$DelDownloadsDate = $Now.AddDays(-$DownloadsAgeDays)
$DelCTempDate = $Now.AddDays(-$CTempAgeDays)
$DelInetLogDate = $Now.AddDays(-30)
$DelSystem32LogDate = $Now.AddMonths(-2)
$DelAZLogDate = $Now.AddDays(-7)
$DelOfficeCacheDate = $Now.AddDays(-7)
$DelLFSAgentLogDate = $Now.AddDays(-30)
$DelSotiLogDate = $Now.AddYears(-1)
$DelCBSLogDate = $Now.AddDays(-14)
$DelPantherLogDate = $Now.AddDays(-30)
$DelFailedReqLogDate = $Now.AddDays(-30)
$DelMinidumpDate = $Now.AddDays(-30)
$DelTempDate = $Now.AddDays(-$TempAgeDays)
$DelWindowsLogDate = $Now.AddDays(-30)
$DelHttpErrLogDate = $Now.AddDays(-30)
$DelOneDriveLogDate = $Now.AddDays(-30)
$DelVendorFilesDate = $Now.AddDays(-30)
$DelEventArchiveDate = $Now.AddDays(-$EventLogArchiveAgeDays)

$CTempPath = "$env:SystemDrive\Temp"
$WindowsOldPath = "$env:SystemDrive\Windows.old"
$MemoryDumpPath = Join-Path $env:windir 'MEMORY.DMP'
$WUDownloadPath = Join-Path $env:windir 'SoftwareDistribution\Download'
$DeliveryOptimizationPath = Join-Path $env:windir 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'
$EventLogPath = Join-Path $env:windir 'System32\winevt\Logs'
$UpgradeLeftoverPaths = @(
    "$env:SystemDrive\`$WINDOWS.~BT",
    "$env:SystemDrive\`$Windows.~WS",
    "$env:SystemDrive\ESD"
)

if ($WhatIfPreference) {
    Write-Host -ForegroundColor Magenta "DRY RUN (-WhatIf): nothing will be deleted, stopped or changed.`n"
}

#region Questions

$DoDeleteOldDownloads = Resolve-Option -Preset $DeleteOldDownloads.IsPresent -Question "Delete files older than $DownloadsAgeDays days from every user's Downloads folder? (Goes by last-modified date, so files extracted from old zips can be included)"
$DoEmptyRecycleBin = Resolve-Option -Preset $EmptyRecycleBin.IsPresent -Question 'Empty the Recycle Bin for all users?'
$DoCloseBrowsers = Resolve-Option -Preset $CloseBrowsers.IsPresent -Question 'Force-close Edge/Chrome/Firefox/Brave for all users before clearing browser caches?'
$DoClearPrintSpooler = Resolve-Option -Preset $ClearPrintSpooler.IsPresent -Question 'Clear the print queue? This removes stuck print jobs'

# C:\Temp: only ask when it is larger than 500 MB.
$DoCleanCTemp = $false

if ($CleanCTemp) {
    $DoCleanCTemp = $true
}
elseif (-not $script:Unattended) {
    if (Test-Path -LiteralPath $CTempPath) {
        $CTempSizeBytes = Get-FolderSizeBytes -Path $CTempPath

        if ($CTempSizeBytes -gt 500MB) {
            Write-Host -ForegroundColor Yellow "$CTempPath currently contains approximately $(Format-Size -Bytes $CTempSizeBytes)."
            $DoCleanCTemp = Read-YesNo -Question "Delete files older than $CTempAgeDays days from $CTempPath?"
        }
        else {
            Write-Host -ForegroundColor Cyan "$CTempPath is only approximately $(Format-Size -Bytes $CTempSizeBytes). Skipping it."
        }
    }
    else {
        Write-Host -ForegroundColor Cyan "$CTempPath does not exist. Skipping it."
    }
}

# Windows Update download cache: only ask when it is larger than 1 GB.
$DoCleanWU = $false

if ($CleanWindowsUpdate) {
    $DoCleanWU = $true
}
elseif (-not $script:Unattended -and (Test-Path -LiteralPath $WUDownloadPath)) {
    $WUSizeBytes = Get-FolderSizeBytes -Path $WUDownloadPath

    if ($WUSizeBytes -gt 1GB) {
        Write-Host -ForegroundColor Yellow "The Windows Update download cache is $(Format-Size -Bytes $WUSizeBytes)."
        $DoCleanWU = Read-YesNo -Question 'Clear the Windows Update download cache? (Update history is kept)'
    }
}

# Windows.old
$DoCleanWindowsOld = $false

if (Test-Path -LiteralPath $WindowsOldPath) {
    if ($CleanWindowsOld) {
        $DoCleanWindowsOld = $true
    }
    elseif (-not $script:Unattended) {
        Write-Host -ForegroundColor Yellow "$WindowsOldPath exists and is approximately $(Format-Size -Bytes (Get-FolderSizeBytes -Path $WindowsOldPath))."
        Write-Host -ForegroundColor Yellow 'Deleting it prevents rolling back to the previous Windows version.'
        $DoCleanWindowsOld = Read-YesNo -Question "Delete $($WindowsOldPath)?"
    }
}

# MEMORY.DMP: may still be needed to investigate a blue screen.
$DoDeleteMemoryDump = $false

if (Test-Path -LiteralPath $MemoryDumpPath) {
    if ($DeleteMemoryDump) {
        $DoDeleteMemoryDump = $true
    }
    elseif (-not $script:Unattended) {
        $Dump = Get-Item -LiteralPath $MemoryDumpPath -Force
        Write-Host -ForegroundColor Yellow "$MemoryDumpPath is $(Format-Size -Bytes $Dump.Length), from a crash on $($Dump.LastWriteTime.ToString('dd/MM/yyyy HH:mm'))."
        $DoDeleteMemoryDump = Read-YesNo -Question 'Delete it? (Keep it if the crash still needs investigating)'
    }
}

# Windows feature-upgrade leftovers
$DoCleanUpgradeFiles = $false
$ExistingUpgradePaths = @($UpgradeLeftoverPaths | Where-Object { Test-Path -LiteralPath $_ })

if ($ExistingUpgradePaths.Count -gt 0) {
    if ($CleanUpgradeFiles) {
        $DoCleanUpgradeFiles = $true
    }
    elseif (-not $script:Unattended) {
        foreach ($UpgradePath in $ExistingUpgradePaths) {
            Write-Host -ForegroundColor Yellow "$UpgradePath exists (approximately $(Format-Size -Bytes (Get-FolderSizeBytes -Path $UpgradePath)); some files may not be readable)."
        }
        $DoCleanUpgradeFiles = Read-YesNo -Question 'Remove these Windows upgrade leftovers? (Say N if a Windows feature update is downloading or waiting to install)'
    }
}

# Archived event logs
$DoDeleteEventLogArchives = $false
$OldEventArchives = @(Get-ChildItem -LiteralPath $EventLogPath -Filter 'Archive-*.evtx' -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $DelEventArchiveDate })

if ($OldEventArchives.Count -gt 0) {
    if ($DeleteEventLogArchives) {
        $DoDeleteEventLogArchives = $true
    }
    elseif (-not $script:Unattended) {
        $ArchiveBytes = [double](($OldEventArchives | Measure-Object -Property Length -Sum).Sum)
        Write-Host -ForegroundColor Yellow "There are $($OldEventArchives.Count) archived event logs older than $EventLogArchiveAgeDays days ($(Format-Size -Bytes $ArchiveBytes))."
        $DoDeleteEventLogArchives = Read-YesNo -Question 'Delete them? (Say N if you must keep them for audit or log retention)'
    }
}

# DISM component clean-up
$DoComponentCleanup = Resolve-Option -Preset $RunComponentCleanup.IsPresent -Question 'Run Windows component clean-up (DISM /StartComponentCleanup)? This can take 10 minutes or more'

#endregion

$Before = Get-DiskReport

# Start logging
$CleanupLog = Join-Path $LogFolder "Cleanup_$LogDate.log"
$TranscriptStarted = $false

try {
    if (-not (Test-Path -LiteralPath $LogFolder)) {
        New-Item -Path $LogFolder -ItemType Directory -Force -WhatIf:$false -ErrorAction Stop | Out-Null
    }

    Start-Transcript -Path $CleanupLog -WhatIf:$false -ErrorAction Stop | Out-Null
    $TranscriptStarted = $true
}
catch {
    Write-Warning "Could not start the log at $($CleanupLog): $($_.Exception.Message)"
}

Write-Host -ForegroundColor Green "Options chosen:"
[pscustomobject]@{
    DryRun             = [bool]$WhatIfPreference
    Unattended         = $script:Unattended
    OldDownloads       = $DoDeleteOldDownloads
    RecycleBin         = $DoEmptyRecycleBin
    CloseBrowsers      = $DoCloseBrowsers
    PrintSpooler       = $DoClearPrintSpooler
    CTemp              = $DoCleanCTemp
    WindowsUpdateCache = $DoCleanWU
    WindowsOld         = $DoCleanWindowsOld
    MemoryDump         = $DoDeleteMemoryDump
    UpgradeLeftovers   = $DoCleanUpgradeFiles
    EventLogArchives   = $DoDeleteEventLogArchives
    ComponentCleanup   = $DoComponentCleanup
    TempAgeDays        = $TempAgeDays
} | Format-List | Out-String | Write-Host

Write-Host -ForegroundColor Green "Getting the list of user profiles`n"
$UserProfiles = @(Get-UserProfilePaths)
Write-Host "Found $($UserProfiles.Count) user profile(s).`n"

Write-Host -ForegroundColor Green "Beginning clean-up...`n"

if ($DoCloseBrowsers) {
    Invoke-Section -Title 'Closing Edge, Chrome, Firefox and Brave' -Action {
        Stop-Process -Name 'msedge', 'chrome', 'firefox', 'brave' -Force -ErrorAction SilentlyContinue
    }
}

Invoke-Section -Title 'Firefox cache' -Action {
    foreach ($UserPath in $UserProfiles) {
        $FirefoxProfiles = Join-Path $UserPath 'AppData\Local\Mozilla\Firefox\Profiles'

        if (-not (Test-Path -LiteralPath $FirefoxProfiles)) {
            continue
        }

        # Cache only. Cookies and site data live in the Roaming profile and are not touched.
        foreach ($CacheFolder in 'cache2', 'cache', 'thumbnails', 'OfflineCache', 'startupCache', 'jumpListCache') {
            Remove-FolderContents -Path "$FirefoxProfiles\*\$CacheFolder"
        }
    }
}

Invoke-Section -Title 'Google Chrome cache' -Action {
    foreach ($UserPath in $UserProfiles) {
        Clear-ChromiumCache -UserDataPath (Join-Path $UserPath 'AppData\Local\Google\Chrome\User Data')
    }
}

Invoke-Section -Title 'Microsoft Edge cache' -Action {
    foreach ($UserPath in $UserProfiles) {
        Clear-ChromiumCache -UserDataPath (Join-Path $UserPath 'AppData\Local\Microsoft\Edge\User Data')
    }
}

Invoke-Section -Title 'Other browser caches (Brave, Chromium, Opera, Yandex)' -Action {
    foreach ($UserPath in $UserProfiles) {
        Clear-ChromiumCache -UserDataPath (Join-Path $UserPath 'AppData\Local\BraveSoftware\Brave-Browser\User Data')
        Clear-ChromiumCache -UserDataPath (Join-Path $UserPath 'AppData\Local\Chromium\User Data')
        Clear-ChromiumCache -UserDataPath (Join-Path $UserPath 'AppData\Local\Yandex\YandexBrowser\User Data')
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Yandex\YandexBrowser\Temp')

        # Opera keeps a single profile folder rather than "User Data\Default".
        foreach ($OperaFolder in 'Opera Stable', 'Opera GX Stable') {
            $OperaPath = Join-Path $UserPath "AppData\Local\Opera Software\$OperaFolder"

            if (Test-Path -LiteralPath $OperaPath) {
                foreach ($CacheFolder in $ChromiumProfileCaches) {
                    Remove-FolderContents -Path (Join-Path $OperaPath $CacheFolder)
                }
            }
        }
    }
}

Invoke-Section -Title 'Internet Explorer and legacy Edge cache' -Action {
    foreach ($UserPath in $UserProfiles) {
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Microsoft\Windows\Temporary Internet Files')
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Microsoft\Windows\INetCache')

        # WebCache is deliberately skipped: WebCacheV01.dat is a live database used by
        # Explorer, and deleting it while in use can corrupt it.
    }
}

Invoke-Section -Title 'User temp folders and crash dumps' -Action {
    foreach ($UserPath in $UserProfiles) {
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Temp') -OlderThan $DelTempDate
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Microsoft\Windows\WER')
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\Microsoft\Windows\AppCache')
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\CrashDumps')
    }
}

Invoke-Section -Title 'System and service account temp folders' -Action {
    # SYSTEM and service accounts are not in the user profile list, but installers and
    # management agents that run as SYSTEM leave files here.
    Remove-FolderContents -Path (Join-Path $env:windir 'System32\config\systemprofile\AppData\Local\Temp') -OlderThan $DelTempDate
    Remove-FolderContents -Path (Join-Path $env:windir 'SysWOW64\config\systemprofile\AppData\Local\Temp') -OlderThan $DelTempDate
    Remove-FolderContents -Path (Join-Path $env:windir 'ServiceProfiles\*\AppData\Local\Temp') -OlderThan $DelTempDate
}

Invoke-Section -Title 'Microsoft Store app temp and cache folders' -Action {
    foreach ($UserPath in $UserProfiles) {
        $PackagesPath = Join-Path $UserPath 'AppData\Local\Packages'

        if (Test-Path -LiteralPath $PackagesPath) {
            Remove-FolderContents -Path "$PackagesPath\*\AC\Temp" -OlderThan $DelTempDate
            Remove-FolderContents -Path "$PackagesPath\*\AC\INetCache" -OlderThan $DelTempDate
        }
    }
}

Invoke-Section -Title 'Browser update downloads (Edge, Chrome)' -Action {
    foreach ($ProgramFilesPath in ${env:ProgramFiles(x86)}, $env:ProgramFiles) {
        if (-not $ProgramFilesPath) {
            continue
        }

        Remove-FolderContents -Path (Join-Path $ProgramFilesPath 'Microsoft\EdgeUpdate\Download') -OlderThan $DelTempDate
        Remove-FolderContents -Path (Join-Path $ProgramFilesPath 'Google\Update\Download') -OlderThan $DelTempDate
    }
}

if ($DoCleanCTemp) {
    Invoke-Section -Title "$CTempPath (files older than $CTempAgeDays days)" -Action {
        Remove-OldFiles -Path $CTempPath -OlderThan $DelCTempDate -Recurse
    }
}

Invoke-Section -Title 'Windows temp folder and old Windows logs' -Action {
    Remove-FolderContents -Path (Join-Path $env:windir 'Temp') -OlderThan $DelTempDate
    Remove-FolderContents -Path (Join-Path $env:ProgramData 'Microsoft\Windows\WER')

    # CBS logs can be in use, so only delete older files.
    Remove-OldFiles -Path (Join-Path $env:windir 'Logs\CBS') -OlderThan $DelCBSLogDate -Recurse

    # Other Windows servicing and setup logs older than 30 days.
    foreach ($LogFolderName in 'DISM', 'MoSetup', 'NetSetup', 'SIH', 'waasmedic', 'WindowsUpdate') {
        Remove-OldFiles -Path (Join-Path $env:windir "Logs\$LogFolderName") -OlderThan $DelWindowsLogDate -Recurse
    }

    # Only log files sitting in the root of the LogFiles folder.
    Remove-OldFiles -Path (Join-Path $env:windir 'System32\LogFiles') -OlderThan $DelSystem32LogDate -Extensions '.log'

    # HTTP.sys error logs (IIS and other HTTP services).
    Remove-OldFiles -Path (Join-Path $env:windir 'System32\LogFiles\HTTPERR') -OlderThan $DelHttpErrLogDate -Extensions '.log'
}

Invoke-Section -Title 'Delivery Optimization cache' -Action {
    if (Get-Command -Name 'Delete-DeliveryOptimizationCache' -ErrorAction SilentlyContinue) {
        if (Confirm-Action -Target 'Delivery Optimization cache' -Operation 'Delete-DeliveryOptimizationCache') {
            $FreeBefore = Get-SystemDriveFreeBytes

            try {
                Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
            }
            catch {
                Write-Warning "Delete-DeliveryOptimizationCache failed, clearing the folder instead: $($_.Exception.Message)"
                Remove-FolderContents -Path $DeliveryOptimizationPath
            }

            Add-FreedBytes -Bytes ((Get-SystemDriveFreeBytes) - $FreeBefore)
        }
        elseif ($WhatIfPreference) {
            Add-FreedBytes -Bytes (Get-FolderSizeBytes -Path $DeliveryOptimizationPath)
        }
    }
    else {
        Remove-FolderContents -Path $DeliveryOptimizationPath
    }
}

Invoke-Section -Title 'Windows memory dumps' -Action {
    if ($DoDeleteMemoryDump -and (Test-Path -LiteralPath $MemoryDumpPath)) {
        Get-Item -LiteralPath $MemoryDumpPath -Force | Remove-ItemTracked
    }

    Remove-OldFiles -Path (Join-Path $env:windir 'Minidump') -OlderThan $DelMinidumpDate
}

Invoke-Section -Title 'Old Windows setup logs (Panther, inf)' -Action {
    foreach ($Path in (Join-Path $env:windir 'Panther'), (Join-Path $env:windir 'inf')) {
        Remove-OldFiles -Path $Path -OlderThan $DelPantherLogDate -Extensions '.log', '.etl'
    }
}

if ((Test-Path -LiteralPath "$env:SystemDrive\inetpub\logs\LogFiles") -or (Test-Path -LiteralPath "$env:SystemDrive\inetpub\logs\FailedReqLogFiles")) {
    Invoke-Section -Title 'IIS logs (older than 30 days)' -Action {
        Remove-OldFiles -Path "$env:SystemDrive\inetpub\logs\LogFiles" -OlderThan $DelInetLogDate -Recurse
        Remove-OldFiles -Path "$env:SystemDrive\inetpub\logs\FailedReqLogFiles" -OlderThan $DelFailedReqLogDate -Recurse
    }
}

Invoke-Section -Title 'Classic Teams previous versions' -Action {
    foreach ($UserPath in $UserProfiles) {
        # Classic Teams only. New Teams (Packages\MSTeams_8wekyb3d8bbwe) is deliberately
        # not touched: clearing it signs the user out.
        $TeamsPath = Join-Path $UserPath 'AppData\Local\Microsoft\Teams'

        if (Test-Path -LiteralPath $TeamsPath) {
            Remove-FolderContents -Path (Join-Path $TeamsPath 'previous')
            Remove-FolderContents -Path (Join-Path $TeamsPath 'stage')
        }
    }
}

Invoke-Section -Title 'Application caches and logs (Snagit, Dropbox, Office, OneDrive)' -Action {
    foreach ($UserPath in $UserProfiles) {
        Remove-FolderContents -Path (Join-Path $UserPath 'AppData\Local\TechSmith\SnagIt\CrashDumps')
        Remove-FolderContents -Path (Join-Path $UserPath 'Dropbox*\.dropbox.cache')
        Remove-OldFiles -Path (Join-Path $UserPath 'AppData\Local\Microsoft\Office\16.0\GrooveFileCache') -OlderThan $DelOfficeCacheDate -Recurse

        # OneDrive client logs only. Synced files are never touched.
        Remove-OldFiles -Path (Join-Path $UserPath 'AppData\Local\Microsoft\OneDrive\logs') -OlderThan $DelOneDriveLogDate -Recurse
        Remove-OldFiles -Path (Join-Path $UserPath 'AppData\Local\Microsoft\OneDrive\setup\logs') -OlderThan $DelOneDriveLogDate -Recurse
    }
}

Invoke-Section -Title 'PC manufacturer driver and update files (HP, Dell, Lenovo)' -Action {
    # HP: Support Assistant / driver extraction folder
    if (Test-Path -LiteralPath "$env:SystemDrive\swsetup") {
        Get-Item -LiteralPath "$env:SystemDrive\swsetup" -Force | Remove-ItemTracked
    }

    # HP: Support Framework SoftPaq cache (keep the folder, remove its contents)
    Remove-FolderContents -Path (Join-Path $env:ProgramData 'HP\HP Support Framework\Softpaq')

    # Dell: driver packages extract to C:\Dell\Drivers by default
    Remove-OldFiles -Path "$env:SystemDrive\Dell\Drivers" -OlderThan $DelVendorFilesDate -Recurse

    # Lenovo: driver extraction folder
    Remove-OldFiles -Path "$env:SystemDrive\SWTOOLS" -OlderThan $DelVendorFilesDate -Recurse

    # Lenovo: packages downloaded by System Update and by Lenovo (Commercial) Vantage.
    # Only the Repository folders: update history and settings are kept.
    Remove-OldFiles -Path (Join-Path $env:ProgramData 'Lenovo\SystemUpdate\session\Repository') -OlderThan $DelVendorFilesDate -Recurse
    Remove-OldFiles -Path (Join-Path $env:ProgramData 'Lenovo\Vantage\AddinData\LenovoSystemUpdateAddin\session\Repository') -OlderThan $DelVendorFilesDate -Recurse
}

if ($DoDeleteOldDownloads) {
    Invoke-Section -Title "Downloads folders (files older than $DownloadsAgeDays days)" -Action {
        foreach ($UserPath in $UserProfiles) {
            Remove-OldFiles -Path (Join-Path $UserPath 'Downloads') -OlderThan $DelDownloadsDate -Recurse
        }
    }
}

Invoke-Section -Title 'Third-party logs (Azure, Lepide LFSAgent, SOTI, Cylance)' -Action {
    Remove-OldFiles -Path "$env:SystemDrive\WindowsAzure\Logs" -OlderThan $DelAZLogDate -Recurse

    # Lepide LFSAgent https://www.lepide.com/
    Remove-OldFiles -Path (Join-Path $env:windir 'LFSAgent\Logs') -OlderThan $DelLFSAgentLogDate -Recurse

    Remove-OldFiles -Path "${env:ProgramFiles(x86)}\SOTI\MobiControl" -OlderThan $DelSotiLogDate -NameLike '*Device*.log', '*Server*.log'

    # The current Cylance log is in use and is skipped automatically.
    Remove-OldFiles -Path "$env:ProgramFiles\Cylance\Desktop" -OlderThan $Now -NameLike 'cylog-*.log'
}

if ($DoClearPrintSpooler) {
    Invoke-Section -Title 'Print queue' -Action {
        try {
            Stop-Service -Name Spooler -Force -ErrorAction Stop
            Remove-FolderContents -Path (Join-Path $env:windir 'System32\spool\PRINTERS')
        }
        catch {
            Write-Warning "Could not clear the print queue: $($_.Exception.Message)"
        }
        finally {
            try {
                Start-Service -Name Spooler -ErrorAction Stop
            }
            catch {
                Write-Warning "Could not start the print spooler: $($_.Exception.Message)"
            }
        }
    }
}

if ($DoCleanWindowsOld) {
    Invoke-Section -Title "$WindowsOldPath (previous Windows installation)" -Action {
        # Windows.old is owned by TrustedInstaller, so Remove-Item cannot delete most of it.
        Invoke-DiskCleanup -Target $WindowsOldPath -Handlers 'Previous Installations' -EstimatePaths $WindowsOldPath

        if (-not $WhatIfPreference -and (Test-Path -LiteralPath $WindowsOldPath)) {
            Write-Warning "$WindowsOldPath is still there. Remove it from Settings > System > Storage > Temporary files > Previous Windows installation(s)."
        }
    }
}

if ($DoCleanUpgradeFiles) {
    Invoke-Section -Title 'Windows upgrade leftovers ($WINDOWS.~BT, $Windows.~WS, ESD)' -Action {
        Invoke-DiskCleanup -Target 'Windows upgrade leftovers' -EstimatePaths $ExistingUpgradePaths -Handlers @(
            'Temporary Setup Files',
            'Windows Upgrade Log Files',
            'Windows ESD installation files',
            'Upgrade Discarded Files',
            'Setup Log Files'
        )
    }
}

if ($DoDeleteEventLogArchives) {
    Invoke-Section -Title "Archived event logs (older than $EventLogArchiveAgeDays days)" -Action {
        # Archive-*.evtx files only. Live event logs are never touched.
        Remove-OldFiles -Path $EventLogPath -OlderThan $DelEventArchiveDate -NameLike 'Archive-*.evtx'
    }
}

if ($DoCleanWU) {
    Invoke-Section -Title 'Windows Update download cache' -Action {
        # BITS also holds files in the download cache, so stop both services.
        $UpdateServices = @('wuauserv', 'bits')

        foreach ($ServiceName in $UpdateServices) {
            try {
                Stop-Service -Name $ServiceName -Force -ErrorAction Stop
            }
            catch {
                Write-Warning "Could not stop $($ServiceName): $($_.Exception.Message)"
            }
        }

        # Only the Download folder: DataStore (update history) is kept.
        Remove-FolderContents -Path $WUDownloadPath

        foreach ($ServiceName in $UpdateServices) {
            try {
                Start-Service -Name $ServiceName -ErrorAction Stop
            }
            catch {
                Write-Warning "Could not start $($ServiceName): $($_.Exception.Message)"
            }
        }

        Write-Host -ForegroundColor Yellow 'Please rerun Windows Update to download the latest updates again.'
    }
}

if ($DoComponentCleanup) {
    Invoke-Section -Title 'Windows component clean-up (DISM)' -Action {
        if (Confirm-Action -Target 'Windows component store (WinSxS)' -Operation 'DISM /StartComponentCleanup') {
            Write-Host -ForegroundColor Yellow 'This can take 10 minutes or more. Please wait...'
            $FreeBefore = Get-SystemDriveFreeBytes
            $Dism = Start-Process -FilePath (Join-Path $env:windir 'System32\Dism.exe') -ArgumentList '/Online /Cleanup-Image /StartComponentCleanup' -Wait -NoNewWindow -PassThru
            Add-FreedBytes -Bytes ((Get-SystemDriveFreeBytes) - $FreeBefore)

            if ($Dism.ExitCode -ne 0) {
                Write-Warning "DISM finished with exit code $($Dism.ExitCode)."
            }
        }
    }
}

if ($DoEmptyRecycleBin) {
    Invoke-Section -Title 'Recycle Bin (all users, all fixed drives)' -Action {
        $FixedDrives = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction SilentlyContinue

        foreach ($Drive in $FixedDrives) {
            $RecycleBin = $Drive.DeviceID + '\$Recycle.Bin'

            if (-not (Test-Path -LiteralPath $RecycleBin)) {
                continue
            }

            foreach ($Folder in Get-ChildItem -LiteralPath $RecycleBin -Directory -Force -ErrorAction SilentlyContinue) {
                # Translate the SID folder name to a user account for nicer output.
                try {
                    $Owner = ([System.Security.Principal.SecurityIdentifier]$Folder.Name).Translate([System.Security.Principal.NTAccount]).Value
                }
                catch {
                    $Owner = $Folder.Name
                }

                Write-Host -ForegroundColor Yellow "Emptying the Recycle Bin for $Owner on $($Drive.DeviceID)"
                @(Get-ChildItem -LiteralPath $Folder.FullName -Force -ErrorAction SilentlyContinue) | Remove-ItemTracked
            }
        }
    }
}

Write-Host -ForegroundColor Green "All tasks done!`n"

#region Report

$After = Get-DiskReport

Write-Host -ForegroundColor Green "Before: $Before"
Write-Host -ForegroundColor Green "After: $After"

if ($WhatIfPreference) {
    Write-Host -ForegroundColor Cyan 'Space that would be freed, by section (estimated):'
}
else {
    Write-Host -ForegroundColor Cyan 'Space freed, by section (estimated):'
}

$SectionReport = $script:SectionFreed.GetEnumerator() |
    Where-Object { $_.Value -gt 0 } |
        Sort-Object -Property Value -Descending |
            ForEach-Object { [pscustomobject]@{ Section = $_.Key; Freed = Format-Size -Bytes $_.Value } }

if ($SectionReport) {
    $SectionReport | Format-Table -AutoSize | Out-String | Write-Host
}
else {
    Write-Host "Nothing to remove.`n"
}

$TotalFreed = ($script:SectionFreed.Values | Measure-Object -Sum).Sum
Write-Host -ForegroundColor Cyan "Total: $(Format-Size -Bytes ([double]$TotalFreed))`n"

# WinSxS and Installer: report only, never delete from these by hand.
$WinSxSPath = Join-Path $env:windir 'WinSxS'
$InstallerPath = Join-Path $env:windir 'Installer'

Write-Host -ForegroundColor Cyan 'Additional folder size report (this can take a minute):'
Write-Host -ForegroundColor Cyan "$WinSxSPath size: $(Format-Size -Bytes (Get-FolderSizeBytes -Path $WinSxSPath)) (overstated: many files are hard links)"
Write-Host -ForegroundColor Cyan "$InstallerPath size: $(Format-Size -Bytes (Get-FolderSizeBytes -Path $InstallerPath))"

Write-Host -ForegroundColor Yellow "`nDo NOT manually delete files from WinSxS or Installer."

if (-not $DoComponentCleanup) {
    Write-Host -ForegroundColor Yellow 'If WinSxS is large, rerun this script with -RunComponentCleanup, or run the following from an elevated prompt:'
    Write-Host -ForegroundColor Yellow 'Dism.exe /Online /Cleanup-Image /StartComponentCleanup'
    Write-Host -ForegroundColor Yellow "This can take some time, especially on older machines or servers.`n"
}

# Repeat the Windows Update reminder, as it gets lost in the scrolling output.
if ($DoCleanWU) {
    Write-Host -ForegroundColor Yellow "Please rerun Windows Update to download the latest updates again.`n"
}

#endregion

if ($TranscriptStarted) {
    Stop-Transcript | Out-Null
    Write-Host "Log saved to $CleanupLog"
}

if (-not $script:Unattended) {
    if ($TranscriptStarted) {
        Invoke-Item -LiteralPath $CleanupLog -WhatIf:$false
    }

    Read-Host 'Press Enter to close' | Out-Null
}

exit 0

#endregion
