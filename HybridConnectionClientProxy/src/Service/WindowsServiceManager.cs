using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;

using static HybridConnectionClientProxy.Service.WindowsNative;

namespace HybridConnectionClientProxy.Service;

/// <summary>
/// Installs the proxy as a Windows service (#29): own process, automatic (delayed) start, restart on failure, under
/// its own virtual account unless told otherwise. Installing and removing need an administrator; run unelevated
/// from a console, it asks for elevation through UAC.
/// </summary>
[SupportedOSPlatform( "windows" )]
internal sealed class WindowsServiceManager( string[] originalArguments ) : IServiceManager
{
	/// <summary>
	/// Failure actions, documented in the README: restart after 15 s, 15 s, then every 60 s; the count resets after a day.
	/// </summary>
	public static readonly IReadOnlyList<TimeSpan> RestartDelays = [ TimeSpan.FromSeconds( 15 ), TimeSpan.FromSeconds( 15 ), TimeSpan.FromSeconds( 60 ) ];
	public static readonly TimeSpan FailureResetPeriod = TimeSpan.FromDays( 1 );

	private static readonly TimeSpan StateTimeout = TimeSpan.FromSeconds( 30 );

	public int Install( ServiceRequest request )
	{
		if( !IsAdministrator() )
			return RunElevated( request );

		var plan = ServicePlan.Create( request );
		RefuseUnsuitableLocation( plan.ProgramPath );
		RefuseCurrentUserCertificates( plan.Certificates );
		var account = ServiceAccount.Parse( request.Account, request.Name );
		var password = account.NeedsPassword ? ReadPassword( account.StartName ) : null;

		var binaryPath = WindowsCommandLine.Join(
			[ plan.FileName, .. plan.PrefixArguments, ConfigurationLocator.ConfigDirectorySwitch, plan.ConfigDirectory ]
		);
		var displayName = request.Name == ServiceCommand.DefaultWindowsName
			? "Hybrid Connection Client Proxy"
			: $"Hybrid Connection Client Proxy ({request.Name})";

		using var manager = OpenServiceManager( ScManagerConnect | ScManagerCreateService );
		var existing = OpenService( manager, request.Name, ServiceAllAccess );
		using var service = existing ?? CreateService( manager, request.Name, displayName, binaryPath, account.StartName, password );
		if( existing is not null )
		{
			// An upgrade or a change: stop it, then rewrite its whole configuration
			StopAndWait( service );
			ChangeConfig( service, displayName, binaryPath, account.StartName, password );
		}

		SetDescription( service, $"Forwards local TCP ports through Azure Relay Hybrid Connections. Configuration: {plan.ConfigDirectory}" );
		SetDelayedAutoStart( service, true );
		SetRestartFailureActions( service, RestartDelays, FailureResetPeriod );
		SetFailureActionsOnNonCrashFailures( service, true );
		SetUnrestrictedServiceSid( service );

		var sid = (SecurityIdentifier) new NTAccount( account.StartName ).Translate( typeof( SecurityIdentifier ) );
		if( account.NeedsLogonRight )
		{
			var sidBytes = new byte[sid.BinaryLength];
			sid.GetBinaryForm( sidBytes, 0 );
			AddAccountRight( sidBytes, "SeServiceLogonRight" );
		}

		Console.WriteLine( $"{( existing is null ? "Created" : "Updated" )} service {request.Name}, running as {account.StartName}." );
		Console.WriteLine( $"  Program: {plan.ProgramPath}" );
		Console.WriteLine( $"  Configuration: {plan.ConfigDirectory}" );

		RegisterEventSource();
		GrantConfigurationAccess( plan.ConfigDirectory, sid, account.StartName );
		GrantCertificateAccess( plan.Certificates, sid, account.StartName );
		CertificateInstallChecks.WarnOfExpiry( plan.Certificates );

		try
		{
			Start( service );
		}
		catch( Win32Exception ex ) when( ex.NativeErrorCode == ErrorServiceRequestTimeout )
		{
			// The process ended, or hung, before it could report to the service-control manager
			throw new ServiceCommandException(
				ExitCodes.UnexpectedError,
				$"Service {request.Name} is installed but didn't start: it stopped before it could report to Windows. " +
				$"See the Application event log (source {Logging.EventLogSource}), or run the service's command in an " +
				$"elevated console to see why: {binaryPath}"
			);
		}
		var status = WaitForState( service, ServiceRunning );
		if( status.CurrentState == ServiceRunning )
		{
			// It reports running before it binds its ports: give a quick failure time to show
			Thread.Sleep( TimeSpan.FromSeconds( 3 ) );
			status = QueryStatus( service );
		}

		if( status.CurrentState != ServiceRunning )
			throw new ServiceCommandException(
				ExitCodes.UnexpectedError,
				$"Service {request.Name} is installed but didn't stay running: {DescribeExit( status )}. " +
				$"See the Application event log (source {Logging.EventLogSource})."
			);

		Console.WriteLine( $"Started service {request.Name} (process {status.ProcessId})." );
		return ExitCodes.Success;
	}

