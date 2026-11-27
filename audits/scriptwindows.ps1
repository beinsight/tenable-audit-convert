<#
.SYNOPSIS
    Installs and links the Tenable Nessus Agent on a Windows server.

.USAGE
    Install-NessusAgent.ps1 -ENV <INT|VAL|PROD> -NetworkZone <DMZ|DCF>

.EXAMPLE
    Install-NessusAgent.ps1 -ENV PROD -NetworkZone DCF
    Install-NessusAgent.ps1 INT DMZ

.NOTES
    Exit codes:
      0 = success (installed / already installed with good version)
      1 = configuration or prerequisite error (bad parameters, MSI missing)
      2 = installation failed
      3 = linking failed
      4 = unexpected error
#>

param (
    [Parameter(Position = 0)]
    [Alias("ENV")]
    [ValidateSet("INT", "VAL", "PROD")]
    [string]$Environment = "PROD",

    [Parameter(Position = 1)]
    [ValidateSet("DMZ", "DCF")]
    [string]$NetworkZone
)

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# The MSI must be in the same folder as this script. Any file named
# NessusAgent-<version>-*.msi is accepted; if several exist, the highest version is used.
$msiFile = Get-ChildItem -Path $PSScriptRoot -Filter "NessusAgent-*.msi" -File -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -match '\d+\.\d+\.\d+' } |
           Sort-Object { [version]([regex]::Match($_.Name, '\d+\.\d+\.\d+(\.\d+)?').Value) } -Descending |
           Select-Object -First 1
$msiPath     = if ($msiFile) { $msiFile.FullName } else { $null }
$msiFileName = if ($msiFile) { $msiFile.Name } else { $null }
$nessuscli   = "C:\Program Files\Tenable\Nessus Agent\nessuscli.exe"
$serviceName = "Tenable Nessus Agent"

$logDir      = Join-Path $env:ProgramData "NessusAgentInstall"
$logFile     = Join-Path $logDir "Install-NessusAgent.log"
$msiLogFile  = Join-Path $logDir "NessusAgent-msi.log"

# ---------------------------------------------------------------------------
# Logging & Error Management
# ---------------------------------------------------------------------------
if (-not (Test-Path $logDir)) { New-Item -Path $logDir -ItemType Directory -Force | Out-Null }

function Write-Log {
    param (
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet("INFO", "WARN", "ERROR")][string]$Level = "INFO"
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Add-Content -Path $logFile -Value $line
    switch ($Level) {
        "WARN"  { Write-Host $line -ForegroundColor Yellow }
        "ERROR" { Write-Host $line -ForegroundColor Red }
        default { Write-Host $line }
    }
}

function Exit-Script {
    param ([int]$Code, [string]$Message)
    if ($Code -eq 0) { Write-Log $Message "INFO" } else { Write-Log $Message "ERROR" }
    Write-Log "Script finished with exit code $Code."
    exit $Code
}

# Runs nessuscli, captures stdout + stderr into the log, returns output and exit code
function Invoke-NessusCli {
    param ([Parameter(Mandatory)][string[]]$Arguments)

    # Hide the key from the log
    $safeArgs = ($Arguments | ForEach-Object { if ($_ -like "--key=*") { "--key=********" } else { $_ } }) -join " "
    Write-Log "Running: nessuscli $safeArgs"

    $output = & $nessuscli @Arguments 2>&1 | ForEach-Object { $_.ToString() }
    $code   = $LASTEXITCODE
    foreach ($l in $output) { if ($l.Trim()) { Add-Content -Path $logFile -Value "    | $l" } }
    Write-Log "nessuscli exited with code $code."

    [pscustomobject]@{ ExitCode = $code; Output = ($output -join "`n") }
}

trap {
    Write-Log "Unhandled error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" "ERROR"
    Write-Log "Script finished with exit code 4."
    exit 4
}

Write-Log "===== Nessus Agent deployment started on $env:COMPUTERNAME ====="
Write-Log "Parameters: ENV=$Environment, NetworkZone=$(if ($NetworkZone) { $NetworkZone } else { '<none>' })"

# ---------------------------------------------------------------------------
# 1. Resolve environment settings
# ---------------------------------------------------------------------------
$Environment = $Environment.ToUpper()

# NetworkZone is required for every environment (INT, VAL and PROD all have DMZ and DCF)
if (-not $NetworkZone) {
    Exit-Script 1 "NetworkZone (DMZ|DCF) is required (ENV=$Environment)."
}

switch ("$Environment-$NetworkZone") {
    "INT-DCF"            { $srv = "fr0-8ae2-i03.eu-v.airbus-v.corp"; $port = 443; $key = "40221f125529654462d079d974254697f03fe6326cb5e250cfff33783c4e3ade" }
    "INT-DMZ"            { $srv = "<INT-DMZ-SCANNER-FQDN>"; $port = 443; $key = "<INT-DMZ-LINKING-KEY>" }
    "VAL-DMZ"            { $srv = "frz-8ae2-v002.aivdmz.local"; $port = 443; $key = "44aac6817091c01853e2afa9349001b4388706460a8842ae88a82370de25472c" }
    "VAL-DCF"            { $srv = "fr0-8ae2-v03.eu-v.airbus-v.corp"; $port = 443; $key = "62d2190a1d29ef0e2b9c1dbc066fef8e26921de3e1aab4df78251e4ea2c82f65" }
    "PROD-DCF"           { $srv = "fr0-8ae2-p09.eu.airbus.corp"; $port = 443; $key = "9a6b46b1938a83cf4189876ac88f3af099231fe5000e07288054ef334bd3fea9" }
    "PROD-DMZ"           { $srv = "frz-8ae2-p010.aidmz.local"; $port = 443; $key = "7bec49c4db3bb796bdde769f9c7d9057c2dc47f2e5361d8e3c8eb79a4d812f7c" }
    default              { Exit-Script 1 "No configuration found for ENV=$Environment / NetworkZone=$NetworkZone." }
}
if ($srv -like "<*" -or $key -like "<*") {
    Exit-Script 1 "Server/key for $Environment-$NetworkZone is still a placeholder. Fill it in the configuration table."
}
$grp      = "All,_NEW"
$envLabel = "$Environment ($NetworkZone)"
Write-Log "Target: $envLabel -> $($srv):$port, group(s): $grp"

