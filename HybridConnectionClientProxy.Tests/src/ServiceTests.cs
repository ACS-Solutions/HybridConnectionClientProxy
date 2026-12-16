using System.Net;
using System.Net.Sockets;

using HybridConnectionClientProxy.Service;
using HybridConnectionClientProxy.Settings;

using Xunit;

namespace HybridConnectionClientProxy.Tests;

/// <summary>
/// Running as a Windows service or systemd user unit (#29): the parts that don't need a service manager.
/// </summary>
public class ServiceCommandTests
{
	[Theory]
	[InlineData( "install" )]
	[InlineData( "uninstall" )]
	[InlineData( "status" )]
	public void IsServiceVerb_Verbs_AreRecognised( string verb )
		=> Assert.True( ServiceCommand.IsServiceVerb( [ verb, "--name", "x" ] ) );

	[Theory]
	[InlineData()]
	[InlineData( "--config", "/etc/hccp" )]
	[InlineData( "--AppSettings:Proxies:0:ListenPort=1" )]
	[InlineData( "Install" )]
	public void IsServiceVerb_OrdinaryCommandLines_AreNot( params string[] args )
		=> Assert.False( ServiceCommand.IsServiceVerb( args ) );

	[Fact]
	public void Parse_InstallWithOptions_ReadsThem()
	{
		var request = ServiceCommand.Parse( [ "install", "--name", "relay", "--config=/srv/hccp", "--account", @"CONTOSO\svc$" ], windows: true );

		Assert.Equal( new ServiceRequest( ServiceVerb.Install, "relay", "/srv/hccp", @"CONTOSO\svc$", false ), request );
	}

	[Fact]
	public void Parse_NoName_UsesThePlatformDefault()
	{
		Assert.Equal( "HybridConnectionClientProxy", ServiceCommand.Parse( [ "status" ], windows: true ).Name );
		Assert.Equal( "hybridconnectionclientproxy", ServiceCommand.Parse( [ "status" ], windows: false ).Name );
	}

	[Fact]
	public void Parse_ElevatedSwitch_IsRecognised()
		=> Assert.True( ServiceCommand.Parse( [ "uninstall", "--elevated" ], windows: true ).Elevated );

	[Fact]
	public void Parse_UnitNameWithSuffix_DropsIt()
		=> Assert.Equal( "relay", ServiceCommand.Parse( [ "status", "--name", "relay.service" ], windows: false ).Name );

	[Theory]
	[InlineData( "install", "--account", "bob" )]          // Linux: a user unit runs as its installer
	[InlineData( "status", "--config", "/x" )]             // config is for install only
	[InlineData( "install", "--bogus", "x" )]
	[InlineData( "install", "stray" )]
	[InlineData( "install", "--name" )]                    // no value
	[InlineData( "install", "--name", "bad name" )]
	[InlineData( "install", "--name", "tmpl@" )]
	public void Parse_InvalidLinuxCommandLines_AreConfigurationErrors( params string[] args )
		=> Assert.Throws<ConfigurationException>( () => ServiceCommand.Parse( args, windows: false ) );

	[Theory]
	[InlineData( "install", "--name", @"a\b" )]
	[InlineData( "install", "--name", "a/b" )]
	public void Parse_InvalidWindowsNames_AreConfigurationErrors( params string[] args )
		=> Assert.Throws<ConfigurationException>( () => ServiceCommand.Parse( args, windows: true ) );
}

public class SystemdUnitTests
{
	private static readonly ServicePlan Plan = new(
		"/home/me/.local/lib/hccp/HybridConnectionClientProxy", [], "/home/me/.local/lib/hccp/HybridConnectionClientProxy", "/home/me/.config/hccp" );

