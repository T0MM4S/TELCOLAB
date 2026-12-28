<#
.SYNOPSIS
  DC02 - replica DC for ad.telcolab.internal + DHCP Hot Standby failover.

.DESCRIPTION
  Run elevated PowerShell. Phases:

    On DC02:
      -PreJoin  : rename to DC02 if needed (reboots), static IP 10.10.10.12,
                  DNS -> 10.10.10.11 ONLY, install AD-DNS-DHCP roles
      -Promote  : Install-ADDSDomainController -InstallDns (joins AND promotes
                  in one step - no separate Add-Computer), reboots
      -Post     : DHCP authorization, DNS forwarder -> EDGE01,
                  DNS order 10.10.10.11,127.0.0.1, replication verify

    On DC01 (after DC02 is replicated):
      -Failover : DHCP failover Hot Standby, DC01 = Active partner.
                  NOTE: -ServerRole describes the LOCAL server (-ComputerName
                  target), so DC01 gets 'Active' - 'Standby' would invert it.

  Run order: DC02: -PreJoin -> -Promote (reboot) -> -Post
             DC01: -Failover
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('PreJoin','Promote','Post','Failover')]
    [string]$Phase,
    [string]$DomainName  = 'ad.telcolab.internal',
    [string]$DCIPAddress = '10.10.10.12',
    [string]$Gateway     = '10.10.10.1',
    [string]$PrimaryDNS  = '10.10.10.11',
    [string]$SecondaryDNS = '127.0.0.1'
)

$ErrorActionPreference = 'Stop'
$LogDir = 'C:\TelcoLab-Logs'; New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Start-Transcript -Path "$LogDir\dc02-$Phase-$(Get-Date -f yyyyMMdd-HHmmss).log" | Out-Null

function Write-Step($m){ Write-Host "`n=== $m ===" -ForegroundColor Cyan }

