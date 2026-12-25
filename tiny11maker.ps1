<#
.SYNOPSIS
    Scripts to build a trimmed-down Windows 11 image with Visual C++ Runtime auto-installer (RunOnce Method).

.DESCRIPTION
    This is a script created to automate the build of a streamlined Windows 11 image, similar to tiny10.
    My main goal is to use only Microsoft utilities like DISM, and no utilities from external sources.
    The only executable included is oscdimg.exe, which is provided in the Windows ADK and it is used to create bootable ISO images.

.PARAMETER ISO
    Drive letter given to the mounted iso (eg: E)

.PARAMETER SCRATCH
    Drive letter of the desired scratch disk (eg: D)

.EXAMPLE
    .\tiny11maker.ps1 E D
    .\tiny11maker.ps1 -ISO E -SCRATCH D
    .\tiny11maker.ps1 -SCRATCH D -ISO E
    .\tiny11maker.ps1

    *If you ordinal parameters the first one must be the mounted iso. The second is the scratch drive.
    prefer the use of full named parameter (eg: "-ISO") as you can put in the order you want.

.NOTES
    Auteur: ntdevlabs
    Date: 09-07-25
#>

#---------[ Parameters ]---------#
param (
    [ValidatePattern('^[c-zC-Z]$')][string]$ISO,
    [ValidatePattern('^[c-zC-Z]$')][string]$SCRATCH
)

if (-not $SCRATCH) {
    $ScratchDisk = $PSScriptRoot -replace '[\\]+$', ''
} else {
    $ScratchDisk = $SCRATCH + ":"
}

#---------[ Functions ]---------#
function Set-RegistryValue {
    param (
        [string]$path,
        [string]$name,
        [string]$type,
        [string]$value
    )
    try {
        & 'reg' 'add' $path '/v' $name '/t' $type '/d' $value '/f' | Out-Null
        Write-Output "Set registry value: $path\$name"
    } catch {
        Write-Output "Error setting registry value: $_"
    }
}

function Set-RegistryDefaultValue {
    param (
        [string]$path,
        [string]$type = 'REG_SZ',
        [string]$value = ''
    )
    try {
        & 'reg' 'add' $path '/ve' '/t' $type '/d' $value '/f' | Out-Null
        Write-Output "Set default registry value: $path"
    } catch {
        Write-Output "Error setting default registry value: $_"
    }
}

function Add-RegistryKey {
    param (
        [string]$path
    )
    try {
        & 'reg' 'add' $path '/f' | Out-Null
    } catch {
        Write-Output "Error adding registry key: $_"
    }
}

function Remove-RegistryValue {
    param (
        [string]$path
    )
    & 'reg' 'query' $path '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        & 'reg' 'delete' $path '/f' >$null 2>&1
        Write-Output "Removed registry key: $path"
    }
}

function Remove-RegistryProperty {
    param (
        [string]$path,
        [string]$name
    )
    & 'reg' 'query' $path '/v' $name >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        & 'reg' 'delete' $path '/v' $name '/f' >$null 2>&1
    }
}

function Enable-TokenPrivileges {
    $privCode = @'
using System;
using System.Runtime.InteropServices;
public static class Tiny11TokenPriv {
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct LUID { public uint LowPart; public int HighPart; }
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct TOKEN_PRIVILEGES { public int PrivilegeCount; public LUID Luid; public int Attributes; }
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LookupPrivilegeValue(string lpSystemName, string lpName, out LUID lpLuid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr TokenHandle, bool DisableAllPrivileges, ref TOKEN_PRIVILEGES NewState, int BufferLength, IntPtr PreviousState, IntPtr ReturnLength);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr hObject);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    public static void EnableAll() {
        IntPtr hToken = IntPtr.Zero;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0028, out hToken)) return;
        try {
            string[] privs = new[] { "SeTakeOwnershipPrivilege", "SeRestorePrivilege", "SeBackupPrivilege", "SeSecurityPrivilege" };
            foreach (string name in privs) {
                LUID luid;
                if (LookupPrivilegeValue(null, name, out luid)) {
                    TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES { PrivilegeCount = 1, Luid = luid, Attributes = 0x00000002 };
                    AdjustTokenPrivileges(hToken, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
                }
            }
        } finally {
            if (hToken != IntPtr.Zero) CloseHandle(hToken);
        }
    }
}
'@
    try {
        if (-not ([System.Management.Automation.PSTypeName]'Tiny11TokenPriv').Type) {
            Add-Type -TypeDefinition $privCode -ErrorAction Stop
        }
        [Tiny11TokenPriv]::EnableAll()
    } catch {
        Write-Warning "Could not enable token privileges for offline registry ownership: $_"
    }
}

function Set-ServiceStartup {
    param (
        [string]$name,
        [int]$start,
        [switch]$removeDelayed,
        [switch]$removeTriggers,
        [switch]$takeOwnership,
        [switch]$clearFailure
    )
    $svcSubKey = "zSYSTEM\ControlSet001\Services\$name"
    $svcKey = "HKLM\$svcSubKey"
    & 'reg' 'query' $svcKey '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        if ($takeOwnership) {
            Grant-OfflineRegTreeOwnership -baseSubKey $svcSubKey
        }
        Set-RegistryValue $svcKey 'Start' 'REG_DWORD' "$start"
        if ($removeDelayed) {
            Remove-RegistryProperty $svcKey 'DelayedAutostart'
        }
        if ($removeTriggers) {
            Remove-RegistryValue "$svcKey\TriggerInfo"
        }
        if ($clearFailure) {
            Remove-RegistryProperty $svcKey 'FailureActions'
            Remove-RegistryProperty $svcKey 'FailureActionsOnNonCrashFailures'
            Remove-RegistryProperty $svcKey 'LaunchProtected'
        }
    }
}

function Dismount-RegistryHive {
    param (
        [string]$hiveName
    )
    $Error.Clear()
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        [System.GC]::Collect()
        & 'reg' 'unload' $hiveName >$null 2>&1
        & 'reg' 'query' $hiveName '/ve' >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Output "Unloaded registry hive: $hiveName"
            return
        }
        Write-Output "Hive $hiveName still busy (attempt $attempt/6), retrying in 2s..."
        Start-Sleep -Seconds 2
    }
    Write-Warning "Hive $hiveName could not be unloaded after 6 attempts!"
}

function Grant-OfflineRegKeyOwnership {
    param (
        [string]$subKey
    )
    $adminId = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $sysId   = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'
    $rkOwner = $null
    try {
        $rkOwner = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
            $subKey,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]::TakeOwnership
        )
        if ($null -ne $rkOwner) {
            $ownerAcl = New-Object System.Security.AccessControl.RegistrySecurity
            $ownerAcl.SetOwner($adminId)
            $rkOwner.SetAccessControl($ownerAcl)
        }
    } catch {} finally {
        if ($null -ne $rkOwner) {
            $rkOwner.Close()
            $rkOwner.Dispose()
        }
    }

    $rkPerm = $null
    try {
        $rkPerm = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(
            $subKey,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]'ChangePermissions,ReadPermissions'
        )
        if ($null -ne $rkPerm) {
            $acl = $rkPerm.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($adminId, 'FullControl', 'ContainerInherit', 'None', 'Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($sysId, 'FullControl', 'ContainerInherit', 'None', 'Allow')))
            $rkPerm.SetAccessControl($acl)
        }
    } catch {} finally {
        if ($null -ne $rkPerm) {
            $rkPerm.Close()
            $rkPerm.Dispose()
        }
    }
}

function Grant-OfflineRegTreeOwnership {
    param (
        [string]$baseSubKey
    )
    Grant-OfflineRegKeyOwnership -subKey $baseSubKey
    $childNames = @()
    $rkList = $null
    try {
        $rkList = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($baseSubKey)
        if ($null -ne $rkList) {
            $childNames = @($rkList.GetSubKeyNames())
        }
    } catch {} finally {
        if ($null -ne $rkList) {
            $rkList.Close()
            $rkList.Dispose()
        }
    }
    foreach ($child in $childNames) {
        Grant-OfflineRegTreeOwnership -baseSubKey "$baseSubKey\$child"
    }
}

function Remove-OfflineRegTree {
    param (
        [string]$subKey
    )
    $fullKey = "HKLM\$subKey"
    & 'reg' 'query' $fullKey '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        Grant-OfflineRegTreeOwnership -baseSubKey $subKey
        & 'reg' 'delete' $fullKey '/f' >$null 2>&1
        Write-Output "Removed protected registry tree: $fullKey"
    }
}

function Remove-OfflineScheduledTask {
    param (
        [string]$relativeTaskPath,
        [string]$tasksDir,
        [string]$adminAccount
    )
    $rel = $relativeTaskPath.TrimStart('\')
    $cacheSubBase = 'zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache'
    $treeSubKey   = "$cacheSubBase\Tree\$rel"

    & 'reg' 'query' "HKLM\$treeSubKey" '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        Grant-OfflineRegTreeOwnership -baseSubKey $treeSubKey
        $taskIds = @()
        foreach ($qLine in (& 'reg' 'query' "HKLM\$treeSubKey" '/s' '/v' 'Id' 2>$null)) {
            if ($qLine -match '\sId\s+REG_SZ\s+(\{[0-9A-Fa-f\-]+\})') {
                $taskIds += $Matches[1]
            }
        }
        foreach ($tid in ($taskIds | Select-Object -Unique)) {
            foreach ($bucket in @('Tasks', 'Plain', 'Logon', 'Boot', 'Maintenance', 'UnifiedSchedule')) {
                $bSubKey = "$cacheSubBase\$bucket\$tid"
                & 'reg' 'query' "HKLM\$bSubKey" '/ve' >$null 2>&1
                if ($LASTEXITCODE -eq 0) {
                    Grant-OfflineRegTreeOwnership -baseSubKey $bSubKey
                    & 'reg' 'delete' "HKLM\$bSubKey" '/f' >$null 2>&1
                }
            }
        }
        & 'reg' 'delete' "HKLM\$treeSubKey" '/f' >$null 2>&1
    }

    $diskTarget = Join-Path $tasksDir $rel
    if (Test-Path -LiteralPath $diskTarget) {
        & 'takeown' '/f' $diskTarget '/r' '/d' 'Y' 2>$null | Out-Null
        & 'icacls' $diskTarget '/grant' "$($adminAccount):(F)" '/t' '/c' '/q' 2>$null | Out-Null
        Remove-Item -LiteralPath $diskTarget -Recurse -Force -ErrorAction SilentlyContinue
    }
}

#---------[ Execution ]---------#
# Check if PowerShell execution is restricted
if ((Get-ExecutionPolicy) -eq 'Restricted') {
    Write-Output "Your current PowerShell Execution Policy is set to Restricted, which prevents scripts from running. Do you want to change it to RemoteSigned? (yes/no)"
    $response = Read-Host
    if ($response -eq 'yes') {
        Set-ExecutionPolicy RemoteSigned -Scope CurrentUser -Confirm:$false
    } else {
        Write-Output "The script cannot be run without changing the execution policy. Exiting..."
        exit
    }
}

# Check and run the script as admin if required
$adminSID = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
$adminGroup = $adminSID.Translate([System.Security.Principal.NTAccount])
$myWindowsID=[System.Security.Principal.WindowsIdentity]::GetCurrent()
$myWindowsPrincipal=new-object System.Security.Principal.WindowsPrincipal($myWindowsID)
$adminRole=[System.Security.Principal.WindowsBuiltInRole]::Administrator
if (! $myWindowsPrincipal.IsInRole($adminRole))
{
    Write-Output "Restarting Tiny11 image creator as admin in a new window, you can close this one."
    $newProcess = new-object System.Diagnostics.ProcessStartInfo "PowerShell";
    $newProcess.Arguments = $myInvocation.MyCommand.Definition;
    $newProcess.Verb = "runas";
    [System.Diagnostics.Process]::Start($newProcess);
    exit
}

# Start the transcript and prepare the window
Start-Transcript -Path "$PSScriptRoot\tiny11_$(get-date -f yyyyMMdd_HHmms).log"

$Host.UI.RawUI.WindowTitle = "Tiny11 image creator"
Clear-Host
Write-Output "Welcome to the tiny11 image creator! Release: 09-07-25"

$hostArchitecture = $Env:PROCESSOR_ARCHITECTURE
New-Item -ItemType Directory -Force -Path "$ScratchDisk\tiny11\sources" | Out-Null
do {
    if (-not $ISO) {
        $DriveLetter = Read-Host "Please enter the drive letter for the Windows 11 image"
    } else {
        $DriveLetter = $ISO
    }
    if ($DriveLetter -match '^[c-zC-Z]$') {
        $DriveLetter = $DriveLetter + ":"
        Write-Output "Drive letter set to $DriveLetter"
    } else {
        Write-Output "Invalid drive letter. Please enter a letter between C and Z."
    }
} while ($DriveLetter -notmatch '^[c-zC-Z]:$')

if ((Test-Path "$DriveLetter\sources\boot.wim") -eq $false -or (Test-Path "$DriveLetter\sources\install.wim") -eq $false) {
    if ((Test-Path "$DriveLetter\sources\install.esd") -eq $true) {
        Write-Output "Found install.esd, converting to install.wim..."
        Get-WindowsImage -ImagePath "$DriveLetter\sources\install.esd"
        $index = Read-Host "Please enter the image index"
        Write-Output ' '
        Write-Output 'Converting install.esd to install.wim. This may take a while...'
        Export-WindowsImage -SourceImagePath "$DriveLetter\sources\install.esd" -SourceIndex $index -DestinationImagePath "$ScratchDisk\tiny11\sources\install.wim" -Compressiontype Maximum -CheckIntegrity
    } else {
        Write-Output "Can't find Windows OS Installation files in the specified Drive Letter.."
        Write-Output "Please enter the correct DVD Drive Letter.."
        exit
    }
}

Write-Output "Copying Windows image..."
Copy-Item -Path "$DriveLetter\*" -Destination "$ScratchDisk\tiny11" -Recurse -Force | Out-Null
Set-ItemProperty -Path "$ScratchDisk\tiny11\sources\install.esd" -Name IsReadOnly -Value $false > $null 2>&1
Remove-Item "$ScratchDisk\tiny11\sources\install.esd" > $null 2>&1
Write-Output "Copy complete!"
Start-Sleep -Seconds 2
Clear-Host
Write-Output "Getting image information:"
$ImagesIndex = (Get-WindowsImage -ImagePath "$ScratchDisk\tiny11\sources\install.wim").ImageIndex
while ($ImagesIndex -notcontains $index) {
    Get-WindowsImage -ImagePath "$ScratchDisk\tiny11\sources\install.wim"
    $index = Read-Host "Please enter the image index"
}
Write-Output "Mounting Windows image. This may take a while."
$wimFilePath = "$ScratchDisk\tiny11\sources\install.wim"
& takeown "/F" $wimFilePath
& icacls $wimFilePath "/grant" "$($adminGroup.Value):(F)"
try {
    Set-ItemProperty -Path $wimFilePath -Name IsReadOnly -Value $false -ErrorAction Stop
} catch {
	Write-Error "$wimFilePath not found"
}
New-Item -ItemType Directory -Force -Path "$ScratchDisk\scratchdir" > $null
Mount-WindowsImage -ImagePath "$ScratchDisk\tiny11\sources\install.wim" -Index $index -Path "$ScratchDisk\scratchdir"

