#Requires -Version 7.4
# Pester tests for the setup script's own logic (#33). Nothing here signs in to Azure.
#   Invoke-Pester -Path setup/tests
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll and BeforeEach variables with the It blocks' )]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSAvoidUsingPositionalParameters', '', Justification = 'Test fixtures read better positionally' )]
param()

BeforeAll {
	# Dot-sourced, the script defines its functions and runs nothing
	. ( Join-Path $PSScriptRoot '..' 'Setup-HybridConnectionClientProxy.ps1' )

	function New-Selection( [string] $NamespaceHost, [string] $EntityPath, [int] $Port, [string] $Name, [switch] $ReplaceKeyed )
	{
		[pscustomobject]@{
			NamespaceHost = $NamespaceHost
			EntityPath    = $EntityPath
			Key           = Get-HybridConnectionKey -NamespaceHost $NamespaceHost -EntityPath $EntityPath
			ListenPort    = $Port
			Name          = $Name
			ReplaceKeyed  = [bool] $ReplaceKeyed
		}
	}

	function Get-Fixture
	{
		# As the script writes them: a keyed proxy, this machine's proxy in tenant t1, its proxy in tenant t2, and a
		# key-less proxy using the global EntraId
		@'
{
  "AppSettings": {
    "EntraId": { "Method": "ManagedIdentity" },
    "Proxies": [
      {
        "Name": "sql",
        "HybridConnectionString": "Endpoint=sb://ns1.servicebus.windows.net/;SharedAccessKeyName=machine-a;SharedAccessKey=c2VjcmV0;EntityPath=sql",
        "ListenIPAddress": "127.0.0.2",
        "ListenPort": 14331
      },
      {
        "Name": "app",
        "HybridConnectionString": "Endpoint=sb://ns1.servicebus.windows.net/;EntityPath=app",
        "ListenPort": 14332,
        "EntraId": { "Method": "Certificate", "TenantId": "t1", "ClientId": "app1", "CertificateThumbprint": "AAAA" }
      },
      {
        "Name": "other",
        "HybridConnectionString": "Endpoint=sb://ns2.servicebus.windows.net/;EntityPath=other",
        "ListenPort": 14333,
        "EntraId": { "Method": "Certificate", "TenantId": "t2", "ClientId": "app2", "CertificateThumbprint": "AAAA" }
      },
      {
        "Name": "web",
        "HybridConnectionString": "Endpoint=sb://ns1.servicebus.windows.net/;EntityPath=web",
        "ListenPort": 14334
      }
    ]
  },
  "Serilog": { "MinimumLevel": "Information" }
}
'@ | ConvertFrom-Json -AsHashtable
	}

	$script:Thumbprint = @{ CertificateThumbprint = 'AAAA' }
}

Describe 'ConvertFrom-SelectionText' {
	It 'reads numbers and ranges' {
		$chosen = ConvertFrom-SelectionText '1, 3-5' -Count 6
		$chosen | Should -Be @( 1, 3, 4, 5 )
	}
	It 'sorts and drops repeats' {
		$chosen = ConvertFrom-SelectionText '4 2 2' -Count 6
		$chosen | Should -Be @( 2, 4 )
	}
	It 'means "keep" for an empty answer' {
		ConvertFrom-SelectionText '  ' -Count 3 | Should -BeNullOrEmpty
		$null -eq ( ConvertFrom-SelectionText '' -Count 3 ) | Should -BeTrue
	}
	It 'means "none" for none' {
		$chosen = ConvertFrom-SelectionText 'None' -Count 3
		$null -eq $chosen | Should -BeFalse
		$chosen.Count | Should -Be 0
	}
	It 'refuses <Text>' -TestCases @(
		@{ Text = '4' }, @{ Text = '0' }, @{ Text = '3-2' }, @{ Text = 'x' }, @{ Text = '1-9' }
	) {
		{ ConvertFrom-SelectionText $Text -Count 3 } | Should -Throw
	}
}

