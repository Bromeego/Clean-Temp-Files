# Clean Browser Cache and Recycle Bin

This Powershell script was created by [Lemtek](https://github.com/lemtek/Powershell/blob/master/Clear_Browser_Caches) and has been edited with changes and additions by [Bromeego](https://github.com/Bromeego/Clean-Temp-Files) and from other users which have forked earlier versions. Credit and thanks is noted below in the changelog.

Powershell script to delete cache & cookies in Firefox, Chrome, Chromium, Opera, Yandex, Edge & IE browsers. With options to empty the Recycle Bin for all users and Downloads folder for files older than 90 days.

## Usage

Run `Get-Help .\Clear-TempFiles.ps1 -Full` for every parameter.

```powershell
# Dry run: shows what would be deleted and how much space it would free
.\Clear-TempFiles.ps1 -WhatIf

# Interactive: asks about each optional step
.\Clear-TempFiles.ps1

# Unattended (e.g. from an RMM tool running as SYSTEM): only the switches passed are run
.\Clear-TempFiles.ps1 -NoPrompt -EmptyRecycleBin -CleanWindowsUpdate
```

Optional steps: `-DeleteOldDownloads`, `-EmptyRecycleBin`, `-CloseBrowsers`, `-ClearPrintSpooler`, `-CleanCTemp`, `-CleanWindowsUpdate`, `-CleanWindowsOld`, `-DeleteMemoryDump`, `-CleanUpgradeFiles`, `-DeleteEventLogArchives`, `-RunComponentCleanup`. Ages can be changed with `-DownloadsAgeDays` (default 90), `-CTempAgeDays` (default 30), `-TempAgeDays` (default 1, use 0 to clear temp folders completely) and `-EventLogArchiveAgeDays` (default 90). Logs are written to `C:\ProgramData\CleanTempFiles` (change with `-LogFolder`).

At the end of every run (normal or `-WhatIf`) the script shows how much space each section freed, plus a total.

v3.1:

* Temp folders now keep files changed in the last day (`-TempAgeDays`), so running installers and services are not disrupted. Ages are checked file by file inside sub-folders, so a busy folder (such as a remote desktop session's `Temp\1`) is kept while the old files inside it are still removed; folders left empty are removed
* `desktop.ini` files are kept (they set the icon and name of folders such as Downloads)
* Fixed wildcard paths (e.g. Firefox `Profiles\*\cache2`, Dropbox) deleting the matched folders themselves instead of only their contents
* Added SYSTEM and service account temp folders
* Added Microsoft Store app temp and cache folders (`Packages\*\AC\Temp` and `AC\INetCache`)
* Added Edge and Chrome update download folders
* Added Windows servicing logs older than 30 days (`Logs\DISM`, `MoSetup`, `NetSetup`, `SIH`, `waasmedic`, `WindowsUpdate`) and HTTP.sys error logs (`LogFiles\HTTPERR`)
* Added OneDrive client logs older than 30 days
* Added Dell (`C:\Dell\Drivers`) and Lenovo (`C:\SWTOOLS`, System Update and Vantage download repositories) files older than 30 days, alongside the existing HP folders
* Added optional removal of Windows upgrade leftovers (`$WINDOWS.~BT`, `$Windows.~WS`, `ESD`) with Disk Clean-up
* Added optional deletion of archived event logs (`Archive-*.evtx`)
* Added optional DISM component clean-up
* Windows.old now uses the same targeted Disk Clean-up run

v3.0:

* Added `-WhatIf` dry-run support, including an estimate of the space that would be freed
* Added unattended mode (`-NoPrompt` plus a switch per optional step); also detected automatically in non-interactive sessions
* Added a per-section "space freed" report and total
* Parameters are passed through when the script relaunches itself as Administrator; a declined elevation prompt is now reported
* Works in PowerShell 7 (`Get-WmiObject` replaced with `Get-CimInstance`)
* Log is closed before it is opened, moved to `C:\ProgramData\CleanTempFiles` and named with a sortable date (`Cleanup_yyyy-MM-dd_HHmm.log`)
* Windows.old is now removed with `cleanmgr /autoclean` (Remove-Item could not delete most of it)
* Windows Update clean-up now stops BITS as well and clears only `SoftwareDistribution\Download`, keeping update history
* Delivery Optimization cache is cleared with `Delete-DeliveryOptimizationCache`
* Stopped deleting the `WebCache` folder (a live database used by Explorer)
* Chrome, Edge, Brave, Chromium, Opera and Yandex: also clear Code Cache, GPUCache, Service Worker caches and shader caches, for every profile
* Firefox: clear the whole cache2 folder plus startupCache and jumpListCache
* C:\Temp clean-up now deletes only files older than 30 days
* MEMORY.DMP is only deleted when chosen; minidumps are deleted after 30 days
* Recycle Bin is emptied on every fixed drive, not just C:
* User profiles are read from WMI, so profiles on other drives or with renamed folders are included
* Junctions and symbolic links are removed as links, never followed
* Each section carries on if another fails; deletes are listed with `-Verbose`

v2.8.2:

* Added cleaning of Windows Error Reporting and CBS (Component-Based Servicing) folders

v2.8.1:

* Added cleaning of Inetpub logfiles directory
* Added cleaning of user CrashDumps directory

v2.8:

* Added cleaning of Microsoft Teams previous version folder
* Added Dropbox cache cleaning - Found on [bluPhy](https://github.com/bluPhy/Clean-Temp-Files) - Thanks!
* Added SnagIt CrashDump cleaning
* Added Yandex Browser
* Added another Cache folder for Internet Explorer/Edge
* Added clearing of Firefox OfflineCache folder
* Added deleting of files older than 90 days within User\Downloads Folder. The date can be changed on line 28
* Removed unneeded command from Firefox cleaning
* Fixed command for Firefox cleaning
* Split Internet Explorer, User Temp Folders, Opera and Chromium to their own sections
* Split Opera and Chromium sections into their own
* Renamed Internet Explorer section to Internet Explorer & Edge
* Expanded the -EA parameter to read the full name
* Fixed output error on line 37 - Found on [bluPhy](https://github.com/bluPhy/Clean-Temp-Files) - Thanks!
* Updated README.md with proper formatting

v2.7:

* Borrowed Chromium and Opera Cleaning - Credit [Anst-foto](https://github.com/anst-foto/Powershell)
* Redone Recycle Bin cleaning. Will ask for confirmation at the start of the script then will clean All Users Recycle Bin - Credit [Chris Rakowitz](https://community.spiceworks.com/scripts/show_download/3677-empty-recycle-bins)
* Translate SID to User account when running the Recycle Bin Cleaning for nicer output. If SID cannot be translated then just show SID

v2.6:

* Fixes from Github which were not pulled from Master
* Fixed C:\users\\%username% could not be found if the profiledir points to another directory - Credit [Mahagon](https://github.com/Mahagon/Powershell)
* Amend Clear Internet Explorer Output - Credit [Watnabe](https://github.com/Watnabe/Powershell)

v2.5:

* Added Disk Size, Free Space, % Free. Before and After - Code Borrowed from [Technet Article](https://gallery.technet.microsoft.com/scriptcenter/Clean-up-your-C-Drive-bc7bb3ed)
* Write to Text File
* Tabbed in code, cleaner to read
* Updated Alias' to Full Content for easier maintenance

v2.4:

* Resolved *.default issue, issue was with the file path name not with *.default, but issue resolved

v2.3:

* Added Cache2 to Mozilla directories but found that *.default is not working

v2.2:

* Added Cyan colour to verbose output

v2.1:

* Added the location 'C:\Windows\Temp\*' and 'C:\`$recycle.bin\'

v2:

* Changed the retrieval of user list to dir the c:\users folder and export to csv

v1:

* Compiled script