$imageIntl = & dism /English /Get-Intl "/Image:$($ScratchDisk)\scratchdir"
$languageLine = $imageIntl -split '\n' | Where-Object { $_ -match 'Default system UI language : ([a-zA-Z]{2}-[a-zA-Z]{2})' }

if ($languageLine) {
    $languageCode = $Matches[1]
    Write-Output "Default system UI language code: $languageCode"
} else {
    Write-Output "Default system UI language code not found."
}

$imageInfo = & 'dism' '/English' '/Get-WimInfo' "/wimFile:$($ScratchDisk)\tiny11\sources\install.wim" "/index:$index"
$lines = $imageInfo -split '\r?\n'

foreach ($line in $lines) {
    if ($line -like '*Architecture : *') {
        $architecture = $line -replace 'Architecture : ',''
        if ($architecture -eq 'x64') {
            $architecture = 'amd64'
        }
        Write-Output "Architecture: $architecture"
        break
    }
}

if (-not $architecture) {
    Write-Output "Architecture information not found."
}

Write-Output "Mounting complete! Performing removal of applications..."

$packages = & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Get-ProvisionedAppxPackages' |
    ForEach-Object {
        if ($_ -match 'PackageName : (.*)') {
            $matches[1]
        }
    }

$packagePrefixes = @(
    '7EE7776C.LinkedInforWindows',
    'ACGMediaPlayer',
    'ActiproSoftwareLLC',
    'AD2F1837.HP',
    'AdobeSystemsIncorporated.AdobePhotoshopExpress',
    'Amazon.com.Amazon',
    'AmazonVideo.PrimeVideo',
    'AppleInc.AppleMusicWin',
    'AppleInc.iTunes',
    'AppUp.IntelManagementandSecurityStatus',
    'Asphalt8',
    'AutodeskSketchBook',
    'BlipStudio',
    'BookingApp',
    'CaesarsSlots',
    'Clipchamp.Clipchamp',
    'COOKINGFEVER',
    'CyberLinkMediaSuite',
    'DellInc.Dell',
    'Disney',
    'DolbyLaboratories.DolbyAccess',
    'DolbyLaboratories.DolbyDigitalPlusDecoderOEM',
    'DrawboardPDF',
    'Duolingo',
    'E046963F.LenovoCompanion',
    'EclipseManager',
    'Facebook',
    'FarmVille2',
    'Fitbit',
    'Flipboard',
    'HiddenCity',
    'HULULLC.HULUPLUS',
    'iHeartRadio',
    'Instagram',
    'king.com.',
    'LenovoCompanyLimited.LenovoVantageService',
    'LiveWallpaper',
    'MarchofEmpires',
    'Microsoft.549981C3F5F10',
    'Microsoft.Advertising.Xaml',
    'Microsoft.ApplicationCompatibilityEnhancements',
    'Microsoft.BingNews',
    'Microsoft.BingSearch',
    'Microsoft.BingWeather',
    'Microsoft.Copilot',
    'Microsoft.Copilot365',
    'Microsoft.CrossDeviceExperienceHost',
    'Microsoft.Edge.GameAssist',
    'Microsoft.Flipgrid',
    'Microsoft.GamingApp',
    'Microsoft.GamingServices',
    'Microsoft.GetHelp',
    'Microsoft.Getstarted',
    'Microsoft.M365Companions',
    'Microsoft.Microsoft3DViewer',
    'Microsoft.MicrosoftCopilot',
    'Microsoft.MicrosoftEdgeDevToolsClient',
    'Microsoft.MicrosoftJournal',
    'Microsoft.MicrosoftOfficeHub',
    'Microsoft.MicrosoftPowerBIForWindows',
    'Microsoft.MicrosoftSolitaireCollection',
    'Microsoft.MicrosoftStickyNotes',
    'Microsoft.MicrosoftTeamsforSurfaceHub',
    'Microsoft.MixedReality.Portal',
    'Microsoft.MSPaint',
    'Microsoft.NetworkSpeedTest',
    'Microsoft.Office.Excel',
    'Microsoft.Office.OneNote',
    'Microsoft.Office.PowerPoint',
    'Microsoft.Office.Sway',
    'Microsoft.Office.Word',
    'Microsoft.OfficePushNotificationUtility',
    'Microsoft.OneDrive',
    'Microsoft.OutlookForWindows',
    'Microsoft.OutlookPWA',
    'Microsoft.Paint',
    'Microsoft.PCManager',
    'Microsoft.People',
    'Microsoft.PowerAutomateDesktop',
    'Microsoft.ScreenSketch',
    'Microsoft.SecHealthUI',
    'Microsoft.SkypeApp',
    'Microsoft.SkyDrive',
    'microsoft.microsoftskydrive',
    'Microsoft.StartExperiencesApp',
    'Microsoft.StorePurchaseApp',
    'Microsoft.Todos',
    'Microsoft.Wallet',
    'Microsoft.Whiteboard',
    'Microsoft.WidgetsPlatformRuntime',
    'Microsoft.Windows.Ai.Copilot.Provider',
    'Microsoft.Windows.AIHub',
    'Microsoft.Windows.Apprep.ChxApp',
    'Microsoft.Windows.AugLoop.CBS',
    'Microsoft.Windows.Copilot',
    'Microsoft.Windows.CrossDevice',
    'Microsoft.Windows.DevHome',
    'Microsoft.Windows.PeopleExperienceHost',
    'Microsoft.Windows.Photos',
    'Microsoft.Windows.SecHealthUI',
    'Microsoft.Windows.SecureAssessmentBrowser',
    'Microsoft.Windows.Teams',
    'Microsoft.Windows.VoiceAccess',
    'Microsoft.WindowsAlarms',
    'Microsoft.WindowsCalculator',
    'Microsoft.WindowsCamera',
    'microsoft.windowscommunicationsapps',
    'Microsoft.WindowsFeedbackHub',
    'Microsoft.WindowsMaps',
    'Microsoft.WindowsSoundRecorder',
    'Microsoft.WindowsStore',
    'Microsoft.WindowsTerminal',
    'Microsoft.Xbox.TCUI',
    'Microsoft.XboxApp',
    'Microsoft.XboxGameOverlay',
    'Microsoft.XboxGamingOverlay',
    'Microsoft.XboxIdentityProvider',
    'Microsoft.XboxSpeechToTextOverlay',
    'Microsoft.YourPhone',
    'Microsoft.ZuneMusic',
    'Microsoft.ZuneVideo',
    'MicrosoftCorporationII.Bing',
    'MicrosoftCorporationII.MailforSurfaceHub',
    'MicrosoftCorporationII.MicrosoftFamily',
    'MicrosoftCorporationII.QuickAssist',
    'MicrosoftTeams',
    'MicrosoftWindows.Client.AIX',
    'MicrosoftWindows.Client.Copilot',
    'MicrosoftWindows.Client.CoreAI',
    'MicrosoftWindows.Client.Photon',
    'MicrosoftWindows.Client.WebExperience',
    'MicrosoftWindows.CrossDevice',
    'MicrosoftWindows.UndockedDevKit',
    'MSCopilot',
    'MSTeams',
    'Netflix',
    'NYTCrossword',
    'OneCalendar',
    'Pandora',
    'PhototasticCollage',
    'PicsArt',
    'Plex',
    'PolarrPhotoEditor',
    'RoyalRevolt',
    'Shazam',
    'SlingTV',
    'SpotifyAB.SpotifyMusic',
    'TikTok',
    'TuneInRadio',
    'Twitter',
    'Viber',
    'WinZip',
    'Wunderlist',
    'XING'
)

$packagesToRemove = $packages | Where-Object {
    $packageName = $_
    ($packagePrefixes | Where-Object { $packageName -like "*$_*" } | Select-Object -First 1) -ne $null
}
foreach ($package in $packagesToRemove) {
    & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Remove-ProvisionedAppxPackage' "/PackageName:$package"
}

# -------------------------------------------------------------
# REMOVE SPECIFIC SYSTEM PACKAGES (PAYLOAD COMPONENTS)
# -------------------------------------------------------------
Write-Output "Removing Specific System Component Payloads (CrossDevice, Xbox, GameOverlay, GamingUI, CaptureService, AI/Recall/Copilot)..."
$systemPackages = & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Get-Packages' |
    ForEach-Object {
        if ($_ -match 'Package Identity : (.*(?:crossdevice-webcam|Xbox|GamingOverlay|GameOverlay|gaming-ui|captureservice|Recall|Copilot|Client\.AIX|Client\.Photon|Cortana).*)') {
            $matches[1].Trim()
        }
    }
foreach ($sysPkg in $systemPackages) {
    & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Remove-Package' "/PackageName:$sysPkg"
}

# -------------------------------------------------------------
# REMOVE OPTIONAL FEATURES & CAPABILITIES (TINY11 + FSOS-X R12H1)
# -------------------------------------------------------------
Write-Output "Removing Optional Capabilities & Features (XPS, WordPad, Steps Recorder, Math Recognizer, IE, ISE, WorkFolders)..."
$installedCaps = & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Get-Capabilities' |
    ForEach-Object {
        if ($_ -match 'Capability Identity : (.*(?:XPS\.Viewer|Microsoft\.Windows\.WordPad|App\.StepsRecorder|MathRecognizer|Browser\.InternetExplorer|Microsoft\.Windows\.PowerShell\.ISE).*)') {
            $matches[1].Trim()
        }
    }
foreach ($cap in $installedCaps) {
    & 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Remove-Capability' "/CapabilityName:$cap"
}
& 'dism' '/English' "/image:$($ScratchDisk)\scratchdir" '/Disable-Feature' '/FeatureName:WorkFolders-Client' '/Remove'

Write-Output "Cleaning up image component store (StartComponentCleanup /ResetBase)..."
& 'dism.exe' "/Image:$($ScratchDisk)\scratchdir" '/Cleanup-Image' '/StartComponentCleanup' '/ResetBase'
# -------------------------------------------------------------

# -------------------------------------------------------------
# FORCE DELETE WINSXS COMPONENT PAYLOADS & PHYSICAL FILES (WEBVIEW2, FIREWALL & MANUAL DRIVER/MSI PRESERVED)
# -------------------------------------------------------------
Write-Output "Removing Game Bar, Xbox, Edge (keeping WebView2), OneDrive, AI/Copilot, Accessibility, Windows Security/Defender, Windows Update & WinSxS Payloads..."

# 1. WinSxS Game Bar, CaptureService, XboxGamingOverlay, Defender & SecHealthUI Payloads
# (Note: wscapi.dll, amsi.dll, mpssvc/BFE firewall, and wuapi.dll WinSxS packages are intentionally preserved)
$winSxsPaths = @(
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-gaming-ui-gamebar-component*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*captureservice*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*xboxgamingoverlay*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-am-sigs*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-service*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-driver*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-nis*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-client*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-core*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*windows-defender-management*",
    "$ScratchDisk\scratchdir\Windows\WinSxS\*microsoft-windows-sechealthui*"
)