	[Fact]
	public void RenderUnit_HasTheRestartPolicyAndConfigDirectory()
	{
		var unit = SystemdUserServiceManager.RenderUnit( "hybridconnectionclientproxy", Plan );

		Assert.Contains( "\nType=notify\n", unit );
		Assert.Contains( "\nExecStart=/home/me/.local/lib/hccp/HybridConnectionClientProxy\n", unit );
		Assert.Contains( "\nWorkingDirectory=/home/me/.local/lib/hccp\n", unit );
		Assert.Contains( "\nEnvironment=\"HCCP_CONFIG_DIR=/home/me/.config/hccp\"\n", unit );
		Assert.Contains( "\nRestart=on-failure\n", unit );
		Assert.Contains( "\nRestartSec=15\n", unit );
		Assert.Contains( "\nRestartPreventExitStatus=2\n", unit );
		Assert.Contains( "\nStartLimitIntervalSec=600\n", unit );
		Assert.Contains( "\nStartLimitBurst=5\n", unit );
		Assert.Contains( "\nTimeoutStopSec=30\n", unit );
		Assert.Contains( "\nWantedBy=default.target\n", unit );
		Assert.DoesNotContain( "\r", unit );
	}

	[Fact]
	public void RenderUnit_UnderDotnet_RunsTheAssembly()
	{
		var plan = new ServicePlan( "/usr/bin/dotnet", [ "/opt/hccp/HybridConnectionClientProxy.dll" ], "/opt/hccp/HybridConnectionClientProxy.dll", "/opt/hccp/config" );

		var unit = SystemdUserServiceManager.RenderUnit( "x", plan );

		Assert.Contains( "\nExecStart=/usr/bin/dotnet /opt/hccp/HybridConnectionClientProxy.dll\n", unit );
		Assert.Contains( "\nWorkingDirectory=/opt/hccp\n", unit );
	}

	[Theory]
	[InlineData( "/plain/path", "/plain/path" )]
	[InlineData( "/with space/x", "\"/with space/x\"" )]
	[InlineData( "/100%/x", "/100%%/x" )]
	[InlineData( "/$HOME/x", "/$$HOME/x" )]
	[InlineData( "/a \"q\"/x", "\"/a \\\"q\\\"/x\"" )]
	[InlineData( "/back\\slash", "\"/back\\\\slash\"" )]
	public void QuoteExecArgument_EscapesForSystemd( string argument, string expected )
		=> Assert.Equal( expected, SystemdUserServiceManager.QuoteExecArgument( argument ) );

	[Fact]
	public void RenderUnit_EscapesSpecifiersInPaths()
	{
		var plan = new ServicePlan( "/opt/50%/hccp", [], "/opt/50%/hccp", "/etc/50% off" );

		var unit = SystemdUserServiceManager.RenderUnit( "x", plan );

		Assert.Contains( "\nExecStart=/opt/50%%/hccp\n", unit );
		Assert.Contains( "\nWorkingDirectory=/opt/50%%\n", unit );
		Assert.Contains( "\nEnvironment=\"HCCP_CONFIG_DIR=/etc/50%% off\"\n", unit );
	}

	[Fact]
	public void UnitPath_FollowsXdgConfigHome()
	{
		Assert.Equal( "/x/systemd/user/a.service", SystemdUserServiceManager.UnitPath( "a", xdgConfigHome: "/x", home: "/home/me" ) );
		Assert.Equal( "/home/me/.config/systemd/user/a.service", SystemdUserServiceManager.UnitPath( "a", xdgConfigHome: "", home: "/home/me" ) );
	}
}

public class ServiceAccountTests
{
	[Theory]
	[InlineData( null, "Virtual", @"NT SERVICE\Relay" )]
	[InlineData( "", "Virtual", @"NT SERVICE\Relay" )]
	[InlineData( @"NT SERVICE\relay", "Virtual", @"NT SERVICE\Relay" )]
	[InlineData( "LocalService", "LocalService", @"NT AUTHORITY\LocalService" )]
	[InlineData( @"nt authority\localservice", "LocalService", @"NT AUTHORITY\LocalService" )]
	[InlineData( "NetworkService", "NetworkService", @"NT AUTHORITY\NetworkService" )]
	[InlineData( @"CONTOSO\relay$", "GroupManaged", @"CONTOSO\relay$" )]
	[InlineData( "bob", "User", @".\bob" )]
	[InlineData( @".\bob", "User", @".\bob" )]
	[InlineData( @"CONTOSO\bob", "User", @"CONTOSO\bob" )]
	[InlineData( "bob@contoso.com", "User", "bob@contoso.com" )]
	public void Parse_Accounts( string? account, string kind, string startName )
	{
		var parsed = ServiceAccount.Parse( account, "Relay" );

		Assert.Equal( kind, parsed.Kind.ToString() );
		Assert.Equal( startName, parsed.StartName );
	}

