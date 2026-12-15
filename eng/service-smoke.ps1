# Smoke test of "install" as a Windows service (#29), for a throwaway machine such as a CI runner: run elevated,
# it installs, kills and uninstalls a service.
#
# The proxy is pointed at a relay that doesn't exist: it listens without contacting the relay until a client
# connects, which is enough to test installing, restarting and removing.
$ErrorActionPreference = 'Stop'

$name = 'HccpSmoke'
$port = 47123
$certPort = 47124
$root = Split-Path -Parent $PSScriptRoot
# Not under the user profile or %TEMP%: install refuses those
$work = 'C:\hccp-smoke'
$exe = Join-Path $work 'bin\HybridConnectionClientProxy.exe'

function Step( $text ) { Write-Host ''; Write-Host "== $text" }
function Fail( $text ) {
	Write-Host "FAILED: $text"
	sc.exe query $name
	Get-EventLog -LogName Application -Source HybridConnectionClientProxy -Newest 20 -ErrorAction SilentlyContinue | Format-List TimeGenerated, EntryType, Message
	exit 1
}
# The test certificate and its private key. Remove-Item -DeleteKey can't bind to piped certificates in PowerShell 7.
function RemoveSmokeCertificates {
	$store = [Security.Cryptography.X509Certificates.X509Store]::new( 'My', 'LocalMachine' )
	$store.Open( 'ReadWrite' )
	foreach( $c in @( $store.Certificates | Where-Object Subject -eq 'CN=hccp-smoke' ) ) {
		$key = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey( $c )
		if( $key -is [Security.Cryptography.RSACng] ) { $key.Key.Delete() }
		$store.Remove( $c )
	}
	$store.Close()
}
function ServicePid { (Get-CimInstance Win32_Service -Filter "Name='$name'").ProcessId }
function Listening( $on = $port ) { try { $c = [Net.Sockets.TcpClient]::new( '127.0.0.1', $on ); $c.Dispose(); $true } catch { $false } }

if( Test-Path $work ) { Remove-Item $work -Recurse -Force }
RemoveSmokeCertificates

Step 'Publish (self-contained single file, as released)'
dotnet publish (Join-Path $root 'HybridConnectionClientProxy\HybridConnectionClientProxy.csproj') --configuration Release `
	--runtime win-x64 -p:SelfContained=true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true `
	--output (Join-Path $work 'bin') --verbosity quiet
if( $LASTEXITCODE -ne 0 ) { Fail 'publish' }

$config = Join-Path $work 'config'
New-Item -ItemType Directory $config | Out-Null
$settings = Join-Path $config "appsettings.$([Environment]::MachineName).json"