Describe 'Get-NextFreePort' {
	It 'starts at the first port' { Get-NextFreePort -Used @() | Should -Be 14331 }
	It 'skips ports in use' { Get-NextFreePort -Used @( 14331, 14332, 14334 ) | Should -Be 14333 }
	It 'starts where asked' { Get-NextFreePort -Used @( 50000 ) -Start 50000 | Should -Be 50001 }
}

Describe 'Test-ActionAllowed' {
	BeforeAll { $write = 'Microsoft.Authorization/roleAssignments/write' }

	It 'allows Owner' {
		Test-ActionAllowed $write @( @{ actions = @( '*' ); notActions = @() } ) | Should -BeTrue
	}
	It 'allows User Access Administrator' {
		Test-ActionAllowed $write @( @{ actions = @( '*/read', 'Microsoft.Authorization/*', 'Microsoft.Support/*' ); notActions = @() } ) | Should -BeTrue
	}
	It 'allows Role Based Access Control Administrator, in any case' {
		Test-ActionAllowed $write @( @{ actions = @( 'Microsoft.Authorization/roleAssignments/Write' ); notActions = @() } ) | Should -BeTrue
	}
	It 'refuses Contributor' {
		$contributor = @{ actions = @( '*' ); notActions = @( 'Microsoft.Authorization/*/Delete', 'Microsoft.Authorization/*/Write', 'Microsoft.Authorization/elevateAccess/Action' ) }
		Test-ActionAllowed $write @( $contributor ) | Should -BeFalse
	}
	It 'refuses Reader' {
		Test-ActionAllowed $write @( @{ actions = @( '*/read' ); notActions = @() } ) | Should -BeFalse
	}
	It "doesn't let one role's notActions take away another's actions" {
		$contributor = @{ actions = @( '*' ); notActions = @( 'Microsoft.Authorization/*/Write' ) }
		$uaa = @{ actions = @( 'Microsoft.Authorization/*' ); notActions = @() }
		Test-ActionAllowed $write @( $contributor, $uaa ) | Should -BeTrue
	}
	It 'refuses with no permissions' { Test-ActionAllowed $write @() | Should -BeFalse }
}

Describe 'ConvertFrom-HybridConnectionString' {
	It 'reads a keyed connection string' {
		$info = ConvertFrom-HybridConnectionString 'Endpoint=sb://NS1.servicebus.windows.net/;SharedAccessKeyName=rule;SharedAccessKey=abc=;EntityPath=Sql'
		$info.NamespaceHost | Should -Be 'ns1.servicebus.windows.net'
		$info.EntityPath | Should -Be 'Sql'
		$info.Key | Should -Be 'ns1.servicebus.windows.net/sql'
		$info.HasKey | Should -BeTrue
		$info.KeyName | Should -Be 'rule'
	}
	It 'reads a key-less one' {
		$info = ConvertFrom-HybridConnectionString ( New-KeylessConnectionString -NamespaceHost 'ns1.servicebus.windows.net' -EntityPath 'app' )
		$info.HasKey | Should -BeFalse
		$info.Key | Should -Be 'ns1.servicebus.windows.net/app'
	}
	It 'gives nothing for <Text>' -TestCases @( @{ Text = '' }, @{ Text = 'Endpoint=sb://ns/' }, @{ Text = 'EntityPath=x' }, @{ Text = 'Endpoint=not a uri;EntityPath=x' } ) {
		ConvertFrom-HybridConnectionString $Text | Should -BeNullOrEmpty
	}
}

