#Requires -Version 7.4
# Whole runs of the setup script (#33) against a simulated Azure: one tenant, one subscription, one Relay namespace
# with three hybrid connections, and an in-memory directory of apps. The prompts are answered from a queue and the
# program is a stand-in that records what it was asked to do. Linux only: on Windows the script makes the
# certificate in LocalMachine\My, which a test shouldn't touch.
#   Invoke-Pester -Path setup/tests
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll variables with the It blocks' )]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSAvoidGlobalVars', '', Justification = 'The simulated Azure is global so that the stubs, called from the script, see it' )]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSReviewUnusedParameter', '', Justification = 'The stubs take the parameters the script passes, as the real cmdlets do' )]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute( 'PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Stubs' )]
param()

Describe 'A whole run, against a simulated Azure' -Skip:( -not $IsLinux ) {
	BeforeAll {
		. ( Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'Setup-HybridConnectionClientProxy.ps1' )

		$namespaceId = '/subscriptions/s1/resourceGroups/rg/providers/Microsoft.Relay/namespaces/ns1'
		$global:SimulatedAzure = @{
			Tenant      = 't1'
			Apps        = [System.Collections.Generic.List[object]]::new()
			Assignments = [System.Collections.Generic.List[object]]::new()
			Allowed     = $true
			Log         = [System.Collections.Generic.List[string]]::new()
			Answers     = [System.Collections.Generic.Queue[string]]::new()
			NamespaceId = $namespaceId
		}

		function global:Connect-AzAccount( [string] $Tenant, [switch] $UseDeviceAuthentication ) { if( $Tenant ) { $global:SimulatedAzure.Tenant = $Tenant } }
		function global:Set-AzContext( [string] $Tenant ) { $global:SimulatedAzure.Tenant = $Tenant }
		function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = $global:SimulatedAzure.Tenant } } }
		function global:Get-AzTenant { [pscustomobject]@{ Id = 't1'; Name = 'Test tenant'; DefaultDomain = 'test.example' } }
		function global:Get-AzSubscription( [string] $TenantId ) { [pscustomobject]@{ Id = 's1'; Name = 'Test subscription'; State = 'Enabled' } }

		function global:Invoke-AzRestMethod( [string] $Method, [string] $Path, [string] $Uri, [string] $Payload )
		{
			$azure = $global:SimulatedAzure
			$route = ( $Path -split '\?' )[0]
			$body = switch -regex ( "$Method $route" )
			{
				'^GET /subscriptions/s1/providers/Microsoft\.Relay/namespaces$' {
					@{ value = @( @{ id = $azure.NamespaceId; name = 'ns1'; properties = @{ serviceBusEndpoint = 'https://ns1.servicebus.windows.net:443/' } } ) }
				}
				'^GET .*/namespaces/ns1/hybridConnections$' {
					@{ value = @( 'sql', 'app', 'files' | ForEach-Object { @{ id = "$( $azure.NamespaceId )/hybridConnections/$_"; name = $_ } } ) }
				}
				'^GET .*/roleDefinitions$' { @{ value = @( @{ name = 'sender-guid' } ) } }
				'^GET /subscriptions/s1/providers/Microsoft\.Authorization/roleAssignments$' {
					$principal = [regex]::Match( [uri]::UnescapeDataString( $Path ), "principalId eq '([^']+)'" ).Groups[1].Value
					@{ value = @( $azure.Assignments | Where-Object PrincipalId -eq $principal | ForEach-Object {
								@{ id = $_.Id; properties = @{ scope = $_.Scope; roleDefinitionId = '/subscriptions/s1/providers/Microsoft.Authorization/roleDefinitions/sender-guid' } } } ) }
				}
				'^GET .*/providers/Microsoft\.Authorization/permissions$' {
					$actions = if( $azure.Allowed ) { @( '*' ) } else { @( '*/read' ) }
					@{ value = @( @{ actions = $actions; notActions = @() } ) }
				}
				'^PUT (.*)/providers/Microsoft\.Authorization/roleAssignments/[^/]+$' {
					$scope = $Matches[1]
					$principal = ( $Payload | ConvertFrom-Json ).properties.principalId
					$azure.Assignments.Add( [pscustomobject]@{ Id = $route; Scope = $scope; PrincipalId = $principal } )
					$azure.Log.Add( "grant $( ( $scope -split '/' )[-1] )" )
					@{}
				}
				'^DELETE (.*)$' {
					$id = $Matches[1]
					$assignment = $azure.Assignments | Where-Object Id -eq $id
					$null = $azure.Assignments.Remove( $assignment )
					$azure.Log.Add( "revoke $( ( $assignment.Scope -split '/' )[-1] )" )
					@{}
				}
				default { throw "The simulated Azure doesn't know $Method $Path $Uri" }
			}
			[pscustomobject]@{ StatusCode = 200; Content = ( $body | ConvertTo-Json -Depth 10 ) }
		}

		function global:Get-AzADApplication( [string] $DisplayName, [string] $ApplicationId )
		{
			$global:SimulatedAzure.Apps | Where-Object { ( $DisplayName -and $_.DisplayName -eq $DisplayName ) -or ( $ApplicationId -and $_.AppId -eq $ApplicationId ) }
		}
		function global:New-AzADApplication( [string] $DisplayName, [string] $SignInAudience, [string] $Note )
		{
			$app = [pscustomobject]@{ AppId = "app-$( $global:SimulatedAzure.Apps.Count + 1 )"; Id = "object-$( $global:SimulatedAzure.Apps.Count + 1 )"; DisplayName = $DisplayName; Keys = [System.Collections.Generic.List[object]]::new(); HasPrincipal = $false }
			$global:SimulatedAzure.Apps.Add( $app )
			$global:SimulatedAzure.Log.Add( 'create app' )
			$app
		}
		function global:Remove-AzADApplication( [string] $ObjectId )
		{
			$app = $global:SimulatedAzure.Apps | Where-Object Id -eq $ObjectId
			$null = $global:SimulatedAzure.Apps.Remove( $app )
			$global:SimulatedAzure.Log.Add( 'delete app' )
		}
		function global:Get-AzADServicePrincipal( [string] $ApplicationId )
		{
			$app = $global:SimulatedAzure.Apps | Where-Object { $_.AppId -eq $ApplicationId -and $_.HasPrincipal }
			if( $app ) { [pscustomobject]@{ Id = "principal-of-$ApplicationId"; AppId = $ApplicationId } }
		}
		function global:New-AzADServicePrincipal( [string] $ApplicationId )
		{
			( $global:SimulatedAzure.Apps | Where-Object AppId -eq $ApplicationId ).HasPrincipal = $true
			Get-AzADServicePrincipal -ApplicationId $ApplicationId
		}
		function global:Get-AzADAppCredential( [string] $ApplicationId ) { ( $global:SimulatedAzure.Apps | Where-Object AppId -eq $ApplicationId ).Keys }
		function global:New-AzADAppCredential( [string] $ApplicationId, [string] $CertValue, [datetime] $StartDate, [datetime] $EndDate )
		{
			$certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new( [Convert]::FromBase64String( $CertValue ) )
			$app = $global:SimulatedAzure.Apps | Where-Object AppId -eq $ApplicationId
			# As Entra ID does: the thumbprint, as bytes, is the custom key identifier
			$app.Keys.Add( [pscustomobject]@{ KeyId = [guid]::NewGuid().ToString(); Type = 'AsymmetricX509Cert'; CustomKeyIdentifier = $certificate.GetCertHash(); EndDateTime = $EndDate } )
			$global:SimulatedAzure.Log.Add( 'add key' )
		}
		function global:Remove-AzADAppCredential( [string] $ApplicationId, [string] $KeyId )
		{
			$app = $global:SimulatedAzure.Apps | Where-Object AppId -eq $ApplicationId
			$null = $app.Keys.Remove( ( $app.Keys | Where-Object KeyId -eq $KeyId ) )
			$global:SimulatedAzure.Log.Add( 'remove key' )
		}

		Mock Read-Host { if( $global:SimulatedAzure.Answers.Count -eq 0 ) { throw 'The script asked more than the test answered.' }; $global:SimulatedAzure.Answers.Dequeue() }

		# The program: records its command line, and makes or removes the unit file as install and uninstall would
		$configHome = Join-Path $TestDrive 'xdg'
		$unit = Join-Path $configHome 'systemd/user/hybridconnectionclientproxy.service'
		$programLog = Join-Path $TestDrive 'program.log'
		$program = Join-Path $TestDrive 'program.sh'
		Set-Content -LiteralPath $program -Value @"