	public int Uninstall( ServiceRequest request )
	{
		if( !IsAdministrator() )
			return RunElevated( request );

		using var manager = OpenServiceManager( ScManagerConnect );
		using var service = OpenService( manager, request.Name, ServiceAllAccess );
		if( service is null )
		{
			Console.WriteLine( $"Service {request.Name} is not installed." );
			return ExitCodes.Success;
		}

		StopAndWait( service );
		DeleteService( service );

		if( !OtherServicesUseEventSource( manager, request.Name ) && EventLog.SourceExists( Logging.EventLogSource ) )
			EventLog.DeleteEventSource( Logging.EventLogSource );

		Console.WriteLine( $"Stopped and removed service {request.Name}." );
		return ExitCodes.Success;
	}

	public int Status( ServiceRequest request )
	{
		using var manager = OpenServiceManager( ScManagerConnect );
		using var service = OpenService( manager, request.Name, ServiceQueryConfig | ServiceQueryStatus );
		if( service is null )
		{
			Console.WriteLine( $"Service {request.Name}: not installed." );
			return ExitCodes.Success;
		}

		var config = QueryConfig( service );
		var status = QueryStatus( service );
		Console.WriteLine( $"Service {request.Name} ({config.DisplayName}): {DescribeState( status.CurrentState )}" +
			( status.CurrentState == ServiceRunning ? $", process {status.ProcessId}" : "" ) );
		if( status.CurrentState == ServiceStopped && status.Win32ExitCode != 0 )
			Console.WriteLine( $"  Last stop: {DescribeExit( status )}" );
		Console.WriteLine( $"  Runs as: {config.StartName}" );
		Console.WriteLine( $"  Start: {( config.StartType == ServiceAutoStart ? "automatic" : config.StartType.ToString() )}" );
		Console.WriteLine( $"  Command: {config.BinaryPath}" );
		return ExitCodes.Success;
	}

	private static bool IsAdministrator()
	{
		using var identity = WindowsIdentity.GetCurrent();
		return new WindowsPrincipal( identity ).IsInRole( WindowsBuiltInRole.Administrator );
	}

	/// <summary>
	/// Runs the same command again with elevation, through the UAC prompt, and returns its exit code. Without a
	/// person to answer the prompt, or in the elevated copy itself, it fails instead.
	/// </summary>
	private int RunElevated( ServiceRequest request )
	{
		var verb = ServiceCommand.Describe( request.Verb );
		if( request.Elevated || Console.IsInputRedirected || !Environment.UserInteractive )
			throw new ServiceCommandException(
				ExitCodes.ElevationRequired,
				$"{verb} needs an administrator. Run it from an elevated console (Run as administrator), or from an " +
				"ordinary console to get a UAC prompt."
			);

		var (fileName, prefixArguments, _) = ServicePlan.CurrentProgram();
		var start = new ProcessStartInfo( fileName )
		{
			UseShellExecute = true,
			Verb = "runas",
			Arguments = WindowsCommandLine.Join( [ .. prefixArguments, .. originalArguments, ServiceCommand.ElevatedSwitch ] ),
			WorkingDirectory = Environment.CurrentDirectory,
		};

		Console.WriteLine( $"{verb} needs an administrator: asking Windows for permission. The rest runs in a new window." );
		try
		{
			using var process = Process.Start( start )
				?? throw new ServiceCommandException( ExitCodes.UnexpectedError, "Couldn't start the elevated copy." );
			process.WaitForExit();
			Console.WriteLine( process.ExitCode == ExitCodes.Success
				? $"{verb} finished."
				: $"{verb} failed with exit code {process.ExitCode}; its window said why." );
			return process.ExitCode;
		}
		catch( Win32Exception ex ) when( ex.NativeErrorCode == ErrorCancelled )
		{
			throw new ServiceCommandException( ExitCodes.ElevationRequired, $"{verb} was cancelled at the UAC prompt." );
		}
	}

