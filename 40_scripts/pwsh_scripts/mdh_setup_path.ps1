# Shared only by the installer and offline updater. Keep logical paths for MDH.
if (!('MdhSetupPaths' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public sealed class MdhSetupPaths : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    struct FileId { public ulong Volume, Low, High; }

    [DllImport("kernel32.dll", EntryPoint="CreateFileW", CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFileNative(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);
    // Validated absolute paths can exceed MAX_PATH once backup names are appended.
    // Keep logical paths unchanged; only the native open uses extended syntax.
    static SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template) {
        string native = path.StartsWith(@"\\?\", StringComparison.Ordinal) ? path : @"\\?\" + path;
        return CreateFileNative(native, access, share, security, creation, flags, template);
    }
    [StructLayout(LayoutKind.Sequential)]
    struct LegacyInfo {
        public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh,
            WriteLow, WriteHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [StructLayout(LayoutKind.Sequential, Size=24)]
    struct Descriptor { public uint Size, Type; public ulong Index; }
    [DllImport("kernel32.dll")]
    static extern bool GetFileInformationByHandle(SafeFileHandle h, out LegacyInfo info);
    [DllImport("kernel32.dll")]
    static extern SafeFileHandle OpenFileById(SafeFileHandle volume, ref Descriptor id,
        uint access, uint share, IntPtr security, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandleEx(SafeFileHandle h, int kind, out FileId id, uint size);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder path, uint size, uint flags);

    public static string FinalPath(SafeFileHandle handle, bool guid) {
        var path = new StringBuilder(32768);
        uint n = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, guid ? 1u : 0u);
        if (n == 0 || n >= path.Capacity) throw new IOException("実パスを確認できません。");
        return path.ToString();
    }

    static string LegacyKey(SafeFileHandle h, out ulong index) {
        if (!GetFileInformationByHandle(h, out var info) || info.Volume == 0 ||
            (info.Attributes & 0x410) != 0x10 || (info.CreatedLow | info.CreatedHigh) == 0)
            throw new IOException("保存先の属性を確認できません。");
        index = ((ulong)info.IndexHigh << 32) | info.IndexLow;
        if (index == 0 || index == ulong.MaxValue) throw new IOException("無効なファイルIDです。");
        return $"legacy:{info.Volume:X8}{index:X16}{info.CreatedHigh:X8}{info.CreatedLow:X8}";
    }

    static string Key(SafeFileHandle h, bool link) {
        if (h.IsInvalid) throw new IOException("保存先を開けません。");
        if (GetFileInformationByHandleEx(h, 18, out var id, 24)) {
            if (id.Volume == 0 || (id.Low | id.High) == 0 || (id.Low & id.High) == ulong.MaxValue) throw new IOException("無効なファイルIDです。");
            return $"id128:{id.Volume:X16}{id.Low:X16}{id.High:X16}|" + FinalPath(h, true);
        }
        int error = Marshal.GetLastWin32Error();
        if (link || (error != 1 && error != 50 && error != 87))
            throw new IOException("保存先の識別情報を確認できません。");

        // Require an independent lookup by ID. A stable value derived from a path is insufficient.
        string key = LegacyKey(h, out ulong index);
        string resolved = FinalPath(h, true);
        var descriptor = new Descriptor { Size = 24, Type = 0, Index = index };
        using (var check = OpenFileById(h, ref descriptor, 0, 7, IntPtr.Zero, DirectoryFlag)) {
            if (check.IsInvalid || key != LegacyKey(check, out _) || resolved != FinalPath(check, true))
                throw new IOException("保存先をファイルIDで再確認できません。");
        }
        return key + "|" + resolved;
    }

    readonly bool profileCloud;
    public MdhSetupPaths() : this(false) { }
    public MdhSetupPaths(bool profileCloudDirectories) { profileCloud = profileCloudDirectories; }
    [StructLayout(LayoutKind.Sequential)]
    struct AttributeTag { public uint Attributes, Tag; }
    [DllImport("kernel32.dll", EntryPoint="GetFileInformationByHandleEx")]
    static extern bool GetAttributeTag(SafeFileHandle h, int kind, out AttributeTag info, uint size);
    public static bool IsCloudDirectory(uint attributes, uint tag) {
        return (attributes & 0x410) == 0x410 && (tag & 0xffff0fff) == 0x9000001a;
    }
    static AttributeTag Metadata(SafeFileHandle h, string path) {
        Confirm(!h.IsInvalid,path);
        Confirm(GetAttributeTag(h,9,out var info,8),path);
        return info;
    }
    readonly System.Collections.Generic.Dictionary<string,uint> cloudTags =
        new System.Collections.Generic.Dictionary<string,uint>(Same);
    string HoldCloud(string path, FileAttributes attributes, string actual) {
        // Metadata-only opens; never read placeholder data or enumerate its children.
        const uint flags = DirectoryFlag | NoFollow | 0x00100000;
        using (var current=CreateFileW(path,0x80,3,IntPtr.Zero,3,flags,IntPtr.Zero)) {
            var info=Metadata(current,path);
            Confirm(IsCloudDirectory(info.Attributes,info.Tag) && info.Attributes==(uint)attributes,path);
            string key=Key(current,true);
            Confirm(Same.Equals(FinalPath(current,true),actual),path);
            if (!pins.TryGetValue(path,out var held)) {
                held=CreateFileW(path,0x80,3,IntPtr.Zero,3,flags,IntPtr.Zero);
                pins.Add(path,held); ids.Add(path,key); cloudTags.Add(path,info.Tag);
            }
            var pinned=Metadata(held,path);
            Confirm(cloudTags.ContainsKey(path) && cloudTags[path]==info.Tag &&
                pinned.Tag==info.Tag && pinned.Attributes==info.Attributes && Key(held,true)==key && ids[path]==key,path);
            using (var followed=CreateFileW(path,0x80,3,IntPtr.Zero,3,DirectoryFlag|0x00100000,IntPtr.Zero)) {
                var operated=Metadata(followed,path);
                Confirm(operated.Attributes==info.Attributes && operated.Tag==info.Tag &&
                    Key(followed,true)==key && Same.Equals(FinalPath(followed,true),actual),path);
            }
            return actual;
        }
    }

    const uint DirectoryFlag = 0x02000000, NoFollow = 0x00200000;
    static readonly StringComparer Same = StringComparer.OrdinalIgnoreCase;
    readonly System.Collections.Generic.Dictionary<string,SafeFileHandle> pins =
        new System.Collections.Generic.Dictionary<string,SafeFileHandle>(Same);
    readonly System.Collections.Generic.Dictionary<string,string> ids =
        new System.Collections.Generic.Dictionary<string,string>(Same);
    readonly System.Collections.Generic.Dictionary<string,string> mounts =
        new System.Collections.Generic.Dictionary<string,string>(Same);

    [DllImport("kernel32.dll")]
    static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr input, int size,
        byte[] data, int capacity, out int count, IntPtr asyncPtr);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern bool GetVolumeInformationW(string root, IntPtr label, int length,
        IntPtr serial, IntPtr component, IntPtr flags, StringBuilder fs, int capacity);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern uint GetDriveTypeW(string root);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern bool GetDiskFreeSpaceExW(string dir, out ulong available, IntPtr total, IntPtr free);

    static void Confirm(bool ok, string path) {
        if (!ok) throw new IOException("Unconfirmed local path: " + path);
    }
    static string Junction(SafeFileHandle h, string path) {
        var data = new byte[16384];
        // FSCTL_GET_REPARSE_POINT, IO_REPARSE_TAG_MOUNT_POINT only.
        Confirm(DeviceIoControl(h, 0x900a8, IntPtr.Zero, 0, data, data.Length, out int n, IntPtr.Zero)
            && n >= 16 && BitConverter.ToUInt32(data,0) == 0xa0000003, path);
        int offset = 16 + BitConverter.ToUInt16(data,8), size = BitConverter.ToUInt16(data,10);
        Confirm(offset + size <= n && size % 2 == 0, path);
        string dest = Encoding.Unicode.GetString(data, offset, size);
        Confirm(dest.StartsWith(@"\??\",StringComparison.Ordinal),path);
        dest = dest.Substring(4);
        if (dest.StartsWith("Volume{", StringComparison.OrdinalIgnoreCase)) dest = @"\\?\" + dest;
        Confirm(System.Text.RegularExpressions.Regex.IsMatch(dest,
            @"^(?:[A-Za-z]:|\\\\\?\\Volume\{[0-9a-fA-F-]{36}\})\\")
            && !dest.Contains('/') && Same.Equals(Path.GetFullPath(dest),dest), path);
        return Path.TrimEndingDirectorySeparator(dest);
    }

    // Keep no-delete handles, including the junction itself. Reopen for independent ID checks.
    string Hold(string path, bool link) {
        using (var current = CreateFileW(path,0x80,link ? 1u : 3u,IntPtr.Zero,3,DirectoryFlag|NoFollow,IntPtr.Zero)) {
            Confirm(!current.IsInvalid,path);
            string key = Key(current,link);
            if (!pins.TryGetValue(path,out var held)) {
                held = CreateFileW(path,0x80,link ? 1u : 3u,IntPtr.Zero,3,DirectoryFlag|NoFollow,IntPtr.Zero);
                pins.Add(path,held);
                ids.Add(path,key);
            }
            Confirm(!held.IsInvalid && ids[path] == key && Key(held,link) == key,path);
            return link ? Junction(current,path) : FinalPath(current,true);
        }
    }
    static string Append(string parent,string part) => parent.TrimEnd('\\') + "\\" + part;

    // Walk from the drive root. Never resolve a second link inside a junction target.
    string Walk(string path, bool register, bool target, bool checkFile) {
        string drive=Path.GetPathRoot(path);
        bool guid=drive.StartsWith(@"\\?\Volume{",StringComparison.OrdinalIgnoreCase);
        Confirm((target && guid) || (drive.Length==3 && drive[1]==':'),path);
        string actual=Hold(drive,false);
        if (!guid) Confirm(Same.Equals(FinalPath(pins[drive],false),@"\\?\"+drive),drive);
        string cursor=drive;
        bool missing=false, crossed=false;
        foreach (string part in path.Substring(drive.Length).Split('\\',StringSplitOptions.RemoveEmptyEntries)) {
            Confirm(part!="." && part!=".." && !part.EndsWith(".") && !part.EndsWith(" ") &&
                    part.IndexOfAny(new[]{':','/','~','*','?'})<0,path);
            cursor=Append(cursor,part);
            actual=Append(actual,part);
            if (missing) continue;
            FileAttributes attr;
            try { attr=File.GetAttributes(cursor); }
            catch (Exception e) when (e is FileNotFoundException || e is DirectoryNotFoundException) {
                Confirm(!pins.ContainsKey(cursor) && !register && !target,cursor);
                missing=true;
                continue;
            }
            if ((attr & FileAttributes.ReparsePoint)!=0) {
                if (profileCloud && !register && !target && (attr & FileAttributes.Directory)!=0) {
                    using (var probe=CreateFileW(cursor,0x80,3,IntPtr.Zero,3,DirectoryFlag|NoFollow|0x00100000,IntPtr.Zero)) {
                        var info=Metadata(probe,cursor);
                        Confirm(info.Attributes==(uint)attr,cursor);
                        if (IsCloudDirectory(info.Attributes,info.Tag)) {
                            actual=HoldCloud(cursor,attr,actual);
                            continue;
                        }
                    }
                }
                if (target || crossed || Same.Equals(cursor,path) || (!register && !mounts.ContainsKey(cursor)))
                    throw new IOException("未許可のリンク ReparsePoint: "+cursor);
                crossed=true;
                string dest=Hold(cursor,true);
                if (mounts.TryGetValue(cursor,out var prior)) Confirm(Same.Equals(prior,dest),cursor);
                else mounts.Add(cursor,dest);
                actual=Walk(dest,false,true,false);
                using (var followed=CreateFileW(cursor,0x80,3,IntPtr.Zero,3,DirectoryFlag,IntPtr.Zero)) {
                    Confirm(!followed.IsInvalid && Same.Equals(FinalPath(followed,true),actual)
                        && Key(followed,false)==ids[dest],cursor);
                }
            } else if ((attr & FileAttributes.Directory)!=0) {
                Confirm(!cloudTags.ContainsKey(cursor),cursor);
                Confirm(Same.Equals(Hold(cursor,false),actual),cursor);
            } else {
                Confirm(!register && !target && Same.Equals(cursor,path) && !pins.ContainsKey(cursor),cursor);
                if (checkFile) {
                    using (var h=CreateFileW(cursor,0x80,7,IntPtr.Zero,3,NoFollow,IntPtr.Zero)) {
                        Confirm(!h.IsInvalid && Same.Equals(FinalPath(h,true),actual)
                            && GetFileInformationByHandle(h,out var info) && info.Links==1,cursor);
                    }
                }
            }
        }
        return actual;
    }
    public string Resolve(string path, bool root=false, bool checkFile=false) {
        Confirm(Path.IsPathFullyQualified(path) && !path.StartsWith(@"\\") && !path.Contains('/'),path);
        string result=Walk(Path.TrimEndingDirectorySeparator(path),root,false,checkFile);
        if (root) {
            string volume=Path.GetPathRoot(result);
            var fs=new StringBuilder(128);
            Confirm(GetDriveTypeW(volume)==3 && GetVolumeInformationW(volume,IntPtr.Zero,0,
                IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,fs,128) && Same.Equals(fs.ToString(),"NTFS"),path);
        }
        return result;
    }
    public ulong Available(string path) {
        string dir=Resolve(path);
        Confirm(GetDiskFreeSpaceExW(dir+"\\",out ulong bytes,IntPtr.Zero,IntPtr.Zero),path);
        return bytes;
    }
    public void ReleaseDirectory(string path) {
        Resolve(path);
        Confirm(pins.ContainsKey(path),path);
        pins[path].Dispose();
        pins.Remove(path);
        ids.Remove(path);
    }
    public void Dispose() {
        foreach (var h in pins.Values) h.Dispose();
        pins.Clear();
    }
}
'@
}