# ---------------------------------------------------------------------------
# 2. Installer file check
# ---------------------------------------------------------------------------
if (-not $msiPath -or -not (Test-Path -Path $msiPath)) {
    Exit-Script 1 "No installer matching 'NessusAgent-*.msi' found in $PSScriptRoot. Installation aborted."
}
Write-Log "Using installer: $msiPath"

$targetVersion = $null
if ($msiFileName -match '(\d+\.\d+\.\d+)') { $targetVersion = $matches[1] }
if (-not $targetVersion) {
    Exit-Script 1 "Cannot determine target version from file name '$msiFileName'."
}
Write-Log "Target agent version: $targetVersion"

# ---------------------------------------------------------------------------
# 3. Installation Check
# ---------------------------------------------------------------------------
$installed = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*" -ErrorAction SilentlyContinue |
             Where-Object { $_.DisplayName -like "*Nessus Agent*" } |
             Select-Object -First 1

if ($installed) {
    # DisplayVersion (e.g. 11.1.0.20277) is more detailed than the MSI file name (11.1.0)
    if ($installed.DisplayVersion -like "$targetVersion*") {
        # Agent already installed with good version: end of script
        Exit-Script 0 "Nessus Agent $($installed.DisplayVersion) is already installed (expected $targetVersion). Nothing to do."
    }
    else {
        # Agent already installed without good version: warning message
        Write-Log "Nessus Agent is already installed but version is $($installed.DisplayVersion) (expected $targetVersion). No action taken." "WARN"
        Write-Log "Script finished with exit code 0."
        exit 0
    }
}

# Agent not installed: installation needs to be done
Write-Log "Nessus Agent is not installed. Installation required."

# Network connectivity test (non-blocking)
Write-Log "Checking connectivity to $srv on port $port..."
$networkCheck = Test-NetConnection -ComputerName $srv -Port $port -WarningAction SilentlyContinue
if (-not $networkCheck.TcpTestSucceeded) {
    Write-Log "Cannot reach $srv on port $port. Proceeding with installation anyway." "WARN"
}
else {
    Write-Log "Connectivity to $srv`:$port OK."
}

# ---------------------------------------------------------------------------
# 4. Installation
# ---------------------------------------------------------------------------
Write-Log "Installing Nessus Agent $targetVersion from $msiPath ..."
$msiArgs = "/i `"$msiPath`" /qn /norestart /L*v `"$msiLogFile`""
$process = Start-Process -FilePath "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru
$msiExit = $process.ExitCode
Write-Log "msiexec exited with code $msiExit."

# 0 = success, 3010 = success (reboot required)
if ($msiExit -ne 0 -and $msiExit -ne 3010) {
    $hint = if ($msiExit -eq 1618) { " (another installation is already in progress)" } else { "" }
    # Error capture: write installer error code and the tail of the MSI log
    Write-Log "Installer error code: $msiExit$hint" "ERROR"
    if (Test-Path $msiLogFile) {
        Write-Log "Last MSI log lines:" "ERROR"
        Get-Content $msiLogFile -Tail 20 | ForEach-Object { Add-Content -Path $logFile -Value "    | $_" }
    }
    Exit-Script 2 "Installation FAILED. MSI exit code: $msiExit."
}
if ($msiExit -eq 3010) { Write-Log "Installation succeeded; a reboot is required." "WARN" }

# Service verification
Start-Sleep -Seconds 5
$service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
if (-not $service -or $service.Status -ne "Running") {
    $state = if ($service) { $service.Status } else { "not found" }
    Exit-Script 2 "Installation FAILED. Service '$serviceName' state: $state."
}
Write-Log "Service '$serviceName' is running."

# ---------------------------------------------------------------------------
# 5. Link status verification
# ---------------------------------------------------------------------------
Write-Log "Querying agent link status (nessuscli agent status)..."
$status = Invoke-NessusCli -Arguments @("agent", "status")

$isLinked = ($status.Output -notmatch "Not linked") -and
            ($status.Output -match "Link status:\s*Connected|Linked to:\s*\S")

if ($isLinked) {
    Write-Log "Agent is already Linked/Connected. Skipping linking to avoid duplicate assets / Agent ID reset."
}
else {
    Write-Log "Agent is not linked. Linking to $srv`:$port (group(s): $grp)..."
    $link = Invoke-NessusCli -Arguments @("agent", "link", "--key=$key", "--host=$srv", "--port=$port", "--groups=$grp", "--offline-install")
    if ($link.ExitCode -ne 0) {
        Exit-Script 3 "Linking FAILED (nessuscli exit code $($link.ExitCode)). Output: $($link.Output)"
    }
    Write-Log "Agent linked successfully."
}

# ---------------------------------------------------------------------------
# 6. Lower resource priorities
# ---------------------------------------------------------------------------
foreach ($setting in @("process_priority=low", "plugin_load_performance_mode=low", "scan_performance_mode=low")) {
    $r = Invoke-NessusCli -Arguments @("fix", "--set", $setting)
    if ($r.ExitCode -ne 0) { Write-Log "Could not apply setting '$setting'." "WARN" }
}

Exit-Script 0 "Successfully installed Nessus Agent v$targetVersion on $envLabel. Group(s): $grp."
