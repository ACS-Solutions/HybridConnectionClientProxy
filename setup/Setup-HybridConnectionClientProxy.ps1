#!/usr/bin/env pwsh
#Requires -Version 7.4
<#
.SYNOPSIS
    Sets up Hybrid Connection Client Proxy on this machine with certificate sign-in to Entra ID (#33).

.DESCRIPTION
    Signs you in to Azure, lets you choose hybrid connections and local ports, and then:
      - makes a certificate for this machine (Windows: LocalMachine\My, private key not exportable; Linux: a PEM
        file readable only by you), valid for a year;
      - in each tenant, finds or creates this machine's app registration, "Hybrid Connection Client Proxy
        (<MACHINE>)", with the certificate as its only credential;
      - grants the app Azure Relay Sender on the chosen hybrid connections only;
      - writes the proxies into appsettings.<MACHINE>.json, keeping any other proxies there, shared-key ones
        included, after backing the file up;
      - installs (or reinstalls) the service with HybridConnectionClientProxy install.

    Run it again to add or remove hybrid connections, to renew the certificate, or with -Remove to take away
    everything it made. Your own sign-in is used only while the script runs; the service signs in with the
    certificate. The script never creates or reads a shared access key.

.PARAMETER ConfigDir
    The configuration folder. Default: C:\ProgramData\HybridConnectionClientProxy on Windows,
    ~/.config/hybridconnectionclientproxy on Linux. Created if missing.

.PARAMETER ServiceName
    The service (Windows) or systemd user unit (Linux) name, passed to install as --name.

.PARAMETER ServiceAccount
    Windows only: the account the service runs as, passed to install as --account. Default: its own virtual
    account, NT SERVICE\<name>.

.PARAMETER UseDeviceAuthentication
    Sign in with a device code, for a machine without a browser.

.PARAMETER Tenant
    The tenants to set up (IDs or domains), instead of choosing from a list. With -Remove, the tenants to remove
    this machine from. Tenants already in the configuration are always included when setting up.

.PARAMETER RenewCertificate
    Make a new certificate now, even if the current one has more than 30 days left.

.PARAMETER Remove
    Remove this machine's role assignments and apps, its proxies in the configuration, and its certificate once
    nothing uses it. Shared-key proxies are left alone.

.PARAMETER SkipInstall
    Write the configuration but don't run install (or uninstall). An old certificate is then kept until the
    next run, since a running service may still use it.

.PARAMETER ProgramPath
    The HybridConnectionClientProxy program. Default: the one beside this script, as in a release.

.EXAMPLE
    # Windows, in an elevated PowerShell 7, from the folder the release was extracted to
    & "C:\Program Files\HybridConnectionClientProxy\Setup-HybridConnectionClientProxy.ps1"

.EXAMPLE
    # Linux, without a browser
    ~/.local/lib/hybridconnectionclientproxy/Setup-HybridConnectionClientProxy.ps1 -UseDeviceAuthentication
#>
[CmdletBinding()]
param(
	[string] $ConfigDir,
	[string] $ServiceName,
	[string] $ServiceAccount,
	[switch] $UseDeviceAuthentication,
	[string[]] $Tenant,
	[switch] $RenewCertificate,
	[switch] $Remove,
	[switch] $SkipInstall,
	[string] $ProgramPath
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# The role the apps get, scoped to each chosen hybrid connection
$script:SenderRoleName = 'Azure Relay Sender'
# A certificate this close to expiry is renewed (the proxy itself warns from 30 days)
$script:RenewWithin = [timespan]::FromDays( 30 )
$script:CertificateLifetimeYears = 1
# The first local port offered when none is configured
$script:FirstPort = 14331
$script:ArmApiVersion = '2022-04-01'
$script:RelayApiVersion = '2021-11-01'
$script:RequiredModules = @( 'Az.Accounts', 'Az.Resources' )

#region Pure functions: no Azure, no prompts; covered by setup/tests

function Get-MachineAppName {
	<# The display name of this machine's app registration, in every tenant. #>
	[OutputType( [string] )]
	param( [Parameter( Mandatory )] [string] $MachineName )
	"Hybrid Connection Client Proxy ($MachineName)"
}

function ConvertTo-NormalisedThumbprint {
	<# Hex digits only, upper case, as the proxy compares thumbprints. #>
	[OutputType( [string] )]
	param( [AllowNull()] [AllowEmptyString()] [string] $Thumbprint )
	if( -not $Thumbprint ) { return '' }
	( $Thumbprint -replace '[^0-9A-Fa-f]', '' ).ToUpperInvariant()
}

function Get-JsonMember {
	<# A member of a parsed JSON object, matched without regard to case, as .NET configuration does. #>
	param( [AllowNull()] $Object, [Parameter( Mandatory )] [string] $Name )
	if( $Object -isnot [System.Collections.IDictionary] ) { return $null }
	foreach( $key in @( $Object.Keys ) )
	{
		if( [string]::Equals( $key, $Name, [StringComparison]::OrdinalIgnoreCase ) )
		{
			# An array is returned item by item, as any PowerShell output is: callers wrap it in @()
			return $Object[$key]
		}
	}
	$null
}

function Set-JsonMember {
	<# Sets a member of a parsed JSON object, replacing one whose name differs only in case. #>
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Object, [Parameter( Mandatory )] [string] $Name, [AllowNull()] $Value )
	foreach( $key in @( $Object.Keys ) )
	{
		if( [string]::Equals( $key, $Name, [StringComparison]::OrdinalIgnoreCase ) )
		{
			$Object[$key] = $Value
			return
		}
	}
	$Object[$Name] = $Value
}

function Remove-JsonMember {
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Object, [Parameter( Mandatory )] [string] $Name )
	foreach( $key in @( $Object.Keys ) )
	{
		if( [string]::Equals( $key, $Name, [StringComparison]::OrdinalIgnoreCase ) ) { $Object.Remove( $key ) }
	}
}

function Copy-Setting {
	<# A deep copy of parsed settings. #>
	[OutputType( [System.Collections.IDictionary] )]
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings )
	$Settings | ConvertTo-Json -Depth 32 | ConvertFrom-Json -AsHashtable
}

function ConvertFrom-HybridConnectionString {
	<#
	The hybrid connection a connection string names: its namespace host and entity path, a key identifying the
	pair, and whether it carries a shared access key. $null if it names no hybrid connection.
	#>
	param( [AllowNull()] [AllowEmptyString()] [string] $ConnectionString )
	if( -not $ConnectionString ) { return $null }

	$parts = @{}
	foreach( $pair in $ConnectionString -split ';' )
	{
		if( $pair -match '^\s*([^=]+?)\s*=\s*(.*?)\s*$' ) { $parts[$Matches[1]] = $Matches[2] }
	}
	$endpoint = $parts['Endpoint']
	$entityPath = $parts['EntityPath']
	$uri = $null
	if( -not $endpoint -or -not $entityPath -or -not [uri]::TryCreate( $endpoint, [UriKind]::Absolute, [ref] $uri ) ) { return $null }

	$namespaceHost = $uri.Host.ToLowerInvariant()
	[pscustomobject]@{
		NamespaceHost = $namespaceHost
		EntityPath    = $entityPath
		Key           = Get-HybridConnectionKey -NamespaceHost $namespaceHost -EntityPath $entityPath
		HasKey        = [bool]( $parts['SharedAccessKey'] -or $parts['SharedAccessKeyName'] -or $parts['SharedAccessSignature'] )
		KeyName       = $parts['SharedAccessKeyName']
	}
}

function Get-HybridConnectionKey {
	<# Identifies a hybrid connection across the configuration and Azure: namespace host and entity path. #>
	[OutputType( [string] )]
	param( [Parameter( Mandatory )] [string] $NamespaceHost, [Parameter( Mandatory )] [string] $EntityPath )
	"$( $NamespaceHost.ToLowerInvariant() )/$( $EntityPath.ToLowerInvariant() )"
}

function Format-Scope {
	<# A hybrid connection's resource ID as namespace/hybrid connection, for messages; any other scope as it is. #>
	[OutputType( [string] )]
	param( [Parameter( Mandatory )] [string] $Scope )
	if( $Scope -match '/providers/Microsoft\.Relay/namespaces/([^/]+)/hybridConnections/([^/]+)/?$' ) { return "$( $Matches[1] )/$( $Matches[2] )" }
	$Scope
}

function New-KeylessConnectionString {
	<# A connection string without a key: the proxy then signs in with Entra ID. #>
	[OutputType( [string] )]
	param( [Parameter( Mandatory )] [string] $NamespaceHost, [Parameter( Mandatory )] [string] $EntityPath )
	"Endpoint=sb://$NamespaceHost/;EntityPath=$EntityPath"
}

function Get-ProxyList {
	<# The proxies in parsed settings, one by one: wrap the call in @() for a list. #>
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings )
	$appSettings = Get-JsonMember $Settings 'AppSettings'
	Get-JsonMember $appSettings 'Proxies' | Where-Object { $null -ne $_ }
}

function Set-ProxyList {
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings, [Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Proxies )
	$appSettings = Get-JsonMember $Settings 'AppSettings'
	if( $appSettings -isnot [System.Collections.IDictionary] )
	{
		$appSettings = [ordered]@{}
		Set-JsonMember -Object $Settings -Name 'AppSettings' -Value $appSettings
	}
	Set-JsonMember -Object $appSettings -Name 'Proxies' -Value ( [object[]] $Proxies )
}

function Get-ProxyEntraId {
	<# A proxy's own EntraId section, if it signs in with a certificate; otherwise $null. #>
	param( [AllowNull()] $Proxy )
	$entraId = Get-JsonMember $Proxy 'EntraId'
	if( $entraId -isnot [System.Collections.IDictionary] ) { return $null }
	if( -not [string]::Equals( [string]( Get-JsonMember $entraId 'Method' ), 'Certificate', [StringComparison]::OrdinalIgnoreCase ) ) { return $null }
	$entraId
}