Describe 'Merge-ProxyConfiguration' {
	BeforeEach {
		$settings = Get-Fixture
		$keep = New-Selection 'ns1.servicebus.windows.net' 'app' 14332 'app'
	}

	It 'changes nothing when the selection is what is configured' {
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @( $keep ) -Certificate $Thumbprint
		Test-SettingsEqual $settings $merged | Should -BeTrue
	}

	It 'drops a deselected proxy and keeps everything else' {
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @() -Certificate $Thumbprint
		$names = @( Get-ProxyList $merged | ForEach-Object { $_.Name } )
		$names | Should -Be @( 'sql', 'other', 'web' )
		# The shared-key proxy, the global EntraId and other sections are untouched
		( Get-ProxyList $merged )[0] | ConvertTo-Json -Compress | Should -Be ( ( Get-ProxyList $settings )[0] | ConvertTo-Json -Compress )
		$merged.AppSettings.EntraId.Method | Should -Be 'ManagedIdentity'
		$merged.Serilog.MinimumLevel | Should -Be 'Information'
	}

	It 'adds a new hybrid connection at the end, signing in with the certificate' {
		$new = New-Selection 'ns3.servicebus.windows.net' 'files' 14335 'files'
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @( $keep, $new ) -Certificate $Thumbprint
		$proxies = @( Get-ProxyList $merged )
		$proxies.Count | Should -Be 5
		$added = $proxies[4]
		$added.Name | Should -Be 'files'
		$added.HybridConnectionString | Should -Be 'Endpoint=sb://ns3.servicebus.windows.net/;EntityPath=files'
		$added.ListenPort | Should -Be 14335
		$added.EntraId.Method | Should -Be 'Certificate'
		$added.EntraId.TenantId | Should -Be 't1'
		$added.EntraId.ClientId | Should -Be 'app1'
		$added.EntraId.CertificateThumbprint | Should -Be 'AAAA'
		$added.Contains( 'ListenIPAddress' ) | Should -BeFalse
	}

	It 'updates a proxy in place' {
		$moved = New-Selection 'ns1.servicebus.windows.net' 'app' 15000 'renamed'
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @( $moved ) -Certificate $Thumbprint
		$proxy = @( Get-ProxyList $merged )[1]
		$proxy.Name | Should -Be 'renamed'
		$proxy.ListenPort | Should -Be 15000
	}

	It "leaves a shared-key proxy alone when it isn't switched" {
		$sql = New-Selection 'ns1.servicebus.windows.net' 'sql' 14331 'sql'
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @( $keep, $sql ) -Certificate $Thumbprint
		Test-SettingsEqual $settings $merged | Should -BeTrue
	}

	It 'switches a shared-key proxy to the certificate, in its place, keeping its listen address' {
		$sql = New-Selection 'ns1.servicebus.windows.net' 'sql' 14331 'sql' -ReplaceKeyed
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @( $keep, $sql ) -Certificate $Thumbprint
		$proxies = @( Get-ProxyList $merged )
		$proxies.Count | Should -Be 4
		$proxies[0].HybridConnectionString | Should -Be 'Endpoint=sb://ns1.servicebus.windows.net/;EntityPath=sql'
		$proxies[0].ListenIPAddress | Should -Be '127.0.0.2'
		$proxies[0].EntraId.ClientId | Should -Be 'app1'
	}

	It "doesn't touch another tenant's proxies" {
		$merged = Merge-ProxyConfiguration -Settings $settings -TenantId 't2' -ClientId 'app2' -Selection @() -Certificate $Thumbprint
		@( Get-ProxyList $merged | ForEach-Object { $_.Name } ) | Should -Be @( 'sql', 'app', 'web' )
	}

	It "doesn't change its input" {
		$before = $settings | ConvertTo-Json -Depth 10
		$null = Merge-ProxyConfiguration -Settings $settings -TenantId 't1' -ClientId 'app1' -Selection @() -Certificate $Thumbprint
		$settings | ConvertTo-Json -Depth 10 | Should -Be $before
	}

	It 'starts an empty file' {
		$merged = Merge-ProxyConfiguration -Settings ( [ordered]@{} ) -TenantId 't1' -ClientId 'app1' -Selection @( $keep ) -Certificate @{ CertificatePath = '/x/hccp.pem' }
		$proxies = @( Get-ProxyList $merged )
		$proxies.Count | Should -Be 1
		$proxies[0].EntraId.CertificatePath | Should -Be '/x/hccp.pem'
		# A single proxy is still written as a list
		$merged | ConvertTo-Json -Depth 10 | Should -Match '"Proxies": \['
	}

	It 'matches setting names without regard to case, as .NET configuration does' {
		$lower = '{ "appSettings": { "proxies": [ { "hybridConnectionString": "Endpoint=sb://ns1.servicebus.windows.net/;EntityPath=app", "listenPort": 1, "entraId": { "method": "certificate", "clientId": "APP1" } } ] } }' |
			ConvertFrom-Json -AsHashtable
		$merged = Merge-ProxyConfiguration -Settings $lower -TenantId 't1' -ClientId 'app1' -Selection @() -Certificate $Thumbprint
		@( Get-ProxyList $merged ).Count | Should -Be 0
		$merged.Keys | Should -Be @( 'appSettings' )
	}
}

