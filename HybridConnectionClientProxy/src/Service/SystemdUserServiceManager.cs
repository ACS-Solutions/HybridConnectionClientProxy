using System.Text;

namespace HybridConnectionClientProxy.Service;

/// <summary>
/// Installs the proxy as a systemd user unit (#29): <c>~/.config/systemd/user/&lt;name&gt;.service</c>, run as the
/// user who installs it, with no elevation.
/// </summary>
internal sealed class SystemdUserServiceManager : IServiceManager
{
	/// <summary>
	/// Restart policy, in the unit and documented in the README: wait 15 s and restart after a fault; five quick
	/// failures in ten minutes leave the unit failed (for monitoring to see) rather than restarting forever; a
	/// configuration error (exit code 2) isn't retried, since only a change to the configuration can fix it.
	/// </summary>
	public const int RestartSeconds = 15;
	public const int StartLimitIntervalSeconds = 600;
	public const int StartLimitBurst = 5;
	public const int TimeoutStopSeconds = 30;

	public int Install( ServiceRequest request )
	{
		RequireUserManager();
		var plan = ServicePlan.Create( request );
		WarnOfOpenKeyFiles( plan.Certificates );
		CertificateInstallChecks.WarnOfExpiry( plan.Certificates );

		var unitPath = UnitPath( request.Name );
		var content = RenderUnit( request.Name, plan );
		var changed = !File.Exists( unitPath ) || File.ReadAllText( unitPath ) != content;
		if( changed )
		{
			Directory.CreateDirectory( Path.GetDirectoryName( unitPath )! );
			var temporary = unitPath + ".tmp";
			File.WriteAllText( temporary, content );
			File.Move( temporary, unitPath, overwrite: true );
		}

		Systemctl( "daemon-reload" );
		Systemctl( "enable", Unit( request.Name ) );
		Console.WriteLine( changed ? $"Wrote {unitPath}" : $"{unitPath} is up to date" );

		// restart starts it if it isn't running, and picks up a new binary or unit if it is. With Type=notify it
		// returns once the proxy has bound its ports, or fails if it couldn't start.
		var restart = ProcessRunner.Run( "systemctl", "--user", "restart", Unit( request.Name ) );
		if( restart.ExitCode != 0 )
			throw new ServiceCommandException(
				ExitCodes.UnexpectedError,
				$"Installed {Unit( request.Name )}, but it didn't start: {restart.Error}\n" +
				$"See: journalctl --user -u {request.Name} -n 50"
			);

		Console.WriteLine( $"Started {Unit( request.Name )} (configuration in {plan.ConfigDirectory})." );
		WarnIfNoLinger();
		return ExitCodes.Success;
	}

	public int Uninstall( ServiceRequest request )
	{
		RequireUserManager();
		var unitPath = UnitPath( request.Name );
		if( !File.Exists( unitPath ) )
		{
			Console.WriteLine( $"{Unit( request.Name )} is not installed ({unitPath} doesn't exist)." );
			return ExitCodes.Success;
		}

		// Not installed by us, or already stopped: carry on regardless
		ProcessRunner.Run( "systemctl", "--user", "disable", "--now", Unit( request.Name ) );
		File.Delete( unitPath );
		Systemctl( "daemon-reload" );
		ProcessRunner.Run( "systemctl", "--user", "reset-failed", Unit( request.Name ) );

		Console.WriteLine( $"Stopped and removed {Unit( request.Name )} ({unitPath})." );
		return ExitCodes.Success;
	}

	public int Status( ServiceRequest request )
	{
		var unitPath = UnitPath( request.Name );
		if( !File.Exists( unitPath ) )
		{
			Console.WriteLine( $"{Unit( request.Name )}: not installed ({unitPath} doesn't exist)." );
			return ExitCodes.Success;
		}

		Console.WriteLine( $"{Unit( request.Name )}: installed at {unitPath}" );
		var show = ProcessRunner.Run(
			"systemctl", "--user", "show", Unit( request.Name ),
			"--property=LoadState,ActiveState,SubState,MainPID,NRestarts,ExecMainStartTimestamp,UnitFileState"
		);
		if( show.ExitCode != 0 )
			throw new ServiceCommandException( ExitCodes.UnexpectedError, $"systemctl --user show failed: {show.Error}" );

		foreach( var line in show.Output.Split( '\n', StringSplitOptions.RemoveEmptyEntries ) )
			Console.WriteLine( $"  {line.Replace( "=", ": " )}" );

		var configLine = File.ReadLines( unitPath ).FirstOrDefault( line => line.StartsWith( "Environment=", StringComparison.Ordinal ) );
		if( configLine is not null )
			Console.WriteLine( $"  {configLine}" );

		WarnIfNoLinger();
		return ExitCodes.Success;
	}

