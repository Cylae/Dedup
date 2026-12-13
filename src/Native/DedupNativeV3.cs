using System;
using System.Buffers;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace DedupMaster.Native
{
    public static class DedupNativeV3
    {
        private const uint GenericRead = 0x80000000;
        private const uint DeleteAccess = 0x00010000;
        private const uint ReadAttributes = 0x80;
        private const uint WriteAttributes = 0x100;
        private const uint TraverseDirectory = 0x20;
        private const uint ShareRead = 1;
        private const uint ShareWrite = 2;
        private const uint ShareAll = 7;
        private const uint OpenExisting = 3;
        private const uint OpenReparsePoint = 0x00200000;
        private const uint BackupSemantics = 0x02000000;
        private const uint SequentialScan = 0x08000000;
        private const uint UnsafeAttributes = 0x00001000 | 0x00040000 | 0x00400000 | 0x00000400;
        private const uint DirectoryAttribute = 0x10;
        private const int FileBasicInfoClass = 0;
        private static readonly IntPtr InvalidHandle = new IntPtr(-1);
        private const int SequentialBuffer = 4 * 1024 * 1024;
        private const int SampleBytes = 64 * 1024;

        [StructLayout(LayoutKind.Sequential)]
        internal struct FileInfo
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint Serial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FileBasicInfo
        {
            public long CreationTime, LastAccessTime, LastWriteTime, ChangeTime;
            public uint FileAttributes;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FindData
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint SizeHigh, SizeLow, Tag, Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string Alternate;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct AttributeData
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint SizeHigh, SizeLow;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct StreamData
        {
            public long Size;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)] public string Name;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
            uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateDirectoryW(string path, IntPtr security);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int informationClass,
            out FileBasicInfo info, uint length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileW(string path, out FindData data);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetFileAttributesExW(string path, int level, out AttributeData data);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FindClose(IntPtr search);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileNameW(string path, uint flags, ref uint length, StringBuilder name);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool FindNextFileNameW(IntPtr search, ref uint length, StringBuilder name);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumePathNameW(string path, StringBuilder root, uint capacity);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumeInformationW(string root, IntPtr name, uint nameCapacity,
            out uint serial, out uint componentLength, out uint flags, StringBuilder fileSystem, uint fileSystemCapacity);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateHardLinkW(string newPath, string existingPath, IntPtr security);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass, IntPtr data, uint length);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int informationClass,
            ref FileBasicInfo data, uint length);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstStreamW(string path, int level, out StreamData data, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool FindNextStreamW(IntPtr search, out StreamData data);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint QueryDosDeviceW(string deviceName, StringBuilder targetPath, int capacity);
        [DllImport("advapi32.dll")]
        private static extern uint GetSecurityInfo(SafeFileHandle file, int objectType, uint securityInformation,
            out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr descriptor);
        [DllImport("advapi32.dll")]
        private static extern int GetSecurityDescriptorLength(IntPtr descriptor);
        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        public sealed class FileMetadata
        {
            public uint Attributes { get; internal set; }
            public uint ReparseTag { get; internal set; }
            public long SizeBytes { get; internal set; }
            public long LastWriteTimeUtcTicks { get; internal set; }
            public string Name { get; internal set; }
        }

        public sealed class FileIdentity
        {
            public uint VolumeSerialNumber { get; internal set; }
            public uint FileIndexHigh { get; internal set; }
            public uint FileIndexLow { get; internal set; }
            public uint NumberOfLinks { get; internal set; }
            public long SizeBytes { get; internal set; }
            public long LastWriteTimeUtcTicks { get; internal set; }
            public long ChangeTime { get; internal set; }
            public string FileSystem { get; internal set; }
            public string VolumeRoot { get; internal set; }
            public string InodeKey => $"{VolumeSerialNumber:X8}:{FileIndexHigh:X8}{FileIndexLow:X8}";
        }

        public sealed class FileHashes
        {
            public string QuickHash { get; internal set; }
            public string SHA256 { get; internal set; }
            public string MD5 { get; internal set; }
            public FileIdentity Identity { get; internal set; }
        }

        private static Win32Exception Win32(string operation, string path)
        {
            int error = Marshal.GetLastWin32Error();
            return new Win32Exception(error, $"{operation}: {path}: {new Win32Exception(error).Message}");
        }

        private static long Combine(uint high, uint low) => unchecked((long)(((ulong)high << 32) | low));
        private static long Ticks(System.Runtime.InteropServices.ComTypes.FILETIME time) =>
            DateTime.FromFileTimeUtc(Combine((uint)time.dwHighDateTime, (uint)time.dwLowDateTime)).Ticks;

        private static string StripPrefix(string path)
        {
            if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) return @"\\" + path.Substring(8);
            return path.StartsWith(@"\\?\", StringComparison.OrdinalIgnoreCase) ? path.Substring(4) : path;
        }

        public static string LongPath(string path)
        {
            if (String.IsNullOrWhiteSpace(path)) throw new ArgumentException("A Windows path is required.");
            string clean = StripPrefix(path.Replace('/', '\\'));
            if (!Path.IsPathFullyQualified(clean) || clean.StartsWith(@"\\.\") || clean.StartsWith(@"\\?\"))
                throw new ArgumentException("A fully qualified DOS or UNC path is required.", nameof(path));
            clean = Path.GetFullPath(clean);
            string root = Path.GetPathRoot(clean);
            if (clean.Substring(root.Length).IndexOf(':') >= 0)
                throw new ArgumentException("Alternate streams are not accepted as paths.", nameof(path));
            if (clean.AsSpan().IndexOfAny("*?<>\"|") >= 0)
                throw new ArgumentException("Wildcard or ambiguous Windows path.", nameof(path));
            return clean.StartsWith(@"\\") ? @"\\?\UNC\" + clean.Substring(2) : @"\\?\" + clean;
        }

        public static bool IsUnsafe(uint attributes, uint tag) =>
            (attributes & UnsafeAttributes) != 0 || (tag & 0xFFFF0FFF) == 0x9000001A;

        public static string GetDosDeviceTarget(string name)
        {
            var target = new StringBuilder(32768);
            if (QueryDosDeviceW(name, target, target.Capacity) == 0) throw Win32("QueryDosDevice", name);
            return target.ToString();
        }

        public static FileMetadata GetMetadata(string path)
        {
            string full = Path.TrimEndingDirectorySeparator(LongPath(path));
            string clean = StripPrefix(full);
            if (String.Equals(Path.GetPathRoot(clean), clean, StringComparison.OrdinalIgnoreCase))
            {
                if (!GetFileAttributesExW(full, 0, out AttributeData root)) throw Win32("GetFileAttributesEx", full);
                return new FileMetadata { Attributes = root.Attributes, SizeBytes = Combine(root.SizeHigh, root.SizeLow),
                    LastWriteTimeUtcTicks = Ticks(root.Write) };
            }
            IntPtr search = FindFirstFileW(full, out FindData data);
            if (search == InvalidHandle) throw Win32("FindFirstFile", full);
            FindClose(search);
            return new FileMetadata { Attributes = data.Attributes, ReparseTag = data.Tag, Name = data.Name,
                SizeBytes = Combine(data.SizeHigh, data.SizeLow), LastWriteTimeUtcTicks = Ticks(data.Write) };
        }

        public static string GetVolumeRoot(string path)
        {
            string full = LongPath(path);
            var root = new StringBuilder(32768);
            if (!GetVolumePathNameW(full, root, (uint)root.Capacity)) throw Win32("GetVolumePathName", full);
            return StripPrefix(root.ToString());
        }

        private static FileInfo ReadInfo(SafeFileHandle handle, string path)
        {
            if (!GetFileInformationByHandle(handle, out FileInfo info)) throw Win32("GetFileInformationByHandle", path);
            return info;
        }

        public static void AssertSingleLink(SafeFileHandle handle)
        {
            ArgumentNullException.ThrowIfNull(handle);
            FileInfo info = ReadInfo(handle, "open file");
            if (info.Links != 1 || (info.Attributes & (UnsafeAttributes | DirectoryAttribute)) != 0)
                throw new IOException("SAFETY_ABORT: Expected an ordinary, non-cloud file with exactly one link.");
        }

        private static FileIdentity ReadIdentity(SafeFileHandle handle, string path)
        {
            FileInfo info = ReadInfo(handle, path);
            string root = GetVolumeRoot(path);
            var fileSystem = new StringBuilder(64);
            if (!GetVolumeInformationW(LongPath(root), IntPtr.Zero, 0, out uint serial, out _, out _,
                fileSystem, (uint)fileSystem.Capacity)) throw Win32("GetVolumeInformation", root);
            if (serial != info.Serial) throw new IOException($"Volume changed: {path}");
            string volumeFileSystem = fileSystem.ToString();
            long changeTime = 0;
            if ((info.Attributes & DirectoryAttribute) == 0 && volumeFileSystem == "NTFS" &&
                GetFileInformationByHandleEx(handle, FileBasicInfoClass, out FileBasicInfo basic, (uint)Marshal.SizeOf<FileBasicInfo>()))
                changeTime = Math.Max(0, basic.ChangeTime);
            return new FileIdentity { VolumeSerialNumber = info.Serial, FileIndexHigh = info.IndexHigh,
                FileIndexLow = info.IndexLow, NumberOfLinks = info.Links, SizeBytes = Combine(info.SizeHigh, info.SizeLow),
                LastWriteTimeUtcTicks = Ticks(info.Write), ChangeTime = changeTime, FileSystem = volumeFileSystem, VolumeRoot = root };
        }

        private static SafeFileHandle OpenFile(string path, uint access, uint share)
        {
            FileMetadata metadata = GetMetadata(path);
            if (IsUnsafe(metadata.Attributes, metadata.ReparseTag) || (metadata.Attributes & DirectoryAttribute) != 0)
                throw new IOException($"Unsafe file attributes: {path}");
            SafeFileHandle handle = CreateFileW(path, access, share, IntPtr.Zero, OpenExisting,
                OpenReparsePoint | SequentialScan, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                Win32Exception error = Win32("CreateFile", path);
                handle.Dispose();
                throw error;
            }
            try
            {
                if ((ReadInfo(handle, path).Attributes & (UnsafeAttributes | DirectoryAttribute)) != 0)
                    throw new IOException($"Unsafe opened file attributes: {path}");
                return handle;
            }
            catch { handle.Dispose(); throw; }
        }

        public static FileIdentity GetIdentity(string path)
        {
            string full = LongPath(path);
            using var guard = new DirectoryGuards();
            guard.HoldParents(full);
            using (SafeFileHandle handle = OpenFile(full, ReadAttributes, ShareAll))
                return ReadIdentity(handle, full);
        }

        public static string[] GetHardlinkPaths(string path)
        {
            string full = LongPath(path);
            using var guard = new DirectoryGuards();
            guard.HoldParents(full);
            using var handle = OpenFile(full, ReadAttributes, ShareAll);
            FileIdentity identity = ReadIdentity(handle, full);
            if (identity.NumberOfLinks <= 1) return new[] { StripPrefix(full) };
            var names = new List<string>();
            var name = new StringBuilder(32768);
            uint length = (uint)name.Capacity;
            IntPtr search = FindFirstFileNameW(full, 0, ref length, name);
            if (search == InvalidHandle) throw Win32("FindFirstFileName", full);
            try
            {
                do
                {
                    names.Add(Path.Combine(identity.VolumeRoot, name.ToString().TrimStart('\\')));
                    name.Clear();
                    length = (uint)name.Capacity;
                }
                while (FindNextFileNameW(search, ref length, name));
                if (Marshal.GetLastWin32Error() != 38) throw Win32("FindNextFileName", full);
            }
            finally { FindClose(search); }
            FileIdentity current = GetIdentity(full);
            if (names.Count != identity.NumberOfLinks || current.NumberOfLinks != names.Count ||
                current.InodeKey != identity.InodeKey)
                throw new IOException($"Hardlink graph changed while being enumerated: {full}");
            return names.ToArray();
        }

        private sealed class DirectoryGuards : IDisposable
        {
            private readonly Dictionary<string, SafeFileHandle> handles =
                new Dictionary<string, SafeFileHandle>(StringComparer.OrdinalIgnoreCase);

            public void HoldParents(string path)
            {
                string clean = StripPrefix(path);
                string parent = Path.GetDirectoryName(clean);
                var parents = new Stack<string>();
                while (parent != null && !String.Equals(parent, Path.GetPathRoot(parent), StringComparison.OrdinalIgnoreCase))
                {
                    parents.Push(parent);
                    parent = Path.GetDirectoryName(parent);
                }
                foreach (string directory in parents)
                {
                    if (handles.ContainsKey(directory)) continue;
                    handles.Add(directory, OpenDirectory(LongPath(directory), ReadAttributes));
                }
            }

            public void Dispose()
            {
                foreach (SafeFileHandle handle in handles.Values) handle.Dispose();
            }
        }

        public sealed class FileLease : IDisposable
        {
            private readonly string path;
            private readonly DirectoryGuards guards = new DirectoryGuards();
            private readonly FileStream stream;
            internal SafeFileHandle Handle { get; }
            public FileIdentity Identity { get; }

            internal FileLease(string full, bool deleteAccess, bool writeAttributes = false)
            {
                path = full;
                try
                {
                    guards.HoldParents(path);
                    Handle = OpenFile(path, GenericRead | (deleteAccess ? DeleteAccess : 0) |
                        (writeAttributes ? WriteAttributes : 0), ShareRead);
                    Identity = ReadIdentity(Handle, path);
                    stream = new FileStream(Handle, FileAccess.Read, 1, false);
                }
                catch { Handle?.Dispose(); guards.Dispose(); throw; }
            }

            public FileHashes Hash(bool quick) => Hash(quick, CancellationToken.None);

            internal FileHashes Hash(bool quick, CancellationToken cancellationToken)
            {
                cancellationToken.ThrowIfCancellationRequested();
                stream.Position = 0;
                bool sample = quick && Identity.SizeBytes > 2 * SampleBytes;
                int capacity = quick ? 2 * SampleBytes : SequentialBuffer;
                byte[] buffer = ArrayPool<byte>.Shared.Rent(capacity);
                try
                {
                    using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                    using var md5 = sample ? null : IncrementalHash.CreateHash(HashAlgorithmName.MD5);
                    if (sample)
                    {
                        stream.ReadExactly(buffer, 0, SampleBytes);
                        cancellationToken.ThrowIfCancellationRequested();
                        stream.Position = Identity.SizeBytes - SampleBytes;
                        stream.ReadExactly(buffer, SampleBytes, SampleBytes);
                        sha.AppendData(buffer, 0, 2 * SampleBytes);
                    }
                    else
                    {
                        long total = 0;
                        while (total < Identity.SizeBytes)
                        {
                            cancellationToken.ThrowIfCancellationRequested();
                            int count = (int)Math.Min(capacity, Identity.SizeBytes - total);
                            stream.ReadExactly(buffer, 0, count);
                            sha.AppendData(buffer, 0, count);
                            md5.AppendData(buffer, 0, count);
                            total += count;
                        }
                        if (stream.ReadByte() != -1) throw new IOException($"File grew during hashing: {path}");
                    }
                    cancellationToken.ThrowIfCancellationRequested();
                    VerifyMetadata();
                    string digest = Convert.ToHexString(sha.GetHashAndReset());
                    return new FileHashes { Identity = Identity, QuickHash = quick ? digest : null,
                        SHA256 = sample ? null : digest, MD5 = sample ? null : Convert.ToHexString(md5.GetHashAndReset()) };
                }
                finally { ArrayPool<byte>.Shared.Return(buffer, clearArray: true); }
            }

            internal void VerifyMetadata(uint? expectedLinks = null)
            {
                FileInfo current = ReadInfo(Handle, path);
                if (Ticks(current.Write) != Identity.LastWriteTimeUtcTicks ||
                    Combine(current.SizeHigh, current.SizeLow) != Identity.SizeBytes ||
                    (current.Attributes & (UnsafeAttributes | DirectoryAttribute)) != 0 ||
                    (expectedLinks.HasValue && current.Links != expectedLinks.Value))
                    throw new IOException($"SAFETY_ABORT_DRIFT: File metadata or link count changed: {path}");
            }

            public void Dispose()
            {
                stream.Dispose();
                guards.Dispose();
            }
        }

        public static FileLease OpenVerifiedFile(string path) => new FileLease(LongPath(path), false);

        public static FileHashes HashFile(string path, bool quick) => HashFile(path, quick, CancellationToken.None);

        public static FileHashes HashFile(string path, bool quick, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            using (FileLease lease = OpenVerifiedFile(path)) return lease.Hash(quick, cancellationToken);
        }

        private static void RequireDigest(FileLease lease, string sha256, string inode, long? expectedTicks)
        {
            if (String.IsNullOrEmpty(sha256) || (!String.IsNullOrEmpty(inode) && lease.Identity.InodeKey != inode) ||
                (expectedTicks.HasValue && lease.Identity.LastWriteTimeUtcTicks != expectedTicks.Value) ||
                !String.Equals(lease.Hash(false).SHA256, sha256, StringComparison.OrdinalIgnoreCase))
                throw new IOException("SAFETY_ABORT_DRIFT: File identity, modification time or SHA-256 changed.");
        }

        private static void Rename(SafeFileHandle source, string destination)
        {
            byte[] name = Encoding.Unicode.GetBytes(destination);
            int word = IntPtr.Size;
            int nameLengthOffset = 2 * word;
            int nameOffset = nameLengthOffset + sizeof(int);
            // The Windows rename implementation expects a terminating WCHAR after the counted name.
            byte[] data = new byte[nameOffset + name.Length + sizeof(char)];
            Array.Copy(BitConverter.GetBytes(name.Length), 0, data, nameLengthOffset, sizeof(int));
            Array.Copy(name, 0, data, nameOffset, name.Length);
            IntPtr buffer = Marshal.AllocHGlobal(data.Length);
            try
            {
                Marshal.Copy(data, 0, buffer, data.Length);
                if (!SetFileInformationByHandle(source, 3, buffer, (uint)data.Length))
                    throw Win32("SetFileInformationByHandle(FileRenameInfo)", destination);
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        private static void RequirePeerPaths(string path, string[] expected, string addedPath = null)
        {
            if (expected == null) return;
            var peers = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string peer in expected) peers.Add(LongPath(peer));
            if (addedPath != null) peers.Add(LongPath(addedPath));
            string[] current = GetHardlinkPaths(path);
            if (current.Length != peers.Count)
                throw new IOException($"SAFETY_ABORT_DRIFT: Hardlink peers changed: {path}");
            foreach (string peer in current)
                if (!peers.Remove(LongPath(peer)))
                    throw new IOException($"SAFETY_ABORT_DRIFT: Hardlink peers changed: {path}");
        }

        public static void MoveVerifiedFile(string source, string destination, string expectedSha256, string expectedInodeKey)
            => MoveVerifiedFile(source, destination, expectedSha256, expectedInodeKey, null);

        public static void MoveVerifiedFile(string source, string destination, string expectedSha256, string expectedInodeKey,
            string[] expectedPeers)
            => MoveVerifiedFile(source, destination, expectedSha256, expectedInodeKey, expectedPeers, null);

        public static void MoveVerifiedFile(string source, string destination, string expectedSha256, string expectedInodeKey,
            string[] expectedPeers, long? expectedLastWriteTicks)
        {
            string target = LongPath(destination);
            using var guard = new DirectoryGuards();
            guard.HoldParents(target);
            using var lease = new FileLease(LongPath(source), true);
            RequireDigest(lease, expectedSha256, expectedInodeKey, expectedLastWriteTicks);
            RequirePeerPaths(source, expectedPeers);
            lease.VerifyMetadata(lease.Identity.NumberOfLinks);
            Rename(lease.Handle, target);
        }

        private static SafeFileHandle OpenDirectory(string path, uint access)
        {
            // Recall-on-open can be visible only in the directory enumeration result.
            FileMetadata metadata = GetMetadata(path);
            if (IsUnsafe(metadata.Attributes, metadata.ReparseTag) || (metadata.Attributes & DirectoryAttribute) == 0)
                throw new IOException($"Unsafe directory: {path}");
            // A metadata-only handle does not participate in NTFS sharing checks.
            // TRAVERSE pins the name without requesting list access on this handle.
            // Renaming a child needs shared write access to its parent, but not shared delete.
            SafeFileHandle handle = CreateFileW(path, access | TraverseDirectory, ShareRead | ShareWrite, IntPtr.Zero,
                OpenExisting, BackupSemantics | OpenReparsePoint, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                Win32Exception error = Win32("Open directory", path);
                handle.Dispose();
                throw error;
            }
            try
            {
                uint attributes = ReadInfo(handle, path).Attributes;
                if ((attributes & (UnsafeAttributes | DirectoryAttribute)) != DirectoryAttribute)
                    throw new IOException($"Unsafe directory: {path}");
                return handle;
            }
            catch { handle.Dispose(); throw; }
        }

        public static string GetDirectoryInodeKey(string path)
        {
            string full = LongPath(path);
            using var guard = new DirectoryGuards();
            guard.HoldParents(full);
            using var directory = OpenDirectory(full, ReadAttributes);
            return ReadIdentity(directory, full).InodeKey;
        }

        public sealed class DirectoryLease : IDisposable
        {
            private readonly DirectoryGuards guards = new DirectoryGuards();
            private readonly SafeFileHandle directory;
            public string InodeKey { get; }

            internal DirectoryLease(string path, string expectedInodeKey, bool create)
            {
                string full = LongPath(path);
                try
                {
                    guards.HoldParents(full);
                    if (create && !CreateDirectoryW(full, IntPtr.Zero))
                    {
                        Win32Exception error = Win32("CreateDirectory", full);
                        if (error.NativeErrorCode == 80 || error.NativeErrorCode == 183)
                            throw new IOException($"SAFETY_ABORT_DRIFT: Migration destination was occupied: {path}", error);
                        throw error;
                    }
                    directory = OpenDirectory(full, ReadAttributes);
                    InodeKey = ReadIdentity(directory, full).InodeKey;
                    if (expectedInodeKey != null && InodeKey != expectedInodeKey)
                        throw new IOException($"SAFETY_ABORT_DRIFT: Directory identity changed: {path}");
                }
                catch { directory?.Dispose(); guards.Dispose(); throw; }
            }

            public void Dispose()
            {
                directory.Dispose();
                guards.Dispose();
            }
        }

        public static DirectoryLease OpenVerifiedDirectory(string path, string expectedInodeKey)
            => new DirectoryLease(path, expectedInodeKey, false);

        public static DirectoryLease CreateNewDirectory(string path)
            => new DirectoryLease(path, null, true);

        public static void MoveDirectory(string source, string destination, string expectedInodeKey)
        {
            string from = LongPath(source);
            string to = LongPath(destination);
            using var guard = new DirectoryGuards();
            guard.HoldParents(from);
            guard.HoldParents(to);
            using var directory = OpenDirectory(from, ReadAttributes | DeleteAccess);
            if (String.IsNullOrEmpty(expectedInodeKey) || ReadIdentity(directory, from).InodeKey != expectedInodeKey)
                throw new IOException($"SAFETY_ABORT_DRIFT: Directory identity changed: {from}");
            Rename(directory, to);
        }

        private static void RemoveLink(SafeFileHandle handle, string path)
        {
            IntPtr data = Marshal.AllocHGlobal(sizeof(int));
            try
            {
                // Delete the staged name without changing shared attributes on its inode.
                Marshal.WriteInt32(data, 0x01 | 0x02 | 0x10);
                if (!SetFileInformationByHandle(handle, 21, data, sizeof(int)))
                    throw Win32("SetFileInformationByHandle(FileDispositionInfoEx)", path);
            }
            finally { Marshal.FreeHGlobal(data); }
        }

        private static void SetAttributes(SafeFileHandle handle, string path, uint attributes)
        {
            // Zero timestamps preserve the existing values. A zero attribute mask
            // means no change, so use NORMAL when the last flag is cleared.
            var basic = new FileBasicInfo { FileAttributes = attributes == 0 ? (uint)FileAttributes.Normal : attributes };
            if (!SetFileInformationByHandle(handle, FileBasicInfoClass, ref basic, (uint)Marshal.SizeOf<FileBasicInfo>()))
                throw Win32("SetFileInformationByHandle(FileBasicInfo)", path);
        }

        private static void RemoveSoleBackup(SafeFileHandle handle, string backup)
        {
            FileInfo current = ReadInfo(handle, backup);
            if (current.Links != 1 || (current.Attributes & UnsafeAttributes) != 0)
                throw new IOException("SAFETY_ABORT_DRIFT: The backup gained a peer or became unsafe.");
            const uint flags = (uint)(FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.System);
            bool change = (current.Attributes & flags) != 0;
            if (change) SetAttributes(handle, backup, current.Attributes & ~flags);
            try { RemoveLink(handle, backup); }
            catch
            {
                if (change) SetAttributes(handle, backup, current.Attributes);
                throw;
            }
        }

        public static bool HasNamedStreams(string path) => HasNamedStreams(path, false);

        private static bool HasNamedStreams(string path, bool requireNtfs)
        {
            path = LongPath(path);
            IntPtr search = FindFirstStreamW(path, 0, out StreamData data, 0);
            if (search == InvalidHandle)
            {
                int error = Marshal.GetLastWin32Error();
                // ERROR_INVALID_PARAMETER can indicate a volume without stream support.
                // A failed enumeration on an NTFS hardlink candidate is never proof of absence.
                if (error == 38 || (error == 87 && !requireNtfs)) return false;
                throw Win32("FindFirstStream", path);
            }
            try
            {
                do
                {
                    if (data.Name != "::$DATA") return true;
                }
                while (FindNextStreamW(search, out data));
                if (Marshal.GetLastWin32Error() != 38) throw Win32("FindNextStream", path);
                return false;
            }
            finally { FindClose(search); }
        }

        public static void ReplaceWithHardlinkAtomic(string duplicate, string canonical, string backupPath, string expectedSha256)
            => ReplaceWithHardlinkAtomic(duplicate, canonical, backupPath, expectedSha256, null, null);

        private static byte[] ReadEffectiveSecurity(SafeFileHandle file)
        {
            const int FileObject = 1;
            const uint OwnerGroupAndDacl = 0x07;
            uint result = GetSecurityInfo(file, FileObject, OwnerGroupAndDacl, out _, out _, out _, out _, out IntPtr descriptor);
            if (result != 0) throw new Win32Exception((int)result);
            try
            {
                var bytes = new byte[GetSecurityDescriptorLength(descriptor)];
                Marshal.Copy(descriptor, bytes, 0, bytes.Length);
                return bytes;
            }
            finally { LocalFree(descriptor); }
        }

        public static void ReplaceWithHardlinkAtomic(string duplicate, string canonical, string backupPath,
            string expectedSha256, string expectedDuplicateInode, string expectedCanonicalInode)
            => ReplaceWithHardlinkAtomic(duplicate, canonical, backupPath, expectedSha256, expectedDuplicateInode,
                expectedCanonicalInode, null);

        public static void ReplaceWithHardlinkAtomic(string duplicate, string canonical, string backupPath,
            string expectedSha256, string expectedDuplicateInode, string expectedCanonicalInode, string[] expectedCanonicalPeers)
            => ReplaceWithHardlinkAtomic(duplicate, canonical, backupPath, expectedSha256, expectedDuplicateInode,
                expectedCanonicalInode, expectedCanonicalPeers, null, null);

        public static void ReplaceWithHardlinkAtomic(string duplicate, string canonical, string backupPath,
            string expectedSha256, string expectedDuplicateInode, string expectedCanonicalInode, string[] expectedCanonicalPeers,
            long? expectedDuplicateTicks, long? expectedCanonicalTicks)
            => ReplaceWithHardlinkCore(duplicate, canonical, backupPath, expectedSha256, expectedDuplicateInode,
                expectedCanonicalInode, expectedCanonicalPeers, expectedDuplicateTicks, expectedCanonicalTicks,
                (newPath, existingPath) => CreateHardLinkW(newPath, existingPath, IntPtr.Zero));

        private static void ReplaceWithHardlinkCore(string duplicate, string canonical, string backupPath,
            string expectedSha256, string expectedDuplicateInode, string expectedCanonicalInode,
            string[] expectedCanonicalPeers, long? expectedDuplicateTicks, long? expectedCanonicalTicks,
            Func<string, string, bool> createLink)
        {
            string target = LongPath(duplicate);
            string survivor = LongPath(canonical);
            string backup = LongPath(backupPath);
            if (String.Equals(target, survivor, StringComparison.OrdinalIgnoreCase) ||
                String.Equals(target, backup, StringComparison.OrdinalIgnoreCase) ||
                String.Equals(survivor, backup, StringComparison.OrdinalIgnoreCase) ||
                !String.Equals(Path.GetDirectoryName(target), Path.GetDirectoryName(backup), StringComparison.OrdinalIgnoreCase))
                throw new IOException("SAFETY_ABORT: Hardlink paths must be distinct and the backup must be a sibling.");

            using var original = new FileLease(target, true, writeAttributes: true);
            using var keeper = new FileLease(survivor, false);
            string keeperInode = keeper.Identity.InodeKey;
            if (original.Identity.FileSystem != "NTFS" || keeper.Identity.FileSystem != "NTFS" ||
                original.Identity.VolumeSerialNumber != keeper.Identity.VolumeSerialNumber ||
                !String.Equals(original.Identity.VolumeRoot, keeper.Identity.VolumeRoot, StringComparison.OrdinalIgnoreCase) ||
                original.Identity.InodeKey == keeperInode || keeper.Identity.NumberOfLinks >= 1023 ||
                original.Identity.NumberOfLinks != 1)
                throw new IOException("SAFETY_ABORT: Hardlink requires distinct NTFS inodes, a sole target link and a survivor below 1023 links.");
            RequireDigest(original, expectedSha256, expectedDuplicateInode, expectedDuplicateTicks);
            RequireDigest(keeper, expectedSha256, expectedCanonicalInode, expectedCanonicalTicks);
            if (HasNamedStreams(target, true) || HasNamedStreams(survivor, true))
                throw new IOException("SAFETY_ABORT: Alternate data stream on a hardlink candidate.");
            byte[] expectedSecurity = ReadEffectiveSecurity(original.Handle);
            if (!expectedSecurity.AsSpan().SequenceEqual(ReadEffectiveSecurity(keeper.Handle)))
                throw new IOException("SAFETY_ABORT: Hardlink candidates have different owners, groups, or access rules.");
            RequirePeerPaths(survivor, expectedCanonicalPeers);
            keeper.VerifyMetadata(keeper.Identity.NumberOfLinks);
            original.VerifyMetadata(1);
            Rename(original.Handle, backup);
            bool created = false;
            try
            {
                if (!createLink(target, survivor)) throw Win32("CreateHardLink", target);
                created = true;
                if (GetIdentity(target).InodeKey != keeperInode)
                    throw new IOException("Hardlink verification did not match the canonical inode.");
                RequirePeerPaths(survivor, expectedCanonicalPeers, target);
                RequirePeerPaths(backup, new[] { backup });
                // Sharing protects the unnamed data stream, not all NTFS metadata or alternate streams.
                // The old inode is still recoverable here, so reject concurrent edits before unlinking it.
                if (HasNamedStreams(backup, true) || HasNamedStreams(survivor, true) ||
                    !expectedSecurity.AsSpan().SequenceEqual(ReadEffectiveSecurity(original.Handle)) ||
                    !expectedSecurity.AsSpan().SequenceEqual(ReadEffectiveSecurity(keeper.Handle)))
                    throw new IOException("SAFETY_ABORT_DRIFT: Alternate streams or access rules changed during hardlink replacement.");
                keeper.VerifyMetadata(keeper.Identity.NumberOfLinks + 1);
                original.VerifyMetadata(1);
                RemoveSoleBackup(original.Handle, backup);
            }
            catch (Exception operationError)
            {
                try
                {
                    if (created)
                    {
                        keeper.Dispose();
                        using (SafeFileHandle partial = OpenFile(target, DeleteAccess | ReadAttributes, ShareRead))
                        {
                            if (ReadIdentity(partial, target).InodeKey != keeperInode)
                                throw new IOException("A different file now occupies the target path.");
                            RemoveLink(partial, target);
                        }
                    }
                    Rename(original.Handle, target);
                }
                catch (Exception rollbackError)
                {
                    throw new AggregateException($"Hardlink rollback requires recovery from {backup}", operationError, rollbackError);
                }
                throw;
            }
        }
    }
}