	[Fact]
	public void Parse_OnlyANamedUserNeedsAPassword_AndUsersAndGmsasNeedTheLogonRight()
	{
		Assert.True( ServiceAccount.Parse( "bob", "x" ).NeedsPassword );
		Assert.False( ServiceAccount.Parse( @"CONTOSO\relay$", "x" ).NeedsPassword );
		Assert.False( ServiceAccount.Parse( null, "x" ).NeedsPassword );

		Assert.True( ServiceAccount.Parse( "bob", "x" ).NeedsLogonRight );
		Assert.True( ServiceAccount.Parse( @"CONTOSO\relay$", "x" ).NeedsLogonRight );
		Assert.False( ServiceAccount.Parse( null, "x" ).NeedsLogonRight );
		Assert.False( ServiceAccount.Parse( "LocalService", "x" ).NeedsLogonRight );
	}

	[Theory]
	[InlineData( "LocalSystem" )]
	[InlineData( "system" )]
	[InlineData( @"NT AUTHORITY\SYSTEM" )]
	[InlineData( @".\LocalSystem" )]
	[InlineData( @"NT SERVICE\SomethingElse" )]
	[InlineData( "relay$" )]
	public void Parse_RefusedAccounts_AreConfigurationErrors( string account )
		=> Assert.Throws<ConfigurationException>( () => ServiceAccount.Parse( account, "Relay" ) );
}

