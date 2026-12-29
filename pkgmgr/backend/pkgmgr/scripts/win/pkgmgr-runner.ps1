<#
.SYNOPSIS
  Winget action runner for the OCS Inventory v3 pkgmgr extension.

.DESCRIPTION
  Install/Upgrade/UpgradeAll/Uninstall/Reinstall with bounded winget calls,
  secure unique logging, process-tree termination on timeout, and explicit
  reinstall partial-failure reporting.  No direct untimed winget fallback is
  used for version, list, or action commands.

  -UpgradePolicyFile names a staged file with one blacklisted package id per
  line.  UpgradeAll pins each of those packages blocking for the duration of
  the run (so 'upgrade --all' skips them) and removes exactly the pins it
  created afterwards, also when the action fails.  If a pin cannot be applied
  the upgrade is refused instead of upgrading an excluded package.

  -Manager choco runs the Chocolatey provider instead of winget:
    Install      choco install <id> -y --no-progress
    Upgrade      choco upgrade <id> -y --no-progress
    UpgradeAll   choco upgrade all -y --no-progress (blacklist -> choco pin)
    Uninstall    choco uninstall <id> -y
    Reinstall    choco uninstall <id> -y followed by choco install <id>
  Chocolatey needs elevation for changes, so the package must run elevated
  (the OCS agent runs as SYSTEM).  'choco pin add -n=<id>' / 'choco pin
  remove -n=<id>' skip pinned packages in 'choco upgrade all'; only pins this
  run created are removed.  Exit code 3010/1641 or output that states a reboot
  is required yields REBOOT-REQUIRED (exit 3010) like every other provider;
  every other non-zero code is a reported FAILURE, never a silent success.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Upgrade', 'UpgradeAll', 'Uninstall', 'Reinstall')]
    [string]$Mode,
    [string]$PackageId = '',
    # Winget source that owns the package: winget-repo or Microsoft Store.
    # Store packages are addressed by their store id, so the action must name
    # the right shop instead of always pinning '--source winget'.
    [ValidateSet('winget', 'msstore')]
    [string]$Source = 'winget',
    [string]$CloseProcesses = '',
    [ValidateRange(0, 3600)]
    [int]$CloseGracePeriodSeconds = 30,
    [ValidateRange(30, 86400)]
    [int]$TimeoutSeconds = 1800,
    [ValidateRange(1, 3650)]
    [int]$LogRetentionDays = 30,
    [ValidateSet('Error', 'Warning', 'Info')]
    [string]$LogLevel = 'Info',
    # Provider this action belongs to.  Blank-manager Windows jobs stay
    # winget-only; brew is routed to its own runner by the backend.
    [ValidateSet('winget', 'choco')]
    [string]$Manager = 'winget',
    # Explicit Chocolatey binary (tests pass a fake); empty = discover.
    [string]$ChocoExe = '',
    [string]$LogDir = '',
    # Staged UpgradeAll policy: one blacklisted package id per line.  Those
    # packages are pinned for the duration of the action.
    [string]$UpgradePolicyFile = ''
)

$ErrorActionPreference = 'Stop'
$script:IsWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$script:LogFile = $null
$script:LogReady = $false
if (-not $LogDir) {
    $LogDir = if ($env:PKG_LOG_DIR) {
        $env:PKG_LOG_DIR
    } elseif ($env:ProgramData) {
        Join-Path $env:ProgramData 'OCSInventory\pkgmgr\logs'
    } else {
        Join-Path ([System.IO.Path]::GetTempPath()) 'ocs-pkgmgr-logs'
    }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if (-not $script:LogReady) { return }
    if ($Level -eq 'Info' -and $LogLevel -eq 'Error') { return }
    if ($Level -eq 'Info' -and $LogLevel -eq 'Warning') { return }
    $line = "{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
}

function Get-BoundedSummary {
    param([string]$Text, [int]$Maximum = 4000)
    $flat = "$Text" -replace '[\r\n]+', ' '
    if ($flat.Length -gt $Maximum) { return $flat.Substring(0, $Maximum) + '...' }
    return $flat
}


