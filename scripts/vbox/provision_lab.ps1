<#
.SYNOPSIS
  TelcoLab VM provisioner - creates the 4-VM VirtualBox topology.

.DESCRIPTION
  Idempotent: adopts an existing VM with the same name (applies settings) or
  creates it from scratch. NEVER touches VMs outside the $LabVMs list -
  other VMs on this host (e.g. kali-linux-*) are left alone.

  Lab design: 3 x intnet (srv/it/ops) + NAT only on EDGE01 nic1.
  Stay on ONE VirtualBox minor version - 7.1 and 7.2 saved states and
  snapshots are incompatible; do not upgrade mid-build.
  All guests: 2048 MB RAM (tune per workload; bump WIN-CL01 to 4096 if it thrashes).

.PARAMETER LabRoot
  Root folder for the lab. Default: <script>\..\.. i.e. TelcoLab\

.PARAMETER Profile
  A = full spec | B = survival (not used for RAM anymore - kept for future
  OS-image swaps). Currently both produce identical VM shells.

.PARAMETER WhatIfOnly
  Print the VBoxManage commands without executing.

.EXAMPLE
  .\provision_lab.ps1 -LabRoot C:\TelcoLab
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LabRoot = (Resolve-Path "$PSScriptRoot\..\..").Path,
    [ValidateSet('A','B')][string]$Profile = 'A',
    [switch]$WhatIfOnly
)

$ErrorActionPreference = 'Stop'
$VBoxManage = 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe'
if (-not (Test-Path $VBoxManage)) {
    $VBoxManage = (Get-Command VBoxManage -ErrorAction SilentlyContinue).Source
}
if (-not $VBoxManage) { throw "VBoxManage.exe not found." }

$VMsDir   = Join-Path $LabRoot 'vms'
$ISOsDir  = Join-Path $LabRoot 'isos'
New-Item -ItemType Directory -Force -Path $VMsDir, $ISOsDir | Out-Null

# ---------------------------------------------------------------- VM specs --
$Specs = @(
    @{
        Name      = 'EDGE01'
        OSType    = 'Debian_64'
        Cpus      = 2
        MemoryMB  = 2048
        DiskMB    = 30720
        ISO       = 'debian-13.8.0-amd64-netinst.iso'
        RTCUTC    = $true
        EFI       = $false
        TPM       = $false
        Nics      = @(
            @{ Attach = 'nat';   Type = '82540EM'; MacAddress = '080027CD40F7'; Pf = @('ssh,tcp,127.0.0.1,2222,,22') },
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-srv'; Type = '82540EM'; MacAddress = '0800275B8ACC' },
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-it';  Type = '82540EM'; MacAddress = '0800270DECF0' },
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-ops'; Type = '82540EM'; MacAddress = '08002738EA19' }
        )
    },
    @{
        Name      = 'DC01'
        OSType    = 'Windows2022_64'
        Cpus      = 2
        MemoryMB  = 2048
        DiskMB    = 40960
        ExtraDisk = @{ File = 'DC01-backup.vdi'; MB = 30720 }  # E: wbadmin target
        ISO       = '26100.32230.260111-0550.lt_release_svc_refresh_SERVER_EVAL_x64FRE_en-us.iso'
        RTCUTC    = $false
        EFI       = $false
        TPM       = $false
        Nics      = @(
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-srv'; Type = '82545EM' }
        )
    },
    @{
        Name      = 'DC02'
        OSType    = 'Windows2022_64'
        Cpus      = 1
        MemoryMB  = 2048
        DiskMB    = 25600
        ISO       = '26100.32230.260111-0550.lt_release_svc_refresh_SERVER_EVAL_x64FRE_en-us.iso'
        RTCUTC    = $false
        EFI       = $false
        TPM       = $false
        Nics      = @(
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-srv'; Type = '82545EM' }
        )
    },
    @{
        Name      = 'WIN-CL01'
        OSType    = 'Windows11_64'
        Cpus      = 2
        MemoryMB  = 4096   # needed for Win11 install; drop to 2560-3072 afterwards
        DiskMB    = 65536
        ISO       = '26100.1742.240906-0331.ge_release_svc_refresh_CLIENT_LTSC_EVAL_x64FRE_en-us.iso'
        RTCUTC    = $false
        EFI       = $true
        TPM       = $true
        BootOrder = @('dvd','disk')   # ISO first until install completes
        Nics      = @(
            @{ Attach = 'intnet'; IntNet = 'intnet-lab-it'; Type = '82540EM' }
        )
    }
)

function Invoke-VBox {
    param([string]$Description, [string[]]$VBoxArgs)
    $cmd = "$VBoxManage $($VBoxArgs -join ' ')"
    if ($WhatIfOnly) { Write-Host "WHATIF: $cmd"; return }
    Write-Host ">> $Description"
    & $VBoxManage @VBoxArgs
    if ($LASTEXITCODE -ne 0) { throw "VBoxManage failed ($LASTEXITCODE): $cmd" }
}

$existing = & $VBoxManage list vms | ForEach-Object {
    if ($_ -match '^"(.+?)"') { $Matches[1] }
}

