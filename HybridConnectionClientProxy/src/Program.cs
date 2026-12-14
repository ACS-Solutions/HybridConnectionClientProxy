using System.Runtime.InteropServices;

using HybridConnectionClientProxy;
using HybridConnectionClientProxy.Service;

using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

using Serilog;

// install, uninstall, status: register or inspect the Windows service or systemd user unit (#29)
if( ServiceCommand.IsServiceVerb( args ) )
	return ServiceCli.Run( args );

if( args.Contains( "--version" ) )
{
	Console.WriteLine( AppInfo.Version );
	return ExitCodes.Success;
}

if( args.Any( arg => arg is "--help" or "-h" or "-?" or "/?" ) )
{
	Console.WriteLine( Usage() );
	return ExitCodes.Success;
}

// Bootstrap logger — replaced after full configuration is loaded
Log.Logger = Logging.CreateBootstrapLogger();

// Safety nets for faults that escape the handling in ProxyHost, ClientProxy and ClientProxyConnection
AppDomain.CurrentDomain.UnhandledException += ( _, e ) =>
{
	// The runtime terminates the process after this handler returns, so flush now
	Log.Fatal( "Unhandled exception: {Error}", SecretRedactor.RedactText( e.ExceptionObject.ToString() ?? "unknown" ) );
	Log.CloseAndFlush();
};
TaskScheduler.UnobservedTaskException += ( _, e ) =>
	Log.Warning( "Unobserved task exception: {Error}", SecretRedactor.Describe( e.Exception ) );

try
{
	return await RunAsync( args );
}
catch( Exception ex )
{
	var code = ExitCodeFor( ex );
	switch( Unwrap( ex ) )
	{
		case ConfigurationException config:
			Log.Fatal( "Configuration error: {Error}", config.Message );
			break;
		case ListenException listen:
			Log.Fatal( "{Error}", listen.Message );
			break;
		case AcceptLoopFailedException:
			Log.Fatal( "A proxy stopped accepting connections; exiting so the service manager can restart" );
			break;
		default:
			Log.Fatal( "Unexpected error: {Error}", SecretRedactor.RedactText( ex.ToString() ) );
			break;
	}
	return code;
}
finally
{
	await Log.CloseAndFlushAsync();
}

static Exception Unwrap( Exception ex )
	=> ex is AggregateException { InnerExceptions.Count: 1 } aggregate ? Unwrap( aggregate.InnerExceptions[0] ) : ex;

static int ExitCodeFor( Exception ex )
	=> Unwrap( ex ) switch
	{
		ConfigurationException => ExitCodes.ConfigurationError,
		ListenException => ExitCodes.ListenError,
		_ => ExitCodes.UnexpectedError,
	};

