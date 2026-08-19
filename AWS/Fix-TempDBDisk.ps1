#requires -RunAsAdministrator
#requires -Version 5.1

<#
.SYNOPSIS
    Bootstrap ephemeral disk for SQL Server TempDB — AWS EC2 and Azure VMs.

.DESCRIPTION
    Detects uninitialized ephemeral storage by hardware model whitelist, creates
    a storage pool, formats, assigns the configured drive letter, creates the
    TempDB folder structure, and restarts SQL Server services.

    Self-installs to C:\bootFix and registers a startup scheduled task.
    Idempotent: safe to run on every boot and manually at any time.

    SAFETY GATES (ALL must pass before any disk is touched):
      1. DriveLetter and Folders MUST be explicitly configured — no defaults
      2. Disk model must match a known ephemeral hardware signature (whitelist)
      3. Disk must be poolable (not boot, not system, not in a healthy pool)
      4. Requested drive letter must not be occupied by a real data volume

.PARAMETER DryRun
    Report what the script would do without making any changes.

.NOTES
    Exit codes:
      0 = Success (volume built or already healthy)
      1 = Configuration error (DriveLetter or Folders not set)
      2 = No eligible ephemeral disk found
      3 = Drive letter conflict (occupied by a non-CD data volume)
      4 = Storage pool / format failure
      5 = SQL Server services failed to start

    Author : Abhinav Tiwari and Claude
    Version: 2.0
#>

param(
    [switch]$DryRun
)

# Capture own path before entering functions
$script:SourceScriptPath = $PSCommandPath

# ╔══════════════════════════════════════════════════════════════════╗
# ║  USER CONFIGURATION — SET THESE TWO BEFORE FIRST RUN            ║
# ╚══════════════════════════════════════════════════════════════════╝
#
#  To find the correct values, run this against the instance:
#      SELECT physical_name FROM sys.master_files WHERE database_id = 2;
#
#  Example:  D:\Temp\SQLTemp\tempdb.mdf
#      →  $DriveLetter = 'D'
#      →  $Folders     = @('Temp\SQLTemp')     (relative path, no drive, no filename)
#
#  Nested paths are created automatically. Multiple paths allowed:
#      $Folders = @('TempDBData', 'TempDBLog')
#      $Folders = @('SQL\MSSQL16\Data\Tempdb', 'SQL\MSSQL16\Log\Tempdb')

$DriveLetter = ''                 # Drive letter to assign, e.g. 'D'
$Folders     = @()                # Folder path(s) relative to drive root — see examples above

# ── Optional (safe defaults) ──────────────────────────────────────
# Default instance:  @('MSSQLSERVER','SQLSERVERAGENT')
# Named instance:    @('MSSQL$PROD1','SQLAgent$PROD1')
# Multi-instance:    @('MSSQLSERVER','SQLSERVERAGENT','MSSQL$RPT','SQLAgent$RPT')
$SqlServices  = @('MSSQLSERVER', 'SQLSERVERAGENT')
$VolumeLabel  = 'InstanceStore'
$PoolName     = 'InstanceStore'
$VDiskName    = 'TempDBDisk'
$ScriptHome   = 'C:\bootFix'
$TaskName     = 'Fix-TempDBDisk'
$LogRetention = 10                                    # Transcript files to keep

# ╔══════════════════════════════════════════════════════════════════╗
# ║  DO NOT EDIT BELOW THIS LINE                                     ║
# ╚══════════════════════════════════════════════════════════════════╝

# --- Known ephemeral disk hardware models (WHITELIST — only these are touched) ---
$script:EphemeralModels = @(
    'NVMe Amazon EC2 NVMe',
    'Amazon EC2 NVMe Instance Storage',
    'Microsoft NVMe Direct Disk'
)

# --- Exit codes ---
$EXIT_SUCCESS        = 0
$EXIT_CONFIG_ERROR   = 1
$EXIT_NO_DISK        = 2
$EXIT_LETTER_CONFLICT = 3
$EXIT_POOL_FAILURE   = 4
$EXIT_SQL_FAILURE    = 5

