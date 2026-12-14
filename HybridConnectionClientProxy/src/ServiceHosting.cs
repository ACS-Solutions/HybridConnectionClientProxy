using HybridConnectionClientProxy.Settings;

using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Hosting.Systemd;
using Microsoft.Extensions.Hosting.WindowsServices;

namespace HybridConnectionClientProxy;

/// <summary>
/// Builds the Generic Host that runs <see cref="ProxyService"/>. Which lifetime it gets is decided by how the process
/// was started, never by an option (#29): by the Windows service-control manager, a Windows service; by systemd, a
/// systemd service (readiness and stop notification when the unit is <c>Type=notify</c>); otherwise the console,
/// stopped by SIGTERM or Ctrl+C as before.
/// </summary>
internal static class ServiceHosting
{
	/// <summary>
	/// Whether the Windows service-control manager started this process.
	/// </summary>
	public static bool IsWindowsService { get; } = OperatingSystem.IsWindows() && WindowsServiceHelpers.IsWindowsService();

	/// <summary>
	/// Whether systemd started this process as a service.
	/// </summary>
	public static bool IsSystemdService { get; } = OperatingSystem.IsLinux() && SystemdHelpers.IsSystemdService();

	/// <summary>
	/// A person at a console, who can stop it with a key press.
	/// </summary>
	public static bool IsInteractiveConsole
		=> !IsWindowsService && !Console.IsInputRedirected && Environment.UserInteractive;

	public static IHost Build( AppSettings settings )
	{
		// No default configuration sources or logging providers: configuration is already built, and Serilog logs
		var builder = Host.CreateEmptyApplicationBuilder( new HostApplicationBuilderSettings
		{
			ApplicationName = AppInfo.Name,
			ContentRootPath = AppContext.BaseDirectory,
		} );

		builder.Services.Configure<ConsoleLifetimeOptions>( options => options.SuppressStatusMessages = true );
		// ProxyService waits ShutdownTimeout for open connections; give the host a little longer than that
		builder.Services.Configure<HostOptions>( options => options.ShutdownTimeout = ProxyHost.ShutdownTimeout + TimeSpan.FromSeconds( 5 ) );

		// Each does nothing unless the process was started by that service manager.
		// A Windows service in its own process ignores the name the dispatcher is given, so --name needs no match here.
		builder.Services.AddWindowsService( options => options.ServiceName = AppInfo.Name );
		builder.Services.AddSystemd();

		builder.Services.AddSingleton( new ProxyService( settings ) );
		builder.Services.AddHostedService( services => services.GetRequiredService<ProxyService>() );

		return builder.Build();
	}

	/// <summary>
	/// Stops the host after a failure. As a Windows service, it first sets the exit code the service reports when it
	/// stops: a stop with a non-zero code is what the service's failure actions ("restart on stops with errors")
	/// act on. Elsewhere the process's own exit code does that job.
	/// </summary>
	public static async Task StopWithExitCodeAsync( IHost host, int exitCode )
	{
		if( OperatingSystem.IsWindows() && host.Services.GetService<IHostLifetime>() is WindowsServiceLifetime windowsService )
			windowsService.ExitCode = exitCode;

		try
		{
			using var timeout = new CancellationTokenSource( ProxyHost.ShutdownTimeout + TimeSpan.FromSeconds( 5 ) );
			await host.StopAsync( timeout.Token );
		}
		catch( Exception ex ) when( ex is OperationCanceledException or AggregateException )
		{
			// Best effort: the caller is about to exit with exitCode anyway
		}
	}
}