# Official winget exit codes (locale-independent failure reasons),
# ported from OpenUEM's wingetcfg (github.com/open-uem/wingetcfg), which
# mirrors microsoft/winget-cli doc/windows/package-manager/winget/returnCodes.md.
$WingetExitCodes = @{
    0x8A150001 = 'Internal Error'
    0x8A150002 = 'Invalid command line arguments'
    0x8A150003 = 'Executing command failed'
    0x8A150004 = 'Opening manifest failed'
    0x8A150005 = 'Cancellation signal received'
    0x8A150006 = 'Running ShellExecute failed'
    0x8A150007 = 'Cannot process manifest. The manifest version is higher than supported. Please update the client.'
    0x8A150008 = 'Downloading installer failed'
    0x8A150009 = 'Cannot write to index; it is a higher schema version'
    0x8A15000A = 'The index is corrupt'
    0x8A15000B = 'The configured source information is corrupt'
    0x8A15000C = 'The source name is already configured'
    0x8A15000D = 'The source type is invalid'
    0x8A15000E = 'The MSIX file is a bundle, not a package'
    0x8A15000F = 'Data required by the source is missing'
    0x8A150010 = 'None of the installers are applicable for the current system'
    0x8A150011 = 'The installer file''s hash does not match the manifest'
    0x8A150012 = 'The source name does not exist'
    0x8A150013 = 'The source location is already configured under another name'
    0x8A150014 = 'No packages found'
    0x8A150015 = 'No sources are configured'
    0x8A150016 = 'Multiple packages found matching the criteria'
    0x8A150017 = 'No manifest found matching the criteria'
    0x8A150018 = 'Failed to get Public folder from source package'
    0x8A150019 = 'Command requires administrator privileges to run'
    0x8A15001A = 'The source location is not secure'
    0x8A15001B = 'The Microsoft Store client is blocked by policy'
    0x8A15001C = 'The Microsoft Store app is blocked by policy'
    0x8A15001D = 'The feature is currently under development. It can be enabled using winget settings.'
    0x8A15001E = 'Failed to install the Microsoft Store app'
    0x8A15001F = 'Failed to perform auto complete'
    0x8A150020 = 'Failed to initialize YAML parser'
    0x8A150021 = 'Encountered an invalid YAML key'
    0x8A150022 = 'Encountered a duplicate YAML key'
    0x8A150023 = 'Invalid YAML operation'
    0x8A150024 = 'Failed to build YAML doc'
    0x8A150025 = 'Invalid YAML emitter state'
    0x8A150026 = 'Invalid YAML data'
    0x8A150027 = 'LibYAML error'
    0x8A150028 = 'Manifest validation succeeded with warning'
    0x8A150029 = 'Manifest validation failed'
    0x8A15002A = 'Manifest is invalid'
    0x8A15002B = 'No applicable update found'
    0x8A15002C = 'winget upgrade ::all completed with failures'
    0x8A15002D = 'Installer failed security check'
    0x8A15002E = 'Download size does not match expected content length'
    0x8A15002F = 'Uninstall command not found'
    0x8A150030 = 'Running uninstall command failed'
    0x8A150031 = 'ICU break iterator error'
    0x8A150032 = 'ICU casemap error'
    0x8A150033 = 'ICU regex error'
    0x8A150034 = 'Failed to install one or more imported packages'
    0x8A150035 = 'Could not find one or more requested packages'
    0x8A150036 = 'Json file is invalid'
    0x8A150037 = 'The source location is not remote'
    0x8A150038 = 'The configured rest source is not supported'
    0x8A150039 = 'Invalid data returned by rest source'
    0x8A15003A = 'Operation is blocked by Group Policy'
    0x8A15003B = 'Rest API internal error'
    0x8A15003C = 'Invalid rest source url'
    0x8A15003D = 'Unsupported MIME type returned by rest API'
    0x8A15003E = 'Invalid rest source contract version'
    0x8A15003F = 'The source data is corrupted or tampered'
    0x8A150040 = 'Error reading from the stream'
    0x8A150041 = 'Package agreements were not agreed to'
    0x8A150042 = 'Error reading input in prompt'
    0x8A150043 = 'The search request is not supported by one or more sources'
    0x8A150044 = 'The rest API endpoint is not found.'
    0x8A150045 = 'Failed to open the source.'
    0x8A150046 = 'Source agreements were not agreed to'
    0x8A150047 = 'Header size exceeds the allowable limit of 1024 characters. Please reduce the size and try again.'
    0x8A150048 = 'Missing resource file'
    0x8A150049 = 'Running MSI install failed'
    0x8A15004A = 'Arguments for msiexec are invalid'
    0x8A15004B = 'Failed to open one or more sources'
    0x8A15004C = 'Failed to validate dependencies'
    0x8A15004D = 'One or more package is missing'
    0x8A15004E = 'Invalid table column'
    0x8A15004F = 'The upgrade version is not newer than the installed version'
    0x8A150050 = 'Upgrade version is unknown and override is not specified'
    0x8A150051 = 'ICU conversion error'
    0x8A150052 = 'Failed to install portable package'
    0x8A150053 = 'Volume does not support reparse points.'
    0x8A150054 = 'Portable package from a different source already exists.'
    0x8A150055 = 'Unable to create symlink, path points to a directory.'
    0x8A150056 = 'The installer cannot be run from an administrator context.'
    0x8A150057 = 'Failed to uninstall portable package'
    0x8A150058 = 'Failed to validate DisplayVersion values against index.'
    0x8A150059 = 'One or more arguments are not supported.'
    0x8A15005A = 'Embedded null characters are disallowed for SQLite'
    0x8A15005B = 'Failed to find the nested installer in the archive.'
    0x8A15005C = 'Failed to extract archive.'
    0x8A15005D = 'Invalid relative file path to nested installer provided.'
    0x8A15005E = 'The server certificate did not match any of the expected values.'
    0x8A15005F = 'Install location must be provided.'
    0x8A150060 = 'Archive malware scan failed.'
    0x8A150061 = 'Found at least one version of the package installed.'
    0x8A150062 = 'A pin already exists for the package.'
    0x8A150063 = 'There is no pin for the package.'
    0x8A150064 = 'Unable to open the pin database.'
    0x8A150065 = 'One or more applications failed to install'
    0x8A150066 = 'One or more applications failed to uninstall'
    0x8A150067 = 'One or more queries did not return exactly one match'
    0x8A150068 = 'The package has a pin that prevents upgrade.'
    0x8A150069 = 'The package currently installed is the stub package'
    0x8A15006A = 'Application shutdown signal received'
    0x8A15006B = 'Failed to download package dependencies.'
    0x8A15006C = 'Failed to download package. Download for offline installation is prohibited.'
    0x8A15006D = 'A required service is busy or unavailable. Try again later.'
    0x8A15006E = 'The guid provided does not correspond to a valid resume state.'
    0x8A15006F = 'The current client version did not match the client version of the saved state.'
    0x8A150070 = 'The resume state data is invalid.'
    0x8A150071 = 'Unable to open the checkpoint database.'
    0x8A150072 = 'Exceeded max resume limit.'
    0x8A150073 = 'Invalid authentication info.'
    0x8A150074 = 'Authentication method not supported.'
    0x8A150075 = 'Authentication failed.'
    0x8A150076 = 'Authentication failed. Interactive authentication required.'
    0x8A150077 = 'Authentication failed. User cancelled.'
    0x8A150078 = 'Authentication failed. Authenticated account is not the desired account.'
    0x8A150079 = 'Repair command not found.'
    0x8A15007A = 'Repair operation is not applicable.'
    0x8A15007B = 'Repair operation failed.'
    0x8A15007C = 'The installer technology in use doesn''t support repair.'
    0x8A15007D = 'Repair operations involving administrator privileges are not permitted on packages installed within the user scope.'
    0x8A15007E = 'The SQLite connection was terminated to prevent corruption.'
    0x8A15007F = 'Failed to get Microsoft Store package catalog.'
    0x8A150080 = 'No applicable Microsoft Store package found from Microsoft Store package catalog.'
    0x8A150081 = 'Failed to get Microsoft Store package download information.'
    0x8A150082 = 'No applicable Microsoft Store package download information found.'
    0x8A150083 = 'Failed to retrieve Microsoft Store package license.'
    0x8A150084 = 'The Microsoft Store package does not support download command.'
    0x8A150085 = 'Failed to retrieve Microsoft Store package license. The Microsoft Entra Id account does not have required privilege.'
    0x8A150086 = 'Downloaded zero byte installer; ensure that your network connection is working properly.'
    0x8A150087 = 'Failed installing one or more fonts.'
    0x8A150088 = 'Font file is not supported and cannot be installed.'
    0x8A150089 = 'Font package is already installed.'
    0x8A15008A = 'Font file not found.'
    0x8A15008B = 'Font uninstall failed. The font may not be in a good state. Try uninstalling after a restart.'
    0x8A15008C = 'Font validation failed.'
    0x8A15008D = 'Font rollback failed. The font may not be in a good state. Try uninstalling after a restart.'
    0x8A150101 = 'Application is currently running. Exit the application then try again.'
    0x8A150102 = 'Another installation is already in progress. Try again later.'
    0x8A150103 = 'One or more file is being used. Exit the application then try again.'
    0x8A150104 = 'This package has a dependency missing from your system.'
    0x8A150105 = 'There''s no more space on your PC. Make space, then try again.'
    0x8A150106 = 'There''s not enough memory available to install. Close other applications then try again.'
    0x8A150107 = 'This application requires internet connectivity. Connect to a network then try again.'
    0x8A150108 = 'This application encountered an error during installation. Contact support.'
    0x8A150109 = 'Restart your PC to finish installation.'
    0x8A15010A = 'Installation failed. Restart your PC then try again.'
    0x8A15010B = 'Your PC will restart to finish installation.'
    0x8A15010C = 'You cancelled the installation.'
    0x8A15010D = 'Another version of this application is already installed.'
    0x8A15010E = 'A higher version of this application is already installed.'
    0x8A15010F = 'Organization policies are preventing installation. Contact your admin.'
    0x8A150110 = 'Failed to install package dependencies.'
    0x8A150111 = 'Application is currently in use by another application.'
    0x8A150112 = 'Invalid parameter.'
    0x8A150113 = 'Package not supported by the system.'
    0x8A150114 = 'The installer does not support upgrading an existing package.'
    0x8A150115 = 'Installation failed with installer custom error.'
    0x8A150201 = 'The Apps and Features Entry for the package could not be found.'
    0x8A150202 = 'The install location is not applicable.'
    0x8A150203 = 'The install location could not be found.'
    0x8A150204 = 'The hash of the existing file did not match.'
    0x8A150205 = 'File not found.'
    0x8A150206 = 'The file was found but the hash was not checked.'
    0x8A150207 = 'The file could not be accessed.'
    0x8A15C001 = 'The configuration file is invalid.'
    0x8A15C002 = 'The YAML syntax is invalid.'
    0x8A15C003 = 'A configuration field has an invalid type.'
    0x8A15C004 = 'The configuration has an unknown version.'
    0x8A15C005 = 'An error occurred while applying the configuration.'
    0x8A15C006 = 'The configuration contains a duplicate identifier.'
    0x8A15C007 = 'The configuration is missing a dependency.'
    0x8A15C008 = 'The configuration has an unsatisfied dependency.'
    0x8A15C009 = 'An assertion for the configuration unit failed.'
    0x8A15C00A = 'The configuration was manually skipped.'
    0x8A15C00B = 'A warning was thrown and the user declined to continue execution.'
    0x8A15C00C = 'The dependency graph contains a cycle which cannot be resolved.'
    0x8A15C00D = 'The configuration has an invalid field value.'
    0x8A15C00E = 'The configuration is missing a field.'
    0x8A15C00F = 'Some of the configuration units failed while testing their state.'
    0x8A15C010 = 'Configuration state was not tested.'
    0x8A15C011 = 'The configuration unit failed getting its properties.'
    0x8A15C012 = 'The specified configuration could not be found.'
    0x8A15C013 = 'Parameter cannot be passed across integrity boundary.'
    0x8A15C101 = 'The configuration unit was not installed.'
    0x8A15C102 = 'The configuration unit could not be found.'
    0x8A15C103 = 'Multiple matches were found for the configuration unit specify the module to select the correct one.'
    0x8A15C104 = 'The configuration unit failed while attempting to get the current system state.'
    0x8A15C105 = 'The configuration unit failed while attempting to test the current system state.'
    0x8A15C106 = 'The configuration unit failed while attempting to apply the desired state.'
    0x8A15C107 = 'The module for the configuration unit is available in multiple locations with the same version.'
    0x8A15C108 = 'Loading the module for the configuration unit failed.'
    0x8A15C109 = 'The configuration unit returned an unexpected result during execution.'
    0x8A15C110 = 'A unit contains a setting that requires the config root.'
    0x8A15C111 = 'Loading the module for the configuration unit failed because it requires administrator privileges to run.'
    0x8A15C112 = 'Operation is not supported by the configuration processor.'
}

function Get-WingetExitMeaning {
    # Map a winget exit code (also signed-int form) to its official
    # English meaning; '' when unknown. Locale-independent: the code is
    # matched, never winget's localized stderr text.
    param([int]$Code)
    $hex = '0x{0:X8}' -f $Code
    $short = '0x' + $hex.Substring(4)
    if ($WingetExitCodes.ContainsKey($short)) { return $WingetExitCodes[$short] }
    $full = '0x' + $hex
    if ($WingetExitCodes.ContainsKey($full)) { return $WingetExitCodes[$full] }
    return ''
}

function Get-LogTail {
    param([int]$Lines = 15)
    if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
        $tail = ((Get-Content -LiteralPath $script:LogFile -Tail $Lines) -join ' | ')
        $bounded = Get-BoundedSummary -Text $tail -Maximum 2000
        return $bounded
    }
    return ''
}

function Write-ResultSummary {
    param([string]$Summary, [switch]$IncludeStdErr)
    $bounded = Get-BoundedSummary -Text $Summary -Maximum 4000
    # Keep the direct-caller stdout contract.  The OCS agent keeps stderr for
    # nonzero Results, so mirror only failure/reboot markers to stderr.
    Write-Output $bounded
    if ($IncludeStdErr) { [Console]::Error.WriteLine($bounded) }
}

function Test-PackageSegment {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    # Leading @ is reserved for the scoped delimiter; option, tilde and path
    # prefixes are forbidden in ordinary IDs and in both scoped segments.
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or
        $text.StartsWith('/') -or $text.StartsWith('@')) { return $false }
    return $text -match '^[A-Za-z0-9._+:~@-]+\z'
}

function Test-PackageToken {
    param([object]$Token)
    if ($null -eq $Token -or $Token -isnot [string]) { return $false }
    $text = [string]$Token
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text.Contains('\')) { return $false }
    $slashCount = @($text.ToCharArray() | Where-Object { $_ -eq '/' }).Count
    if ($slashCount -eq 0) { return Test-PackageSegment -Value $text }
    # The only slash-containing form is exactly @scope/package.  Splitting
    # after the leading @ plus the count check rejects extra/empty segments.
    if ($slashCount -ne 1 -or -not $text.StartsWith('@')) { return $false }
    $parts = $text.Substring(1).Split('/')
    if ($parts.Count -ne 2) { return $false }
    $scopeOk = Test-PackageSegment -Value $parts[0]
    $packageOk = Test-PackageSegment -Value $parts[1]
    return ($scopeOk -and $packageOk)
}

function Test-ProcessToken {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255) { return $false }
    # This is intentionally NOT the package validator.  The shared process /
    # service subset is narrower and rejects every leading dot as well as
    # option/tilde prefixes, whitespace, paths and @ + : ~ characters.
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or $text.StartsWith('.')) { return $false }
    return $text -match '^[A-Za-z0-9_.-]+\z'
}