Describe 'Update-ProxyCertificate' {
	It 'points the managed proxies of these apps at the new certificate, and no others' {
		$updated = Update-ProxyCertificate -Settings ( Get-Fixture ) -ClientId @( 'app1' ) -Certificate @{ CertificatePath = '/x/new.pem' }
		$proxies = @( Get-ProxyList $updated )
		$proxies[1].EntraId.CertificatePath | Should -Be '/x/new.pem'
		$proxies[1].EntraId.Contains( 'CertificateThumbprint' ) | Should -BeFalse
		$proxies[2].EntraId.CertificateThumbprint | Should -Be 'AAAA'
	}
}

Describe 'Remove-ManagedProxy' {
	It "removes the apps' proxies and keeps the rest" {
		$removed = Remove-ManagedProxy -Settings ( Get-Fixture ) -ClientId @( 'app1', 'app2' )
		@( Get-ProxyList $removed | ForEach-Object { $_.Name } ) | Should -Be @( 'sql', 'web' )
	}
}

Describe 'Reading the configuration' {
	It 'finds the tenants set up with a certificate' {
		$tenants = Get-ConfiguredTenant ( Get-Fixture )
		$tenants | Should -Be @( 't1', 't2' )
	}
	It 'finds the certificates the managed proxies use, once each' {
		$references = Get-ProxyCertificateReference ( Get-Fixture ) -ClientId @( 'app1', 'app2' )
		$references.Count | Should -Be 1
		$references[0].CertificateThumbprint | Should -Be 'AAAA'
	}
	It 'knows whether a certificate is still named' {
		$settings = Get-Fixture
		Test-CertificateReferenced $settings @{ CertificateThumbprint = 'aa aa' } | Should -BeTrue
		Test-CertificateReferenced $settings @{ CertificateThumbprint = 'BBBB' } | Should -BeFalse
		Test-CertificateReferenced ( Remove-ManagedProxy $settings -ClientId @( 'app1', 'app2' ) ) @{ CertificateThumbprint = 'AAAA' } | Should -BeFalse
	}
	It 'spots comments, but not // in a string' {
		Test-JsonHasComment "{ // note`n ""a"": 1 }" | Should -BeTrue
		Test-JsonHasComment '{ /* note */ "a": 1 }' | Should -BeTrue
		Test-JsonHasComment '{ "a": "http://x", "b": "say \"//\"" }' | Should -BeFalse
	}
}

Describe 'Get-CertificateAction' {
	BeforeAll { $now = [datetime]'2026-12-16T12:00:00Z' }
	It 'creates one when there is none' { Get-CertificateAction -NotAfter $null -Now $now | Should -Be 'Create' }
	It 'keeps one with time left' { Get-CertificateAction -NotAfter $now.AddDays( 100 ) -Now $now | Should -Be 'Keep' }
	It 'renews one within 30 days of expiry' { Get-CertificateAction -NotAfter $now.AddDays( 29 ) -Now $now | Should -Be 'Renew' }
	It 'renews an expired one' { Get-CertificateAction -NotAfter $now.AddDays( -1 ) -Now $now | Should -Be 'Renew' }
	It 'renews when asked' { Get-CertificateAction -NotAfter $now.AddDays( 300 ) -Now $now -Renew | Should -Be 'Renew' }
}

