using System.Text;

namespace HybridConnectionClientProxy.Service;

internal enum ServiceAccountKind
{
	/// <summary>The service's own virtual account, <c>NT SERVICE\&lt;name&gt;</c>: no password, least privilege.</summary>
	Virtual,
	LocalService,
	NetworkService,
	/// <summary>A group managed service account, <c>DOMAIN\name$</c>: no password.</summary>
	GroupManaged,
	/// <summary>A named user, whose password is prompted for.</summary>
	User,
}

/// <summary>
/// The Windows account a service runs as (#29), from <c>--account</c>.
/// </summary>
/// <param name="StartName">The name the service-control manager is given.</param>
internal sealed record ServiceAccount( ServiceAccountKind Kind, string StartName )
{
	public bool NeedsPassword
		=> Kind == ServiceAccountKind.User;

	/// <summary>
	/// The service-control manager grants "Log on as a service" itself only to virtual and built-in accounts.
	/// </summary>
	public bool NeedsLogonRight
		=> Kind is ServiceAccountKind.User or ServiceAccountKind.GroupManaged;

	/// <exception cref="ConfigurationException"><paramref name="account"/> is refused or malformed.</exception>
	public static ServiceAccount Parse( string? account, string serviceName )
	{
		var virtualAccount = new ServiceAccount( ServiceAccountKind.Virtual, $@"NT SERVICE\{serviceName}" );
		if( string.IsNullOrWhiteSpace( account ) )
			return virtualAccount;

		account = account.Trim();
		var bare = StripLocalPrefix( account );

		if( Is( bare, "LocalSystem", "System", @"NT AUTHORITY\SYSTEM" ) )
			throw new ConfigurationException(
				"LocalSystem is refused: it has far more privilege than a TCP proxy needs. " +
				$"Leave {ServiceCommand.AccountSwitch} out for the service's own virtual account, or use LocalService."
			);

		if( Is( bare, "LocalService", @"NT AUTHORITY\LocalService" ) )
			return new ServiceAccount( ServiceAccountKind.LocalService, @"NT AUTHORITY\LocalService" );

		if( Is( bare, "NetworkService", @"NT AUTHORITY\NetworkService" ) )
			return new ServiceAccount( ServiceAccountKind.NetworkService, @"NT AUTHORITY\NetworkService" );

		if( bare.StartsWith( @"NT SERVICE\", StringComparison.OrdinalIgnoreCase ) )
		{
			if( !string.Equals( bare, virtualAccount.StartName, StringComparison.OrdinalIgnoreCase ) )
				throw new ConfigurationException( $"A virtual account belongs to its own service: this service's is {virtualAccount.StartName}." );
			return virtualAccount;
		}

		if( bare.EndsWith( '$' ) )
		{
			if( !account.Contains( '\\' ) )
				throw new ConfigurationException( $"Give a group managed service account with its domain: DOMAIN\\{account}." );
			return new ServiceAccount( ServiceAccountKind.GroupManaged, account );
		}

		if( account.Any( char.IsControl ) || account.Length > 256 )
			throw new ConfigurationException( $"'{account}' isn't a usable account name." );

		// A bare user name is a local account
		var startName = account.Contains( '\\' ) || account.Contains( '@' ) ? account : $@".\{account}";
		return new ServiceAccount( ServiceAccountKind.User, startName );
	}

	private static string StripLocalPrefix( string account )
		=> account.StartsWith( @".\", StringComparison.Ordinal ) ? account[2..] : account;

	private static bool Is( string value, params string[] names )
		=> names.Any( name => string.Equals( value, name, StringComparison.OrdinalIgnoreCase ) );
}

/// <summary>
/// Windows command-line quoting, as <c>CommandLineToArgvW</c> and the service-control manager parse it.
/// </summary>
internal static class WindowsCommandLine
{
	public static string Join( IEnumerable<string> arguments )
		=> string.Join( ' ', arguments.Select( Quote ) );

	public static string Quote( string argument )
	{
		if( argument.Length > 0 && !argument.Any( c => char.IsWhiteSpace( c ) || c == '"' ) )
			return argument;

		var builder = new StringBuilder( "\"" );
		var backslashes = 0;
		foreach( var c in argument )
		{
			if( c == '\\' )
			{
				backslashes++;
				continue;
			}

			// Backslashes are literal unless they precede a quote, when each must be doubled
			builder.Append( '\\', c == '"' ? backslashes * 2 + 1 : backslashes );
			builder.Append( c );
			backslashes = 0;
		}

		// ...or the closing quote
		builder.Append( '\\', backslashes * 2 );
		return builder.Append( '"' ).ToString();
	}
}