function ConvertTo-AclSid {
    # Resolve an IdentityReference or owner to its locale-independent SID
    # string. Localized group names ("VORDEFINIERT\Administratoren",
    # "BUILTIN\Users", ...) differ per Windows language and must never be
    # matched as text. Get-Acl can return the Owner (and references) as a
    # PLAIN STRING on some hosts, where .Translate() does not exist - those
    # are re-resolved through NTAccount. Untranslatable references fall
    # back to raw text (and fail the caller's SID checks, never a name match).
    param($Reference)
    try {
        if ($Reference -is [Security.Principal.SecurityIdentifier]) {
            return "$Reference"
        }
        if ($Reference -is [System.Security.Principal.NTAccount]) {
            return "$($Reference.Translate([Security.Principal.SecurityIdentifier]))"
        }
        # plain string (Get-Acl owner on some hosts / test environments)
        $account = New-Object System.Security.Principal.NTAccount("$Reference")
        return "$($account.Translate([Security.Principal.SecurityIdentifier]))"
    } catch {
        return "$Reference"
    }
}

function Test-SecureDirectory {
    # $script:SecureDirReason records WHY a directory was refused so error
    # messages can name the exact failing condition instead of a generic
    # "unavailable or unsafe".
    param([string]$Path)
    $script:SecureDirReason = ''
    try {
        if (-not $Path) { $script:SecureDirReason = 'empty path'; return $false }
        if (-not (Test-Path -LiteralPath $Path)) {
            $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop
        }
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        if (-not $item.PSIsContainer) { $script:SecureDirReason = 'not a directory'; return $false }
        if ($item.LinkType) { $script:SecureDirReason = "link type $($item.LinkType)"; return $false }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $script:SecureDirReason = 'reparse point'; return $false }
        if ($script:IsWindowsPlatform) {
            $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
            # Locale-independent ownership proof via well-known SIDs:
            # S-1-5-18 (SYSTEM), S-1-5-32-544 (Administrators). Matching the
            # localized group NAME fails on non-English Windows and falsely
            # refuses a perfectly hardened directory.
            $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
            $ownerSid = ConvertTo-AclSid -Reference $acl.Owner
            if ($ownerSid -ne $currentSid -and $ownerSid -notmatch '^(S-1-5-18|S-1-5-32-544)$') {
                $script:SecureDirReason = "owner SID $ownerSid (current $currentSid)"
                return $false
            }
            $writeRights = [Security.AccessControl.FileSystemRights]::Write -bor
                [Security.AccessControl.FileSystemRights]::Modify -bor
                [Security.AccessControl.FileSystemRights]::FullControl
            foreach ($rule in $acl.Access) {
                # SID match only: Everyone S-1-1-0, Users S-1-5-32-545,
                # Authenticated Users S-1-5-11. Name matching misses localized
                # groups (e.g. "VORDEFINIERT\Benutzer") on non-English systems.
                $ruleSid = ConvertTo-AclSid -Reference $rule.IdentityReference
                if ($rule.AccessControlType -eq 'Allow' -and
                    ($rule.FileSystemRights -band $writeRights) -ne 0 -and
                    $ruleSid -match '^(S-1-1-0|S-1-5-32-545|S-1-5-11)$') {
                    $script:SecureDirReason = "unsafe write ACE for SID $ruleSid"
                    return $false
                }
            }
        }
        return $true
    } catch {
        $script:SecureDirReason = "exception: $($_.Exception.Message)"
        return $false
    }
}

function Repair-SecureDirectoryAcl {
    # A freshly created directory inherits its parent's ACEs, and
    # C:\ProgramData grants BUILTIN\Users "create files/folders" on
    # subdirectories.  Test-SecureDirectory therefore refused the log
    # directory on every machine where the pkgmgr tree was created by the
    # deployment engine or the bootstrap (symptom: "unsafe write ACE for SID
    # S-1-5-32-545").  Removing the inheritance and granting only SYSTEM,
    # Administrators and the scanning account is the fix, and it is safe to
    # run repeatedly.
    param([string]$Path)
    if (-not $script:IsWindowsPlatform) { return $false }
    try {
        $currentSid = "$([Security.Principal.WindowsIdentity]::GetCurrent().User)"
        # SIDs, never localized names: this must also work on a German box.
        $grants = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
        if ($currentSid -notmatch '^(S-1-5-18|S-1-5-32-544)$') {
            $grants += "*$($currentSid):(OI)(CI)M"
        }
        $arguments = @($Path, '/inheritance:r', '/T', '/C')
        foreach ($grant in $grants) {
            $arguments += '/grant:r'
            $arguments += $grant
        }
        $null = & icacls @arguments 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        return (Test-SecureDirectory -Path $Path)
    } catch {
        return $false
    }
}

function Get-SecureLogDirectory {
    # Resolve a directory the collector may log into.  The configured one is
    # repaired first (see Repair-SecureDirectoryAcl); if that is impossible a
    # freshly created, hardened subdirectory next to it is used instead, so an
    # inherited ACE can never turn into "no package data at all".
    param([string]$Directory, [string]$Prefix)
    if (Test-SecureDirectory -Path $Directory) { return $Directory }
    $reason = $script:SecureDirReason
    if (Repair-SecureDirectoryAcl -Path $Directory) {
        Write-Host "pkgmgr: hardened the log directory $Directory (was: $reason)"
        return $Directory
    }
    try {
        $fallback = Join-Path ([System.IO.Path]::GetTempPath()) ("ocs-pkgmgr-logs-" + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $fallback -Force -ErrorAction Stop
        if (Repair-SecureDirectoryAcl -Path $fallback) {
            Write-Host "pkgmgr: $Directory is unusable ($reason); logging to $fallback instead"
            return $fallback
        }
    } catch {
        # fall through to the explicit failure below
    }
    $hint = "fix: icacls `"$Directory`" /inheritance:r /grant:r `"*S-1-5-18:(OI)(CI)F`" `"*S-1-5-32-544:(OI)(CI)F`""
    throw "secure log directory is unavailable or unsafe: $Directory ($reason) and no hardened fallback could be created; $hint"
}

function Initialize-Logging {
    # An inherited ACE (C:\ProgramData grants BUILTIN\Users create rights to
    # subfolders) used to refuse every action on a fresh install; repairing it
    # is the normal path, failing here means a genuinely hostile directory.
    $script:LogDir = Get-SecureLogDirectory -Directory $LogDir -Prefix 'winget-action'
    $LogDir = $script:LogDir
    $name = 'winget-action-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f (Get-Date), $PID, ([guid]::NewGuid().ToString('N'))
    $path = Join-Path $LogDir $name
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew,
        [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $stream.Dispose()
    $script:LogFile = $path
    $script:LogReady = $true
    try {
        Get-ChildItem -LiteralPath $LogDir -Filter 'winget-action-*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -ne $path -and $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }
    Write-Log "=== winget action start: mode=$Mode package=$PackageId ==="
}

function New-CaptureDirectory {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('ocs-pkgmgr-capture-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $path -ErrorAction Stop
    if (-not (Test-SecureDirectory -Path $path)) { throw "unsafe capture directory: $path" }
    return $path
}

function Stop-ProcessTree {
    param([int]$Id)
    if ($script:IsWindowsPlatform) {
        & taskkill.exe /PID $Id /T /F 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue }
        return
    }
    $rows = @(& ps -eo pid=,ppid= 2>$null)
    $children = @{}
    foreach ($row in $rows) {
        $parts = ("$row" -split '\s+') | Where-Object { $_ }
        if ($parts.Count -ge 2) {
            $ppid = [int]$parts[1]
            if (-not $children.ContainsKey($ppid)) { $children[$ppid] = @() }
            $children[$ppid] += [int]$parts[0]
        }
    }
    $visit = {
        param([int]$Parent)
        foreach ($child in @($children[$Parent])) {
            & $visit $child
            Stop-Process -Id $child -Force -ErrorAction SilentlyContinue
        }
    }
    & $visit $Id
    Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
}

function Clear-CollectorCache {
    # The collector caches its payload for a day. After a successful action that
    # cache describes the machine as it was *before* the change, so the next
    # inventory would keep reporting the old version and the package would stay
    # listed as upgradable. Drop it (and its in-flight temp files) instead.
    param([string]$Reason = 'package changed')
    $base = if ($env:ProgramData) { $env:ProgramData } else { $env:TEMP }
    if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
    $cacheDir = if ($env:PKG_CACHE_DIR) { $env:PKG_CACHE_DIR } else { Join-Path $base 'OCSInventory\pkgmgr' }
    foreach ($name in @('last-scan.json', 'choco-last-scan.json')) {
        $path = Join-Path $cacheDir $name
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            Write-Log "invalidated the collector cache after $Reason ($path)"
        } catch {
            # A stale cache only delays the next inventory; never fail the action.
            Write-Log "could not invalidate the collector cache ${path}: $($_.Exception.Message)" 'Warning'
        }
    }
}

# ------------------------------------------------------------ Chocolatey ----
# The choco provider reuses this runner's logging, token validation, close
# step, cache invalidation and summary vocabulary (see the header).  Its own
# binary is discovered/probed separately: the ProgramData stub can exist
# without a working Chocolatey installation.
function Find-ChocoRunnerExe {
    param([string]$Explicit)
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit) { return (Get-Item -LiteralPath $Explicit).FullName }
        return ''
    }
    $command = Get-Command choco.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if ($command) { return $command }
    # $env:ProgramData is normally always set; build the candidate list without
    # Join-Path so an unset variable cannot abort discovery.
    $candidates = @('C:\ProgramData\chocolatey\bin\choco.exe')
    if ($env:ProgramData) { $candidates = @((Join-Path $env:ProgramData 'chocolatey\bin\choco.exe')) + $candidates }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return (Get-Item -LiteralPath $candidate).FullName
        }
    }
    return ''
}