	/// <summary>
	/// A service shouldn't run from a user's own folders: they can change it, and it may be cleaned away.
	/// </summary>
	internal static void RefuseUnsuitableLocation( string programPath )
	{
		var folders = new[]
		{
			Environment.GetFolderPath( Environment.SpecialFolder.UserProfile ),
			Path.GetTempPath(),
		};

		var full = Path.GetFullPath( programPath );
		var unsuitable = folders.FirstOrDefault( folder =>
			!string.IsNullOrEmpty( folder ) &&
			full.StartsWith( Path.TrimEndingDirectorySeparator( Path.GetFullPath( folder ) ) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase ) );

		if( unsuitable is not null )
			throw new ConfigurationException(
				$"{full} is under {unsuitable}, which a service shouldn't run from. Copy the program to a folder of its own, " +
				@"such as C:\Program Files\HybridConnectionClientProxy, and run install from there."
			);
	}

	/// <summary>
	/// The password for a named user account: typed without echo, or one line from standard input when it's
	/// redirected. Never from the command line, where other users and logs could see it.
	/// </summary>
	private static string ReadPassword( string account )
	{
		if( Console.IsInputRedirected )
			return Console.In.ReadLine() ?? throw new ConfigurationException( $"No password for {account} on standard input." );

		Console.Write( $"Password for {account}: " );
		var password = new StringBuilder();
		while( true )
		{
			var key = Console.ReadKey( intercept: true );
			if( key.Key == ConsoleKey.Enter )
				break;
			if( key.Key == ConsoleKey.Backspace )
			{
				if( password.Length > 0 )
					password.Length--;
				continue;
			}
			if( !char.IsControl( key.KeyChar ) )
				password.Append( key.KeyChar );
		}
		Console.WriteLine();
		return password.ToString();
	}

	private static void RegisterEventSource()
	{
		if( !EventLog.SourceExists( Logging.EventLogSource ) )
			EventLog.CreateEventSource( Logging.EventLogSource, "Application" );
	}

	/// <summary>
	/// The event source is shared: keep it while another service still runs this program.
	/// </summary>
	private static bool OtherServicesUseEventSource( ServiceHandle manager, string removed )
	{
		var programName = Path.GetFileName( ServicePlan.CurrentProgram().ProgramPath );
		return System.ServiceProcess.ServiceController.GetServices()
			.Where( other => !string.Equals( other.ServiceName, removed, StringComparison.OrdinalIgnoreCase ) )
			.Any( other =>
			{
				using var handle = OpenService( manager, other.ServiceName, ServiceQueryConfig );
				return handle is not null && QueryConfig( handle ).BinaryPath.Contains( programName, StringComparison.OrdinalIgnoreCase );
			} );
	}

	/// <summary>
	/// Lets the service account read the configuration directory. If its settings file holds a shared access key that
	/// other non-administrators can read too, warns, and offers to restrict the file.
	/// </summary>
	private static void GrantConfigurationAccess( string configDirectory, SecurityIdentifier sid, string accountName )
	{
		var directory = new DirectoryInfo( configDirectory );
		var directoryAcl = directory.GetAccessControl();
		directoryAcl.AddAccessRule( new FileSystemAccessRule(
			sid, FileSystemRights.ReadAndExecute, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
			PropagationFlags.None, AccessControlType.Allow ) );
		directory.SetAccessControl( directoryAcl );
		Console.WriteLine( $"  {accountName} can read {configDirectory}." );

		var settingsFile = new FileInfo( Path.Combine( configDirectory, ConfigurationLocator.OverlayFileName ) );
		if( !settingsFile.Exists || !HoldsSharedAccessKey( settingsFile.FullName ) )
			return;

		var readers = BroadReaders( settingsFile );
		if( readers.Count == 0 )
			return;

		Console.WriteLine(
			$"Warning: {settingsFile.FullName} holds a shared access key, and {string.Join( ", ", readers )} can read it."
		);
		if( Console.IsInputRedirected )
		{
			Console.WriteLine( "  Restrict it to administrators, SYSTEM and the service account, or sign in with Entra ID instead of a key." );
			return;
		}

		Console.Write( "  Restrict it to administrators, SYSTEM and the service account? [y/N] " );
		var answer = Console.ReadLine();
		if( !string.Equals( answer?.Trim(), "y", StringComparison.OrdinalIgnoreCase ) )
			return;

		var restricted = new FileSecurity();
		restricted.SetAccessRuleProtection( isProtected: true, preserveInheritance: false );
		restricted.AddAccessRule( new FileSystemAccessRule( new SecurityIdentifier( WellKnownSidType.BuiltinAdministratorsSid, null ), FileSystemRights.FullControl, AccessControlType.Allow ) );
		restricted.AddAccessRule( new FileSystemAccessRule( new SecurityIdentifier( WellKnownSidType.LocalSystemSid, null ), FileSystemRights.FullControl, AccessControlType.Allow ) );
		restricted.AddAccessRule( new FileSystemAccessRule( sid, FileSystemRights.Read, AccessControlType.Allow ) );
		settingsFile.SetAccessControl( restricted );
		Console.WriteLine( "  Restricted." );
	}

