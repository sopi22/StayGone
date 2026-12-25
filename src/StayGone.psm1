# StayGone - keeps removed Windows bloatware gone.
# Copyright (c) 2026 Jhoana Sophia C. Munar. MIT License.
#
# Design: the decision logic (which apps to remove, which are protected)
# is pure functions that take plain data, so it can be unit-tested on any
# machine. The thin "system" functions at the bottom are the only places
# that touch Appx, the Task Scheduler or the notification system.

Set-StrictMode -Version 2.0

$script:AppName    = 'StayGone'
$script:AppVersion = '0.2.1'
$script:Author     = 'Jhoana Sophia C. Munar'
$script:RepoUrl    = 'https://github.com/sopi22/StayGone'
$script:TaskName   = 'StayGone Watcher'

# Packages StayGone refuses to remove even if they are on the blocklist:
# removing them breaks the Store, app installs, security or core Windows UI.
$script:ProtectedPatterns = @(
    'Microsoft.WindowsStore'
    'Microsoft.StorePurchaseApp'
    'Microsoft.DesktopAppInstaller'
    'Microsoft.SecHealthUI'
    'Microsoft.Windows.SecHealthUI'
    'Microsoft.VCLibs*'
    'Microsoft.NET.Native*'
    'Microsoft.UI.Xaml*'
    'Microsoft.WindowsAppRuntime*'
    'Microsoft.Windows.Photos'
    'Microsoft.WindowsCalculator'
    'Microsoft.WindowsNotepad'
    'Microsoft.WindowsTerminal'
    'Microsoft.Windows.ShellExperienceHost'
    'Microsoft.Windows.StartMenuExperienceHost'
    'MicrosoftWindows.Client.*'
    'Microsoft.AAD.BrokerPlugin'
    'Microsoft.AccountsControl'
    'windows.immersivecontrolpanel'
)

# ---------------------------------------------------------------- paths

function Get-StayGoneDataDir {
    if ($env:STAYGONE_DATA_DIR) { return $env:STAYGONE_DATA_DIR }
    return (Join-Path $env:ProgramData 'StayGone')
}

function Get-StayGonePaths {
    $dir = Get-StayGoneDataDir
    [pscustomobject]@{
        DataDir   = $dir
        Blocklist = Join-Path $dir 'blocklist.txt'
        Log       = Join-Path $dir 'staygone.log'
        State     = Join-Path $dir 'removed.json'
        AppDir    = Join-Path $dir 'app'
    }
}

# ---------------------------------------------------------- pure logic

function ConvertFrom-BlocklistEntries {
    <# Parses blocklist lines into entries. Blank lines and '#' comments are
       ignored; '*' wildcards are allowed. A leading '?' marks an app as
       "ask first": StayGone lets you choose before removing it. #>
    param([string[]]$Lines)
    $entries = @()
    foreach ($line in $Lines) {
        $clean = ($line -replace '#.*$', '').Trim()
        if (-not $clean) { continue }
        $ask = $clean.StartsWith('?')
        $pattern = $clean.TrimStart('?').Trim()
        if ($pattern) { $entries += [pscustomobject]@{ Pattern = $pattern; Ask = $ask } }
    }
    return $entries
}

function ConvertFrom-BlocklistText {
    <# All blocklist patterns (both "always remove" and "ask first"). #>
    param([string[]]$Lines)
    return @(ConvertFrom-BlocklistEntries -Lines $Lines | ForEach-Object { $_.Pattern })
}

function Test-StayGoneProtected {
    param([Parameter(Mandatory)][string]$Name)
    foreach ($p in $script:ProtectedPatterns) {
        if ($Name -like $p) { return $true }
    }
    return $false
}

function Test-StayGoneMatch {
    param([Parameter(Mandatory)][string]$Name, [string[]]$Patterns)
    foreach ($p in $Patterns) {
        if ($Name -like $p) { return $true }
    }
    return $false
}

