using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

using Azure.Core;
using Azure.Identity;

using HybridConnectionClientProxy.Service;
using HybridConnectionClientProxy.Settings;

using Microsoft.Extensions.Configuration;

using Serilog.Events;

using Xunit;

namespace HybridConnectionClientProxy.Tests;

/// <summary>
/// Entra ID sign-in with a certificate, and proxies with Entra ID settings of their own (#32). No Azure needed:
/// the certificates are throwaway self-signed ones, and nothing signs in.
/// </summary>
public sealed class CertificateTests : IDisposable
{
	private const string KeylessConnectionString = "Endpoint=sb://ns.servicebus.windows.net/;EntityPath=sql-dev";
	private const string TenantA = "00000000-0000-0000-0000-00000000000a";
	private const string TenantB = "00000000-0000-0000-0000-00000000000b";
	private const string ClientId = "00000000-0000-0000-0000-000000000001";

	private readonly string _dir = Path.Combine( Path.GetTempPath(), $"hccp-cert-{Guid.NewGuid():N}" );

	public CertificateTests()
		=> Directory.CreateDirectory( _dir );

	public void Dispose()
		=> Directory.Delete( _dir, recursive: true );

	// -------------------------------------------------------------------------
	// Files
	// -------------------------------------------------------------------------

	[Fact]
	public void Create_PemWithKey_IsClientCertificateCredentialAndRecordsTheCertificate()
	{
		using var certificate = SelfSigned();
		var path = WritePem( certificate, withKey: true );
		var factory = new HybridConnectionProviderFactory( CertificateSettings( TenantA, path: path ) );

		factory.Create( new Proxy { HybridConnectionString = KeylessConnectionString }, "#0" );

		var loaded = Assert.Single( factory.Certificates );
		Assert.Equal( certificate.Thumbprint, loaded.Certificate.Thumbprint );
		Assert.Equal( path, loaded.FilePath );
		Assert.Null( loaded.StoreLocation );
	}

	[Fact]
	public void CreateCredential_Pem_IsClientCertificateCredential()
	{
		using var certificate = SelfSigned();
		Assert.IsType<ClientCertificateCredential>( HybridConnectionProviderFactory.CreateCredential(
			CertificateSettings( TenantA, path: WritePem( certificate, withKey: true ) ) ) );
	}