function Invoke-ChocoCapture {
    param([string[]]$ChocoArgs, [int]$TimeoutSec)
    $tempDir = $null
    $proc = $null
    try {
        if (-not $script:ChocoRunnerExe) {
            return @{ Code = -2; Output = @('chocolatey is not available') }
        }
        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) `
            ('ocs-pkgmgr-choco-action-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $tempDir -Force
        $outFile = Join-Path $tempDir 'stdout.txt'
        $errFile = Join-Path $tempDir 'stderr.txt'
        $null = [System.IO.File]::Open($outFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $null = [System.IO.File]::Open($errFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $proc = Start-Process -FilePath $script:ChocoRunnerExe -ArgumentList $ChocoArgs `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit([math]::Max(1, $TimeoutSec) * 1000)) {
            Write-Log "choco timed out after $TimeoutSec seconds; killing process tree" 'Warning'
            Stop-ProcessTree -Id $proc.Id
            $null = $proc.WaitForExit(5000)
            $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
            return @{ Code = 124; Output = @($lines + "choco timed out after $TimeoutSec seconds") }
        }
        $null = $proc.WaitForExit()
        $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
        return @{ Code = $proc.ExitCode; Output = $lines }
    } catch {
        if ($proc) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -Id $proc.Id } } catch { }
        }
        Write-Log "choco process capture failed: $($_.Exception.Message); no untimed fallback" 'Error'
        return @{ Code = -2; Output = @("choco failed: $($_.Exception.Message)") }
    } finally {
        if ($tempDir) {
            try { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Invoke-ChocoCommand {
    # Chocolatey needs elevation for changes; the OCS agent runs as SYSTEM.
    # A change command is never retried with a different scope: the exit code
    # is reported instead of being swallowed.
    param([string[]]$ChocoArgs)
    Write-Log ("running: " + $script:ChocoRunnerExe + " " + ($ChocoArgs -join ' '))
    $result = Invoke-ChocoCapture -ChocoArgs $ChocoArgs -TimeoutSec $TimeoutSeconds
    foreach ($line in $result.Output) { Write-Log "choco: $line" }
    Write-Log "exit code: $($result.Code)"
    return $result
}

function Test-ChocoRunner {
    if (-not $script:ChocoRunnerExe) { return $false }
    $result = Invoke-ChocoCapture -ChocoArgs @('--version') -TimeoutSec ([math]::Min(60, $TimeoutSeconds))
    if ($result.Code -ne 0) { return $false }
    foreach ($line in @($result.Output)) {
        if ("$line".Trim() -match '^[0-9]+\.[0-9]') { return $true }
    }
    return $false
}

function Get-ChocoInstalledMap {
    # One full local list instead of a per-id query: identical behaviour on
    # Chocolatey 1.x and 2.x, where the local/remote list verbs changed.
    $result = Invoke-ChocoCommand -ChocoArgs @('list', '-r', '--no-color')
    if ($result.Code -ne 0) { return $null }
    $map = @{}
    foreach ($line in @($result.Output)) {
        $text = "$line".Trim()
        if (-not $text -or $text.IndexOf('|') -lt 0) { continue }
        $parts = $text.Split('|')
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0].Trim()
        if (-not $id) { continue }
        $map[$id] = "$($parts[1])".Trim()
    }
    return $map
}

function Get-ChocoOutdatedMap {
    $result = Invoke-ChocoCommand -ChocoArgs @('outdated', '-r', '--no-color')
    if ($result.Code -ne 0) { return $null }
    $map = @{}
    foreach ($line in @($result.Output)) {
        $text = "$line".Trim()
        if (-not $text -or $text.IndexOf('|') -lt 0) { continue }
        $parts = $text.Split('|')
        if ($parts.Count -lt 3) { continue }
        $id = $parts[0].Trim()
        if (-not $id) { continue }
        $pinned = $false
        if ($parts.Count -ge 4) { $pinned = ("$($parts[3])".Trim() -eq 'true') }
        $map[$id] = [pscustomobject]@{
            current = "$($parts[1])".Trim()
            available = "$($parts[2])".Trim()
            pinned = $pinned
        }
    }
    return $map
}

function Get-ChocoPinnedIds {
    $result = Invoke-ChocoCapture -ChocoArgs @('pin', 'list', '-r', '--no-color') -TimeoutSec ([math]::Min(120, $TimeoutSeconds))
    if ($result.Code -ne 0) {
        Write-Log "choco pin list failed (exit $($result.Code)) - treating pins as unknown" 'Warning'
        return $null
    }
    $ids = @()
    foreach ($line in @($result.Output)) {
        $text = "$line".Trim()
        if (-not $text -or $text.IndexOf('|') -lt 0) { continue }
        $id = $text.Split('|')[0].Trim()
        if ($id) { $ids += $id }
    }
    return $ids
}

function Add-ChocoExclusions {
    # 'choco upgrade all' skips pinned packages, so pinning is Chocolatey's own
    # exclusion mechanism.  Only pins this run creates are recorded for removal;
    # an operator pin is never touched.
    param([string[]]$Blacklist)
    $script:ChocoPinsAdded = @()
    if (-not $Blacklist -or $Blacklist.Count -eq 0) { return $true }
    $pinLines = Get-ChocoPinnedIds
    if ($null -eq $pinLines) {
        Write-Log 'blacklist: cannot read the current choco pins - refusing the upgrade' 'Error'
        return $false
    }
    foreach ($id in $Blacklist) {
        if ($pinLines -contains $id) {
            Write-Log "blacklist: $id is already pinned - leaving that pin in place"
            continue
        }
        $result = Invoke-ChocoCommand -ChocoArgs @('pin', 'add', "-n=$id")
        if ($result.Code -ne 0) {
            Write-Log "blacklist: pinning $id failed (exit $($result.Code)) - refusing the upgrade" 'Error'
            Remove-ChocoExclusions | Out-Null
            return $false
        }
        Write-Log "blacklist: pinned $id for this action"
        $script:ChocoPinsAdded += $id
    }
    return $true
}

function Remove-ChocoExclusions {
    if (-not $script:ChocoPinsAdded -or $script:ChocoPinsAdded.Count -eq 0) { return }
    foreach ($id in @($script:ChocoPinsAdded)) {
        $result = Invoke-ChocoCommand -ChocoArgs @('pin', 'remove', "-n=$id")
        if ($result.Code -eq 0) {
            Write-Log "blacklist: unpinned $id"
        } else {
            Write-Log "blacklist: warning - could not unpin $id (exit $($result.Code)); run 'choco pin remove -n=$id' manually" 'Warning'
        }
    }
    $script:ChocoPinsAdded = @()
}

function Test-ChocoPackageSegment {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or
        $text.StartsWith('/') -or $text.StartsWith('@')) { return $false }
    return $text -match '^[A-Za-z0-9._+:~@-]+\z'
}

function Test-ChocoRebootRequired {
    # 3010 = ERROR_SUCCESS_REBOOT_REQUIRED, 1641 = ERROR_SUCCESS_REBOOT_INITIATED.
    # Otherwise only output that STATES a reboot is required counts.
    param([int]$Code, [string[]]$Output)
    if ($Code -eq 3010 -or $Code -eq 1641) { return $true }
    if ($Code -ne 0) { return $false }
    foreach ($line in @($Output)) {
        if ("$line" -match '(?i)(reboot|restart)\s+(is\s+)?required|you may (want|need) to reboot') {
            return $true
        }
    }
    return $false
}

function Invoke-ChocoAction {
    # Returns the last choco result; every non-zero code stays visible in the
    # log and in the final summary.
    param([string]$ChocoMode, [string]$Id)
    $result = $null
    switch ($ChocoMode) {
        'Install' {
            $result = Invoke-ChocoCommand -ChocoArgs @('install', $Id, '-y', '--no-progress')
        }
        'Upgrade' {
            $result = Invoke-ChocoCommand -ChocoArgs @('upgrade', $Id, '-y', '--no-progress')
        }
        'UpgradeAll' {
            $script:ChocoPinsAdded = @()
            $pinsReady = Add-ChocoExclusions -Blacklist $script:UpgradeBlacklist
            try {
                if (-not $pinsReady) {
                    Write-Log 'blacklisted packages cannot be protected - refusing the upgrade' 'Error'
                    Write-ResultSummary -Summary "FAILURE exit=1 : blacklisted packages cannot be protected: $(Get-LogTail)" -IncludeStdErr
                    exit 1
                }
                $result = Invoke-ChocoCommand -ChocoArgs @('upgrade', 'all', '-y', '--no-progress')
            } finally {
                Remove-ChocoExclusions
            }
        }
        'Uninstall' {
            $result = Invoke-ChocoCommand -ChocoArgs @('uninstall', $Id, '-y')
        }
        'Reinstall' {
            if ($script:ChocoInstalled) {
                $removeResult = Invoke-ChocoCommand -ChocoArgs @('uninstall', $Id, '-y')
                if ($removeResult.Code -ne 0 -and $removeResult.Code -ne 3010 -and $removeResult.Code -ne 1641) {
                    Write-Log "uninstall step of reinstall failed (exit $($removeResult.Code))" 'Error'
                    Write-ResultSummary -Summary "FAILURE exit=$($removeResult.Code) : $(Get-LogTail)" -IncludeStdErr
                    exit 1
                }
                if ($removeResult.Code -ne 0) {
                    Write-Log 'uninstall step signalled a reboot - continuing with the install step' 'Warning'
                }
            }
            $result = Invoke-ChocoCommand -ChocoArgs @('install', $Id, '-y', '--no-progress')
        }
    }
    return $result
}

function Get-UpgradeBlacklist {
    # The staged policy file holds one package identifier per line.  A file that
    # cannot be read must fail closed: without it a blacklisted package could be
    # upgraded by 'winget upgrade --all'.
    param([string]$Path)
    if (-not $Path) { return @() }
    # Windows drive path in production; a POSIX path keeps the runner testable
    # on the fixture hosts.
    if ($Path -notmatch '^[A-Za-z]:\\' -and $Path -notmatch '^/') {
        throw "policy file path is not absolute: $Path"
    }
    if ($Path -match '\.\.') { throw "policy file path contains ..: $Path" }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "policy file is not a regular file: $Path"
    }
    if ($item.Length -gt 65536) { throw "policy file is larger than 64 KiB: $Path" }
    $ids = @()
    foreach ($line in [System.IO.File]::ReadAllLines($item.FullName)) {
        $token = $line.Trim()
        if (-not $token) { continue }
        $ids += $token
    }
    return $ids
}