function Test-ManagedProxy {
	<#
	Whether this script manages a proxy: it has an EntraId section of its own, signing in with a certificate as one
	of the given apps (this machine's). Proxies with keys, or using the global EntraId, are never managed.
	#>
	[OutputType( [bool] )]
	param( [AllowNull()] $Proxy, [Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $ClientId )
	$entraId = Get-ProxyEntraId $Proxy
	if( $null -eq $entraId ) { return $false }
	$id = [string]( Get-JsonMember $entraId 'ClientId' )
	[bool]( $id -and ( $ClientId | Where-Object { [string]::Equals( $_, $id.Trim(), [StringComparison]::OrdinalIgnoreCase ) } ) )
}

function Get-ConfiguredTenant {
	<# The tenants named by proxies that sign in with a certificate of their own. #>
	[OutputType( [string[]] )]
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings )
	$tenants = foreach( $proxy in ( Get-ProxyList $Settings ) )
	{
		$entraId = Get-ProxyEntraId $proxy
		if( $entraId -and ( Get-JsonMember $entraId 'TenantId' ) ) { ( [string]( Get-JsonMember $entraId 'TenantId' ) ).Trim().ToLowerInvariant() }
	}
	, @( $tenants | Select-Object -Unique )
}

function Get-ProxyCertificateReference {
	<# The certificates the managed proxies name: each @{ CertificateThumbprint } or @{ CertificatePath }. #>
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings, [Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $ClientId )
	$seen = @{}
	$references = foreach( $proxy in ( Get-ProxyList $Settings ) )
	{
		if( -not ( Test-ManagedProxy $proxy -ClientId $ClientId ) ) { continue }
		$entraId = Get-ProxyEntraId $proxy
		$thumbprint = ConvertTo-NormalisedThumbprint ( Get-JsonMember $entraId 'CertificateThumbprint' )
		$path = [string]( Get-JsonMember $entraId 'CertificatePath' )
		if( $thumbprint -and -not $seen.ContainsKey( "T:$thumbprint" ) )
		{
			$seen["T:$thumbprint"] = $true
			[ordered]@{ CertificateThumbprint = $thumbprint }
		}
		elseif( $path -and -not $seen.ContainsKey( "P:$path" ) )
		{
			$seen["P:$path"] = $true
			[ordered]@{ CertificatePath = $path }
		}
	}
	, @( $references )
}

function Test-CertificateReferenced {
	<# Whether any proxy at all names this certificate. #>
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings, [Parameter( Mandatory )] [System.Collections.IDictionary] $Reference )
	$thumbprint = ConvertTo-NormalisedThumbprint $Reference['CertificateThumbprint']
	$path = [string] $Reference['CertificatePath']
	$entraIds = @( Get-JsonMember ( Get-JsonMember $Settings 'AppSettings' ) 'EntraId' ) +
		@( Get-ProxyList $Settings | ForEach-Object { Get-JsonMember $_ 'EntraId' } )
	foreach( $entraId in $entraIds )
	{
		if( $entraId -isnot [System.Collections.IDictionary] ) { continue }
		if( $thumbprint -and ( ConvertTo-NormalisedThumbprint ( Get-JsonMember $entraId 'CertificateThumbprint' ) ) -eq $thumbprint ) { return $true }
		if( $path -and [string]( Get-JsonMember $entraId 'CertificatePath' ) -eq $path ) { return $true }
	}
	$false
}

function New-ManagedProxy {
	<# A proxy entry for a chosen hybrid connection, signing in with this machine's certificate. #>
	[OutputType( [System.Collections.IDictionary] )]
	param(
		[Parameter( Mandatory )] $Selection,
		[Parameter( Mandatory )] [string] $TenantId,
		[Parameter( Mandatory )] [string] $ClientId,
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Certificate,
		[AllowNull()] $Existing
	)
	$proxy = [ordered]@{}
	if( $Selection.Name ) { $proxy['Name'] = $Selection.Name }
	$proxy['HybridConnectionString'] = New-KeylessConnectionString -NamespaceHost $Selection.NamespaceHost -EntityPath $Selection.EntityPath
	$listenAddress = Get-JsonMember $Existing 'ListenIPAddress'
	if( $listenAddress ) { $proxy['ListenIPAddress'] = $listenAddress }
	$proxy['ListenPort'] = [int] $Selection.ListenPort

	$entraId = [ordered]@{ Method = 'Certificate'; TenantId = $TenantId; ClientId = $ClientId }
	foreach( $key in $Certificate.Keys ) { $entraId[$key] = $Certificate[$key] }
	$proxy['EntraId'] = $entraId
	$proxy
}

function Merge-ProxyConfiguration {
	<#
	The settings with one tenant's managed proxies made to match the selection: managed proxies not selected are
	dropped, selected ones updated in place, new ones added at the end. A proxy with a key is kept unless its
	selection says ReplaceKeyed, when the managed proxy takes its place; a keyed hybrid connection selected without
	ReplaceKeyed isn't added a second time. Everything else, the global EntraId and other tenants' proxies
	included, is kept as it was. The input isn't changed.

	Each selection: NamespaceHost, EntityPath, Key (Get-HybridConnectionKey), ListenPort, Name, ReplaceKeyed.
	#>
	[OutputType( [System.Collections.IDictionary] )]
	param(
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Settings,
		[Parameter( Mandatory )] [string] $TenantId,
		[Parameter( Mandatory )] [string] $ClientId,
		[Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Selection,
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Certificate
	)
	$result = Copy-Setting $Settings
	$wanted = @{}
	foreach( $item in $Selection ) { $wanted[$item.Key] = $item }
	$placed = @{}
	$keyed = @{}
	$proxies = [System.Collections.Generic.List[object]]::new()

	foreach( $proxy in ( Get-ProxyList $result ) )
	{
		$info = ConvertFrom-HybridConnectionString ( Get-JsonMember $proxy 'HybridConnectionString' )
		if( Test-ManagedProxy $proxy -ClientId $ClientId )
		{
			if( $info -and $wanted.ContainsKey( $info.Key ) -and -not $placed.ContainsKey( $info.Key ) )
			{
				$proxies.Add( ( New-ManagedProxy -Selection $wanted[$info.Key] -TenantId $TenantId -ClientId $ClientId -Certificate $Certificate -Existing $proxy ) )
				$placed[$info.Key] = $true
			}
			continue
		}
		if( $info -and $info.HasKey )
		{
			$keyed[$info.Key] = $true
			if( $wanted.ContainsKey( $info.Key ) -and $wanted[$info.Key].ReplaceKeyed -and -not $placed.ContainsKey( $info.Key ) )
			{
				$proxies.Add( ( New-ManagedProxy -Selection $wanted[$info.Key] -TenantId $TenantId -ClientId $ClientId -Certificate $Certificate -Existing $proxy ) )
				$placed[$info.Key] = $true
				continue
			}
		}
		$proxies.Add( $proxy )
	}

	foreach( $item in $Selection )
	{
		if( $placed.ContainsKey( $item.Key ) -or $keyed.ContainsKey( $item.Key ) ) { continue }
		$proxies.Add( ( New-ManagedProxy -Selection $item -TenantId $TenantId -ClientId $ClientId -Certificate $Certificate -Existing $null ) )
		$placed[$item.Key] = $true
	}

	Set-ProxyList $result $proxies.ToArray()
	$result
}

function Update-ProxyCertificate {
	<# The settings with every managed proxy of these apps pointed at the certificate. The input isn't changed. #>
	[OutputType( [System.Collections.IDictionary] )]
	param(
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Settings,
		[Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $ClientId,
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Certificate
	)
	$result = Copy-Setting $Settings
	foreach( $proxy in ( Get-ProxyList $result ) )
	{
		if( -not ( Test-ManagedProxy $proxy -ClientId $ClientId ) ) { continue }
		$entraId = Get-ProxyEntraId $proxy
		Remove-JsonMember $entraId 'CertificateThumbprint'
		Remove-JsonMember $entraId 'CertificatePath'
		foreach( $key in $Certificate.Keys ) { $entraId[$key] = $Certificate[$key] }
	}
	$result
}

function Remove-ManagedProxy {
	<# The settings without the managed proxies of these apps. The input isn't changed. #>
	[OutputType( [System.Collections.IDictionary] )]
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings, [Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $ClientId )
	$result = Copy-Setting $Settings
	$kept = @( Get-ProxyList $result | Where-Object { -not ( Test-ManagedProxy $_ -ClientId $ClientId ) } )
	Set-ProxyList $result $kept
	$result
}

function Test-SettingsEqual {
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Left, [Parameter( Mandatory )] [System.Collections.IDictionary] $Right )
	( $Left | ConvertTo-Json -Depth 32 -Compress ) -ceq ( $Right | ConvertTo-Json -Depth 32 -Compress )
}

function Test-JsonHasComment {
	<# Whether JSON text has // or /* */ comments outside strings: rewriting the file drops them. #>
	[OutputType( [bool] )]
	param( [AllowEmptyString()] [string] $Text )
	$withoutStrings = [regex]::Replace( $Text, '"(?:[^"\\]|\\.)*"', '""' )
	$withoutStrings -match '//|/\*'
}

function Get-CertificateAction {
	<#
	What to do about this machine's certificate: Create (none usable), Renew (expires within RenewWithin, has
	expired, or renewal was asked for) or Keep.
	#>
	[OutputType( [string] )]
	param(
		[Nullable[datetime]] $NotAfter,
		[Parameter( Mandatory )] [datetime] $Now,
		[switch] $Renew,
		[timespan] $RenewWithin = $script:RenewWithin
	)
	if( $null -eq $NotAfter ) { return 'Create' }
	if( $Renew -or ( ( [datetime] $NotAfter ).ToUniversalTime() - $Now.ToUniversalTime() ) -le $RenewWithin ) { return 'Renew' }
	'Keep'
}