# ═══════════════════════════════════════════════════════════════════
#  FUNCTIONS
# ═══════════════════════════════════════════════════════════════════

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Output $line

    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists('BootFix-TempDB')) {
            New-EventLog -LogName Application -Source 'BootFix-TempDB' -ErrorAction Stop
        }
        $entryType = switch ($Level) { 'ERROR' {'Error'} 'WARN' {'Warning'} default {'Information'} }
        Write-EventLog -LogName Application -Source 'BootFix-TempDB' `
            -EventId 1000 -EntryType $entryType -Message $Message
    } catch { <# best-effort #> }
}

function Start-Logging {
    $logDir = Join-Path $ScriptHome 'logs'
    if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }

    Get-ChildItem -Path $logDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -Skip $LogRetention |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $logFile = Join-Path $logDir ("BootFix_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Start-Transcript -Path $logFile -Append | Out-Null
    return $logFile
}

# ── Config validation ─────────────────────────────────────────────
function Test-Config {
    $ok = $true
    if ([string]::IsNullOrWhiteSpace($DriveLetter)) {
        Write-Log 'FATAL: $DriveLetter is not set. Edit the configuration block at the top of this script.' 'ERROR'
        $ok = $false
    }
    elseif ($DriveLetter -notmatch '^[D-Zd-z]$') {
        Write-Log "FATAL: DriveLetter '$DriveLetter' is invalid. Must be a single letter D–Z." 'ERROR'
        $ok = $false
    }
    if (-not $Folders -or $Folders.Count -eq 0) {
        Write-Log 'FATAL: $Folders is empty. Specify at least one folder name.' 'ERROR'
        $ok = $false
    }
    return $ok
}

# ── Idempotency — volume already exists? ──────────────────────────
function Test-VolumeHealthy {
    $vol = Get-Volume -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
    if (-not $vol) { return $false }

    if ($vol.FileSystemLabel -eq $VolumeLabel -and $vol.FileSystem -eq 'NTFS') {
        Write-Log "Volume ${DriveLetter}: exists with label '$VolumeLabel' — idempotent path."

        foreach ($folder in $Folders) {
            $path = "${DriveLetter}:\$folder"
            if (-not (Test-Path $path)) {
                Write-Log "Recreating missing folder: $path" 'WARN'
                if (-not $DryRun) {
                    New-Item -Path $path -ItemType Directory -Force | Out-Null
                    Set-FolderAcl -FolderPath $path
                }
            }
        }
        if (-not $DryRun) { Start-SqlServices | Out-Null }
        return $true
    }

    # Volume on our letter but not ours — caller must exit
    return $null
}

# ── Drive-letter conflict handling ────────────────────────────────
function Resolve-DriveLetterConflict {
    $vol = Get-Volume -DriveLetter $DriveLetter -ErrorAction SilentlyContinue
    if (-not $vol) { return $true }   # letter is free

    if ($vol.DriveType -eq 'CD-ROM') {
        Write-Log "CD-ROM occupying ${DriveLetter}:. Relocating."
        if ($DryRun) { Write-Log "[DryRun] Would relocate CD-ROM."; return $true }

        $used = @((Get-Volume | Where-Object { $_.DriveLetter }).DriveLetter)
        $newLetter = ([char[]]@(90..65) | ForEach-Object { [char]$_ } |
            Where-Object { $_ -notin $used -and $_ -ne $DriveLetter[0] } |
            Select-Object -Last 1)

        if (-not $newLetter) {
            Write-Log 'No free drive letter available to relocate CD-ROM.' 'ERROR'
            return $false
        }

        $cdVol = Get-CimInstance Win32_Volume -Filter "DriveLetter='${DriveLetter}:'"
        if ($cdVol) {
            Set-CimInstance -InputObject $cdVol -Property @{ DriveLetter = "${newLetter}:" }
            Write-Log "CD-ROM relocated to ${newLetter}:."
        }
        return $true
    }

    # Real data volume — hard stop
    Write-Log "FATAL: ${DriveLetter}: is occupied by a $($vol.DriveType) volume (label: '$($vol.FileSystemLabel)'). Cannot proceed." 'ERROR'
    return $false
}

# ── Stale / degraded pool cleanup ─────────────────────────────────
function Remove-StalePool {
    $pool = Get-StoragePool -FriendlyName $PoolName -ErrorAction SilentlyContinue
    if (-not $pool) { return }

    # If we got here, the idempotency check already confirmed no healthy volume
    # on our drive letter. Whatever state this pool is in, remove and rebuild.
    Write-Log "Existing pool '$PoolName' found (Health: $($pool.HealthStatus)). Removing for clean rebuild." 'WARN'
    if ($DryRun) { Write-Log "[DryRun] Would remove pool '$PoolName'."; return }

    $pool | Get-VirtualDisk -ErrorAction SilentlyContinue | ForEach-Object {
        $_ | Remove-VirtualDisk -Confirm:$false -ErrorAction SilentlyContinue
    }
    $pool | Remove-StoragePool -Confirm:$false -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

# ── Find ephemeral disks by hardware model ────────────────────────
function Find-EphemeralDisks {
    $candidates = Get-PhysicalDisk | Where-Object {
        $_.FriendlyName -in $script:EphemeralModels -and $_.CanPool -eq $true
    }

    if (-not $candidates) {
        Write-Log "No eligible ephemeral disks found." 'WARN'
        Write-Log "Models whitelist: $($script:EphemeralModels -join ' | ')"
        Write-Log "Physical disks present:"
        Get-PhysicalDisk | ForEach-Object {
            Write-Log ("  [{0}] {1} | CanPool={2} | Size={3:N1} GB" -f
                $_.DeviceId, $_.FriendlyName, $_.CanPool, ($_.Size / 1GB))
        }
        return $null
    }

    Write-Log "Found $($candidates.Count) eligible ephemeral disk(s):"
    $candidates | ForEach-Object {
        Write-Log ("  [{0}] {1} | {2:N1} GB" -f $_.DeviceId, $_.FriendlyName, ($_.Size / 1GB))
    }
    return $candidates
}

# ── Create storage pool, virtual disk, format, assign letter ──────
function New-EphemeralVolume {
    param([object[]]$PhysicalDisks)

    if ($DryRun) {
        Write-Log "[DryRun] Would create pool '$PoolName' → VDisk '$VDiskName' → ${DriveLetter}: NTFS 64K."
        return $true
    }

    try {
        Write-Log "Creating storage pool '$PoolName'..."
        New-StoragePool -FriendlyName $PoolName `
            -StorageSubsystemFriendlyName "Windows Storage*" `
            -PhysicalDisks $PhysicalDisks -ErrorAction Stop

        Write-Log "Creating virtual disk '$VDiskName' (Simple, Fixed, MaxSize)..."
        New-VirtualDisk -StoragePoolFriendlyName $PoolName `
            -FriendlyName $VDiskName `
            -ResiliencySettingName Simple `
            -ProvisioningType Fixed `
            -UseMaximumSize -ErrorAction Stop

        Write-Log "Initializing and formatting (NTFS 64K)..."
        $partition = Get-VirtualDisk -FriendlyName $VDiskName |
            Get-Disk |
            Initialize-Disk -PartitionStyle GPT -PassThru |
            New-Partition -UseMaximumSize

        # Format BEFORE assigning letter — prevents Explorer "format disk?" popup
        $partition | Format-Volume -FileSystem NTFS `
            -AllocationUnitSize 65536 `
            -NewFileSystemLabel $VolumeLabel `
            -Confirm:$false -ErrorAction Stop

        # Now assign the drive letter to the already-formatted volume
        $partition | Set-Partition -NewDriveLetter $DriveLetter -ErrorAction Stop

        Write-Log "Volume ${DriveLetter}: created successfully ($VolumeLabel, NTFS, 64K AU)."
        return $true
    }
    catch {
        Write-Log "FATAL: Volume creation failed — $($_.Exception.Message)" 'ERROR'
        return $false
    }
}

