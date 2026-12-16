namespace HybridConnectionClientProxy.Settings;

/// <summary>
/// How the proxy signs in to Azure Relay with Microsoft Entra ID, for proxies whose
/// <see cref="Proxy.HybridConnectionString"/> carries no shared access key. Set once in <c>AppSettings:EntraId</c>
/// for every such proxy, or on a proxy of its own (<see cref="Proxy.EntraId"/>), which replaces it for that proxy:
/// how proxies in different tenants sign in.
/// </summary>
public class EntraId
{
	public const string Section = "EntraId";

	public EntraIdMethod? Method { get; set; }

	/// <summary>
	/// The directory (tenant) id. Certificate, workload identity and Azure CLI; workload identity defaults to
	/// <c>AZURE_TENANT_ID</c>.
	/// </summary>
	public string? TenantId { get; set; }

	/// <summary>
	/// The application (client) id: the app registration a certificate signs in as, a user-assigned managed
	/// identity's, or the identity a workload identity signs in as (defaults to <c>AZURE_CLIENT_ID</c>). Leave out
	/// for a system-assigned managed identity.
	/// </summary>
	public string? ClientId { get; set; }

	/// <summary>
	/// Workload identity only: the file holding the federated token (defaults to <c>AZURE_FEDERATED_TOKEN_FILE</c>).
	/// </summary>
	public string? TokenFile { get; set; }

	/// <summary>
	/// Certificate only: the SHA-1 thumbprint of a certificate in the <c>My</c> (Personal) store, looked up in
	/// <c>LocalMachine</c> and then <c>CurrentUser</c>. The Windows choice. Not with <see cref="CertificatePath"/>.
	/// </summary>
	public string? CertificateThumbprint { get; set; }

	/// <summary>
	/// Certificate only: the full path of a PEM file holding the certificate and its unencrypted private key, or of
	/// a PFX file without a password. The Linux choice. Not with <see cref="CertificateThumbprint"/>.
	/// </summary>
	public string? CertificatePath { get; set; }

	/// <summary>
	/// Identifies settings that sign in the same way, so that proxies sharing them share one credential and token.
	/// </summary>
	internal string CredentialKey
		=> string.Join( '\n',
			Method,
			TenantId?.Trim().ToLowerInvariant(),
			ClientId?.Trim().ToLowerInvariant(),
			TokenFile,
			CertificateThumbprint is null ? null : CertificateLoader.NormaliseThumbprint( CertificateThumbprint ),
			CertificatePath );
}

public enum EntraIdMethod
{
	/// <summary>An Azure managed identity: system-assigned, or user-assigned when <see cref="EntraId.ClientId"/> is set.</summary>
	ManagedIdentity,

	/// <summary>A federated token read from a file and exchanged for an Entra token (Kubernetes, or an OIDC issuer of your own).</summary>
	WorkloadIdentity,

	/// <summary>The account the Azure CLI is signed in as (<c>az login</c>, or <c>azure/login</c> in GitHub Actions).</summary>
	AzureCli,

	/// <summary>An app registration, signed in with a certificate on this machine (#32): for machines outside Azure.</summary>
	Certificate,
}