public class WindowsCommandLineTests
{
	[Theory]
	[InlineData( "plain", "plain" )]
	[InlineData( "", "\"\"" )]
	[InlineData( @"C:\Program Files\x.exe", "\"C:\\Program Files\\x.exe\"" )]
	[InlineData( @"C:\dir with space\", "\"C:\\dir with space\\\\\"" )]
	[InlineData( "say \"hi\"", "\"say \\\"hi\\\"\"" )]
	[InlineData( @"C:\no\spaces\", @"C:\no\spaces\" )]
	public void Quote_FollowsCommandLineToArgvRules( string argument, string expected )
		=> Assert.Equal( expected, WindowsCommandLine.Quote( argument ) );
}

public class ServicePlanTests
{
	[Fact]
	public void CheckConfiguration_ValidSettings_Passes()
	{
		using var dir = new TempConfigDirectory(
			"""{ "AppSettings": { "Proxies": [ { "HybridConnectionString": "Endpoint=sb://ns.servicebus.windows.net/;SharedAccessKeyName=my-rule;SharedAccessKey=ZHVtbXk=;EntityPath=e", "ListenPort": 41000 } ] } }"""
		);

		ServicePlan.CheckConfiguration( new OverlayLocation( dir.Path, OverlaySource.CommandLine ) );
	}

	[Fact]
	public void CheckConfiguration_NoProxies_IsAConfigurationErrorNamingTheFile()
	{
		using var dir = new TempConfigDirectory( """{ "AppSettings": { "Proxies": [] } }""" );

		var ex = Assert.Throws<ConfigurationException>( () =>
			ServicePlan.CheckConfiguration( new OverlayLocation( dir.Path, OverlaySource.CommandLine ) ) );

		Assert.Contains( ConfigurationLocator.OverlayFileName, ex.Message );
	}

	[Fact]
	public void CheckConfiguration_InvalidLoggingSettings_IsAConfigurationError()
	{
		// An override in the numbered form used before v1.2.0: entry 2 has no Name now that the defaults are named
		using var dir = new TempConfigDirectory(
			"""{ "Serilog": { "WriteTo": [ {}, {}, { "Args": { "path": "C:\\logs\\hccp-.log" } } ] }, "AppSettings": { "Proxies": [ { "HybridConnectionString": "Endpoint=sb://ns.servicebus.windows.net/;SharedAccessKeyName=my-rule;SharedAccessKey=ZHVtbXk=;EntityPath=e", "ListenPort": 41000 } ] } }"""
		);

		var ex = Assert.Throws<ConfigurationException>( () =>
			ServicePlan.CheckConfiguration( new OverlayLocation( dir.Path, OverlaySource.CommandLine ) ) );

		Assert.Contains( "Serilog", ex.Message );
		Assert.Contains( ConfigurationLocator.OverlayFileName, ex.Message );
	}

	[Fact]
	public void CheckConfiguration_IgnoresThisShellsEnvironment()
	{
		// The service won't see the installing user's environment variables, so install mustn't count them
		using var dir = new TempConfigDirectory( """{ "AppSettings": { "Proxies": [] } }""" );
		Environment.SetEnvironmentVariable( "AppSettings__Proxies__0__ListenPort", "41001" );
		try
		{
			Assert.Throws<ConfigurationException>( () =>
				ServicePlan.CheckConfiguration( new OverlayLocation( dir.Path, OverlaySource.CommandLine ) ) );
		}
		finally
		{
			Environment.SetEnvironmentVariable( "AppSettings__Proxies__0__ListenPort", null );
		}
	}

	[Fact]
	public void Create_MissingConfigDirectory_IsAConfigurationError()
	{
		var missing = Path.Combine( Path.GetTempPath(), $"hccp-missing-{Guid.NewGuid():N}" );

		var ex = Assert.Throws<ConfigurationException>( () =>
			ServicePlan.Create( new ServiceRequest( ServiceVerb.Install, "x", missing, null, false ) ) );

		Assert.Contains( "does not exist", ex.Message );
	}

	private sealed class TempConfigDirectory : IDisposable
	{
		public TempConfigDirectory( string settingsJson )
		{
			Path = System.IO.Path.Combine( System.IO.Path.GetTempPath(), $"hccp-test-{Guid.NewGuid():N}" );
			Directory.CreateDirectory( Path );
			File.WriteAllText( System.IO.Path.Combine( Path, ConfigurationLocator.OverlayFileName ), settingsJson );
		}

		public string Path { get; }

		public void Dispose()
			=> Directory.Delete( Path, recursive: true );
	}
}

public class ProxyServiceTests
{
	[Fact]
	public async Task StartAndStop_ListensThenStops()
	{
		var port = FreePort();
		var service = new ProxyService(
			new AppSettings { Proxies = [ new Proxy { Name = "t", HybridConnectionString = "x", ListenPort = port } ] },
			( _, _ ) => new TcpHybridConnectionProvider( FreePort() ) );

		await service.StartAsync( CancellationToken.None );
		Assert.Equal( port, Assert.Single( service.Host!.ListenEndpoints ).Port );

		await service.StopAsync( CancellationToken.None );
		using var late = new TcpClient();
		await Assert.ThrowsAnyAsync<SocketException>( () => late.ConnectAsync( IPAddress.Loopback, port, TestContext.Current.CancellationToken ).AsTask() );
		Assert.False( service.AcceptLoopFailed.IsCompleted );
	}

	[Fact]
	public async Task Start_InvalidConfiguration_Throws()
	{
		var service = new ProxyService( new AppSettings(), ( _, _ ) => throw new InvalidOperationException( "not reached" ) );

		await Assert.ThrowsAsync<ConfigurationException>( () => service.StartAsync( CancellationToken.None ) );
		await service.StopAsync( CancellationToken.None ); // nothing to stop
	}

	private static int FreePort()
	{
		var listener = new TcpListener( IPAddress.Loopback, 0 );
		listener.Start();
		var port = ( (IPEndPoint) listener.LocalEndpoint ).Port;
		listener.Stop();
		return port;
	}
}