Describe 'Matching app credentials to the certificate' {
	BeforeAll {
		$thumbprint = '00112233445566778899AABBCCDDEEFF00112233'
		$notAfter = [datetime]'2027-12-16T12:00:00Z'
		function New-AppKey( $Identifier, $End = [datetime]'2027-01-01T00:00:00Z', $Type = 'AsymmetricX509Cert', $KeyId = 'k' )
		{
			[pscustomobject]@{ CustomKeyIdentifier = $Identifier; EndDateTime = $End; Type = $Type; KeyId = $KeyId }
		}
	}
	It 'matches the thumbprint as bytes' {
		Test-KeyCredentialMatch ( New-AppKey ( [Convert]::FromHexString( $thumbprint ) ) ) -Thumbprint $thumbprint | Should -BeTrue
	}
	It 'matches the thumbprint as hex text, in bytes or a string' {
		Test-KeyCredentialMatch ( New-AppKey ( [Text.Encoding]::UTF8.GetBytes( $thumbprint ) ) ) -Thumbprint $thumbprint.ToLowerInvariant() | Should -BeTrue
		Test-KeyCredentialMatch ( New-AppKey $thumbprint ) -Thumbprint $thumbprint | Should -BeTrue
	}
	It 'matches the thumbprint as base64 text' {
		Test-KeyCredentialMatch ( New-AppKey ( [Convert]::ToBase64String( [Convert]::FromHexString( $thumbprint ) ) ) ) -Thumbprint $thumbprint | Should -BeTrue
	}
	It "doesn't match another certificate" {
		Test-KeyCredentialMatch ( New-AppKey ( [Convert]::FromHexString( 'FF' * 20 ) ) -End $notAfter ) -Thumbprint $thumbprint -NotAfter $notAfter | Should -BeFalse
	}
	It 'falls back to the end date without an identifier' {
		Test-KeyCredentialMatch ( New-AppKey $null -End $notAfter ) -Thumbprint $thumbprint -NotAfter $notAfter | Should -BeTrue
		Test-KeyCredentialMatch ( New-AppKey $null -End $notAfter.AddDays( 1 ) ) -Thumbprint $thumbprint -NotAfter $notAfter | Should -BeFalse
	}
	It 'finds the stale certificate credentials only' {
		$keys = @(
			New-AppKey ( [Convert]::FromHexString( $thumbprint ) ) -KeyId 'current'
			New-AppKey ( [Convert]::FromHexString( 'FF' * 20 ) ) -KeyId 'old'
			New-AppKey $null -Type 'Symmetric' -KeyId 'other'
		)
		$stale = Get-StaleCredential -AppKey $keys -Thumbprint $thumbprint -NotAfter $notAfter
		@( $stale | ForEach-Object KeyId ) | Should -Be @( 'old' )
	}
}

