using HybridConnectionClientProxy.Settings;

using Microsoft.Extensions.Hosting;

using Serilog;

namespace HybridConnectionClientProxy;

/// <summary>
/// Runs <see cref="ProxyHost"/> inside the Generic Host, so that the same code serves a console run, a Windows
/// service and a systemd unit: the host's lifetime (console, Windows service-control manager or systemd) decides
/// when to start and stop.
/// </summary>
internal sealed class ProxyService( AppSettings settings, Func<Proxy, string, IHybridConnectionProvider> providerFactory ) : IHostedService
{
	private readonly TaskCompletionSource _acceptLoopFailed = new( TaskCreationOptions.RunContinuationsAsynchronously );
	private ProxyHost? _host;

	public ProxyService( AppSettings settings )
		: this( settings, new HybridConnectionProviderFactory( settings.EntraId ).Create )
	{
	}

	/// <summary>
	/// Completes if a proxy stops accepting connections other than through <see cref="StopAsync"/>.
	/// </summary>
	public Task AcceptLoopFailed
		=> _acceptLoopFailed.Task;

	/// <summary>
	/// The running host, once <see cref="StartAsync"/> has bound every listen port.
	/// </summary>
	public ProxyHost? Host
		=> _host;

	/// <exception cref="ConfigurationException">The configuration is invalid.</exception>
	/// <exception cref="ListenException">A listen port could not be bound.</exception>
	public Task StartAsync( CancellationToken cancellationToken )
	{
		Log.Information( "Starting" );
		_host = ProxyHost.Start( settings, providerFactory );
		_ = _host.AcceptLoopFailed.ContinueWith( _ => _acceptLoopFailed.TrySetResult(), TaskScheduler.Default );
		Log.Information( "Running" );
		return Task.CompletedTask;
	}

	public async Task StopAsync( CancellationToken cancellationToken )
	{
		if( _host is null )
			return;

		Log.Information( "Stopping" );
		if( !await _host.StopAsync( ProxyHost.ShutdownTimeout ) )
			Log.Warning( "Connections still open after {ShutdownTimeout}; exiting anyway", ProxyHost.ShutdownTimeout );
	}
}
