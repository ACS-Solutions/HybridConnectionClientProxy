using System.Diagnostics;

namespace HybridConnectionClientProxy.Service;

/// <summary>
/// A service command failed for a reason other than its command line or configuration.
/// </summary>
internal sealed class ServiceCommandException( int exitCode, string message ) : Exception( message )
{
	public int ExitCode { get; } = exitCode;
}

/// <summary>
/// Installs, removes and reports on the proxy as a Windows service or a systemd user unit (#29).
/// </summary>
internal interface IServiceManager
{
	int Install( ServiceRequest request );
	int Uninstall( ServiceRequest request );
	int Status( ServiceRequest request );
}

internal static class ServiceCli
{
	public static int Run( string[] args )
	{
		ServiceRequest? request = null;
		try
		{
			request = ServiceCommand.Parse( args, OperatingSystem.IsWindows() );
			IServiceManager manager =
				OperatingSystem.IsWindows() ? new WindowsServiceManager( args ) :
				OperatingSystem.IsLinux() ? new SystemdUserServiceManager() :
				throw new ConfigurationException( "install, uninstall and status work on Windows and Linux only." );

			return request.Verb switch
			{
				ServiceVerb.Install => manager.Install( request ),
				ServiceVerb.Uninstall => manager.Uninstall( request ),
				_ => manager.Status( request ),
			};
		}
		catch( ConfigurationException ex )
		{
			Console.Error.WriteLine( ex.Message );
			return ExitCodes.ConfigurationError;
		}
		catch( ServiceCommandException ex )
		{
			Console.Error.WriteLine( ex.Message );
			return ex.ExitCode;
		}
		catch( Exception ex )
		{
			Console.Error.WriteLine( $"Unexpected error: {SecretRedactor.Describe( ex )}" );
			return ExitCodes.UnexpectedError;
		}
		finally
		{
			// The elevated copy runs in a console window of its own, which closes when it exits: keep it open to be read
			if( request?.Elevated == true && !Console.IsInputRedirected )
			{
				Console.WriteLine();
				Console.WriteLine( "Press a key to close this window." );
				try { Console.ReadKey( true ); } catch( InvalidOperationException ) { }
			}
		}
	}
}

/// <summary>
/// What <c>install</c> registers: the program to run, and the configuration directory to give it.
/// </summary>
/// <param name="FileName">The executable: the apphost, or the <c>dotnet</c> host when run as <c>dotnet x.dll</c>.</param>
/// <param name="PrefixArguments">Arguments before the program's own: the assembly path for the <c>dotnet</c> host.</param>
/// <param name="ProgramPath">The program's own file (the executable, or the assembly run by <c>dotnet</c>).</param>
/// <param name="ConfigDirectory">The configuration directory, as a full path.</param>
internal sealed record ServicePlan( string FileName, IReadOnlyList<string> PrefixArguments, string ProgramPath, string ConfigDirectory )
{
	/// <summary>
	/// The certificates the configuration signs in with (#32), for <c>install</c> to grant access to and check.
	/// </summary>
	public IReadOnlyList<SigningCertificate> Certificates { get; init; } = [];

	/// <summary>
	/// Works out what to register for <paramref name="request"/> and checks the configuration the service will read.
	/// </summary>
	/// <exception cref="ConfigurationException">The configuration directory or the configuration is unusable.</exception>
	public static ServicePlan Create( ServiceRequest request )
	{
		var (fileName, prefixArguments, programPath) = CurrentProgram();

		// The service won't see this shell's environment, so resolve the directory now and record it explicitly
		var overlay = ConfigurationLocator.Resolve(
			request.ConfigDirectory is null ? [] : [ ConfigurationLocator.ConfigDirectorySwitch, request.ConfigDirectory ]
		);
		var configDirectory = Path.TrimEndingDirectorySeparator( Path.GetFullPath( overlay.Directory ) );
		if( !Directory.Exists( configDirectory ) )
			throw new ConfigurationException(
				$"Configuration directory '{configDirectory}' does not exist. Create it and put {ConfigurationLocator.OverlayFileName} " +
				$"in it, or name another with {ConfigurationLocator.ConfigDirectorySwitch} <dir>."
			);

		var certificates = CheckConfiguration( overlay with { Directory = configDirectory } );
		return new ServicePlan( fileName, prefixArguments, programPath, configDirectory ) { Certificates = certificates };
	}