foreach ($path in $winSxsPaths) {
    $foundSxS = Get-Item -Path $path -ErrorAction SilentlyContinue
    foreach ($sxsFolder in $foundSxS) {
        Write-Output "Destroying WinSxS Payload: $($sxsFolder.Name)"
        & 'takeown' '/f' $sxsFolder.FullName '/r' '/d' 'Y' | Out-Null
        & 'icacls' $sxsFolder.FullName '/grant' "$($adminGroup.Value):(F)" '/t' '/c' '/q' | Out-Null
        Remove-Item -Path $sxsFolder.FullName -Recurse -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

# 2. Application, Defender/SecurityHealth, Windows Update Stack (UUS) & Residual Folders (EdgeWebView preserved)
$nukePaths = @(
    "$ScratchDisk\scratchdir\Program Files (x86)\Microsoft\Edge",
    "$ScratchDisk\scratchdir\Program Files (x86)\Microsoft\EdgeUpdate",
    "$ScratchDisk\scratchdir\Program Files (x86)\Microsoft\EdgeCore",
    "$ScratchDisk\scratchdir\Program Files\Microsoft\Edge",
    "$ScratchDisk\scratchdir\Program Files\Microsoft\EdgeUpdate",
    "$ScratchDisk\scratchdir\Program Files\Microsoft\EdgeCore",
    "$ScratchDisk\scratchdir\Program Files\Microsoft\Copilot",
    "$ScratchDisk\scratchdir\Program Files (x86)\Microsoft\Copilot",
    "$ScratchDisk\scratchdir\Program Files\Microsoft Copilot",
    "$ScratchDisk\scratchdir\Program Files (x86)\Microsoft Copilot",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.Copilot*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.Windows.Copilot*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\MicrosoftWindows.Client.Copilot*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\MicrosoftWindows.Client.AIX*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\MicrosoftWindows.Client.Photon*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.Windows.Ai.Copilot.Provider*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\MicrosoftWindows.CrossDevice*",
    "$ScratchDisk\scratchdir\Windows\SystemApps\MicrosoftWindows.CrossDevice*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.XboxGamingOverlay*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.XboxGameOverlay*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.GamingApp*",
    "$ScratchDisk\scratchdir\Windows\SystemApps\Microsoft.XboxGameCallableUI*",
    "$ScratchDisk\scratchdir\Program Files\Windows Defender",
    "$ScratchDisk\scratchdir\Program Files\Windows Defender Advanced Threat Protection",
    "$ScratchDisk\scratchdir\Program Files (x86)\Windows Defender",
    "$ScratchDisk\scratchdir\ProgramData\Microsoft\Windows Defender",
    "$ScratchDisk\scratchdir\ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.SecHealthUI*",
    "$ScratchDisk\scratchdir\Program Files\WindowsApps\Microsoft.Windows.SecHealthUI*",
    "$ScratchDisk\scratchdir\Windows\SystemApps\Microsoft.Windows.SecHealthUI*",
    "$ScratchDisk\scratchdir\Windows\SystemApps\Microsoft.Windows.Apprep.ChxApp*",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealth",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\wd",
    "$ScratchDisk\scratchdir\Windows\System32\WindowsPowerShell\v1.0\Modules\Defender",
    "$ScratchDisk\scratchdir\Windows\System32\WindowsPowerShell\v1.0\Modules\DefenderPerformance",
    "$ScratchDisk\scratchdir\Windows\UUS",
    "$ScratchDisk\scratchdir\Windows\SoftwareDistribution",
    "$ScratchDisk\scratchdir\Users\Default\AppData\Local\Microsoft\OneDrive",
    "$ScratchDisk\scratchdir\Users\Default\OneDrive",
    "$ScratchDisk\scratchdir\ProgramData\Microsoft OneDrive",
    "$ScratchDisk\scratchdir\OneDriveTemp",
    "$ScratchDisk\scratchdir\inetpub",
    "$ScratchDisk\scratchdir\PerfLogs"
)

foreach ($path in $nukePaths) {
    $foundFolders = Get-Item -Path $path -ErrorAction SilentlyContinue
    foreach ($folder in $foundFolders) {
        Write-Output "Force Deleting Folder: $($folder.FullName)"
        & 'takeown' '/f' $folder.FullName '/r' '/d' 'Y' | Out-Null
        & 'icacls' $folder.FullName '/grant' "$($adminGroup.Value):(F)" '/t' '/c' '/q' | Out-Null
        Remove-Item -Path $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

# 3. System Executables & Drivers (OneDrive, GameBar/Capture, Accessibility, Windows Security/Defender/WdBoot, Windows Update Payloads)
# Preserved: wscapi.dll, amsi.dll, mpssvc/bfe firewall, wuapi.dll, qmgr.dll, TrustedInstaller, msiexec, pnputil
$sysFiles = @(
    "$ScratchDisk\scratchdir\Windows\System32\OneDriveSetup.exe",
    "$ScratchDisk\scratchdir\Windows\SysWOW64\OneDriveSetup.exe",
    "$ScratchDisk\scratchdir\Windows\System32\bcastdvr.exe",
    "$ScratchDisk\scratchdir\Windows\System32\GameBarPresenceWriter.exe",
    "$ScratchDisk\scratchdir\Windows\System32\CaptureService.dll",
    "$ScratchDisk\scratchdir\Windows\System32\Narrator.exe",
    "$ScratchDisk\scratchdir\Windows\System32\Magnify.exe",
    "$ScratchDisk\scratchdir\Windows\System32\osk.exe",
    "$ScratchDisk\scratchdir\Windows\System32\VoiceAccess.exe",
    "$ScratchDisk\scratchdir\Windows\System32\LiveCaptions.exe",
    # Windows Security / Defender / SmartScreen / ELAM WdBoot / Sgrm
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthSystray.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthHost.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthService.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthAgent.dll",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthCore.dll",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthSSO.dll",
    "$ScratchDisk\scratchdir\Windows\System32\SecurityHealthUdk.dll",
    "$ScratchDisk\scratchdir\Windows\System32\smartscreen.exe",
    "$ScratchDisk\scratchdir\Windows\System32\smartscreenps.dll",
    "$ScratchDisk\scratchdir\Windows\System32\wscsvc.dll",
    "$ScratchDisk\scratchdir\Windows\System32\wscisvif.dll",
    "$ScratchDisk\scratchdir\Windows\System32\wscproxystub.dll",
    "$ScratchDisk\scratchdir\Windows\System32\SgrmBroker.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SgrmLpac.exe",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\WdBoot.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\WdFilter.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\WdNisDrv.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\MsSecCore.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\MsSecFlt.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\MsSecWfp.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\wtd.sys",
    "$ScratchDisk\scratchdir\Windows\System32\drivers\SgrmAgent.sys",
    "$ScratchDisk\scratchdir\Windows\ELAMBKUP\WdBoot.sys",
    # Windows Update / USO / WaaSMedic / Delivery Optimization / SIH Payloads
    "$ScratchDisk\scratchdir\Windows\System32\wuaueng.dll",
    "$ScratchDisk\scratchdir\Windows\System32\wuauclt.exe",
    "$ScratchDisk\scratchdir\Windows\System32\usoclient.exe",
    "$ScratchDisk\scratchdir\Windows\System32\usocoreworker.exe",
    "$ScratchDisk\scratchdir\Windows\System32\MoUsoCoreWorker.exe",
    "$ScratchDisk\scratchdir\Windows\System32\usosvc.dll",
    "$ScratchDisk\scratchdir\Windows\System32\WaaSMedicAgent.exe",
    "$ScratchDisk\scratchdir\Windows\System32\WaaSMedicSvc.dll",
    "$ScratchDisk\scratchdir\Windows\System32\WaaSMedicCapsule.dll",
    "$ScratchDisk\scratchdir\Windows\System32\WaaSMedicPS.dll",
    "$ScratchDisk\scratchdir\Windows\System32\WaaSAssessment.dll",
    "$ScratchDisk\scratchdir\Windows\System32\dosvc.dll",
    "$ScratchDisk\scratchdir\Windows\System32\uhssvc.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SIHClient.exe",
    "$ScratchDisk\scratchdir\Windows\System32\MusNotification.exe",
    "$ScratchDisk\scratchdir\Windows\System32\MusNotificationUx.exe",
    "$ScratchDisk\scratchdir\Windows\System32\MusNotifyIcon.exe",
    "$ScratchDisk\scratchdir\Windows\System32\UPFC.exe",
    "$ScratchDisk\scratchdir\Windows\System32\SedSvc.exe"
)

foreach ($target in $sysFiles) {
    if (Test-Path -LiteralPath $target) {
        Write-Output "Force Deleting File: $target"
        & 'takeown' '/f' $target | Out-Null
        & 'icacls' $target '/grant' "$($adminGroup.Value):(F)" '/q' | Out-Null
        Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

# 4. Clean Start Menu Shortcuts (OneDrive, Edge, Store, Accessibility, Windows Security) & Broken WindowsApps Stubs
$shortcutRoots = @(
    "$ScratchDisk\scratchdir\ProgramData\Microsoft\Windows\Start Menu",
    "$ScratchDisk\scratchdir\Users\Default\AppData\Roaming\Microsoft\Windows\Start Menu",
    "$ScratchDisk\scratchdir\Users\Default\AppData\Local\Microsoft\Windows\WinX",
    "$ScratchDisk\scratchdir\Users\Public\Desktop"
)
$shortcutPatterns = @(
    '*Microsoft Edge*', '*OneDrive*', '*Microsoft Store*', '*Windows Security*',
    '*Magnifier*', '*Narrator*', '*On-Screen Keyboard*', '*On Screen Keyboard*',
    '*Voice access*', '*Live captions*', '*Speech Recognition*'
)
foreach ($sRoot in $shortcutRoots) {
    if (Test-Path -LiteralPath $sRoot) {
        Get-ChildItem -LiteralPath $sRoot -Recurse -Force -File -ErrorAction SilentlyContinue | Where-Object {
            $itemName = $_.Name
            ($_.Extension -in @('.lnk', '.url', '.appref-ms')) -and
            (($shortcutPatterns | Where-Object { $itemName -like $_ } | Select-Object -First 1) -ne $null)
        } | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
        Get-ChildItem -LiteralPath $sRoot -Recurse -Force -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq 'Accessibility' } | ForEach-Object {
                if (-not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue)) {
                    Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
    }
}
foreach ($brokenStub in @('wordpad.exe', 'python.exe', 'python3.exe')) {
    $stubPath = "$ScratchDisk\scratchdir\Users\Default\AppData\Local\Microsoft\WindowsApps\$brokenStub"
    if (Test-Path -LiteralPath $stubPath) {
        Remove-Item -LiteralPath $stubPath -Force -ErrorAction SilentlyContinue
    }
}
Write-Output "Removal complete!"
Start-Sleep -Seconds 2
Clear-Host

# -------------------------------------------------------------
# REGISTRY TWEAKS
# -------------------------------------------------------------
Enable-TokenPrivileges
Write-Output "Loading registry..."
& 'reg' 'load' 'HKLM\zCOMPONENTS' "$ScratchDisk\scratchdir\Windows\System32\config\COMPONENTS" | Out-Null
& 'reg' 'load' 'HKLM\zDEFAULT' "$ScratchDisk\scratchdir\Windows\System32\config\default" | Out-Null
& 'reg' 'load' 'HKLM\zNTUSER' "$ScratchDisk\scratchdir\Users\Default\ntuser.dat" | Out-Null
& 'reg' 'load' 'HKLM\zSOFTWARE' "$ScratchDisk\scratchdir\Windows\System32\config\SOFTWARE" | Out-Null
& 'reg' 'load' 'HKLM\zSYSTEM' "$ScratchDisk\scratchdir\Windows\System32\config\SYSTEM" | Out-Null
Write-Output "Bypassing system requirements(on the system image):"
Set-RegistryValue 'HKLM\zDEFAULT\Control Panel\UnsupportedHardwareNotificationCache' 'SV1' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Control Panel\UnsupportedHardwareNotificationCache' 'SV2' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\UnsupportedHardwareNotificationCache' 'SV1' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\UnsupportedHardwareNotificationCache' 'SV2' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassCPUCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassRAMCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassSecureBootCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassStorageCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassTPMCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\MoSetup' 'AllowUpgradesWithUnsupportedTPMOrCPU' 'REG_DWORD' '1'
Write-Output "Disabling Sponsored Apps:"
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'OemPreInstalledAppsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'PreInstalledAppsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SilentInstalledAppsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'ContentDeliveryAllowed' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Start' 'ConfigureStartPins' 'REG_SZ' '{"pinnedList": [{}]}'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'FeatureManagementEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'PreInstalledAppsEverEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SoftLandingEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContentEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-310093Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-338388Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-338389Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-338393Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-353694Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SubscribedContent-353696Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SystemPaneSuggestionsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\PushToInstall' 'DisablePushToInstall' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\MRT' 'DontOfferThroughWUAU' 'REG_DWORD' '1'
Remove-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\Subscriptions'
Remove-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager\SuggestedApps'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableConsumerAccountStateContent' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableCloudOptimizedContent' 'REG_DWORD' '1'
Write-Output "Enabling Local Accounts on OOBE:"
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\OOBE' 'BypassNRO' 'REG_DWORD' '1'

Write-Output "Disabling Reserved Storage:"
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager' 'ShippedWithReserves' 'REG_DWORD' '0'
Write-Output "Disabling BitLocker Device Encryption"
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\BitLocker' 'PreventDeviceEncryption' 'REG_DWORD' '1'
Write-Output "Disabling Chat icon:"
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Windows Chat' 'ChatIcon' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarMn' 'REG_DWORD' '0'
Write-Output "Removing Edge related registries (preserving EdgeWebView2):"
Remove-RegistryValue "HKLM\zSOFTWARE\Microsoft\Edge"
Remove-RegistryValue "HKLM\zSOFTWARE\WOW6432Node\Microsoft\Edge"
Remove-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge"
Remove-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update"
Remove-RegistryValue "HKLM\zSOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge"
Remove-RegistryValue "HKLM\zSOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update"
Write-Output "Disabling OneDrive folder backup"
Set-RegistryValue "HKLM\zSOFTWARE\Policies\Microsoft\Windows\OneDrive" "DisableFileSyncNGSC" "REG_DWORD" "1"
Write-Output "Disabling Telemetry:"
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Input\TIPC' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 'REG_DWORD' '0'
Set-ServiceStartup -name 'dmwappushservice' -start 4
## Prevents installation of DevHome and Outlook
Write-Output "Prevents installation of DevHome and Outlook:"
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler_Oobe\OutlookUpdate' 'workCompleted' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler\OutlookUpdate' 'workCompleted' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Orchestrator\UScheduler\DevHomeUpdate' 'workCompleted' 'REG_DWORD' '1'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\OutlookUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler\OutlookUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\DevHomeUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler\DevHomeUpdate'
Write-Output "Disabling Copilot"
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Edge' 'HubsSidebarEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 'REG_DWORD' '1'
Write-Output "Prevents installation of Teams:"
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Teams' 'DisableInstallation' 'REG_DWORD' '1'
Write-Output "Prevent installation of New Outlook:"
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Windows Mail' 'PreventRun' 'REG_DWORD' '1'

# ==============================================================
# FSOS-X R12H1 (v12.1) PLAYBOOK TWEAKS START (100% OFFLINE ISO BUILD)
# Selected Profile:
# - Browser: None (Pure Offline ISO)
# - Strip: Remove Edge (keep WebView2), Bloatware, Xbox & Gamebar, Store, AI, OneDrive, Accessibility, Windows Security/Defender/SmartScreen/WdBoot, Windows Update Payloads
# - Privacy & Security: Harden Privacy Further, Disable Security Mitigations & Total Windows Security Removal (keep Firewall BFE/mpssvc & Hyper-V)
# - Power & Services: Disable Power Saving (Desktop), Total Windows Update & Auto Driver Updates Lockout, Disable Printing, Wi-Fi, Bluetooth, Location (keep Storage Sense)
# - Visuals & Shell: Disable Animations, Hide Windows Security & Windows Update in Settings (keep Light Theme, Transparency, Stock Wallpaper, Win11 Layout)
# - Extras (100% Offline): SetTimerResolution.exe (via HKLM Run) + FSOS AMD Gaming & Ultimate Performance Power Plans (offline hive inject)
# ==============================================================
Write-Output "Applying FSOS-X R12H1 (v12.1) Playbook Tweaks..."

# [1] Deprovisioned AppX Markers & Active Setup Cleanup (Prevent Re-provisioning)
$deprovisionedFamilies = @(
    '7EE7776C.LinkedInforWindows_w1wdnht996qgy',
    'Clipchamp.Clipchamp_yxz26nhyzhsrt',
    'Microsoft.549981C3F5F10_8wekyb3d8bbwe',
    'Microsoft.Advertising.Xaml_8wekyb3d8bbwe',
    'Microsoft.BingNews_8wekyb3d8bbwe',
    'Microsoft.BingSearch_8wekyb3d8bbwe',
    'Microsoft.BingWeather_8wekyb3d8bbwe',
    'Microsoft.Copilot_8wekyb3d8bbwe',
    'Microsoft.Copilot365_8wekyb3d8bbwe',
    'Microsoft.Flipgrid_8wekyb3d8bbwe',
    'Microsoft.GamingApp_8wekyb3d8bbwe',
    'Microsoft.GetHelp_8wekyb3d8bbwe',
    'Microsoft.Getstarted_8wekyb3d8bbwe',
    'Microsoft.MicrosoftCopilot_8wekyb3d8bbwe',
    'Microsoft.MicrosoftEdgeDevToolsClient_8wekyb3d8bbwe',
    'Microsoft.MicrosoftOfficeHub_8wekyb3d8bbwe',
    'Microsoft.MicrosoftPowerBIForWindows_8wekyb3d8bbwe',
    'Microsoft.MicrosoftSolitaireCollection_8wekyb3d8bbwe',
    'Microsoft.MicrosoftStickyNotes_8wekyb3d8bbwe',
    'Microsoft.MicrosoftTeamsforSurfaceHub_8wekyb3d8bbwe',
    'Microsoft.MixedReality.Portal_8wekyb3d8bbwe',
    'Microsoft.MSPaint_8wekyb3d8bbwe',
    'Microsoft.Office.Excel_8wekyb3d8bbwe',
    'Microsoft.Office.PowerPoint_8wekyb3d8bbwe',
    'Microsoft.Office.Word_8wekyb3d8bbwe',
    'Microsoft.OneDrive_8wekyb3d8bbwe',
    'Microsoft.OutlookForWindows_8wekyb3d8bbwe',
    'Microsoft.OutlookPWA_8wekyb3d8bbwe',
    'Microsoft.People_8wekyb3d8bbwe',
    'Microsoft.PowerAutomateDesktop_8wekyb3d8bbwe',
    'Microsoft.SkypeApp_kzf8qxf38zg5c',
    'Microsoft.SkyDrive_8wekyb3d8bbwe',
    'microsoft.microsoftskydrive_8wekyb3d8bbwe',
    'Microsoft.StorePurchaseApp_8wekyb3d8bbwe',
    'Microsoft.SecHealthUI_8wekyb3d8bbwe',
    'Microsoft.Todos_8wekyb3d8bbwe',
    'Microsoft.WidgetsPlatformRuntime_8wekyb3d8bbwe',
    'Microsoft.Windows.Ai.Copilot.Provider_cw5n1h2txyewy',
    'Microsoft.Windows.Apprep.ChxApp_cw5n1h2txyewy',
    'Microsoft.Windows.Copilot_cw5n1h2txyewy',
    'Microsoft.Windows.DevHome_8wekyb3d8bbwe',
    'Microsoft.Windows.SecHealthUI_cw5n1h2txyewy',
    'Microsoft.WindowsAlarms_8wekyb3d8bbwe',
    'Microsoft.WindowsFeedbackHub_8wekyb3d8bbwe',
    'Microsoft.WindowsMaps_8wekyb3d8bbwe',
    'Microsoft.WindowsStore_8wekyb3d8bbwe',
    'Microsoft.Xbox.TCUI_8wekyb3d8bbwe',
    'Microsoft.XboxApp_8wekyb3d8bbwe',
    'Microsoft.XboxGameCallableUI_cw5n1h2txyewy',
    'Microsoft.XboxGamingOverlay_8wekyb3d8bbwe',
    'Microsoft.XboxIdentityProvider_8wekyb3d8bbwe',
    'Microsoft.XboxSpeechToTextOverlay_8wekyb3d8bbwe',
    'Microsoft.YourPhone_8wekyb3d8bbwe',
    'Microsoft.ZuneMusic_8wekyb3d8bbwe',
    'Microsoft.ZuneVideo_8wekyb3d8bbwe',
    'MicrosoftCorporationII.MailforSurfaceHub_8wekyb3d8bbwe',
    'MicrosoftCorporationII.MicrosoftFamily_8wekyb3d8bbwe',
    'MicrosoftCorporationII.QuickAssist_8wekyb3d8bbwe',
    'MicrosoftWindows.Client.AIX_cw5n1h2txyewy',
    'MicrosoftWindows.Client.Copilot_cw5n1h2txyewy',
    'MicrosoftWindows.Client.WebExperience_cw5n1h2txyewy',
    'MicrosoftWindows.CrossDevice_cw5n1h2txyewy',
    'MSCopilot_8wekyb3d8bbwe'
)
foreach ($fam in $deprovisionedFamilies) {
    Add-RegistryKey "HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Deprovisioned\$fam"
}
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\EndOfLife'

foreach ($asRoot in @(
    'HKLM\zSOFTWARE\Microsoft\Active Setup\Installed Components',
    'HKLM\zSOFTWARE\WOW6432Node\Microsoft\Active Setup\Installed Components'
)) {
    & 'reg' 'query' $asRoot '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        foreach ($asKey in (& 'reg' 'query' $asRoot 2>$null | Where-Object { $_ -match '^HKEY_LOCAL_MACHINE\\' })) {
            $normKey = $asKey.Trim() -replace '^HKEY_LOCAL_MACHINE\\', 'HKLM\'
            $asDump = (& 'reg' 'query' $normKey 2>$null) -join "`n"
            if ($asDump -match 'MicrosoftEdge|Microsoft Edge|Edge Update|msedge|OneDrive') {
                Remove-RegistryProperty $normKey 'StubPath'
            }
        }
    }
}

# [2] Total Windows Update, Delivery Optimization & Auto Driver Updates Lockout (100% Disabled)
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'FlightSettingsMaxPauseDays' 'REG_DWORD' '3650'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseFeatureUpdatesStartTime' 'REG_SZ' '2025-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseFeatureUpdatesEndTime' 'REG_SZ' '2033-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseQualityUpdatesStartTime' 'REG_SZ' '2025-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseQualityUpdatesEndTime' 'REG_SZ' '2033-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseUpdatesStartTime' 'REG_SZ' '2025-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'PauseUpdatesExpiryTime' 'REG_SZ' '2033-01-01T00:00:00Z'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'HideMCTLink' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'TrayIconVisibility' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'RestartNotificationsAllowed2' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe' 'BlockedOobeUpdaters' 'REG_SZ' '["MS_Outlook","MS_Copilot","MS_CopilotUpdate","MS_WindowsCopilot","MS_WindowsAIX","MS_WindowsPhoton","MS_DevHome"]'

Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DoNotConnectToWindowsUpdateInternetLocations' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DisableWindowsUpdateAccess' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'SetDisableUXWUAccess' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DisableDualScan' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DisableOSUpgrade' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'UpdateNotificationLevel' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'SetUpdateNotificationLevel' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'SetAllowOptionalContent' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'AllowOptionalContent' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'AUPowerManagement' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DeferFeatureUpdates' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'DeferFeatureUpdatesPeriodInDays' 'REG_DWORD' '365'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ManagePreviewBuilds' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ManagePreviewBuildsPolicyValue' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'TargetReleaseVersion' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAutoUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'AUOptions' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'AutoInstallMinorUpdates' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'AllowMUUpdateService' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'UseWUServer' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAUAsDefaultShutdownOption' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAUAsDefaultShutdownOption' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' 'NoAutoRebootWithLoggedOnUsers' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoWindowsUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoWindowsUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoWindowsUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\WindowsUpdate' 'DisableWindowsUpdateAccess' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Policies\WindowsUpdate' 'DisableWindowsUpdateAccess' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 'REG_DWORD' '100'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config' 'DODownloadMode' 'REG_DWORD' '100'

# Disable Auto Driver Updates & Device Metadata Downloads (manual driver .exe/.inf install preserved)
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'SearchOrderConfig' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'DontSearchWindowsUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'DriverUpdateWizardWuSearchEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DriverSearching' 'DontSearchWindowsUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DriverSearching' 'SearchOrderConfig' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Device Metadata' 'PreventDeviceMetadataFromNetwork' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'ExcludeWUDriversInQualityUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\UX\Settings' 'ExcludeWUDriversInQualityUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Update' 'ExcludeWUDriversInQualityUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Update' 'AllowAutoUpdate' 'REG_DWORD' '5'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Update' 'AllowUpdateService' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\Update' 'ExcludeWUDriversInQualityUpdate' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\Update\ExcludeWUDriversInQualityUpdate' 'value' 'REG_DWORD' '1'

# [3] Remove Edge (Preserving WebView2), Store, OneDrive, Teams, AI & Xbox Policies
# EdgeUpdate: block Edge browser reinstall while allowing WebView2 ({F3017226-FE2A-4295-8BDF-00C3A9A7E4C5})
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'InstallDefault' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'UpdateDefault' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Install{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Update{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Install{65C35B14-6C1D-4122-AC46-7148CC9D6497}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Update{65C35B14-6C1D-4122-AC46-7148CC9D6497}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Update{2CD8A007-E189-409D-A2C8-9AF4EF3C72AA}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Update{0D50BFEC-CD6A-4F9A-964C-C7416E3ACB10}' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Install{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'Update{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'DoNotUpdateToEdgeWithChromium' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EdgeUpdate' 'CreateDesktopShortcutDefault' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\EdgeUpdate' 'DoNotUpdateToEdgeWithChromium' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\EdgeUpdate' 'IsEdgeStableUninstalled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\WOW6432Node\Microsoft\EdgeUpdate' 'IsEdgeStableUninstalled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\MicrosoftEdge\Main' 'AllowPrelaunch' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\OEM\MicrosoftEdge' 'AutoLaunchOnLogonBehavior' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'DisableEdgeDesktopShortcutCreation' 'REG_DWORD' '1'

# Remove Store policies & Hide Windows Security + Windows Update in Settings
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\PushNotifications' 'NoCloudApplicationNotification' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\WindowsStore' 'RemoveWindowsStore' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\WindowsStore' 'DisableOSUpgrade' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\WindowsStore' 'AutoDownload' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WindowsStore\WindowsUpdate' 'AutoDownload' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibility' 'REG_SZ' 'hide:maps;maps-downloadmaps;windowsinsider;windowsdefender;windowsupdate;windowsupdate-action;windowsupdate-options;windowsupdate-activehours;windowsupdate-restartoptions;windowsupdate-history;windowsupdate-optionalupdates;windowsupdate-seekerondemand;delivery-optimization'

# Remove OneDrive Explorer Pin & Run hooks (remove-onedrive)
Remove-RegistryProperty 'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDriveSetup'
Remove-RegistryProperty 'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDrive'
Remove-RegistryProperty 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDriveSetup'
Remove-RegistryProperty 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDrive'
Remove-RegistryProperty 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\RunOnce' 'OneDriveSetup'
Remove-RegistryProperty 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\RunOnce' 'OneDrive'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}'
Remove-RegistryValue 'HKLM\zSOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\WOW6432Node\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Classes\Wow6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Classes\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Classes\Wow6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' 'System.IsPinnedToNameSpaceTree' 'REG_DWORD' '0'

# Remove Bloat / Teams / MeetNow (remove-bloat)
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Office\16.0\Teams' 'PreventInstallationFromMsi' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Office\16.0\common\officeupdate' 'preventteamsinstall' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Office\Teams' 'PreventInstallationFromMsi' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Office\Outlook\Addins\TeamsAddin.FastConnect' 'LoadBehavior' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\WOW6432Node\Microsoft\Office\Outlook\Addins\TeamsAddin.FastConnect' 'LoadBehavior' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Office\Outlook\Addins\TeamsAddin.FastConnect' 'LoadBehavior' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\SOFTWARE\Microsoft\Office\Outlook\Addins\TeamsAddin.FastConnect' 'LoadBehavior' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'HideSCAMeetNow' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'HideSCAMeetNow' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zDEFAULT\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'HideSCAMeetNow' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Communications' 'ConfigureChatAutoInstall' 'REG_DWORD' '0'

# Remove AI: Copilot, Recall, Cortana & Notepad AI (remove-ai)
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'DisableAIDataAnalysis' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\WindowsAI' 'TurnOffWindowsCopilot' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\WindowsAI' 'DisableAIDataAnalysis' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'DisableCopilotAI' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'DisableAIDataAnalysis' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\WindowsNotepad' 'DisableAIFeatures' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\WindowsNotepad' 'DisableWritingTools' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\WindowsNotepad' 'DisableAIFeaturesInNotepad' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Office\16.0\Common\OfficeUpdate' 'preventcopilotinstall' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\Shell\Copilot\BingChat' 'IsUserEligible' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Windows\Shell\Copilot\BingChat' 'IsUserEligible' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings' 'AutoOpenCopilotLargeScreens' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings' 'AutoOpenCopilotLargeScreens' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowCortanaButton' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Search' 'CanCortanaBeEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'CortanaEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Search' 'CortanaConsent' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'CortanaEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Search' 'CortanaInAmbientMode' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\Experience\AllowCortana' 'value' 'REG_DWORD' '0'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\CopilotUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler\CopilotUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\MicrosoftWindowsClientAIXUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler\MicrosoftWindowsClientAIXUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler_Oobe\MicrosoftWindowsClientCopilotUpdate'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsUpdate\Orchestrator\UScheduler\MicrosoftWindowsClientCopilotUpdate'

# Remove Xbox & Game Bar + Silent Kill URL Protocols (remove-xbox)
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\System\GameConfigStore' 'GameDVR_Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\System\GameConfigStore' 'GameDVR_Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'CursorCaptureEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AudioCaptureEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'MicrophoneCaptureEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\GameBar' 'ShowStartupPanel' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\GameBar' 'GamePanelStartupTipIndex' 'REG_DWORD' '3'

Write-Output "Nullifying ms-gamebar, ms-gamebarservices & ms-gamingoverlay URL Protocols..."
foreach ($proto in @('ms-gamebar', 'ms-gamebarservices', 'ms-gamingoverlay')) {
    Set-RegistryDefaultValue "HKLM\zSOFTWARE\Classes\$proto" 'REG_SZ' "URL:$proto"
    Set-RegistryValue "HKLM\zSOFTWARE\Classes\$proto" 'URL Protocol' 'REG_SZ' ''
    Set-RegistryValue "HKLM\zSOFTWARE\Classes\$proto" 'NoOpenWith' 'REG_SZ' ''
    Set-RegistryDefaultValue "HKLM\zSOFTWARE\Classes\$proto\shell\open\command" 'REG_SZ' '"C:\Windows\System32\systray.exe"'
}

# [4] Disable Security Mitigations (Spectre/Meltdown, VBS/Core Isolation, IOMMU — Firewall BFE/mpssvc & Hyper-V preserved)
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\Memory Management' 'FeatureSettingsOverride' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\Memory Management' 'FeatureSettingsOverrideMask' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\GraphicsDrivers' 'IOMMUFlags' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\CI\Config' 'VulnerableDriverBlocklistEnable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard' 'EnableVirtualizationBasedSecurity' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard' 'HyperVVirtualizationBasedSecurityOptout' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard' 'RequirePlatformSecurityFeatures' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard' 'LsaCfgFlags' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard' 'ConfigureSystemGuardLaunch' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'WasEnabledBy' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard\Scenarios\CredentialGuard' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\DeviceGuard\Scenarios\SystemGuard' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Lsa' 'LsaCfgFlags' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard' 'EnableVirtualizationBasedSecurity' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard' 'RequirePlatformSecurityFeatures' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard' 'LsaCfgFlags' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard' 'HypervisorEnforcedCodeIntegrity' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\DeviceGuard\Scenarios\CredentialGuard' 'Enabled' 'REG_DWORD' '0'
# Offline System Process Mitigations & SEHOP Off (CFG preserved at system default)
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'DisableExceptionChainValidation' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'MitigationOptions' 'REG_BINARY' '000222022200220000000000000000000000000000000000'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'MitigationAuditOptions' 'REG_BINARY' '000000000000000000000000000000000000000000000000'

# [4b] Total Windows Security, Defender, Tamper Protection, SmartScreen, WTDS, AMSI Provider & Context Menu Removal
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'DisableAntiSpyware' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'DisableAntiVirus' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'DisableRoutinelyTakingAction' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'ServiceKeepAlive' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'AllowFastServiceStartup' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender' 'PUAProtection' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableRealtimeMonitoring' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableBehaviorMonitoring' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableOnAccessProtection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableScanOnRealtimeEnable' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableIOAVProtection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection' 'DisableScriptScanning' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Spynet' 'SpyNetReporting' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Spynet' 'SubmitSamplesConsent' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Spynet' 'DisableBlockAtFirstSeen' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\MpEngine' 'MpEnablePus' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Reporting' 'DisableEnhancedNotifications' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\Reporting' 'DisableGenericRePorts' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender\SmartScreen' 'ConfigureAppInstallControlEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications' 'DisableNotifications' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender Security Center\Notifications' 'DisableEnhancedNotifications' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows Defender Security Center\Systray' 'HideSystray' 'REG_DWORD' '1'

# Disable Tamper Protection & core Defender runtime flags inside protected zSOFTWARE\Microsoft\Windows Defender
Grant-OfflineRegTreeOwnership -baseSubKey 'zSOFTWARE\Microsoft\Windows Defender'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows Defender' 'DisableAntiSpyware' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows Defender' 'DisableAntiVirus' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows Defender\Features' 'TamperProtection' 'REG_DWORD' '0'

# Remove SecurityHealth / Defender autostart, systray & ETW autologgers
Remove-RegistryProperty 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'SecurityHealth'
Remove-RegistryProperty 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'WindowsDefender'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' 'SecurityHealth' 'REG_BINARY' '030000000000000000000000'
Set-RegistryValue 'HKLM\zDEFAULT\SOFTWARE\Microsoft\Windows\CurrentVersion\Notifications\Settings\Windows.SystemToast.SecurityAndMaintenance' 'Enabled' 'REG_DWORD' '0'
foreach ($defLogger in @('DefenderApiLogger', 'DefenderAuditLogger')) {
    $logKey = "HKLM\zSYSTEM\ControlSet001\Control\WMI\Autologger\$defLogger"
    & 'reg' 'query' $logKey '/ve' >$null 2>&1
    if ($LASTEXITCODE -eq 0) {
        Set-RegistryValue $logKey 'Start' 'REG_DWORD' '0'
    }
}

# Disable SmartScreen, WTDS Phishing Protection & Attachment AV Scan across machine and user hives
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'SmartScreenEnabled' 'REG_SZ' 'Off'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'EnableSmartScreen' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WTDS\Components' 'ServiceEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WTDS\Components' 'NotifyMalicious' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WTDS\Components' 'NotifyPasswordReuse' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Attachments' 'ScanWithAntiVirus' 'REG_DWORD' '1'
foreach ($secHive in @('HKLM\zNTUSER', 'HKLM\zDEFAULT')) {
    Set-RegistryValue "$secHive\SOFTWARE\Microsoft\Windows\CurrentVersion\AppHost" 'EnableWebContentEvaluation' 'REG_DWORD' '0'
    Set-RegistryValue "$secHive\SOFTWARE\Microsoft\Windows\CurrentVersion\AppHost" 'PreventOverride' 'REG_DWORD' '0'
    Set-RegistryValue "$secHive\SOFTWARE\Microsoft\Edge" 'SmartScreenEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$secHive\Software\Microsoft\Windows\CurrentVersion\Policies\Attachments" 'SaveZoneInformation' 'REG_DWORD' '1'
    Set-RegistryValue "$secHive\Software\Microsoft\Windows\CurrentVersion\Policies\Attachments" 'ScanWithAntiVirus' 'REG_DWORD' '1'
    Set-RegistryValue "$secHive\Software\Microsoft\Windows\CurrentVersion\Policies\Associations" 'DefaultFileTypeRisk' 'REG_DWORD' '6152'
}

# Remove Defender AMSI provider (keeps amsi.dll intact for PowerShell/.NET), windowsdefender: protocol & "Scan with Defender" shell menu
Remove-OfflineRegTree -subKey 'zSOFTWARE\Microsoft\AMSI\Providers\{2781761E-28E0-4109-99FE-B9D127C57AFE}'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\windowsdefender'
Remove-RegistryValue 'HKLM\zNTUSER\Software\Classes\windowsdefender'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\PackageRepository\Extensions\windows.protocol\windowsdefender'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\PackageRepository\Extensions\windows.protocol\windowsdefenderlink'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\*\shellex\ContextMenuHandlers\EPP'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\Directory\shellex\ContextMenuHandlers\EPP'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\Drive\shellex\ContextMenuHandlers\EPP'
Remove-OfflineRegTree -subKey 'zSOFTWARE\Classes\CLSID\{09A47860-11B0-4DA5-AFA5-26D86198A780}'

# [5] Phase 4 Gaming, Latency, Input Queue, 1:1 Mouse Curve & Power Saving Off (Desktop)
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control' 'SvcHostSplitThresholdInKB' 'REG_DWORD' '4294967295'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control' 'WaitToKillServiceTimeout' 'REG_SZ' '2000'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\AppCompat' 'AllowTelemetry' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\FTH' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\Memory Management' 'DisablePagingExecutive' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'GlobalTimerResolutionRequests' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'SerializeTimerExpiration' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'EnableWerUserReporting' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\kernel' 'PowerOffFrozenProcessors' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Session Manager\Power' 'HiberbootEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\FileSystem' 'NtfsDisableLastAccessUpdate' 'REG_DWORD' '2147483649'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\FileSystem' 'NtfsDisable8dot3NameCreation' 'REG_DWORD' '1'

# Disable Superfetch Event Channels & Lower Background Process Priorities
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\Microsoft-Windows-Superfetch/StoreLog' 'Enable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\Microsoft-Windows-Superfetch/Main' 'Enable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\Microsoft-Windows-Superfetch/PfApLog' 'Enable' 'REG_DWORD' '0'
foreach ($bgExe in @('fontdrvhost.exe', 'sppsvc.exe', 'sihost.exe')) {
    Set-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$bgExe\PerfOptions" 'CpuPriorityClass' 'REG_DWORD' '1'
    Set-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$bgExe\PerfOptions" 'IoPriority' 'REG_DWORD' '0'
}

# Network, Multimedia, Audio Ducking & GPU TDR / Stock FSO
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\Tcpip\Parameters' 'MaxUserPort' 'REG_DWORD' '65534'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\AFD\Parameters' 'DynamicSendBufferDisable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\AFD\Parameters' 'FastSendDatagramThreshold' 'REG_DWORD' '1500'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\LanmanWorkstation\Parameters' 'DisableBandwidthThrottling' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\NDIS\Parameters' 'EnableNicAutoPowerSaverInSleepStudy' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' 'REG_DWORD' '10'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Multimedia\Audio' 'UserDuckingPreference' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Multimedia\Audio' 'UserDuckingPreference' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\GraphicsDrivers' 'TdrDelay' 'REG_DWORD' '10'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\GraphicsDrivers' 'TdrDdiDelay' 'REG_DWORD' '10'
Remove-RegistryProperty 'HKLM\zSYSTEM\ControlSet001\Control\GraphicsDrivers' 'DisableOverlays'
foreach ($hive in @('HKLM\zNTUSER', 'HKLM\zDEFAULT')) {
    Set-RegistryValue "$hive\System\GameConfigStore" 'GameDVR_FSEBehaviorMode' 'REG_DWORD' '2'
    Set-RegistryValue "$hive\System\GameConfigStore" 'GameDVR_DXGIHonorFSEWindowsCompatible' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\System\GameConfigStore" 'GameDVR_HonorUserFSEBehaviorMode' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\System\GameConfigStore" 'GameDVR_EFSEFeatureFlags' 'REG_DWORD' '0'
    Remove-RegistryProperty "$hive\System\GameConfigStore" 'GameDVR_FSEBehavior'
}

# CPU & USB PowerSettings Unhide, Offline Power Plans (FSOS AMD Gaming + Ultimate Performance) & Power Saving Off
foreach ($subGuid in @('ea062031-0e34-4ff1-9b6d-eb1059334028', '5d76a2ca-e8c0-402f-a133-2158492d58ad', '2430ab6f-a520-44a2-9601-f7f23b5134b1', '0cc5b647-c1df-4637-891a-dec35c318583')) {
    Set-RegistryValue "HKLM\zSYSTEM\ControlSet001\Control\Power\PowerSettings\54533251-82be-4824-96c1-47b60b740d00\$subGuid" 'Attributes' 'REG_DWORD' '0'
}
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power\PowerSettings\2a737441-1930-4402-8d77-b2bebba308a3\48e6b7a6-50f5-4782-a5d4-53bb8f07e226' 'Attributes' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'HibernateEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'HibernateEnabledDefault' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'SleepStudyDisabled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'CoalescingFlushInterval' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'EnergyEstimationEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'CoalescingTimerInterval' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Power' 'DeepIoCoalescingEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\stornvme\Parameters\Device' 'DisableDSTThrottle' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\stornvme\Parameters\Device' 'IdlePowerMode' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\EnergyRecommendations\Settings\EnergyRecommendations' 'ShowRecommendations' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Energy\EnergySaverState' 'EnergySaverState' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\Security\EnergySaver' 'EnergyRecommendations' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Windows\Security\EnergySaver' 'EnergyRecommendations' 'REG_DWORD' '0'

# Inject FSOS AMD Gaming Power Plan (power-amd.pow) & Activate Ultimate Performance 100% Offline
$powerSchemesKey        = 'HKLM\zSYSTEM\ControlSet001\Control\Power\User\PowerSchemes'
$defaultPowerSchemesKey = 'HKLM\zSYSTEM\ControlSet001\Control\Power\User\Default\PowerSchemes'
$amdPowerGuid           = 'e4c7a13f-5b9d-42a0-9e61-3a3f620460bc'
$ultimatePowerGuid      = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
$highPerfPowerGuid      = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

$sourcePowFile = "$PSScriptRoot\FSOS\power-amd.pow"
if (Test-Path -LiteralPath $sourcePowFile) {
    $tempPowHive = "$ScratchDisk\power-amd-offline.tmp.pow"
    Copy-Item -LiteralPath $sourcePowFile -Destination $tempPowHive -Force
    & 'reg' 'load' 'HKLM\zPOW' $tempPowHive 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        & 'reg' 'copy' 'HKLM\zPOW' "$powerSchemesKey\$amdPowerGuid" '/s' '/f' 2>$null | Out-Null
        Set-RegistryValue "$powerSchemesKey\$amdPowerGuid" 'FriendlyName' 'REG_EXPAND_SZ' 'FSOS AMD Gaming'
        Set-RegistryValue "$powerSchemesKey\$amdPowerGuid" 'Description' 'REG_EXPAND_SZ' 'FrameSync Labs AMD gaming power profile'
        Dismount-RegistryHive 'HKLM\zPOW'
        Write-Output "Injected FSOS AMD Gaming power plan offline into SYSTEM hive."
    }
    Remove-Item -Path "$tempPowHive*" -Force -ErrorAction SilentlyContinue
}

& 'reg' 'query' "$powerSchemesKey\$ultimatePowerGuid" '/ve' >$null 2>&1
$hasUltUser = ($LASTEXITCODE -eq 0)
& 'reg' 'query' "$defaultPowerSchemesKey\$ultimatePowerGuid" '/ve' >$null 2>&1
$hasUltDefault = ($LASTEXITCODE -eq 0)
if ((-not $hasUltUser) -and $hasUltDefault) {
    & 'reg' 'copy' "$defaultPowerSchemesKey\$ultimatePowerGuid" "$powerSchemesKey\$ultimatePowerGuid" '/s' '/f' 2>$null | Out-Null
    & 'reg' 'query' "$powerSchemesKey\$ultimatePowerGuid" '/ve' >$null 2>&1
    $hasUltUser = ($LASTEXITCODE -eq 0)
}
if ($hasUltUser) {
    Set-RegistryValue $powerSchemesKey 'ActivePowerScheme' 'REG_SZ' $ultimatePowerGuid
    Set-RegistryValue $defaultPowerSchemesKey 'ActivePowerScheme' 'REG_SZ' $ultimatePowerGuid
    Write-Output "Activated Ultimate Performance power scheme offline."
} else {
    Set-RegistryValue $powerSchemesKey 'ActivePowerScheme' 'REG_SZ' $highPerfPowerGuid
    Set-RegistryValue $defaultPowerSchemesKey 'ActivePowerScheme' 'REG_SZ' $highPerfPowerGuid
    Write-Output "Activated High Performance power scheme offline."
}

# Disable USB Selective Suspend (AC=0, DC=0) across all offline Power Schemes
foreach ($schemeBase in @($powerSchemesKey, $defaultPowerSchemesKey)) {
    foreach ($sGuid in @($ultimatePowerGuid, $highPerfPowerGuid, '381b4222-f694-41f0-9685-ff5bb260df2e', $amdPowerGuid)) {
        & 'reg' 'query' "$schemeBase\$sGuid" '/ve' >$null 2>&1
        if ($LASTEXITCODE -eq 0) {
            $usbSubKey = "$schemeBase\$sGuid\2a737441-1930-4402-8d77-b2bebba308a3\48e6b7a6-50f5-4782-a5d4-53bb8f07e226"
            Set-RegistryValue $usbSubKey 'ACSettingIndex' 'REG_DWORD' '0'
            Set-RegistryValue $usbSubKey 'DCSettingIndex' 'REG_DWORD' '0'
        }
    }
}

# Stage SetTimerResolution.exe (0.5ms) Offline & Register Auto-Start via HKLM Run
$timerSourceExe = "$PSScriptRoot\FSOS\SetTimerResolution.exe"
if (Test-Path -LiteralPath $timerSourceExe) {
    $wimTimerDir = "$ScratchDisk\scratchdir\Windows\FSOS\Tools"
    New-Item -ItemType Directory -Path $wimTimerDir -Force | Out-Null
    Copy-Item -LiteralPath $timerSourceExe -Destination "$wimTimerDir\SetTimerResolution.exe" -Force
    Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'FSOSTimerResolution' 'REG_SZ' '"C:\Windows\FSOS\Tools\SetTimerResolution.exe" --resolution 5000 --no-console'
    Write-Output "Embedded SetTimerResolution.exe (0.5ms) offline via HKLM Run."
}

# R12H1 Input Queue (100), Win32PrioritySeparation (2) & 1:1 Linear Mouse Curve
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\mouclass\Parameters' 'MouseDataQueueSize' 'REG_DWORD' '100'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' 'REG_DWORD' '100'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\PriorityControl' 'Win32PrioritySeparation' 'REG_DWORD' '2'
foreach ($hive in @('HKLM\zNTUSER', 'HKLM\zDEFAULT')) {
    Set-RegistryValue "$hive\Control Panel\Mouse" 'DoubleClickSpeed' 'REG_SZ' '480'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'MouseSpeed' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'MouseThreshold1' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'MouseThreshold2' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'MouseTrails' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'MouseAccel' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'Beep' 'REG_SZ' 'No'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'SnapToDefaultButton' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'ActiveWindowTracking' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'SmoothMouseXCurve' 'REG_BINARY' '0000000000000000c0cc0c0000000000809919000000000040662600000000000033330000000000'
    Set-RegistryValue "$hive\Control Panel\Mouse" 'SmoothMouseYCurve' 'REG_BINARY' '0000000000000000000038000000000000007000000000000000a800000000000000e00000000000'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'MenuShowDelay' 'REG_SZ' '1'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'ScreenSaveActive' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'ScreenSaveTimeOut' 'REG_SZ' '0'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'JPEGImportQuality' 'REG_DWORD' '100'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'WaitToKillAppTimeOut' 'REG_SZ' '2000'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'HungAppTimeout' 'REG_SZ' '2000'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'AutoEndTasks' 'REG_SZ' '1'
    Set-RegistryValue "$hive\Control Panel\Desktop" 'FontSmoothing' 'REG_SZ' '2'
    Remove-RegistryProperty "$hive\Control Panel\Desktop" 'SCRNSAVE.EXE'
}
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Sound' 'Beep' 'REG_SZ' 'no'

# [6] Disable Animations while Preserving ClearType, Thumbnails, Light Mode & Transparency (fs-noanimations)
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Desktop' 'UserPreferencesMask' 'REG_BINARY' '9032038010000000'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Desktop' 'DragFullWindows' 'REG_SZ' '1'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Desktop\WindowMetrics' 'MinAnimate' 'REG_SZ' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Personalization\Desktop Slideshow' 'AnimationDuration' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\DWM' 'AlwaysHibernateThumbnails' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\DWM' 'EnableAeroPeek' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'IconsOnly' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewShadow' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewAlphaSelect' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAnimations' 'REG_DWORD' '0'
foreach ($vfxOn in @('FontSmoothing', 'DragFullWindows', 'ListviewShadow', 'ThumbnailsOrIcon')) {
    Set-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects\$vfxOn" 'DefaultValue' 'REG_DWORD' '1'
}
foreach ($vfxOff in @('TooltipAnimation', 'DropShadow', 'ListBoxSmoothScrolling', 'SelectionFade', 'ControlAnimations', 'CursorShadow', 'ListviewAlphaSelect', 'MenuAnimation', 'TaskbarAnimations', 'AnimateMinMax', 'DWMSaveThumbnailEnabled', 'ComboBoxAnimation', 'DWMAeroPeekEnabled')) {
    Set-RegistryValue "HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects\$vfxOff" 'DefaultValue' 'REG_DWORD' '0'
}

# [7] Phase 3, 6 & 7: Extended Privacy Hardening (fs-privacy), Location, Wi-Fi & Bluetooth Consent
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'EnableFirstLogonAnimation' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsMitigation' 'UserPreference' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\MdmCommon\SettingValues' 'LocationSyncEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy' 'HasAccepted' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Speech_OneCore\Preferences' 'ModelDownloadAllowed' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Speech_OneCore\Preferences' 'VoiceActivationDefaultOn' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Speech_OneCore\Preferences' 'VoiceActivationEnableAboveLockscreen' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Device Metadata' 'PreventDeviceMetadataFromNetwork' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics\DiagTrack\EventTranscriptKey' 'EnableEventTranscript' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\CrashControl' 'AutoReboot' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\CrashControl\StorageTelemetry' 'DeviceDumpEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\Remote Assistance' 'fAllowToGetHelp' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\SoftwareProtectionPlatform\Activation' 'Manual' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows NT\CurrentVersion\Software Protection Platform' 'NoGenTicket' 'REG_DWORD' '1'
foreach ($logger in @('Diagtrack-Listener', 'SQMLogger', 'CloudExperienceHostOOBE')) {
    Set-RegistryValue "HKLM\zSYSTEM\ControlSet001\Control\WMI\Autologger\$logger" 'Start' 'REG_DWORD' '0'
}
foreach ($fwProfile in @('DomainProfile', 'PublicProfile', 'StandardProfile')) {
    Set-RegistryValue "HKLM\zSYSTEM\ControlSet001\Services\SharedAccess\Parameters\FirewallPolicy\$fwProfile" 'DisableNotifications' 'REG_DWORD' '1'
}

# IFEO Telemetry & CrossDeviceResume Killers, Experimentation, CEIP, WER, Insider & Activity Feed (fs-privacy)
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\CompatTelRunner.exe' 'Debugger' 'REG_SZ' '%SYSTEMROOT%\System32\taskkill.exe'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\DeviceCensus.exe' 'Debugger' 'REG_SZ' '%SYSTEMROOT%\System32\taskkill.exe'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\CrossDeviceResume.exe' 'Debugger' 'REG_SZ' '%SYSTEMROOT%\System32\systray.exe'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\System\AllowExperimentation' 'value' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'EnableExperimentation' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'AllowBuildPreview' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\PreviewBuilds' 'EnableConfigFlighting' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WindowsSelfHost\UI\Visibility' 'HideInsiderPage' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\SQMClient\Windows' 'CEIPEnable' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\SQMClient' 'UploadDisableFlag' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\UnattendSettings\SQMClient' 'CEIPEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Internet Explorer\SQM' 'DisableCustomerImprovementProgram' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Messenger\Client' 'CEIP' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zNTUSER\Software\Policies\Microsoft\Messenger\Client' 'CEIP' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\EventViewer' 'MicrosoftEventVwrDisableLinks' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting' 'Disabled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\Windows Error Reporting' 'Disabled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\Windows Error Reporting' 'LoggingDisabled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\Windows Error Reporting' 'DontSendAdditionalData' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\Windows Error Reporting\Consent' 'DefaultOverrideBehavior' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\Windows Error Reporting\Consent' 'DefaultConsent' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\TabletPC' 'PreventHandwritingDataSharing' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\HandwritingErrorReports' 'PreventHandwritingErrorReports' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'EnableActivityFeed' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'AllowOnlineTips' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\System' 'DisableLockScreenAppNotifications' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\OOBE' 'DisableVoice' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Input\TIPC' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Input\Settings' 'EnableHwkbAutocorrection' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Input\Settings' 'EnableHwkbTextPrediction' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Input\Settings' 'InsightsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Input\Settings' 'MultilingualEnabled' 'REG_DWORD' '0'

# Delivery Optimization P2P Off
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Settings' 'DownloadMode' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config' 'DODownloadMode' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config' 'DownloadMode_BackCompat' 'REG_DWORD' '0'

# CrossDeviceResume (CDR) & Phone Link Off
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\Connectivity\DisableCrossDeviceResume' 'value' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\FeatureManagement\Overrides\14\3895955085' 'EnabledStateOptions' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\FeatureManagement\Overrides\14\3895955085' 'EnabledState' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Control\FeatureManagement\Overrides\8\1387020943' 'EnabledState' 'REG_DWORD' '1'

# Per-User & Default Hive Telemetry, Search, Sync, Notifications & CDR
foreach ($hive in @('HKLM\zNTUSER', 'HKLM\zDEFAULT')) {
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications" 'GlobalUserDisabled' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'BackgroundAppGlobalToggle' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'BingSearchEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'DeviceHistoryEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'HistoryViewEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'DisableSearchBoxSuggestions' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'VoiceShortcut' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Search" 'SearchboxTaskbarMode' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsDynamicSearchBoxEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'SafeSearchMode' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsAADCloudSearchEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsMSACloudSearchEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsDeviceSearchHistoryEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsMSFTSearchFeedEnabled' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SearchSettings" 'IsMSFTCloudSearchEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Feeds" 'ShellFeedsTaskbarViewMode' 'REG_DWORD' '2'
    Set-RegistryValue "$hive\Software\Microsoft\Siuf\Rules" 'NumberOfSIUFInPeriod' 'REG_DWORD' '0'
    Remove-RegistryProperty "$hive\Software\Microsoft\Siuf\Rules" 'PeriodInNanoSeconds'
    Set-RegistryValue "$hive\Control Panel\International\User Profile" 'HttpAcceptLanguageOptOut' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Speech_OneCore\Settings\OnlineSpeechPrivacy" 'HasAccepted' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Speech_OneCore\Settings\VoiceActivation" 'UserPreferenceForAllApps' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Personalization\Settings" 'AcceptedPrivacyPolicy' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement" 'ScoobeSystemSettingEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\PushNotifications" 'ToastEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings" 'NOC_GLOBAL_SETTING_TOASTS_ENABLED' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings" 'NOC_GLOBAL_SETTING_BADGE_ENABLED' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings" 'NOC_GLOBAL_SETTING_ALLOW_NOTIFICATION_SOUND' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings" 'NOC_GLOBAL_SETTING_SHOW_IN_SETTINGS' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings" 'ShowInSettings' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\SystemSettings\AccountNotifications" 'EnableAccountNotifications' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume" 'Enabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" 'IsResumeAllowed' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CrossDeviceResume\Configuration" 'IsOneDriveResumeAllowed' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CDP" 'CdpSessionUserAuthzPolicy' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CDP" 'NearShareChannelUserAuthzPolicy' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CDP" 'RomeSdkChannelUserAuthzPolicy' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\CDP" 'DragTrayEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Environment" 'DOTNET_CLI_TELEMETRY_OPTOUT' 'REG_SZ' '1'
    Set-RegistryValue "$hive\Environment" 'POWERSHELL_TELEMETRY_OPTOUT' 'REG_SZ' '1'
    Set-RegistryValue "$hive\Console\%%Startup" 'DelegationConsole' 'REG_SZ' '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}'
    Set-RegistryValue "$hive\Console\%%Startup" 'DelegationTerminal' 'REG_SZ' '{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}'
}
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\CloudStore' 'DisableRoamingSync' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\AppManagement\AppSettings' 'ArchiveAppsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\CPSS\Store\InkingAndTypingPersonalization' 'Value' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\PushNotifications' 'NoTileApplicationNotification' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\Notifications\Settings\Windows.SystemToast.Suggested' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\Notifications\Settings\Windows.SystemToast.SecurityAndMaintenance' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'SettingsPageVisibilityNotifications' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\DeviceAccess\Global\LooselyCoupled' 'Value' 'REG_SZ' 'Deny'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\SettingSync' 'SyncPolicy' 'REG_DWORD' '5'
foreach ($syncGrp in @('AppSync', 'Personalization', 'BrowserSettings', 'Credentials', 'Accessibility', 'Windows', 'PackageState', 'DesktopTheme', 'StartLayout', 'Language')) {
    Set-RegistryValue "HKLM\zNTUSER\SOFTWARE\Microsoft\Windows\CurrentVersion\SettingSync\Groups\$syncGrp" 'Enabled' 'REG_DWORD' '0'
}
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'RotatingLockScreenEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'RotatingLockScreenOverlayEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'RemediationRequired' 'REG_DWORD' '0'
foreach ($cdmId in @('202914', '280810', '280811', '280815', '314559', '314563', '338387', '353698', '370697', '370700', '400923')) {
    Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' "SubscribedContent-$($cdmId)Enabled" 'REG_DWORD' '0'
}
Set-RegistryValue 'HKLM\zDEFAULT\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'PreInstalledAppsEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager' 'SilentInstalledAppsEnabled' 'REG_DWORD' '0'

# Location, Wi-Fi & Bluetooth Privacy/Consent (disable-location, disable-wifi, disable-bluetooth, remove-ai)
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\lfsvc\Service\Configuration' 'Status' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Sensor\Overrides\{BFA794E4-F964-4FDB-90F6-51056BFE4B44}' 'SensorPermissionState' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Sensor\Permissions\{BFA794E4-F964-4FDB-90F6-51056BFE4B44}' 'SensorPermissionState' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\Maps' 'AutoUpdateEnabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Maps' 'AutoDownloadAndUpdateMapData' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Maps' 'AllowUntriggeredNetworkTrafficOnSettingsPage' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\location' 'ShowGlobalPrompts' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\WcmSvc\GroupPolicy' 'fMinimizeConnections' 'REG_DWORD' '3'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\WiFi\AllowAutoConnectToWiFiSenseHotspots' 'Enabled' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\Wifi\AllowAutoConnectToWiFiSenseHotspots' 'value' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\default\WiFi\AllowWiFiHotSpotReporting' 'value' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\WcmSvc\wifinetworkmanager\config' 'AutoConnectAllowedOEM' 'REG_DWORD' '0'

$deniedCapabilities = @('location', 'bluetooth', 'bluetoothSync', 'wifiData', 'wifiDirect', 'cellularData', 'systemAIModels')
$allowedCapabilities = @(
    'webcam', 'microphone', 'documentsLibrary', 'downloadsFolder', 'musicLibrary',
    'picturesLibrary', 'videosLibrary', 'broadFileSystemAccess', 'graphicsCaptureProgrammatic',
    'graphicsCaptureWithoutBorder', 'screenshotsAndScreenRecording', 'screenshotBorders', 'appDiagnostics'
)
foreach ($consentRoot in @(
    'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore',
    'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore',
    'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore'
)) {
    foreach ($cap in $deniedCapabilities) {
        Set-RegistryValue "$consentRoot\$cap" 'Value' 'REG_SZ' 'Deny'
        Set-RegistryValue "$consentRoot\$cap\NonPackaged" 'Value' 'REG_SZ' 'Deny'
    }
    foreach ($cap in $allowedCapabilities) {
        Set-RegistryValue "$consentRoot\$cap" 'Value' 'REG_SZ' 'Allow'
        Set-RegistryValue "$consentRoot\$cap\NonPackaged" 'Value' 'REG_SZ' 'Allow'
    }
}

# Accessibility Shortcut Flags Off (remove-accessibility)
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Accessibility\StickyKeys' 'Flags' 'REG_SZ' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Accessibility\ToggleKeys' 'Flags' 'REG_SZ' '56'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\Accessibility\Keyboard Response' 'Flags' 'REG_SZ' '124'
foreach ($accSub in @('HighContrast', 'Blind Access', 'On', 'Keyboard Preference', 'AudioDescription', 'SlateLaunch', 'SoundSentry', 'TimeOut', 'ShowSounds', 'MouseKeys')) {
    Set-RegistryValue "HKLM\zNTUSER\Control Panel\Accessibility\$accSub" 'Flags' 'REG_SZ' '0'
}

# [8] Services Configuration (Defender/Security Services Removed, WU Services Locked Off — Firewall BFE/mpssvc, TrustedInstaller, msiserver, DeviceInstall & Hyper-V Preserved)
$defenderServicesToRemove = @(
    'WinDefend', 'WdBoot', 'WdFilter', 'WdNisDrv', 'WdNisSvc',
    'MsSecCore', 'MsSecFlt', 'MsSecWfp', 'MDCoreSvc', 'wtd',
    'SecurityHealthService', 'Sense', 'wscsvc',
    'SgrmAgent', 'SgrmBroker',
    'webthreatdefsvc', 'webthreatdefusersvc'
)
foreach ($defSvc in $defenderServicesToRemove) {
    Remove-OfflineRegTree -subKey "zSYSTEM\ControlSet001\Services\$defSvc"
    # Belt-and-suspenders safety fallback (critical for WdBoot ELAM Start=0) if a protected key resisted deletion
    Set-ServiceStartup -name $defSvc -start 4 -takeOwnership -removeDelayed -removeTriggers -clearFailure
}

$wuServicesToLock = @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc', 'BITS', 'uhssvc', 'whesvc', 'sedsvc')
foreach ($wuSvc in $wuServicesToLock) {
    Set-ServiceStartup -name $wuSvc -start 4 -takeOwnership -removeDelayed -removeTriggers -clearFailure
}

$servicesToDisable = @(
    # Core FSOS-X Telemetry & Legacy Services
    'DiagTrack', 'dmwappushservice', 'diagnosticshub.standardcollector.service', 'Telemetry',
    'wisvc', 'InventorySvc', 'WpnService', 'WerSvc', 'wercplsupport',
    'troubleshootingsvc', 'UCPD', 'WPCMonSvc', 'diagsvc', 'Wecsvc',
    'CDPUserSvc', 'CDPSvc', 'PhoneSvc', 'AeLookupSvc',
    'lmhosts', 'TrkWks', 'svsvc', 'RetailDemo', 'WMPNetworkSvc',
    'DialogBlockingService', 'AssignedAccessManagerSvc', 'AppVClient',
    'WSAIFabricSvc', 'PimIndexMaintenanceSvc', 'shpamsvc',
    'Fax', 'RemoteRegistry', 'RemoteAccess', 'MessagingService', 'EFS', 'CscService',
    'fdc', 'flpydisk', 'sfloppy', 'serial', 'serenum', 'sermouse', 'ErrDev', 'CompositeBus',
    'SEMgrSvc', 'SCardSvr', 'ScDeviceEnum',
    # Selected Options: Edge, Xbox, AI, Power Saving, Printing, Location, Wi-Fi & Bluetooth
    'edgeupdate', 'edgeupdatem', 'MicrosoftEdgeElevationService',
    'BcastDVRUserService', 'xbgm', 'XblAuthManager', 'XblGameSave', 'XboxNetApiSvc', 'XboxGipSvc',
    'AppIDSvc', 'GpuEnergyDrv',
    'Spooler', 'PrintNotify', 'printworkflowusersvc', 'PrintDeviceConfigurationService',
    'PrintScanBrokerService', 'usbprint', 'fhsvc', 'stisvc',
    'MapsBroker',
    'wcncsvc', 'NetBT', 'icssvc', 'SharedAccess', 'RmSvc', 'DisplayEnhancementService',
    'bthserv', 'BthAvctpSvc', 'BluetoothUserService', 'Microsoft_Bluetooth_AvrcpTransport',
    'BthA4dp', 'BthEnum', 'BthHFEnum', 'BthLEEnum', 'BTHMODEM', 'RFCOMM',
    'BTAGService', 'BTHUSB', 'BTHPORT', 'BthMini', 'HidBth'
)
foreach ($svc in $servicesToDisable) {
    Set-ServiceStartup -name $svc -start 4
}
Set-ServiceStartup -name 'PcaSvc' -start 4 -removeDelayed
Set-ServiceStartup -name 'lfsvc' -start 4 -removeTriggers
Set-ServiceStartup -name 'WlanSvc' -start 3
Remove-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\CaptureService'

foreach ($autoSvc in @('Schedule', 'EventLog', 'RpcSs', 'RpcEptMapper', 'DcomLaunch', 'Winmgmt', 'LanmanWorkstation', 'Netman', 'NcbService', 'Wcmsvc', 'nsi', 'NlaSvc', 'netprofm', 'Dnscache', 'Dhcp', 'iphlpsvc', 'tcpipreg', 'WSearch')) {
    Set-ServiceStartup -name $autoSvc -start 2 -removeDelayed
}
foreach ($manualSvc in @('NetSetupSvc', 'DevQueryBroker', 'DevicesFlowUserSvc', 'WdiServiceHost', 'WdiSystemHost', 'wmiApSrv')) {
    Set-ServiceStartup -name $manualSvc -start 3
}
Set-RegistryValue 'HKLM\zSYSTEM\ControlSet001\Services\NlaSvc\Parameters\Internet' 'EnableActiveProbing' 'REG_DWORD' '1'

# [9] Phase 5 & 6: Shell, Start Menu, Taskbar, Explorer & Right-Click Utility Menus
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\ImmersiveShell' 'SignInMode' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\ImmersiveShell' 'TabletMode' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\PasswordLess\Device' 'DevicePasswordLessBuildVersion' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance' 'MaintenanceDisabled' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'ShowRecommendations' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'EnablePrelaunch' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideTaskViewButton' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Explorer' 'ShowOrHideMostUsedApps' 'REG_DWORD' '2'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedPersonalizedSites' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Policies\Microsoft\Windows\Explorer' 'HideRecommendedSection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Start' 'HideRecommendedSection' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\PolicyManager\current\device\Education' 'IsEducationEnvironment' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Clipboard' 'EnableClipboardHistory' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Clipboard' 'EnableClipboardHistory' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Clipboard' 'CloudClipboardAutomaticUpload' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Clipboard' 'CloudClipRDPOverride' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\SOFTWARE\Microsoft\Notepad' 'ShowStoreBanner' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell' 'FolderType' 'REG_SZ' 'NotSpecified'

# Remove Explorer Home & Gallery Clutter + Blocked Shell Extensions
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace_41040327\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}'
Remove-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace_36354489\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}'
Remove-RegistryValue 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}'
Remove-RegistryValue 'HKLM\zDEFAULT\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}'
foreach ($blockedExt in @('{7AD84985-87B4-4a16-BE58-8B72A5B390F7}', '{e2bf9676-5f8f-435c-97eb-11607a5bedf7}', '{596AB062-B4D2-4215-9F74-E9109B0A8153}')) {
    Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' $blockedExt 'REG_SZ' ''
    Set-RegistryValue 'HKLM\zSOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked' $blockedExt 'REG_SZ' ''
}

$suppressedPins = @(
    'TaskViewPin', 'OutlookWebPin', 'WidgetsPin', 'ChatPin', 'MailPin', 'OutlookPin',
    'CopilotPin', 'CopilotPWAPin', 'LinkedInPin', 'DevHomePin', 'NotepadPin', 'PhotosPin',
    'GetStartedPin', 'SettingsPin', 'SnippingToolPin', 'XboxPin', 'StorePin', 'EdgePin'
)
foreach ($hive in @('HKLM\zNTUSER', 'HKLM\zDEFAULT')) {
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer" 'ShowRecommendations' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer" 'ShowCloudFilesInQuickAccess' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer" 'ShowFrequent' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer" 'ShowRecent' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'LaunchTo' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'ShowFrequent' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'ShowRecent' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'ShowTaskViewButton' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'TaskbarDa' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'TaskbarMn' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'ShowCopilotButton' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_ShowFrequentList' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_ShowRecentList' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_AccountNotifications' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_TrackDocs' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_IrisRecommendations' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_TrackProgs' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_TrackEnabled' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_Layout' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'Start_AllAppsView' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Start" 'StartLayoutMode' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'EnableSnapAssistFlyoutOnHover' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'EnableSnapAssistFlyout' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'SnapAssist' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'SnapFill' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'EnableSnapBar' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'JointResize' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'MultiTaskingAltTabFilter' 'REG_DWORD' '3'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'NoNetCrawling' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'DisablePreviewWindow' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'DisablePreviewDesktop' 'REG_DWORD' '1'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" 'ShowSyncProviderNotifications' 'REG_DWORD' '0'
    Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\TaskbarDeveloperSettings" 'TaskbarEndTask' 'REG_DWORD' '1'
    foreach ($pin in $suppressedPins) {
        Set-RegistryValue "$hive\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband\AuxilliaryPins" $pin 'REG_DWORD' '0'
    }
}

# FSOS Right-Click Context Menu Utilities (Power Plans, Safe Mode, Drive Tools, Take Ownership, PS1 RunAs)
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\PowerOptions' 'Position' 'REG_SZ' 'Middle'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\PowerOptions' 'MUIVerb' 'REG_SZ' 'Power Plans'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\PowerOptions' 'Icon' 'REG_SZ' 'powercpl.dll'
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\PowerOptions\command' 'REG_SZ' 'control.exe powercfg.cpl'

Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode' 'MUIVerb' 'REG_SZ' 'Safe Mode'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode' 'SubCommands' 'REG_SZ' ''
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode' 'icon' 'REG_SZ' 'bootux.dll,-1032'
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\001-Normal' 'REG_SZ' 'Normal Mode'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\001-Normal' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\001-Normal\command' 'REG_SZ' 'powershell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/c,bcdedit /deletevalue {current} safeboot & bcdedit /deletevalue {current} safebootalternateshell & shutdown -r -t 00 -f'' -Verb runAs"'
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\002-Safe' 'REG_SZ' 'Safe Mode'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\002-Safe' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\002-Safe\command' 'REG_SZ' 'powershell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/c,bcdedit /set {current} safeboot minimal & bcdedit /deletevalue {current} safebootalternateshell & shutdown -r -t 00 -f'' -Verb runAs"'
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\003-SafeNet' 'REG_SZ' 'Safe Mode + Networking'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\003-SafeNet' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\003-SafeNet\command' 'REG_SZ' 'powershell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/c,bcdedit /set {current} safeboot network & bcdedit /deletevalue {current} safebootalternateshell & shutdown -r -t 00 -f'' -Verb runAs"'
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\004-SafeCmd' 'REG_SZ' 'Safe Mode + CMD'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\004-SafeCmd' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\DesktopBackground\Shell\BootMode\Shell\004-SafeCmd\command' 'REG_SZ' 'powershell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/c,bcdedit /set {current} safeboot minimal & bcdedit /set {current} safebootalternateshell yes & shutdown -r -t 00 -f'' -Verb runAs"'

Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\shell\DriveTools' 'Icon' 'REG_SZ' 'dfrgui.exe'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\shell\DriveTools' 'SubCommands' 'REG_SZ' ''
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\shell\DriveTools' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\001-Analyze' 'MUIVerb' 'REG_SZ' 'Analyze Drive'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\001-Analyze' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\001-Analyze\command' 'REG_SZ' 'PowerShell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/k, defrag %1 /A'' -Verb runAs"'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\002-OptOne' 'MUIVerb' 'REG_SZ' 'Optimize Drive'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\002-OptOne' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\002-OptOne\command' 'REG_SZ' 'PowerShell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/k, defrag %1 /O /H'' -Verb runAs"'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\003-OptAll' 'MUIVerb' 'REG_SZ' 'Optimize All Drives'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\003-OptAll' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\Drive\Shell\DriveTools\shell\003-OptAll\command' 'REG_SZ' 'PowerShell -windowstyle hidden -command "Start-Process cmd -ArgumentList ''/s,/k, defrag /C /O /H'' -Verb runAs"'

Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Directory\shell\runas' 'NoWorkingDirectory' 'REG_SZ' ''
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Directory\shell\runas' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Directory\shell\runas\command' 'IsolatedCommand' 'REG_SZ' 'cmd.exe /c takeown /f %1 /r /d y && icacls %1 /grant administrators:F'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\.pow' 'FriendlyTypeName' 'REG_SZ' 'Power Plan'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Microsoft.PowerShellScript.1' 'FriendlyTypeName' 'REG_SZ' 'Windows PowerShell Script'
Set-RegistryValue 'HKLM\zSOFTWARE\Classes\Microsoft.PowerShellScript.1\Shell\RunAs' 'HasLUAShield' 'REG_SZ' ''
Set-RegistryDefaultValue 'HKLM\zSOFTWARE\Classes\Microsoft.PowerShellScript.1\Shell\Open\Command' 'REG_SZ' '"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -File "%1"'
# ==============================================================
# FSOS-X R12H1 (v12.1) PLAYBOOK TWEAKS END
# ==============================================================

# ==============================================================
# VISUAL RUNTIME AUTO-INSTALLER INTEGRATION (RUNONCE - VCREDIST ONLY)
# ==============================================================
Write-Output "Configuring Visual Runtime auto-installer via RunOnce (Batch Method)..."

$vcFolder = "$PSScriptRoot\VCRedist"
$batFile = Get-ChildItem -Path $vcFolder -Filter "install_all_vcredist.bat" -ErrorAction SilentlyContinue | Select-Object -First 1

if ((Test-Path -LiteralPath $vcFolder) -and ($null -ne $batFile)) {
    Write-Output "Found Visual Runtime folder and batch script: $($batFile.Name)"
    $targetFolder = "$ScratchDisk\scratchdir\Windows\Setup\VCRedist"
    Copy-Item -Path $vcFolder -Destination $targetFolder -Recurse -Force
    Write-Output "Copied VCRedist folder to C:\Windows\Setup\VCRedist inside WIM image."

    $wrapperScript = "$ScratchDisk\scratchdir\Windows\InstallVCRuntime.cmd"
    @"
@echo off
start /wait "" "C:\Windows\Setup\VCRedist\$($batFile.Name)"
rmdir /s /q "C:\Windows\Setup\VCRedist"
del "%~f0"
"@ | Out-File -FilePath $wrapperScript -Encoding ASCII -Force

    $runOnceCmd = "cmd.exe /c C:\Windows\InstallVCRuntime.cmd"
    Set-RegistryValue 'HKLM\zSOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce' 'InstallVC' 'REG_SZ' $runOnceCmd
    Write-Output "RunOnce registry key added successfully!"
} else {
    Write-Output "------------------------------------------------------------------------"
    Write-Output "WARNING: VCRedist folder or 'install_all_vcredist.bat' not found in $PSScriptRoot\VCRedist"
    Write-Output "Please create a folder named 'VCRedist', put 'install_all_vcredist.bat' and all vcredist .exe files inside."
    Write-Output "------------------------------------------------------------------------"
}
# ==============================================================

Write-Host "Removing telemetry, update, location & bloat scheduled tasks offline (TaskCache + XML)..."
$tasksPath = "$ScratchDisk\scratchdir\Windows\System32\Tasks"
$offlineTasksToRemove = @(
    'Microsoft\Windows\Application Experience',
    'Microsoft\Windows\Customer Experience Improvement Program',
    'Microsoft\Windows\Feedback\Siuf',
    'Microsoft\Windows\Flighting',
    'Microsoft\Windows\WindowsAI',
    'Microsoft\Windows\Maps',
    'Microsoft\Windows\Location',
    'Microsoft\Windows\PushToInstall',
    'Microsoft\Windows\RetailDemo',
    'Microsoft\Windows\RemoteAssistance',
    'Microsoft\Windows\CloudRestore',
    'Microsoft\Windows\SettingSync',
    'Microsoft\Windows\Sustainability',
    'Microsoft\Windows\WaaSMedic',
    'Microsoft\Windows\InstallService',
    'Microsoft\Windows\DiskDiagnostic',
    'Microsoft\Windows\DiskFootprint\Diagnostics',
    'Microsoft\Windows\Device Information',
    'Microsoft\Windows\Diagnosis\RecommendedTroubleshootingScanner',
    'Microsoft\Windows\Diagnosis\Scheduled',
    'Microsoft\Windows\DUSM\dusmtask',
    'Microsoft\Windows\Maintenance\WinSAT',
    'Microsoft\Windows\MemoryDiagnostic',
    'Microsoft\Windows\NetTrace\GatherNetworkInfo',
    'Microsoft\Windows\Offline Files\Background Synchronization',
    'Microsoft\Windows\PI\Sqm-Tasks',
    'Microsoft\Windows\Power Efficiency Diagnostics\AnalyzeSystem',
    'Microsoft\Windows\Registry\RegIdleBackup',
    'Microsoft\Windows\AppxDeploymentClient\UCPD velocity',
    'Microsoft\Windows\Autochk\Proxy',
    'Microsoft\Windows\Chkdsk\Proxy',
    'Microsoft\Windows\Chkdsk\ProactiveScan',
    'Microsoft\Windows\Shell\FamilySafetyMonitor',
    'Microsoft\Windows\Shell\FamilySafetyRefreshTask',
    'Microsoft\Windows\Shell\ThemesSyncedImageDownload',
    'Microsoft\Windows\Speech\SpeechModelDownloadTask',
    'Microsoft\Windows\Subscription\EnableLicenseAcquisition',
    'Microsoft\Windows\Subscription\LicenseAcquisition',
    'Microsoft\Windows\UPnP\UPnPHostConfig',
    'Microsoft\Windows\USB\Usb-Notifications',
    'Microsoft\Windows\WDI\ResolutionHost',
    'Microsoft\Windows\Windows Error Reporting\QueueReporting',
    'Microsoft\Windows\Wininet\CacheTask',
    'Microsoft\Windows\Workplace Join',
    'Microsoft\Windows\Input\LocalUserSyncDataAvailable',
    'Microsoft\Windows\Input\MouseSyncDataAvailable',
    'Microsoft\Windows\Input\PenSyncDataAvailable',
    'Microsoft\Windows\Input\TouchPadSyncDataAvailable',
    'Microsoft\Windows\Input\syncpensettings',
    'Microsoft\Windows\CrossDevice\CleanupResumeTimelineData',
    'Microsoft\Windows\SystemUptime\Resume on Boot',
    'Microsoft\Windows\Windows Defender',
    'Microsoft\Windows\ExploitGuard',
    'Microsoft\Windows\UNP',
    'Microsoft\Windows\UpdateOrchestrator',
    'Microsoft\Windows\WindowsUpdate',
    'Microsoft\XblGameSave'
)
foreach ($relTask in $offlineTasksToRemove) {
    Remove-OfflineScheduledTask -relativeTaskPath $relTask -tasksDir $tasksPath -adminAccount $adminGroup.Value
}
if (Test-Path -LiteralPath $tasksPath) {
    Get-ChildItem -LiteralPath $tasksPath -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(MicrosoftEdgeUpdateTask|OneDrive|CrossDeviceResume)' } |
        ForEach-Object {
            $relDynamic = $_.FullName.Substring($tasksPath.Length).TrimStart('\')
            Remove-OfflineScheduledTask -relativeTaskPath $relDynamic -tasksDir $tasksPath -adminAccount $adminGroup.Value
        }
}
Write-Host "Offline scheduled tasks and TaskCache entries have been cleaned."
Write-Host "Unmounting Registry..."
Dismount-RegistryHive 'HKLM\zCOMPONENTS'
Dismount-RegistryHive 'HKLM\zDEFAULT'
Dismount-RegistryHive 'HKLM\zNTUSER'
Dismount-RegistryHive 'HKLM\zSOFTWARE'
Dismount-RegistryHive 'HKLM\zSYSTEM'
Write-Output ' '
Write-Output "Unmounting image..."
Dismount-WindowsImage -Path "$ScratchDisk\scratchdir" -Save

Write-Host "Exporting single-index recovery-compressed image outside ISO staging folder..."
$srcInstallWim = "$ScratchDisk\tiny11\sources\install.wim"
$tmpExportWim  = "$ScratchDisk\install2.wim"
if (Test-Path -LiteralPath $tmpExportWim) {
    Remove-Item -LiteralPath $tmpExportWim -Force -ErrorAction SilentlyContinue
}
Remove-Item -Path "$ScratchDisk\tiny11\sources\install2.wim" -Force -ErrorAction SilentlyContinue
Remove-Item -Path "$ScratchDisk\tiny11\sources\install.esd" -Force -ErrorAction SilentlyContinue

& 'Dism.exe' '/Export-Image' "/SourceImageFile:$srcInstallWim" "/SourceIndex:$index" "/DestinationImageFile:$tmpExportWim" '/Compress:recovery'
if ((-not (Test-Path -LiteralPath $tmpExportWim)) -or ((Get-Item -LiteralPath $tmpExportWim).Length -lt 100MB)) {
    Write-Error "Failed to export compressed install.wim! Aborting ISO creation to prevent oversized/broken image."
    Stop-Transcript
    exit 1
}

for ($delTry = 1; $delTry -le 6; $delTry++) {
    if (-not (Test-Path -LiteralPath $srcInstallWim)) { break }
    Set-ItemProperty -LiteralPath $srcInstallWim -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $srcInstallWim -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $srcInstallWim) {
        Write-Output "Waiting for install.wim lock to release ($delTry/6)..."
        Start-Sleep -Seconds 2
    }
}
if (Test-Path -LiteralPath $srcInstallWim) {
    Write-Error "Could not delete original install.wim (file is still locked)! Aborting so ISO does not contain duplicate WIM files."
    Remove-Item -LiteralPath $tmpExportWim -Force -ErrorAction SilentlyContinue
    Stop-Transcript
    exit 1
}

Move-Item -LiteralPath $tmpExportWim -Destination $srcInstallWim -Force
$finalWimGb = [math]::Round(((Get-Item -LiteralPath $srcInstallWim).Length / 1GB), 2)
Write-Output "Exported final install.wim size: $finalWimGb GB"
Write-Output "Windows image completed. Continuing with boot.wim."
Start-Sleep -Seconds 2
Clear-Host
Write-Output "Mounting boot image:"
$wimFilePath = "$ScratchDisk\tiny11\sources\boot.wim"
& takeown "/F" $wimFilePath | Out-Null
& icacls $wimFilePath "/grant" "$($adminGroup.Value):(F)"
Set-ItemProperty -Path $wimFilePath -Name IsReadOnly -Value $false
Mount-WindowsImage -ImagePath "$ScratchDisk\tiny11\sources\boot.wim" -Index 2 -Path "$ScratchDisk\scratchdir"
Write-Output "Loading registry..."
& 'reg' 'load' 'HKLM\zCOMPONENTS' "$ScratchDisk\scratchdir\Windows\System32\config\COMPONENTS" | Out-Null
& 'reg' 'load' 'HKLM\zDEFAULT' "$ScratchDisk\scratchdir\Windows\System32\config\default" | Out-Null
& 'reg' 'load' 'HKLM\zNTUSER' "$ScratchDisk\scratchdir\Users\Default\ntuser.dat" | Out-Null
& 'reg' 'load' 'HKLM\zSOFTWARE' "$ScratchDisk\scratchdir\Windows\System32\config\SOFTWARE" | Out-Null
& 'reg' 'load' 'HKLM\zSYSTEM' "$ScratchDisk\scratchdir\Windows\System32\config\SYSTEM" | Out-Null

Write-Output "Bypassing system requirements(on the setup image):"
Set-RegistryValue 'HKLM\zDEFAULT\Control Panel\UnsupportedHardwareNotificationCache' 'SV1' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zDEFAULT\Control Panel\UnsupportedHardwareNotificationCache' 'SV2' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\UnsupportedHardwareNotificationCache' 'SV1' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zNTUSER\Control Panel\UnsupportedHardwareNotificationCache' 'SV2' 'REG_DWORD' '0'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassCPUCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassRAMCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassSecureBootCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassStorageCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\LabConfig' 'BypassTPMCheck' 'REG_DWORD' '1'
Set-RegistryValue 'HKLM\zSYSTEM\Setup\MoSetup' 'AllowUpgradesWithUnsupportedTPMOrCPU' 'REG_DWORD' '1'
Write-Output "Tweaking complete!"

Write-Output "Unmounting Registry..."
Dismount-RegistryHive 'HKLM\zCOMPONENTS'
Dismount-RegistryHive 'HKLM\zDEFAULT'
Dismount-RegistryHive 'HKLM\zNTUSER'
Dismount-RegistryHive 'HKLM\zSOFTWARE'
Dismount-RegistryHive 'HKLM\zSYSTEM'

Write-Output "Unmounting image..."
Dismount-WindowsImage -Path "$ScratchDisk\scratchdir" -Save
Clear-Host
Write-Output "The tiny11 image is now completed. Proceeding with the making of the ISO..."

Write-Output "Creating ISO image..."
$ADKDepTools = "C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\$hostarchitecture\Oscdimg"
$localOSCDIMGPath = "$PSScriptRoot\oscdimg.exe"

if ([System.IO.Directory]::Exists($ADKDepTools)) {
    Write-Output "Will be using oscdimg.exe from system ADK."
    $OSCDIMG = "$ADKDepTools\oscdimg.exe"
} else {
    Write-Output "ADK folder not found. Will be using bundled oscdimg.exe."
    $url = "https://msdl.microsoft.com/download/symbols/oscdimg.exe/3D44737265000/oscdimg.exe"

    if (-not (Test-Path -Path $localOSCDIMGPath)) {
        Write-Output "Downloading oscdimg.exe..."
        Invoke-WebRequest -Uri $url -OutFile $localOSCDIMGPath

        if (Test-Path $localOSCDIMGPath) {
            Write-Output "oscdimg.exe downloaded successfully."
        } else {
            Write-Error "Failed to download oscdimg.exe."
            exit 1
        }
    } else {
        Write-Output "oscdimg.exe already exists locally."
    }

    $OSCDIMG = $localOSCDIMGPath
}

& "$OSCDIMG" '-m' '-o' '-u2' '-udfver102' "-bootdata:2#p0,e,b$ScratchDisk\tiny11\boot\etfsboot.com#pEF,e,b$ScratchDisk\tiny11\efi\microsoft\boot\efisys.bin" "$ScratchDisk\tiny11" "$PSScriptRoot\tiny11.iso"

# Finishing up
Write-Output "Creation completed! Press any key to exit the script..."
Read-Host "Press Enter to continue"
Write-Output "Performing Cleanup..."
Remove-Item -Path "$ScratchDisk\tiny11" -Recurse -Force | Out-Null
Remove-Item -Path "$ScratchDisk\scratchdir" -Recurse -Force | Out-Null
Write-Output "Ejecting Iso drive"
Get-Volume -DriveLetter $DriveLetter[0] | Get-DiskImage | Dismount-DiskImage
Write-Output "Iso drive ejected"
Write-Output "Removing oscdimg.exe..."
Remove-Item -Path "$PSScriptRoot\oscdimg.exe" -Force -ErrorAction SilentlyContinue

Write-Output "Cleanup check :"
if (Test-Path -Path "$ScratchDisk\tiny11") {
    Write-Output "tiny11 folder still exists. Attempting to remove it again..."
    Remove-Item -Path "$ScratchDisk\tiny11" -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -Path "$ScratchDisk\tiny11") {
        Write-Output "Failed to remove tiny11 folder."
    } else {
        Write-Output "tiny11 folder removed successfully."
    }
} else {
    Write-Output "tiny11 folder does not exist. No action needed."
}
if (Test-Path -Path "$ScratchDisk\scratchdir") {
    Write-Output "scratchdir folder still exists. Attempting to remove it again..."
    Remove-Item -Path "$ScratchDisk\scratchdir" -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -Path "$ScratchDisk\scratchdir") {
        Write-Output "Failed to remove scratchdir folder."
    } else {
        Write-Output "scratchdir folder removed successfully."
    }
} else {
    Write-Output "scratchdir folder does not exist. No action needed."
}
if (Test-Path -Path "$PSScriptRoot\oscdimg.exe") {
    Write-Output "oscdimg.exe still exists. Attempting to remove it again..."
    Remove-Item -Path "$PSScriptRoot\oscdimg.exe" -Force -ErrorAction SilentlyContinue
    if (Test-Path -Path "$PSScriptRoot\oscdimg.exe") {
        Write-Output "Failed to remove oscdimg.exe."
    } else {
        Write-Output "oscdimg.exe removed successfully."
    }
} else {
    Write-Output "oscdimg.exe does not exist. No action needed."
}

# Stop the transcript
Stop-Transcript

exit