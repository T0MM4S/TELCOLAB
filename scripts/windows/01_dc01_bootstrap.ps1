<#
.SYNOPSIS
  DC01 bootstrap - TelcoLab forest root ad.telcolab.internal

.DESCRIPTION
  Phase-aware; run elevated PowerShell ON DC01 (Windows Server 2025 Core):

    -PrePromote   : rename to DC01 if needed, static IP 10.10.10.11,
                    ICMPv4 firewall rule, install AD-DNS-DHCP roles
    -Promote      : Install-ADDSForest Win2025 functional level (prompts
                    DSRM password), reboots automatically
    -PostPromote  : DNS forwarder->EDGE01, AD-integrated reverse zones,
                    3 DHCP scopes, OU tree, AD Recycle Bin, LAPS schema,
                    PDC time source, E: backup disk, dcdiag verify

  Run order:  -PrePromote  ->  -Promote (auto-reboot)  ->  -PostPromote
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('PrePromote','Promote','PostPromote')]
    [string]$Phase,
    [string]$DomainName   = 'ad.telcolab.internal',
    [string]$NetBIOSName  = 'TELCOLAB',
    [string]$DCIPAddress  = '10.10.10.11',
    [string]$Gateway      = '10.10.10.1',
    [string]$DnsForwarder = '10.10.10.1'
)

$ErrorActionPreference = 'Stop'
$LogDir = 'C:\TelcoLab-Logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Start-Transcript -Path "$LogDir\dc01-$Phase-$(Get-Date -f yyyyMMdd-HHmmss).log" | Out-Null

function Write-Step($m){ Write-Host "`n=== $m ===" -ForegroundColor Cyan }