function Get-WingetPinnedIds {
    $result = Invoke-WingetCapture -WingetArgs @('pin', 'list') -TimeoutSec ([math]::Min(120, $TimeoutSeconds))
    if ($result.Code -ne 0) {
        Write-Log "winget pin list failed (exit $($result.Code)) - treating pins as unknown" 'Warning'
        return $null
    }
    return @($result.Output)
}

function Add-UpgradeExclusions {
    # Pin every blacklisted id so 'upgrade --all' skips it.  Only packages this
    # run pins are recorded for removal; an operator pin is never touched.
    param([string[]]$Blacklist)
    $script:PinsAdded = @()
    if (-not $Blacklist -or $Blacklist.Count -eq 0) { return $true }
    $pinLines = Get-WingetPinnedIds
    if ($null -eq $pinLines) {
        Write-Log 'blacklist: cannot read the current winget pins - refusing the upgrade' 'Error'
        return $false
    }
    foreach ($id in $Blacklist) {
        $alreadyPinned = $false
        foreach ($line in $pinLines) {
            foreach ($token in ($line -split '\s+')) {
                if ($token -eq $id) { $alreadyPinned = $true; break }
            }
            if ($alreadyPinned) { break }
        }
        if ($alreadyPinned) {
            Write-Log "blacklist: $id is already pinned - leaving that pin in place"
            continue
        }
        $result = Invoke-WingetCommand -WingetArgs @('pin', 'add', '--id', $id, '--blocking', '--disable-interactivity')
        if ($result.Code -ne 0) {
            Write-Log "blacklist: pinning $id failed (exit $($result.Code)) - refusing the upgrade" 'Error'
            Remove-UpgradeExclusions | Out-Null
            return $false
        }
        Write-Log "blacklist: pinned $id for this action"
        $script:PinsAdded += $id
    }
    return $true
}

function Remove-UpgradeExclusions {
    if (-not $script:PinsAdded -or $script:PinsAdded.Count -eq 0) { return }
    foreach ($id in @($script:PinsAdded)) {
        $result = Invoke-WingetCommand -WingetArgs @('pin', 'remove', '--id', $id, '--disable-interactivity')
        if ($result.Code -eq 0) {
            Write-Log "blacklist: unpinned $id"
        } else {
            Write-Log "blacklist: warning - could not unpin $id (exit $($result.Code)); run 'winget pin remove --id $id' manually" 'Warning'
        }
    }
    $script:PinsAdded = @()
}