function Get-StayGonePlan {
    <# Decides what to do with each blocklisted app.
       -Installed:   objects with Name, PackageFamilyName, Version (installed for some user)
       -Provisioned: objects with DisplayName, PackageName (the hidden copy Windows
                     uses to reinstall the app for every user, e.g. after updates)
       -AskPatterns: subset of patterns marked "ask first" with '?'.
       Returns one row per matched app with Action = Remove | Ask | Protected. #>
    param(
        [string[]]$Patterns,
        [string[]]$AskPatterns = @(),
        [object[]]$Installed = @(),
        [object[]]$Provisioned = @()
    )
    $rows = @{}
    foreach ($pkg in $Installed) {
        if (-not (Test-StayGoneMatch -Name $pkg.Name -Patterns $Patterns)) { continue }
        if (-not $rows.ContainsKey($pkg.Name)) {
            $rows[$pkg.Name] = [pscustomobject]@{
                Name = $pkg.Name; PackageFamilyName = $pkg.PackageFamilyName
                Version = $pkg.Version; Installed = $true; Provisioned = $false; Action = ''
            }
        }
    }
    foreach ($prov in $Provisioned) {
        if (-not (Test-StayGoneMatch -Name $prov.DisplayName -Patterns $Patterns)) { continue }
        if ($rows.ContainsKey($prov.DisplayName)) {
            $rows[$prov.DisplayName].Provisioned = $true
        } else {
            $rows[$prov.DisplayName] = [pscustomobject]@{
                Name = $prov.DisplayName; PackageFamilyName = ''
                Version = $prov.Version; Installed = $false; Provisioned = $true; Action = ''
            }
        }
    }
    foreach ($row in $rows.Values) {
        if (Test-StayGoneProtected -Name $row.Name) { $row.Action = 'Protected' }
        elseif ($AskPatterns -and (Test-StayGoneMatch -Name $row.Name -Patterns $AskPatterns)) { $row.Action = 'Ask' }
        else { $row.Action = 'Remove' }
    }
    return @($rows.Values | Sort-Object Name)
}

function Format-StayGonePendingNotification {
    <# Text for "ask first" apps that came back while no choice could be made. #>
    param([string[]]$Pending)
    if (-not $Pending -or $Pending.Count -eq 0) { return $null }
    $names = ($Pending | ForEach-Object { $_ -replace '^Microsoft\.', '' }) -join ', '
    [pscustomobject]@{
        Title = "StayGone: $($Pending.Count) app(s) came back and need your choice"
        Text  = "$names. Run 'StayGone.ps1 review' as administrator to choose what to remove."
    }
}

function Format-StayGoneNotification {
    <# Builds the notification text for apps removed in one run. #>
    param([string[]]$Removed, [string]$Trigger)
    if (-not $Removed -or $Removed.Count -eq 0) { return $null }
    $names = ($Removed | ForEach-Object { $_ -replace '^Microsoft\.', '' }) -join ', '
    $when = switch ($Trigger) {
        'update' { 'after a Windows update' }
        'logon'  { 'at sign-in' }
        default  { 'just now' }
    }
    $noun = 'app'
    if ($Removed.Count -gt 1) { $noun = 'apps' }
    return [pscustomobject]@{
        Title = "StayGone removed $($Removed.Count) $noun $when"
        Text  = "$names came back and $(if ($Removed.Count -gt 1) {'were'} else {'was'}) removed again."
    }
}

function Set-BlocklistEntryRestored {
    <# Comments out an app's line in the blocklist text so the watcher
       stops removing it. Returns the new lines and whether anything changed. #>
    param([string[]]$Lines, [string]$Name, [string]$Date)
    $changed = $false
    $out = foreach ($line in $Lines) {
        $clean = ($line -replace '#.*$', '').Trim()
        if ($clean -and ($clean.TrimStart('?').Trim() -ieq $Name)) {
            $changed = $true
            "# $($clean.TrimStart('?').Trim())    # restored $Date"
        } else { $line }
    }
    [pscustomobject]@{ Lines = @($out); Changed = $changed }
}

