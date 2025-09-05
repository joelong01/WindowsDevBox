<# 
.SYNOPSIS
  Create a best-practices Windows VM on Hyper-V (Windows 11 Pro).
.DESCRIPTION
  - Validates admin + virtualization features
  - Enables Hyper-V if needed (prompts for reboot if required)
  - Creates or reuses a virtual switch (External or Internal+NAT)
  - Creates a Gen2 VM with Secure Boot, optional vTPM, Dynamic Memory
  - Attaches ISO and starts the VM
#>

#---------------------------#
#   Helper / Guard Rails    #
#---------------------------#
$ErrorActionPreference = "Stop"

function Assert-Admin {
  $isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
  ).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
  if (-not $isAdmin) {
    Write-Host "Requesting elevation..." -ForegroundColor Yellow
    try {
      # Relaunch this script elevated using the current PowerShell host
      $currentPwsh = (Get-Process -Id $PID).Path
      $args = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$PSCommandPath`"")
      $process = Start-Process -FilePath $currentPwsh -ArgumentList $args -Verb RunAs -PassThru
      if ($process) {
        Write-Host "Script relaunched with elevation. Exiting this instance." -ForegroundColor Green
        exit
      } else {
        throw "Failed to start elevated process."
      }
    } catch {
      throw "Elevation denied or failed. Please re-run this script as Administrator."
    }
  }
}

function Prompt-YesNo($Message, $DefaultYes = $true) {
  $suffix = if ($DefaultYes) { "[Y/n]" } else { "[y/N]" }
  while ($true) {
    $resp = Read-Host "$Message $suffix"
    if ([string]::IsNullOrWhiteSpace($resp)) { return $DefaultYes }
    switch ($resp.Trim().ToLower()) {
      "y" { return $true }
      "yes" { return $true }
      "n" { return $false }
      "no" { return $false }
      default { Write-Host "Please answer y or n." -ForegroundColor Yellow }
    }
  }
}

function Confirm-Action($Message, $DefaultYes = $true) {
  return Prompt-YesNo $Message $DefaultYes
}

function BytesFromHuman($text, $default) {
  if ([string]::IsNullOrWhiteSpace($text)) { return $default }
  if ($text -match '^\d+$') { return [int64]$text } # bytes
  # -match is case-insensitive by default in PowerShell; remove unsupported trailing regex flags
  if ($text -match '^\s*(\d+)\s*(kb|mb|gb|tb)\s*$') {
    try {
      $n = [int64]$matches[1]
      switch ($matches[2].ToLower()) {
        "kb" { return $n * 1KB }
        "mb" { return $n * 1MB }
        "gb" { return $n * 1GB }
        "tb" { return $n * 1TB }
      }
    } catch {
      throw "Size value '$($matches[1])' is too large or invalid."
    }
  }
  throw "Could not parse size '$text'. Try values like 4096MB, 16GB, etc."
}

function Ensure-Windows11Iso {
  param(
    [Parameter(Mandatory=$false)][string] $TargetDir = 'D:\ISO',
    [Parameter(Mandatory=$false)][string] $DefaultFileName = 'Win11_24H2_English_x64.iso'
  )
  # This helper asks if the user wants to download a Windows 11 ISO, accepts a subscription-authenticated URL,
  # and saves it to TargetDir. If the ISO already exists, it is reused.
  Write-Host "\nISO helper" -ForegroundColor Cyan
  Write-Host "We'll store the ISO under $TargetDir. If it already exists, we'll reuse it." -ForegroundColor DarkGray
  New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
  $existing = Get-ChildItem -Path $TargetDir -Filter *.iso -File -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1
  if ($existing) {
    Write-Host "Found existing ISO: $($existing.FullName)" -ForegroundColor Green
    if (Prompt-YesNo "Use this ISO?" $true) {
      return $existing.FullName
    }
  }
  if (-not (Prompt-YesNo "Download a Windows 11 ISO to $TargetDir now?" $true)) {
    return $null
  }
  Write-Host "Paste your subscription download URL (from MSDN/Visual Studio Downloads)." -ForegroundColor Yellow
  Write-Host "Note: The URL may require auth cookies in your browser; direct downloads may not work without signed links." -ForegroundColor DarkYellow
  $url = Read-Host "ISO download URL (leave blank to cancel)"
  if ([string]::IsNullOrWhiteSpace($url)) { return $null }

  $fileName = Read-Host "Save as file name [$DefaultFileName]"
  if ([string]::IsNullOrWhiteSpace($fileName)) { $fileName = $DefaultFileName }
  if (-not ($fileName.ToLower().EndsWith('.iso'))) { $fileName += '.iso' }
  $outPath = Join-Path $TargetDir $fileName

  if (Test-Path $outPath) {
    Write-Host "File already exists: $outPath" -ForegroundColor Green
    if (Prompt-YesNo "Reuse existing file?" $true) { return $outPath }
  }

  if (-not (Prompt-YesNo "Proceed to download to '$outPath'?" $true)) { return $null }

  try {
    Write-Host "Downloading... this may take a while." -ForegroundColor Yellow
    # Prefer BITS for resilience if available, otherwise fallback to Invoke-WebRequest
    if (Get-Command Start-BitsTransfer -ErrorAction SilentlyContinue) {
      Start-BitsTransfer -Source $url -Destination $outPath -DisplayName "Win11 ISO" -Description "Downloading Windows 11 ISO" -ErrorAction Stop
    } else {
      Invoke-WebRequest -Uri $url -OutFile $outPath -UseBasicParsing -ErrorAction Stop
    }
    Write-Host "Downloaded: $outPath" -ForegroundColor Green
    return $outPath
  } catch {
    Write-Host "Download failed: $($_.Exception.Message)" -ForegroundColor Red
    return $null
  }
}

#---------------------------#
#   Pre-Reqs & Hyper-V      #
#---------------------------#
Assert-Admin

Write-Host "Ensuring Hyper-V optional features are enabled..." -ForegroundColor Cyan
$hvFeature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction SilentlyContinue
$whpFeature = Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -ErrorAction SilentlyContinue

if (-not $hvFeature -or $hvFeature.State -ne "Enabled" -or -not $whpFeature -or $whpFeature.State -ne "Enabled") {
  Write-Host "Required virtualization features are not enabled." -ForegroundColor Yellow
  Write-Host "Need: Hyper-V and Windows Hypervisor Platform" -ForegroundColor DarkGray
  if (Prompt-YesNo "Enable required virtualization features now? (requires reboot)" $true) {
    try {
      Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null
      Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-Management-PowerShell -All -NoRestart | Out-Null
      Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All -NoRestart | Out-Null
      Write-Host "Virtualization features enabled. A reboot is required." -ForegroundColor Green
      if (Prompt-YesNo "Reboot now and resume the script afterwards?" $true) {
        Restart-Computer
        return
      } else {
        Write-Host "Please reboot manually, then re-run this script." -ForegroundColor Yellow
        return
      }
    } catch {
      throw "Failed to enable virtualization features: $($_.Exception.Message)"
    }
  } else {
    Write-Host "Required virtualization features are needed for Hyper-V VMs. No changes made." -ForegroundColor Yellow
    return
  }
}

Write-Host "Checking CPU virtualization features..." -ForegroundColor Cyan
function Test-HyperVReadiness {
  $result = [ordered]@{
    DEP                      = $null
    SLAT                     = $null
    VMMonitorModeExtensions  = $null
    FirmwareVirtualization   = $null
    HypervisorPresent        = $null
  }
  try {
    $ci = Get-ComputerInfo -Property HyperVRequirement*,CsName -ErrorAction Stop
    $result.DEP = @('True',$true) -contains $ci.HyperVRequirementDataExecutionPreventionAvailable
    $result.SLAT = @('True',$true) -contains $ci.HyperVRequirementSecondLevelAddressTranslation
    $result.VMMonitorModeExtensions = @('True',$true) -contains $ci.HyperVRequirementVMMonitorModeExtensions
    $result.FirmwareVirtualization  = @('True',$true) -contains $ci.HyperVRequirementVirtualizationFirmwareEnabled
  } catch {
    # Fallback to Win32_Processor and systeminfo parsing if needed
    $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1 *
    if ($cpu -and ($cpu.PSObject.Properties.Name -contains 'SecondLevelAddressTranslationExtensions')) {
      $result.SLAT = [bool]$cpu.SecondLevelAddressTranslationExtensions
    }
    try {
      $sys = systeminfo | Out-String
      if ($sys -match 'Virtualization Enabled In Firmware:\s+Yes') { $result.FirmwareVirtualization = $true }
      if ($sys -match 'Second Level Address Translation:\s+Yes') { $result.SLAT = $true }
      if ($sys -match 'VM Monitor Mode Extensions:\s+Yes') { $result.VMMonitorModeExtensions = $true }
      if ($sys -match 'Data Execution Prevention Available:\s+Yes') { $result.DEP = $true }
    } catch {}
  }
  $result.HypervisorPresent = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue).HypervisorPresent
  return [pscustomobject]$result
}

$hvReq = Test-HyperVReadiness
Write-Host "Virtualization detection results:" -ForegroundColor DarkGray
Write-Host ("  DEP: {0}; SLAT: {1}; VMMonitorMode: {2}; FirmwareVirtualization: {3}; HypervisorPresent: {4}" -f $hvReq.DEP, $hvReq.SLAT, $hvReq.VMMonitorModeExtensions, $hvReq.FirmwareVirtualization, $hvReq.HypervisorPresent) -ForegroundColor DarkGray

if ($hvReq.FirmwareVirtualization -eq $false) {
  Write-Host "Warning: Cannot reliably detect firmware virtualization support." -ForegroundColor Yellow
  Write-Host "If you get errors during VM creation, enable SVM/AMD-V (or Intel VT-x) in BIOS/UEFI." -ForegroundColor DarkYellow
  if (-not (Prompt-YesNo "Continue anyway? (Hyper-V will validate hardware during VM creation)" $true)) {
    Write-Host "Aborted by user. Enable virtualization in BIOS/UEFI if needed, then re-run." -ForegroundColor Yellow
    return
  }
}
if ($hvReq.SLAT -eq $false) {
  Write-Host "Note: SLAT (Second Level Address Translation) not detected." -ForegroundColor DarkYellow
  Write-Host "This is usually fine on modern CPUs - Hyper-V will validate during VM creation." -ForegroundColor DarkGray
}

Import-Module Hyper-V -ErrorAction Stop

#---------------------------#
#      User Input           #
#---------------------------#
$defaultVMName = "Win11-VM"
$defaultVhdSize = "1TB"
$defaultStartupRAM = "32GB"
$defaultMinRAM = "16GB"
$defaultMaxRAM = "80GB"
$defaultVcpu = 12
$defaultSwitchName = "ExternalSwitch"

$vmName = Read-Host "Enter VM name [$defaultVMName]"
if ([string]::IsNullOrWhiteSpace($vmName)) { $vmName = $defaultVMName }

$isoPath = Read-Host "Path to Windows ISO (e.g. D:\ISO\Win11_24H2_English_x64.iso). Leave blank to use the ISO helper."
if ([string]::IsNullOrWhiteSpace($isoPath)) {
  $helperIso = Ensure-Windows11Iso
  if ($helperIso) { $isoPath = $helperIso }
}
if ([string]::IsNullOrWhiteSpace($isoPath)) { 
  throw "No ISO path specified and ISO helper did not provide a valid path." 
}
if (-not (Test-Path $isoPath)) { 
  throw "ISO not found at '$isoPath'. Use a valid path or the ISO helper." 
}

$startupRAMBytes = BytesFromHuman (Read-Host "Startup RAM (e.g. 4GB) [$defaultStartupRAM]") (BytesFromHuman $defaultStartupRAM 0)
$minRAMBytes     = BytesFromHuman (Read-Host "Minimum RAM (e.g. 2GB) [$defaultMinRAM]") (BytesFromHuman $defaultMinRAM 0)
$maxRAMBytes     = BytesFromHuman (Read-Host "Maximum RAM (e.g. 8GB) [$defaultMaxRAM]") (BytesFromHuman $defaultMaxRAM 0)

if ($minRAMBytes -gt $startupRAMBytes) { throw "Minimum RAM cannot exceed Startup RAM." }
if ($maxRAMBytes -lt $startupRAMBytes) { throw "Maximum RAM cannot be less than Startup RAM." }

$vcpu = Read-Host "vCPU count [$defaultVcpu]"
if ([string]::IsNullOrWhiteSpace($vcpu)) { $vcpu = $defaultVcpu }
if (-not ($vcpu -as [int]) -or [int]$vcpu -le 0) { 
  throw "vCPU must be a positive integer." 
}
$vcpu = [int]$vcpu
if ($vcpu -gt (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors) {
  Write-Host "Warning: vCPU count ($vcpu) exceeds host logical processors ($((Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors))." -ForegroundColor Yellow
}

$vhdSizeBytes = BytesFromHuman (Read-Host "VHD size (e.g. 80GB) [$defaultVhdSize]") (BytesFromHuman $defaultVhdSize 0)

Write-Host "`nNetworking will use External vSwitch (bridged to physical NIC) for domain joining." -ForegroundColor Cyan
Write-Host "This gives the VM direct network access needed for company domain/VPN connectivity." -ForegroundColor DarkGray
$netChoice = "1"  # Force external switch for domain joining scenario

#---------------------------#
#     Networking Setup      #
#---------------------------#
$switchName = $null

if ($netChoice -eq "1") {
  # External switch
  $switchName = Read-Host "External vSwitch name [$defaultSwitchName]"
  if ([string]::IsNullOrWhiteSpace($switchName)) { $switchName = $defaultSwitchName }

  $existingSwitch = Get-VMSwitch -SwitchType External -ErrorAction SilentlyContinue | Where-Object Name -eq $switchName
  if ($existingSwitch) {
    Write-Host "Using existing External switch '$switchName'." -ForegroundColor Green
  } else {
    Write-Host "Available physical adapters for external switch:" -ForegroundColor Cyan
    $adapters = Get-NetAdapter | Where-Object { $_.Status -eq "Up" -and $_.Name -notlike "vEthernet*" }
    if ($adapters.Count -eq 0) { throw "No physical network adapters found that are Up." }
    
    $physicalAdapters = @()
    $adapters | ForEach-Object { 
      $physicalAdapters += $_.Name
      Write-Host "  - $($_.Name)" 
    }
    
    $defaultAdapter = $physicalAdapters[0]
    $nic = Read-Host "Enter the physical adapter name to bind (exact) [$defaultAdapter]"
    if ([string]::IsNullOrWhiteSpace($nic)) { $nic = $defaultAdapter }
    if (-not ($adapters | Where-Object Name -eq $nic)) { throw "Adapter '$nic' not found or not Up." }
    if (Confirm-Action "Create External vSwitch '$switchName' on '$nic' now?" $true) {
      Write-Host "Creating External vSwitch '$switchName' on '$nic'..." -ForegroundColor Yellow
      New-VMSwitch -Name $switchName -NetAdapterName $nic -AllowManagementOS $true | Out-Null
      Write-Host "External vSwitch created." -ForegroundColor Green
    } else {
      Write-Host "Declined External vSwitch creation. No changes made." -ForegroundColor Yellow
      return
    }
  }
}
elseif ($netChoice -eq "2") {
  # Internal + NAT
  $switchName = "InternalNATSwitch"
  $existingInternal = Get-VMSwitch -SwitchType Internal -ErrorAction SilentlyContinue | Where-Object Name -eq $switchName
  if (-not $existingInternal) {
    if (Confirm-Action "Create Internal vSwitch '$switchName'?" $true) {
      Write-Host "Creating Internal vSwitch '$switchName'..." -ForegroundColor Yellow
      New-VMSwitch -Name $switchName -SwitchType Internal | Out-Null
    } else {
      Write-Host "Declined Internal vSwitch creation. No changes made." -ForegroundColor Yellow
      return
    }
  } else {
    Write-Host "Using existing Internal switch '$switchName'." -ForegroundColor Green
  }
  # Assign an IP to the vEthernet(switch) adapter and configure NAT if missing.
  $natName = "VMNAT"
  $natPrefix = "192.168.200.0/24"
  $hostIP    = "192.168.200.1"

  # Wait for vEthernet adapter to be available (may take a moment after switch creation)
  $vNic = $null
  $retryCount = 0
  $maxRetries = 10
  do {
    Start-Sleep -Seconds 1
    $vNic = Get-NetAdapter | Where-Object { $_.Name -like "vEthernet ($switchName)*" -and $_.Status -eq "Up" }
    if (-not $vNic) { 
      $vNic = Get-NetAdapter | Where-Object { $_.Name -like "vEthernet ($switchName)*" } | Select-Object -First 1 
    }
    $retryCount++
  } while (-not $vNic -and $retryCount -lt $maxRetries)
  if (-not $vNic) { throw "Could not find the vEthernet adapter for '$switchName' after $maxRetries attempts." }

  $ipExists = Get-NetIPAddress -InterfaceAlias $vNic.Name -ErrorAction SilentlyContinue | Where-Object {$_.IPAddress -eq $hostIP}
  if (-not $ipExists) {
    if (Confirm-Action "Assign $hostIP/24 to '$($vNic.Name)'?" $true) {
      New-NetIPAddress -InterfaceAlias $vNic.Name -IPAddress $hostIP -PrefixLength 24 | Out-Null
    } else {
      Write-Host "Skipped assigning IP to $($vNic.Name). NAT may not work without a host IP." -ForegroundColor Yellow
    }
  }

  $nat = Get-NetNat -Name $natName -ErrorAction SilentlyContinue
  if (-not $nat) {
    if (Confirm-Action "Create NAT '$natName' for $natPrefix?" $true) {
      Write-Host "Creating NAT '$natName' on $natPrefix..." -ForegroundColor Yellow
      New-NetNat -Name $natName -InternalIPInterfaceAddressPrefix $natPrefix | Out-Null
    } else {
      Write-Host "Skipped creating NAT '$natName'." -ForegroundColor Yellow
    }
  } else {
    Write-Host "Using existing NAT '$natName'." -ForegroundColor Green
  }
}
else {
  throw "Invalid network choice."
}

#---------------------------#
#     VM Paths & Create     #
#---------------------------#
$vmHost = Get-VMHost
# Override default paths to use D: drive for better performance and space
$defaultVhdPath = "D:\Hyper-V\Virtual Hard Disks"
$defaultVmPath  = "D:\Hyper-V\Virtual Machines"

# Ensure folders exist
New-Item -ItemType Directory -Force -Path $defaultVmPath | Out-Null
New-Item -ItemType Directory -Force -Path $defaultVhdPath | Out-Null

$vmAlready = Get-VM -Name $vmName -ErrorAction SilentlyContinue
if ($vmAlready) {
  throw "A VM named '$vmName' already exists. Choose a different name or remove the existing VM."
}

$vhdPath = Join-Path $defaultVhdPath "$vmName.vhdx"

if (Confirm-Action "Proceed to create and configure VM '$vmName'?" $true) {
  Write-Host "Creating VM '$vmName'..." -ForegroundColor Cyan
  New-VM -Name $vmName `
    -Generation 2 `
    -MemoryStartupBytes $startupRAMBytes `
    -NewVHDPath $vhdPath `
    -NewVHDSizeBytes $vhdSizeBytes `
    -SwitchName $switchName `
    -Path $defaultVmPath | Out-Null

  # CPU & Memory
  Set-VMProcessor -VMName $vmName -Count $vcpu
  Set-VMMemory -VMName $vmName -DynamicMemoryEnabled $true -MinimumBytes $minRAMBytes -MaximumBytes $maxRAMBytes

  # Firmware (Secure Boot)
  Set-VMFirmware -VMName $vmName -EnableSecureBoot On -SecureBootTemplate "MicrosoftWindows"
} else {
  Write-Host "Declined VM creation. No changes made." -ForegroundColor Yellow
  return
}

# Enable vTPM (required for Windows 11)
Write-Host "Enabling vTPM (required for Windows 11 installation)..." -ForegroundColor Cyan
try {
  # Stop VM first to enable vTPM
  if ((Get-VM -Name $vmName).State -eq "Running") {
    Stop-VM -Name $vmName -Force
    Write-Host "VM stopped to enable vTPM..." -ForegroundColor Yellow
  }
  
  $kp = New-VMKeyProtector -VMName $vmName -NewLocalKeyProtector
  Set-VMKeyProtector -VMName $vmName -KeyProtector $kp
  Enable-VMTPM -VMName $vmName
  Write-Host "vTPM enabled successfully." -ForegroundColor Green
  
  # Verify vTPM is enabled
  $tpmStatus = Get-VMTPM -VMName $vmName
  if ($tpmStatus.Enabled) {
    Write-Host "vTPM verification: Enabled" -ForegroundColor Green
  } else {
    throw "vTPM verification failed"
  }
} catch {
  Write-Host "vTPM setup failed: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host "Windows 11 requires vTPM. You may need to:" -ForegroundColor Yellow
  Write-Host "1. Enable 'Host Guardian Service' Windows feature" -ForegroundColor Yellow
  Write-Host "2. Or bypass Windows 11 requirements during installation" -ForegroundColor Yellow
  if (-not (Prompt-YesNo "Continue without vTPM? (Windows 11 may require manual bypass)" $false)) {
    return
  }
}

# Attach ISO - remove any existing DVD drives first
$dvds = @(Get-VMDvdDrive -VMName $vmName -ErrorAction SilentlyContinue)
if ($dvds.Count -gt 0) { 
  $dvds | ForEach-Object { 
    Remove-VMDvdDrive -VMName $vmName -ControllerNumber $_.ControllerNumber -ControllerLocation $_.ControllerLocation -Confirm:$false 
  }
}
if (Confirm-Action "Attach ISO to VM now?" $true) {
  Add-VMDvdDrive -VMName $vmName -Path $isoPath | Out-Null
}

# Boot order: set DVD drive as first boot device explicitly
$dvd = Get-VMDvdDrive -VMName $vmName -ErrorAction SilentlyContinue
if ($dvd) {
  if (Confirm-Action "Set DVD as first boot device?" $true) {
    Set-VMFirmware -VMName $vmName -FirstBootDevice $dvd
  }
}

# Optional: Nested virtualization (if you plan to run Hyper-V/WSL inside the VM)
if (Prompt-YesNo "Enable nested virtualization for this VM?" $false) {
  # Requires Intel VT-x/AMD-V exposed by host (Intel-only officially supported for nested Hyper-V)
  Set-VMProcessor -VMName $vmName -ExposeVirtualizationExtensions $true
}

# Power on
$vmStarted = $false
if (Confirm-Action "Start VM '$vmName' now?" $true) {
  Start-VM -Name $vmName
  $vmStarted = $true
}
if ($vmStarted) {
  Write-Host "`n✅ VM '$vmName' created and started. Connect via Hyper-V Manager to install Windows from the ISO." -ForegroundColor Green
} else {
  Write-Host "`n✅ VM '$vmName' created. Start it when ready via Hyper-V Manager to install Windows from the ISO." -ForegroundColor Green
}

# Post-hint for NAT:
if ($netChoice -eq "2") {
  Write-Host "If using Internal+NAT, set the VM's NIC to DHCP or assign an IP in 192.168.200.0/24 with gateway 192.168.200.1." -ForegroundColor Cyan
}