#!/bin/sh
echo "`$*" >> '$programLog'
case "`$1" in
	install) mkdir -p '$( Split-Path $unit )' && touch '$unit' ;;
	uninstall) rm -f '$unit' ;;
esac
"@
		chmod +x $program
		$savedConfigHome = $env:XDG_CONFIG_HOME
		$env:XDG_CONFIG_HOME = $configHome

		$configDir = Join-Path $TestDrive 'config'
		$null = New-Item -ItemType Directory -Path $configDir
		$configFile = Join-Path $configDir 'appsettings.TEST.json'
		# A proxy with a key is there to start with
		Set-Content -LiteralPath $configFile -Value '{ "AppSettings": { "Proxies": [ { "Name": "sql", "HybridConnectionString": "Endpoint=sb://ns1.servicebus.windows.net/;SharedAccessKeyName=machine;SharedAccessKey=c2VjcmV0;EntityPath=sql", "ListenPort": 24331 } ] } }'

		function New-RunContext( [switch] $RenewCertificate )
		{
			[pscustomobject]@{
				ConfigDir               = $configDir
				ConfigFile              = $configFile
				MachineName             = 'TEST'
				AppName                 = Get-MachineAppName -MachineName 'TEST'
				ProgramPath             = $program
				ServiceName             = 'hybridconnectionclientproxy'
				ServiceNameArgument     = $null
				ServiceAccount          = $null
				Tenant                  = @()
				UseDeviceAuthentication = $false
				RenewCertificate        = [bool] $RenewCertificate
				SkipInstall             = $false
			}
		}
		function Send-Answer( [string[]] $Answer ) { foreach( $a in $Answer ) { $global:SimulatedAzure.Answers.Enqueue( $a ) } }
		function Get-Proxy { @( ( Get-Content -LiteralPath $configFile -Raw | ConvertFrom-Json -AsHashtable ).AppSettings.Proxies ) }
		function Get-ProgramRun { if( Test-Path -LiteralPath $programLog ) { @( Get-Content -LiteralPath $programLog ) } else { @() } }
		function Get-Granted { @( $global:SimulatedAzure.Assignments | ForEach-Object { ( $_.Scope -split '/' )[-1] } | Sort-Object ) }
		function Get-Pem { @( Get-ChildItem -LiteralPath $configDir -Filter 'hccp-*.pem' ) }
		# The connections are listed sorted: 1 app, 2 files, 3 sql
	}

	AfterAll {
		$env:XDG_CONFIG_HOME = $savedConfigHome
		foreach( $name in 'Connect-AzAccount', 'Set-AzContext', 'Get-AzContext', 'Get-AzTenant', 'Get-AzSubscription', 'Invoke-AzRestMethod',
			'Get-AzADApplication', 'New-AzADApplication', 'Remove-AzADApplication', 'Get-AzADServicePrincipal', 'New-AzADServicePrincipal',
			'Get-AzADAppCredential', 'New-AzADAppCredential', 'Remove-AzADAppCredential' )
		{
			Remove-Item -LiteralPath "Function:\$name" -ErrorAction SilentlyContinue
		}
		Remove-Variable -Name SimulatedAzure -Scope Global -ErrorAction SilentlyContinue
	}

	BeforeEach { $global:SimulatedAzure.Log.Clear() }
	AfterEach { $global:SimulatedAzure.Answers.Count | Should -Be 0 -Because 'every answer should have been asked for' }

	It 'stops before creating anything when the account may not grant roles' {
		$global:SimulatedAzure.Allowed = $false
		try
		{
			# Tenant 1, then done; hybrid connection 1 (app), default port and name
			Send-Answer '1', '', '1', '', ''
			{ Invoke-Setup ( New-RunContext ) 6> $null } | Should -Throw "*can't do all of this*"
		}
		finally { $global:SimulatedAzure.Allowed = $true }
		$global:SimulatedAzure.Apps.Count | Should -Be 0
		Get-Pem | Should -BeNullOrEmpty
		@( Get-Proxy ).Count | Should -Be 1
	}

	It 'sets up the chosen hybrid connections on a first run' {
		Send-Answer '1', '', '1,2', '', '', '', 'files-proxy'
		Invoke-Setup ( New-RunContext ) 6> $null

		$global:SimulatedAzure.Apps.Count | Should -Be 1
		$app = $global:SimulatedAzure.Apps[0]
		$app.DisplayName | Should -Be 'Hybrid Connection Client Proxy (TEST)'
		$app.Keys.Count | Should -Be 1
		Get-Granted | Should -Be @( 'app', 'files' )
		Get-Pem | Should -HaveCount 1

		$proxies = Get-Proxy
		$proxies.Count | Should -Be 3
		$proxies[0].Name | Should -Be 'sql' -Because 'the shared-key proxy is kept'
		$proxies[0].HybridConnectionString | Should -Match 'SharedAccessKey='
		$proxies[1].EntraId.ClientId | Should -Be $app.AppId
		$proxies[1].EntraId.TenantId | Should -Be 't1'
		$proxies[1].EntraId.CertificatePath | Should -Be ( Get-Pem )[0].FullName
		$proxies[2].Name | Should -Be 'files-proxy'
		$proxies[1].ListenPort | Should -Not -Be $proxies[2].ListenPort
		Get-ProgramRun | Should -Be @( "install --config $configDir" )
	}

	It 'changes nothing when run again with nothing changed' {
		$before = Get-Content -LiteralPath $configFile -Raw
		$backups = @( Get-ChildItem -LiteralPath $configDir -Filter '*.bak' ).Count
		# The tenant is configured, so included; keep the selection; keep the ports and names
		Send-Answer '', '', '', '', '', ''
		Invoke-Setup ( New-RunContext ) 6> $null

		Get-Content -LiteralPath $configFile -Raw | Should -Be $before
		@( Get-ChildItem -LiteralPath $configDir -Filter '*.bak' ).Count | Should -Be $backups
		$global:SimulatedAzure.Log | Should -BeNullOrEmpty
		Get-ProgramRun | Should -HaveCount 1 -Because 'the service is installed and its configuration unchanged'
	}

	It 'removes a deselected hybrid connection and its role assignment' {
		Send-Answer '', '1', '', ''
		Invoke-Setup ( New-RunContext ) 6> $null

		Get-Granted | Should -Be @( 'app' )
		@( Get-Proxy | ForEach-Object Name ) | Should -Be @( 'sql', 'app' )
		Get-ProgramRun | Should -HaveCount 2
	}

	It 'switches a shared-key proxy to the certificate when asked' {
		# app and sql; keep app's port and name; yes to switching sql; keep its port and name
		Send-Answer '', '1,3', '', '', 'y', '', ''
		Invoke-Setup ( New-RunContext ) 6> $null

		Get-Granted | Should -Be @( 'app', 'sql' )
		$proxies = Get-Proxy
		$proxies[0].Name | Should -Be 'sql'
		$proxies[0].ListenPort | Should -Be 24331
		$proxies[0].HybridConnectionString | Should -Not -Match 'SharedAccessKey'
		$proxies[0].EntraId.Method | Should -Be 'Certificate'
	}

	It 'renews the certificate, leaving the app with only the new key' {
		$old = ( Get-Pem )[0].FullName
		Send-Answer '', '', '', '', '', ''
		Invoke-Setup ( New-RunContext -RenewCertificate ) 6> $null

		$pem = Get-Pem
		$pem | Should -HaveCount 1
		$pem[0].FullName | Should -Not -Be $old
		@( Get-Proxy | ForEach-Object { $_.EntraId.CertificatePath } | Select-Object -Unique ) | Should -Be @( $pem[0].FullName )
		$keys = $global:SimulatedAzure.Apps[0].Keys
		$keys | Should -HaveCount 1
		$new = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile( $pem[0].FullName )
		[Convert]::ToHexString( $keys[0].CustomKeyIdentifier ) | Should -Be $new.Thumbprint
		# The new key goes on before the service restarts; the old comes off after
		$global:SimulatedAzure.Log | Should -Be @( 'add key', 'remove key' )
		( Get-ProgramRun )[-1] | Should -Be "install --config $configDir"
	}

	It 'removes everything it made with -Remove, role assignments before the app' {
		Send-Answer 'y'
		Invoke-Removal ( New-RunContext ) 6> $null

		$global:SimulatedAzure.Log | Should -Be @( 'revoke app', 'revoke sql', 'delete app' )
		$global:SimulatedAzure.Assignments | Should -BeNullOrEmpty
		$global:SimulatedAzure.Apps | Should -BeNullOrEmpty
		Get-Proxy | Should -BeNullOrEmpty
		Get-Pem | Should -BeNullOrEmpty
		( Get-ProgramRun )[-1] | Should -Be 'uninstall'
	}
}