function Select-LiveProvisioned {
    <# Splits provisioned entries into live ones and stale leftovers.
       A stale entry points at an install folder that no longer exists:
       Windows can't reinstall anything from it, and removing it fails with
       "path not found", so StayGone ignores it. -PathExists is injectable
       so tests don't touch the disk. #>
    param([object[]]$Provisioned = @(), [scriptblock]$PathExists = { param($p) Test-Path -LiteralPath $p })
    $live = @(); $stale = @()
    foreach ($prov in $Provisioned) {
        $location = "$($prov.InstallLocation)"
        $folder = $location -replace '\\AppxMetadata\\[^\\]+$', '' -replace '\\[^\\]+\.xml$', ''
        if ($location -and -not (& $PathExists $folder)) { $stale += $prov } else { $live += $prov }
    }
    [pscustomobject]@{ Live = $live; Stale = $stale }
}

function Set-BlocklistEntryMode {
    <# Switches blocklist entries between "always remove" and "ask first"
       ('?' prefix). -Name 'all' switches every active entry. Returns the new
       lines and how many entries changed. #>
    param([string[]]$Lines, [string]$Name, [switch]$Ask)
    $count = 0
    $out = foreach ($line in $Lines) {
        $comment = ''
        if ($line -match '(\s*#.*)$') { $comment = $Matches[1] }
        $clean = ($line -replace '#.*$', '').Trim()
        $pattern = $clean.TrimStart('?').Trim()
        if ($pattern -and ($Name -ieq 'all' -or $pattern -ieq $Name)) {
            $wasAsk = $clean.StartsWith('?')
            if ($Ask -and -not $wasAsk) { $count++; "?$pattern$comment" }
            elseif (-not $Ask -and $wasAsk) { $count++; "$pattern$comment" }
            else { $line }
        } else { $line }
    }
    [pscustomobject]@{ Lines = @($out); Changed = $count }
}

function ConvertFrom-StayGoneRecordJson {
    <# Reads the removal record (removed.json) into a flat list of records.
       Also recovers files written by v0.1.0, where a Windows PowerShell 5.1
       quirk nested the list inside {"value": [...], "Count": n} wrappers and
       turned older entries into "@{Name=...; ...}" strings. #>
    param([string]$Json)
    if (-not $Json -or -not $Json.Trim()) { return @() }
    $flat = New-Object System.Collections.Generic.List[object]
    $visit = $null
    $visit = {
        param($node)
        if ($null -eq $node) { return }
        if ($node -is [string]) {
            if ($node -match '^@\{Name=([^;]*); PackageFamilyName=([^;]*); Version=([^;]*); RemovedAt=([^;]*); Trigger=([^}]*)\}$') {
                $flat.Add([pscustomobject]@{ Name = $Matches[1]; PackageFamilyName = $Matches[2]; Version = $Matches[3]; RemovedAt = $Matches[4]; Trigger = $Matches[5] })
            }
            return
        }
        if ($node -is [System.Array]) { foreach ($item in $node) { & $visit $item }; return }
        $names = @($node.PSObject.Properties.Name)
        if ($names -contains 'Name') { $flat.Add($node); return }
        if ($names -contains 'value') { & $visit $node.value }
    }
    & $visit ($Json | ConvertFrom-Json)
    return $flat.ToArray()
}

function ConvertTo-StayGoneRecordJson {
    <# Writes records as a plain JSON array, one object per record. Built by
       hand on purpose: ConvertTo-Json in Windows PowerShell 5.1 can wrap
       arrays in {"value": ..., "Count": ...}. #>
    param([object[]]$Records = @())
    $field = { param($obj, $name) $prop = $obj.PSObject.Properties[$name]; if ($prop) { "$($prop.Value)" } else { '' } }
    $items = foreach ($r in $Records) {
        [pscustomobject]@{
            Name = & $field $r 'Name'; PackageFamilyName = & $field $r 'PackageFamilyName'; Version = & $field $r 'Version'
            RemovedAt = & $field $r 'RemovedAt'; Trigger = & $field $r 'Trigger'
        } | ConvertTo-Json -Compress
    }
    return "[`n  " + (@($items) -join ",`n  ") + "`n]"
}