# ── Folder creation with proper ACLs ──────────────────────────────
function Get-EngineServices {
    # All engine services from config (excludes Agent). Works for default,
    # named (MSSQL$INST), and multi-instance configurations.
    $engines = @($SqlServices | Where-Object { $_ -like 'MSSQL*' -and $_ -notlike 'SQLAgent*' -and $_ -ne 'SQLSERVERAGENT' })
    if ($engines.Count -eq 0) { $engines = @('MSSQLSERVER') }
    return $engines
}

function Set-FolderAcl {
    param([string]$FolderPath)

    $acl = Get-Acl $FolderPath
    $granted = $false

    foreach ($engineSvc in (Get-EngineServices)) {
        $sqlAccount = "NT SERVICE\$engineSvc"
        try {
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sqlAccount, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
            Write-Log "ACL: $sqlAccount → FullControl on $FolderPath"
            $granted = $true
        }
        catch {
            Write-Log "Could not resolve '$sqlAccount' — skipping." 'WARN'
        }
    }

    if (-not $granted) {
        Write-Log "No SQL service SID resolved. Falling back to BUILTIN\Administrators." 'WARN'
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            'BUILTIN\Administrators', 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }

    $sysRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        'SYSTEM', 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($sysRule)
    Set-Acl $FolderPath $acl
}