	/// <summary>
	/// Reads the configuration as the service will (settings files only) and checks it would start, without binding
	/// a port or contacting the relay. A service that can't start would only fail, and on Windows keep restarting.
	/// </summary>
	/// <returns>The certificates it signs in with.</returns>
	/// <exception cref="ConfigurationException">The configuration is invalid.</exception>
	internal static IReadOnlyList<SigningCertificate> CheckConfiguration( OverlayLocation overlay )
	{
		var configuration = AppConfiguration.Build( [], overlay, fileSourcesOnly: true );
		try
		{
			// The logging configuration too: the service reads it first, and can't start without it
			using( Logging.CreateLogger( configuration, forService: false ) ) { }

			var settings = AppConfiguration.BindAppSettings( configuration );
			var factory = new HybridConnectionProviderFactory( settings.EntraId );
			ProxyHost.Validate( settings, factory.Create );
			return factory.Certificates;
		}
		catch( ConfigurationException ex )
		{
			throw new ConfigurationException( $"The service couldn't start with the settings in {overlay.File}: {ex.Message}" );
		}
	}

	/// <summary>
	/// The program now running: an apphost (a release, or a framework-dependent build), or <c>dotnet x.dll</c>.
	/// </summary>
	internal static (string FileName, string[] PrefixArguments, string ProgramPath) CurrentProgram()
	{
		var processPath = Environment.ProcessPath
			?? throw new ServiceCommandException( ExitCodes.UnexpectedError, "Can't tell where this program's executable is." );

		var isDotnetHost = string.Equals( Path.GetFileNameWithoutExtension( processPath ), "dotnet", StringComparison.OrdinalIgnoreCase );
		if( !isDotnetHost )
			return (processPath, [], processPath);

		// Run as "dotnet x.dll": never a single-file bundle, so the assembly is a file beside the others
		var assembly = Path.Combine( AppContext.BaseDirectory, $"{typeof( ServicePlan ).Assembly.GetName().Name}.dll" );
		if( !File.Exists( assembly ) )
			throw new ServiceCommandException( ExitCodes.UnexpectedError, "Can't tell where this program's assembly is." );
		return (processPath, [ assembly ], assembly);
	}
}

/// <summary>
/// What <c>install</c> says about certificates on any platform.
/// </summary>
internal static class CertificateInstallChecks
{
	/// <summary>
	/// Prints a warning for each certificate that expires soon.
	/// </summary>
	public static void WarnOfExpiry( IEnumerable<SigningCertificate> certificates )
	{
		foreach( var certificate in certificates )
		{
			if( CertificateLoader.ExpiryWarning( certificate, DateTimeOffset.UtcNow ) is { } warning )
				Console.WriteLine( $"Warning: {warning}" );
		}
	}
}

/// <summary>
/// Runs another program and captures what it prints.
/// </summary>
internal static class ProcessRunner
{
	public sealed record Result( int ExitCode, string Output, string Error );

	public static Result Run( string fileName, params string[] arguments )
	{
		var start = new ProcessStartInfo( fileName )
		{
			RedirectStandardOutput = true,
			RedirectStandardError = true,
			UseShellExecute = false,
		};
		foreach( var argument in arguments )
			start.ArgumentList.Add( argument );

		using var process = Process.Start( start )
			?? throw new ServiceCommandException( ExitCodes.UnexpectedError, $"Couldn't run {fileName}." );
		var output = process.StandardOutput.ReadToEndAsync();
		var error = process.StandardError.ReadToEndAsync();
		process.WaitForExit();
		return new Result( process.ExitCode, output.Result.Trim(), error.Result.Trim() );
	}
}