function Merge-StayGoneLogRecords {
    <# Adds removals that appear in the log ("Removed X (trigger: Y)") but are
       missing from the record file, e.g. entries lost to the v0.1.0 bug.
       Rebuilt entries have no PackageFamilyName (the log doesn't hold it). #>
    param([object[]]$Records = @(), [string[]]$LogLines = @())
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($r in $Records) { $out.Add($r) }
    foreach ($line in $LogLines) {
        if ($line -match '^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})\s+Removed (\S+) \(trigger: (\w+)\)') {
            $name = $Matches[3]; $when = "$($Matches[1])T$($Matches[2])"; $trigger = $Matches[4]
            $known = @($out | Where-Object { $_.Name -eq $name -and "$($_.RemovedAt)" -eq $when })
            if ($known.Count -eq 0) {
                $out.Add([pscustomobject]@{ Name = $name; PackageFamilyName = ''; Version = ''; RemovedAt = $when; Trigger = $trigger })
            }
        }
    }
    return @($out.ToArray() | Sort-Object { "$($_.RemovedAt)" })
}

function Get-StayGoneRemovedRecords {
    $paths = Get-StayGonePaths
    $records = @()
    if (Test-Path $paths.State) { $records = @(ConvertFrom-StayGoneRecordJson -Json (Get-Content $paths.State -Raw)) }
    $log = @()
    if (Test-Path $paths.Log) { $log = @(Get-Content $paths.Log) }
    return @(Merge-StayGoneLogRecords -Records $records -LogLines $log)
}

# ------------------------------------------------------- system helpers

function Test-StayGoneAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-StayGoneIcacls {
    <# Runs icacls.exe (built into Windows) and stops with a clear message if it fails. #>
    param([string[]]$Arguments)
    $out = & icacls.exe @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Could not set the permissions of $($Arguments[0]): $(@($out | Where-Object { "$_".Trim() })[-1])"
    }
}