Describe 'Get-RoleAssignmentChange' {
	It 'adds what is missing and removes what is no longer wanted' {
		$current = @(
			[pscustomobject]@{ Id = 'a1'; Scope = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/app' }
			[pscustomobject]@{ Id = 'a2'; Scope = '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/old' }
		)
		$desired = @(
			'/subscriptions/s/resourceGroups/RG/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/app'
			'/subscriptions/s/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/new'
		)
		$changes = Get-RoleAssignmentChange -Current $current -DesiredScope $desired
		$changes.Add | Should -Be @( '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/new' )
		@( $changes.Remove | ForEach-Object Id ) | Should -Be @( 'a2' )
	}
	It 'changes nothing when they match' {
		$current = @( [pscustomobject]@{ Id = 'a1'; Scope = '/x/app' } )
		$changes = Get-RoleAssignmentChange -Current $current -DesiredScope @( '/x/app' )
		$changes.Add.Count | Should -Be 0
		$changes.Remove.Count | Should -Be 0
	}
}

Describe 'Get-RemovalPlan' {
	BeforeAll {
		$tenants = @(
			[pscustomobject]@{ TenantId = 't1'; AppId = 'app1'; Assignments = @( [pscustomobject]@{ Id = 'r1'; Scope = '/s1' }, [pscustomobject]@{ Id = 'r2'; Scope = '/s2' } ) }
			[pscustomobject]@{ TenantId = 't2'; AppId = $null; Assignments = @() }
		)
	}
	It 'removes role assignments before the app, then the configuration, the service and the certificate' {
		$plan = Get-RemovalPlan -Tenant $tenants -RemainingProxyCount 0 -CertificateStillUsed $false -HasCertificate $true
		@( $plan | ForEach-Object Step ) | Should -Be @( 'RoleAssignment', 'RoleAssignment', 'App', 'Configuration', 'Uninstall', 'Certificate' )
		@( $plan | Where-Object Step -eq 'RoleAssignment' | ForEach-Object { $_.Target.Id } ) | Should -Be @( 'r1', 'r2' )
	}
	It 'reinstalls when proxies remain, and keeps a certificate still in use' {
		$plan = Get-RemovalPlan -Tenant $tenants -RemainingProxyCount 1 -CertificateStillUsed $true -HasCertificate $true
		@( $plan | ForEach-Object Step ) | Should -Be @( 'RoleAssignment', 'RoleAssignment', 'App', 'Configuration', 'Install' )
	}
	It 'leaves the service and the certificate alone with -SkipInstall' {
		$plan = Get-RemovalPlan -Tenant $tenants -RemainingProxyCount 0 -CertificateStillUsed $false -HasCertificate $true -SkipInstall
		@( $plan | ForEach-Object Step ) | Should -Be @( 'RoleAssignment', 'RoleAssignment', 'App', 'Configuration' )
	}
}

Describe 'The configuration file' {
	It 'is written and read back, with a backup of the old one' {
		$path = Join-Path $TestDrive 'appsettings.TEST.json'
		Set-Content -LiteralPath $path -Value '{ // a comment
  "AppSettings": { "Proxies": [] } }'
		$file = Read-ProxyConfiguration $path
		$file.Exists | Should -BeTrue
		$file.HasComments | Should -BeTrue

		$merged = Merge-ProxyConfiguration -Settings $file.Settings -TenantId 't1' -ClientId 'app1' -Selection @( New-Selection 'ns1.servicebus.windows.net' 'app' 14332 'app' ) -Certificate $Thumbprint
		$backup = Write-ProxyConfiguration -Path $path -Settings $merged -Now ( [datetime]'2026-12-16T12:34:56' )
		$backup | Should -Be "$path.20261216-123456.bak"
		Get-Content -LiteralPath $backup -Raw | Should -Match 'a comment'

		$again = Read-ProxyConfiguration $path
		$again.HasComments | Should -BeFalse
		Test-SettingsEqual $merged $again.Settings | Should -BeTrue
	}
	It "doesn't overwrite a backup made in the same second" {
		$path = Join-Path $TestDrive 'appsettings.TWICE.json'
		Set-Content -LiteralPath $path -Value '{ "first": 1 }'
		$now = [datetime]'2026-12-16T12:34:56'
		$first = Write-ProxyConfiguration -Path $path -Settings ( [ordered]@{ second = 2 } ) -Now $now
		$second = Write-ProxyConfiguration -Path $path -Settings ( [ordered]@{ third = 3 } ) -Now $now
		$second | Should -Be "$path.20261216-123456-2.bak"
		Get-Content -LiteralPath $first -Raw | Should -Match 'first'
		Get-Content -LiteralPath $second -Raw | Should -Match 'second'
	}
	It 'is new and readable only by its owner on Linux' -Skip:( -not $IsLinux ) {
		$path = Join-Path $TestDrive 'appsettings.NEW.json'
		$backup = Write-ProxyConfiguration -Path $path -Settings ( [ordered]@{ AppSettings = [ordered]@{ Proxies = @() } } )
		$backup | Should -BeNullOrEmpty
		( Get-Item -LiteralPath $path ).UnixFileMode | Should -Be ( [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite )
	}
	It 'reads as empty when missing' {
		$file = Read-ProxyConfiguration ( Join-Path $TestDrive 'missing.json' )
		$file.Exists | Should -BeFalse
		$file.Settings.Count | Should -Be 0
	}
}

Describe 'The certificate on Linux' -Skip:( -not $IsLinux ) {
	It 'is a PEM file of certificate and key, mode 0600, valid for a year' {
		$certificate = New-MachineCertificate -Subject 'Hybrid Connection Client Proxy (TEST)' -ConfigDir $TestDrive
		$path = $certificate.Reference['CertificatePath']
		Split-Path -Leaf $path | Should -Be ( 'hccp-{0}.pem' -f $certificate.Thumbprint.Substring( 0, 8 ).ToLowerInvariant() )
		( Get-Item -LiteralPath $path ).UnixFileMode | Should -Be ( [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite )

		$loaded = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile( $path )
		$loaded.HasPrivateKey | Should -BeTrue
		$loaded.Thumbprint | Should -Be $certificate.Thumbprint
		$loaded.Subject | Should -Be 'CN=Hybrid Connection Client Proxy (TEST)'
		[System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey( $loaded ).ExportParameters( $false ).Modulus.Length * 8 | Should -Be 2048
		( $loaded.NotAfter - ( Get-Date ) ).TotalDays | Should -BeGreaterThan 360
	}
	It 'is found again, newest first, without the configuration naming it' {
		$dir = Join-Path $TestDrive 'find'
		$null = New-Item -ItemType Directory -Path $dir
		$first = New-MachineCertificate -Subject 'X' -ConfigDir $dir
		$found = Find-CurrentCertificate -Reference @() -Subject 'X' -ConfigDir $dir
		$found.Thumbprint | Should -Be $first.Thumbprint
		$byReference = Find-CurrentCertificate -Reference @( $first.Reference ) -Subject 'X' -ConfigDir $TestDrive
		$byReference.Thumbprint | Should -Be $first.Thumbprint
	}
	It 'is removed' {
		$certificate = New-MachineCertificate -Subject 'Y' -ConfigDir $TestDrive
		Remove-MachineCertificate $certificate 6> $null
		Test-Path -LiteralPath $certificate.Reference['CertificatePath'] | Should -BeFalse
	}
}

Describe 'The service command line' {
	It 'installs with the configuration folder, and the name and account only when given' {
		$arguments = Get-ServiceArgument 'install' -ConfigDir '/c'
		$arguments | Should -Be @( 'install', '--config', '/c' )
		$arguments = Get-ServiceArgument 'install' -ConfigDir 'C:\c' -ServiceName 'P' -ServiceAccount 'LocalService'
		$arguments | Should -Be @( 'install', '--name', 'P', '--config', 'C:\c', '--account', 'LocalService' )
		$arguments = Get-ServiceArgument 'uninstall' -ConfigDir '/c' -ServiceName 'p'
		$arguments | Should -Be @( 'uninstall', '--name', 'p' )
	}
	It 'shortens a hybrid connection scope for messages' {
		Format-Scope '/subscriptions/s/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1/hybridConnections/app' | Should -Be 'ns1/app'
		Format-Scope '/subscriptions/s' | Should -Be '/subscriptions/s'
	}
	It 'names the app for the machine' {
		Get-MachineAppName -MachineName 'SQUIBBLE' | Should -Be 'Hybrid Connection Client Proxy (SQUIBBLE)'
	}
}