	/// <summary>
	/// A service account has a CurrentUser store of its own, so it would never find a certificate in the installer's.
	/// </summary>
	internal static void RefuseCurrentUserCertificates( IEnumerable<SigningCertificate> certificates )
	{
		var mine = certificates.FirstOrDefault( certificate => certificate.StoreLocation == StoreLocation.CurrentUser );
		if( mine is not null )
			throw new ConfigurationException(
				$@"{mine.Scope}: certificate {mine.Certificate.Thumbprint} is in CurrentUser\My, which the service's account can't see. " +
				@"Import it, with its private key, into LocalMachine\My (certlm.msc, or Import-PfxCertificate -CertStoreLocation Cert:\LocalMachine\My), " +
				"and run install again."
			);
	}

	/// <summary>
	/// Lets the service account read each certificate's private key: the key file of one in LocalMachine\My, or the
	/// PEM or PFX file. Warns if a key can be exported, or a file read by ordinary users.
	/// </summary>
	private static void GrantCertificateAccess( IEnumerable<SigningCertificate> certificates, SecurityIdentifier sid, string accountName )
	{
		foreach( var certificate in certificates )
		{
			var described = $"certificate {certificate.Certificate.Thumbprint} ({certificate.Source})";
			if( certificate.FilePath is { } path )
			{
				var file = new FileInfo( path );
				GrantRead( file, sid );
				Console.WriteLine( $"  {accountName} can read {path}." );
				var readers = BroadReaders( file );
				if( readers.Count > 0 )
					Console.WriteLine(
						$"Warning: {path} holds a private key, and {string.Join( ", ", readers )} can read it. " +
						@"Restrict it to administrators, SYSTEM and the service account, or use a certificate in LocalMachine\My instead."
					);
				continue;
			}

			var key = PrivateKeyFile( certificate.Certificate );
			if( key.File is null )
				Console.WriteLine(
					$"Warning: couldn't find the private key file of {described}, so {accountName} may not be able to read it. " +
					$"In certlm.msc, right-click the certificate, All Tasks, Manage Private Keys, and give {accountName} Read."
				);
			else
			{
				GrantRead( key.File, sid );
				Console.WriteLine( $"  {accountName} can read the private key of {described}." );
			}

			if( key.Exportable )
				Console.WriteLine(
					$"Warning: the private key of {described} can be exported, so an administrator could copy it off this machine. " +
					"A certificate made with a non-exportable key (New-SelfSignedCertificate -KeyExportPolicy NonExportable) can't be."
				);
		}
	}

	private static void GrantRead( FileInfo file, SecurityIdentifier sid )
	{
		var acl = file.GetAccessControl();
		acl.AddAccessRule( new FileSystemAccessRule( sid, FileSystemRights.Read, AccessControlType.Allow ) );
		file.SetAccessControl( acl );
	}

