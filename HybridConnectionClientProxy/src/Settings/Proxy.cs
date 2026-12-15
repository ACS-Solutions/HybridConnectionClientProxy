using System.Net;

namespace HybridConnectionClientProxy.Settings;

public class Proxy
{
	public string? Name { get; set; } // Purely decorative
	public string? HybridConnectionString { get; set; }
	public string? ListenIPAddress { get; set; }
	public int ListenPort { get; set; }

	/// <summary>
	/// How this proxy signs in with Entra ID, replacing <c>AppSettings:EntraId</c> for it: for a hybrid connection
	/// in another tenant (#32). Only for a connection string without a shared access key.
	/// </summary>
	public EntraId? EntraId { get; set; }

	public IPAddress ListenAddress
		=> IPAddress.TryParse( ListenIPAddress, out var ip ) ? ip : IPAddress.Loopback;
}
