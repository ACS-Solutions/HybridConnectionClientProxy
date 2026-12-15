using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

using Microsoft.Win32.SafeHandles;

namespace HybridConnectionClientProxy.Service;

/// <summary>
/// The service-control manager and LSA functions <see cref="WindowsServiceManager"/> needs. The managed
/// <c>ServiceController</c> can't create, configure or delete services, or set failure actions.
/// </summary>
[SupportedOSPlatform( "windows" )]
internal static class WindowsNative
{
	private const string Advapi32 = "advapi32.dll";

	public const uint ScManagerConnect = 0x0001;
	public const uint ScManagerCreateService = 0x0002;

	public const uint ServiceQueryConfig = 0x0001;
	public const uint ServiceChangeConfig = 0x0002;
	public const uint ServiceQueryStatus = 0x0004;
	public const uint ServiceStart = 0x0010;
	public const uint ServiceStop = 0x0020;
	public const uint Delete = 0x00010000;
	public const uint ServiceAllAccess = 0x000F01FF;

	public const uint ServiceWin32OwnProcess = 0x00000010;
	public const uint ServiceAutoStart = 0x00000002;
	public const uint ServiceErrorNormal = 0x00000001;

	public const uint ServiceStopped = 1;
	public const uint ServiceStartPending = 2;
	public const uint ServiceStopPending = 3;
	public const uint ServiceRunning = 4;

	public const uint ServiceControlStop = 1;

	public const uint ConfigDescription = 1;
	public const uint ConfigFailureActions = 2;
	public const uint ConfigDelayedAutoStartInfo = 3;
	public const uint ConfigFailureActionsFlag = 4;
	public const uint ConfigServiceSidInfo = 5;

	public const uint ScActionRestart = 1;
	public const uint ServiceSidTypeUnrestricted = 1;

	public const int ErrorServiceDoesNotExist = 1060;
	public const int ErrorServiceNotActive = 1062;
	public const int ErrorServiceAlreadyRunning = 1056;
	public const int ErrorServiceSpecificError = 1066;
	public const int ErrorCancelled = 1223;
	public const int ErrorServiceRequestTimeout = 1053;