	/// <summary>
	/// The unit file. Connection strings never go in it: the proxy reads them from its configuration directory.
	/// </summary>
	internal static string RenderUnit( string name, ServicePlan plan )
	{
		var execStart = string.Join( ' ', new[] { plan.FileName }.Concat( plan.PrefixArguments ).Select( QuoteExecArgument ) );
		var workingDirectory = EscapeSpecifiers( Path.GetDirectoryName( plan.ProgramPath ) ?? "/" );
		var environment = QuoteString( $"{ConfigurationLocator.ConfigDirectoryVariable}={plan.ConfigDirectory}" );

		return $"""
			# Written by {AppInfo.Name} {AppInfo.Version} ("{AppInfo.Name} install"). Remove it with "{AppInfo.Name} uninstall --name {name}".
			[Unit]
			Description=Azure Relay Hybrid Connection client proxy ({name})
			Documentation=https://github.com/ACS-Solutions/HybridConnectionClientProxy
			# Five quick failures in ten minutes leave it failed, for monitoring to see, instead of restarting forever
			StartLimitIntervalSec={StartLimitIntervalSeconds}
			StartLimitBurst={StartLimitBurst}

			[Service]
			# The proxy tells systemd when its ports are bound
			Type=notify
			ExecStart={execStart}
			WorkingDirectory={workingDirectory}
			Environment={environment}
			Restart=on-failure
			RestartSec={RestartSeconds}
			# Exit code 2 is a configuration error: restarting won't help until the configuration changes
			RestartPreventExitStatus={ExitCodes.ConfigurationError}
			# The proxy closes its connections within {ProxyHost.ShutdownTimeout.TotalSeconds:0} s of SIGTERM
			TimeoutStopSec={TimeoutStopSeconds}

			[Install]
			WantedBy=default.target

			""".Replace( "\r\n", "\n" );
	}

	/// <summary>
	/// <c>$XDG_CONFIG_HOME/systemd/user</c>, or <c>~/.config/systemd/user</c>.
	/// </summary>
	internal static string UnitPath( string name, string? xdgConfigHome = null, string? home = null )
	{
		xdgConfigHome ??= Environment.GetEnvironmentVariable( "XDG_CONFIG_HOME" );
		home ??= Environment.GetFolderPath( Environment.SpecialFolder.UserProfile );
		var configHome = string.IsNullOrEmpty( xdgConfigHome ) ? Path.Combine( home, ".config" ) : xdgConfigHome;
		return Path.Combine( configHome, "systemd", "user", Unit( name ) );
	}

	internal static string Unit( string name )
		=> $"{name}.service";

	/// <summary>
	/// An <c>ExecStart=</c> word: quoted when it needs to be, with systemd's specifier (<c>%</c>) and variable
	/// (<c>$</c>) expansion escaped.
	/// </summary>
	internal static string QuoteExecArgument( string argument )
	{
		var escaped = EscapeSpecifiers( argument ).Replace( "$", "$$" );
		return escaped.Length > 0 && !escaped.Any( c => char.IsWhiteSpace( c ) || c is '"' or '\'' or '\\' or ';' )
			? escaped
			: QuoteString( argument ).Replace( "$", "$$" );
	}

	/// <summary>
	/// A double-quoted systemd string, with backslashes, quotes and specifiers escaped.
	/// </summary>
	internal static string QuoteString( string value )
	{
		var builder = new StringBuilder( "\"" );
		foreach( var c in EscapeSpecifiers( value ) )
		{
			if( c is '\\' or '"' )
				builder.Append( '\\' );
			builder.Append( c );
		}
		return builder.Append( '"' ).ToString();
	}

	internal static string EscapeSpecifiers( string value )
		=> value.Replace( "%", "%%" );

	/// <summary>
	/// A certificate file holds its private key: only its owner should be able to read it.
	/// </summary>
	internal static void WarnOfOpenKeyFiles( IEnumerable<SigningCertificate> certificates )
	{
		const UnixFileMode Others = UnixFileMode.GroupRead | UnixFileMode.GroupWrite | UnixFileMode.GroupExecute
			| UnixFileMode.OtherRead | UnixFileMode.OtherWrite | UnixFileMode.OtherExecute;

		if( OperatingSystem.IsWindows() )
			return;

		foreach( var path in certificates.Select( certificate => certificate.FilePath ).OfType<string>().Distinct() )
		{
			var mode = File.GetUnixFileMode( path );
			if( ( mode & Others ) != 0 )
				Console.WriteLine(
					$"Warning: {path} holds a private key, and users other than its owner can use it. To restrict it: chmod 600 '{path}'"
				);
		}
	}

	private static void RequireUserManager()
	{
		ProcessRunner.Result result;
		try
		{
			result = ProcessRunner.Run( "systemctl", "--user", "show-environment" );
		}
		catch( System.ComponentModel.Win32Exception )
		{
			throw new ServiceCommandException( ExitCodes.UnexpectedError, "systemctl isn't available: this needs a Linux system run by systemd." );
		}

		if( result.ExitCode != 0 )
			throw new ServiceCommandException(
				ExitCodes.UnexpectedError,
				$"There's no systemd user manager to talk to ({result.Error}). Run this in a login session of the user the " +
				"service is for (not via sudo or su), or turn on lingering for that user first."
			);
	}

	private static void Systemctl( params string[] arguments )
	{
		var result = ProcessRunner.Run( "systemctl", [ "--user", .. arguments ] );
		if( result.ExitCode != 0 )
			throw new ServiceCommandException(
				ExitCodes.UnexpectedError,
				$"systemctl --user {string.Join( ' ', arguments )} failed: {result.Error}"
			);
	}

	/// <summary>
	/// Without lingering, systemd stops a user's units when they log out. Turning it on is the user's decision.
	/// </summary>
	private static void WarnIfNoLinger()
	{
		var user = Environment.UserName;
		var linger = ProcessRunner.Run( "loginctl", "show-user", user, "--property=Linger", "--value" );
		if( linger.ExitCode == 0 && linger.Output == "yes" )
			return;

		Console.WriteLine(
			$"Note: lingering is off for {user}, so the service stops when {user} logs out and starts at the next login. " +
			$"To keep it running: loginctl enable-linger {user}"
		);
	}
}