static async Task<int> RunAsync( string[] args )
{
	Log.Information( "Reading Configuration" );
	var overlay = ConfigurationLocator.Resolve( args );
	var configuration = AppConfiguration.Build( args, overlay );

	Log.Logger = Logging.CreateLogger( configuration );

	Log.Information(
		"{Application} {Version} starting (pid {ProcessId}, {Runtime}, {OS})",
		AppInfo.Name, AppInfo.Version, Environment.ProcessId, RuntimeInformation.FrameworkDescription, RuntimeInformation.RuntimeIdentifier
	);
	Log.Debug( "Working directory {WorkingDirectory}, binary directory {BaseDirectory}", Environment.CurrentDirectory, AppContext.BaseDirectory );

	var defaultsFile = Path.Combine( AppContext.BaseDirectory, ConfigurationLocator.DefaultsFile );
	Log.Debug( "{AppSettingsDefaultsFile}: {AppSettingsDefaultsFileExists}", defaultsFile, File.Exists( defaultsFile ) );
	Log.Debug(
		"{AppSettingsOverlayFile} (from {AppSettingsOverlaySource}): {AppSettingsOverlayFileExists}",
		overlay.File, AppConfiguration.DescribeSource( overlay.Source ), File.Exists( overlay.File )
	);

	foreach( var entry in AppConfiguration.LoggableSettings( configuration ) )
	{
		Log.Debug( "{Config} = {Value}", entry.Key, entry.Value );
	}

	var appSettings = AppConfiguration.BindAppSettings( configuration );

	using var app = ServiceHosting.Build( appSettings );
	var proxyService = app.Services.GetRequiredService<ProxyService>();

	try
	{
		await app.StartAsync();
	}
	catch( Exception ex )
	{
		// Tell the service manager the start failed (on Windows, a non-zero exit code it can act on), then rethrow
		await ServiceHosting.StopWithExitCodeAsync( app, ExitCodeFor( ex ) );
		throw;
	}

	if( ServiceHosting.IsInteractiveConsole )
	{
		var lifetime = app.Services.GetRequiredService<IHostApplicationLifetime>();
		Console.WriteLine( "Press a key or Ctrl+C to stop" );
		_ = Task.Run( () =>
		{
			try
			{
				Console.ReadKey( true );
				lifetime.StopApplication();
			}
			catch( InvalidOperationException )
			{
				// no usable console; signals still work
			}
		} );
	}

	// Stops on SIGTERM or SIGINT (Ctrl+C), a key press, or the Windows service-control manager
	var shutdown = app.WaitForShutdownAsync();
	if( await Task.WhenAny( shutdown, proxyService.AcceptLoopFailed ) == proxyService.AcceptLoopFailed )
	{
		await ServiceHosting.StopWithExitCodeAsync( app, ExitCodes.UnexpectedError );
		throw new AcceptLoopFailedException();
	}

	await shutdown;
	Log.Information( "Stopped" );
	return ExitCodes.Success;
}

static string Usage()
	=> $"""
		{AppInfo.Name} {AppInfo.Version}
		Forwards local TCP ports through Azure Relay Hybrid Connections.

		Usage: {AppInfo.Name} [--config <dir>] [--<Section>:<Key>=<Value> ...]
		       {AppInfo.Name} install [--name <name>] [--config <dir>]{( OperatingSystem.IsWindows() ? " [--account <account>]" : "" )}
		       {AppInfo.Name} uninstall [--name <name>]
		       {AppInfo.Name} status [--name <name>]

		  --config <dir>  Directory holding appsettings.<MachineName>.json. Defaults to
		                  ${ConfigurationLocator.ConfigDirectoryVariable}, then the config directory beside the binary.
		  --version       Print the version and exit.
		  --help          Print this help and exit.

		With no command it runs in the console until a key press, Ctrl+C or SIGTERM. Started by the
		Windows service-control manager or by systemd, it runs as a service instead.

		Running as a service:
		  install         Register and start it as a {( OperatingSystem.IsWindows() ? "Windows service (asks for elevation)" : "systemd user unit, run as you" )},
		                  using the configuration directory given (or found) now. Run again to update or upgrade.
		  uninstall       Stop and remove it.
		  status          Show whether it's installed and running.
		  --name <name>   Service or unit name (default {ServiceCommand.DefaultName}).
		{( OperatingSystem.IsWindows() ? """
		  --account <a>   Windows account to run as: default its own virtual account (NT SERVICE\<name>);
		                  or LocalService, NetworkService, DOMAIN\gmsa$, or a user (password prompted for).

		""" : "" )}
		Settings are read from appsettings.json, the machine settings file, environment
		variables and the command line, later sources winning. For example:
		  AppSettings__Proxies__0__Name=example
		  AppSettings__Proxies__0__HybridConnectionString=Endpoint=sb://...;EntityPath=...
		  AppSettings__Proxies__0__ListenPort=14331

		Exit codes: {ExitCodes.Success} stopped, {ExitCodes.UnexpectedError} unexpected error, {ExitCodes.ConfigurationError} configuration error, {ExitCodes.ListenError} cannot listen,
		{ExitCodes.ElevationRequired} needs an administrator (install, uninstall).
		""";