	[Fact]
	public void CreateCredential_PfxWithoutPassword_Loads()
	{
		using var certificate = SelfSigned();
		var path = Path.Combine( _dir, "cert.pfx" );
		File.WriteAllBytes( path, certificate.Export( X509ContentType.Pkcs12 ) );

		HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, path: path ), "EntraId", out var loaded );

		Assert.Equal( certificate.Thumbprint, loaded!.Certificate.Thumbprint );
	}

	[Fact]
	public void CreateCredential_Expired_IsConfigurationError()
	{
		using var certificate = SelfSigned( DateTimeOffset.UtcNow.AddDays( -30 ), DateTimeOffset.UtcNow.AddDays( -1 ) );
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential(
			CertificateSettings( TenantA, path: WritePem( certificate, withKey: true ) ) ) );

		Assert.Contains( "expired", ex.Message );
	}

	[Fact]
	public void CreateCredential_NotYetValid_IsConfigurationError()
	{
		using var certificate = SelfSigned( DateTimeOffset.UtcNow.AddDays( 1 ), DateTimeOffset.UtcNow.AddDays( 30 ) );
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential(
			CertificateSettings( TenantA, path: WritePem( certificate, withKey: true ) ) ) );

		Assert.Contains( "isn't valid until", ex.Message );
	}

	[Fact]
	public void CreateCredential_PemWithoutKey_IsConfigurationError()
	{
		using var certificate = SelfSigned();
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential(
			CertificateSettings( TenantA, path: WritePem( certificate, withKey: false ) ) ) );

		Assert.Contains( "private key", ex.Message );
	}

	[Fact]
	public void CreateCredential_NotRsa_IsConfigurationError()
	{
		using var key = ECDsa.Create( ECCurve.NamedCurves.nistP256 );
		using var certificate = new CertificateRequest( "CN=hccp-test-ec", key, HashAlgorithmName.SHA256 )
			.CreateSelfSigned( DateTimeOffset.UtcNow.AddMinutes( -5 ), DateTimeOffset.UtcNow.AddDays( 90 ) );
		var path = Path.Combine( _dir, "ec.pem" );
		File.WriteAllText( path, certificate.ExportCertificatePem() + "\n" + key.ExportPkcs8PrivateKeyPem() );

		var ex = Assert.Throws<ConfigurationException>( () =>
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, path: path ) ) );

		Assert.Contains( "RSA", ex.Message );
	}

	[Fact]
	public void CreateCredential_RelativePath_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () =>
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, path: "cert.pem" ) ) );

		Assert.Contains( "full path", ex.Message );
	}

	[Fact]
	public void CreateCredential_MissingFile_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () =>
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, path: Path.Combine( _dir, "missing.pem" ) ) ) );

		Assert.Contains( "doesn't exist", ex.Message );
	}

	// -------------------------------------------------------------------------
	// Settings
	// -------------------------------------------------------------------------

	[Theory]
	[InlineData( true, true )]
	[InlineData( false, false )]
	public void CreateCredential_ThumbprintAndPathBothOrNeither_IsConfigurationError( bool thumbprint, bool path )
	{
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential( new EntraId
		{
			Method = EntraIdMethod.Certificate,
			TenantId = TenantA,
			ClientId = ClientId,
			CertificateThumbprint = thumbprint ? new string( 'A', 40 ) : null,
			CertificatePath = path ? Path.Combine( _dir, "cert.pem" ) : null,
		} ) );

		Assert.Contains( "exactly one", ex.Message );
	}

	[Theory]
	[InlineData( null, ClientId, "TenantId" )]
	[InlineData( TenantA, null, "ClientId" )]
	public void CreateCredential_MissingIds_IsConfigurationErrorNamingThem( string? tenantId, string? clientId, string expected )
	{
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential( new EntraId
		{
			Method = EntraIdMethod.Certificate,
			TenantId = tenantId,
			ClientId = clientId,
			CertificatePath = Path.Combine( _dir, "cert.pem" ),
		} ) );

		Assert.Contains( expected, ex.Message );
	}

	[Fact]
	public void CreateCredential_TokenFileWithCertificate_IsConfigurationError()
		=> Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential( new EntraId
		{
			Method = EntraIdMethod.Certificate,
			TenantId = TenantA,
			ClientId = ClientId,
			CertificatePath = Path.Combine( _dir, "cert.pem" ),
			TokenFile = "/run/token",
		} ) );

	[Fact]
	public void CreateCredential_CertificateSettingWithAnotherMethod_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () => HybridConnectionProviderFactory.CreateCredential( new EntraId
		{
			Method = EntraIdMethod.AzureCli,
			CertificateThumbprint = new string( 'A', 40 ),
		} ) );

		Assert.Contains( "Certificate only", ex.Message );
	}

	[Fact]
	public void NormaliseThumbprint_StripsSpacesAndInvisibleMarks()
		=> Assert.Equal( "AB12CD", CertificateLoader.NormaliseThumbprint( "‎ab 12:cd " ) );

	[Fact]
	public void CreateCredential_ShortThumbprint_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () =>
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, thumbprint: "ABCD" ) ) );

		Assert.Contains( "40 hex digits", ex.Message );
	}

	// -------------------------------------------------------------------------
	// The store
	// -------------------------------------------------------------------------

	[Fact]
	public void CreateCredential_ThumbprintInCurrentUserStore_IsFound()
	{
		using var generated = SelfSigned();
		// Through a PKCS#12 so that the key is persisted with the certificate in the store
		using var persisted = X509CertificateLoader.LoadPkcs12(
			generated.Export( X509ContentType.Pkcs12 ), null, X509KeyStorageFlags.PersistKeySet | X509KeyStorageFlags.UserKeySet );
		using var store = new X509Store( StoreName.My, StoreLocation.CurrentUser );
		store.Open( OpenFlags.ReadWrite );
		store.Add( persisted );
		try
		{
			// Lower case, with spaces, as copied from the certificate dialog
			var thumbprint = string.Join( ' ', persisted.Thumbprint.ToLowerInvariant().Chunk( 2 ).Select( pair => new string( pair ) ) );
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, thumbprint: thumbprint ), "EntraId", out var loaded );

			Assert.Equal( persisted.Thumbprint, loaded!.Certificate.Thumbprint );
			Assert.Equal( StoreLocation.CurrentUser, loaded.StoreLocation );
		}
		finally
		{
			store.Remove( persisted );
		}
	}

	[Fact]
	public void CreateCredential_ThumbprintNotInAnyStore_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () =>
			HybridConnectionProviderFactory.CreateCredential( CertificateSettings( TenantA, thumbprint: new string( '0', 40 ) ) ) );

		Assert.Contains( "no certificate with thumbprint", ex.Message );
	}

	// -------------------------------------------------------------------------
	// A proxy's own settings: more than one tenant
	// -------------------------------------------------------------------------

	[Fact]
	public void Create_ProxiesInTwoTenants_GetTwoCredentials()
	{
		var made = new List<EntraId>();
		var factory = new HybridConnectionProviderFactory(
			new EntraId { Method = EntraIdMethod.AzureCli, TenantId = TenantA },
			settings => { made.Add( settings ); return new NoCredential(); } );

		factory.Create( new Proxy { HybridConnectionString = KeylessConnectionString }, "#0" );
		factory.Create( new Proxy
		{
			HybridConnectionString = "Endpoint=sb://other.servicebus.windows.net/;EntityPath=app",
			EntraId = new EntraId { Method = EntraIdMethod.AzureCli, TenantId = TenantB },
		}, "#1" );

		Assert.Equal( [ TenantA, TenantB ], made.Select( settings => settings.TenantId ) );
	}

	[Fact]
	public void Create_ProxyWithTheSameSettingsAsTheDefault_SharesItsCredential()
	{
		var made = 0;
		var factory = new HybridConnectionProviderFactory(
			new EntraId { Method = EntraIdMethod.AzureCli, TenantId = TenantA },
			_ => { made++; return new NoCredential(); } );

		factory.Create( new Proxy { HybridConnectionString = KeylessConnectionString }, "#0" );
		factory.Create( new Proxy
		{
			HybridConnectionString = KeylessConnectionString,
			EntraId = new EntraId { Method = EntraIdMethod.AzureCli, TenantId = TenantA.ToUpperInvariant() },
		}, "#1" );

		Assert.Equal( 1, made );
	}

	[Fact]
	public void Create_TwoTenantsSharingOneCertificate_LoadsItForEach()
	{
		using var certificate = SelfSigned();
		var path = WritePem( certificate, withKey: true );
		var factory = new HybridConnectionProviderFactory( CertificateSettings( TenantA, path: path ) );

		factory.Create( new Proxy { HybridConnectionString = KeylessConnectionString }, "#0" );
		factory.Create( new Proxy
		{
			HybridConnectionString = "Endpoint=sb://other.servicebus.windows.net/;EntityPath=app",
			EntraId = CertificateSettings( TenantB, path: path ),
		}, "#1 (b)" );

		Assert.Equal( [ "EntraId", "Proxy #1 (b): EntraId" ], factory.Certificates.Select( loaded => loaded.Scope ) );
	}

	[Fact]
	public void Create_ProxyWithOwnSettingsButNoDefault_Works()
	{
		var factory = new HybridConnectionProviderFactory( null, _ => new NoCredential() );

		factory.Create( new Proxy
		{
			HybridConnectionString = KeylessConnectionString,
			EntraId = new EntraId { Method = EntraIdMethod.AzureCli },
		}, "#0" );
	}

	[Fact]
	public void Create_ProxyWithOwnSettingsButNoMethod_IsConfigurationErrorNamingTheProxy()
	{
		var factory = new HybridConnectionProviderFactory( new EntraId { Method = EntraIdMethod.AzureCli }, _ => new NoCredential() );

		var ex = Assert.Throws<ConfigurationException>( () => factory.Create( new Proxy
		{
			HybridConnectionString = KeylessConnectionString,
			EntraId = new EntraId { TenantId = TenantB },
		}, "#3" ) );

		Assert.Contains( "Proxy #3: EntraId: Method is required", ex.Message );
	}

	[Fact]
	public void Create_SharedAccessKeyWithOwnEntraId_IsConfigurationError()
	{
		var factory = new HybridConnectionProviderFactory( null, _ => new NoCredential() );

		var ex = Assert.Throws<ConfigurationException>( () => factory.Create( new Proxy
		{
			HybridConnectionString = "Endpoint=sb://ns.servicebus.windows.net/;SharedAccessKeyName=my-rule;SharedAccessKey=ZHVtbXk=;EntityPath=e",
			EntraId = new EntraId { Method = EntraIdMethod.AzureCli },
		}, "#0" ) );

		Assert.Contains( "both a shared access key", ex.Message );
	}

	[Fact]
	public void BindAppSettings_ProxyEntraId_Binds()
	{
		var settings = AppConfiguration.BindAppSettings( Configuration( new()
		{
			[ "AppSettings:Proxies:0:ListenPort" ] = "14331",
			[ "AppSettings:Proxies:0:EntraId:Method" ] = "Certificate",
			[ "AppSettings:Proxies:0:EntraId:TenantId" ] = TenantB,
			[ "AppSettings:Proxies:0:EntraId:CertificateThumbprint" ] = "AB",
		} ) );

		var entraId = Assert.Single( settings.Proxies ).EntraId;
		Assert.Equal( EntraIdMethod.Certificate, entraId?.Method );
		Assert.Equal( TenantB, entraId?.TenantId );
		Assert.Equal( "AB", entraId?.CertificateThumbprint );
	}

	[Fact]
	public void BindAppSettings_MisspeltProxyEntraIdKey_IsConfigurationError()
	{
		var ex = Assert.Throws<ConfigurationException>( () => AppConfiguration.BindAppSettings( Configuration( new()
		{
			[ "AppSettings:Proxies:0:ListenPort" ] = "14331",
			[ "AppSettings:Proxies:0:EntraId:Thumbprint" ] = "AB",
		} ) ) );

		Assert.Contains( "Thumbprint", ex.Message );
	}

	// -------------------------------------------------------------------------
	// Expiry
	// -------------------------------------------------------------------------

	[Fact]
	public void ExpiryWarning_WithinThirtyDays_SaysWhen()
	{
		using var certificate = SelfSigned( DateTimeOffset.UtcNow.AddDays( -1 ), DateTimeOffset.UtcNow.AddDays( 10 ).AddHours( 1 ) );
		var warning = CertificateLoader.ExpiryWarning( new SigningCertificate( "EntraId", certificate, null, "/x.pem" ), DateTimeOffset.UtcNow );

		Assert.NotNull( warning );
		Assert.Contains( certificate.Thumbprint, warning );
		Assert.Contains( "in 10 days", warning );
	}

	[Fact]
	public void ExpiryWarning_LaterThanThirtyDays_IsNull()
	{
		using var certificate = SelfSigned( DateTimeOffset.UtcNow.AddDays( -1 ), DateTimeOffset.UtcNow.AddDays( 31 ) );
		Assert.Null( CertificateLoader.ExpiryWarning( new SigningCertificate( "EntraId", certificate, null, "/x.pem" ), DateTimeOffset.UtcNow ) );
	}

	[Fact]
	public async Task ProxyService_CertificateExpiringSoon_WarnsAtStart()
	{
		using var certificate = SelfSigned( DateTimeOffset.UtcNow.AddDays( -1 ), DateTimeOffset.UtcNow.AddDays( 5 ) );
		var signing = new SigningCertificate( "EntraId", certificate, null, "/x.pem" );
		var service = new ProxyService(
			new AppSettings { Proxies = [ new Proxy { HybridConnectionString = "x", ListenPort = FreePort() } ] },
			( _, _ ) => new TcpHybridConnectionProvider( FreePort() ),
			() => [ signing ] );

		using var log = LogCapture.Start();
		await service.StartAsync( CancellationToken.None );
		await service.StopAsync( CancellationToken.None );
		service.Dispose();

		Assert.Contains( log.Events, e => e.Level == LogEventLevel.Warning && e.RenderMessage().Contains( certificate.Thumbprint ) );
	}

	[Fact]
	public void CheckConfiguration_CertificateSettings_ReturnsTheCertificate()
	{
		using var certificate = SelfSigned();
		var path = WritePem( certificate, withKey: true );
		File.WriteAllText( Path.Combine( _dir, ConfigurationLocator.OverlayFileName ), $$"""
			{ "AppSettings": {
				"EntraId": { "Method": "Certificate", "TenantId": "{{TenantA}}", "ClientId": "{{ClientId}}", "CertificatePath": {{System.Text.Json.JsonSerializer.Serialize( path )}} },
				"Proxies": [ { "HybridConnectionString": "{{KeylessConnectionString}}", "ListenPort": 41000 } ] } }
			""" );

		var loaded = ServicePlan.CheckConfiguration( new OverlayLocation( _dir, OverlaySource.CommandLine ) );

		Assert.Equal( certificate.Thumbprint, Assert.Single( loaded ).Certificate.Thumbprint );
	}

	// -------------------------------------------------------------------------
	// Helpers
	// -------------------------------------------------------------------------

	private static EntraId CertificateSettings( string tenantId, string? path = null, string? thumbprint = null )
		=> new()
		{
			Method = EntraIdMethod.Certificate,
			TenantId = tenantId,
			ClientId = ClientId,
			CertificatePath = path,
			CertificateThumbprint = thumbprint,
		};

	private static X509Certificate2 SelfSigned( DateTimeOffset? notBefore = null, DateTimeOffset? notAfter = null )
	{
		using var key = RSA.Create( 2048 );
		return new CertificateRequest( "CN=hccp-test", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1 )
			.CreateSelfSigned( notBefore ?? DateTimeOffset.UtcNow.AddMinutes( -5 ), notAfter ?? DateTimeOffset.UtcNow.AddDays( 90 ) );
	}

	private string WritePem( X509Certificate2 certificate, bool withKey )
	{
		var path = Path.Combine( _dir, $"{Guid.NewGuid():N}.pem" );
		var pem = certificate.ExportCertificatePem();
		if( withKey )
		{
			using var key = certificate.GetRSAPrivateKey()!;
			pem += "\n" + key.ExportPkcs8PrivateKeyPem();
		}
		File.WriteAllText( path, pem );
		return path;
	}

	private static IConfiguration Configuration( Dictionary<string, string?> values )
		=> new ConfigurationBuilder().AddInMemoryCollection( values ).Build();

	private static int FreePort()
	{
		var listener = new TcpListener( IPAddress.Loopback, 0 );
		listener.Start();
		var port = ( (IPEndPoint) listener.LocalEndpoint ).Port;
		listener.Stop();
		return port;
	}

	private sealed class NoCredential : TokenCredential
	{
		public override AccessToken GetToken( TokenRequestContext requestContext, CancellationToken cancellationToken )
			=> throw new InvalidOperationException( "Nothing should sign in." );

		public override ValueTask<AccessToken> GetTokenAsync( TokenRequestContext requestContext, CancellationToken cancellationToken )
			=> throw new InvalidOperationException( "Nothing should sign in." );
	}
}
