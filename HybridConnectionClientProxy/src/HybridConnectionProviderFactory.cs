using Azure.Core;
using Azure.Identity;

using HybridConnectionClientProxy.Settings;

using Microsoft.Azure.Relay;

namespace HybridConnectionClientProxy;

/// <summary>
/// Builds the relay connection provider for each proxy, choosing how it authenticates to Azure Relay.
/// </summary>
/// <remarks>
/// A connection string with a shared access key (or signature) signs in with it, as before. One without signs in
/// with Microsoft Entra ID, as set by the proxy's own <see cref="Proxy.EntraId"/> or else <c>AppSettings:EntraId</c>:
/// the identity needs the Azure Relay Sender role on the hybrid connection (or its namespace). Proxies that sign in
/// the same way share one credential, so one token serves them all.
/// </remarks>
internal sealed class HybridConnectionProviderFactory( EntraId? entraId, Func<EntraId, TokenCredential>? credentialFactory = null )
{
	private readonly Dictionary<string, TokenProvider> _entraTokenProviders = [];
	private readonly List<SigningCertificate> _certificates = [];

	/// <summary>
	/// A factory for shared access key connection strings only.
	/// </summary>
	public static HybridConnectionProviderFactory SharedAccessKeyOnly { get; } = new( null );

	/// <summary>
	/// The certificates loaded so far for <see cref="EntraIdMethod.Certificate"/>, one for each way of signing in.
	/// </summary>
	public IReadOnlyList<SigningCertificate> Certificates
		=> _certificates;

	public IHybridConnectionProvider Create( Proxy proxy, string proxyLabel )
		=> new HybridConnectionClientProvider( CreateClient( proxy, proxyLabel ) );

	private HybridConnectionClient CreateClient( Proxy proxy, string proxyLabel )
	{
		if( string.IsNullOrWhiteSpace( proxy.HybridConnectionString ) )
			throw new ConfigurationException( $"Proxy {proxyLabel}: HybridConnectionString is required." );

		RelayConnectionStringBuilder builder;
		try
		{
			builder = new RelayConnectionStringBuilder( proxy.HybridConnectionString );
		}
		catch( Exception ex ) when( ex is ArgumentException or FormatException or UriFormatException )
		{
			throw new ConfigurationException(
				$"Proxy {proxyLabel}: HybridConnectionString is not a valid Azure Relay connection string ({SecretRedactor.Describe( ex )})."
			);
		}

		// No key, key name or signature at all means Entra ID; any of them means a shared access key, which must be complete.
		var useEntraId = string.IsNullOrEmpty( builder.SharedAccessSignature )
			&& string.IsNullOrEmpty( builder.SharedAccessKeyName )
			&& string.IsNullOrEmpty( builder.SharedAccessKey );

		var missing = new List<string>();
		if( builder.Endpoint is null )
			missing.Add( "Endpoint" );
		if( string.IsNullOrEmpty( builder.EntityPath ) )
			missing.Add( "EntityPath" );
		if( !useEntraId && string.IsNullOrEmpty( builder.SharedAccessSignature ) )
		{
			if( string.IsNullOrEmpty( builder.SharedAccessKeyName ) )
				missing.Add( "SharedAccessKeyName" );
			if( string.IsNullOrEmpty( builder.SharedAccessKey ) )
				missing.Add( "SharedAccessKey" );
		}

		if( missing.Count > 0 )
			throw new ConfigurationException(
				$"Proxy {proxyLabel}: HybridConnectionString is missing {string.Join( ", ", missing )}."
			);

		if( !useEntraId && proxy.EntraId is not null )
			throw new ConfigurationException(
				$"Proxy {proxyLabel}: has both a shared access key and an {EntraId.Section} section of its own. Remove one of them."
			);

		try
		{
			if( !useEntraId )
				return new HybridConnectionClient( proxy.HybridConnectionString );

			var address = new Uri( builder.Endpoint!, builder.EntityPath );
			return new HybridConnectionClient( address, GetEntraTokenProvider( proxy, proxyLabel ) )
			{
				OperationTimeout = builder.OperationTimeout,
			};
		}
		catch( Exception ex ) when( ex is ArgumentException or FormatException or UriFormatException )
		{
			throw new ConfigurationException(
				$"Proxy {proxyLabel}: HybridConnectionString was rejected ({SecretRedactor.Describe( ex )})."
			);
		}
	}

	private TokenProvider GetEntraTokenProvider( Proxy proxy, string proxyLabel )
	{
		var (settings, scope) = proxy.EntraId is not null
			? (proxy.EntraId, $"Proxy {proxyLabel}: {EntraId.Section}")
			: (entraId, EntraId.Section);

		if( settings?.Method is null )
			throw new ConfigurationException( proxy.EntraId is not null
				? $"{scope}: {nameof( EntraId.Method )} is required ({string.Join( ", ", Enum.GetNames<EntraIdMethod>() )})."
				: $"Proxy {proxyLabel}: HybridConnectionString has no shared access key, so it signs in with Entra ID, " +
				  $"which needs {AppSettings.Section}:{EntraId.Section}:{nameof( EntraId.Method )}, or an {EntraId.Section} section " +
				  $"of the proxy's own ({string.Join( ", ", Enum.GetNames<EntraIdMethod>() )})." );

		var key = settings.CredentialKey;
		if( _entraTokenProviders.TryGetValue( key, out var existing ) )
			return existing;

		TokenCredential credential;
		if( credentialFactory is not null )
			credential = credentialFactory( settings );
		else
		{
			credential = CreateCredential( settings, scope, out var certificate );
			if( certificate is not null )
				_certificates.Add( certificate with { Proxy = proxy.EntraId is not null ? proxyLabel : null } );
		}

		var provider = new EntraTokenProvider( credential ).ToRelayTokenProvider();
		_entraTokenProviders[key] = provider;
		return provider;
	}