function Find-WingetExe {
    $exe = Get-Command winget.exe -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $exe) {
        try {
            $pkgDir = Get-ChildItem 'C:\Program Files\WindowsApps' `
                -Filter 'Microsoft.DesktopAppInstaller*_x64__*' `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pkgDir) {
                $candidate = Join-Path $pkgDir.FullName 'winget.exe'
                if (Test-Path $candidate) { $exe = $candidate }
            }
        } catch { }
    }
    if (-not $exe -and $env:LOCALAPPDATA) {
        $candidate = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path $candidate) { $exe = $candidate }
    }
    if (-not $exe) {
        try {
            $found = Get-Item 'C:\Users\*\AppData\Local\Microsoft\WindowsApps\winget.exe' `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($found) { $exe = $found.FullName }
        } catch { }
    }
    return $exe
}

function ConvertTo-TextFromBoundedBuffer {
    param([byte[]]$Buffer, [int]$Count)
    if ($Count -le 0) { return '' }
    # Redirected winget/PowerShell output may be UTF-16LE (with or without a
    # BOM) while modern winget emits UTF-8. Detect before splitting lines so
    # a BOM-less UTF-16 capture cannot garble the table parse.
    if ($Count -ge 2 -and $Buffer[0] -eq 255 -and $Buffer[1] -eq 254) {
        return [System.Text.Encoding]::Unicode.GetString($Buffer, 2, $Count - 2)
    }
    if ($Count -ge 2 -and $Buffer[0] -eq 254 -and $Buffer[1] -eq 255) {
        return [System.Text.Encoding]::BigEndianUnicode.GetString($Buffer, 2, $Count - 2)
    }
    if ($Count -ge 3 -and $Buffer[0] -eq 239 -and $Buffer[1] -eq 187 -and $Buffer[2] -eq 191) {
        return [System.Text.Encoding]::UTF8.GetString($Buffer, 3, $Count - 3)
    }
    $text = [System.Text.Encoding]::UTF8.GetString($Buffer, 0, $Count)
    if (($Count % 2) -eq 0 -and $text.IndexOf([char]0) -ge 0) {
        $wide = [System.Text.Encoding]::Unicode.GetString($Buffer, 0, $Count)
        if ($wide.IndexOf([char]0) -lt 0) { return $wide }
    }
    return $text
}

function Read-BoundedLines {
    param([string]$Path, [int]$MaxLines = 5000, [int]$MaxBytes = 262144)
    # Bounded, share-safe read (winget upgrade --all output can be large).
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $stream = $null
    try {
        $stream = [System.IO.FileStream]::new($Path,
            [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        $buffer = [byte[]]::new($MaxBytes + 1)
        $read = 0
        while ($read -lt $buffer.Length) {
            $count = $stream.Read($buffer, $read, $buffer.Length - $read)
            if ($count -le 0) { break }
            $read += $count
        }
        $stream.Dispose()
        $stream = $null
        if ($read -eq 0) { return @() }
        $text = ConvertTo-TextFromBoundedBuffer -Buffer $buffer -Count $read
        $allLines = @($text -split '\r?\n')
        if ($allLines.Count -gt 0 -and $allLines[$allLines.Count - 1] -eq '') {
            $allLines = @($allLines | Select-Object -First ($allLines.Count - 1))
        }
        $lines = @($allLines | Select-Object -First $MaxLines)
        if ($read -gt $MaxBytes -or $allLines.Count -gt $MaxLines) {
            $lines += '... <output truncated> ...'
        }
        return $lines
    } catch {
        return @()
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
    }
}

function Invoke-WingetCapture {
    param([string[]]$WingetArgs, [int]$TimeoutSec)
    $tempDir = $null
    $proc = $null
    try {
        if (-not $script:WingetExe) { return @{ Code = -2; Output = @('winget is not available') } }
        $tempDir = New-CaptureDirectory
        $outFile = Join-Path $tempDir 'stdout.txt'
        $errFile = Join-Path $tempDir 'stderr.txt'
        $null = [System.IO.File]::Open($outFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $null = [System.IO.File]::Open($errFile, [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write, [System.IO.FileShare]::None).Dispose()
        $proc = Start-Process -FilePath $script:WingetExe -ArgumentList $WingetArgs `
            -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $null = $proc.Handle
        if (-not $proc.WaitForExit([math]::Max(1, $TimeoutSec) * 1000)) {
            Write-Log "winget timed out after $TimeoutSec seconds; killing installer tree" 'Warning'
            Stop-ProcessTree -Id $proc.Id
            $null = $proc.WaitForExit(5000)
            $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
            return @{ Code = 124; Output = @($lines + "winget timed out after $TimeoutSec seconds") }
        }
        $null = $proc.WaitForExit()
        $lines = @((Read-BoundedLines -Path $outFile) + (Read-BoundedLines -Path $errFile))
        return @{ Code = $proc.ExitCode; Output = $lines }
    } catch {
        if ($proc) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -Id $proc.Id } } catch { }
        }
        Write-Log "process capture failed: $($_.Exception.Message); no untimed fallback" 'Error'
        return @{ Code = -2; Output = @("winget failed: $($_.Exception.Message)") }
    } finally {
        if ($tempDir) { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-WingetCommand {
    param([string[]]$WingetArgs)
    Write-Log ("running: " + $script:WingetExe + " " + ($WingetArgs -join ' '))
    $result = Invoke-WingetCapture -WingetArgs $WingetArgs -TimeoutSec $TimeoutSeconds
    foreach ($line in $result.Output) { Write-Log "winget: $line" }
    return $result
}

function Test-Winget {
    if (-not $script:WingetExe) { return $false }
    $result = Invoke-WingetCapture -WingetArgs @('--version') -TimeoutSec ([math]::Min(15, $TimeoutSeconds))
    return ($result.Code -eq 0 -and @($result.Output | Where-Object { "$($_.Trim())" }).Count -gt 0)
}

function Stop-ListedProcesses {
    param([string[]]$ProcessNames, [int]$GraceSeconds)
    foreach ($name in $ProcessNames) {
        $name = $name.Trim()
        if (-not $name) { continue }
        # Shared server/client process contract: only [A-Za-z0-9_.-]+, max
        # 255, with no leading dot/dash/tilde.  Package-only @ + : ~ and every
        # whitespace/path form are rejected rather than silently skipped.
        if (-not (Test-ProcessToken -Value $name)) {
            throw "unsafe process name '$name'"
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -eq 0) { Write-Log "process '$name' not running"; continue }
        Write-Log "closing process '$name' ($($procs.Count) instance(s))"
        foreach ($p in $procs) {
            try { $null = $p.CloseMainWindow() } catch { }
        }
        $deadline = (Get-Date).AddSeconds($GraceSeconds)
        while ((Get-Date) -lt $deadline) {
            $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
            if ($procs.Count -eq 0) { break }
            Start-Sleep -Seconds 1
        }
        $procs = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            Write-Log "process '$name' did not exit gracefully, stopping" 'Warning'
            Stop-Process -Name $name -Force -ErrorAction SilentlyContinue
        }
        # Give a force-stopped process a moment to disappear from the
        # process table before the re-check below, so a mid-teardown entry
        # cannot produce a spurious failure.
        Start-Sleep -Seconds 2
        # Never continue to an installer while a requested process survives.
        $remaining = @(Get-Process -Name $name -ErrorAction SilentlyContinue)
        if ($remaining.Count -gt 0) {
            throw "process '$name' remains running after graceful close and Stop-Process"
        }
    }
}

function Find-TableHeader {
    # Case-insensitive: localized winget output prints e.g. German "ID"
    # instead of "Id", which a case-sensitive IndexOf would never find.
    param([string[]]$Lines, [string[]]$Columns)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $misses = 0
        foreach ($col in $Columns) {
            if ($Lines[$i].IndexOf($col, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { $misses++ }
        }
        if ($misses -eq 0) { return $i }
    }
    return -1
}

function Find-HeaderIndex {
    # Locale-tolerant column lookup: the earliest case-insensitive position of
    # any spelling of a winget table column header.
    # Synonyms must stay pure ASCII. This script ships as UTF-8 without BOM and
    # Windows PowerShell 5.1 decodes it with the ANSI code page, so a literal
    # like 'Verfuegbar' typed with an umlaut would be corrupted at parse time
    # and could never match. Non-Latin locales are covered structurally below.
    param([string]$Header, [string[]]$Synonyms)
    if (-not $Header) { return -1 }
    $best = -1
    foreach ($word in $Synonyms) {
        if (-not $word) { continue }
        $idx = $Header.IndexOf($word, [System.StringComparison]::OrdinalIgnoreCase)
        if ($idx -ge 0 -and ($best -lt 0 -or $idx -lt $best)) { $best = $idx }
    }
    return $best
}

function Get-DashOnlyLineIndex {
    # winget prints a dashed rule directly under every table header. The rule
    # is pure punctuation, so it is the one locale-independent anchor in the
    # output: German "ID/Verfuegbar/Quelle", Japanese or Cyrillic headers all
    # sit right above it. Returns the rule's line index, or -1.
    param([string[]]$Lines)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $text = "$($Lines[$i])".Trim()
        if ($text.Length -lt 3) { continue }
        if ($text -match '^[-\u2010-\u2015\u2500-\u257F]+$') { return $i }
    }
    return -1
}

function Get-TableHeaderIndex {
    # The table header is the nearest non-empty line above the dashed rule.
    param([string[]]$Lines)
    $rule = Get-DashOnlyLineIndex -Lines $Lines
    if ($rule -lt 1) { return -1 }
    for ($i = $rule - 1; $i -ge 0; $i--) {
        if ("$($Lines[$i])".Trim()) { return $i }
    }
    return -1
}

function Find-WingetTableHeader {
    # Locale-independent detection first (dashed-rule anchor), then the English
    # keyword search as a legacy fallback for output printed without a rule.
    param([string[]]$Lines)
    $idx = Get-TableHeaderIndex -Lines $Lines
    if ($idx -ge 0) { return $idx }
    return Find-TableHeader -Lines $Lines -Columns @('Name', 'Id', 'Version')
}

function Get-HeaderColumnStarts {
    # Structural, locale-independent column detection: the first non-space,
    # then every position where a run of >= MinGap spaces is followed by a
    # non-space. Mirrors OpenUEM's rule of never depending on localized text
    # when a structural property can carry the information; winget's column
    # order (Name, Id, Version[, Available][, Source]) is stable upstream.
    param([string]$Header, [int]$MinGap = 2)
    $starts = @()
    if (-not $Header) { return $starts }
    $first = 0
    while ($first -lt $Header.Length -and $Header[$first] -eq ' ') { $first++ }
    if ($first -ge $Header.Length) { return $starts }
    $starts += $first
    for ($i = $first + 1; $i -lt $Header.Length; $i++) {
        if ($Header[$i] -eq ' ') { continue }
        $gap = 0
        $p = $i - 1
        while ($p -ge 0 -and $Header[$p] -eq ' ') { $gap++; $p-- }
        if ($gap -ge $MinGap) { $starts += $i }
    }
    return $starts
}

function Get-HeaderStarts {
    # Column starts for any locale: prefer real column gaps (>= 2 spaces) and
    # fall back to single-space gaps for locales whose headers are packed.
    param([string]$Header, [int]$MinColumns = 3)
    $starts = @(Get-HeaderColumnStarts -Header $Header -MinGap 2)
    if ($starts.Count -lt $MinColumns) {
        $starts = @(Get-HeaderColumnStarts -Header $Header -MinGap 1)
    }
    return $starts
}

function Get-DataLineCount {
    param([string[]]$Lines, [int]$DataStart)
    $count = 0
    for ($i = $DataStart; $i -lt $Lines.Count; $i++) {
        $line = "$($Lines[$i])"
        if (-not $line.Trim()) { continue }
        if ($line -match '^[-\s]+$') { continue }
        $count++
    }
    return $count
}

function Measure-IdColumnHits {
    # Scores a candidate layout by how many data rows carry a syntactically
    # valid package id in the proposed Id column.
    param([string[]]$Lines, [int]$DataStart, [int]$IdStart, [int]$IdEnd)
    if ($IdEnd -le $IdStart) { return 0 }
    $hits = 0
    for ($i = $DataStart; $i -lt $Lines.Count; $i++) {
        $line = "$($Lines[$i])"
        if (-not $line.Trim()) { continue }
        if ($line -match '^[-\s]+$') { continue }
        if ($line.Length -lt $IdEnd) { continue }
        if (Test-PackageToken -Token $line.Substring($IdStart, $IdEnd - $IdStart).Trim()) { $hits++ }
    }
    return $hits
}

function Resolve-TableColumns {
    # Chooses the Name/Id/Version columns for an arbitrary locale. Candidates
    # are the ASCII synonyms and the structural split; the layout that yields
    # the most valid package ids wins, so a wrong guess can never silently
    # produce garbage rows - it fails loudly instead.
    param(
        [string]$Header,
        [string[]]$Lines,
        [int]$DataStart,
        [string[]]$NameSynonyms,
        [string[]]$IdSynonyms,
        [string[]]$VersionSynonyms
    )
    $candidates = @()
    $synName = Find-HeaderIndex -Header $Header -Synonyms $NameSynonyms
    $synId = Find-HeaderIndex -Header $Header -Synonyms $IdSynonyms
    $synVersion = Find-HeaderIndex -Header $Header -Synonyms $VersionSynonyms
    if ($synName -ge 0 -and $synId -gt $synName -and $synVersion -gt $synId) {
        $candidates += , @($synName, $synId, $synVersion)
    }
    $starts = @(Get-HeaderStarts -Header $Header -MinColumns 3)
    if ($starts.Count -ge 3 -and $starts[1] -gt $starts[0] -and $starts[2] -gt $starts[1]) {
        $candidates += , @($starts[0], $starts[1], $starts[2])
    }
    if ($candidates.Count -eq 0) { return $null }
    if ((Get-DataLineCount -Lines $Lines -DataStart $DataStart) -eq 0) {
        # Header-only table (nothing installed / nothing to upgrade): the
        # layout cannot be scored, so take the first candidate.
        return [pscustomobject]@{
            Name = $candidates[0][0]; Id = $candidates[0][1]; Version = $candidates[0][2]
        }
    }
    $best = $null
    $bestHits = 0
    foreach ($candidate in $candidates) {
        $hits = Measure-IdColumnHits -Lines $Lines -DataStart $DataStart -IdStart $candidate[1] -IdEnd $candidate[2]
        if ($hits -gt $bestHits) { $bestHits = $hits; $best = $candidate }
    }
    if (-not $best) { return $null }
    return [pscustomobject]@{
        Name = $best[0]; Id = $best[1]; Version = $best[2]
    }
}

function Test-PackageSegment {
    param([object]$Value)
    if ($null -eq $Value -or $Value -isnot [string]) { return $false }
    $text = [string]$Value
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text -eq '.' -or $text -eq '..') { return $false }
    if ($text.StartsWith('-') -or $text.StartsWith('~') -or
        $text.StartsWith('/') -or $text.StartsWith('@')) { return $false }
    return $text -match '^[A-Za-z0-9._+:~@-]+\z'
}

