using HybridConnectionClientProxy.Settings;

using Microsoft.Extensions.Hosting;

using Serilog;

namespace HybridConnectionClientProxy;

/// <summary>
/// Runs <see cref="ProxyHost"/> inside the Generic Host, so that the same code serves a console run, a Windows
/// service and a systemd unit: the host's lifetime (console, Windows service-control manager or systemd) decides
/// when to start and stop.
/// </summary>
/// <param name="certificates">The certificates Entra ID sign-in loaded (#32), checked for expiry at start and daily.</param>
internal sealed class ProxyService(
	AppSettings settings,
	Func<Proxy, string, IHybridConnectionProvider> providerFactory,
	Func<IReadOnlyList<SigningCertificate>>? certificates = null,
	TimeProvider? timeProvider = null ) : IHostedService, IDisposable
{
	/// <summary>
	/// How often a running service checks its certificates' expiry again.
	/// </summary>
	public static readonly TimeSpan ExpiryCheckInterval = TimeSpan.FromDays( 1 );

	private readonly TaskCompletionSource _acceptLoopFailed = new( TaskCreationOptions.RunContinuationsAsynchronously );
	private readonly TimeProvider _time = timeProvider ?? TimeProvider.System;
	private ProxyHost? _host;
	private ITimer? _expiryTimer;

	public ProxyService( AppSettings settings )
		: this( settings, new HybridConnectionProviderFactory( settings.EntraId ) )
	{
	}

	private ProxyService( AppSettings settings, HybridConnectionProviderFactory factory )
		: this( settings, factory.Create, () => factory.Certificates )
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

		if( certificates is not null && certificates().Count > 0 )
		{
			foreach( var certificate in certificates() )
			{
				if( certificate.Proxy is { } proxy )
					Log.Information( "Proxy {Proxy}: signs in with certificate {Thumbprint} ({Source}), valid until {NotAfter:yyyy-MM-dd} UTC",
						proxy, certificate.Certificate.Thumbprint, certificate.Source, certificate.Expires.UtcDateTime );
				else
					Log.Information( "EntraId: signs in with certificate {Thumbprint} ({Source}), valid until {NotAfter:yyyy-MM-dd} UTC",
						certificate.Certificate.Thumbprint, certificate.Source, certificate.Expires.UtcDateTime );
			}
			WarnOfExpiry();
			_expiryTimer = _time.CreateTimer( _ => WarnOfExpiry(), null, ExpiryCheckInterval, ExpiryCheckInterval );
		}
		return Task.CompletedTask;
	}

	/// <summary>
	/// Logs a warning (to the Event Log too, as a Windows service) for each certificate close to expiry.
	/// </summary>
	internal void WarnOfExpiry()
	{
		foreach( var certificate in certificates?.Invoke() ?? [] )
		{
			if( CertificateLoader.DaysLeftIfExpiringSoon( certificate, _time.GetUtcNow() ) is not { } days )
				continue;

			const string Expiry = "certificate {Thumbprint} ({Source}) expires on {NotAfter:yyyy-MM-dd HH:mm} UTC, in {Days} days. {Advice}";
			if( certificate.Proxy is { } proxy )
				Log.Warning( "Proxy {Proxy}: " + Expiry,
					proxy, certificate.Certificate.Thumbprint, certificate.Source, certificate.Expires.UtcDateTime, days, CertificateLoader.RenewAdvice );
			else
				Log.Warning( "EntraId: " + Expiry,
					certificate.Certificate.Thumbprint, certificate.Source, certificate.Expires.UtcDateTime, days, CertificateLoader.RenewAdvice );
		}
	}

	public void Dispose()
		=> _expiryTimer?.Dispose();

	public async Task StopAsync( CancellationToken cancellationToken )
	{
		_expiryTimer?.Dispose();
		if( _host is null )
			return;

		Log.Information( "Stopping" );
		if( !await _host.StopAsync( ProxyHost.ShutdownTimeout ) )
			Log.Warning( "Connections still open after {ShutdownTimeout}; exiting anyway", ProxyHost.ShutdownTimeout );
	}
}
