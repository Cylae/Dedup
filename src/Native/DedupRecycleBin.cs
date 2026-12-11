namespace DedupMaster.Native
{
    using System;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Threading;

    public static class DedupRecycleBin
    {
        private const uint Silent = 0x0004;
        private const uint NoConfirmation = 0x0010;
        private const uint AllowUndo = 0x0040;
        private const uint NoErrorUi = 0x0400;
        private const uint RecycleOnDelete = 0x00080000;

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHCreateItemFromParsingName(string path, IntPtr bindContext,
            ref Guid interfaceId, [MarshalAs(UnmanagedType.Interface)] out IShellItem item);

        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem { }

        [ComImport, Guid("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileOperation
        {
            [PreserveSig] int Advise(IFileOperationProgressSink sink, out uint cookie);
            [PreserveSig] int Unadvise(uint cookie);
            [PreserveSig] int SetOperationFlags(uint flags);
            [PreserveSig] int SetProgressMessage([MarshalAs(UnmanagedType.LPWStr)] string message);
            [PreserveSig] int SetProgressDialog(IntPtr dialog);
            [PreserveSig] int SetProperties(IntPtr properties);
            [PreserveSig] int SetOwnerWindow(IntPtr owner);
            [PreserveSig] int ApplyPropertiesToItem(IShellItem item);
            [PreserveSig] int ApplyPropertiesToItems([MarshalAs(UnmanagedType.IUnknown)] object items);
            [PreserveSig] int RenameItem(IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
            [PreserveSig] int RenameItems([MarshalAs(UnmanagedType.IUnknown)] object items, [MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int MoveItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
            [PreserveSig] int MoveItems([MarshalAs(UnmanagedType.IUnknown)] object items, IShellItem destination);
            [PreserveSig] int CopyItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, IFileOperationProgressSink sink);
            [PreserveSig] int CopyItems([MarshalAs(UnmanagedType.IUnknown)] object items, IShellItem destination);
            [PreserveSig] int DeleteItem(IShellItem item, IFileOperationProgressSink sink);
            [PreserveSig] int DeleteItems([MarshalAs(UnmanagedType.IUnknown)] object items);
            [PreserveSig] int NewItem(IShellItem destination, uint attributes, [MarshalAs(UnmanagedType.LPWStr)] string name,
                [MarshalAs(UnmanagedType.LPWStr)] string templateName, IFileOperationProgressSink sink);
            [PreserveSig] int PerformOperations();
            [PreserveSig] int GetAnyOperationsAborted([MarshalAs(UnmanagedType.Bool)] out bool aborted);
        }

        [ComVisible(true), Guid("04B0F1A7-9490-44BC-96E1-4296A31252E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileOperationProgressSink
        {
            [PreserveSig] int StartOperations();
            [PreserveSig] int FinishOperations(int result);
            [PreserveSig] int PreRenameItem(uint flags, IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int PostRenameItem(uint flags, IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
            [PreserveSig] int PreMoveItem(uint flags, IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int PostMoveItem(uint flags, IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
            [PreserveSig] int PreCopyItem(uint flags, IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int PostCopyItem(uint flags, IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, int result, IShellItem created);
            [PreserveSig] int PreDeleteItem(uint flags, IShellItem item);
            [PreserveSig] int PostDeleteItem(uint flags, IShellItem item, int result, IShellItem recycledItem);
            [PreserveSig] int PreNewItem(uint flags, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name);
            [PreserveSig] int PostNewItem(uint flags, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name,
                [MarshalAs(UnmanagedType.LPWStr)] string templateName, uint attributes, int result, IShellItem created);
            [PreserveSig] int UpdateProgress(uint total, uint completed);
            [PreserveSig] int ResetTimer();
            [PreserveSig] int PauseTimer();
            [PreserveSig] int ResumeTimer();
        }

        [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
        private sealed class RecycleProgress : IFileOperationProgressSink
        {
            // The shell passes this flag only when it intends to send the item to the Recycle Bin.
            private const uint RecycleIfPossible = 0x80;
            private const int Abort = unchecked((int)0x80004004);
            private readonly string path;
            private readonly string expectedSha256;
            private readonly string expectedInode;
            private readonly long expectedModifiedTicks;

            public bool Recycled { get; private set; }
            public Exception VerificationError { get; private set; }

            public RecycleProgress(string path, string expectedSha256, string expectedInode, long expectedModifiedTicks)
            {
                this.path = path;
                this.expectedSha256 = expectedSha256;
                this.expectedInode = expectedInode;
                this.expectedModifiedTicks = expectedModifiedTicks;
            }

            public int StartOperations() => 0;
            public int FinishOperations(int result) => 0;
            public int PreRenameItem(uint flags, IShellItem item, string name) => Abort;
            public int PostRenameItem(uint flags, IShellItem item, string name, int result, IShellItem created) => 0;
            public int PreMoveItem(uint flags, IShellItem item, IShellItem destination, string name) => Abort;
            public int PostMoveItem(uint flags, IShellItem item, IShellItem destination, string name, int result, IShellItem created) => 0;
            public int PreCopyItem(uint flags, IShellItem item, IShellItem destination, string name) => Abort;
            public int PostCopyItem(uint flags, IShellItem item, IShellItem destination, string name, int result, IShellItem created) => 0;
            public int PreDeleteItem(uint flags, IShellItem item)
            {
                if ((flags & RecycleIfPossible) == 0) return Abort;
                try
                {
                    var evidence = DedupNativeV3.HashFile(path, false);
                    if (evidence.Identity.InodeKey != expectedInode || evidence.Identity.NumberOfLinks != 1
                        || evidence.Identity.LastWriteTimeUtcTicks != expectedModifiedTicks
                        || !String.Equals(evidence.SHA256, expectedSha256, StringComparison.OrdinalIgnoreCase))
                        throw new IOException("SAFETY_ABORT_DRIFT: The staged path has different identity, links, last-write time or checksum.");
                    return 0;
                }
                catch (Exception error) { VerificationError = error; return Abort; }
            }

            public int PostDeleteItem(uint flags, IShellItem item, int result, IShellItem recycledItem)
            {
                Recycled = result >= 0 && recycledItem != null;
                return 0;
            }

            public int PreNewItem(uint flags, IShellItem destination, string name) => Abort;
            public int PostNewItem(uint flags, IShellItem destination, string name, string templateName, uint attributes, int result, IShellItem created) => 0;
            public int UpdateProgress(uint total, uint completed) => 0;
            public int ResetTimer() => 0;
            public int PauseTimer() => 0;
            public int ResumeTimer() => 0;
        }

        public static void RecycleStagedPath(string path, string expectedSha256, string expectedInode, long expectedModifiedTicks)
        {
            path = Path.GetFullPath(path);
            string volume = Path.GetPathRoot(path);
            string relative = Path.GetRelativePath(volume, path);
            if (!relative.StartsWith("_DedupMaster_Quarantine\\", StringComparison.OrdinalIgnoreCase)
                || relative.Split('\\').Length < 3)
                throw new IOException("SAFETY_ABORT: Windows Shell recycle requires a staged quarantine file.");
            Exception failure = null;
            var shell = new Thread(() =>
            {
                try { Recycle(path, expectedSha256, expectedInode, expectedModifiedTicks); }
                catch (Exception error) { failure = error; }
            });
            shell.SetApartmentState(ApartmentState.STA);
            shell.IsBackground = true;
            shell.Start();
            shell.Join();
            if (failure != null)
                throw new IOException("Windows Shell could not prove Recycle Bin placement. " + failure.Message, failure);
        }

        private static void Recycle(string path, string expectedSha256, string expectedInode, long expectedModifiedTicks)
        {
            var clsid = new Guid("3AD05575-8857-4850-9277-11B85BDB8E09");
            Guid iid = typeof(IShellItem).GUID;
            var operation = (IFileOperation)Activator.CreateInstance(Type.GetTypeFromCLSID(clsid, true));
            IShellItem item = null;
            try
            {
                Marshal.ThrowExceptionForHR(SHCreateItemFromParsingName(path, IntPtr.Zero, ref iid, out item));
                Marshal.ThrowExceptionForHR(operation.SetOperationFlags(Silent | NoConfirmation | AllowUndo | NoErrorUi | RecycleOnDelete));
                var progress = new RecycleProgress(path, expectedSha256, expectedInode, expectedModifiedTicks);
                Marshal.ThrowExceptionForHR(operation.DeleteItem(item, progress));
                int result = operation.PerformOperations();
                if (progress.VerificationError != null) throw progress.VerificationError;
                Marshal.ThrowExceptionForHR(result);
                Marshal.ThrowExceptionForHR(operation.GetAnyOperationsAborted(out bool aborted));
                if (aborted || !progress.Recycled)
                    throw new IOException("The shell aborted deletion or did not return a recycled item.");
            }
            finally
            {
                if (item != null) Marshal.FinalReleaseComObject(item);
                Marshal.FinalReleaseComObject(operation);
            }
        }
    }
}