function New-TempDbFolders {
    # Drive-root ACL so every SQL engine can traverse into subfolders
    $driveRoot = "${DriveLetter}:\"
    try {
        $rootItem = Get-Item -LiteralPath $driveRoot
        $rootAcl = $rootItem.GetAccessControl()
        foreach ($engineSvc in (Get-EngineServices)) {
            try {
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    "NT SERVICE\$engineSvc", 'FullControl', 'Allow')
                $rootAcl.AddAccessRule($rule)
            } catch { Write-Log "Root ACL: could not resolve NT SERVICE\$engineSvc" 'WARN' }
        }
        $rootItem.SetAccessControl($rootAcl)
    }
    catch { Write-Log "Drive root ACL warning: $($_.Exception.Message)" 'WARN' }

    foreach ($folder in $Folders) {
        # Supports nested relative paths e.g. 'Temp\SQLTemp' — -Force creates the full chain
        $path = Join-Path "${DriveLetter}:\" $folder
        if (-not (Test-Path $path)) {
            New-Item -Path $path -ItemType Directory -Force | Out-Null
            Write-Log "Created folder: $path"
        }
        Set-FolderAcl -FolderPath $path
    }
}

# ── SQL service management ────────────────────────────────────────
function Start-SqlServices {
    $engines = Get-EngineServices
    $agents  = @($SqlServices | Where-Object { $_ -notin $engines })

    # Stop agents first, then engines
    foreach ($svc in $agents) {
        if ((Get-Service $svc -ErrorAction SilentlyContinue).Status -eq 'Running') {
            Write-Log "Stopping $svc..."
            Stop-Service $svc -ErrorAction SilentlyContinue
        }
    }
    foreach ($svc in $engines) {
        if ((Get-Service $svc -ErrorAction SilentlyContinue).Status -eq 'Running') {
            Write-Log "Stopping $svc..."
            Stop-Service $svc -Force -ErrorAction SilentlyContinue
        }
    }

    # Start engines first, then agents
    foreach ($svc in $engines) {
        Write-Log "Starting $svc..."
        try { Start-Service $svc -ErrorAction Stop }
        catch { Write-Log "Failed to start $svc — $($_.Exception.Message)" 'ERROR' }
    }
    Start-Sleep -Seconds 5
    foreach ($svc in $agents) {
        Write-Log "Starting $svc..."
        Start-Service $svc -ErrorAction SilentlyContinue
    }

    # Verify every engine is running
    $allUp = $true
    foreach ($svc in $engines) {
        $status = (Get-Service $svc -ErrorAction SilentlyContinue).Status
        if ($status -ne 'Running') {
            Write-Log "$svc status after start: $status" 'ERROR'
            $allUp = $false
        }
    }
    if ($allUp) { Write-Log "All SQL engine services running." }
    return $allUp
}