foreach ($vm in $Specs) {
    $name = $vm.Name
    $base = Join-Path $VMsDir $name

    if ($existing -contains $name) {
        Write-Host "== $name already exists - applying settings only =="
    } else {
        Write-Host "== Creating $name =="
        Invoke-VBox 'createvm' @('createvm','--name',$name,'--ostype',$vm.OSType,
                                 '--basefolder',$VMsDir,'--register')
        # Dynamic VDI disk
        $vdi = Join-Path $base "$name.vdi"
        New-Item -ItemType Directory -Force -Path $base | Out-Null
        Invoke-VBox 'createmedium' @('createmedium','disk','--filename',$vdi,
                                      '--size',[string]$vm.DiskMB,'--format','VDI','--variant','Standard')
        # Storage: SATA for disk + DVD (+ optional extra data disk)
        Invoke-VBox 'storagectl sata' @('storagectl',$name,'--name','SATA','--add','sata',
                                         '--controller','IntelAhci','--portcount','3','--bootable','on')
        Invoke-VBox 'storageattach hdd' @('storageattach',$name,'--storagectl','SATA',
                                           '--port','0','--device','0','--type','hdd','--medium',$vdi)
        # Attach ISO as SATA DVD (port 1)
        $isoPath = Join-Path $ISOsDir $vm.ISO
        if (Test-Path $isoPath) {
            Invoke-VBox 'storageattach dvd' @('storageattach',$name,'--storagectl','SATA',
                                               '--port','1','--device','0','--type','dvddrive','--medium',$isoPath)
        } else {
            Write-Warning "ISO not found: $isoPath - attach manually later"
        }
    }

    # ---- machine settings (applied every run = converges state) ----
    # Skip ALL modifyvm calls on a running VM - VBoxManage refuses them anyway
    # and partial application leaves the config inconsistent.
    $vmState = (& $VBoxManage showvminfo $name --machinereadable 2>$null |
                Select-String '^VMState=').ToString()
    if ($vmState -match 'VMState="?(running|paused|saving|restoring)') {
        Write-Warning "$name is $($Matches[0]) - skipping modifyvm/storage changes. Power off and re-run."
        continue
    }

    $setArgs = @('modifyvm',$name,'--memory',[string]$vm.MemoryMB,'--cpus',[string]$vm.Cpus,
                 '--vram','16','--audio-enabled','off','--clipboard-mode','disabled',
                 '--drag-and-drop','disabled','--rtcuseutc',($(if($vm.RTCUTC){'on'}else{'off'})))
    if ($vm.EFI)  { $setArgs += @('--firmware','efi') }
    if ($vm.TPM)  {
        # VBoxManage 7.1 supports --tpm-type; guard in case of older builds
        try { & $VBoxManage modifyvm $name --tpm-type 2.0 2>$null; if ($LASTEXITCODE -ne 0) { throw 'no tpm' } }
        catch { Write-Warning "$name : TPM flag unsupported on this VBoxManage - enable manually in GUI" }
    }
    # EFI + TPM VMs may need Secure Boot enrolment for the MS-signed shim:
    #   VBoxManage modifynvram $name --filepath < enrolled vars >  (see VBox docs)
    if ($vm.BootOrder) { $setArgs += @('--boot1',$vm.BootOrder[0],'--boot2',$vm.BootOrder[1]) }
    # USB controllers: probe each flag separately, ignore unsupported ones
    foreach ($usb in '--usb-ohci','--usb-ehci','--usb-xhci','--usbehci','--usbxhci') {
        try { & $VBoxManage modifyvm $name $usb on 2>$null | Out-Null } catch {}
    }
    Invoke-VBox 'modifyvm' $setArgs

    # ---- optional extra data disk (e.g. DC01 30 GB backup VDI -> E:) ----
    if ($vm.ExtraDisk) {
        $xvdi = Join-Path $base $vm.ExtraDisk.File
        # widen SATA port count if needed, ignore 'already exists' style errors
        try { & $VBoxManage storagectl $name --name SATA --portcount 3 2>$null | Out-Null } catch {}
        $attached = & $VBoxManage showvminfo $name --machinereadable 2>$null |
                    Select-String -SimpleMatch $xvdi
        if (-not $attached) {
            if (-not (Test-Path $xvdi)) {
                Invoke-VBox 'createmedium extra' @('createmedium','disk','--filename',$xvdi,
                                                    '--size',[string]$vm.ExtraDisk.MB,'--format','VDI','--variant','Standard')
            }
            Invoke-VBox 'storageattach extra' @('storageattach',$name,'--storagectl','SATA',
                                                 '--port','2','--device','0','--type','hdd','--medium',$xvdi)
        }
    }

    # ---- NICs ----
    for ($i = 1; $i -le $vm.Nics.Count; $i++) {
        $nic = $vm.Nics[$i-1]
        if ($nic.Attach -eq 'nat') {
            # natpf rules are not idempotent - delete 'ssh' first if present
            try { & $VBoxManage modifyvm $name '--natpf1' 'delete' 'ssh' 2>$null | Out-Null } catch {}
            $natArgs = @('modifyvm',$name,"--nic$i",'nat',"--nictype$i",$nic.Type)
            if ($nic.MacAddress) { $natArgs += "--macaddress$i"; $natArgs += $nic.MacAddress }
            Invoke-VBox "nic$i nat" $natArgs
            foreach ($pf in $nic.Pf) {
                Invoke-VBox "natpf1 $pf" @('modifyvm',$name,"--natpf1",$pf)
            }
        } else {
            $intArgs = @('modifyvm',$name,"--nic$i",'intnet',"--intnet$i",$nic.IntNet,"--nictype$i",$nic.Type)
            if ($nic.MacAddress) { $intArgs += "--macaddress$i"; $intArgs += $nic.MacAddress }
            Invoke-VBox "nic$i intnet" $intArgs
        }
    }
}

Write-Host ""
Write-Host "Done. VM shells ready under $VMsDir"
Write-Host "Install order: EDGE01 (Debian) -> DC01 -> DC02 -> WIN-CL01 (when ISO ready)"
Write-Host "ISO still needed in isos\ for any VM that reported 'ISO not found'."