try {

# ==========================================================================
if ($Phase -eq 'PreJoin') {
# ==========================================================================
    Write-Step 'PRE-JOIN: name, static IP, DNS->DC01 only, roles'

    if ($env:COMPUTERNAME -ne 'DC02') {
        Write-Host "Renaming $env:COMPUTERNAME -> DC02 and restarting."
        Write-Host 'After reboot, log in and re-run:  .\02_dc02_replica.ps1 -Phase PreJoin'
        Rename-Computer -NewName DC02 -Restart
        return
    }

    $Adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
    if (-not $Adapter) { throw 'No active network adapter found.' }
    $ifIndex = $Adapter.ifIndex

    Remove-NetRoute -InterfaceIndex $ifIndex -DestinationPrefix '0.0.0.0/0' `
        -Confirm:$false -ErrorAction SilentlyContinue
    $hasIP = Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 `
             -ErrorAction SilentlyContinue | Where-Object IPAddress -eq $DCIPAddress
    if (-not $hasIP) {
        New-NetIPAddress -InterfaceIndex $ifIndex -IPAddress $DCIPAddress `
            -PrefixLength 24 -DefaultGateway $Gateway -ErrorAction Stop | Out-Null
    }
    # DNS = DC01 ONLY - a joining DC must never point at itself or EDGE01
    Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ServerAddresses $PrimaryDNS
    ipconfig /all | Select-String 'IPv4|DNS Servers' | Select-Object -First 6

    # ICMP echo rule (Server Core default blocks ping)
    if (-not (Get-NetFirewallRule -DisplayName 'TelcoLab-ICMP-Echo' -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName 'TelcoLab-ICMP-Echo' -Direction Inbound -Protocol ICMPv4 `
            -IcmpType 8 -RemoteAddress '10.10.0.0/16' -Action Allow | Out-Null
    }

    Write-Step 'Test DC01 reachability BEFORE join'
    Test-NetConnection $PrimaryDNS -Port 53 -InformationLevel Quiet
    Resolve-DnsName $DomainName -Server $PrimaryDNS -ErrorAction SilentlyContinue |
        Select-Object -First 3 Name, IPAddress

    Write-Step 'Installing roles'
    Install-WindowsFeature -Name AD-Domain-Services,DNS,DHCP -IncludeManagementTools | Out-Null
}

# ==========================================================================
if ($Phase -eq 'Promote') {
# ==========================================================================
    Write-Step 'PROMOTE replica DC (join + promote in one step)'
    # NTDS exists (stopped) once the role is installed - Running = promoted
    $ntds = Get-Service NTDS -ErrorAction SilentlyContinue
    if ($ntds -and $ntds.Status -eq 'Running') { Write-Host 'Already DC - skip' }
    else {
        $cred = Get-Credential -Message "Domain admin for $DomainName"
        $safe = Read-Host 'DSRM password' -AsSecureString
        Install-ADDSDomainController -DomainName $DomainName -Credential $cred `
            -InstallDns:$true -NoRebootOnCompletion:$false `
            -SafeModeAdministratorPassword $safe -Force:$true
    }
}

# ==========================================================================
if ($Phase -eq 'Post') {
# ==========================================================================
    Write-Step 'POST: DHCP auth, DNS forwarder, DNS order, replication verify'
    Import-Module ActiveDirectory, DnsServer, DhcpServer -ErrorAction SilentlyContinue

    # --- Authorize DHCP on DC02 ---
    Write-Step 'DHCP authorization on DC02'
    try {
        Add-DhcpServerInDC -DnsName "DC02.$DomainName" -IPAddress $DCIPAddress -ErrorAction Stop
        Write-Host 'DC02 authorized in AD'
    } catch { Write-Host "Add-DhcpServerInDC: $($_.Exception.Message)" }
    # DHCP Administrators/Users are domain local groups created on demand -
    # ensure they exist before adding the DC machine accounts.
    try { Add-DhcpServerSecurityGroup -ErrorAction Stop; Write-Host 'DHCP security groups ensured' }
    catch { Write-Host "Add-DhcpServerSecurityGroup: $($_.Exception.Message)" }
    try {
        Add-ADGroupMember -Identity 'DHCP Administrators' -Members "DC02$" -ErrorAction Stop
        Add-ADGroupMember -Identity 'DHCP Users' -Members "DC02$" -ErrorAction Stop
    } catch { Write-Host "DHCP group membership: $($_.Exception.Message)" }
    $dhcpKey = 'HKLM:\SOFTWARE\Microsoft\ServerManager\Roles\12'
    if (-not (Test-Path $dhcpKey)) { New-Item -Path $dhcpKey -Force | Out-Null }
    Set-ItemProperty -Path $dhcpKey -Name ConfigurationState -Value 2 -Type DWord

    # --- DNS forwarder -> EDGE01 dnsmasq ---
    Write-Step "DNS forwarder -> $Gateway"
    $fwd = Get-DnsServerForwarder
    $existing = @($fwd.IPAddress | Where-Object { $_ })
    if ($existing -notcontains $Gateway) {
        Set-DnsServerForwarder -IPAddress ($existing + $Gateway) -PassThru | Out-Null
    }

    # --- Island-DNS order: prefer DC01, then local DC ---
    $adapter = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
    Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex `
        -ServerAddresses @($PrimaryDNS, $SecondaryDNS)
    Write-Host "DC02 DNS order: $PrimaryDNS , $SecondaryDNS"
    Write-Host 'On DC01 run:  Set-DnsClientServerAddress -ServerAddresses 10.10.10.12,127.0.0.1'

    Write-Step 'Verify replication'
    repadmin /replsummary
    dcdiag /q | Select-Object -Last 10
}

# ==========================================================================
if ($Phase -eq 'Failover') {
# ==========================================================================
    # THIS PHASE RUNS ON DC01 - it creates the failover relationship where
    # DC01 is the local (Active) partner and DC02 the Hot Standby partner.
    Write-Step 'DHCP FAILOVER - run this on DC01'
    if ($env:COMPUTERNAME -ne 'DC01') {
        Write-Warning "You are on $env:COMPUTERNAME - the Failover phase must run on DC01."
        Write-Warning 'Copy this script to DC01 and re-run:  .\02_dc02_replica.ps1 -Phase Failover'
        return
    }
    Import-Module ActiveDirectory, DhcpServer -ErrorAction SilentlyContinue

    # NOTE: Add-DhcpServerv4Failover has no multi-scope parameter - DHCP failover
    # relationships are per-scope by design, so one relationship per scope is correct.
    $scopes = '10.10.10.0','10.10.20.0','10.10.30.0'
    foreach ($sid in $scopes) {
        $name = "failover-$sid"
        if (Get-DhcpServerv4Failover -Name $name -ErrorAction SilentlyContinue) {
            Write-Host "Failover $name exists - skipping"
            continue
        }
        # Confirm this OS's parameter names before splatting
        $params = @{
            Name               = $name
            PartnerServer      = 'DC02.ad.telcolab.internal'
            ScopeId            = $sid
            ComputerName       = 'DC01.ad.telcolab.internal'
            MaxClientLeadTime  = ([TimeSpan]::FromHours(1))
            AutoStateTransition = $true
            StateSwitchInterval = ([TimeSpan]::FromMinutes(5))
            Force              = $true
        }
        $help = (Get-Command Add-DhcpServerv4Failover).Parameters.Keys
        if ($help -contains 'ServerRole') { $params['ServerRole'] = 'Active' }
        elseif ($help -contains 'ServerMode') { $params['ServerMode'] = 'Active' }
        elseif ($help -contains 'Role') { $params['Role'] = 'Active' }
        # ReservePercent 5 = default hot standby reserve; limits new client capacity before full takeover (not renewal delays)
        if ($help -contains 'ReservePercent') { $params['ReservePercent'] = 5 }

        $sec = Read-Host 'Failover shared secret' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            $params['SharedSecret'] = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }

        Write-Host "Creating failover $name on DC01 (Active) <-> DC02 (Standby)"
        Write-Host "Params: $(($params.Keys | Sort-Object) -join ', ')"
        try {
            Add-DhcpServerv4Failover @params
        } catch {
            Write-Warning "Add-DhcpServerv4Failover failed: $($_.Exception.Message)"
            Write-Warning 'Run (Get-Command Add-DhcpServerv4Failover).Parameters.Keys and adjust.'
        }
    }

    Start-Sleep 5
    Get-DhcpServerv4Failover | Format-Table Name,State,PartnerServer -Auto

    # Option 006 -> both DCs on every scope, then force replication
    Write-Step 'DNS option 006 -> .11,.12 + failover replication'
    foreach ($sid in $scopes) {
        Set-DhcpServerv4OptionValue -ScopeId $sid -DnsServer '10.10.10.11','10.10.10.12' -Force | Out-Null
    }
    Invoke-DhcpServerv4FailoverReplication -Force -ErrorAction SilentlyContinue
    repadmin /replsummary
}

} finally {
    Stop-Transcript | Out-Null
}