function ConvertFrom-SelectionText {
	<#
	The 1-based item numbers in text like "1,3-5" (spaces or commas between). $null for empty text, meaning keep
	the current selection; an empty array for "none". Throws on anything else, or a number out of 1..Count.
	#>
	param( [AllowEmptyString()] [AllowNull()] [string] $Text, [Parameter( Mandatory )] [int] $Count )
	if( [string]::IsNullOrWhiteSpace( $Text ) ) { return $null }
	if( $Text.Trim() -ieq 'none' ) { return , @() }

	$numbers = [System.Collections.Generic.SortedSet[int]]::new()
	foreach( $token in ( $Text -split '[\s,]+' | Where-Object { $_ } ) )
	{
		if( $token -match '^(\d+)(?:-(\d+))?$' )
		{
			$from = [int] $Matches[1]
			$to = if( $Matches[2] ) { [int] $Matches[2] } else { $from }
			if( $from -gt $to ) { throw "'$token' runs backwards." }
			if( $from -lt 1 -or $to -gt $Count ) { throw "'$token' isn't between 1 and $Count." }
			foreach( $n in $from..$to ) { $null = $numbers.Add( $n ) }
		}
		else
		{
			throw "'$token' isn't a number or a range like 3-5."
		}
	}
	, [int[]] @( $numbers )
}

function Get-NextFreePort {
	<# The first port from Start up that isn't in Used. #>
	[OutputType( [int] )]
	param( [AllowEmptyCollection()] [int[]] $Used = @(), [int] $Start = $script:FirstPort )
	$taken = [System.Collections.Generic.HashSet[int]]::new( [int[]] @( $Used ) )
	for( $port = $Start; $port -le 65535; $port++ )
	{
		if( -not $taken.Contains( $port ) ) { return $port }
	}
	throw "No free port from $Start up."
}

function Test-ActionAllowed {
	<#
	Whether Azure RBAC permissions (each with actions and notActions, as the permissions API returns them) allow
	an action. Patterns use * wildcards and match without regard to case; notActions subtract only from the actions
	of their own entry, as in Azure.
	#>
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] [string] $Action, [Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Permission )
	foreach( $entry in $Permission )
	{
		$actions = @( Get-JsonMember $entry 'actions' )
		$notActions = @( Get-JsonMember $entry 'notActions' )
		$allowed = $actions | Where-Object { $_ -and $Action -like $_ }
		$denied = $notActions | Where-Object { $_ -and $Action -like $_ }
		if( $allowed -and -not $denied ) { return $true }
	}
	$false
}

function Get-RoleAssignmentChange {
	<#
	The role assignments to add (scopes) and remove (assignments) so the app holds the role on exactly the desired
	scopes. Current: the app's assignments of the role, each with id and scope.
	#>
	param(
		[Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Current,
		[Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $DesiredScope
	)
	$desired = [System.Collections.Generic.HashSet[string]]::new( [StringComparer]::OrdinalIgnoreCase )
	foreach( $scope in $DesiredScope ) { $null = $desired.Add( $scope.TrimEnd( '/' ) ) }
	$have = [System.Collections.Generic.HashSet[string]]::new( [StringComparer]::OrdinalIgnoreCase )
	foreach( $assignment in $Current ) { $null = $have.Add( ( [string] $assignment.Scope ).TrimEnd( '/' ) ) }

	[pscustomobject]@{
		Add    = @( $desired | Where-Object { -not $have.Contains( $_ ) } )
		Remove = @( $Current | Where-Object { -not $desired.Contains( ( [string] $_.Scope ).TrimEnd( '/' ) ) } )
	}
}

function Test-KeyCredentialMatch {
	<#
	Whether an app's key credential is this certificate. Entra ID keeps the thumbprint as the credential's custom
	key identifier (its bytes; some tools store the hex text instead). Without one, the credential's end date is
	compared with the certificate's expiry, which is what the script sets it to.
	#>
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] $AppKey, [Parameter( Mandatory )] [string] $Thumbprint, [Nullable[datetime]] $NotAfter )
	$want = ConvertTo-NormalisedThumbprint $Thumbprint
	$identifier = $AppKey.CustomKeyIdentifier
	if( $identifier )
	{
		if( $identifier -is [byte[]] )
		{
			if( [Convert]::ToHexString( $identifier ) -eq $want ) { return $true }
			return ( ConvertTo-NormalisedThumbprint ( [Text.Encoding]::UTF8.GetString( $identifier ) ) ) -eq $want
		}
		$text = [string] $identifier
		if( ( ConvertTo-NormalisedThumbprint $text ) -eq $want -and $text -match '^[0-9A-Fa-f\s]+$' ) { return $true }
		try { return [Convert]::ToHexString( [Convert]::FromBase64String( $text ) ) -eq $want }
		catch [FormatException] { return $false }
	}
	if( $null -ne $NotAfter -and $AppKey.EndDateTime )
	{
		return [math]::Abs( ( ( [datetime] $AppKey.EndDateTime ).ToUniversalTime() - ( [datetime] $NotAfter ).ToUniversalTime() ).TotalSeconds ) -lt 1
	}
	$false
}

