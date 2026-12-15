using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

using HybridConnectionClientProxy.Settings;

namespace HybridConnectionClientProxy;

/// <summary>
/// A certificate an Entra ID app signs in with (#32), and where it came from.
/// </summary>
/// <param name="Scope">The settings it was named in: <c>EntraId</c>, or a proxy's own.</param>
/// <param name="StoreLocation">The store it was found in, for a certificate named by thumbprint.</param>
/// <param name="FilePath">The file it was read from, for a certificate named by path.</param>
internal sealed record SigningCertificate( string Scope, X509Certificate2 Certificate, StoreLocation? StoreLocation, string? FilePath )
{
	/// <summary>
	/// The proxy label, for a certificate named in a proxy's own settings; <c>null</c> for <c>AppSettings:EntraId</c>.
	/// </summary>
	public string? Proxy { get; init; }

	public string Source
		=> FilePath ?? $@"{StoreLocation}\My";

	public DateTimeOffset Expires
		=> new( Certificate.NotAfter );
}

/// <summary>
/// Finds and checks the certificate for <see cref="EntraIdMethod.Certificate"/>: by thumbprint in the <c>My</c>
/// store, or from a PEM or PFX file. Anything that would stop it signing in is a configuration error at start,
/// rather than a failure at the first connection.
/// </summary>
internal static class CertificateLoader
{
	/// <summary>
	/// A certificate this close to expiry is warned about, at start and daily.
	/// </summary>
	public static readonly TimeSpan WarnBefore = TimeSpan.FromDays( 30 );

	/// <exception cref="ConfigurationException">The certificate can't be found, read or used.</exception>
	public static SigningCertificate Load( EntraId entraId, string scope, TimeProvider? time = null )
	{
		var signing = !string.IsNullOrWhiteSpace( entraId.CertificateThumbprint )
			? FromStore( entraId.CertificateThumbprint, scope )
			: FromFile( entraId.CertificatePath!, scope );

		Check( signing, time ?? TimeProvider.System );
		return signing;
	}

	/// <summary>
	/// A thumbprint as hex digits only, upper case. Copied from the certificate dialog, it may carry spaces and an
	/// invisible left-to-right mark.
	/// </summary>
	public static string NormaliseThumbprint( string thumbprint )
		=> new string( thumbprint.Where( Uri.IsHexDigit ).ToArray() ).ToUpperInvariant();

	/// <summary>
	/// A warning for a certificate that expires within <see cref="WarnBefore"/>, or <c>null</c>.
	/// </summary>
	public static string? ExpiryWarning( SigningCertificate signing, DateTimeOffset now )
		=> DaysLeftIfExpiringSoon( signing, now ) is not { } days ? null :
			$"{signing.Scope}: certificate {signing.Certificate.Thumbprint} ({signing.Source}) expires on {signing.Expires.UtcDateTime:yyyy-MM-dd HH:mm} UTC, " +
			$"in {days} days. {RenewAdvice}";

	/// <summary>
	/// What to do about a certificate close to expiry.
	/// </summary>
	public const string RenewAdvice = "Make a new one, add its public key to the app registration, then point the configuration at it.";

	/// <summary>
	/// Whole days left, if the certificate expires within <see cref="WarnBefore"/>; otherwise <c>null</c>.
	/// </summary>
	public static int? DaysLeftIfExpiringSoon( SigningCertificate signing, DateTimeOffset now )
	{
		var left = signing.Expires - now;
		return left > WarnBefore ? null : Math.Max( 0, (int) Math.Floor( left.TotalDays ) );
	}

	private static SigningCertificate FromStore( string thumbprint, string scope )
	{
		var normalised = NormaliseThumbprint( thumbprint );
		if( normalised.Length != 40 )
			throw new ConfigurationException(
				$"{scope}: {nameof( EntraId.CertificateThumbprint )} '{thumbprint}' isn't a SHA-1 thumbprint (40 hex digits)."
			);

		foreach( var location in new[] { StoreLocation.LocalMachine, StoreLocation.CurrentUser } )
		{
			X509Store store;
			try
			{
				store = new X509Store( StoreName.My, location );
				store.Open( OpenFlags.ReadOnly | OpenFlags.OpenExistingOnly );
			}
			catch( CryptographicException )
			{
				// Linux has no LocalMachine\My, and a user's store may not exist yet
				continue;
			}

			using( store )
			{
				var found = store.Certificates.Find( X509FindType.FindByThumbprint, normalised, validOnly: false );
				if( found.Count > 0 )
					return new SigningCertificate( scope, found[0], location, null );
			}
		}

		throw new ConfigurationException(
			$"{scope}: no certificate with thumbprint {normalised} in the My (Personal) store of LocalMachine or CurrentUser" +
			$" (looking as {Environment.UserName})."
		);
	}

	private static SigningCertificate FromFile( string path, string scope )
	{
		if( !Path.IsPathFullyQualified( path ) )
			throw new ConfigurationException(
				$"{scope}: {nameof( EntraId.CertificatePath )} '{path}' must be a full path: a service doesn't start in the configuration directory."
			);
		if( !File.Exists( path ) )
			throw new ConfigurationException( $"{scope}: certificate file {path} doesn't exist (looking as {Environment.UserName})." );

		var extension = Path.GetExtension( path ).ToLowerInvariant();
		try
		{
			var certificate = extension is ".pfx" or ".p12"
				// Ephemeral on Windows: don't write the key into the service account's profile
				? X509CertificateLoader.LoadPkcs12FromFile(
					path, null, OperatingSystem.IsWindows() ? X509KeyStorageFlags.EphemeralKeySet : X509KeyStorageFlags.DefaultKeySet )
				: X509Certificate2.CreateFromPemFile( path );
			return new SigningCertificate( scope, certificate, null, path );
		}
		catch( Exception ex ) when( ex is CryptographicException or ArgumentException or IOException or UnauthorizedAccessException )
		{
			throw new ConfigurationException(
				$"{scope}: can't read the certificate in {path}: it must be a PEM file holding the certificate and its unencrypted " +
				$"private key, or a PFX file without a password ({SecretRedactor.Describe( ex )})."
			);
		}
	}

	private static void Check( SigningCertificate signing, TimeProvider time )
	{
		var certificate = signing.Certificate;
		var described = $"{signing.Scope}: certificate {certificate.Thumbprint} ({signing.Source})";
		var now = time.GetUtcNow();

		if( now < new DateTimeOffset( certificate.NotBefore ) )
			throw new ConfigurationException( $"{described} isn't valid until {certificate.NotBefore.ToUniversalTime():yyyy-MM-dd HH:mm} UTC." );
		if( now >= new DateTimeOffset( certificate.NotAfter ) )
			throw new ConfigurationException( $"{described} expired on {certificate.NotAfter.ToUniversalTime():yyyy-MM-dd HH:mm} UTC." );
		if( !certificate.HasPrivateKey )
			throw new ConfigurationException( $"{described} has no private key." );

		RSA? key;
		try
		{
			key = certificate.GetRSAPrivateKey();
		}
		catch( CryptographicException ex )
		{
			throw new ConfigurationException(
				$"{described}: its private key can't be read as {Environment.UserName} ({SecretRedactor.Describe( ex )}). " +
				@"Grant that account read access to the key; for a certificate in LocalMachine\My, install does this for the service account."
			);
		}

		if( key is null )
			throw new ConfigurationException( $"{described} isn't an RSA certificate, which Entra ID app credentials need." );
		key.Dispose();
	}
}