	internal static TokenCredential CreateCredential( EntraId entraId )
		=> CreateCredential( entraId, EntraId.Section, out _ );

	internal static TokenCredential CreateCredential( EntraId entraId, string scope, out SigningCertificate? certificate )
	{
		certificate = null;
		if( entraId.Method != EntraIdMethod.Certificate
			&& ( !string.IsNullOrEmpty( entraId.CertificateThumbprint ) || !string.IsNullOrEmpty( entraId.CertificatePath ) ) )
			throw new ConfigurationException(
				$"{scope}: {nameof( EntraId.CertificateThumbprint )} and {nameof( EntraId.CertificatePath )} apply to {EntraIdMethod.Certificate} only."
			);

		switch( entraId.Method )
		{
			case EntraIdMethod.ManagedIdentity:
				if( !string.IsNullOrEmpty( entraId.TenantId ) || !string.IsNullOrEmpty( entraId.TokenFile ) )
					throw new ConfigurationException(
						$"{scope}: {nameof( EntraId.TenantId )} and {nameof( EntraId.TokenFile )} don't apply to {EntraIdMethod.ManagedIdentity}."
					);
				return new ManagedIdentityCredential(
					string.IsNullOrEmpty( entraId.ClientId )
						? ManagedIdentityId.SystemAssigned
						: ManagedIdentityId.FromUserAssignedClientId( entraId.ClientId )
				);

			case EntraIdMethod.WorkloadIdentity:
				// Unset values come from AZURE_TENANT_ID, AZURE_CLIENT_ID and AZURE_FEDERATED_TOKEN_FILE.
				var options = new WorkloadIdentityCredentialOptions();
				if( !string.IsNullOrEmpty( entraId.TenantId ) )
					options.TenantId = entraId.TenantId;
				if( !string.IsNullOrEmpty( entraId.ClientId ) )
					options.ClientId = entraId.ClientId;
				if( !string.IsNullOrEmpty( entraId.TokenFile ) )
					options.TokenFilePath = entraId.TokenFile;

				var unset = new List<string>();
				if( string.IsNullOrEmpty( options.TenantId ) )
					unset.Add( $"{nameof( EntraId.TenantId )} (or AZURE_TENANT_ID)" );
				if( string.IsNullOrEmpty( options.ClientId ) )
					unset.Add( $"{nameof( EntraId.ClientId )} (or AZURE_CLIENT_ID)" );
				if( string.IsNullOrEmpty( options.TokenFilePath ) )
					unset.Add( $"{nameof( EntraId.TokenFile )} (or AZURE_FEDERATED_TOKEN_FILE)" );
				if( unset.Count > 0 )
					throw new ConfigurationException(
						$"{scope}: {EntraIdMethod.WorkloadIdentity} needs {string.Join( ", ", unset )}."
					);

				return new WorkloadIdentityCredential( options );

			case EntraIdMethod.AzureCli:
				if( !string.IsNullOrEmpty( entraId.ClientId ) || !string.IsNullOrEmpty( entraId.TokenFile ) )
					throw new ConfigurationException(
						$"{scope}: {nameof( EntraId.ClientId )} and {nameof( EntraId.TokenFile )} don't apply to {EntraIdMethod.AzureCli}."
					);
				return new AzureCliCredential( new AzureCliCredentialOptions { TenantId = string.IsNullOrEmpty( entraId.TenantId ) ? null : entraId.TenantId } );

			case EntraIdMethod.Certificate:
				var needed = new List<string>();
				if( string.IsNullOrWhiteSpace( entraId.TenantId ) )
					needed.Add( nameof( EntraId.TenantId ) );
				if( string.IsNullOrWhiteSpace( entraId.ClientId ) )
					needed.Add( nameof( EntraId.ClientId ) );
				if( needed.Count > 0 )
					throw new ConfigurationException( $"{scope}: {EntraIdMethod.Certificate} needs {string.Join( " and ", needed )}." );
				if( !string.IsNullOrEmpty( entraId.TokenFile ) )
					throw new ConfigurationException( $"{scope}: {nameof( EntraId.TokenFile )} doesn't apply to {EntraIdMethod.Certificate}." );

				var byThumbprint = !string.IsNullOrWhiteSpace( entraId.CertificateThumbprint );
				var byPath = !string.IsNullOrWhiteSpace( entraId.CertificatePath );
				if( byThumbprint == byPath )
					throw new ConfigurationException(
						$"{scope}: {EntraIdMethod.Certificate} needs exactly one of {nameof( EntraId.CertificateThumbprint )} " +
						$"(a certificate in the My store) and {nameof( EntraId.CertificatePath )} (a PEM or PFX file)."
					);

				certificate = CertificateLoader.Load( entraId, scope );
				return new ClientCertificateCredential( entraId.TenantId!.Trim(), entraId.ClientId!.Trim(), certificate.Certificate );

			default:
				throw new ConfigurationException( $"{scope}: unknown {nameof( EntraId.Method )} '{entraId.Method}'." );
		}
	}
}
