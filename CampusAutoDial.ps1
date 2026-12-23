[CmdletBinding()]
param(
    [switch]$Run,
    [string]$ConnectionName,
    [string]$Username,
    [string]$TaskName = 'CampusNetworkAutoDial',
    [int]$InitialDelaySeconds = 5,
    [int]$WaitForNetworkSeconds = 90,
    [int]$MaxAttempts = 8,
    [int]$RetryDelaySeconds = 10
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$InstallDirectory = Join-Path $env:LOCALAPPDATA 'CampusNetworkAutoDial'
$CredentialPath   = Join-Path $InstallDirectory 'credential.xml'
$InstalledScript  = Join-Path $InstallDirectory 'CampusAutoDial.ps1'
$LogPath          = Join-Path $InstallDirectory 'campus-dial.log'

function Write-Log {
    param([Parameter(Mandatory = $true)][string]$Message)

    try {
        if (-not (Test-Path -LiteralPath $InstallDirectory -PathType Container)) {
            New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null
        }

        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $PID, $Message
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
    catch {
        # Logging must not prevent dialing.
    }
}

function Test-InternetAvailable {
    $ping = New-Object System.Net.NetworkInformation.Ping

    try {
        foreach ($target in @('223.5.5.5', '119.29.29.29', '1.1.1.1')) {
            try {
                $reply = $ping.Send($target, 1500)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    return $true
                }
            }
            catch {
                # Try the next address.
            }
        }

        return $false
    }
    finally {
        $ping.Dispose()
    }
}

function Test-PhysicalLinkUp {
    try {
        $adapter = Get-NetAdapter -ErrorAction Stop |
            Where-Object {
                $_.Status -eq 'Up' -and
                $_.InterfaceDescription -notmatch 'WAN Miniport|PPP|Tunnel|Loopback|Teredo|Pseudo|Virtual'
            } |
            Select-Object -First 1

        return ($null -ne $adapter)
    }
    catch {
        # If adapter inspection is unavailable, let rasdial decide.
        return $true
    }
}

function Test-DialConnectionRoute {
    param([Parameter(Mandatory = $true)][string]$Name)

    try {
        $route = Get-NetRoute `
            -AddressFamily IPv4 `
            -DestinationPrefix '0.0.0.0/0' `
            -ErrorAction Stop |
            Where-Object { $_.InterfaceAlias -eq $Name } |
            Select-Object -First 1

        return ($null -ne $route)
    }
    catch {
        return $false
    }
}

function Invoke-RasDial {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$UserName,
        [Parameter(Mandatory = $true)][System.Security.SecureString]$Password
    )

    $passwordPointer = [IntPtr]::Zero
    $exitCode = 1
    $output = ''
    $oldErrorActionPreference = $ErrorActionPreference

    try {
        $passwordPointer =
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)

        $plainPassword =
            [Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordPointer)

        $rasdial = Join-Path $env:SystemRoot 'System32\rasdial.exe'

        # Prevent redirected native stderr from becoming a terminating error.
        $ErrorActionPreference = 'Continue'
        $output = & $rasdial $Name $UserName $plainPassword 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference

        if ($passwordPointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordPointer)
        }
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = (($output -replace '[\r\n]+', ' ').Trim())
    }
}

function Get-RasDialHint {
    param([int]$ExitCode)

    switch ($ExitCode) {
        623 { return 'Connection name not found. Check the exact name under Network Connections.' }
        691 { return 'Authentication failed. Check the username and password.' }
        720 { return 'No PPPoE server responded. Check the campus link or network cable.' }
        756 { return 'Another dial attempt is already in progress.' }
        default { return '' }
    }
}

function Invoke-AutoDial {
    Write-Log 'Campus dial task started.'

    if (-not (Test-Path -LiteralPath $CredentialPath -PathType Leaf)) {
        throw "Credential file not found: $CredentialPath"
    }

    $credential = Import-Clixml -LiteralPath $CredentialPath
    $name = [string]$credential.ConnectionName
    $user = [string]$credential.Username
    $password = $credential.Password

    if ([string]::IsNullOrWhiteSpace($name)) {
        throw 'The saved connection name is empty.'
    }
    if ([string]::IsNullOrWhiteSpace($user)) {
        throw 'The saved username is empty.'
    }
    if ($password -isnot [System.Security.SecureString]) {
        throw 'The saved password is invalid. Run the installer again.'
    }

    if ($InitialDelaySeconds -gt 0) {
        Start-Sleep -Seconds $InitialDelaySeconds
    }

    if (Test-InternetAvailable) {
        Write-Log 'Internet is already available; dialing is not needed.'
        exit 0
    }

    $networkDeadline = (Get-Date).AddSeconds([Math]::Max(0, $WaitForNetworkSeconds))

    while (-not (Test-PhysicalLinkUp) -and (Get-Date) -lt $networkDeadline) {
        Start-Sleep -Seconds 3
    }

    if (-not (Test-PhysicalLinkUp)) {
        Write-Log 'No active physical link detected; rasdial will still be attempted.'
    }

    $attemptLimit = [Math]::Max(1, $MaxAttempts)

    for ($attempt = 1; $attempt -le $attemptLimit; $attempt++) {
        if (Test-InternetAvailable) {
            Write-Log 'Internet became available before dialing.'
            exit 0
        }

        if (Test-DialConnectionRoute -Name $name) {
            Write-Log "The default route already uses '$name'."
            exit 0
        }

        Write-Log "Dialing '$name' (attempt $attempt of $attemptLimit)."

        $result = Invoke-RasDial `
            -Name $name `
            -UserName $user `
            -Password $password

        if ($result.ExitCode -eq 0) {
            Write-Log 'Dial succeeded.'
            exit 0
        }

        $hint = Get-RasDialHint -ExitCode $result.ExitCode
        $detail = "Dial failed with exit code $($result.ExitCode). $hint Output: $($result.Output)"
        Write-Log -Message $detail.Trim()

        if ($attempt -lt $attemptLimit) {
            Start-Sleep -Seconds ([Math]::Max(1, $RetryDelaySeconds))
        }
    }

    Write-Log 'All dial attempts failed.'
    exit 1
}

function Install-CampusDial {
    if ([string]::IsNullOrWhiteSpace($ConnectionName)) {
        $ConnectionName = (Read-Host 'PPPoE connection name (for example: Broadband Connection)').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($ConnectionName)) {
        throw 'The connection name cannot be empty.'
    }

    if ([string]::IsNullOrWhiteSpace($Username)) {
        $Username = (Read-Host 'Campus network username').Trim()
    }
    if ([string]::IsNullOrWhiteSpace($Username)) {
        throw 'The username cannot be empty.'
    }

    $securePassword = Read-Host 'Campus network password' -AsSecureString
    if ($securePassword.Length -eq 0) {
        throw 'The password cannot be empty.'
    }

    New-Item -ItemType Directory -Path $InstallDirectory -Force | Out-Null

    $sourcePath = [IO.Path]::GetFullPath($PSCommandPath)
    $targetPath = [IO.Path]::GetFullPath($InstalledScript)

    if ($sourcePath -ne $targetPath) {
        Copy-Item -LiteralPath $sourcePath -Destination $targetPath -Force
    }

    # Export-Clixml encrypts SecureString with DPAPI for this Windows user.
    [pscustomobject]@{
        ConnectionName = $ConnectionName
        Username       = $Username
        Password       = $securePassword
    } | Export-Clixml -LiteralPath $CredentialPath -Force

    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    $actionArguments =
        '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden ' +
        '-ExecutionPolicy Bypass -File "' + $InstalledScript + '" -Run'

    $action = New-ScheduledTaskAction `
        -Execute 'powershell.exe' `
        -Argument $actionArguments `
        -WorkingDirectory $InstallDirectory

    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $trigger.Delay = 'PT10S'

    $principal = New-ScheduledTaskPrincipal `
        -UserId $currentUser `
        -LogonType Interactive `
        -RunLevel Limited

    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description 'Dial the campus PPPoE connection at sign-in when Internet is unavailable.' `
        -Force | Out-Null

    Write-Host ''
    Write-Host 'Installation completed.'
    Write-Host "Task name:   $TaskName"
    Write-Host "Runs at:     Sign-in of $currentUser, with a 10-second delay"
    Write-Host "Script:      $InstalledScript"
    Write-Host "Credentials: $CredentialPath"
    Write-Host ''
    Write-Host "Test now:    Start-ScheduledTask -TaskName '$TaskName'"
    Write-Host "View log:    Get-Content '$LogPath' -Tail 30"
}

if ($Run) {
    try {
        Invoke-AutoDial
    }
    catch {
        Write-Log "Unhandled error: $($_.Exception.Message)"
        exit 1
    }
}
else {
    try {
        Install-CampusDial
    }
    catch {
        Write-Host "Installation failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}