function Get-StaleCredential {
	<# An app's certificate credentials other than this certificate: removed once the service uses the new one. #>
	param( [Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $AppKey, [Parameter( Mandatory )] [string] $Thumbprint, [Nullable[datetime]] $NotAfter )
	, @( $AppKey | Where-Object {
			$_.Type -eq 'AsymmetricX509Cert' -and -not ( Test-KeyCredentialMatch -AppKey $_ -Thumbprint $Thumbprint -NotAfter $NotAfter )
		} )
}

function Get-RemovalPlan {
	<#
	The steps of -Remove, in order: each tenant's role assignments, then its app (the role assignments first, so
	none is left orphaned), then the configuration, then install or uninstall, then the certificate if nothing uses
	it any more. Each tenant: TenantId, AppId (or $null), Assignments.
	#>
	param(
		[Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Tenant,
		[Parameter( Mandatory )] [int] $RemainingProxyCount,
		[Parameter( Mandatory )] [bool] $CertificateStillUsed,
		[Parameter( Mandatory )] [bool] $HasCertificate,
		[switch] $SkipInstall
	)
	$steps = [System.Collections.Generic.List[object]]::new()
	foreach( $t in $Tenant )
	{
		foreach( $assignment in @( $t.Assignments ) ) { $steps.Add( [pscustomobject]@{ Step = 'RoleAssignment'; TenantId = $t.TenantId; Target = $assignment } ) }
		if( $t.AppId ) { $steps.Add( [pscustomobject]@{ Step = 'App'; TenantId = $t.TenantId; Target = $t.AppId } ) }
	}
	$steps.Add( [pscustomobject]@{ Step = 'Configuration'; TenantId = $null; Target = $null } )
	if( -not $SkipInstall )
	{
		$step = if( $RemainingProxyCount -gt 0 ) { 'Install' } else { 'Uninstall' }
		$steps.Add( [pscustomobject]@{ Step = $step; TenantId = $null; Target = $null } )
	}
	if( $HasCertificate -and -not $CertificateStillUsed -and -not $SkipInstall )
	{
		$steps.Add( [pscustomobject]@{ Step = 'Certificate'; TenantId = $null; Target = $null } )
	}
	, $steps.ToArray()
}

function Get-DefaultConfigDir {
	[OutputType( [string] )]
	param()
	if( $IsWindows ) { return Join-Path $env:ProgramData 'HybridConnectionClientProxy' }
	$configHome = if( $env:XDG_CONFIG_HOME ) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
	Join-Path $configHome 'hybridconnectionclientproxy'
}

function Get-DefaultServiceName {
	[OutputType( [string] )]
	param()
	if( $IsWindows ) { 'HybridConnectionClientProxy' } else { 'hybridconnectionclientproxy' }
}

#endregion

#region The configuration file

function Read-ProxyConfiguration {
	<# The machine settings file: its parsed settings, whether it exists, and whether it has comments. #>
	param( [Parameter( Mandatory )] [string] $Path )
	if( -not ( Test-Path -LiteralPath $Path ) )
	{
		return [pscustomobject]@{ Settings = [ordered]@{}; Exists = $false; HasComments = $false }
	}
	$text = Get-Content -LiteralPath $Path -Raw
	$settings = if( [string]::IsNullOrWhiteSpace( $text ) ) { [ordered]@{} } else { $text | ConvertFrom-Json -AsHashtable }
	if( $settings -isnot [System.Collections.IDictionary] ) { throw "$Path doesn't hold a JSON object." }
	[pscustomobject]@{ Settings = $settings; Exists = $true; HasComments = ( Test-JsonHasComment $text ) }
}

function Write-ProxyConfiguration {
	<#
	Writes the settings, backing up an existing file first. Overwriting in place keeps the file's permissions; a
	new file on Linux is made readable only by its owner. Returns the backup's path, or $null.
	#>
	[OutputType( [string] )]
	param( [Parameter( Mandatory )] [string] $Path, [Parameter( Mandatory )] [System.Collections.IDictionary] $Settings, [datetime] $Now = ( Get-Date ) )
	$json = ( $Settings | ConvertTo-Json -Depth 32 ) + [Environment]::NewLine
	$backup = $null
	if( Test-Path -LiteralPath $Path )
	{
		$backup = '{0}.{1:yyyyMMdd-HHmmss}.bak' -f $Path, $Now
		for( $n = 2; Test-Path -LiteralPath $backup; $n++ ) { $backup = '{0}.{1:yyyyMMdd-HHmmss}-{2}.bak' -f $Path, $Now, $n }
		Copy-Item -LiteralPath $Path -Destination $backup
		[IO.File]::WriteAllText( $Path, $json )
	}
	else
	{
		Write-NewPrivateFile -Path $Path -Bytes ( [Text.UTF8Encoding]::new( $false ).GetBytes( $json ) )
	}
	$backup
}

function Write-NewPrivateFile {
	<# Creates a file; on Linux and macOS it is created readable and writable by its owner only (0600). #>
	param( [Parameter( Mandatory )] [string] $Path, [Parameter( Mandatory )] [byte[]] $Bytes )
	$options = [IO.FileStreamOptions]::new()
	$options.Mode = [IO.FileMode]::CreateNew
	$options.Access = [IO.FileAccess]::Write
	if( -not $IsWindows ) { $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite }
	$stream = [IO.FileStream]::new( $Path, $options )
	try { $stream.Write( $Bytes, 0, $Bytes.Length ) }
	finally { $stream.Dispose() }
}

#endregion

#region Certificates

function ConvertTo-CertificateInfo {
	param( [Parameter( Mandatory )] [System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate, [Parameter( Mandatory )] [System.Collections.IDictionary] $Reference, [Parameter( Mandatory )] [string] $Location )
	[pscustomobject]@{
		Thumbprint = $Certificate.Thumbprint.ToUpperInvariant()
		NotBefore  = $Certificate.NotBefore
		NotAfter   = $Certificate.NotAfter
		RawData    = $Certificate.RawData
		Reference  = $Reference
		Location   = $Location
	}
}

function Find-MachineCertificate {
	<# The certificate a reference names, or $null if it can't be found or has no private key. #>
	param( [Parameter( Mandatory )] [System.Collections.IDictionary] $Reference )
	if( $Reference['CertificateThumbprint'] )
	{
		if( -not $IsWindows ) { return $null }
		$thumbprint = ConvertTo-NormalisedThumbprint $Reference['CertificateThumbprint']
		$certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$thumbprint" -ErrorAction SilentlyContinue
		if( -not $certificate -or -not $certificate.HasPrivateKey ) { return $null }
		return ConvertTo-CertificateInfo -Certificate $certificate -Reference ( [ordered]@{ CertificateThumbprint = $thumbprint } ) -Location "Cert:\LocalMachine\My\$thumbprint"
	}
	$path = [string] $Reference['CertificatePath']
	if( -not $path -or -not ( Test-Path -LiteralPath $path ) ) { return $null }
	try
	{
		$certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile( $path )
		ConvertTo-CertificateInfo -Certificate $certificate -Reference ( [ordered]@{ CertificatePath = $path } ) -Location $path
	}
	catch [System.Security.Cryptography.CryptographicException]
	{
		Write-Warning "Can't read the certificate in ${path}: $( $_.Exception.Message )"
		$null
	}
}

function Find-CurrentCertificate {
	<#
	This machine's certificate: the newest of those the configuration names; failing that, the newest made by this
	script (by subject in LocalMachine\My, or hccp-*.pem in the configuration folder).
	#>
	param( [Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $Reference, [Parameter( Mandatory )] [string] $Subject, [Parameter( Mandatory )] [string] $ConfigDir )
	$found = @( foreach( $r in $Reference ) { Find-MachineCertificate $r } ) | Where-Object { $_ }
	if( -not $found )
	{
		$found = if( $IsWindows )
		{
			Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$Subject" -and $_.HasPrivateKey } |
				ForEach-Object { ConvertTo-CertificateInfo -Certificate $_ -Reference ( [ordered]@{ CertificateThumbprint = $_.Thumbprint } ) -Location "Cert:\LocalMachine\My\$( $_.Thumbprint )" }
		}
		else
		{
			Get-ChildItem -LiteralPath $ConfigDir -Filter 'hccp-*.pem' -File -ErrorAction SilentlyContinue |
				ForEach-Object { Find-MachineCertificate ( [ordered]@{ CertificatePath = $_.FullName } ) } | Where-Object { $_ }
		}
	}
	@( $found ) | Sort-Object NotAfter -Descending | Select-Object -First 1
}

function New-MachineCertificate {
	<#
	A new RSA certificate for this machine, valid for a year. Windows: in LocalMachine\My, its private key not
	exportable. Linux: a PEM file of certificate and unencrypted key in the configuration folder, mode 0600.
	#>
	param( [Parameter( Mandatory )] [string] $Subject, [Parameter( Mandatory )] [string] $ConfigDir )
	$notAfter = ( Get-Date ).AddYears( $script:CertificateLifetimeYears )
	if( $IsWindows )
	{
		$certificate = New-SelfSignedCertificate -Subject "CN=$Subject" -CertStoreLocation Cert:\LocalMachine\My `
			-KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
			-Provider 'Microsoft Software Key Storage Provider' -KeyUsage DigitalSignature -NotAfter $notAfter
		return ConvertTo-CertificateInfo -Certificate $certificate -Reference ( [ordered]@{ CertificateThumbprint = $certificate.Thumbprint } ) -Location "Cert:\LocalMachine\My\$( $certificate.Thumbprint )"
	}

	$rsa = [System.Security.Cryptography.RSA]::Create( 2048 )
	try
	{
		$request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
			"CN=$Subject", $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1 )
		$request.CertificateExtensions.Add(
			[System.Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new( [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature, $true ) )
		$certificate = $request.CreateSelfSigned( [datetimeoffset]::UtcNow.AddMinutes( -5 ), [datetimeoffset] $notAfter )
		# Part of the thumbprint in the name, so that old and new can sit side by side while renewing
		$path = Join-Path $ConfigDir ( 'hccp-{0}.pem' -f $certificate.Thumbprint.Substring( 0, 8 ).ToLowerInvariant() )
		$pem = $certificate.ExportCertificatePem() + "`n" + $rsa.ExportPkcs8PrivateKeyPem() + "`n"
		Write-NewPrivateFile -Path $path -Bytes ( [Text.Encoding]::ASCII.GetBytes( $pem ) )
		ConvertTo-CertificateInfo -Certificate $certificate -Reference ( [ordered]@{ CertificatePath = $path } ) -Location $path
	}
	finally { $rsa.Dispose() }
}

function Remove-MachineCertificate {
	param( [Parameter( Mandatory )] $Certificate )
	if( $Certificate.Reference['CertificateThumbprint'] )
	{
		Remove-Item -LiteralPath "Cert:\LocalMachine\My\$( $Certificate.Thumbprint )" -DeleteKey
	}
	else
	{
		Remove-Item -LiteralPath $Certificate.Reference['CertificatePath']
	}
	Write-Host "Removed the certificate $( $Certificate.Thumbprint ) ($( $Certificate.Location ))."
}

#endregion

#region Azure

function Invoke-Arm {
	<#
	An Azure Resource Manager request as the signed-in user. Returns the parsed response; throws on an error, with
	the error's code and HTTP status in the exception's Data.
	#>
	param( [string] $Method = 'GET', [string] $Path, [string] $Uri, $Body )
	$request = @{ Method = $Method }
	if( $Uri ) { $request.Uri = $Uri } else { $request.Path = $Path }
	if( $null -ne $Body ) { $request.Payload = $Body | ConvertTo-Json -Depth 10 -Compress }
	$response = Invoke-AzRestMethod @request
	$content = if( $response.Content ) { $response.Content | ConvertFrom-Json -AsHashtable } else { $null }
	if( $response.StatusCode -ge 400 )
	{
		$errorBody = Get-JsonMember $content 'error'
		$code = Get-JsonMember $errorBody 'code'
		$message = Get-JsonMember $errorBody 'message'
		$exception = [InvalidOperationException]::new( "$Method $( if( $Uri ) { $Uri } else { $Path } ): $( $response.StatusCode ) $code $message" )
		$exception.Data['Code'] = $code
		$exception.Data['StatusCode'] = [int] $response.StatusCode
		throw $exception
	}
	$content
}

function Get-ArmList {
	<# Every item of a paged Azure Resource Manager list. #>
	param( [Parameter( Mandatory )] [string] $Path )
	$page = Invoke-Arm -Path $Path
	while( $true )
	{
		foreach( $item in @( Get-JsonMember $page 'value' ) ) { if( $null -ne $item ) { $item } }
		$next = Get-JsonMember $page 'nextLink'
		if( -not $next ) { break }
		$page = Invoke-Arm -Uri $next
	}
}

function Use-AzTenant {
	<# Makes a tenant current, signing in to it again if Azure wants that (MFA, or a tenant not yet visited). #>
	param( [Parameter( Mandatory )] [string] $TenantId, [switch] $UseDeviceAuthentication )
	try
	{
		$null = Set-AzContext -Tenant $TenantId -ErrorAction Stop -WarningAction SilentlyContinue
	}
	catch
	{
		Write-Host "Signing in to tenant $TenantId."
		$null = Connect-AzAccount -Tenant $TenantId -UseDeviceAuthentication:$UseDeviceAuthentication -ErrorAction Stop -WarningAction SilentlyContinue
	}
	$context = Get-AzContext
	if( -not $context -or $context.Tenant.Id -ne $TenantId ) { throw "Couldn't switch to tenant $TenantId." }
}

function Get-RelayHybridConnection {
	<# Every hybrid connection in a subscription's Relay namespaces. #>
	param( [Parameter( Mandatory )] $Subscription )
	foreach( $namespace in ( Get-ArmList "/subscriptions/$( $Subscription.Id )/providers/Microsoft.Relay/namespaces?api-version=$script:RelayApiVersion" ) )
	{
		$properties = Get-JsonMember $namespace 'properties'
		$endpoint = [string]( Get-JsonMember $properties 'serviceBusEndpoint' )
		$namespaceHost = if( $endpoint ) { ( [uri] $endpoint ).Host.ToLowerInvariant() } else { "$( $namespace.name ).servicebus.windows.net".ToLowerInvariant() }
		foreach( $connection in ( Get-ArmList "$( $namespace.id )/hybridConnections?api-version=$script:RelayApiVersion" ) )
		{
			[pscustomobject]@{
				SubscriptionId   = $Subscription.Id
				SubscriptionName = $Subscription.Name
				ResourceGroup    = ( $connection.id -split '/' )[4]
				Namespace        = $namespace.name
				NamespaceHost    = $namespaceHost
				EntityPath       = $connection.name
				Key              = Get-HybridConnectionKey -NamespaceHost $namespaceHost -EntityPath $connection.name
				Id               = $connection.id
			}
		}
	}
}

function Get-SenderRoleGuid {
	<# The Azure Relay Sender role definition's GUID, the same in every subscription. #>
	param( [Parameter( Mandatory )] [string] $SubscriptionId )
	$filter = [uri]::EscapeDataString( "roleName eq '$script:SenderRoleName'" )
	$role = @( Get-ArmList "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions?api-version=$script:ArmApiVersion&`$filter=$filter" ) | Select-Object -First 1
	if( -not $role ) { throw "Can't find the role '$script:SenderRoleName'." }
	$role.name
}

function Get-SenderRoleAssignment {
	<# The principal's Azure Relay Sender role assignments in these subscriptions, each with Id and Scope. #>
	param( [Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $SubscriptionId, [Parameter( Mandatory )] [string] $PrincipalId, [Parameter( Mandatory )] [string] $RoleGuid )
	$seen = @{}
	foreach( $subscription in $SubscriptionId )
	{
		$filter = [uri]::EscapeDataString( "principalId eq '$PrincipalId'" )
		foreach( $assignment in ( Get-ArmList "/subscriptions/$subscription/providers/Microsoft.Authorization/roleAssignments?api-version=$script:ArmApiVersion&`$filter=$filter" ) )
		{
			$properties = Get-JsonMember $assignment 'properties'
			if( -not ( [string]( Get-JsonMember $properties 'roleDefinitionId' ) ).EndsWith( "/$RoleGuid", [StringComparison]::OrdinalIgnoreCase ) ) { continue }
			if( $seen.ContainsKey( $assignment.id ) ) { continue }
			$seen[$assignment.id] = $true
			[pscustomobject]@{ Id = $assignment.id; Scope = [string]( Get-JsonMember $properties 'scope' ) }
		}
	}
}

function Get-ScopePermission {
	<# The signed-in user's effective permissions at a scope. #>
	param( [Parameter( Mandatory )] [string] $Scope )
	@( Get-ArmList "$Scope/providers/Microsoft.Authorization/permissions?api-version=$script:ArmApiVersion" )
}

function New-SenderRoleAssignment {
	<# Grants the role at a scope, retrying while a new app's service principal reaches Azure Resource Manager. #>
	param( [Parameter( Mandatory )] [string] $Scope, [Parameter( Mandatory )] [string] $PrincipalId, [Parameter( Mandatory )] [string] $RoleGuid, [Parameter( Mandatory )] [string] $Description )
	$subscription = ( $Scope -split '/' )[2]
	$body = @{
		properties = @{
			roleDefinitionId = "/subscriptions/$subscription/providers/Microsoft.Authorization/roleDefinitions/$RoleGuid"
			principalId      = $PrincipalId
			principalType    = 'ServicePrincipal'
			description      = $Description
		}
	}
	for( $attempt = 1; ; $attempt++ )
	{
		try
		{
			$null = Invoke-Arm -Method PUT -Path "$Scope/providers/Microsoft.Authorization/roleAssignments/$( [guid]::NewGuid() )?api-version=$script:ArmApiVersion" -Body $body
			return
		}
		catch [InvalidOperationException]
		{
			$code = $_.Exception.Data['Code']
			if( $code -eq 'RoleAssignmentExists' ) { return }
			if( $code -ne 'PrincipalNotFound' -or $attempt -ge 12 ) { throw }
			Write-Host '  Waiting for the new app to reach Azure Resource Manager...'
			Start-Sleep -Seconds 10
		}
	}
}

function Remove-RoleAssignmentById {
	param( [Parameter( Mandatory )] [string] $Id )
	try { $null = Invoke-Arm -Method DELETE -Path "$( $Id )?api-version=$script:ArmApiVersion" }
	catch [InvalidOperationException] { if( $_.Exception.Data['StatusCode'] -ne 404 ) { throw } }
}

function Find-MachineApp {
	<# This machine's app registration in the current tenant, or $null. Throws if more than one has its name. #>
	param( [Parameter( Mandatory )] [string] $DisplayName )
	$apps = @( Get-AzADApplication -DisplayName $DisplayName )
	if( $apps.Count -gt 1 )
	{
		throw "More than one app registration is named '$DisplayName' ($( ( $apps | ForEach-Object AppId ) -join ', ' )). Delete the extra ones and run this again."
	}
	$apps | Select-Object -First 1
}

function Get-AppServicePrincipal {
	<# An app's service principal, waiting a while for a new one to appear. #>
	param( [Parameter( Mandatory )] [string] $AppId, [switch] $Create )
	for( $attempt = 1; ; $attempt++ )
	{
		$principal = Get-AzADServicePrincipal -ApplicationId $AppId -ErrorAction SilentlyContinue
		if( $principal ) { return $principal }
		if( $Create -and $attempt -eq 1 )
		{
			try { return New-AzADServicePrincipal -ApplicationId $AppId }
			catch { Write-Verbose "Service principal not created yet: $( $_.Exception.Message )" }
		}
		if( $attempt -ge 12 ) { throw "The service principal of app $AppId didn't appear." }
		Start-Sleep -Seconds 5
	}
}

function Add-AppCertificate {
	<# Adds the certificate's public part to an app as a credential, unless it's there already. #>
	param( [Parameter( Mandatory )] $App, [Parameter( Mandatory )] $Certificate )
	$credentials = @( Get-AzADAppCredential -ApplicationId $App.AppId | Where-Object { $_.Type -eq 'AsymmetricX509Cert' } )
	if( $credentials | Where-Object { Test-KeyCredentialMatch -AppKey $_ -Thumbprint $Certificate.Thumbprint -NotAfter $Certificate.NotAfter } ) { return $false }
	$null = New-AzADAppCredential -ApplicationId $App.AppId -CertValue ( [Convert]::ToBase64String( $Certificate.RawData ) ) `
		-StartDate $Certificate.NotBefore.ToUniversalTime() -EndDate $Certificate.NotAfter.ToUniversalTime()
	$true
}

function Remove-StaleAppCertificate {
	<# Removes an app's certificate credentials other than this certificate. #>
	param( [Parameter( Mandatory )] [string] $AppId, [Parameter( Mandatory )] $Certificate )
	$credentials = @( Get-AzADAppCredential -ApplicationId $AppId )
	foreach( $stale in ( Get-StaleCredential -AppKey $credentials -Thumbprint $Certificate.Thumbprint -NotAfter $Certificate.NotAfter ) )
	{
		Remove-AzADAppCredential -ApplicationId $AppId -KeyId $stale.KeyId
		Write-Host "  Removed an old certificate credential ($( $stale.KeyId )) from app $AppId."
	}
}

#endregion

#region Interaction

function Read-Answer {
	param( [Parameter( Mandatory )] [string] $Prompt, [string] $Default )
	$suffix = if( $Default ) { " [$Default]" } else { '' }
	$answer = Read-Host "$Prompt$suffix"
	if( [string]::IsNullOrWhiteSpace( $answer ) ) { return $Default }
	$answer.Trim()
}

function Read-YesNo {
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] [string] $Prompt, [bool] $Default = $true )
	$hint = if( $Default ) { 'Y/n' } else { 'y/N' }
	while( $true )
	{
		$answer = Read-Host "$Prompt [$hint]"
		if( [string]::IsNullOrWhiteSpace( $answer ) ) { return $Default }
		switch -regex ( $answer.Trim() )
		{
			'^(y|yes)$' { return $true }
			'^(n|no)$' { return $false }
		}
	}
}

function Read-Selection {
	<# Asks for item numbers until the answer parses; returns the chosen 1-based numbers. #>
	param( [Parameter( Mandatory )] [string] $Prompt, [Parameter( Mandatory )] [int] $Count, [Parameter( Mandatory )] [AllowEmptyCollection()] [int[]] $Current )
	while( $true )
	{
		try
		{
			$chosen = ConvertFrom-SelectionText ( Read-Host $Prompt ) -Count $Count
			if( $null -eq $chosen ) { return , $Current }
			return , $chosen
		}
		catch { Write-Host "  $( $_.Exception.Message )" }
	}
}

function Get-ListeningPort {
	<# The TCP ports something on this machine is listening on now. #>
	[OutputType( [int] )]
	param()
	[System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners().Port | Select-Object -Unique
}

function Read-Port {
	param( [Parameter( Mandatory )] [string] $Label, [Parameter( Mandatory )] [int] $Default, [Parameter( Mandatory )] [AllowEmptyCollection()] [int[]] $Taken )
	while( $true )
	{
		$answer = Read-Answer "  Local port for $Label" -Default $Default
		$port = 0
		if( -not [int]::TryParse( $answer, [ref] $port ) -or $port -lt 1 -or $port -gt 65535 ) { Write-Host '  A port is a number from 1 to 65535.'; continue }
		if( $port -in $Taken ) { Write-Host "  Port $port is already in use."; continue }
		return $port
	}
}

function Select-Tenant {
	<# The tenants to set up: those configured already, plus any chosen from the list or named. #>
	param( [Parameter( Mandatory )] [AllowEmptyCollection()] [string[]] $Configured, [switch] $UseDeviceAuthentication )
	$tenants = @( Get-AzTenant | Sort-Object Name )
	Write-Host ''
	Write-Host 'Tenants your account can reach ([x]: already set up on this machine, always included):'
	for( $i = 0; $i -lt $tenants.Count; $i++ )
	{
		$mark = if( $tenants[$i].Id -in $Configured ) { '[x]' } else { '[ ]' }
		Write-Host ( '  {0} {1,3}  {2}  ({3}, {4})' -f $mark, ( $i + 1 ), $tenants[$i].Name, $tenants[$i].DefaultDomain, $tenants[$i].Id )
	}
	$chosen = [System.Collections.Generic.List[string]]::new()
	foreach( $id in $Configured ) { $chosen.Add( $id ) }

	while( $true )
	{
		$answer = Read-Host 'Tenants to add, by number (e.g. 1,3), tenant ID or domain; Enter when done'
		if( [string]::IsNullOrWhiteSpace( $answer ) ) { break }
		foreach( $token in ( $answer -split '[\s,]+' | Where-Object { $_ } ) )
		{
			if( $token -match '^\d+(-\d+)?$' )
			{
				try { foreach( $n in ( ConvertFrom-SelectionText $token -Count $tenants.Count ) ) { $chosen.Add( $tenants[$n - 1].Id ) } }
				catch { Write-Host "  $( $_.Exception.Message )" }
			}
			else
			{
				try
				{
					$null = Connect-AzAccount -Tenant $token -UseDeviceAuthentication:$UseDeviceAuthentication -ErrorAction Stop -WarningAction SilentlyContinue
					$chosen.Add( ( Get-AzContext ).Tenant.Id )
				}
				catch { Write-Host "  Couldn't sign in to tenant '$token': $( $_.Exception.Message )" }
			}
		}
		Write-Host "  Chosen so far: $( ( $chosen | Select-Object -Unique ) -join ', ' )"
	}
	, @( $chosen | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique )
}

#endregion

#region Main

function Invoke-ProgramCommand {
	<# Runs the proxy's install or uninstall; returns its exit code. #>
	param( [Parameter( Mandatory )] [string] $Program, [Parameter( Mandatory )] [string[]] $Arguments )
	Write-Host ''
	Write-Host "Running: $Program $( $Arguments -join ' ' )"
	& $Program @Arguments | Out-Host
	$LASTEXITCODE
}

function Get-ServiceArgument {
	param( [Parameter( Mandatory )] [string] $Verb, [string] $ConfigDir, [string] $ServiceName, [string] $ServiceAccount )
	$arguments = @( $Verb )
	if( $ServiceName ) { $arguments += '--name', $ServiceName }
	if( $Verb -eq 'install' )
	{
		$arguments += '--config', $ConfigDir
		if( $ServiceAccount ) { $arguments += '--account', $ServiceAccount }
	}
	, $arguments
}

function Test-ServiceInstalled {
	[OutputType( [bool] )]
	param( [Parameter( Mandatory )] [string] $Name )
	if( $IsWindows ) { return [bool]( Get-Service -Name $Name -ErrorAction SilentlyContinue ) }
	$configHome = if( $env:XDG_CONFIG_HOME ) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME '.config' }
	Test-Path -LiteralPath ( Join-Path $configHome "systemd/user/$Name.service" )
}

function Assert-Prerequisite {
	param( [Parameter( Mandatory )] [string] $Program, [switch] $SkipInstall )
	if( -not ( $IsWindows -or $IsLinux ) ) { throw 'This script runs on Windows and Linux only.' }
	if( $IsWindows )
	{
		$principal = [Security.Principal.WindowsPrincipal]::new( [Security.Principal.WindowsIdentity]::GetCurrent() )
		if( -not $principal.IsInRole( [Security.Principal.WindowsBuiltInRole]::Administrator ) )
		{
			throw 'Run this in an elevated PowerShell 7 session (Run as administrator): it makes the certificate in LocalMachine\My and installs the service.'
		}
	}
	elseif( [Environment]::UserName -eq 'root' )
	{
		throw "Run this as the user the service is for, not as root: the service is that user's systemd user unit."
	}
	if( -not $SkipInstall -and -not ( Test-Path -LiteralPath $Program ) )
	{
		throw "Can't find the program at $Program. Run this script from the release folder, or name the program with -ProgramPath (or use -SkipInstall)."
	}

	$missing = @( $script:RequiredModules | Where-Object { -not ( Get-Module -ListAvailable -Name $_ ) } )
	if( $missing )
	{
		if( -not ( Read-YesNo "This needs the PowerShell modules $( $missing -join ', ' ). Install them for the current user from the PowerShell Gallery?" ) )
		{
			throw "Install $( $missing -join ', ' ) and run this again."
		}
		Install-Module -Name $missing -Scope CurrentUser -Repository PSGallery -Force
	}
	Import-Module $script:RequiredModules
}

function Connect-Azure {
	param( [string] $FirstTenant, [switch] $UseDeviceAuthentication )
	$connect = @{ UseDeviceAuthentication = $UseDeviceAuthentication; ErrorAction = 'Stop'; WarningAction = 'SilentlyContinue' }
	if( $FirstTenant ) { $connect.Tenant = $FirstTenant }
	Write-Host 'Signing in to Azure as yourself (used only while this script runs).'
	$null = Connect-AzAccount @connect
}

function Resolve-TenantId {
	<# A tenant ID for an ID or domain, signing in to it if needed. #>
	param( [Parameter( Mandatory )] [string] $Name, [switch] $UseDeviceAuthentication )
	$id = [guid]::Empty
	if( [guid]::TryParse( $Name, [ref] $id ) ) { return $id.ToString() }
	$null = Connect-AzAccount -Tenant $Name -UseDeviceAuthentication:$UseDeviceAuthentication -ErrorAction Stop -WarningAction SilentlyContinue
	( Get-AzContext ).Tenant.Id.ToLowerInvariant()
}

function Get-TenantState {
	<# This machine's app in a tenant, its service principal and its role assignments (current tenant). #>
	param( [Parameter( Mandatory )] [string] $TenantId, [Parameter( Mandatory )] [string] $AppName )
	$app = Find-MachineApp -DisplayName $AppName
	$principal = if( $app ) { Get-AzADServicePrincipal -ApplicationId $app.AppId -ErrorAction SilentlyContinue } else { $null }
	$subscriptions = @( Get-AzSubscription -TenantId $TenantId -WarningAction SilentlyContinue | Where-Object { $_.State -eq 'Enabled' } )
	$roleGuid = if( $subscriptions ) { Get-SenderRoleGuid -SubscriptionId $subscriptions[0].Id } else { $null }
	$assignments = if( $principal -and $roleGuid )
	{
		@( Get-SenderRoleAssignment -SubscriptionId @( $subscriptions.Id ) -PrincipalId $principal.Id -RoleGuid $roleGuid )
	}
	else { @() }
	[pscustomobject]@{
		TenantId      = $TenantId
		App           = $app
		Principal     = $principal
		Subscriptions = $subscriptions
		RoleGuid      = $roleGuid
		Assignments   = $assignments
		Selections    = @()
		Connections   = @()
		DeleteApp     = $false
		Changes       = $null
	}
}

function Select-HybridConnection {
	<# Lists a tenant's hybrid connections and asks which to use, with a port and a name for each. #>
	param(
		[Parameter( Mandatory )] $State,
		[Parameter( Mandatory )] [System.Collections.IDictionary] $Settings,
		[Parameter( Mandatory )] [System.Collections.Generic.HashSet[int]] $TakenPorts
	)
	$connections = @( foreach( $subscription in $State.Subscriptions ) { Get-RelayHybridConnection -Subscription $subscription } ) |
		Sort-Object NamespaceHost, EntityPath
	$State.Connections = $connections
	if( -not $connections )
	{
		Write-Host "  No hybrid connections in tenant $( $State.TenantId ) that your account can see."
		return
	}

	$clientIds = @( if( $State.App ) { $State.App.AppId } )
	$managed = @{}
	$keyed = @{}
	foreach( $proxy in ( Get-ProxyList $Settings ) )
	{
		$info = ConvertFrom-HybridConnectionString ( Get-JsonMember $proxy 'HybridConnectionString' )
		if( -not $info ) { continue }
		if( Test-ManagedProxy $proxy -ClientId $clientIds ) { $managed[$info.Key] = $proxy }
		elseif( $info.HasKey ) { $keyed[$info.Key] = $proxy }
	}

	Write-Host ''
	Write-Host "Hybrid connections in tenant $( $State.TenantId ) ([x]: set up on this machine already):"
	$current = [System.Collections.Generic.List[int]]::new()
	for( $i = 0; $i -lt $connections.Count; $i++ )
	{
		$c = $connections[$i]
		$note = ''
		if( $managed.ContainsKey( $c.Key ) ) { $current.Add( $i + 1 ); $note = "  port $( Get-JsonMember $managed[$c.Key] 'ListenPort' )" }
		elseif( $keyed.ContainsKey( $c.Key ) ) { $note = "  configured with a shared access key, port $( Get-JsonMember $keyed[$c.Key] 'ListenPort' )" }
		$mark = if( $managed.ContainsKey( $c.Key ) ) { '[x]' } else { '[ ]' }
		Write-Host ( '  {0} {1,3}  {2}/{3}  ({4}, {5}){6}' -f $mark, ( $i + 1 ), $c.Namespace, $c.EntityPath, $c.SubscriptionName, $c.ResourceGroup, $note )
	}
	$chosen = Read-Selection -Prompt "Hybrid connections to use, e.g. 1,3-5 (Enter keeps those marked [x]; 'none' for none)" -Count $connections.Count -Current $current.ToArray()

	$selections = foreach( $n in $chosen )
	{
		$c = $connections[$n - 1]
		$existing = $null
		$replaceKeyed = $false
		if( $managed.ContainsKey( $c.Key ) ) { $existing = $managed[$c.Key] }
		elseif( $keyed.ContainsKey( $c.Key ) )
		{
			if( -not ( Read-YesNo "  $( $c.Namespace )/$( $c.EntityPath ) is configured with a shared access key. Switch it to this machine's certificate?" ) )
			{
				Write-Host '  Left as it is.'
				continue
			}
			$existing = $keyed[$c.Key]
			$replaceKeyed = $true
		}

		$currentPort = if( $existing ) { [int]( Get-JsonMember $existing 'ListenPort' ) } else { 0 }
		if( $currentPort ) { $null = $TakenPorts.Remove( $currentPort ) }
		$default = if( $currentPort ) { $currentPort } else { Get-NextFreePort -Used @( $TakenPorts ) }
		$port = Read-Port -Label "$( $c.Namespace )/$( $c.EntityPath )" -Default $default -Taken @( $TakenPorts )
		$null = $TakenPorts.Add( $port )
		$defaultName = if( $existing -and ( Get-JsonMember $existing 'Name' ) ) { [string]( Get-JsonMember $existing 'Name' ) } else { $c.EntityPath }
		$name = Read-Answer "  Name for it (used in logs)" -Default $defaultName

		[pscustomobject]@{
			NamespaceHost = $c.NamespaceHost
			EntityPath    = $c.EntityPath
			Key           = $c.Key
			Id            = $c.Id
			ListenPort    = $port
			Name          = $name
			ReplaceKeyed  = $replaceKeyed
			KeyName       = if( $replaceKeyed ) { ( ConvertFrom-HybridConnectionString ( Get-JsonMember $existing 'HybridConnectionString' ) ).KeyName } else { $null }
			Namespace     = $c.Namespace
		}
	}
	$State.Selections = @( $selections )

	# Ports of managed proxies no longer chosen are free again
	foreach( $key in $managed.Keys )
	{
		if( -not ( $State.Selections | Where-Object Key -eq $key ) ) { $null = $TakenPorts.Remove( [int]( Get-JsonMember $managed[$key] 'ListenPort' ) ) }
	}
}

function Assert-RoleAssignmentRight {
	<# Stops, before anything is created, if the user can't grant or remove the role where it's needed. #>
	param( [Parameter( Mandatory )] [AllowEmptyCollection()] [object[]] $State, [switch] $UseDeviceAuthentication )
	$problems = foreach( $tenantState in $State )
	{
		Use-AzTenant -TenantId $tenantState.TenantId -UseDeviceAuthentication:$UseDeviceAuthentication
		foreach( $scope in $tenantState.Changes.Add )
		{
			if( -not ( Test-ActionAllowed 'Microsoft.Authorization/roleAssignments/write' ( Get-ScopePermission $scope ) ) ) { "  grant a role on $( Format-Scope $scope ) ($scope)" }
		}
		foreach( $assignment in $tenantState.Changes.Remove )
		{
			if( -not ( Test-ActionAllowed 'Microsoft.Authorization/roleAssignments/delete' ( Get-ScopePermission $assignment.Scope ) ) ) { "  remove the role assignment on $( Format-Scope $assignment.Scope ) ($( $assignment.Scope ))" }
		}
	}
	if( $problems )
	{
		throw ( "Your account can't do all of this, so nothing has been changed:`n" + ( $problems -join "`n" ) +
			"`nYou need Owner, User Access Administrator or Role Based Access Control Administrator there: activate it in PIM if it's eligible, then run this again." )
	}
}

function Invoke-Setup {
	param( [Parameter( Mandatory )] $Context )
	$c = $Context
	$file = Read-ProxyConfiguration $c.ConfigFile
	$original = $file.Settings
	$configured = Get-ConfiguredTenant $original

	Connect-Azure -FirstTenant ( @( $configured ) + @( $c.Tenant ) | Select-Object -First 1 ) -UseDeviceAuthentication:$c.UseDeviceAuthentication
	$tenants = if( $c.Tenant )
	{
		@( $configured ) + @( $c.Tenant | ForEach-Object { Resolve-TenantId $_ -UseDeviceAuthentication:$c.UseDeviceAuthentication } ) | Select-Object -Unique
	}
	else { Select-Tenant -Configured $configured -UseDeviceAuthentication:$c.UseDeviceAuthentication }
	if( -not $tenants ) { Write-Host 'No tenant chosen; nothing to do.'; return }

	# Ports: those other proxies use, and those something else is listening on (the service's own excepted)
	$configuredPorts = @( Get-ProxyList $original | ForEach-Object { [int]( Get-JsonMember $_ 'ListenPort' ) } )
	$taken = [System.Collections.Generic.HashSet[int]]::new( [int[]] @( $configuredPorts + @( Get-ListeningPort ) ) )

	$states = foreach( $tenantId in $tenants )
	{
		Use-AzTenant -TenantId $tenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
		$state = Get-TenantState -TenantId $tenantId -AppName $c.AppName
		Select-HybridConnection -State $state -Settings $original -TakenPorts $taken
		if( -not $state.Selections -and $state.App )
		{
			$state.DeleteApp = Read-YesNo "  Nothing chosen in tenant $tenantId. Delete this machine's app there ($( $state.App.AppId )) too?"
		}
		$state.Changes = Get-RoleAssignmentChange -Current @( $state.Assignments ) -DesiredScope @( $state.Selections | ForEach-Object Id )
		$state
	}
	$states = @( $states )

	Assert-RoleAssignmentRight -State $states -UseDeviceAuthentication:$c.UseDeviceAuthentication

	# The certificate, shared by this machine's apps in every tenant
	$appIds = @( $states | Where-Object App | ForEach-Object { $_.App.AppId } )
	$current = Find-CurrentCertificate -Reference ( Get-ProxyCertificateReference $original -ClientId $appIds ) -Subject $c.AppName -ConfigDir $c.ConfigDir
	$needed = [bool]( $states | Where-Object Selections )
	$certificate = $current
	$replaced = $null
	if( $needed )
	{
		$action = Get-CertificateAction -NotAfter $( if( $current ) { $current.NotAfter } else { $null } ) -Now ( Get-Date ) -Renew:$c.RenewCertificate
		if( $action -ne 'Keep' )
		{
			$certificate = New-MachineCertificate -Subject $c.AppName -ConfigDir $c.ConfigDir
			$replaced = $current
			Write-Host "Made a new certificate $( $certificate.Thumbprint ) ($( $certificate.Location )), valid until $( $certificate.NotAfter.ToString( 'yyyy-MM-dd' ) )."
		}
		else
		{
			Write-Host "Using the certificate $( $certificate.Thumbprint ) ($( $certificate.Location )), valid until $( $certificate.NotAfter.ToString( 'yyyy-MM-dd' ) )."
		}
	}

	# Apps, credentials and role assignments
	$settings = $original
	$keptAppIds = [System.Collections.Generic.List[string]]::new()
	foreach( $state in $states )
	{
		Use-AzTenant -TenantId $state.TenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
		Write-Host ''
		Write-Host "Tenant $( $state.TenantId ):"
		$acted = $false
		if( $state.Selections )
		{
			if( -not $state.App )
			{
				$state.App = New-AzADApplication -DisplayName $c.AppName -SignInAudience AzureADMyOrg `
					-Note "Hybrid Connection Client Proxy on $( $c.MachineName ), made by Setup-HybridConnectionClientProxy.ps1"
				Write-Host "  Created the app '$( $c.AppName )' ($( $state.App.AppId ))."
				$acted = $true
			}
			if( -not $state.Principal ) { $state.Principal = Get-AppServicePrincipal -AppId $state.App.AppId -Create }
			if( Add-AppCertificate -App $state.App -Certificate $certificate ) { Write-Host '  Added the certificate to the app.'; $acted = $true }
		}
		foreach( $scope in $state.Changes.Add )
		{
			New-SenderRoleAssignment -Scope $scope -PrincipalId $state.Principal.Id -RoleGuid $state.RoleGuid -Description "Hybrid Connection Client Proxy on $( $c.MachineName )"
			Write-Host "  Granted $script:SenderRoleName on $( Format-Scope $scope )."
			$acted = $true
		}
		foreach( $assignment in $state.Changes.Remove )
		{
			Remove-RoleAssignmentById -Id $assignment.Id
			Write-Host "  Removed $script:SenderRoleName on $( Format-Scope $assignment.Scope )."
			$acted = $true
		}
		if( $state.App )
		{
			$settings = Merge-ProxyConfiguration -Settings $settings -TenantId $state.TenantId -ClientId $state.App.AppId -Selection @( $state.Selections ) -Certificate $certificate.Reference
			if( $state.DeleteApp )
			{
				Remove-AzADApplication -ObjectId $state.App.Id
				Write-Host "  Deleted the app $( $state.App.AppId )."
				$acted = $true
			}
			else { $keptAppIds.Add( $state.App.AppId ) }
		}
		foreach( $s in @( $state.Selections | Where-Object ReplaceKeyed ) )
		{
			$acted = $true
			Write-Host "  $( $s.Namespace )/$( $s.EntityPath ) no longer uses its shared access key$( if( $s.KeyName ) { " ('$( $s.KeyName )')" } ). Delete that rule if nothing else uses it: this script doesn't."
		}
		if( -not $acted ) { Write-Host '  Nothing to change in Azure.' }
	}
	if( $certificate ) { $settings = Update-ProxyCertificate -Settings $settings -ClientId $keptAppIds.ToArray() -Certificate $certificate.Reference }

	# The configuration
	$changed = -not ( Test-SettingsEqual $original $settings )
	if( $changed )
	{
		if( $file.HasComments ) { Write-Host "Note: $( $c.ConfigFile ) has comments; the rewritten file doesn't keep them (the backup does)." }
		$backup = Write-ProxyConfiguration -Path $c.ConfigFile -Settings $settings
		Write-Host ''
		Write-Host "Wrote $( $c.ConfigFile )$( if( $backup ) { " (backup: $backup)" } )."
	}
	else
	{
		Write-Host ''
		Write-Host "The configuration is already as chosen: $( $c.ConfigFile ) is unchanged."
	}

	# The service
	$installed = $true
	if( $c.SkipInstall ) { Write-Host 'Skipping install, as asked.' }
	elseif( $changed -or -not ( Test-ServiceInstalled $c.ServiceName ) )
	{
		$verb = if( @( Get-ProxyList $settings ).Count -gt 0 ) { 'install' } else { 'uninstall' }
		$exit = Invoke-ProgramCommand $c.ProgramPath ( Get-ServiceArgument $verb -ConfigDir $c.ConfigDir -ServiceName $c.ServiceNameArgument -ServiceAccount $c.ServiceAccount )
		if( $exit -ne 0 )
		{
			$installed = $false
			Write-Warning "$verb failed (exit code $exit). The configuration is written; fix the problem and run this again. Old certificates and credentials are kept until then."
		}
	}
	else { Write-Host 'The service is installed and its configuration unchanged: not restarted.' }

	# Only now that the service uses the new certificate: remove old credentials, then the old certificate
	if( $installed -and -not $c.SkipInstall -and $certificate )
	{
		foreach( $state in ( $states | Where-Object { $_.App -and -not $_.DeleteApp } ) )
		{
			Use-AzTenant -TenantId $state.TenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
			Remove-StaleAppCertificate -AppId $state.App.AppId -Certificate $certificate
		}
		if( $replaced -and $replaced.Thumbprint -ne $certificate.Thumbprint -and -not ( Test-CertificateReferenced $settings $replaced.Reference ) )
		{
			Remove-MachineCertificate $replaced
		}
	}
	if( -not $needed -and $current -and $installed -and -not $c.SkipInstall -and -not ( Test-CertificateReferenced $settings $current.Reference ) -and -not ( $states | Where-Object { $_.App -and -not $_.DeleteApp } ) )
	{
		Remove-MachineCertificate $current
	}
	Write-Host ''
	Write-Host 'Done.'
}

function Invoke-Removal {
	param( [Parameter( Mandatory )] $Context )
	$c = $Context
	$file = Read-ProxyConfiguration $c.ConfigFile
	$original = $file.Settings
	$configured = Get-ConfiguredTenant $original

	Connect-Azure -FirstTenant ( @( $c.Tenant ) + @( $configured ) | Select-Object -First 1 ) -UseDeviceAuthentication:$c.UseDeviceAuthentication
	$tenants = if( $c.Tenant ) { @( $c.Tenant | ForEach-Object { Resolve-TenantId $_ -UseDeviceAuthentication:$c.UseDeviceAuthentication } ) } else { $configured }
	if( -not $tenants ) { Write-Host 'No tenant to remove this machine from: the configuration names none. Name one with -Tenant.'; return }

	$states = @( foreach( $tenantId in $tenants )
		{
			Use-AzTenant -TenantId $tenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
			$state = Get-TenantState -TenantId $tenantId -AppName $c.AppName
			$state.Changes = [pscustomobject]@{ Add = @(); Remove = @( $state.Assignments ) }
			$state
		} )
	Assert-RoleAssignmentRight -State $states -UseDeviceAuthentication:$c.UseDeviceAuthentication

	$appIds = @( $states | Where-Object App | ForEach-Object { $_.App.AppId } )
	$allTenantIds = @( $configured ) + @( $tenants ) | Select-Object -Unique
	$certificate = Find-CurrentCertificate -Reference ( Get-ProxyCertificateReference $original -ClientId $appIds ) -Subject $c.AppName -ConfigDir $c.ConfigDir
	$settings = Remove-ManagedProxy -Settings $original -ClientId $appIds
	# The certificate stays while any proxy still names it (another tenant's, not removed now)
	$stillUsed = $certificate -and ( Test-CertificateReferenced $settings $certificate.Reference )
	if( $certificate -and -not $stillUsed -and @( $allTenantIds | Where-Object { $_ -notin $tenants } ) )
	{
		$stillUsed = $true
	}

	$plan = Get-RemovalPlan -Tenant @( $states | ForEach-Object { [pscustomobject]@{ TenantId = $_.TenantId; AppId = $( if( $_.App ) { $_.App.AppId } ); Assignments = @( $_.Assignments ) } } ) `
		-RemainingProxyCount @( Get-ProxyList $settings ).Count -CertificateStillUsed ( [bool] $stillUsed ) -HasCertificate ( [bool] $certificate ) -SkipInstall:$c.SkipInstall

	Write-Host ''
	Write-Host 'This removes:'
	foreach( $step in $plan )
	{
		switch( $step.Step )
		{
			'RoleAssignment' { Write-Host "  $script:SenderRoleName on $( Format-Scope $step.Target.Scope )" }
			'App' { Write-Host "  the app $( $step.Target ) in tenant $( $step.TenantId )" }
			'Configuration' { Write-Host "  this machine's certificate proxies for those tenants from $( $c.ConfigFile ) (shared-key proxies stay)" }
			'Install' { Write-Host '  nothing of the service: it is reinstalled with the remaining proxies' }
			'Uninstall' { Write-Host '  the service, since no proxies remain' }
			'Certificate' { Write-Host "  the certificate $( $certificate.Thumbprint ) ($( $certificate.Location ))" }
		}
	}
	if( -not ( Read-YesNo 'Go ahead?' -Default $false ) ) { Write-Host 'Nothing changed.'; return }

	$failed = $false
	foreach( $step in $plan )
	{
		switch( $step.Step )
		{
			'RoleAssignment'
			{
				Use-AzTenant -TenantId $step.TenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
				Remove-RoleAssignmentById -Id $step.Target.Id
				Write-Host "Removed $script:SenderRoleName on $( Format-Scope $step.Target.Scope )."
			}
			'App'
			{
				Use-AzTenant -TenantId $step.TenantId -UseDeviceAuthentication:$c.UseDeviceAuthentication
				$app = Get-AzADApplication -ApplicationId $step.Target
				Remove-AzADApplication -ObjectId $app.Id
				Write-Host "Deleted the app $( $step.Target ) in tenant $( $step.TenantId )."
			}
			'Configuration'
			{
				if( Test-SettingsEqual $original $settings ) { Write-Host "$( $c.ConfigFile ) has no proxies to remove." }
				else
				{
					if( $file.HasComments ) { Write-Host "Note: $( $c.ConfigFile ) has comments; the rewritten file doesn't keep them (the backup does)." }
					$backup = Write-ProxyConfiguration -Path $c.ConfigFile -Settings $settings
					Write-Host "Wrote $( $c.ConfigFile )$( if( $backup ) { " (backup: $backup)" } )."
				}
			}
			{ $_ -in 'Install', 'Uninstall' }
			{
				$verb = $step.Step.ToLowerInvariant()
				$exit = Invoke-ProgramCommand $c.ProgramPath ( Get-ServiceArgument $verb -ConfigDir $c.ConfigDir -ServiceName $c.ServiceNameArgument -ServiceAccount $c.ServiceAccount )
				if( $exit -ne 0 )
				{
					$failed = $true
					Write-Warning "$verb failed (exit code $exit). The certificate is kept; fix the problem and run this again."
				}
			}
			'Certificate' { if( -not $failed ) { Remove-MachineCertificate $certificate } }
		}
	}
	Write-Host ''
	Write-Host 'Done.'
}

function Invoke-Main {
	param(
		[string] $ConfigDir,
		[string] $ServiceName,
		[string] $ServiceAccount,
		[switch] $UseDeviceAuthentication,
		[string[]] $Tenant,
		[switch] $RenewCertificate,
		[switch] $Remove,
		[switch] $SkipInstall,
		[string] $ProgramPath
	)
	$program = if( $ProgramPath ) { $ProgramPath } else { Join-Path $PSScriptRoot ( 'HybridConnectionClientProxy' + $( if( $IsWindows ) { '.exe' } else { '' } ) ) }
	Assert-Prerequisite -Program $program -SkipInstall:$SkipInstall

	$dir = if( $ConfigDir ) { $ConfigDir } else { Get-DefaultConfigDir }
	$dir = [IO.Path]::GetFullPath( $dir )
	if( -not ( Test-Path -LiteralPath $dir ) ) { $null = New-Item -ItemType Directory -Path $dir }
	$machine = [Environment]::MachineName

	$context = [pscustomobject]@{
		ConfigDir               = $dir
		ConfigFile              = Join-Path $dir "appsettings.$machine.json"
		MachineName             = $machine
		AppName                 = Get-MachineAppName -MachineName $machine
		ProgramPath             = $program
		ServiceName             = if( $ServiceName ) { $ServiceName } else { Get-DefaultServiceName }
		ServiceNameArgument     = $ServiceName
		ServiceAccount          = $ServiceAccount
		Tenant                  = @( $Tenant | Where-Object { $_ } )
		UseDeviceAuthentication = [bool] $UseDeviceAuthentication
		RenewCertificate        = [bool] $RenewCertificate
		SkipInstall             = [bool] $SkipInstall
	}
	Write-Host "Configuration: $( $context.ConfigFile )"
	if( $Remove ) { Invoke-Removal $context } else { Invoke-Setup $context }
}

#endregion

# Dot-sourced (by the tests), only the functions are defined
if( $MyInvocation.InvocationName -ne '.' ) { Invoke-Main @PSBoundParameters }
