# Hybrid Connection Client Proxy
*Provides the client side of a TCP relay via Azure Service Bus*

[Azure Hybrid Connections](https://learn.microsoft.com/en-us/azure/app-service/app-service-hybrid-connections) is a neat way to access TCP services on-prem or otherwise not exposed directly on the Internet. 

If you run your code on-prem, you can usually connect directly to your on-prem resources (e.g. database or web servers). If you move to Azure Web App, Hybrid Connections allow you to still connect to your on-prem resources. But what if you're a developer working from home, or you want to run that sweet firewall busting magic from elsewhere, like a container in AWS? Well, the official line is you're fresh out of luck.

## How does it work in Azure then?

Under the hood, Microsoft implement the client-side (running in your Azure Web App) of the Hybrid Connections by loading a process called workerforwarder.exe under the active website in IIS. You can see it in the Process Explorer in [Kudu](https://\<yoursite\>.scm.azurewebsites.net/ProcessExplorer) and if you look around the DebugConsole you'll see the binaries in `C:\Program Files\PortBridge`. It's a bit old and its configuration comes from an environment variable called `WEBSITE_RELAYS` whose contents are Base64-encoded XML. It's written in old-school .NET Framework 4.7. The clumsy configuration alone means it's not really usable as-is in your dev or production environment.

## Enter the Hybrid Connection Client Proxy
*Connect to on-prem resources from anywhere.*

Hybrid Connection Client Proxy is 
- Written as a console app in .NET 10
- Uses the official Microsoft.Azure.Relay to provide the Service Bus connections and implement the Hybrid Connection protocol
- Configured from JSON files, environment variables or the command line (and UserSecrets for development)
- Runs on Windows and Linux, interactively or as a service: it installs itself as a Windows service or a systemd
  user unit, and restarts itself after a fault
- Signs in with a shared access key, or with Entra ID (a managed identity, or a certificate on a machine outside
  Azure), so no key need be stored at all

It listens on one or more local TCP ports and tunnels each accepted connection through Azure Relay to the
on-prem endpoint registered behind the hybrid connection.

## Quick start

1. **Download** the [latest release](https://github.com/ACS-Solutions/HybridConnectionClientProxy/releases/latest)
   for your platform and extract it into a folder of its own (details [below](#installing-a-release)). On Windows,
   not under your profile or `%TEMP%`: a service shouldn't run from there.
   - Windows: `HybridConnectionClientProxy-<version>-win-x64.zip`, which needs nothing else.
   - Linux: `HybridConnectionClientProxy-<version>-linux-x64.tar.gz`, which needs the .NET 10 runtime.

2. **Set it up** with the [setup script](#setting-up-with-the-script). It signs you in to Azure and lets you choose
   hybrid connections and local ports. It then makes this machine an app registration and a certificate that can
   use only those hybrid connections, writes the configuration and installs the service:

   ```powershell
   # Windows: in PowerShell 7, run as administrator
   Get-ChildItem "C:\Program Files\HybridConnectionClientProxy" | Unblock-File
   & "C:\Program Files\HybridConnectionClientProxy\Setup-HybridConnectionClientProxy.ps1"
   ```

   ```sh
   # Linux: in PowerShell 7, as the user the service is for; -UseDeviceAuthentication without a browser
   pwsh ~/.local/lib/hybridconnectionclientproxy/Setup-HybridConnectionClientProxy.ps1 -UseDeviceAuthentication
   ```

   **Or set it up by hand**, which suits a shared access key, or an identity the script doesn't make:

   a. **Configure** your proxies in `appsettings.<MachineName>.json` (the computer's name, e.g.
   `appsettings.MYLAPTOP.json`) in a configuration folder:

   ```json
   { "AppSettings": { "Proxies": [
       { "Name": "sql-dev", "ListenPort": 14331,
         "HybridConnectionString": "Endpoint=sb://<namespace>.servicebus.windows.net/;SharedAccessKeyName=<rule>;SharedAccessKey=<key>;EntityPath=<hybrid connection>" } ] } }
   ```

   Leave out `SharedAccessKeyName` and `SharedAccessKey` to [sign in with Entra ID](#entra-id-sign-in-instead-of-a-key)
   instead of a key.

   b. **Install** it as a service, which starts it and starts it again after a reboot or a fault:

   ```powershell
   # Windows: asks for elevation through the UAC prompt
   & "C:\Program Files\HybridConnectionClientProxy\HybridConnectionClientProxy.exe" install --config C:\ProgramData\HybridConnectionClientProxy
   ```

   ```sh
   # Linux: a systemd user unit, run as you, no sudo
   ~/.local/lib/hybridconnectionclientproxy/HybridConnectionClientProxy install --config ~/.config/hybridconnectionclientproxy
   ```

   `install` checks the configuration first and refuses one the service couldn't start with.

3. **Connect** your client to the local port: `localhost:14331` in the example. `status` shows how the service is
   doing, and `uninstall` removes it ([more](#as-a-service-install-uninstall-status)).

To try it without installing anything, run the program with `--config <folder>` and no command: it runs in the
console until you press a key.

## Installing a release

Each [release](https://github.com/ACS-Solutions/HybridConnectionClientProxy/releases) has:

| Asset | Contents | Needs |
|---|---|---|
| `HybridConnectionClientProxy-<version>-linux-x64.tar.gz` | `HybridConnectionClientProxy` (single file, framework-dependent), `appsettings.json`, `Setup-HybridConnectionClientProxy.ps1`, `README.md`, `LICENSE.txt` | .NET 10 runtime (`Microsoft.NETCore.App` 10.0.x; on Ubuntu `apt install dotnet-runtime-10.0`) |
| `HybridConnectionClientProxy-<version>-win-x64.zip` | `HybridConnectionClientProxy.exe` (single file, self-contained), `appsettings.json`, `appsettings.Windows.json`, `Setup-HybridConnectionClientProxy.ps1`, `README.md`, `LICENSE.txt` | nothing |
| `SHA256SUMS` | SHA-256 of both archives, in `sha256sum` format | |

The archives have no top-level directory; extract them into the directory you want to run from.

### Verifying a download

Check the checksum and the build provenance attestation, which proves the file was built by this repository's
release workflow from the tagged commit:

```sh
VERSION=1.0.0
gh release download "v$VERSION" -R ACS-Solutions/HybridConnectionClientProxy
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify "HybridConnectionClientProxy-$VERSION-linux-x64.tar.gz" -R ACS-Solutions/HybridConnectionClientProxy
```

Then, for example:

```sh
mkdir -p ~/.local/lib/hybridconnectionclientproxy
tar -xzf "HybridConnectionClientProxy-$VERSION-linux-x64.tar.gz" -C ~/.local/lib/hybridconnectionclientproxy
~/.local/lib/hybridconnectionclientproxy/HybridConnectionClientProxy --version
```

## Setting up with the script

`Setup-HybridConnectionClientProxy.ps1`, beside the program in each release, sets the proxy up to
[sign in with a certificate](#a-certificate-on-a-machine-outside-azure) in one interactive run. You sign in as
yourself, to pass MFA and use roles you've activated in PIM; the service then signs in with the certificate, never
as you. The script never creates or reads a shared access key.

**What it needs:**

- PowerShell 7.4 or later, and the `Az.Accounts` and `Az.Resources` modules (it offers to install them for you).
- An account that can register applications in the tenant (any member can, unless the tenant has turned that off;
  then the Application Developer role), and Owner, User Access Administrator or Role Based Access Control
  Administrator on the hybrid connections, or above them. It checks the role rights before it creates anything, and
  stops with the reason if they're missing.
- On Windows, an elevated session: it makes the certificate in `LocalMachine\My` and installs the service. If
  Windows blocks the script as downloaded from the internet, [verify the download](#verifying-a-download) and run
  `Unblock-File` on the folder's files.
- On Linux, the user the service is for, not root: the service is that user's systemd user unit.

**What it does:**

1. Signs you in (`-UseDeviceAuthentication` for a machine without a browser) and asks which tenants to set up.
   Tenants already set up on this machine are always included.
2. Lists each tenant's hybrid connections, in every subscription you can see, with those already set up marked. You
   choose the ones to use, then a local port (the current one, or the next free one) and a name for each.
3. Makes a **certificate** for the machine, shared by its apps in every tenant: RSA 2048, valid for a year.
   - On Windows, in `LocalMachine\My`, with a private key that can't be exported. `install` grants the service
     account read access to it.
   - On Linux, `hccp-<thumbprint>.pem` in the configuration folder, holding the certificate and its unencrypted key,
     mode 0600. On Linux the file's permissions are its only protection.
4. Finds or creates the machine's **app registration** in each tenant, `Hybrid Connection Client Proxy (<MACHINE>)`,
   and adds the certificate's public part to it as a credential.
5. Grants the app **Azure Relay Sender** on each chosen hybrid connection, and on nothing else.
6. Writes the proxies to `appsettings.<MACHINE>.json`, each with an `EntraId` section of its own. It backs the file
   up first, as `appsettings.<MACHINE>.json.<date-time>.bak`. Other proxies in the file are kept, including those
   with a shared access key. Comments in the file aren't kept, though the backup has them.
7. Runs `install`, which restarts the service with the new configuration.

| Parameter | Meaning |
|---|---|
| `-ConfigDir <dir>` | The configuration folder. Default `C:\ProgramData\HybridConnectionClientProxy` on Windows, `~/.config/hybridconnectionclientproxy` on Linux |
| `-ServiceName <name>` | Passed to `install` as `--name` |
| `-ServiceAccount <account>` | Windows only: passed to `install` as `--account` |
| `-UseDeviceAuthentication` | Sign in with a device code |
| `-Tenant <id or domain>, ...` | The tenants to set up, instead of choosing from a list; with `-Remove`, the tenants to remove the machine from |
| `-RenewCertificate` | Make a new certificate now |
| `-Remove` | Remove what the script made (below) |
| `-SkipInstall` | Write the configuration but don't run `install` |
| `-ProgramPath <file>` | The program, if it isn't beside the script |

**Running it again** makes Azure and the configuration match what you choose. A hybrid connection you deselect
loses its proxy and its role assignment; one you add gets them. Run with nothing changed, it changes nothing and
doesn't restart the service.

- **Switching a proxy from a key:** if a hybrid connection you choose is configured with a shared access key, it
  offers to switch that proxy to the certificate. It then reminds you that the key's rule can go, but leaves
  deleting the rule to you.
- **Renewing the certificate:** it renews a certificate with less than 30 days left, or any time with
  `-RenewCertificate`, with no gap in service. It adds the new certificate to each app, writes the configuration and
  restarts the service. Only then does it remove the old certificate from the apps and the machine.

**`-Remove`** shows what it will remove and asks before going ahead. In each tenant it removes the role
assignments first, so that none is left orphaned, then the app. It then removes those tenants' proxies from the
configuration, and reinstalls the service, or uninstalls it if no proxies remain. Last, it deletes the certificate
if no proxy still uses it. Proxies with a shared access key are left alone.

## Configuration

Settings are read from these sources, each overriding the ones before it:

1. `appsettings.json` beside the binary (defaults, including logging), then `appsettings.Windows.json` on Windows
2. The machine settings file `appsettings.{MachineName}.json` (optional)
3. UserSecrets (Debug builds only)
4. Environment variables
5. The command line (`--AppSettings:Proxies:0:ListenPort=14331`)

No settings file is required: the proxies can be configured entirely from environment variables.

### Proxies

Each proxy is an entry in `AppSettings:Proxies`:

| Setting | Required | Meaning |
|---|---|---|
| `Name` | no | Label used in log messages |
| `HybridConnectionString` | yes | `Endpoint=sb://<namespace>.servicebus.windows.net/;SharedAccessKeyName=<rule>;SharedAccessKey=<key>;EntityPath=<hybrid connection>`, or without `SharedAccessKeyName` and `SharedAccessKey` to [sign in with Entra ID](#entra-id-sign-in-instead-of-a-key) |
| `ListenPort` | yes | Local TCP port to listen on |
| `ListenIPAddress` | no | Local address to listen on; defaults to `127.0.0.1` |
| `EntraId` | no | How this proxy [signs in with Entra ID](#entra-id-sign-in-instead-of-a-key), replacing `AppSettings:EntraId` for it: for a hybrid connection in another tenant |

As environment variables (`__` separates the levels, the number is the proxy's index):

```sh
AppSettings__Proxies__0__Name=sql-dev
AppSettings__Proxies__0__HybridConnectionString='Endpoint=sb://my-relay-namespace.servicebus.windows.net/;SharedAccessKeyName=my-rule;SharedAccessKey=...;EntityPath=sql-dev'
AppSettings__Proxies__0__ListenPort=14331
AppSettings__Proxies__1__Name=app-live
AppSettings__Proxies__1__HybridConnectionString='Endpoint=sb://my-relay-namespace.servicebus.windows.net/;SharedAccessKeyName=my-rule;SharedAccessKey=...;EntityPath=app-live'
AppSettings__Proxies__1__ListenPort=14332
```

As JSON (in the machine settings file):

```json
{
	"AppSettings": {
		"Proxies": [
			{
				"Name": "servername",
				"HybridConnectionString": "Endpoint=sb://xxx.servicebus.windows.net/;SharedAccessKeyName=defaultSender;SharedAccessKey=whatever;EntityPath=servername",
				"ListenPort": 12345
			}
		]
	}
}
```

Or in UserSecrets, the usual transform:

```json
{
	"AppSettings:Proxies:0:HybridConnectionString": "Endpoint=sb://xxx.servicebus.windows.net/;SharedAccessKeyName=defaultSender;SharedAccessKey=whatever;EntityPath=servername",
	"AppSettings:Proxies:0:ListenPort": 50080
}
```

The settings are logged at startup (at `Debug` level) with keys and connection-string secrets replaced by `***`.

### Where the machine settings file is found

The first of these that applies:

1. `--config <dir>` on the command line
2. The `HCCP_CONFIG_DIR` environment variable
3. The `config` directory beside the binary's directory: if the binary is under a `bin` directory, `config` is a
   sibling of that `bin` (so `project/bin/Debug/net10.0` → `project/config`, `C:\Tools\Proxy\bin` → `C:\Tools\Proxy\config`);
   otherwise it is a sibling of the binary's directory
4. The same, relative to the working directory (how earlier versions found it)

You can keep your config separate from the binaries and point multiple machines at the same folder to get
per-machine configuration. An explicit directory (1 or 2) must exist; the file in it is optional.

### Logging

Logging uses [Serilog](https://github.com/serilog/serilog-settings-configuration) and is configured in the
`Serilog` section, so it can be changed in any of the sources above (for example `Serilog__MinimumLevel=Information`).

- By default logs go to the console only. Colours are used only on an interactive terminal.
- On Windows, `appsettings.Windows.json` also writes a daily rolling file to `%TEMP%\HybridConnectionClientProxy-<date>.log`
  and to the debugger output, as earlier versions did.
- When stdout is the systemd journal (`JOURNAL_STREAM` names the stdout socket), console output has no timestamps
  or colours, and each line is tagged with its syslog priority, so `journalctl --user -u hybridconnectionclientproxy -p warning` works.

## Running

```sh
HybridConnectionClientProxy [--config <dir>] [--<Section>:<Key>=<Value> ...]
HybridConnectionClientProxy install [--name <name>] [--config <dir>] [--account <account>]
HybridConnectionClientProxy uninstall [--name <name>]
HybridConnectionClientProxy status [--name <name>]
HybridConnectionClientProxy --version
HybridConnectionClientProxy --help
```

With no command it's a console program. Started by the Windows service-control manager or by systemd, it runs as
a service instead; it tells which from how it was started, so no option is needed (see
[As a service](#as-a-service-install-uninstall-status)).

Interactively, press a key or Ctrl+C to stop. `SIGTERM` (e.g. `systemctl stop`) and `SIGINT` stop the listeners
and close open connections, waiting at most 5 seconds.

If the relay or the on-prem endpoint is unavailable, the client connection that needed it is dropped and a
warning logged; the proxy keeps listening.

Exit codes:

| Code | Meaning |
|---|---|
| 0 | Stopped cleanly (signal or key press), or `--version` / `--help` |
| 1 | Unexpected error, including a proxy that stops accepting connections (a local fault; restarting re-binds every port) |
| 2 | Configuration error (missing or invalid settings, including the `Serilog` section). Restarting will not help until the configuration is fixed |
| 3 | A listen port could not be bound (in use or not permitted) |
| 4 | `install` or `uninstall` on Windows needed an administrator and couldn't get one (run without a console to ask, or the UAC prompt was declined). Never returned by the proxy itself |

An unhandled exception is logged (Fatal, redacted) before the runtime aborts the process, so it ends by signal
rather than with one of these codes; systemd's `Restart=on-failure` treats both as failures.

### As a service: install, uninstall, status

`install` registers the proxy as a service and starts it: a **Windows service** on Windows, a **systemd user unit**
on Linux. `uninstall` stops and removes it; `status` shows whether it's installed and running. Run `install` again
to change the service or to upgrade: stop nothing first, just replace the program and run `install`.

| Option | Meaning |
|---|---|
| `--name <name>` | Service or unit name. Default `HybridConnectionClientProxy` on Windows, `hybridconnectionclientproxy` on Linux. Use a different name to run more than one |
| `--config <dir>` | The configuration directory the service uses (`install` only). Default: found as [above](#where-the-machine-settings-file-is-found), now, and recorded in the service, which doesn't see your shell's environment |
| `--account <account>` | Windows only: the account it runs as (below) |

The service reads its proxies from the settings files only, not from environment variables, so put them in
`appsettings.<MachineName>.json` in the configuration directory. `install` checks that configuration first and
refuses one the service couldn't start with (exit code 2), rather than registering a service that would only
fail.

**Restart after a fault:**

| | Windows service | systemd user unit |
|---|---|---|
| After a crash or a non-zero exit | restart after 15 s, then 15 s, then every 60 s; the count resets after a day | restart after 15 s |
| Repeated failures | keeps restarting, at most once a minute | five failures in ten minutes leave it failed, for monitoring to see |
| A configuration error (exit code 2) | restarted too (Windows can't exempt one exit code), at most once a minute, each failure logged | not restarted: only a configuration change can fix it |
| Stopping | the service-control manager's stop closes connections within 5 s | `TimeoutStopSec=30`; it closes connections within 5 s of `SIGTERM` |

#### Windows

```powershell
# Copy the release to a folder of its own first: install refuses a program under your profile or %TEMP%
Expand-Archive HybridConnectionClientProxy-<version>-win-x64.zip "C:\Program Files\HybridConnectionClientProxy"
& "C:\Program Files\HybridConnectionClientProxy\HybridConnectionClientProxy.exe" install --config C:\ProgramData\HybridConnectionClientProxy
```

Installing needs an administrator. From an ordinary console, `install` asks for elevation through the UAC prompt
and finishes in a new window; run without a console, it fails with exit code 4 instead.

The service starts automatically (delayed, so after the network) and runs as **its own virtual account**,
`NT SERVICE\<name>`, unless `--account` says otherwise:

| `--account` | Runs as | Password |
|---|---|---|
| *(left out)* | `NT SERVICE\<name>`: least privilege, unique to this service | none |
| `LocalService` or `NetworkService` | the built-in account | none |
| `DOMAIN\name$` | a group managed service account | none |
| `DOMAIN\user`, `.\user` or `user` | that user, granted "Log on as a service" | prompted for without echo, or one line on standard input; never on the command line |

`LocalSystem` is refused: far more privilege than a TCP proxy needs.

`install` grants the service account read access to the configuration directory. If the settings file holds a
shared access key that ordinary users can also read, it warns, and offers to restrict the file to administrators,
SYSTEM and the service account. Starts, stops, warnings and errors go to the **Application event log** (source
`HybridConnectionClientProxy`), as well as the file log.

For a proxy that [signs in with a certificate](#a-certificate-on-a-machine-outside-azure), `install` grants the
service account read access to the certificate's private key, and warns if the key can be exported. The
certificate must be in `LocalMachine\My`: `install` refuses one in your own `CurrentUser\My`, which the service
account can't see.

#### Linux

```sh
~/.local/lib/hybridconnectionclientproxy/HybridConnectionClientProxy install --config ~/.config/hybridconnectionclientproxy
journalctl --user -u hybridconnectionclientproxy -f
```

`install` writes `~/.config/systemd/user/<name>.service`, enables it and starts it, as you: no `sudo`. Run it in a
login session of the user the service is for, not through `sudo` or `su`. The unit is `Type=notify`, so `install`
returns once the proxy has bound its ports, or reports that it didn't start. Connection strings never go in the
unit: it points the proxy at the configuration directory (`HCCP_CONFIG_DIR`).

For a proxy that [signs in with a certificate](#a-certificate-on-a-machine-outside-azure), `install` warns if
anyone but its owner can read the PEM file (fix it with `chmod 600`).

A user unit stops when its user logs out unless lingering is on. `install` and `status` say so when it's off; to
keep the proxy running, `loginctl enable-linger "$USER"`.

### A systemd user unit by hand, with keys in systemd credentials

`install` reads the connection strings from the settings file. To keep shared access keys out of files altogether
on Linux, either sign in with [Entra ID](#entra-id-sign-in-instead-of-a-key) (no key at all), or write the unit
yourself as below.

This keeps the connection strings out of files and out of the unit: each is encrypted with
[`systemd-creds`](https://www.freedesktop.org/software/systemd/man/latest/systemd-creds.html) (bound to the
machine's TPM2 where available) and only decrypted into the environment of the service process when it starts.

Store each connection string as a credential (it is read from stdin, so it does not end up in your shell history):

```sh
mkdir -p ~/.config/credstore.encrypted
systemd-ask-password -n "sql-dev connection string:" \
	| systemd-creds encrypt --user --name=hccp.sql-dev - ~/.config/credstore.encrypted/hccp.sql-dev
```

`~/.config/systemd/user/hybridconnectionclientproxy.service`:

```ini
[Unit]
Description=Azure Relay Hybrid Connection client proxy
Documentation=https://github.com/ACS-Solutions/HybridConnectionClientProxy

[Service]
Type=exec
WorkingDirectory=%h/.local/lib/hybridconnectionclientproxy

# Decrypted into $CREDENTIALS_DIRECTORY, visible only to this service.
# Imports every hccp.* credential from ~/.config/credstore.encrypted; alternatively name each one with
# LoadCredentialEncrypted=hccp.sql-dev:/path/to/file.cred
ImportCredential=hccp.*

Environment=AppSettings__Proxies__0__Name=sql-dev
Environment=AppSettings__Proxies__0__ListenPort=14331
Environment=AppSettings__Proxies__1__Name=app-live
Environment=AppSettings__Proxies__1__ListenPort=14332

# Build the connection-string variables from the credentials, then exec so the proxy receives SIGTERM directly.
# $$ stops systemd expanding the variables itself.
ExecStart=/bin/sh -c '\
	AppSettings__Proxies__0__HybridConnectionString="$$(cat "$$CREDENTIALS_DIRECTORY/hccp.sql-dev")" \
	AppSettings__Proxies__1__HybridConnectionString="$$(cat "$$CREDENTIALS_DIRECTORY/hccp.app-live")" \
	exec ./HybridConnectionClientProxy'

Restart=on-failure
RestartSec=5
# A configuration error will not fix itself
RestartPreventExitStatus=2
TimeoutStopSec=15

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now hybridconnectionclientproxy
journalctl --user -u hybridconnectionclientproxy -f
loginctl enable-linger "$USER"   # keep it running when you are not logged in
```

### One Send-only key per machine

Give each machine its own shared access policy with only the **Send** claim, so it can open connections but not
listen or manage, and a single machine's key can be revoked (or rotated) without touching the others. The policy
can be on the namespace (covering all its hybrid connections) or on each hybrid connection:

```sh
az relay namespace authorization-rule create \
	--resource-group <rg> --namespace-name my-relay-namespace --name my-rule --rights Send

az relay namespace authorization-rule keys list \
	--resource-group <rg> --namespace-name my-relay-namespace --name my-rule \
	--query primaryConnectionString -o tsv
```

The connection string for a proxy is the namespace connection string with `;EntityPath=<hybrid connection>`
appended. To revoke a machine, delete its rule (or regenerate its keys).

### Entra ID sign-in instead of a key

A proxy whose `HybridConnectionString` has no shared access key
(`Endpoint=sb://my-relay-namespace.servicebus.windows.net/;EntityPath=sql-dev`) signs in with Microsoft Entra ID,
so no key is stored anywhere. The identity needs the **Azure Relay Sender** role on the hybrid connection (or its
namespace). Shared-key proxies keep working, and the two can be mixed. How to sign in is set once, in
`AppSettings:EntraId`, for every key-less proxy, or on a proxy of its own (below):

| `Method` | Signs in as | Other settings |
|---|---|---|
| `ManagedIdentity` | The Azure resource's managed identity | `ClientId` for a user-assigned identity; leave it out for the system-assigned one |
| `WorkloadIdentity` | An app or user-assigned identity, by exchanging a federated token read from a file (Kubernetes workload identity, or an OIDC issuer of your own) | `TenantId`, `ClientId`, `TokenFile`; each defaults to `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_FEDERATED_TOKEN_FILE` |
| `AzureCli` | The account `az login` (or `azure/login` in GitHub Actions) signed in | `TenantId`, optional |
| `Certificate` | An app registration, with a certificate on this machine: for [machines outside Azure](#a-certificate-on-a-machine-outside-azure) | `TenantId`, `ClientId`, and one of `CertificateThumbprint` (a certificate in the `My` store: `LocalMachine`, then `CurrentUser`) or `CertificatePath` (the full path of a PEM file with the certificate and its unencrypted key, or a PFX without a password) |

```sh
AppSettings__EntraId__Method=WorkloadIdentity
AppSettings__EntraId__TenantId=<tenant id>
AppSettings__EntraId__ClientId=<identity's client id>
AppSettings__EntraId__TokenFile=/run/user/1000/hccp/token
AppSettings__Proxies__0__HybridConnectionString='Endpoint=sb://my-relay-namespace.servicebus.windows.net/;EntityPath=sql-dev'
AppSettings__Proxies__0__ListenPort=14331
```

The token is renewed shortly before it expires; a workload identity's token file must be kept fresh by whatever
writes it. `TokenFile` is logged as `***`, like anything with "Token" in its name.

**More than one tenant.** A proxy may carry its own `EntraId` section, which replaces `AppSettings:EntraId` for
that proxy. That's how proxies reach hybrid connections in different tenants. One certificate can serve an app in
each of them. Proxies that sign in the same way share one credential and token.

```json
{ "AppSettings": {
    "EntraId": { "Method": "Certificate", "TenantId": "<tenant A>", "ClientId": "<app in tenant A>",
                 "CertificateThumbprint": "<thumbprint>" },
    "Proxies": [
      { "Name": "sql-dev", "ListenPort": 14331,
        "HybridConnectionString": "Endpoint=sb://relay-a.servicebus.windows.net/;EntityPath=sql-dev" },
      { "Name": "app-live", "ListenPort": 14332,
        "HybridConnectionString": "Endpoint=sb://relay-b.servicebus.windows.net/;EntityPath=app-live",
        "EntraId": { "Method": "Certificate", "TenantId": "<tenant B>", "ClientId": "<app in tenant B>",
                     "CertificateThumbprint": "<thumbprint>" } } ] } }
```

A proxy with a shared access key can't also have an `EntraId` section of its own.

#### A certificate on a machine outside Azure

The [setup script](#setting-up-with-the-script) does all of this for you. The steps below are the manual route.

A machine that isn't an Azure VM or Arc-enabled has no managed identity. Rather than a shared access key in a file,
it can sign in as an app registration whose credential is a certificate on the machine. On Windows the private key
can be made non-exportable, so it can't be copied off the machine, and only the service account can read it.
Revoking a machine means deleting its app, or its certificate on the app.

1. **Make the certificate** (RSA; Entra ID app credentials need it). On Windows, in an elevated PowerShell:

   ```powershell
   $cert = New-SelfSignedCertificate -Subject "CN=Hybrid Connection Client Proxy ($env:COMPUTERNAME)" `
       -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 2048 `
       -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddYears( 1 )
   Export-Certificate -Cert $cert -FilePath "$env:COMPUTERNAME.cer"   # the public part only
   $cert.Thumbprint
   ```

   On Linux, a PEM file with the certificate and key, readable only by you:

   ```sh
   openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=Hybrid Connection Client Proxy ($(hostname))" \
       -keyout key.pem -out cert.pem
   cat cert.pem key.pem > ~/.config/hybridconnectionclientproxy/hccp.pem && rm key.pem
   chmod 600 ~/.config/hybridconnectionclientproxy/hccp.pem
   ```

2. **Register an app** for the machine in the hybrid connection's tenant, and upload the public part (`.cer`, or
   `cert.pem`) as its certificate credential:

   ```sh
   az ad app create --display-name "Hybrid Connection Client Proxy (<machine>)" --query appId -o tsv
   az ad sp create --id <app id>
   az ad app credential reset --id <app id> --cert "@<machine>.cer or cert.pem" --append
   ```

3. **Grant it Azure Relay Sender** on the hybrid connection only:

   ```sh
   az role assignment create --assignee <app id> --role "Azure Relay Sender" \
       --scope $(az relay hyco show -g <resource group> --namespace-name <namespace> -n <hybrid connection> --query id -o tsv)
   ```

4. **Configure it**: `Method` `Certificate`, with the tenant id, the app id, and `CertificateThumbprint` (Windows)
   or `CertificatePath` (Linux), and a connection string without a key. Then run `install`.

The certificate is loaded at start: if it's missing, expired, keyless or unreadable, that's a configuration error
(exit code 2). From 30 days before it expires, the proxy warns at start and daily (in the Event Log too, as a
Windows service): make a new certificate, add it to the app, point the configuration at it, then remove the old one
from the app.

## Building a release

Pushing a tag `v<version>` (e.g. `v1.2.0`, or `v1.2.0-rc.1` for a pre-release) runs
[`.github/workflows/release.yml`](.github/workflows/release.yml): it builds and tests, packages with
[`eng/package.sh`](eng/package.sh), attests build provenance and creates the GitHub release. Running the workflow
manually builds and packages without attesting or releasing. The Windows archive is self-contained, so it
carries its own .NET runtime: `eng/package.sh` bundles the latest stable runtime patch on NuGet (not whichever
patch the SDK knows of), and fails if the bundle carries any other. To package locally:

```sh
eng/package.sh 1.2.0 dist
```

## Contributing

Yes please! Open an issue, or fork the repository and send a pull request.