	/// <summary>
	/// The file holding a LocalMachine certificate's private key (CNG or the older CryptoAPI), and whether the key
	/// can be exported. A key in hardware (a TPM or smart card) has no file.
	/// </summary>
	private static (FileInfo? File, bool Exportable) PrivateKeyFile( X509Certificate2 certificate )
	{
		using var key = certificate.GetRSAPrivateKey();
		string? name = null;
		var exportable = false;
		switch( key )
		{
			case RSACng cng:
				name = cng.Key.UniqueName;
				try { exportable = ( cng.Key.ExportPolicy & ( CngExportPolicies.AllowExport | CngExportPolicies.AllowPlaintextExport ) ) != 0; }
				catch( CryptographicException ) { }
				break;
			case RSACryptoServiceProvider csp:
				name = csp.CspKeyContainerInfo.UniqueKeyContainerName;
				exportable = csp.CspKeyContainerInfo.Exportable;
				break;
		}

		if( string.IsNullOrEmpty( name ) )
			return (null, exportable);

		var crypto = Path.Combine( Environment.GetFolderPath( Environment.SpecialFolder.CommonApplicationData ), "Microsoft", "Crypto" );
		var file = new[] { Path.Combine( crypto, "Keys", name ), Path.Combine( crypto, "RSA", "MachineKeys", name ) }
			.Select( candidate => new FileInfo( candidate ) )
			.FirstOrDefault( candidate => candidate.Exists );
		return (file, exportable);
	}

	private static bool HoldsSharedAccessKey( string path )
	{
		var text = File.ReadAllText( path );
		return text.Contains( "SharedAccessKey=", StringComparison.OrdinalIgnoreCase )
			|| text.Contains( "SharedAccessSignature=", StringComparison.OrdinalIgnoreCase );
	}

	/// <summary>
	/// Groups of ordinary users that may read <paramref name="file"/>.
	/// </summary>
	private static List<string> BroadReaders( FileInfo file )
	{
		var broad = new Dictionary<SecurityIdentifier, string>
		{
			[ new SecurityIdentifier( WellKnownSidType.WorldSid, null ) ] = "Everyone",
			[ new SecurityIdentifier( WellKnownSidType.AuthenticatedUserSid, null ) ] = "Authenticated Users",
			[ new SecurityIdentifier( WellKnownSidType.BuiltinUsersSid, null ) ] = "Users",
			[ new SecurityIdentifier( WellKnownSidType.InteractiveSid, null ) ] = "INTERACTIVE",
		};

		return file.GetAccessControl()
			.GetAccessRules( includeExplicit: true, includeInherited: true, typeof( SecurityIdentifier ) )
			.Cast<FileSystemAccessRule>()
			.Where( rule => rule.AccessControlType == AccessControlType.Allow && ( rule.FileSystemRights & FileSystemRights.ReadData ) != 0 )
			.Select( rule => rule.IdentityReference as SecurityIdentifier )
			.Where( sid => sid is not null && broad.ContainsKey( sid ) )
			.Select( sid => broad[sid!] )
			.Distinct()
			.ToList();
	}

	private static void StopAndWait( ServiceHandle service )
	{
		var status = QueryStatus( service );
		if( status.CurrentState == ServiceStopped )
			return;

		if( status.CurrentState != ServiceStopPending )
			RequestStop( service );

		if( WaitForState( service, ServiceStopped ).CurrentState != ServiceStopped )
			throw new ServiceCommandException( ExitCodes.UnexpectedError, $"The service didn't stop within {StateTimeout.TotalSeconds:0} s." );
	}

	/// <summary>
	/// Waits for <paramref name="target"/>, or for the service to stop when starting.
	/// </summary>
	private static ServiceStatusProcess WaitForState( ServiceHandle service, uint target )
	{
		var deadline = Stopwatch.StartNew();
		while( true )
		{
			var status = QueryStatus( service );
			if( status.CurrentState == target || ( target == ServiceRunning && status.CurrentState == ServiceStopped ) || deadline.Elapsed > StateTimeout )
				return status;
			Thread.Sleep( 250 );
		}
	}

	private static string DescribeState( uint state )
		=> state switch
		{
			ServiceStopped => "stopped",
			ServiceStartPending => "starting",
			ServiceStopPending => "stopping",
			ServiceRunning => "running",
			_ => $"state {state}",
		};

	private static string DescribeExit( ServiceStatusProcess status )
	{
		var code = status.Win32ExitCode == ErrorServiceSpecificError ? status.ServiceSpecificExitCode : status.Win32ExitCode;
		var meaning = code switch
		{
			ExitCodes.ConfigurationError => " (a configuration error)",
			ExitCodes.ListenError => " (a listen port couldn't be bound)",
			1069 => " (the account couldn't log on: check its password and rights)",
			_ => "",
		};
		return $"{DescribeState( status.CurrentState )}, exit code {code}{meaning}";
	}
}