# ── Self-install and scheduled-task registration ──────────────────
function Install-BootFix {
    if ($DryRun) {
        Write-Log "[DryRun] Would self-install to $ScriptHome and register task '$TaskName'."
        return
    }

    # Ensure script home exists
    if (-not (Test-Path $ScriptHome)) {
        New-Item -Path $ScriptHome -ItemType Directory -Force | Out-Null
        Write-Log "Created $ScriptHome"
    }

    # Copy script to target location if running from elsewhere
    $targetScript = Join-Path $ScriptHome 'Fix-TempDBDisk.ps1'
    if ($script:SourceScriptPath) {
        $srcResolved = (Resolve-Path $script:SourceScriptPath -ErrorAction SilentlyContinue).Path
        $tgtResolved = (Resolve-Path $targetScript -ErrorAction SilentlyContinue).Path

        if (-not $tgtResolved -or ($srcResolved -ne $tgtResolved)) {
            Copy-Item -Path $script:SourceScriptPath -Destination $targetScript -Force
            Write-Log "Script installed to $targetScript"
        }
    }

    # Register / update scheduled task (At Startup, 30s delay, SYSTEM)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-ExecutionPolicy Bypass -NoProfile -File `"$targetScript`""
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = 'PT30S'
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 15)

    Register-ScheduledTask -TaskName $TaskName `
        -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings `
        -Force | Out-Null

    Write-Log "Scheduled task '$TaskName' registered (AtStartup, 30s delay, SYSTEM)."
}


# ═══════════════════════════════════════════════════════════════════
#  MAIN
# ═══════════════════════════════════════════════════════════════════

# Ensure script home exists early (needed for logging)
if (-not (Test-Path $ScriptHome)) {
    New-Item -Path $ScriptHome -ItemType Directory -Force | Out-Null
}
$logFile = Start-Logging

Write-Log "================================================================"
Write-Log "BootFix-TempDB starting$(if ($DryRun) { ' [DRY RUN]' })"
Write-Log "Config: DriveLetter=$DriveLetter | Folders=$($Folders -join ',') | Services=$($SqlServices -join ',')"
Write-Log "================================================================"

# ── Step 1: Validate configuration ────────────────────────────────
if (-not (Test-Config)) {
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_CONFIG_ERROR
}
# Normalize to uppercase
$DriveLetter = $DriveLetter.ToUpper()

# ── Step 2: Self-install (runs every time for self-heal) ──────────
Install-BootFix

# ── Step 3: Idempotency check ─────────────────────────────────────
$volumeState = Test-VolumeHealthy
if ($volumeState -eq $true) {
    Write-Log "System healthy. Nothing to build."
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_SUCCESS
}
if ($null -eq $volumeState) {
    $vol = Get-Volume -DriveLetter $DriveLetter
    Write-Log "FATAL: ${DriveLetter}: is occupied by volume '$($vol.FileSystemLabel)' ($($vol.FileSystem)). Not our ephemeral volume." 'ERROR'
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_LETTER_CONFLICT
}

# ── Step 4: Drive-letter conflict (CD-ROM squatting) ──────────────
if (-not (Resolve-DriveLetterConflict)) {
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_LETTER_CONFLICT
}

# ── Step 5: Clean stale storage pools ─────────────────────────────
Remove-StalePool

# ── Step 6: Find ephemeral disks ──────────────────────────────────
$ephDisks = Find-EphemeralDisks
if (-not $ephDisks) {
    Write-Log "No eligible ephemeral disks. Exiting." 'ERROR'
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_NO_DISK
}

# ── Step 7: Create volume ─────────────────────────────────────────
if (-not (New-EphemeralVolume -PhysicalDisks $ephDisks)) {
    Stop-Transcript -ErrorAction SilentlyContinue
    exit $EXIT_POOL_FAILURE
}

# ── Step 8: Create TempDB folders ─────────────────────────────────
if (-not $DryRun) { New-TempDbFolders }

# ── Step 9: Restart SQL Server ────────────────────────────────────
if (-not $DryRun) {
    if (-not (Start-SqlServices)) {
        Write-Log "SQL services did not start cleanly. Check SQL ERRORLOG." 'ERROR'
        Stop-Transcript -ErrorAction SilentlyContinue
        exit $EXIT_SQL_FAILURE
    }
}

Write-Log "================================================================"
Write-Log "BootFix-TempDB completed successfully."
Write-Log "================================================================"
Stop-Transcript -ErrorAction SilentlyContinue
exit $EXIT_SUCCESS