	[StructLayout( LayoutKind.Sequential )]
	public struct ServiceStatusProcess
	{
		public uint ServiceType;
		public uint CurrentState;
		public uint ControlsAccepted;
		public uint Win32ExitCode;
		public uint ServiceSpecificExitCode;
		public uint CheckPoint;
		public uint WaitHint;
		public uint ProcessId;
		public uint ServiceFlags;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ServiceStatus
	{
		public uint ServiceType;
		public uint CurrentState;
		public uint ControlsAccepted;
		public uint Win32ExitCode;
		public uint ServiceSpecificExitCode;
		public uint CheckPoint;
		public uint WaitHint;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct QueryServiceConfigData
	{
		public uint ServiceType;
		public uint StartType;
		public uint ErrorControl;
		public IntPtr BinaryPathName;
		public IntPtr LoadOrderGroup;
		public uint TagId;
		public IntPtr Dependencies;
		public IntPtr ServiceStartName;
		public IntPtr DisplayName;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ScAction
	{
		public uint Type;
		public uint Delay;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct ServiceFailureActions
	{
		public uint ResetPeriod;
		public IntPtr RebootMessage;
		public IntPtr Command;
		public uint ActionCount;
		public IntPtr Actions;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct LsaUnicodeString
	{
		public ushort Length;
		public ushort MaximumLength;
		public IntPtr Buffer;
	}

	[StructLayout( LayoutKind.Sequential )]
	private struct LsaObjectAttributes
	{
		public int Length;
		public IntPtr RootDirectory;
		public IntPtr ObjectName;
		public uint Attributes;
		public IntPtr SecurityDescriptor;
		public IntPtr SecurityQualityOfService;
	}

	public sealed record ServiceConfig( string BinaryPath, string StartName, string DisplayName, uint StartType );

	public sealed class ServiceHandle() : SafeHandleZeroOrMinusOneIsInvalid( ownsHandle: true )
	{
		protected override bool ReleaseHandle()
			=> CloseServiceHandle( handle );
	}

	[DllImport( Advapi32, EntryPoint = "OpenSCManagerW", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern ServiceHandle OpenSCManagerNative( string? machineName, string? databaseName, uint desiredAccess );

	[DllImport( Advapi32, EntryPoint = "OpenServiceW", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern ServiceHandle OpenServiceNative( ServiceHandle manager, string serviceName, uint desiredAccess );

	[DllImport( Advapi32, EntryPoint = "CreateServiceW", CharSet = CharSet.Unicode, SetLastError = true )]
	private static extern ServiceHandle CreateServiceNative(
		ServiceHandle manager, string serviceName, string displayName, uint desiredAccess, uint serviceType, uint startType,
		uint errorControl, string binaryPathName, string? loadOrderGroup, IntPtr tagId, string? dependencies,
		string? serviceStartName, string? password );

	[DllImport( Advapi32, EntryPoint = "ChangeServiceConfigW", CharSet = CharSet.Unicode, SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool ChangeServiceConfigNative(
		ServiceHandle service, uint serviceType, uint startType, uint errorControl, string? binaryPathName,
		string? loadOrderGroup, IntPtr tagId, string? dependencies, string? serviceStartName, string? password, string? displayName );

	[DllImport( Advapi32, EntryPoint = "ChangeServiceConfig2W", CharSet = CharSet.Unicode, SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool ChangeServiceConfig2Native( ServiceHandle service, uint infoLevel, IntPtr info );

	[DllImport( Advapi32, EntryPoint = "StartServiceW", CharSet = CharSet.Unicode, SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool StartServiceNative( ServiceHandle service, uint argumentCount, IntPtr arguments );

	[DllImport( Advapi32, EntryPoint = "ControlService", SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool ControlServiceNative( ServiceHandle service, uint control, out ServiceStatus status );

	[DllImport( Advapi32, EntryPoint = "DeleteService", SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool DeleteServiceNative( ServiceHandle service );

	[DllImport( Advapi32, EntryPoint = "QueryServiceStatusEx", SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool QueryServiceStatusExNative( ServiceHandle service, int infoLevel, out ServiceStatusProcess buffer, int bufferSize, out int bytesNeeded );

	[DllImport( Advapi32, EntryPoint = "QueryServiceConfigW", CharSet = CharSet.Unicode, SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool QueryServiceConfigNative( ServiceHandle service, IntPtr buffer, int bufferSize, out int bytesNeeded );

	[DllImport( Advapi32, SetLastError = true )]
	[return: MarshalAs( UnmanagedType.Bool )]
	private static extern bool CloseServiceHandle( IntPtr handle );

	[DllImport( Advapi32 )]
	private static extern uint LsaOpenPolicy( IntPtr systemName, ref LsaObjectAttributes objectAttributes, uint desiredAccess, out IntPtr policyHandle );

	[DllImport( Advapi32 )]
	private static extern uint LsaAddAccountRights( IntPtr policyHandle, byte[] accountSid, LsaUnicodeString[] userRights, uint countOfRights );

	[DllImport( Advapi32 )]
	private static extern uint LsaClose( IntPtr policyHandle );

	[DllImport( Advapi32 )]
	private static extern uint LsaNtStatusToWinError( uint status );

	public static ServiceHandle OpenServiceManager( uint access )
		=> Check( OpenSCManagerNative( null, null, access ), "open the service-control manager" );

	/// <summary>
	/// The service, or <c>null</c> if there isn't one by that name.
	/// </summary>
	public static ServiceHandle? OpenService( ServiceHandle manager, string name, uint access )
	{
		var service = OpenServiceNative( manager, name, access );
		if( !service.IsInvalid )
			return service;

		var error = Marshal.GetLastWin32Error();
		service.Dispose();
		return error == ErrorServiceDoesNotExist ? null : throw Failure( error, $"open service {name}" );
	}

	/// <param name="password">Only for a named user: a virtual or managed service account must be given <c>null</c>.</param>
	public static ServiceHandle CreateService( ServiceHandle manager, string name, string displayName, string binaryPath, string startName, string? password )
		=> Check(
			CreateServiceNative(
				manager, name, displayName, ServiceAllAccess, ServiceWin32OwnProcess, ServiceAutoStart, ServiceErrorNormal,
				binaryPath, null, IntPtr.Zero, null, startName, password ),
			$"create service {name}"
		);

	public static void ChangeConfig( ServiceHandle service, string displayName, string binaryPath, string startName, string? password )
		=> Check(
			ChangeServiceConfigNative(
				service, ServiceWin32OwnProcess, ServiceAutoStart, ServiceErrorNormal, binaryPath, null, IntPtr.Zero, null,
				startName, password, displayName ),
			"change the service's configuration"
		);

	public static void SetDescription( ServiceHandle service, string description )
	{
		var text = Marshal.StringToHGlobalUni( description );
		try
		{
			SetConfig2( service, ConfigDescription, text, "set the service's description" );
		}
		finally
		{
			Marshal.FreeHGlobal( text );
		}
	}

	public static void SetDelayedAutoStart( ServiceHandle service, bool delayed )
		=> SetConfig2( service, ConfigDelayedAutoStartInfo, delayed ? 1 : 0, "set delayed automatic start" );

	public static void SetFailureActionsOnNonCrashFailures( ServiceHandle service, bool enabled )
		=> SetConfig2( service, ConfigFailureActionsFlag, enabled ? 1 : 0, "set failure actions for stops with errors" );

	public static void SetUnrestrictedServiceSid( ServiceHandle service )
		=> SetConfig2( service, ConfigServiceSidInfo, (int) ServiceSidTypeUnrestricted, "set the service SID type" );

	/// <summary>
	/// Restart after each delay in turn (the last repeats); the failure count resets after <paramref name="resetPeriod"/>.
	/// </summary>
	public static void SetRestartFailureActions( ServiceHandle service, IReadOnlyList<TimeSpan> delays, TimeSpan resetPeriod )
	{
		var actionSize = Marshal.SizeOf<ScAction>();
		var actions = Marshal.AllocHGlobal( actionSize * delays.Count );
		try
		{
			for( int i = 0; i < delays.Count; i++ )
				Marshal.StructureToPtr(
					new ScAction { Type = ScActionRestart, Delay = (uint) delays[i].TotalMilliseconds },
					actions + i * actionSize, fDeleteOld: false );

			var failureActions = new ServiceFailureActions
			{
				ResetPeriod = (uint) resetPeriod.TotalSeconds,
				ActionCount = (uint) delays.Count,
				Actions = actions,
			};
			SetConfig2( service, ConfigFailureActions, failureActions, "set the service's failure actions" );
		}
		finally
		{
			Marshal.FreeHGlobal( actions );
		}
	}

	public static void Start( ServiceHandle service )
	{
		if( !StartServiceNative( service, 0, IntPtr.Zero ) && Marshal.GetLastWin32Error() != ErrorServiceAlreadyRunning )
			throw Failure( Marshal.GetLastWin32Error(), "start the service" );
	}

	/// <summary>
	/// Asks the service to stop. <c>false</c> if it wasn't running.
	/// </summary>
	public static bool RequestStop( ServiceHandle service )
	{
		if( ControlServiceNative( service, ServiceControlStop, out _ ) )
			return true;

		var error = Marshal.GetLastWin32Error();
		return error == ErrorServiceNotActive ? false : throw Failure( error, "stop the service" );
	}

	public static void DeleteService( ServiceHandle service )
		=> Check( DeleteServiceNative( service ), "delete the service" );

	public static ServiceStatusProcess QueryStatus( ServiceHandle service )
	{
		Check( QueryServiceStatusExNative( service, 0, out var status, Marshal.SizeOf<ServiceStatusProcess>(), out _ ), "query the service's status" );
		return status;
	}

	public static ServiceConfig QueryConfig( ServiceHandle service )
	{
		QueryServiceConfigNative( service, IntPtr.Zero, 0, out var needed );
		var buffer = Marshal.AllocHGlobal( needed );
		try
		{
			Check( QueryServiceConfigNative( service, buffer, needed, out _ ), "query the service's configuration" );
			var config = Marshal.PtrToStructure<QueryServiceConfigData>( buffer );
			return new ServiceConfig(
				Marshal.PtrToStringUni( config.BinaryPathName ) ?? "",
				Marshal.PtrToStringUni( config.ServiceStartName ) ?? "",
				Marshal.PtrToStringUni( config.DisplayName ) ?? "",
				config.StartType
			);
		}
		finally
		{
			Marshal.FreeHGlobal( buffer );
		}
	}

	/// <summary>
	/// Grants a user right, such as <c>SeServiceLogonRight</c>, to the account with <paramref name="sid"/>.
	/// </summary>
	public static void AddAccountRight( byte[] sid, string right )
	{
		const uint PolicyCreateAccount = 0x00000010;
		const uint PolicyLookupNames = 0x00000800;

		var attributes = new LsaObjectAttributes { Length = Marshal.SizeOf<LsaObjectAttributes>() };
		var status = LsaOpenPolicy( IntPtr.Zero, ref attributes, PolicyCreateAccount | PolicyLookupNames, out var policy );
		if( status != 0 )
			throw Failure( (int) LsaNtStatusToWinError( status ), "open the local security policy" );

		var buffer = Marshal.StringToHGlobalUni( right );
		try
		{
			var rights = new[]
			{
				new LsaUnicodeString { Buffer = buffer, Length = (ushort) ( right.Length * 2 ), MaximumLength = (ushort) ( right.Length * 2 + 2 ) },
			};
			status = LsaAddAccountRights( policy, sid, rights, 1 );
			if( status != 0 )
				throw Failure( (int) LsaNtStatusToWinError( status ), $"grant {right}" );
		}
		finally
		{
			Marshal.FreeHGlobal( buffer );
			LsaClose( policy );
		}
	}

	private static void SetConfig2<T>( ServiceHandle service, uint level, T info, string what ) where T : struct
	{
		var buffer = Marshal.AllocHGlobal( Marshal.SizeOf<T>() );
		try
		{
			Marshal.StructureToPtr( info, buffer, fDeleteOld: false );
			Check( ChangeServiceConfig2Native( service, level, buffer ), what );
		}
		finally
		{
			Marshal.FreeHGlobal( buffer );
		}
	}

	private static ServiceHandle Check( ServiceHandle handle, string what )
	{
		if( !handle.IsInvalid )
			return handle;

		var error = Marshal.GetLastWin32Error();
		handle.Dispose();
		throw Failure( error, what );
	}

	private static void Check( bool succeeded, string what )
	{
		if( !succeeded )
			throw Failure( Marshal.GetLastWin32Error(), what );
	}

	/// <summary>
	/// A Win32 error with Windows' own explanation and the code, e.g. "Couldn't create service X: Access is denied (5)."
	/// </summary>
	internal static Win32Exception Failure( int error, string what )
		=> new( error, $"Couldn't {what}: {new Win32Exception( error ).Message} ({error})." );
}