function Test-PackageToken {
    param([object]$Token)
    if ($null -eq $Token -or $Token -isnot [string]) { return $false }
    $text = [string]$Token
    if ($text.Length -lt 1 -or $text.Length -gt 255 -or $text.Contains('\')) { return $false }
    $slashCount = @($text.ToCharArray() | Where-Object { $_ -eq '/' }).Count
    if ($slashCount -eq 0) { return Test-PackageSegment -Value $text }
    if ($slashCount -ne 1 -or -not $text.StartsWith('@')) { return $false }
    $parts = $text.Substring(1).Split('/')
    if ($parts.Count -ne 2) { return $false }
    $scopeOk = Test-PackageSegment -Value $parts[0]
    $packageOk = Test-PackageSegment -Value $parts[1]
    return ($scopeOk -and $packageOk)
}

function Get-WingetInstalledInfo {
    param([string[]]$Lines, [string]$Id)
    $start = Find-WingetTableHeader -Lines $Lines
    if ($start -lt 0) { return $null }
    $header = $Lines[$start]
    $cols = Resolve-TableColumns -Header $header -Lines $Lines -DataStart ($start + 1) `
        -NameSynonyms @('Name', 'Nom', 'Nombre', 'Nome', 'Naam', 'Namn', 'Nazwa', 'Nev', 'Nimi', 'Ad') `
        -IdSynonyms @('Id', 'Identifiant', 'Identificador', 'Identyfikator', 'Kennung') `
        -VersionSynonyms @('Vers')
    if (-not $cols) { return $null }
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if (-not $line -or $line.Trim().Length -eq 0 -or $line -match '^[-\s]+$') { continue }
        if ($line.Length -le $cols.Id) { continue }
        $rowId = if ($line.Length -gt $cols.Version) {
            $line.Substring($cols.Id, $cols.Version - $cols.Id).Trim()
        } else { $line.Substring($cols.Id).Trim() }
        if ($rowId -ne $Id) { continue }
        # A version never contains whitespace, so the first token after the
        # version column is the installed version in every locale.
        $version = ''
        if ($line.Length -gt $cols.Version) {
            $tokens = @($line.Substring($cols.Version).Trim() -split '\s+' | Where-Object { $_ })
            if ($tokens.Count -ge 1) { $version = "$($tokens[0])" }
        }
        # Source is deliberately not used as scope. The runner does not guess a
        # scope for restoration; no-scope winget selects the record.
        return @{ id = $rowId; version = $version; scope = 'unknown' }
    }
    return $null
}

# Fail before discovery, process stops, list queries, or changes if logging
# cannot be opened safely.  Log names are unique across concurrent actions.
try {
    Initialize-Logging
} catch {
    Write-ResultSummary -Summary "FAILURE exit=1: secure logging unavailable; action refused: $($_.Exception.Message)" -IncludeStdErr
    exit 1
}

# Validate all server-supplied tokens after secure logging is available but
# before winget discovery, list/version probes, process stops, or changes.
$tokenError = ''
if ($PackageId -and -not (Test-PackageToken -Token $PackageId)) {
    $tokenError = 'unsafe PackageId token'
}
if (-not $tokenError -and $CloseProcesses) {
    foreach ($name in $CloseProcesses.Split(',')) {
        $name = $name.Trim()
        if ($name -and -not (Test-ProcessToken -Value $name)) {
            $tokenError = 'unsafe CloseProcesses token'
            break
        }
    }
}
if ($tokenError) {
    Write-Log "FAILURE: $tokenError" 'Error'
    Write-ResultSummary -Summary "FAILURE exit=2: $tokenError" -IncludeStdErr
    exit 2
}

# ------------------------------------------------------ Chocolatey provider --
# Everything below this block is winget-specific, so the choco provider runs
# its own, explicitly separated flow: the same logging, token validation,
# close step, blacklist contract and summary vocabulary, no winget calls.
if ($Manager -eq 'choco') {
    $script:ChocoRunnerExe = Find-ChocoRunnerExe -Explicit $ChocoExe
    Write-Log "choco resolved to: '$($script:ChocoRunnerExe)'"
    if (-not (Test-ChocoRunner)) {
        Write-Log 'chocolatey not available on this machine' 'Error'
        Write-ResultSummary -Summary 'CHOCO-UNAVAILABLE: chocolatey is not installed on this machine (or its --version probe fails)' -IncludeStdErr
        exit 2
    }

    if ($CloseProcesses) {
        try {
            Stop-ListedProcesses -ProcessNames $CloseProcesses.Split(',') -GraceSeconds $CloseGracePeriodSeconds
        } catch {
            Write-Log "process pre-step failed: $($_.Exception.Message)" 'Error'
            Write-ResultSummary -Summary "FAILURE exit=1 : $($_.Exception.Message)" -IncludeStdErr
            exit 1
        }
    }

    # UpgradeAll blacklist: read before anything is pinned or upgraded.  A
    # policy file that cannot be read fails closed.
    $script:UpgradeBlacklist = @()
    $script:ChocoPinsAdded = @()
    if ($UpgradePolicyFile) {
        if ($Mode -ne 'UpgradeAll') {
            Write-Log "ignoring -UpgradePolicyFile for mode $Mode (UpgradeAll only)"
        } else {
            try {
                $script:UpgradeBlacklist = @(Get-UpgradeBlacklist -Path $UpgradePolicyFile)
            } catch {
                $message = "policy: $($_.Exception.Message)"
                Write-Log $message 'Error'
                Write-ResultSummary -Summary "FAILURE exit=1 : $message" -IncludeStdErr
                exit 1
            }
            Write-Log "policy: $($script:UpgradeBlacklist.Count) blacklisted package id(s) from $UpgradePolicyFile"
        }
    }

    $script:ChocoInstalled = $false
    if ($Mode -eq 'UpgradeAll') {
        $outdatedAll = Get-ChocoOutdatedMap
        if ($null -eq $outdatedAll) {
            Write-ResultSummary -Summary "FAILURE exit=1 : 'choco outdated' failed; cannot determine pending upgrades: $(Get-LogTail)" -IncludeStdErr
            exit 1
        }
        if ($outdatedAll.Count -eq 0) {
            Write-Log 'nothing outdated - machine already up to date'
            Write-Output 'ALREADY-UP-TO-DATE'
            exit 0
        }
        Write-Log "pending choco upgrades: $($outdatedAll.Count)"
    } elseif ($PackageId) {
        if ($Mode -eq 'Upgrade') {
            $outdatedOne = Get-ChocoOutdatedMap
            if ($null -eq $outdatedOne) {
                Write-ResultSummary -Summary "FAILURE exit=1 : 'choco outdated' failed; cannot determine pending upgrades: $(Get-LogTail)" -IncludeStdErr
                exit 1
            }
            if (-not $outdatedOne.ContainsKey($PackageId)) {
                Write-Log "package '$PackageId' has no pending choco upgrade - nothing to do"
                Write-Output "ALREADY-SATISFIED: $PackageId"
                exit 0
            }
            Write-Log "pending choco upgrade: $PackageId -> $($outdatedOne[$PackageId].available)"
        } else {
            # Install/Uninstall/Reinstall: an unreadable list is not proof of
            # absence and must not trigger an install or a removal.
            $installedMap = Get-ChocoInstalledMap
            if ($null -eq $installedMap) {
                Write-ResultSummary -Summary "FAILURE exit=1 : 'choco list' failed; installed state unknown: $(Get-LogTail)" -IncludeStdErr
                exit 1
            }
            $script:ChocoInstalled = $installedMap.ContainsKey($PackageId)
            if ($Mode -eq 'Install' -and $script:ChocoInstalled) {
                Write-Log "package '$PackageId' already installed ($($installedMap[$PackageId])) - nothing to do"
                Write-Output "ALREADY-INSTALLED: $PackageId"
                exit 0
            }
            if ($Mode -eq 'Uninstall' -and -not $script:ChocoInstalled) {
                Write-Log "package '$PackageId' not installed - nothing to remove"
                Write-Output "ALREADY-ABSENT: $PackageId"
                exit 0
            }
            if ($Mode -eq 'Reinstall' -and -not $script:ChocoInstalled) {
                Write-Log "package '$PackageId' not installed - reinstall runs as a plain install"
            }
        }
    }

    $result = Invoke-ChocoAction -ChocoMode $Mode -Id $PackageId
    if ($null -eq $result) {
        $result = @{ Code = -2; Output = @('the choco action did not run') }
    }
    $code = [int]$result.Code
    $comment = Get-LogTail
    if (Test-ChocoRebootRequired -Code $code -Output $result.Output) {
        Write-Log 'success, reboot required' 'Warning'
        Clear-CollectorCache -Reason "$Mode $PackageId (reboot pending)"
        Write-ResultSummary -Summary "REBOOT-REQUIRED: choco reported a reboot requirement: $comment" -IncludeStdErr
        exit 3010
    }
    if ($code -eq 0) {
        Write-Log 'success'
        Clear-CollectorCache -Reason "$Mode $PackageId"
        Write-Output "SUCCESS: $comment"
        exit 0
    }
    # Never swallow a non-zero exit code: it is logged, summarised and returned
    # as the runner's failure exit status.
    Write-Log "failure exit=$code" 'Error'
    Write-ResultSummary -Summary "FAILURE exit=$code : $comment" -IncludeStdErr
    exit 1
}

$script:WingetExe = Find-WingetExe
# Log the resolved executable so a per-user execution alias from another
# profile (possible when the agent runs as SYSTEM) is visible in the log.
Write-Log "winget resolved to: $script:WingetExe"

$commonArgs = @(
    '--silent', '--source', $Source, '--accept-package-agreements',
    '--accept-source-agreements', '--disable-interactivity'
)

if (-not (Test-Winget)) {
    Write-Log 'winget not available on this machine' 'Error'
    Write-ResultSummary -Summary 'WINGET-UNAVAILABLE: winget is not installed on this machine' -IncludeStdErr
    exit 2
}

if ($CloseProcesses) {
    try {
        Stop-ListedProcesses -ProcessNames $CloseProcesses.Split(',') -GraceSeconds $CloseGracePeriodSeconds
    } catch {
        Write-Log "process pre-step failed: $($_.Exception.Message)" 'Error'
        Write-ResultSummary -Summary "FAILURE exit=1 : $($_.Exception.Message)" -IncludeStdErr
        exit 1
    }
}

$packageInstalled = $false
$priorVersion = ''
$priorScope = 'unknown'
if ($PackageId -and ($Mode -eq 'Install' -or $Mode -eq 'Uninstall' -or $Mode -eq 'Reinstall')) {
    # List is timed just like actions.  A failed/ambiguous list is not proof
    # of absence and must not trigger an uninstall or a fresh install.
    $listResult = Invoke-WingetCommand -WingetArgs @('list', '--id', $PackageId, '--exact',
        '--source', $Source, '--disable-interactivity')
    $listLines = @($listResult.Output | ForEach-Object { "$_" })
    # winget list exits nonzero when the id is NOT installed (the same
    # "not found" family the upgrade path treats as no-update). Tolerating
    # that family plus an unrecognized table keeps Install/Uninstall/Reinstall
    # idempotent; every other code fails closed.
    #
    # 0x8A150014 = APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND ("No packages
    # found") is what `winget list --id <id> --exact` returns on a machine that
    # does NOT have the package: without it, a plain Install of a not-yet
    # installed package aborted with "installed-package pre-check failed
    # (exit -1978335212)" instead of installing it (seen on a real fleet).
    $notFoundCodes = @(0x8A15002B, -1978335189, 0x8A150014, -1978335212)
    $absent = $false
    if ($listResult.Code -ne 0) {
        if ($notFoundCodes -contains $listResult.Code) {
            Write-Log "winget list signalled not-found (exit $($listResult.Code)); treating as absent" 'Warning'
            $absent = $true
        } else {
            Write-Log "installed-package pre-check failed (exit $($listResult.Code))" 'Error'
            Write-ResultSummary -Summary "FAILURE exit=$($listResult.Code)$(if (Get-WingetExitMeaning -Code $listResult.Code) { " ($(Get-WingetExitMeaning -Code $listResult.Code))" }) : $(Get-LogTail)" -IncludeStdErr
            exit 1
        }
    } elseif ((Find-WingetTableHeader -Lines $listLines) -lt 0) {
        # Exit 0 but no recognizable table: no rows for this id. Treat as
        # absent rather than failing the whole action.
        Write-Log 'winget list produced no recognizable table; treating as absent' 'Warning'
        $absent = $true
    }
    $info = $null
    if (-not $absent) {
        $info = Get-WingetInstalledInfo -Lines $listLines -Id $PackageId
    }
    if ($info) {
        $packageInstalled = $true
        $priorVersion = "$($info.version)"
        $priorScope = "$($info.scope)"
    }
    if ($Mode -eq 'Install' -and $packageInstalled) {
        Write-Log "package '$PackageId' already installed - nothing to do"
        Write-Output "ALREADY-INSTALLED: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Uninstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - nothing to remove"
        Write-Output "ALREADY-ABSENT: $PackageId"
        exit 0
    }
    if ($Mode -eq 'Reinstall' -and -not $packageInstalled) {
        Write-Log "package '$PackageId' not installed - reinstall runs as a plain install"
    }
}

$uninstallArgs = @(
    'uninstall', '--id', $PackageId, '--silent',
    '--accept-source-agreements', '--disable-interactivity'
)
$uninstallSucceeded = $false

# UpgradeAll blacklist: read it before anything is pinned or upgraded.  A
# policy file that cannot be read fails closed.
$script:UpgradeBlacklist = @()
$script:PinsAdded = @()
if ($UpgradePolicyFile) {
    if ($Mode -ne 'UpgradeAll') {
        Write-Log "ignoring -UpgradePolicyFile for mode $Mode (UpgradeAll only)"
    } else {
        try {
            $script:UpgradeBlacklist = @(Get-UpgradeBlacklist -Path $UpgradePolicyFile)
        } catch {
            $message = "policy: $($_.Exception.Message)"
            Write-Log $message 'Error'
            Write-ResultSummary -Summary "FAILURE exit=1 : $message" -IncludeStdErr
            exit 1
        }
        Write-Log "policy: $($script:UpgradeBlacklist.Count) blacklisted package id(s) from $UpgradePolicyFile"
    }
}

switch ($Mode) {
    'Install' {
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'Upgrade' {
        $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--id', $PackageId, '--exact') + $commonArgs)
        }
    }
    'UpgradeAll' {
        # Blacklisted packages are pinned (blocking) for the duration of the
        # run so 'upgrade --all' skips them; the pin is removed afterwards.
        $pinsReady = Add-UpgradeExclusions -Blacklist $script:UpgradeBlacklist
        try {
            if (-not $pinsReady) {
                Write-Log 'blacklisted packages cannot be protected - refusing the upgrade' 'Error'
                Write-ResultSummary -Summary "FAILURE exit=1 : blacklisted packages cannot be protected: $(Get-LogTail)" -IncludeStdErr
                exit 1
            }
            $result = Invoke-WingetCommand -WingetArgs (@('upgrade', '--all', '--include-unknown') + $commonArgs)
        } finally {
            Remove-UpgradeExclusions
        }
    }
    'Uninstall' {
        $result = Invoke-WingetCommand -WingetArgs $uninstallArgs
    }
    'Reinstall' {
        if ($packageInstalled) {
            $uninstallResult = Invoke-WingetCommand -WingetArgs $uninstallArgs
            if ($uninstallResult.Code -ne 0 -and $uninstallResult.Code -ne 3010) {
                Write-Log "uninstall step of reinstall failed (exit $($uninstallResult.Code))" 'Error'
                Write-ResultSummary -Summary "FAILURE exit=$($uninstallResult.Code)$(if (Get-WingetExitMeaning -Code $uninstallResult.Code) { " ($(Get-WingetExitMeaning -Code $uninstallResult.Code))" }) : $(Get-LogTail)" -IncludeStdErr
                exit 1
            }
            $uninstallSucceeded = $true
            if ($uninstallResult.Code -eq 3010) {
                Write-Log 'uninstall step signalled a reboot - continuing with the install step' 'Warning'
            }
        }
        $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact', '--scope', 'machine') + $commonArgs)
        if ($result.Code -ne 0 -and $result.Code -ne 3010 -and $result.Code -ne 124 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            Write-Log "machine scope failed (exit $($result.Code)), retrying without --scope" 'Warning'
            $result = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact') + $commonArgs)
        }
        if ($uninstallSucceeded -and $result.Code -ne 0 -and $result.Code -ne 3010 -and
            $result.Code -ne 0x8A150109 -and $result.Code -ne -1978334967) {
            $installFailure = $result.Code
            if ($priorVersion) {
                # Restore exactly the recorded version where winget can do
                # so.  No scope is forced because Source is not scope and the
                # pre-check deliberately records scope as unknown.
                Write-Log "reinstall install failed; attempting restoration of prior version $priorVersion" 'Warning'
                $restore = Invoke-WingetCommand -WingetArgs (@('install', '--id', $PackageId, '--exact',
                    '--version', $priorVersion) + $commonArgs)
                if ($restore.Code -eq 0 -or $restore.Code -eq 3010 -or
                    $restore.Code -eq 0x8A150109 -or $restore.Code -eq -1978334967) {
                    Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: install failed after successful uninstall; prior version $priorVersion restoration succeeded" -IncludeStdErr
                } else {
                    Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: package may be removed; prior version $priorVersion restoration failed (exit $($restore.Code))" -IncludeStdErr
                }
            } else {
                Write-ResultSummary -Summary "FAILURE exit=$installFailure : REINSTALL-PARTIAL: package was uninstalled and its prior version is unknown; manual restoration may be required" -IncludeStdErr
            }
            exit 1
        }
    }
}

$code = $result.Code
$comment = Get-LogTail
$exitMeaning = Get-WingetExitMeaning -Code $code
if ($exitMeaning) { $comment = "$exitMeaning | $comment" }
# Verified from microsoft/winget-cli returnCodes.md and installer contracts:
# 3010 = ERROR_SUCCESS_REBOOT_REQUIRED; 0x8A150109 =
# APPINSTALLER_CLI_ERROR_INSTALL_REBOOT_REQUIRED_TO_FINISH.  Other HRESULTs
# are NOT guessed here; REAL-VM VERIFICATION for main remains required for
# any additional reboot codes before they are added.
$rebootCodes = @(3010, 0x8A150109, -1978334967)
$noUpdateCodes = @(65535, -1, -1978335189, 0x8A15002B)
# 0x8A150014 = "No packages found": the id is not installed on this machine at
# all. In an UpgradeAll sweep that is nothing to upgrade, not a failure - the
# inventory can list a package that was removed since the last scan.
$notInstalledCodes = @(0x8A150014, -1978335212)
if ($Mode -eq 'UpgradeAll' -and ($notInstalledCodes -contains $code)) {
    Write-Log 'winget reports the package as not installed - nothing to upgrade'
    Write-Output "SUCCESS: $PackageId is not installed (nothing to upgrade)"
    exit 0
}
if ($Mode -eq 'UpgradeAll' -and ($noUpdateCodes -contains $code)) {
    Write-Log 'no applicable upgrade found - already up to date'
    Write-Output 'SUCCESS: no applicable upgrade (already up to date)'
    exit 0
}
if ($code -eq 0) {
    Write-Log 'success'
    Clear-CollectorCache -Reason "$Mode $PackageId"
    Write-Output "SUCCESS: $comment"
    exit 0
} elseif ($rebootCodes -contains $code) {
    Write-Log 'success, reboot required' 'Warning'
    Clear-CollectorCache -Reason "$Mode $PackageId (reboot pending)"
    Write-ResultSummary -Summary "REBOOT-REQUIRED: $comment" -IncludeStdErr
    exit 3010
} else {
    Write-Log "failure exit=$code" 'Error'
    if ($notInstalledCodes -contains $code -and $Mode -ne 'UpgradeAll') {
        # APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND from `winget install`
        # means the ID is not in the source at all (a typo, or a localized
        # variant such as Mozilla.Firefox.de typed without its publisher).
        # Saying "no packages found" alone sends the operator hunting the
        # machine instead of the id.
        Write-ResultSummary -Summary ("PACKAGE-NOT-FOUND exit=$code : package id '$PackageId' is not in source '$Source' - check the id (e.g. 'Mozilla.Firefox' or a locale variant like 'Mozilla.Firefox.de') and run 'winget source update'. $comment") -IncludeStdErr
        exit 1
    }
    Write-ResultSummary -Summary "FAILURE exit=$code : $comment" -IncludeStdErr
    exit 1
}