function Test-StayGoneLink {
    <# True if the path is a link to another place (junction or symbolic link). #>
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return [bool]($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

function Protect-StayGoneData {
    <# Administrator only. Makes the data folder safe to run code from.

       Why: anyone may create a folder in C:\ProgramData and then owns it. If a
       normal user made this folder first (for example by running 'check'),
       that user could swap the script in app\ that the watcher runs with
       administrator rights.

       After this:
         data folder  owner Administrators. Normal users can read it and can
                      create and change the files in it (blocklist, log), but
                      cannot create, rename or delete folders in it.
         app\         owner Administrators. Normal users can only read it.
       -NewAppFolder also deletes app\ and makes it new and empty, so nothing
       that was put there before stays.

       The permissions use the fixed Windows IDs for Administrators, SYSTEM
       and Users, so it works in every Windows language. #>
    param([switch]$NewAppFolder)
    $paths = Get-StayGonePaths
    $admins = '*S-1-5-32-544'; $system = '*S-1-5-18'; $users = '*S-1-5-32-545'
    if (Test-StayGoneLink $paths.DataDir) {
        throw "$($paths.DataDir) is a link to another folder, so StayGone will not use it. Delete it and run the command again."
    }
    if (-not (Test-Path -LiteralPath $paths.DataDir)) { New-Item -ItemType Directory -Path $paths.DataDir -Force | Out-Null }
    Invoke-StayGoneIcacls @($paths.DataDir, '/setowner', $admins, '/Q')
    # Read-only for users first, so nobody can put a folder in while app\ is made new.
    Invoke-StayGoneIcacls @($paths.DataDir, '/inheritance:r', '/grant:r',
        "${admins}:(OI)(CI)F", "${system}:(OI)(CI)F", "${users}:(RX)", '/Q')
    if ($NewAppFolder) {
        if (Test-Path -LiteralPath $paths.AppDir) {
            # rd removes a link itself and never the files of the place it points to.
            & cmd.exe /c "rd /s /q `"$($paths.AppDir)`"" 2>&1 | Out-Null
            if (Test-Path -LiteralPath $paths.AppDir) { throw "Could not delete the old $($paths.AppDir). Close any program that uses it and try again." }
        }
        New-Item -ItemType Directory -Path $paths.AppDir | Out-Null
    }
    if (Test-Path -LiteralPath $paths.AppDir) {
        if (Test-StayGoneLink $paths.AppDir) {
            throw "$($paths.AppDir) is a link to another folder. Run 'watch-on' as administrator to make it new."
        }
        Invoke-StayGoneIcacls @($paths.AppDir, '/setowner', $admins, '/T', '/Q')
        Invoke-StayGoneIcacls @($paths.AppDir, '/inheritance:r', '/grant:r',
            "${admins}:(OI)(CI)F", "${system}:(OI)(CI)F", "${users}:(OI)(CI)RX", '/Q')
    }
    # Users may create files here (WD) and change files (M on files only), not folders.
    Invoke-StayGoneIcacls @($paths.DataDir, '/grant:r', "${users}:(RX,WD)", '/Q')
    Invoke-StayGoneIcacls @($paths.DataDir, '/grant', "${users}:(OI)(IO)M", '/Q')
}

function Initialize-StayGoneData {
    param([string]$DefaultBlocklist)
    $paths = Get-StayGonePaths
    if (Test-StayGoneAdmin) { Protect-StayGoneData }
    elseif (-not (Test-Path $paths.DataDir)) { New-Item -ItemType Directory -Path $paths.DataDir -Force | Out-Null }
    if (-not (Test-Path $paths.Blocklist) -and $DefaultBlocklist -and (Test-Path $DefaultBlocklist)) {
        Copy-Item $DefaultBlocklist $paths.Blocklist
    }
    return $paths
}

function Write-StayGoneLog {
    param([string]$Message, [datetime]$At = (Get-Date))
    $paths = Get-StayGonePaths
    try {
        if (-not (Test-Path $paths.DataDir)) { New-Item -ItemType Directory -Path $paths.DataDir -Force | Out-Null }
        Add-Content -Path $paths.Log -Value ("{0}  {1}" -f (Get-Date $At -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
    } catch {
        Write-Warning "Could not write log: $($_.Exception.Message)"
    }
}

function Get-StayGoneBlocklist {
    <# Returns entries (Pattern, Ask) from the user's blocklist file. #>
    $paths = Get-StayGonePaths
    if (-not (Test-Path $paths.Blocklist)) { return @() }
    return @(ConvertFrom-BlocklistEntries -Lines (Get-Content $paths.Blocklist))
}

function Get-StayGoneSystemState {
    <# Reads installed + provisioned packages. Without admin rights Windows
       only shows the current user's apps and no provisioned copies.
       Stops with an error if Windows does not give the list: an empty list
       would look like "nothing is installed". #>
    param([switch]$AllUsers)
    $installed = @()
    $provisioned = @()
    $stale = @()
    try {
        if ($AllUsers) {
            $installed = @(Get-AppxPackage -AllUsers -ErrorAction Stop)
            $split = Select-LiveProvisioned -Provisioned @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)
            $provisioned = $split.Live
            $stale = $split.Stale
        } else {
            $installed = @(Get-AppxPackage -ErrorAction Stop)
        }
    } catch {
        throw "Windows did not give the list of installed apps: $($_.Exception.Message)"
    }
    [pscustomobject]@{ Installed = $installed; Provisioned = $provisioned; Stale = $stale }
}

function Invoke-StayGoneRemoval {
    <# Removes each 'Remove' row for all users, plus its provisioned copy.
       Returns the names that were actually removed. Honors -WhatIf. #>
    [CmdletBinding(SupportsShouldProcess)]
    param([object[]]$Plan, [string]$Trigger = 'manual')
    $removed = @()
    foreach ($row in $Plan) {
        if ($row.Action -ne 'Remove') { continue }
        if (-not $PSCmdlet.ShouldProcess($row.Name, 'Remove for all users and deprovision')) { continue }
        $ok = $true
        if ($row.Installed) {
            try {
                Get-AppxPackage -AllUsers -Name $row.Name -ErrorAction Stop |
                    Remove-AppxPackage -AllUsers -ErrorAction Stop
            } catch { $ok = $false; Write-StayGoneLog "FAILED to remove $($row.Name): $($_.Exception.Message)" }
        }
        if ($row.Provisioned) {
            try {
                Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { $_.DisplayName -eq $row.Name } |
                    Remove-AppxProvisionedPackage -Online -AllUsers -ErrorAction Stop | Out-Null
            } catch { $ok = $false; Write-StayGoneLog "FAILED to deprovision $($row.Name): $($_.Exception.Message)" }
        }
        if ($ok) {
            $removed += $row.Name
            # Record first, then the log line, both with the same time.
            # Otherwise the log line is read back as a second "lost" record.
            $at = Get-Date
            Add-StayGoneRemovedRecord -Row $row -Trigger $Trigger -At $at
            Write-StayGoneLog "Removed $($row.Name) (trigger: $Trigger)" -At $at
        }
    }
    return $removed
}

function Add-StayGoneRemovedRecord {
    param([object]$Row, [string]$Trigger, [datetime]$At = (Get-Date))
    $paths = Get-StayGonePaths
    $records = @()
    try { $records = @(Get-StayGoneRemovedRecords) } catch { $records = @() }
    $records += [pscustomobject]@{
        Name = $Row.Name; PackageFamilyName = $Row.PackageFamilyName; Version = "$($Row.Version)"
        RemovedAt = (Get-Date $At -Format 's'); Trigger = $Trigger
    }
    ConvertTo-StayGoneRecordJson -Records $records | Set-Content -Path $paths.State -Encoding UTF8
}

function Show-StayGoneNotification {
    <# Windows toast notification via the built-in WinRT API (no modules needed).
       Falls back silently if the notification system is unavailable. #>
    param([string]$Title, [string]$Text)
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $template = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent(
            [Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $nodes = $template.GetElementsByTagName('text')
        $null = $nodes.Item(0).AppendChild($template.CreateTextNode($Title))
        $null = $nodes.Item(1).AppendChild($template.CreateTextNode($Text))
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show(
            [Windows.UI.Notifications.ToastNotification]::new($template))
        return $true
    } catch {
        Write-StayGoneLog "Notification not shown: $($_.Exception.Message)"
        return $false
    }
}

function New-StayGoneTaskXml {
    <# Scheduled task definition: runs at sign-in (2 min delay) and whenever
       Windows Update logs a successful install (System log, event 19). #>
    param([string]$UserId, [string]$ScriptPath)
    $user = [Security.SecurityElement]::Escape($UserId)
    $arguments = [Security.SecurityElement]::Escape("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`" run-watch")
    $query = [Security.SecurityElement]::Escape("<QueryList><Query Id=`"0`" Path=`"System`"><Select Path=`"System`">*[System[Provider[@Name='Microsoft-Windows-WindowsUpdateClient'] and EventID=19]]</Select></Query></QueryList>")
    return @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>$($script:AppName)</Author>
    <Description>Re-removes blocklisted apps that Windows reinstalled. $($script:RepoUrl)</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger><Enabled>true</Enabled><UserId>$user</UserId><Delay>PT2M</Delay></LogonTrigger>
    <EventTrigger><Enabled>true</Enabled><Subscription>$query</Subscription><Delay>PT1M</Delay></EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author"><UserId>$user</UserId><LogonType>InteractiveToken</LogonType><RunLevel>HighestAvailable</RunLevel></Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <ExecutionTimeLimit>PT30M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>powershell.exe</Command><Arguments>$arguments</Arguments></Exec>
  </Actions>
</Task>
"@
}

Export-ModuleMember -Function * -Variable AppName, AppVersion, Author, RepoUrl, TaskName
