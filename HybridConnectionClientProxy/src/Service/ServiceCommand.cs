using System.Text.RegularExpressions;

namespace HybridConnectionClientProxy.Service;

internal enum ServiceVerb
{
	Install,
	Uninstall,
	Status,
}

/// <summary>
/// A parsed <c>install</c>, <c>uninstall</c> or <c>status</c> command line (#29).
/// </summary>
/// <param name="Name">The Windows service or systemd unit name (without <c>.service</c>).</param>
/// <param name="ConfigDirectory">The configuration directory the service is to use (install only); <c>null</c> for the default.</param>
/// <param name="Account">The Windows account the service runs as (Windows install only); <c>null</c> for the default.</param>
/// <param name="Elevated">Set by the elevated copy that <c>install</c> or <c>uninstall</c> starts on Windows; not for people.</param>
internal sealed record ServiceRequest( ServiceVerb Verb, string Name, string? ConfigDirectory, string? Account, bool Elevated );

internal static partial class ServiceCommand
{
	public const string NameSwitch = "--name";
	public const string AccountSwitch = "--account";
	public const string ElevatedSwitch = "--elevated";

	/// <summary>
	/// The default Windows service name; Windows shows it as is.
	/// </summary>
	public const string DefaultWindowsName = AppInfo.Name;

	/// <summary>
	/// The default systemd unit name, as in the README's sample unit. Lower case, as unit names usually are, and not
	/// <c>hccp</c>, so that it doesn't collide with the unit cody's own installer writes.
	/// </summary>
	public const string DefaultLinuxName = "hybridconnectionclientproxy";

	public static string DefaultName
		=> OperatingSystem.IsWindows() ? DefaultWindowsName : DefaultLinuxName;

	public static bool IsServiceVerb( IReadOnlyList<string> args )
		=> args.Count > 0 && TryParseVerb( args[0], out _ );

	/// <exception cref="ConfigurationException">The command line is invalid.</exception>
	public static ServiceRequest Parse( IReadOnlyList<string> args, bool windows )
	{
		if( args.Count == 0 || !TryParseVerb( args[0], out var verb ) )
			throw new ConfigurationException( "Expected install, uninstall or status." );

		string? name = null, configDirectory = null, account = null;
		var elevated = false;

		for( int i = 1; i < args.Count; i++ )
		{
			var arg = args[i];
			if( arg == ElevatedSwitch )
			{
				elevated = true;
				continue;
			}

			var (option, value) = SplitOption( arg, args, ref i );
			switch( option )
			{
				case NameSwitch:
					name = value;
					break;
				case ConfigurationLocator.ConfigDirectorySwitch when verb == ServiceVerb.Install:
					configDirectory = value;
					break;
				case AccountSwitch when verb == ServiceVerb.Install && windows:
					account = value;
					break;
				case AccountSwitch when verb == ServiceVerb.Install:
					throw new ConfigurationException( $"{AccountSwitch} is for Windows only: a systemd user unit runs as the user who installs it." );
				default:
					throw new ConfigurationException( $"{arg} is not an option of {Describe( verb )}. See --help." );
			}
		}

		name = ValidateName( name ?? ( windows ? DefaultWindowsName : DefaultLinuxName ), windows );
		return new ServiceRequest( verb, name, configDirectory, account, elevated );
	}

	internal static string ValidateName( string name, bool windows )
	{
		if( windows )
		{
			if( name.Length is 0 or > 256 || name.IndexOfAny( [ '/', '\\' ] ) >= 0 || name.Any( char.IsControl ) )
				throw new ConfigurationException( $"'{name}' can't be a Windows service name: 1 to 256 characters, without / or \\." );
			return name;
		}

		if( name.EndsWith( ".service", StringComparison.Ordinal ) )
			name = name[..^".service".Length];

		if( !UnitName().IsMatch( name ) )
			throw new ConfigurationException( $"'{name}' can't be a systemd unit name: use letters, digits, '-', '_', '.' and ':'." );
		return name;
	}

	public static string Describe( ServiceVerb verb )
		=> verb.ToString().ToLowerInvariant();

	private static bool TryParseVerb( string arg, out ServiceVerb verb )
	{
		switch( arg )
		{
			case "install":
				verb = ServiceVerb.Install;
				return true;
			case "uninstall":
				verb = ServiceVerb.Uninstall;
				return true;
			case "status":
				verb = ServiceVerb.Status;
				return true;
			default:
				verb = default;
				return false;
		}
	}

	/// <summary>
	/// <c>--option value</c> or <c>--option=value</c>.
	/// </summary>
	private static (string Option, string Value) SplitOption( string arg, IReadOnlyList<string> args, ref int i )
	{
		var equals = arg.IndexOf( '=' );
		if( arg.StartsWith( "--", StringComparison.Ordinal ) && equals > 2 )
			return (arg[..equals], arg[( equals + 1 )..]);

		if( !arg.StartsWith( "--", StringComparison.Ordinal ) )
			throw new ConfigurationException( $"Unexpected argument '{arg}'. See --help." );

		if( i + 1 >= args.Count || string.IsNullOrWhiteSpace( args[i + 1] ) )
			throw new ConfigurationException( $"{arg} needs a value." );

		return (arg, args[++i]);
	}

	// systemd allows these characters in unit names; '@' (templates) is left out on purpose
	[GeneratedRegex( @"^[A-Za-z0-9:_.\-]{1,200}$" )]
	private static partial Regex UnitName();
}