try {

# ==========================================================================
if ($Phase -eq 'PrePromote') {
# ==========================================================================
    Write-Step 'PRE-PROMOTE: name, static IP, roles'

    # --- hostname must be DC01 before anything else ---
    if ($env:COMPUTERNAME -ne 'DC01') {
        Write-Host "Renaming $env:COMPUTERNAME -> DC01 and restarting."
        Write-Host 'After reboot, log in and re-run:  .\01_dc01_bootstrap.ps1 -Phase PrePromote'
        Rename-Computer -NewName DC01 -Restart
        return
    }

    # --- pick the first UP Ethernet-ish adapter (the intnet-srv NIC) ---
    $Adapter = Get-NetAdapter | Where-Object Status -eq 'Up' |
               Where-Object { $_.InterfaceDescription -notmatch 'Virtual|Loopback' } |
               Select-Object -First 1
    if (-not $Adapter) { $Adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1 }
    if (-not $Adapter) { throw 'No active network adapter found.' }
    Write-Host "Configuring adapter: $($Adapter.Name) ($($Adapter.InterfaceDescription))"
    $ifIndex = $Adapter.ifIndex

    # Remove ONLY the default route; keep any existing address (idempotent).
    Remove-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' `
        -Confirm:$false -ErrorAction SilentlyContinue
    $hasIP = Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 `
             -ErrorAction SilentlyContinue | Where-Object IPAddress -eq $DCIPAddress
    if (-not $hasIP) {
        New-NetIPAddress -InterfaceIndex $ifIndex -IPAddress $DCIPAddress `
            -PrefixLength 24 -DefaultGateway $Gateway -ErrorAction Stop | Out-Null
    } else {
        $hasGW = Get-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' `
                 -ErrorAction SilentlyContinue
        if (-not $hasGW) {
            New-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' `
                -NextHop $Gateway -ErrorAction SilentlyContinue | Out-Null
        }
    }
    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ServerAddresses '127.0.0.1'
    Write-Host "IP: $DCIPAddress/24 gw $Gateway dns 127.0.0.1"
    ipconfig /all | Select-String -Pattern 'IPv4|DNS Servers' | Select-Object -First 8

    # --- ICMPv4 echo rule (Server Core blocks ping by default) ---
    Write-Step 'Firewall: allow ICMPv4 echo from lab range'
    $icmpRule = 'TelcoLab-ICMP-Echo'
    if (-not (Get-NetFirewallRule -DisplayName $icmpRule -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $icmpRule -Direction Inbound -Protocol ICMPv4 `
            -IcmpType 8 -RemoteAddress '10.10.0.0/16' -Action Allow | Out-Null
    }

    # --- roles: AD DS, DNS, DHCP ---
    Write-Step 'Installing roles: AD-Domain-Services, DNS, DHCP'
    Install-WindowsFeature -Name AD-Domain-Services,DNS,DHCP,GPMC -IncludeManagementTools | Out-Null
    Write-Host 'Roles installed. Reboot NOT required before promotion.'
}

# ==========================================================================
if ($Phase -eq 'Promote') {
# ==========================================================================
    Write-Step 'PROMOTE: Install-ADDSForest'
    # NTDS service EXISTS once the AD DS role is installed (stopped) - only a
    # RUNNING NTDS means the server is actually promoted.
    $ntds = Get-Service NTDS -ErrorAction SilentlyContinue
    if ($ntds -and $ntds.Status -eq 'Running') { Write-Host 'Already a DC - skipping promote.' }
    else {
        $safe = Read-Host 'DSRM (Directory Services Restore Mode) password' -AsSecureString
        Install-ADDSForest -DomainName $DomainName -DomainNetbiosName $NetBIOSName `
            -SafeModeAdministratorPassword $safe -InstallDns:$true `
            -ForestMode Win2025 -DomainMode Win2025 -CreateDnsDelegation:$false `
            -Force:$true -NoRebootOnCompletion:$false
        # ^ reboots automatically
    }
}

# ==========================================================================
if ($Phase -eq 'PostPromote') {
# ==========================================================================
    Write-Step 'POST-PROMOTE: DNS, DHCP, OUs, LAPS, Recycle Bin, backup disk'

    Import-Module ActiveDirectory, DnsServer, DhcpServer -ErrorAction SilentlyContinue

    # --- DNS forwarder -> EDGE01 dnsmasq (add only if missing) ---
    Write-Step "DNS forwarder -> $DnsForwarder"
    $fwd = Get-DnsServerForwarder
    $existing = @($fwd.IPAddress | Where-Object { $_ })
    if ($existing -notcontains $DnsForwarder) {
        Set-DnsServerForwarder -IPAddress ($existing + $DnsForwarder) -PassThru | Out-Null
    } else { Write-Host 'Forwarder already configured.' }

    # --- AD-integrated reverse zones for the three lab subnets ---
    Write-Step 'Reverse lookup zones (.10/.20/.30)'
    foreach ($rev in '10.10.10.in-addr.arpa','20.10.10.in-addr.arpa','30.10.10.in-addr.arpa') {
        if (-not (Get-DnsServerZone -Name $rev -ErrorAction SilentlyContinue)) {
            Add-DnsServerPrimaryZone -Name $rev -ReplicationScope Forest `
                -DynamicUpdate Secure | Out-Null
            Write-Host "  + $rev"
        }
    }

    # --- PDC emulator time source: manual peer to EDGE01 chrony ---
    Write-Step 'PDC time source -> EDGE01'
    w32tm /config /manualpeerlist:"$Gateway,0x8" /syncfromflags:manual /reliable:YES /update | Out-Null
    Restart-Service w32time -Force -ErrorAction SilentlyContinue
    w32tm /resync /force 2>$null | Out-Null
    w32tm /query /status | Select-Object -First 6

    # --- DHCP scopes + options ---
    Write-Step 'DHCP scopes'
    $scopes = @(
        @{ Name='Scope-SRV';  Subnet='10.10.10.0'; Start='10.10.10.200'; End='10.10.10.210'; Lease='1.00:00:00'; Desc='Server subnet (static-only policy; tiny pool)' },
        @{ Name='Scope-IT';   Subnet='10.10.20.0'; Start='10.10.20.100'; End='10.10.20.150'; Lease='08:00:00';   Desc='IT admin workstations' },
        @{ Name='Scope-OPS';  Subnet='10.10.30.0'; Start='10.10.30.100'; End='10.10.30.180'; Lease='04:00:00';   Desc='Call center workstations' }
    )
    foreach ($s in $scopes) {
        if (-not (Get-DhcpServerv4Scope -ScopeId $s.Subnet -ErrorAction SilentlyContinue)) {
            Add-DhcpServerv4Scope -Name $s.Name -StartRange $s.Start -EndRange $s.End `
                -SubnetMask '255.255.255.0' -State Active -Description $s.Desc `
                -LeaseDuration $s.Lease | Out-Null
            # Options: 003 router (zone gateway), 006 DNS (both DCs), 015 domain
            $gw = ($s.Subnet -replace '\.0$','.1')
            Set-DhcpServerv4OptionValue -ScopeId $s.Subnet -Router $gw -Force | Out-Null
            # -DnsServer accepts the full list; -Force covers DC02 not existing yet
            Set-DhcpServerv4OptionValue -ScopeId $s.Subnet -DnsServer '10.10.10.11','10.10.10.12' -Force | Out-Null
            Set-DhcpServerv4OptionValue -ScopeId $s.Subnet -DnsDomain $DomainName -Force | Out-Null
            Write-Host "Scope $($s.Name) created ($($s.Subnet)/24 pool $($s.Start)-$($s.End), lease $($s.Lease))"
        } else { Write-Host "Scope $($s.Name) exists - skipping" }
    }
    # NOTE: the SRV pool IS .200-.210 - it is the reservation range itself, so
    # there is nothing extra to exclude. DCs (.11/.12) sit outside all pools.

    # --- Authorize DHCP in AD + security groups + ServerManager state ---
    Write-Step 'DHCP authorization'
    try {
        Add-DhcpServerInDC -DnsName "DC01.$DomainName" -IPAddress $DCIPAddress -ErrorAction Stop
        Write-Host 'DC01 authorized in AD'
    } catch { Write-Host "Add-DhcpServerInDC: $($_.Exception.Message)" }
    try {
        Add-ADGroupMember -Identity 'DHCP Administrators' -Members "DC01$" -ErrorAction Stop
        Add-ADGroupMember -Identity 'DHCP Users' -Members "DC01$" -ErrorAction Stop
    } catch { Write-Host "DHCP group membership: $($_.Exception.Message)" }
    $dhcpKey = 'HKLM:\SOFTWARE\Microsoft\ServerManager\Roles\12'
    if (-not (Test-Path $dhcpKey)) { New-Item -Path $dhcpKey -Force | Out-Null }
    # DHCP DNS update credential (prompted, never stored)
    Write-Step 'DHCP DNS update credential'
    Write-Host 'NOTE: Create TELCOLAB\dhcp_dns account first with DNS update permissions'
    $dnsCred = Get-Credential -Message 'Enter TELCOLAB\dhcp_dns credentials for DHCP DNS updates'
    if ($dnsCred) {
        Set-DhcpServerDnsCredential -ComputerName $DCIPAddress -Credential $dnsCred
        Write-Host 'DHCP DNS update credential configured'
    } else {
        Write-Warning 'No credential provided - DHCP will use computer account for DNS updates'
    }

    # DNS name protection (prevent DHCP from registering names owned by other entities)
    Set-DhcpServerv4DnsSetting -NameProtection $true
    Set-ItemProperty -Path $dhcpKey -Name ConfigurationState -Value 2 -Type DWord
    Write-Host 'DHCP DNS name protection enabled'

    # --- OU tree ---
    Write-Step 'OU hierarchy'
    $domainDN = (Get-ADDomain).DistinguishedName
    function Ensure-OU($name,$parent){
        $dn = "OU=$name,$parent"
        if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'" -ErrorAction SilentlyContinue)) {
            New-ADOrganizationalUnit -Name $name -Path $parent | Out-Null
            Write-Host "  + OU=$name"
        }
    }
    $d = $domainDN
    Ensure-OU 'TelcoLab' $d;            $t = "OU=TelcoLab,$d"
    Ensure-OU 'Users' $t;               $u = "OU=Users,$t"
    foreach ($x in 'IT','CallCenter','Finance','NetworkOps') { Ensure-OU $x $u }
    Ensure-OU 'Workstations' $t;        $w = "OU=Workstations,$t"
    Ensure-OU 'IT-Workstations' $w;     Ensure-OU 'CallCenter-Workstations' $w
    Ensure-OU 'Servers' $t;             $s = "OU=Servers,$t"
    Ensure-OU 'Linux' $s;               Ensure-OU 'Infrastructure' $s
    Ensure-OU 'Groups' $t;              $g = "OU=Groups,$t"
    Ensure-OU 'Global_Role_Groups' $g;  Ensure-OU 'DomainLocal_Resources' $g
    Ensure-OU 'ServiceAccounts' $t;     Ensure-OU 'AdminAccounts' $t
    Ensure-OU 'Disabled_Quarantine' $t

    # --- AD Recycle Bin ---
    Write-Step 'Enabling AD Recycle Bin'
    try {
        Enable-ADOptionalFeature -Identity 'Recycle Bin Feature' `
            -Scope ForestOrConfigurationSet -Target (Get-ADForest).Name `
            -Confirm:$false -ErrorAction Stop
        Write-Host 'Recycle Bin enabled'
    } catch { Write-Host "Recycle Bin: $($_.Exception.Message)" }

    # --- Windows LAPS schema ---
    Write-Step 'Windows LAPS AD schema'
    if (Get-Command Update-LapsADSchema -ErrorAction SilentlyContinue) {
        try { Update-LapsADSchema -Confirm:$false | Out-Null; Write-Host 'LAPS schema updated' }
        catch { Write-Host "LAPS schema: $($_.Exception.Message)" }
    } else {
        Write-Warning 'Update-LapsADSchema not found - install RSAT/LAPS feature, then re-run.'
    }

    # --- E: backup disk (30 GB data VDI attached as SATA port 2) ---
    Write-Step 'Backup disk E:'
    $ePart = Get-Partition -DriveLetter E -ErrorAction SilentlyContinue
    if ($ePart) {
        $eDisk = Get-Disk -Number $ePart.DiskNumber
        if ($eDisk.FriendlyName -match 'DVD|CD-ROM|VBOX CD') {
            # the virtual DVD drive holds E: - move it out of the way first
            Set-Partition -DriveLetter E -NewDriveLetter Z -ErrorAction SilentlyContinue
            Write-Host "Moved DVD ($($eDisk.FriendlyName)) off E:"
        }
    }
    $raw = Get-Disk | Where-Object { $_.PartitionStyle -eq 'RAW' -and [math]::Abs($_.Size/1GB - 30) -lt 2 }
    if ($raw) {
        $raw | Initialize-Disk -PartitionStyle GPT -Confirm:$false
        $part = $raw | New-Partition -UseMaximumSize -DriveLetter E -ErrorAction SilentlyContinue
        if (-not $part) {
            $part = $raw | New-Partition -UseMaximumSize | Set-Partition -NewDriveLetter E -PassThru
        }
        Format-Volume -DriveLetter E -FileSystem NTFS -NewFileSystemLabel 'Backup' -Confirm:$false | Out-Null
        Write-Host 'E: formatted NTFS, label Backup'
    } else {
        $e = Get-Volume -DriveLetter E -ErrorAction SilentlyContinue
        if ($e) { Write-Host "E: already present ($($e.FileSystemLabel)) - leaving untouched" }
        else { Write-Warning 'No RAW ~30 GB disk found - backup VDI may not be attached.' }
    }

    # --- verify ---
    Write-Step 'Verification'
    dcdiag /q | Select-Object -Last 15
    Get-DhcpServerv4Scope | Format-Table ScopeId,Name,State -Auto
    netdom query fsmo | Out-String | Write-Host
    Write-Host "Post-promote complete. Next: 02_dc02_replica.ps1 on DC02."
}

} finally {
    Stop-Transcript | Out-Null
}