# Entra ID sign-in with a certificate (#32), on a second proxy with settings of its own. The key can't be exported,
# and only install's grant lets the service account read it: the service loads it at start, or fails with exit 2.
# It expires within 30 days, so the service warns.
Step 'Certificate in LocalMachine\My, non-exportable, expiring in 20 days'
$cert = New-SelfSignedCertificate -Subject 'CN=hccp-smoke' -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy NonExportable `
	-KeyAlgorithm RSA -KeyLength 2048 -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddDays( 20 )
$thumbprint = $cert.Thumbprint
Write-Host "thumbprint $thumbprint"

@"
{ "AppSettings": { "Proxies": [
  { "Name": "smoke", "ListenPort": $port,
    "HybridConnectionString": "Endpoint=sb://example.invalid/;SharedAccessKeyName=my-rule;SharedAccessKey=ZHVtbXk=;EntityPath=e" },
  { "Name": "cert", "ListenPort": $certPort,
    "HybridConnectionString": "Endpoint=sb://example.invalid/;EntityPath=e2",
    "EntraId": { "Method": "Certificate", "TenantId": "00000000-0000-0000-0000-00000000000a",
      "ClientId": "00000000-0000-0000-0000-000000000001", "CertificateThumbprint": "$thumbprint" } } ] } }
"@ | Set-Content -Encoding utf8 $settings

Step 'install'
# Standard input redirected: no prompts (the key warning is printed, not asked)
$installed = '' | & $exe install --name $name --config $config | Out-String
Write-Host $installed
if( $LASTEXITCODE -ne 0 ) { Fail "install exited $LASTEXITCODE" }
if( $installed -notmatch 'can read the private key' ) { Fail "install didn't grant the service account the certificate's key" }
if( $installed -match 'can be exported' ) { Fail 'install called a non-exportable key exportable' }
if( $installed -notmatch 'expires on' ) { Fail "install didn't warn of the certificate's expiry" }
$service = Get-Service $name -ErrorAction SilentlyContinue
if( $service.Status -ne 'Running' ) { Fail "not running after install: $($service.Status)" }
$cim = Get-CimInstance Win32_Service -Filter "Name='$name'"
if( $cim.StartName -ne "NT SERVICE\$name" ) { Fail "runs as $($cim.StartName), not its virtual account" }
if( $cim.StartMode -ne 'Auto' -or -not $cim.DelayedAutoStart ) { Fail "start mode $($cim.StartMode), delayed $($cim.DelayedAutoStart)" }
if( -not ( Listening ) ) { Fail "not listening on $port" }
if( -not ( Listening $certPort ) ) { Fail "not listening on $certPort (the certificate proxy)" }
sc.exe qfailure $name
$flag = sc.exe qfailureflag $name | Out-String
if( $flag -notmatch 'TRUE' ) { Fail 'failure actions for stops with errors are off' }

Step 'status'
$status = & $exe status --name $name | Out-String
Write-Host $status
if( $status -notmatch 'running' ) { Fail "status doesn't say running" }

Step 'install again (idempotent)'
'' | & $exe install --name $name --config $config
if( $LASTEXITCODE -ne 0 ) { Fail "second install exited $LASTEXITCODE" }
if( @( Get-Service $name ).Count -ne 1 ) { Fail 'more than one service' }

Step 'kill the process: restarts after about 15 s'
$before = ServicePid
Stop-Process -Id $before -Force
Start-Sleep -Seconds 25
$service = Get-Service $name
if( $service.Status -ne 'Running' ) { Fail "not running again after a crash: $($service.Status)" }
$after = ServicePid
if( $after -eq $before -or $after -eq 0 ) { Fail "same or no process after a crash ($before, $after)" }
Write-Host "restarted: $before -> $after"

Step 'Event Log'
$events = @( Get-EventLog -LogName Application -Source HybridConnectionClientProxy -Newest 50 -ErrorAction SilentlyContinue )
$events | Select-Object -First 5 | Format-List TimeGenerated, EntryType, Message
if( -not ( $events | Where-Object Message -match 'listening on' ) ) { Fail 'no start events in the Application log' }
if( -not ( $events | Where-Object { $_.EntryType -eq 'Warning' -and $_.Message -match "certificate $thumbprint .* expires on" } ) ) {
	Fail 'no certificate expiry warning in the Application log'
}

# An invalid Serilog section fails before the configuration is read: it must still reach the Event Log
Step 'A failure before the configuration is read reaches the Event Log'
$good = Get-Content -Raw $settings
$brokenLogging = '{ "Serilog": { "WriteTo": [ {}, {}, { "Args": { "path": "C:\\hccp-smoke\\x-.log" } } ] }, ' + $good.TrimStart().Substring( 1 )
Set-Content -Encoding utf8 $settings $brokenLogging
# The Event Log records whole seconds: take the time before stopping, and pick the entry out by its text
$since = ( Get-Date ).AddSeconds( -1 )
Stop-Service $name
try { Start-Service $name -ErrorAction Stop; Fail 'started with an invalid Serilog section' } catch { Write-Host "start failed, as it should: $($_.Exception.Message)" }
Start-Sleep -Seconds 2
$early = @( Get-EventLog -LogName Application -Source HybridConnectionClientProxy -After $since -ErrorAction SilentlyContinue | Where-Object Message -match 'Invalid Serilog configuration' )
$early | Format-List TimeGenerated, EntryType, Message
if( $early.Count -eq 0 ) { Fail 'no Event Log entry for a failure before the configuration was read' }

Step 'install refuses a configuration that can''t start'
'' | & $exe install --name $name --config $config
if( $LASTEXITCODE -ne 2 ) { Fail "install with an invalid Serilog section exited $LASTEXITCODE, not 2" }
Set-Content -Encoding utf8 $settings '{ "AppSettings": { "Proxies": [] } }'
'' | & $exe install --name $name --config $config
if( $LASTEXITCODE -ne 2 ) { Fail "install with a broken configuration exited $LASTEXITCODE, not 2" }

Step 'uninstall'
& $exe uninstall --name $name
if( $LASTEXITCODE -ne 0 ) { Fail "uninstall exited $LASTEXITCODE" }
if( Get-Service $name -ErrorAction SilentlyContinue ) { Fail 'service still there' }
if( ( & $exe status --name $name | Out-String ) -notmatch 'not installed' ) { Fail "status doesn't say not installed" }
& $exe uninstall --name $name
if( $LASTEXITCODE -ne 0 ) { Fail "second uninstall exited $LASTEXITCODE" }

Remove-Item $work -Recurse -Force
RemoveSmokeCertificates
Write-Host ''
Write-Host 'Service smoke test passed.'
