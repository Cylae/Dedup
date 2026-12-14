using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace DedupMaster.Tests
{
    // Keep the same user and groups but remove privileges such as backup access
    // for the duration of the directory-listing test on elevated Windows hosts.
    public static class DirectoryAccess
    {
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool CreateRestrictedToken(
            SafeAccessTokenHandle source, uint flags, uint disabledCount, IntPtr disabled,
            uint deletedCount, IntPtr deleted, uint restrictedCount, IntPtr restricted,
            out SafeAccessTokenHandle result);

        public static void WithoutPrivileges(Action check)
        {
            const uint DisableMaxPrivilege = 1;
            using var current = WindowsIdentity.GetCurrent();
            if (!CreateRestrictedToken(current.AccessToken, DisableMaxPrivilege,
                0, IntPtr.Zero, 0, IntPtr.Zero, 0, IntPtr.Zero, out var limited))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            using (limited)
                WindowsIdentity.RunImpersonated(limited, check);
        }
    }
}
