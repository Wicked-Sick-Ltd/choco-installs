# =========================================================
# Chocolatey bootstrap for a new Windows machine
# =========================================================

[CmdletBinding()]
param(
    [string]$LogPath = "",
    [switch]$EnableLogging
)

$ErrorActionPreference = 'Continue'
Set-StrictMode -Version Latest

# Configure optional logging
$UseLogging = $EnableLogging.IsPresent -or -not [string]::IsNullOrWhiteSpace($LogPath)
if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
    try {
        $logDir = Split-Path -Path $LogPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($logDir) -and -not (Test-Path -LiteralPath $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
    }
    catch {
        Write-Warning "Unable to create log directory for '$LogPath'. Logging disabled. Error: $($_.Exception.Message)"
        $UseLogging = $false
    }
}
elseif ($UseLogging) {
    $LogPath = Join-Path -Path $PSScriptRoot -ChildPath ("install-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
}

if ($UseLogging) {
    Write-Host "Logging enabled: $LogPath" -ForegroundColor Cyan
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    if ($UseLogging) {
        Add-Content -Path $LogPath -Value ("[{0}] {1}" -f (Get-Date -Format "s"), $Message)
    }
}

# The Chocolatey bootstrap and package scripts unpack into TEMP and then run or
# copy what they find there with this session's elevated rights. The logged-on
# user's TEMP (or any directory they can write) lets that user swap the files in
# between. openssh's package reads $env:temp, extracts OpenSSH-Win64.zip there,
# and copies those bytes onto the machine PATH. On Windows that directory is
# created under the known Program Files folder (then ProgramData), never under
# a ProgramFiles value from the user's environment, and only SYSTEM and
# Administrators can write it. Off Windows it is mode 0700.
function Test-DirectoryUnderPath {
    param(
        [string]$Child,
        [string]$Parent
    )

    if ([string]::IsNullOrWhiteSpace($Child) -or [string]::IsNullOrWhiteSpace($Parent)) {
        return $false
    }

    $left = (($Child -replace '\\', '/') -replace '/+', '/').TrimEnd('/')
    $right = (($Parent -replace '\\', '/') -replace '/+', '/').TrimEnd('/')
    return ($left.Equals($right, [StringComparison]::OrdinalIgnoreCase) -or
        $left.StartsWith($right + '/', [StringComparison]::OrdinalIgnoreCase))
}

function Get-ProtectedTempParent {
    # On Windows the parent comes only from the known-folder API. $env:ProgramFiles
    # is a user environment value, and a folder outside the profile is still
    # writable by the logged-on user. Program Files, then ProgramData.
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        foreach ($folder in @(
                [Environment+SpecialFolder]::ProgramFiles,
                [Environment+SpecialFolder]::CommonApplicationData
            )) {
            $known = [Environment]::GetFolderPath($folder)
            if ([string]::IsNullOrWhiteSpace($known)) {
                continue
            }
            $known = $known.TrimEnd('\', '/')
            if (-not (Test-Path -LiteralPath $known -PathType Container)) {
                continue
            }
            if (Test-DirectoryUnderPath -Child $known -Parent $env:USERPROFILE) {
                continue
            }
            return $known
        }
        return $null
    }

    # Off Windows there is no known Program Files folder (and the Linux
    # ProgramData path is /usr/share, which is not a private temp). The OpenSSH
    # spec points $env:ProgramFiles at the directory it has marked protected.
    # A value inside the user profile is ignored; the caller then uses mktemp.
    if ([string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        return $null
    }
    $candidate = $env:ProgramFiles.TrimEnd('\', '/')
    if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
        return $null
    }
    if (Test-DirectoryUnderPath -Child $candidate -Parent $env:USERPROFILE) {
        return $null
    }
    return $candidate
}

function New-ProtectedTempDirectory {
    $ErrorActionPreference = 'Stop'
    $name = "choco-installs-{0}" -f [guid]::NewGuid().ToString('n')
    $parent = Get-ProtectedTempParent

    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        # mktemp creates the directory 0700 in one step. New-Item then chmod
        # leaves a window where the directory is 0777 under umask 000.
        if ([string]::IsNullOrWhiteSpace($parent)) {
            $parent = [IO.Path]::GetTempPath()
        }
        $path = & mktemp -d (Join-Path -Path $parent -ChildPath "$name-XXXXXXXX")
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($path)) {
            throw "mktemp failed to create a private temp directory."
        }
        return $path.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($parent)) {
        throw "Unable to resolve Program Files or ProgramData for the install temp directory."
    }
    $path = Join-Path -Path $parent -ChildPath $name

    $systemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
    $adminsSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
    $allowedSids = @($systemSid.Value, $adminsSid.Value)

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetOwner($adminsSid)
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($systemSid, $adminsSid)) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $sid,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }

    # The owner and DACL are applied by the create call itself, so there is no
    # window in which the directory carries the parent's inherited ACEs.
    # Creating it with an Administrators owner also fails outside an elevated
    # session.
    # Windows PowerShell keeps these types in mscorlib.
    if ($PSVersionTable.PSEdition -eq 'Core') {
        Add-Type -AssemblyName System.IO.FileSystem.AccessControl
    }
    $aclExtensions = 'System.IO.FileSystemAclExtensions' -as [type]
    if ($null -ne $aclExtensions) {
        $aclExtensions::Create((New-Object System.IO.DirectoryInfo($path)), $security)
    }
    else {
        $null = [System.IO.Directory]::CreateDirectory($path, $security)
    }

    # Both create calls succeed silently on an existing directory, so refuse
    # anything that does not carry exactly the descriptor requested above.
    $acl = Get-Acl -LiteralPath $path
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $allowedSids) {
        throw "Temp directory '$path' is owned by $owner, not SYSTEM or Administrators."
    }
    if (-not $acl.AreAccessRulesProtected) {
        throw "Temp directory '$path' inherits permissions from its parent."
    }
    foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow -or $rule.IdentityReference.Value -notin $allowedSids) {
            throw "Temp directory '$path' grants access to $($rule.IdentityReference.Value)."
        }
    }

    return $path
}

function Use-ProtectedTemp {
    # Windows treats these names as one variable. PowerShell on a case-sensitive
    # host does not, and the openssh package reads $env:temp.
    foreach ($name in @('TEMP', 'temp', 'TMP', 'tmp')) {
        Set-Item -Path "Env:$name" -Value $ProtectedTemp
    }
}

# The bootstrap and choco inherit this process environment, including values a
# medium-integrity process put in the user environment. Keep Chocolatey's own
# location variables on the machine value for the duration of the installs.
$Script:HadChocolateyInstall = $false
$Script:OriginalChocolateyInstall = $null
$Script:HadChocolateyDownloadUrl = $false
$Script:OriginalChocolateyDownloadUrl = $null

function Save-ChocolateyProcessVariables {
    $Script:HadChocolateyInstall = Test-Path -Path Env:ChocolateyInstall
    if ($Script:HadChocolateyInstall) {
        $Script:OriginalChocolateyInstall = $env:ChocolateyInstall
    }
    $Script:HadChocolateyDownloadUrl = Test-Path -Path Env:chocolateyDownloadUrl
    if ($Script:HadChocolateyDownloadUrl) {
        $Script:OriginalChocolateyDownloadUrl = $env:chocolateyDownloadUrl
    }
}

function Use-MachineChocolateyVariables {
    foreach ($name in @('ChocolateyInstall', 'chocolateyDownloadUrl')) {
        $machine = $null
        try {
            $machine = [System.Environment]::GetEnvironmentVariable($name, 'Machine')
        }
        catch {
            $machine = $null
        }
        if ([string]::IsNullOrEmpty($machine)) {
            if (Test-Path -Path "Env:$name") {
                Remove-Item -Path "Env:$name"
            }
        }
        else {
            Set-Item -Path "Env:$name" -Value $machine
        }
    }
}

function Restore-ChocolateyProcessVariables {
    if ($Script:HadChocolateyInstall) {
        $env:ChocolateyInstall = $Script:OriginalChocolateyInstall
    }
    elseif (Test-Path -Path Env:ChocolateyInstall) {
        Remove-Item -Path Env:ChocolateyInstall
    }
    if ($Script:HadChocolateyDownloadUrl) {
        $env:chocolateyDownloadUrl = $Script:OriginalChocolateyDownloadUrl
    }
    elseif (Test-Path -Path Env:chocolateyDownloadUrl) {
        Remove-Item -Path Env:chocolateyDownloadUrl
    }
}

function Restore-InstallEnvironment {
    foreach ($saved in @(
            @{ Name = 'TEMP'; Had = $HadOriginalTemp; Value = $OriginalTemp },
            @{ Name = 'temp'; Had = $HadOriginalTempLower; Value = $OriginalTempLower },
            @{ Name = 'TMP'; Had = $HadOriginalTmp; Value = $OriginalTmp },
            @{ Name = 'tmp'; Had = $HadOriginalTmpLower; Value = $OriginalTmpLower }
        )) {
        if ($saved.Had) {
            Set-Item -Path "Env:$($saved.Name)" -Value $saved.Value
        }
        elseif (Test-Path -Path "Env:$($saved.Name)") {
            Remove-Item -Path "Env:$($saved.Name)"
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ProtectedTemp) -and (Test-Path -LiteralPath $ProtectedTemp)) {
        Remove-Item -LiteralPath $ProtectedTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Restore-ChocolateyProcessVariables
}

# cmd.exe runs the Command Processor AutoRun values before its command unless it
# is started with /D, and package installers (for example vim's install.exe via
# system()) start cmd.exe /c with this session's administrator token. Any
# non-elevated process of the logged-on user can write the HKCU value, so every
# key on the path cmd.exe opens gets a High integrity no-write-up label before
# the values are removed: Medium integrity processes then cannot re-create the
# value or rename/replace those keys. The HKCU Command Processor key is replaced
# so a handle opened before the run cannot write through it. Saved AutoRun
# values and the user ComSpec value are restored from a finally block, including
# when the run is stopped, and the labels are removed there too.
$AutoRunKeyPaths = @(
    'HKLM:\Software\Microsoft\Command Processor',
    'HKLM:\Software\WOW6432Node\Microsoft\Command Processor',
    'HKCU:\Software\Microsoft\Command Processor'
)
$UserAutoRunKeyChain = @('Software', 'Software\Microsoft', 'Software\Microsoft\Command Processor')
$OnWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT

if ($OnWindows) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

public static class RegistryIntegrityLabel
{
    const uint LABEL_SECURITY_INFORMATION = 0x10;
    const uint SDDL_REVISION_1 = 1;

    // RegSetKeySecurity changes only this key; SetSecurityInfo would walk the whole subtree.
    [DllImport("advapi32.dll")]
    static extern int RegSetKeySecurity(SafeRegistryHandle key, uint info, IntPtr descriptor);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, uint revision, out IntPtr descriptor, IntPtr length);

    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr memory);

    const int HKEY_CURRENT_USER = unchecked((int)0x80000001);
    const int KEY_QUERY_VALUE = 0x0001;
    const int KEY_ENUMERATE_SUB_KEYS = 0x0008;
    const int DELETE = 0x00010000;
    const int REG_OPTION_OPEN_LINK = 0x0008;
    const int REG_LINK = 6;
    const int ERROR_FILE_NOT_FOUND = 2;
    const int ERROR_NO_MORE_ITEMS = 259;

    // Opening a registry link without this option follows it and would delete the target.
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegOpenKeyEx(IntPtr key, string subKey, int options, int desired, out IntPtr result);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegEnumKeyEx(IntPtr key, int index, StringBuilder name, ref int nameLength, IntPtr reserved, IntPtr className, IntPtr classLength, IntPtr lastWriteTime);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegQueryValueEx(IntPtr key, string name, IntPtr reserved, out int type, IntPtr data, ref int length);

    [DllImport("ntdll.dll")]
    static extern int NtDeleteKey(IntPtr key);

    [DllImport("advapi32.dll")]
    static extern int RegCloseKey(IntPtr key);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern int RegCreateKeyEx(IntPtr key, string subKey, int reserved, string className, int options, int desired, IntPtr security, out IntPtr result, out int disposition);

    [StructLayout(LayoutKind.Sequential)]
    struct SecurityAttributes
    {
        public int Length;
        public IntPtr SecurityDescriptor;
        public int InheritHandle;
    }

    const int KEY_SET_VALUE = 0x0002;
    const int READ_CONTROL = 0x00020000;
    const int WRITE_DAC = 0x00040000;
    const int WRITE_OWNER = 0x00080000;
    // WRITE_OWNER sets the integrity label; WRITE_DAC gives inheritance back.
    const int BOUND_KEY_ACCESS = KEY_QUERY_VALUE | KEY_SET_VALUE | DELETE | READ_CONTROL | WRITE_DAC | WRITE_OWNER;

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeout(IntPtr window, int message, IntPtr wParam, string lParam, int flags, int timeout, out IntPtr result);

    // REG_OPTION_OPEN_LINK makes the create open a link key itself instead of its
    // target, so the returned handle is the object at that name, never elsewhere.
    public static RegistryKey OpenNoFollow(string subKey)
    {
        IntPtr handle;
        int disposition;
        int status = RegCreateKeyEx(new IntPtr(HKEY_CURRENT_USER), subKey, 0, null, REG_OPTION_OPEN_LINK, BOUND_KEY_ACCESS, IntPtr.Zero, out handle, out disposition);
        if (status != 0) throw new Win32Exception(status);
        return RegistryKey.FromHandle(new SafeRegistryHandle(handle, true));
    }

    public static bool IsLink(RegistryKey key)
    {
        return IsHandleSymbolicLink(key.Handle.DangerousGetHandle());
    }

    // Deletes the key object behind this handle, which is the link itself when
    // the handle came from OpenNoFollow.
    public static void DeleteKey(RegistryKey key)
    {
        int status = NtDeleteKey(key.Handle.DangerousGetHandle());
        if (status != 0) throw new Win32Exception("Deleting the registry key failed with status 0x" + status.ToString("X8"));
    }

    // Fails if anything, including a new link, is already at that name.
    public static RegistryKey CreateNewNoFollow(string subKey, string sddl)
    {
        IntPtr descriptor;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, out descriptor, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            SecurityAttributes attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(typeof(SecurityAttributes));
            attributes.SecurityDescriptor = descriptor;
            attributes.InheritHandle = 0;
            IntPtr buffer = Marshal.AllocHGlobal(attributes.Length);
            try
            {
                Marshal.StructureToPtr(attributes, buffer, false);
                IntPtr handle;
                int disposition;
                int status = RegCreateKeyEx(new IntPtr(HKEY_CURRENT_USER), subKey, 0, null, REG_OPTION_OPEN_LINK, BOUND_KEY_ACCESS, buffer, out handle, out disposition);
                if (status != 0) throw new Win32Exception(status);
                RegistryKey key = RegistryKey.FromHandle(new SafeRegistryHandle(handle, true));
                if (disposition != REG_CREATED_NEW_KEY || IsLink(key))
                {
                    key.Close();
                    throw new InvalidOperationException("HKCU\\" + subKey + " already existed when recreating with a protected DACL.");
                }
                return key;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        finally { LocalFree(descriptor); }
    }

    // Environment.SetEnvironmentVariable sends this for the User target.
    public static void BroadcastEnvironmentChange()
    {
        IntPtr result;
        SendMessageTimeout(new IntPtr(0xffff), 0x001A, IntPtr.Zero, "Environment", 0x0002, 1000, out result);
    }

    public static void Set(RegistryKey key, string sddl)
    {
        IntPtr descriptor;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, out descriptor, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            int status = RegSetKeySecurity(key.Handle, LABEL_SECURITY_INFORMATION, descriptor);
            if (status != 0) throw new Win32Exception(status);
        }
        finally { LocalFree(descriptor); }
    }

    static bool IsHandleSymbolicLink(IntPtr handle)
    {
        int type = 0;
        int length = 0;
        // A null buffer returns ERROR_MORE_DATA (234) when the value exists, with the type filled in.
        int status = RegQueryValueEx(handle, "SymbolicLinkValue", IntPtr.Zero, out type, IntPtr.Zero, ref length);
        return (status == 0 || status == 234) && type == REG_LINK;
    }

    public static bool IsSymbolicLink(string subKey)
    {
        IntPtr handle;
        int status = RegOpenKeyEx(new IntPtr(HKEY_CURRENT_USER), subKey, REG_OPTION_OPEN_LINK, KEY_QUERY_VALUE, out handle);
        if (status != 0) return false;
        try
        {
            return IsHandleSymbolicLink(handle);
        }
        finally { RegCloseKey(handle); }
    }

    // Deletes the link key itself. .NET DeleteSubKey follows the link.
    public static void DeleteSymbolicLink(string subKey)
    {
        IntPtr handle;
        int status = RegOpenKeyEx(new IntPtr(HKEY_CURRENT_USER), subKey, REG_OPTION_OPEN_LINK, DELETE, out handle);
        if (status != 0) throw new Win32Exception(status);
        try
        {
            status = NtDeleteKey(handle);
            if (status != 0) throw new Win32Exception("Deleting the registry link failed with status 0x" + status.ToString("X8"));
        }
        finally { RegCloseKey(handle); }
    }

    public sealed class RegistryValueSnapshot
    {
        public string Name { get; set; }
        public RegistryValueKind Kind { get; set; }
        public object Value { get; set; }
    }

    public sealed class RegistrySubTreeChild
    {
        public string Name { get; set; }
        public RegistrySubTreeSnapshot Snapshot { get; set; }
    }

    public sealed class RegistrySubTreeSnapshot
    {
        public List<RegistryValueSnapshot> Values { get; set; }
        public List<RegistrySubTreeChild> SubKeys { get; set; }
    }

    internal sealed class OpenTreeNode
    {
        public IntPtr Handle;
        public string Name;
        public RegistrySubTreeSnapshot Snapshot;
        public List<OpenTreeNode> Children = new List<OpenTreeNode>();
    }

    public sealed class OpenRegistrySubTree : IDisposable
    {
        private readonly OpenTreeNode _root;
        private readonly List<OpenTreeNode> _allNodes;
        private bool _disposed;

        internal OpenRegistrySubTree(OpenTreeNode root, List<OpenTreeNode> allNodes)
        {
            _root = root;
            _allNodes = allNodes;
        }

        public RegistrySubTreeSnapshot Snapshot { get { return _root.Snapshot; } }

        public void DeleteAllNoFollow()
        {
            try
            {
                DeleteNodesPostOrder(_root);
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            for (int i = _allNodes.Count - 1; i >= 0; i--)
            {
                if (_allNodes[i].Handle != IntPtr.Zero)
                {
                    RegCloseKey(_allNodes[i].Handle);
                    _allNodes[i].Handle = IntPtr.Zero;
                }
            }
        }
    }

    // Opens the full subtree relative to parent handles using REG_OPTION_OPEN_LINK
    // with read + enumerate + delete rights before deleting anything, and snapshots
    // values through those same verified non-link handles. Fails with zero deletions
    // if any node is a symbolic link or cannot be opened for deletion.
    public static OpenRegistrySubTree OpenTreeNoFollow(string subKey, string skipRootValue)
    {
        IntPtr rootHandle;
        int status = RegOpenKeyEx(
            new IntPtr(HKEY_CURRENT_USER),
            subKey,
            REG_OPTION_OPEN_LINK,
            KEY_QUERY_VALUE | KEY_ENUMERATE_SUB_KEYS | DELETE,
            out rootHandle);
        if (status == ERROR_FILE_NOT_FOUND) return null;
        if (status != 0) throw new Win32Exception(status);

        List<OpenTreeNode> allNodes = new List<OpenTreeNode>();
        try
        {
            OpenTreeNode root = OpenAndSnapshotNode(rootHandle, subKey, skipRootValue, 0, allNodes);
            return new OpenRegistrySubTree(root, allNodes);
        }
        catch
        {
            for (int i = allNodes.Count - 1; i >= 0; i--)
            {
                if (allNodes[i].Handle != IntPtr.Zero)
                {
                    RegCloseKey(allNodes[i].Handle);
                    allNodes[i].Handle = IntPtr.Zero;
                }
            }
            throw;
        }
    }

    static OpenTreeNode OpenAndSnapshotNode(IntPtr handle, string name, string skipValue, int depth, List<OpenTreeNode> allNodes)
    {
        OpenTreeNode node = new OpenTreeNode();
        node.Handle = handle;
        node.Name = name;
        allNodes.Add(node);

        if (depth > 16)
            throw new InvalidOperationException("Registry subtree depth exceeded while snapshotting HKCU key.");

        if (IsHandleSymbolicLink(handle))
            throw new InvalidOperationException("Registry key '" + name + "' is a symbolic link and cannot be safely preserved.");

        node.Snapshot = new RegistrySubTreeSnapshot
        {
            Values = new List<RegistryValueSnapshot>(),
            SubKeys = new List<RegistrySubTreeChild>()
        };

        using (RegistryKey view = RegistryKey.FromHandle(new SafeRegistryHandle(handle, false)))
        {
            foreach (string valueName in view.GetValueNames())
            {
                if (!string.IsNullOrEmpty(skipValue) && string.Equals(valueName, skipValue, StringComparison.OrdinalIgnoreCase))
                    continue;
                node.Snapshot.Values.Add(new RegistryValueSnapshot
                {
                    Name = valueName,
                    Kind = view.GetValueKind(valueName),
                    Value = view.GetValue(valueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames)
                });
            }
        }

        List<string> childNames = new List<string>();
        for (int index = 0; ; index++)
        {
            StringBuilder childName = new StringBuilder(260);
            int nameLength = childName.Capacity;
            int enumStatus = RegEnumKeyEx(handle, index, childName, ref nameLength, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            if (enumStatus == ERROR_NO_MORE_ITEMS) break;
            if (enumStatus != 0) throw new Win32Exception(enumStatus);
            childNames.Add(childName.ToString());
        }

        foreach (string childName in childNames)
        {
            IntPtr childHandle;
            int openStatus = RegOpenKeyEx(
                handle,
                childName,
                REG_OPTION_OPEN_LINK,
                KEY_QUERY_VALUE | KEY_ENUMERATE_SUB_KEYS | DELETE,
                out childHandle);
            if (openStatus != 0) throw new Win32Exception(openStatus);
            OpenTreeNode childNode = OpenAndSnapshotNode(childHandle, childName, null, depth + 1, allNodes);
            node.Children.Add(childNode);
            node.Snapshot.SubKeys.Add(new RegistrySubTreeChild
            {
                Name = childName,
                Snapshot = childNode.Snapshot
            });
        }

        return node;
    }

    static void DeleteNodesPostOrder(OpenTreeNode node)
    {
        foreach (OpenTreeNode child in node.Children)
        {
            DeleteNodesPostOrder(child);
        }
        int deleteStatus = NtDeleteKey(node.Handle);
        if (deleteStatus != 0)
            throw new Win32Exception("Deleting the registry key failed with status 0x" + deleteStatus.ToString("X8"));
        RegCloseKey(node.Handle);
        node.Handle = IntPtr.Zero;
    }

    // The label is part of the create, so the new key is never opened while it has no label.
    private const int REG_CREATED_NEW_KEY = 1;

    public static void CreateWithLabel(string subKey, string sddl)
    {
        IntPtr descriptor;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, out descriptor, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            SecurityAttributes attributes = new SecurityAttributes();
            attributes.Length = Marshal.SizeOf(typeof(SecurityAttributes));
            attributes.SecurityDescriptor = descriptor;
            attributes.InheritHandle = 0;
            IntPtr buffer = Marshal.AllocHGlobal(attributes.Length);
            try
            {
                Marshal.StructureToPtr(attributes, buffer, false);
                IntPtr handle;
                int disposition;
                int status = RegCreateKeyEx(new IntPtr(HKEY_CURRENT_USER), subKey, 0, null, 0, 0xF003F, buffer, out handle, out disposition);
                if (status != 0) throw new Win32Exception(status);
                RegCloseKey(handle);
                if (disposition != REG_CREATED_NEW_KEY)
                    throw new InvalidOperationException("HKCU\\" + subKey + " already existed when recreating with a protected DACL.");
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        finally { LocalFree(descriptor); }
    }
}
'@
}

function Set-UserKeyIntegrityLabel {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SubKey,

        # 'S:(ML;;NW;;;HI)' locks the key; 'S:' (empty SACL) restores the default label.
        [Parameter(Mandatory = $true)]
        [string]$Label
    )

    $rights = [System.Security.AccessControl.RegistryRights]'ReadPermissions, TakeOwnership'
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($SubKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::Default, $rights)
    if ($null -eq $key) {
        throw "HKCU\$SubKey does not exist."
    }
    try {
        [RegistryIntegrityLabel]::Set($key, $Label)
    }
    finally {
        $key.Close()
    }
}

function Unlock-UserAutoRunKeyChain {
    foreach ($subKey in $UserAutoRunKeyChain) {
        try {
            Set-UserKeyIntegrityLabel -SubKey $subKey -Label 'S:'
        }
        catch {
            Write-Warning "Unable to remove the integrity label from HKCU\$subKey. Error: $($_.Exception.Message)"
            Write-Log "FAIL remove integrity label: HKCU\$subKey"
        }
    }
}

# Saved before AutoRun is removed and written back from the finally block, including
# when the run is stopped. The value itself is logged only if the restore fails.
$Script:SavedAutoRunValues = New-Object System.Collections.Generic.List[object]
$Script:UserComSpecSuspended = $false
$Script:HadUserComSpec = $false
$Script:SavedUserComSpec = $null
# The only route to HKCU\Environment while the script runs. See Open-UserEnvironmentKey.
$Script:UserEnvironmentKey = $null
$Script:UserEnvironmentKeyLabelled = $false
# Also carried in the recovery file, so a later run gives the user access back
# to a replacement key left behind by a killed run.
$Script:ReplacedUserEnvironmentLink = $false
$Script:ReplacedCommandProcessorLink = $false
$Script:InstallRecoveryFailed = $false
$Script:OriginalCommandProcessorDacl = $null
# Written onto the temporary key this script creates. A later run treats that
# key as script-made only when this value is present, not because the DACL
# happens to grant SYSTEM and Administrators.
$Script:CommandProcessorDaclMarkerName = 'choco-installs.temporary-dacl'
$Script:CommandProcessorDaclMarkerValue = 'choco-installs'
# Off Windows, a test can pretend a user ComSpec was saved so the resume step
# is observable. A real run sets these only from Suspend-UserComSpec.
if (-not $OnWindows -and -not [string]::IsNullOrEmpty($env:CHOCO_TEST_SAVED_COMSPEC)) {
    $Script:UserComSpecSuspended = $true
    $Script:HadUserComSpec = $true
    $Script:SavedUserComSpec = [string]$env:CHOCO_TEST_SAVED_COMSPEC
}

function Save-CommandProcessorAutoRunValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $property = Get-ItemProperty -Path $Path -Name AutoRun -ErrorAction SilentlyContinue
    if ($null -eq $property) {
        return
    }

    $value = $property.AutoRun
    $kind = [Microsoft.Win32.RegistryValueKind]::String
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -ne $key -and $null -ne $key.PSObject.Methods['GetValueKind']) {
        try {
            $kind = $key.GetValueKind('AutoRun')
            $raw = $key.GetValue('AutoRun', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($null -ne $raw) {
                $value = $raw
            }
        }
        catch {
            Write-Warning "Could not read the kind of the AutoRun value at $Path. It will be restored as a string."
            Write-Log "WARN AutoRun kind unreadable at $Path; restoring as a string."
        }
        finally {
            if ($null -ne $key.PSObject.Methods['Close']) {
                $key.Close()
            }
        }
    }

    $Script:SavedAutoRunValues.Add([pscustomobject]@{
            Path  = $Path
            Kind  = $kind
            Value = $value
        }) | Out-Null
    Write-Warning "Temporarily removing the cmd.exe AutoRun value from $Path so it cannot run with administrator rights. It will be restored when this script ends."
    Write-Log "Temporarily removing AutoRun from $Path; it will be restored when the script ends."
}

function Restore-CommandProcessorAutoRunValues {
    # @() on List[object] throws "Argument types do not match" under StrictMode.
    $pending = New-Object System.Collections.Generic.List[object]
    foreach ($saved in $Script:SavedAutoRunValues) {
        $pending.Add($saved) | Out-Null
    }
    $Script:SavedAutoRunValues.Clear()
    foreach ($saved in $pending) {
        try {
            if (-not (Test-Path -LiteralPath $saved.Path)) {
                New-Item -Path $saved.Path -Force -ErrorAction Stop | Out-Null
            }
            $typeName = [string]$saved.Kind
            if ([string]::IsNullOrWhiteSpace($typeName) -or $typeName -eq 'Unknown' -or $typeName -eq 'None') {
                $typeName = 'String'
            }
            New-ItemProperty -Path $saved.Path -Name AutoRun -Value $saved.Value -PropertyType $typeName -Force -ErrorAction Stop | Out-Null
            Write-Log "Restored AutoRun at $($saved.Path)"
        }
        catch {
            $shown = $saved.Value
            if ($shown -is [byte[]]) {
                $shown = [System.BitConverter]::ToString([byte[]]$shown)
            }
            elseif ($shown -is [Array]) {
                $shown = $shown -join '|'
            }
            $Script:InstallRecoveryFailed = $true
            Write-Warning "Unable to restore cmd.exe AutoRun at $($saved.Path). Set it again to: $shown"
            Write-Log "FAIL restore AutoRun at $($saved.Path): $($_.Exception.Message). Previous value: $shown"
        }
    }
}

# A lookup of HKCU\Environment by name follows a registry link, and the
# logged-on user can create that link and retarget it at any time, including at
# HKLM\...\Run. The key is bound once here without following a link, and every
# later read and write of ComSpec goes through this handle, never the name.
function Open-UserEnvironmentKey {
    if ($null -ne $Script:UserEnvironmentKey -and $Script:UserEnvironmentKeyLabelled) {
        return $Script:UserEnvironmentKey
    }
    $relative = 'Environment'
    # Set first so Resume-UserComSpec cleans up if a later step fails.
    $Script:UserComSpecSuspended = $true
    if ($null -eq $Script:UserEnvironmentKey) {
        $key = [RegistryIntegrityLabel]::OpenNoFollow($relative)
        if ([RegistryIntegrityLabel]::IsLink($key)) {
            try {
                [RegistryIntegrityLabel]::DeleteKey($key)
            }
            finally {
                $key.Close()
            }
            # A SACL in the create call needs SeSecurityPrivilege, so the label is set below.
            $key = [RegistryIntegrityLabel]::CreateNewNoFollow($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
            $Script:ReplacedUserEnvironmentLink = $true
            Write-Warning "Replaced the registry link at HKCU\$relative so the user ComSpec value cannot be read from or written to another key."
            Write-Log "Replaced registry link: HKCU\$relative"
        }
        # Kept even if labelling fails, so Resume-UserComSpec gives the user access back.
        $Script:UserEnvironmentKey = $key
    }
    # Label the key before the value is read or cleared. A write in the gap
    # between a delete and a later label would otherwise stick.
    [RegistryIntegrityLabel]::Set($Script:UserEnvironmentKey, 'S:(ML;;NW;;;HI)')
    $Script:UserEnvironmentKeyLabelled = $true
    return $Script:UserEnvironmentKey
}

function Get-UserComSpecValue {
    param($Key)
    if ($Key.GetValueNames() -notcontains 'ComSpec') {
        return $null
    }
    $kind = $Key.GetValueKind('ComSpec')
    if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and
        $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) {
        return $null
    }
    $value = $Key.GetValue('ComSpec', $null)
    if ($null -eq $value) {
        return $null
    }
    return [string]$value
}

function Suspend-UserComSpec {
    $key = Open-UserEnvironmentKey
    $current = Get-UserComSpecValue -Key $key
    if (-not [string]::IsNullOrEmpty($current)) {
        $Script:SavedUserComSpec = $current
        $Script:HadUserComSpec = $true
    }
}

function Clear-CapturedUserComSpec {
    if (-not $Script:HadUserComSpec) {
        return
    }
    $key = Open-UserEnvironmentKey
    $key.DeleteValue('ComSpec', $false)
    [RegistryIntegrityLabel]::BroadcastEnvironmentChange()
    Write-Warning "Temporarily removing the user ComSpec value so package installs cannot be redirected. It will be restored when this script ends."
    Write-Log "Temporarily removed the user ComSpec value; it will be restored when the script ends."
    $remaining = Get-UserComSpecValue -Key $key
    if (-not [string]::IsNullOrEmpty($remaining)) {
        throw "User ComSpec is set and could not be cleared."
    }
}

function Assert-UserComSpecStillClear {
    $key = Open-UserEnvironmentKey
    $current = Get-UserComSpecValue -Key $key
    if ([string]::IsNullOrEmpty($current)) {
        return
    }
    $key.DeleteValue('ComSpec', $false)
    $current = Get-UserComSpecValue -Key $key
    if (-not [string]::IsNullOrEmpty($current)) {
        throw "User ComSpec is set and could not be cleared."
    }
}

function Resume-UserComSpec {
    if (-not $Script:UserComSpecSuspended) {
        return
    }
    if (-not $OnWindows) {
        Write-Host "RESUMED_USER_COMSPEC=$($Script:SavedUserComSpec)"
        $Script:UserComSpecSuspended = $false
        $Script:HadUserComSpec = $false
        $Script:SavedUserComSpec = $null
        return
    }
    $key = $Script:UserEnvironmentKey
    if ($null -ne $key) {
        try {
            [RegistryIntegrityLabel]::Set($key, 'S:')
        }
        catch {
            Write-Warning "Unable to remove the integrity label from HKCU\Environment. Error: $($_.Exception.Message)"
            Write-Log "FAIL remove integrity label: HKCU\Environment"
        }
    }
    if ($Script:HadUserComSpec) {
        try {
            if ($null -eq $key) {
                throw "HKCU\Environment was not opened."
            }
            $key.SetValue('ComSpec', [string]$Script:SavedUserComSpec)
            Write-Log "Restored the user ComSpec value."
        }
        catch {
            $Script:InstallRecoveryFailed = $true
            Write-Warning "Unable to restore the user ComSpec value. Set it again to: $($Script:SavedUserComSpec)"
            Write-Log "FAIL restore user ComSpec: $($_.Exception.Message). Previous value: $($Script:SavedUserComSpec)"
        }
    }
    if ($null -ne $key -and $Script:ReplacedUserEnvironmentLink) {
        # The replacement was created for SYSTEM and Administrators only. Inherit
        # from HKCU again so the user can edit their own variables.
        try {
            $security = $key.GetAccessControl()
            $security.SetAccessRuleProtection($false, $false)
            $key.SetAccessControl($security)
            Write-Log "Restored inherited permissions on HKCU\Environment."
        }
        catch {
            # Keeps the recovery file, which records the replacement for the next run.
            $Script:InstallRecoveryFailed = $true
            Write-Warning "Unable to restore inherited permissions on HKCU\Environment. Error: $($_.Exception.Message)"
            Write-Log "FAIL restore HKCU\Environment permissions: $($_.Exception.Message)"
        }
    }
    if ($null -ne $key) {
        try {
            [RegistryIntegrityLabel]::BroadcastEnvironmentChange()
        }
        catch {
            Write-Log "WARN could not announce the environment change: $($_.Exception.Message)"
        }
        $key.Close()
    }
    $Script:UserEnvironmentKey = $null
    $Script:UserEnvironmentKeyLabelled = $false
    $Script:ReplacedUserEnvironmentLink = $false
    $Script:UserComSpecSuspended = $false
    $Script:HadUserComSpec = $false
    $Script:SavedUserComSpec = $null
}

function Protect-UserCommandProcessorKey {
    $relative = 'Software\Microsoft\Command Processor'
    $hive = [Microsoft.Win32.Registry]::CurrentUser

    # A link would send a later delete at the target. Replace the link itself.
    if ([RegistryIntegrityLabel]::IsSymbolicLink($relative)) {
        [RegistryIntegrityLabel]::DeleteSymbolicLink($relative)
        # DACL for SYSTEM and Administrators, plus the High no-write-up label, in the create itself.
        # A SACL in the create call needs SeSecurityPrivilege, which a normal elevated
        # token does not have enabled. The label is applied by the call below.
        [RegistryIntegrityLabel]::CreateWithLabel($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
        Set-UserKeyIntegrityLabel -SubKey $relative -Label 'S:(ML;;NW;;;HI)'
        Set-CommandProcessorDaclMarker -Relative $relative
        $Script:ReplacedCommandProcessorLink = $true
        Write-Warning "Replaced the registry link at HKCU\$relative so an existing handle cannot set AutoRun."
        Write-Log "Replaced registry link: HKCU\$relative"
        return
    }

    $preserved = New-Object System.Collections.Generic.List[object]
    $existing = $hive.OpenSubKey($relative)
    if ($null -ne $existing) {
        try {
            if ($existing.GetSubKeyNames().Length -gt 0) {
                throw "HKCU\$relative has subkeys, so it cannot be replaced without deleting them."
            }
            foreach ($name in $existing.GetValueNames()) {
                if ($name -eq 'AutoRun') {
                    continue
                }
                # A leftover marker is this script's, not a user setting. A different
                # value under the same name belongs to the user and is copied across.
                if ($name -eq $Script:CommandProcessorDaclMarkerName) {
                    $markerValue = $existing.GetValue($name, $null)
                    if ([string]$markerValue -eq $Script:CommandProcessorDaclMarkerValue) {
                        continue
                    }
                }
                $preserved.Add([pscustomobject]@{
                        Name  = $name
                        Kind  = $existing.GetValueKind($name)
                        Value = $existing.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    }) | Out-Null
            }
        }
        finally {
            $existing.Close()
        }
        # Deletes the key object. Handles opened earlier fail with ERROR_KEY_DELETED.
        $hive.DeleteSubKey($relative, $true)
    }

    # A SACL in the create call needs SeSecurityPrivilege, which a normal elevated
    # token does not have enabled. The label is applied by the call below.
    [RegistryIntegrityLabel]::CreateWithLabel($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
    $created = $hive.OpenSubKey($relative, $true)
    if ($null -eq $created) {
        throw "HKCU\$relative could not be reopened after it was created."
    }
    try {
        foreach ($item in $preserved) {
            if ($null -eq $item.Value) {
                continue
            }
            $created.SetValue($item.Name, $item.Value, $item.Kind)
        }
    }
    finally {
        $created.Close()
    }
    Set-UserKeyIntegrityLabel -SubKey $relative -Label 'S:(ML;;NW;;;HI)'
    Set-CommandProcessorDaclMarker -Relative $relative
}

function Restore-RegistrySubTree {
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryKey]$TargetKey,

        [Parameter(Mandatory = $true)]
        [object]$Snapshot
    )

    foreach ($item in $Snapshot.Values) {
        if ($null -eq $item.Value) {
            continue
        }
        $TargetKey.SetValue($item.Name, $item.Value, $item.Kind)
    }

    foreach ($child in $Snapshot.SubKeys) {
        $childKey = $TargetKey.CreateSubKey($child.Name, $true)
        if ($null -eq $childKey) {
            throw "Failed to recreate subkey '$($child.Name)' under '$($TargetKey.Name)'."
        }
        try {
            Restore-RegistrySubTree -TargetKey $childKey -Snapshot $child.Snapshot
        }
        finally {
            $childKey.Close()
        }
    }
}

function Protect-UserNodeInstallPathKey {
    # The official Node.js MSI AppSearch reads HKCU\SOFTWARE\Node.js\InstallPath
    # after HKLM and overrides INSTALLDIR even when INSTALLDIR is passed on the
    # command line. Replace HKCU\SOFTWARE\Node.js with a fresh key locked to
    # SYSTEM and Administrators before installing nodejs-lts so any pre-opened
    # handle is invalidated and the logged-on user cannot steer the machine PATH
    # entry to a user-writable directory, while preserving unrelated values and
    # MSI component subkeys (such as HKCU\SOFTWARE\Node.js\Components).
    $relative = 'SOFTWARE\Node.js'
    $keyPath = 'HKCU:\SOFTWARE\Node.js'
    $parentPath = 'HKCU:\SOFTWARE'

    if ($OnWindows) {
        $hive = [Microsoft.Win32.Registry]::CurrentUser
        if ([RegistryIntegrityLabel]::IsSymbolicLink($relative)) {
            [RegistryIntegrityLabel]::DeleteSymbolicLink($relative)
            [RegistryIntegrityLabel]::CreateWithLabel($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
            Set-UserKeyIntegrityLabel -SubKey $relative -Label 'S:(ML;;NW;;;HI)'
            Write-Warning "Replaced the registry link at HKCU\$relative so a user-controlled InstallPath cannot redirect nodejs-lts."
            Write-Log "Replaced registry link: HKCU\$relative"
            return
        }

        $opened = [RegistryIntegrityLabel]::OpenTreeNoFollow($relative, 'InstallPath')
        if ($null -eq $opened) {
            [RegistryIntegrityLabel]::CreateWithLabel($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
            Set-UserKeyIntegrityLabel -SubKey $relative -Label 'S:(ML;;NW;;;HI)'
            return
        }

        $recoveryDir = $null
        try {
            $snapshot = $opened.Snapshot
            # Persist snapshot to an admin-only directory before deleting any key.
            $recoveryDir = New-ProtectedTempDirectory
            $recoveryFile = Join-Path -Path $recoveryDir -ChildPath 'hkcu-nodejs-backup.json'
            $snapshot | ConvertTo-Json -Depth 100 -WarningAction Stop | Set-Content -LiteralPath $recoveryFile -Encoding UTF8 -ErrorAction Stop

            $opened.DeleteAllNoFollow()
            $opened.Dispose()
            $opened = $null

            [RegistryIntegrityLabel]::CreateWithLabel($relative, 'D:P(A;;KA;;;SY)(A;;KA;;;BA)')
            $created = $hive.OpenSubKey($relative, $true)
            if ($null -eq $created) {
                throw "HKCU\$relative could not be reopened after it was created."
            }
            try {
                Restore-RegistrySubTree -TargetKey $created -Snapshot $snapshot
            }
            finally {
                $created.Close()
            }
            Set-UserKeyIntegrityLabel -SubKey $relative -Label 'S:(ML;;NW;;;HI)'

            Remove-Item -LiteralPath $recoveryDir -Recurse -Force -ErrorAction SilentlyContinue
            $recoveryDir = $null
        }
        catch {
            if ($null -ne $opened) {
                $opened.Dispose()
                $opened = $null
            }
            if ($null -ne $recoveryDir) {
                $Script:InstallRecoveryFailed = $true
                Write-Warning "HKCU\$relative replacement failed; preserved snapshot kept in admin-only directory '$recoveryDir'."
                Write-Log "FAIL replace HKCU\$relative; recovery snapshot kept at $recoveryDir"
            }
            throw
        }
        return
    }

    if (-not (Test-Path -Path $keyPath) -and -not (Test-Path -Path $parentPath)) {
        return
    }

    if (-not (Test-Path -Path $keyPath)) {
        New-Item -Path $keyPath -Force | Out-Null
    }

    $acl = Get-Acl -Path $keyPath
    $acl.SetOwner('BUILTIN\Administrators')
    $acl.SetAccessRuleProtection($true, $false)
    if ($null -ne $acl.PSObject.Properties['Aces']) {
        $acl.Aces.Clear()
        $acl.Aces.Add(@{ sid = 'NT AUTHORITY\SYSTEM'; rights = @('full') })
        $acl.Aces.Add(@{ sid = 'BUILTIN\Administrators'; rights = @('full') })
    }
    Set-Acl -Path $keyPath -AclObject $acl
    Remove-ItemProperty -Path $keyPath -Name 'InstallPath'
    $remaining = Get-ItemProperty -Path $keyPath -Name 'InstallPath'
    if ($null -ne $remaining -and -not [string]::IsNullOrEmpty([string]$remaining.InstallPath)) {
        throw "HKCU\$relative InstallPath is still set after removal."
    }
}

function Get-InstallRecoveryPath {
    if ($OnWindows) {
        $parent = [System.Environment]::GetFolderPath('CommonApplicationData')
        if ([string]::IsNullOrWhiteSpace($parent)) {
            throw "Unable to resolve ProgramData for the AutoRun recovery file."
        }
        return Join-Path -Path $parent -ChildPath 'choco-installs-recovery\autorun.json'
    }
    return Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'choco-installs-autorun-recovery.json'
}

function Test-AdminOnlyAcl {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $acl = Get-Acl -LiteralPath $Path
    $systemSid = (New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)).Value
    $adminsSid = (New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)).Value
    $allowed = @($systemSid, $adminsSid)
    $owner = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $allowed -or -not $acl.AreAccessRulesProtected) {
        return $false
    }
    foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow -or $rule.IdentityReference.Value -notin $allowed) {
            return $false
        }
    }
    return $true
}

function Initialize-InstallRecoveryDirectory {
    if (-not $OnWindows) {
        return
    }
    $directory = Split-Path -Path (Get-InstallRecoveryPath) -Parent
    if (-not (Test-Path -LiteralPath $directory)) {
        $systemSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $adminsSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        $security = New-Object System.Security.AccessControl.DirectorySecurity
        $security.SetOwner($adminsSid)
        $security.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($systemSid, $adminsSid)) {
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sid,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
                [System.Security.AccessControl.PropagationFlags]::None,
                [System.Security.AccessControl.AccessControlType]::Allow)
            $security.AddAccessRule($rule)
        }
        if ($PSVersionTable.PSEdition -eq 'Core') {
            Add-Type -AssemblyName System.IO.FileSystem.AccessControl
        }
        $aclExtensions = 'System.IO.FileSystemAclExtensions' -as [type]
        $create = $null
        if ($null -ne $aclExtensions) {
            # Windows PowerShell 5.1 can resolve the type without the DirectoryInfo overload.
            $create = $aclExtensions.GetMethod('Create', [type[]]@(
                    [System.IO.DirectoryInfo],
                    [System.Security.AccessControl.DirectorySecurity]))
        }
        if ($null -ne $create) {
            $null = $create.Invoke($null, @((New-Object System.IO.DirectoryInfo($directory)), $security))
        }
        else {
            $null = [System.IO.Directory]::CreateDirectory($directory, $security)
        }
    }
    if (-not (Test-AdminOnlyAcl -Path $directory)) {
        throw "The AutoRun recovery directory is not limited to SYSTEM and Administrators."
    }
}

function Protect-RecoveryFileAcl {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $security = New-Object System.Security.AccessControl.FileSecurity
    $adminsSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
    $security.SetOwner($adminsSid)
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @(
            [System.Security.Principal.WellKnownSidType]::LocalSystemSid,
            [System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid
        )) {
        $account = New-Object System.Security.Principal.SecurityIdentifier($sid, $null)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $account,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $security
    if (-not (Test-AdminOnlyAcl -Path $Path)) {
        throw "The AutoRun recovery file is not limited to SYSTEM and Administrators."
    }
}

function Set-CommandProcessorDaclMarker {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Relative
    )

    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Relative, $true)
    if ($null -eq $key) {
        throw "HKCU\$Relative could not be opened to mark its temporary permissions."
    }
    try {
        $existing = $key.GetValue($Script:CommandProcessorDaclMarkerName, $null)
        if ($null -ne $existing -and [string]$existing -ne $Script:CommandProcessorDaclMarkerValue) {
            Write-Log "WARN left the existing Command Processor value named $($Script:CommandProcessorDaclMarkerName) in place."
            return
        }
        $key.SetValue(
            $Script:CommandProcessorDaclMarkerName,
            $Script:CommandProcessorDaclMarkerValue,
            [Microsoft.Win32.RegistryValueKind]::String)
    }
    finally {
        $key.Close()
    }
}

function Remove-CommandProcessorDaclMarker {
    param(
        [Parameter(Mandatory = $true)]
        $Key
    )

    $existing = $Key.GetValue($Script:CommandProcessorDaclMarkerName, $null)
    if ([string]$existing -eq $Script:CommandProcessorDaclMarkerValue) {
        $Key.DeleteValue($Script:CommandProcessorDaclMarkerName, $false)
    }
}

# Reads the live key. Returns $null when this host has nothing to inspect.
# CHOCO_TEST_DACL_MODE is only consulted off Windows, so a test value cannot
# change a real elevated run.
function Get-CommandProcessorDaclState {
    if (-not $OnWindows) {
        if ([string]::IsNullOrEmpty($env:CHOCO_TEST_DACL_MODE)) {
            return $null
        }
        $mode = [string]$env:CHOCO_TEST_DACL_MODE
        return @{
            Missing = ($mode -eq 'missing')
            Link    = ($mode -eq 'link')
            Marker  = ($mode -eq 'marker')
            Sddl    = [string]$env:CHOCO_TEST_DACL_SDDL
        }
    }

    $relative = 'Software\Microsoft\Command Processor'
    if ([RegistryIntegrityLabel]::IsSymbolicLink($relative)) {
        return @{ Missing = $false; Link = $true; Marker = $false; Sddl = $null }
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($relative)
    if ($null -eq $key) {
        return @{ Missing = $true; Link = $false; Marker = $false; Sddl = $null }
    }
    try {
        $markerValue = $key.GetValue($Script:CommandProcessorDaclMarkerName, $null)
        $current = $key.GetAccessControl().GetSecurityDescriptorSddlForm('Access')
        return @{
            Missing = $false
            Link    = $false
            Marker  = ([string]$markerValue -eq $Script:CommandProcessorDaclMarkerValue)
            Sddl    = [string]$current
        }
    }
    finally {
        $key.Close()
    }
}

function Capture-CommandProcessorDacl {
    # An imported recovery file already decided. Keep that decision verbatim,
    # including a DACL an admin set to SYSTEM and Administrators only, and
    # including an explicit inherit. The shape of the live DACL is not evidence
    # that this script created it.
    if (-not [string]::IsNullOrWhiteSpace($Script:OriginalCommandProcessorDacl)) {
        return
    }
    $state = $null
    try {
        $state = Get-CommandProcessorDaclState
    }
    catch {
        Write-Log "WARN could not read the Command Processor DACL; the key will inherit permissions after the install."
        return
    }
    if ($null -eq $state) {
        return
    }
    # The marker is written only by this script, onto the temporary key. A
    # missing key or a registry link has no user DACL to put back.
    if ($state.Link -or $state.Missing -or $state.Marker -or [string]::IsNullOrWhiteSpace([string]$state.Sddl)) {
        $Script:OriginalCommandProcessorDacl = 'inherit'
        return
    }
    $Script:OriginalCommandProcessorDacl = [string]$state.Sddl
}

function Open-CommandProcessorKey {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Relative,

        [Parameter(Mandatory = $true)]
        [string]$Rights
    )

    # The denial switch is off-Windows only. An elevated run never consults it.
    if (-not $OnWindows) {
        $denied = [string]$env:CHOCO_TEST_DACL_OPEN_DENIED
        if ($denied -eq 'setvalue' -and $Rights -like '*SetValue*') {
            throw "Access to the Command Processor key was denied for $Rights."
        }
        if ($denied -eq 'permissions' -and $Rights -like '*ChangePermissions*') {
            throw "Access to the Command Processor key was denied for $Rights."
        }
        return
    }

    return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(
        $Relative,
        [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
        ([System.Security.AccessControl.RegistryRights]$Rights))
}

function Restore-CommandProcessorDacl {
    $relative = 'Software\Microsoft\Command Processor'
    $testing = -not $OnWindows -and -not [string]::IsNullOrEmpty($env:CHOCO_TEST_DACL_MODE)
    if (-not $OnWindows -and -not $testing -and [string]::IsNullOrWhiteSpace($Script:OriginalCommandProcessorDacl)) {
        return
    }

    # SetValue is a separate open. A key that grants administrators read only
    # denies it, and that denial must not skip the ComSpec restore.
    $markerKey = $null
    try {
        $markerKey = Open-CommandProcessorKey -Relative $relative -Rights 'QueryValues, SetValue'
        if ($null -ne $markerKey) {
            Remove-CommandProcessorDaclMarker -Key $markerKey
        }
    }
    catch {
        $Script:InstallRecoveryFailed = $true
        Write-Warning "Unable to remove the temporary Command Processor marker. Error: $($_.Exception.Message)"
        Write-Log "FAIL remove Command Processor marker: $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $markerKey) {
            $markerKey.Close()
        }
    }

    # ReadPermissions and ChangePermissions are the rights the key owner keeps
    # even when administrators cannot write the key.
    $key = $null
    try {
        $key = Open-CommandProcessorKey -Relative $relative -Rights 'ReadPermissions, ChangePermissions'
        if (-not $OnWindows) {
            if ([string]::IsNullOrWhiteSpace($Script:OriginalCommandProcessorDacl) -or $Script:OriginalCommandProcessorDacl -eq 'inherit') {
                $Script:OriginalCommandProcessorDacl = 'inherit'
            }
            Write-Host "COMMAND_PROCESSOR_DACL=$($Script:OriginalCommandProcessorDacl)"
            return
        }
        if ($null -eq $key) {
            return
        }
        $security = $key.GetAccessControl()
        if (-not [string]::IsNullOrWhiteSpace($Script:OriginalCommandProcessorDacl) -and $Script:OriginalCommandProcessorDacl -ne 'inherit') {
            $security.SetSecurityDescriptorSddlForm(
                $Script:OriginalCommandProcessorDacl,
                [System.Security.AccessControl.AccessControlSections]::Access)
        }
        else {
            $Script:OriginalCommandProcessorDacl = 'inherit'
            $security.SetAccessRuleProtection($false, $false)
        }
        $key.SetAccessControl($security)
        Write-Log "Restored permissions on HKCU\$relative."
    }
    catch {
        $Script:InstallRecoveryFailed = $true
        Write-Warning "Unable to restore permissions on HKCU\$relative. Error: $($_.Exception.Message)"
        Write-Log "FAIL restore Command Processor permissions: $($_.Exception.Message)"
    }
    finally {
        if ($null -ne $key) {
            $key.Close()
        }
    }
}

function Write-InstallRecoveryFile {
    if ($Script:InstallRecoveryFailed) {
        Write-Log "Left the existing recovery file unchanged because a previous copy was not fully restored."
        return
    }
    $autorun = New-Object System.Collections.Generic.List[object]
    foreach ($saved in $Script:SavedAutoRunValues) {
        $autorun.Add([pscustomobject]@{
                path  = $saved.Path
                kind  = [string]$saved.Kind
                value = $saved.Value
            }) | Out-Null
    }
    $payload = [pscustomobject]@{
        autorun                = $autorun
        userComSpec            = $(if ($Script:HadUserComSpec) { $Script:SavedUserComSpec } else { $null })
        commandProcessorDacl   = $(if ([string]::IsNullOrWhiteSpace($Script:OriginalCommandProcessorDacl)) { 'inherit' } else { $Script:OriginalCommandProcessorDacl })
        userEnvironmentReplaced = [bool]$Script:ReplacedUserEnvironmentLink
    }
    Initialize-InstallRecoveryDirectory
    $path = Get-InstallRecoveryPath
    $json = $payload | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($path, $json)
    if ($OnWindows) {
        Protect-RecoveryFileAcl -Path $path
    }
    Write-Log "Wrote AutoRun and user ComSpec recovery file before removing the values."
}

function Import-InstallRecoveryFile {
    $path = Get-InstallRecoveryPath
    if (-not (Test-Path -LiteralPath $path)) {
        return
    }
    if ($OnWindows) {
        $directory = Split-Path -Path $path -Parent
        if (-not (Test-AdminOnlyAcl -Path $directory) -or -not (Test-AdminOnlyAcl -Path $path)) {
            Write-Warning "Refusing to read the AutoRun recovery file because it is not limited to SYSTEM and Administrators."
            Write-Log "REFUSE recovery file: ACL is not limited to SYSTEM and Administrators."
            return
        }
    }
    $data = $null
    try {
        $data = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
    }
    catch {
        Write-Warning "A previous install left a recovery file that could not be read. It was kept. Error: $($_.Exception.Message)"
        Write-Log "FAIL read recovery file: $($_.Exception.Message)"
        return
    }

    $failed = $false
    $entries = @()
    if ($null -ne $data.autorun) {
        $entries = @($data.autorun)
    }
    foreach ($saved in $entries) {
        $pathProperty = $saved.PSObject.Properties['path']
        if ($null -eq $pathProperty -or $pathProperty.Value -notin $AutoRunKeyPaths) {
            Write-Warning "Ignoring a recovery entry whose registry path is not a Command Processor AutoRun key."
            Write-Log "IGNORE recovery entry for an unexpected registry path."
            continue
        }
        try {
            if (-not (Test-Path -LiteralPath $pathProperty.Value)) {
                New-Item -Path $pathProperty.Value -Force -ErrorAction Stop | Out-Null
            }
            $typeName = [string]$saved.kind
            if ([string]::IsNullOrWhiteSpace($typeName) -or $typeName -eq 'Unknown' -or $typeName -eq 'None') {
                $typeName = 'String'
            }
            New-ItemProperty -Path $pathProperty.Value -Name AutoRun -Value $saved.value -PropertyType $typeName -Force -ErrorAction Stop | Out-Null
        }
        catch {
            $failed = $true
            Write-Warning "Unable to restore cmd.exe AutoRun at $($pathProperty.Value) from the previous install. Set it again to: $($saved.value)"
            Write-Log "FAIL import AutoRun at $($pathProperty.Value): $($_.Exception.Message). Previous value: $($saved.value)"
        }
    }
    $daclProperty = $data.PSObject.Properties['commandProcessorDacl']
    if ($null -ne $daclProperty -and -not [string]::IsNullOrWhiteSpace([string]$daclProperty.Value)) {
        $Script:OriginalCommandProcessorDacl = [string]$daclProperty.Value
    }
    $replacedProperty = $data.PSObject.Properties['userEnvironmentReplaced']
    if ($null -ne $replacedProperty -and $replacedProperty.Value -eq $true) {
        $Script:ReplacedUserEnvironmentLink = $true
    }
    $comSpecProperty = $data.PSObject.Properties['userComSpec']
    if ($null -ne $comSpecProperty -and -not [string]::IsNullOrEmpty([string]$comSpecProperty.Value)) {
        try {
            if ($OnWindows) {
                $environmentKey = Open-UserEnvironmentKey
                $environmentKey.SetValue('ComSpec', [string]$comSpecProperty.Value)
                [RegistryIntegrityLabel]::BroadcastEnvironmentChange()
            }
            else {
                [System.Environment]::SetEnvironmentVariable('ComSpec', [string]$comSpecProperty.Value, 'User')
            }
            Write-Log "Restored the user ComSpec value from the previous install."
        }
        catch {
            $failed = $true
            Write-Warning "Unable to restore the user ComSpec value from the previous install. Set it again to: $($comSpecProperty.Value)"
            Write-Log "FAIL import user ComSpec: $($_.Exception.Message). Previous value: $($comSpecProperty.Value)"
        }
    }
    if ($failed) {
        $Script:InstallRecoveryFailed = $true
        return
    }
    Remove-Item -LiteralPath $path -Force -ErrorAction Stop
    Write-Log "Restored values saved by an interrupted install."
}

function Remove-InstallRecoveryFile {
    if ($Script:InstallRecoveryFailed) {
        Write-Log "Left the AutoRun recovery file in place because a restore failed."
        return
    }
    $path = Get-InstallRecoveryPath
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Restore-InstallGuards {
    if ($OnWindows) {
        Unlock-UserAutoRunKeyChain
    }
    Restore-CommandProcessorAutoRunValues
    Restore-CommandProcessorDacl
    Resume-UserComSpec
    Remove-InstallRecoveryFile
}

function Test-PipelineStop {
    param($ErrorRecord)
    $exception = $ErrorRecord.Exception
    $stopped = $ErrorRecord.FullyQualifiedErrorId -eq 'PipelineStopped'
    while ($null -ne $exception -and -not $stopped) {
        if ($exception -is [System.Management.Automation.PipelineStoppedException] -or $exception -is [System.OperationCanceledException]) {
            $stopped = $true
        }
        $exception = $exception.InnerException
    }
    return $stopped
}

function Assert-NoCommandProcessorAutoRun {
    $remaining = New-Object System.Collections.Generic.List[string]
    $locations = @(
        @{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry64 },
        @{ Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; View = [Microsoft.Win32.RegistryView]::Registry32 },
        @{ Hive = [Microsoft.Win32.RegistryHive]::CurrentUser; View = [Microsoft.Win32.RegistryView]::Default }
    )

    foreach ($location in $locations) {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($location.Hive, $location.View)
        try {
            $key = $base.OpenSubKey('Software\Microsoft\Command Processor')
            if ($null -ne $key) {
                try {
                    if ($null -ne $key.GetValue('AutoRun', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)) {
                        $remaining.Add(("{0} ({1})" -f $key.Name, $location.View)) | Out-Null
                    }
                }
                finally {
                    $key.Close()
                }
            }
        }
        finally {
            $base.Close()
        }
    }

    if ($remaining.Count -gt 0) {
        throw "Command Processor AutoRun is still set in: $($remaining -join ', '). Run this script from an elevated 64-bit PowerShell session."
    }
}

try {
    # A killed process does not run finally. A previous run may have left the
    # saved values in this file after deleting them from the registry.
    Import-InstallRecoveryFile
    # Before the key is replaced. Off Windows this reads nothing unless a test
    # probe is set, and then it records the same decision the Windows path uses.
    Capture-CommandProcessorDacl

    if ($OnWindows) {
        # system() starts %ComSpec%, which a per-user environment variable can override.
        $env:ComSpec = Join-Path -Path ([System.Environment]::GetFolderPath('System')) -ChildPath 'cmd.exe'

        foreach ($subKey in @('Software', 'Software\Microsoft')) {
            [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($subKey).Close()
            Set-UserKeyIntegrityLabel -SubKey $subKey -Label 'S:(ML;;NW;;;HI)'
        }
        # Replace a link before any provider read, which would follow it.
        if ([RegistryIntegrityLabel]::IsSymbolicLink('Software\Microsoft\Command Processor')) {
            Protect-UserCommandProcessorKey
        }
        Suspend-UserComSpec
        Write-Host "HKCU\Software\Microsoft\Command Processor and its parent keys are read-only to non-elevated processes until the package installs finish. Existing AutoRun values are restored when the script ends. If the process is killed, the next run restores them from the recovery file." -ForegroundColor Cyan
    }

    foreach ($autoRunKeyPath in $AutoRunKeyPaths) {
        Save-CommandProcessorAutoRunValue -Path $autoRunKeyPath
    }
    Write-InstallRecoveryFile
    if ($OnWindows) {
        Clear-CapturedUserComSpec
    }
    foreach ($autoRunKeyPath in $AutoRunKeyPaths) {
        Remove-ItemProperty -Path $autoRunKeyPath -Name AutoRun -ErrorAction SilentlyContinue
    }

    if ($OnWindows -and -not $Script:ReplacedCommandProcessorLink) {
        # After the value is saved: drop the key object so an already-open handle cannot write it back.
        Protect-UserCommandProcessorKey
    }

    if ($OnWindows) {
        Assert-NoCommandProcessorAutoRun
    }
}
catch {
    $reason = $_.Exception.Message
    Write-Log "ABORT: unable to remove cmd.exe AutoRun before installing packages: $reason"
    # A statement-terminating error here would skip the refusal and continue
    # into the package installs. Keep that error inside its own handler.
    try {
        Restore-InstallGuards
    }
    catch {
        Write-Warning "Unable to restore cmd.exe AutoRun after aborting the install. Error: $($_.Exception.Message)"
        Write-Log "FAIL restore after abort: $($_.Exception.Message)"
    }
    throw "Refusing to install packages while cmd.exe AutoRun could run with administrator rights. $reason"
}

$HadOriginalTemp = Test-Path -Path Env:TEMP
$OriginalTemp = $env:TEMP
$HadOriginalTempLower = Test-Path -Path Env:temp
$OriginalTempLower = $env:temp
$HadOriginalTmp = Test-Path -Path Env:TMP
$OriginalTmp = $env:TMP
$HadOriginalTmpLower = Test-Path -Path Env:tmp
$OriginalTmpLower = $env:tmp
try {
    $ProtectedTemp = New-ProtectedTempDirectory
}
catch {
    Write-Log "ABORT: unable to create a protected temp directory: $($_.Exception.Message)"
    try {
        Restore-InstallGuards
    }
    catch {
        Write-Warning "Unable to restore cmd.exe AutoRun after aborting the install. Error: $($_.Exception.Message)"
        Write-Log "FAIL restore after abort: $($_.Exception.Message)"
    }
    throw "Unable to create a temp directory that only SYSTEM and Administrators can write. Run this script from an elevated PowerShell session. $($_.Exception.Message)"
}
Write-Log "Using protected temp directory: $ProtectedTemp"
Save-ChocolateyProcessVariables

try {
    # The trap covers the bootstrap statement. Each package has its own catch,
    # because continue here resumes after the whole foreach, not the next package.
    # A pipeline stop still leaves the block so finally can restore TEMP.
    trap {
        if (Test-PipelineStop $_) {
            throw
        }
        Write-Warning "Continuing after an error: $($_.Exception.Message)"
        Write-Log "CONTINUE after error: $($_.Exception.Message)"
        continue
    }

Use-ProtectedTemp
Use-MachineChocolateyVariables

# 1. Install Chocolatey (run in an elevated PowerShell)
Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))

# 2. Open a NEW shell (so choco is on PATH), then install packages below.
#    Tip: you can install everything in one go with:
#    choco install -y googlechrome rclone vim rsync gh git 7zip ...
#    The -y flag skips confirmation prompts, useful for a full bootstrap run.
#    Prefer running this script: a bare elevated choco install skips the
#    AutoRun protection above and the protected temp directory the loop
#    points TEMP at for every package. Installers like vim's run cmd.exe /c.

$packages = @(
    # -----------------------------------------------------------
    # My seed list
    # -----------------------------------------------------------
    'googlechrome',
    'rclone',
    'vim',
    'rsync',
    'gh',
    'git',

    # -----------------------------------------------------------
    # Core CLI / shell essentials (pairs naturally with git/gh/vim)
    # -----------------------------------------------------------
    '7zip',                 # archive tool, used everywhere
    'curl',                 # Windows ships one, but choco's is often newer
    'wget',
    'jq',                   # JSON processor, invaluable with gh/curl
    'sudo',                 # gsudo-style elevation from any shell
    'grep',
    'sed',
    'less',
    'winrar',

    # -----------------------------------------------------------
    # Terminal / shell environment
    # -----------------------------------------------------------
    'microsoft-windows-terminal',
    'powershell-core',      # pwsh (v7+), alongside Windows PowerShell
    'starship',             # cross-shell prompt, works well with git

    # -----------------------------------------------------------
    # Editors / IDEs
    # -----------------------------------------------------------
    'vscode',
    'notepadplusplus',

    # -----------------------------------------------------------
    # Dev runtimes & package managers
    # (skip any you don't personally use)
    # -----------------------------------------------------------
    'nodejs-lts',
    'python',
    'openjdk',
    'golang',
    'rust',

    # -----------------------------------------------------------
    # Containers / virtualization
    # -----------------------------------------------------------
    'docker-desktop',

    # -----------------------------------------------------------
    # Cloud & infra CLIs
    # -----------------------------------------------------------
    'awscli',
    'azure-cli',
    'terraform',
    'kubernetes-cli',       # kubectl

    # -----------------------------------------------------------
    # Networking / remote access
    # -----------------------------------------------------------
    'putty',                # ssh/telnet client + puttygen
    'winscp',               # GUI sftp/scp, complements rsync
    'openssh',              # ssh/scp/sftp client+server if not already present
    'mobaxterm',            # alternative all-in-one terminal + X server
    'nmap',                 # network scanner 

    # -----------------------------------------------------------
    # API / DB tooling
    # -----------------------------------------------------------
    'postman',
    'dbeaver',              # universal DB GUI client

    # -----------------------------------------------------------
    # System utilities (Sysinternals-adjacent, general QoL)
    # -----------------------------------------------------------
    'powertoys',            # not enough people know about this. It's the best thing on windows no-one knows about! Window snapping, FancyZones, PowerToys Run, etc.
    'sysinternals',         # full Sysinternals suite - these are still going strong after all these years
    'everything',           # instant file search
    'treesizefree',         # disk usage visualizer

    # -----------------------------------------------------------
    # Browsers (beyond Chrome, useful for cross-browser testing)
    # -----------------------------------------------------------
    'firefox',
    'microsoft-edge',

    # -----------------------------------------------------------
    # Media / misc
    # -----------------------------------------------------------
    'vlc',
    'ffmpeg',
    'greenshot',            # lightweight screenshot tool

    # -----------------------------------------------------------
    # Fonts (nice with Windows Terminal / vim / vscode)
    # -----------------------------------------------------------
    'cascadia-code-nerd-font'
)

$failedPackages = New-Object System.Collections.Generic.List[string]

Write-Host "Installing $($packages.Count) package(s)..." -ForegroundColor Cyan
Write-Log "Installing $($packages.Count) package(s): $($packages -join ', ')"

foreach ($pkg in $packages) {
    try {
        if ($OnWindows) {
            Assert-UserComSpecStillClear
            # A package script may have reloaded session variables. Pin this again
            # before the next installer starts cmd.exe.
            $env:ComSpec = Join-Path -Path ([System.Environment]::GetFolderPath('System')) -ChildPath 'cmd.exe'
        }
        Write-Host "==> Installing $pkg" -ForegroundColor Yellow
        Write-Log "BEGIN install: $pkg"

        # Chocolatey's setup can reload session variables from the registry, which
        # would put TEMP back on the user's profile and could bring back a user
        # ChocolateyInstall or download URL.
        Use-ProtectedTemp
        Use-MachineChocolateyVariables

        if ($pkg -eq 'nodejs-lts') {
            Protect-UserNodeInstallPathKey
        }

        # Chocolatey's bootstrap often leaves ErrorAction Stop. Under Stop,
        # 2>&1 turns choco's own stderr into a terminating error on Windows
        # PowerShell 5.1 even when the install succeeded.
        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $output = & choco install -y $pkg 2>&1
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previousErrorAction
        }

        if ($UseLogging) {
            Add-Content -Path $LogPath -Value $output
        }

        if ($exitCode -eq 0) {
            Write-Host "✅ $pkg installed successfully" -ForegroundColor Green
            Write-Log "SUCCESS install: $pkg (exit code $exitCode)"
        }
        else {
            Write-Warning "❌ $pkg failed (exit code $exitCode)"
            Write-Log "FAIL install: $pkg (exit code $exitCode)"
            $failedPackages.Add($pkg) | Out-Null
        }
    }
    catch {
        if ((Test-PipelineStop $_) -or $_.Exception.Message -like 'User ComSpec is set*') {
            throw
        }
        Write-Warning "❌ $pkg failed: $($_.Exception.Message)"
        Write-Log "FAIL install: $pkg ($($_.Exception.Message))"
        $failedPackages.Add($pkg) | Out-Null
    }
}
}
finally {
    # Restore TEMP before the AutoRun recovery file is removed. Off Windows
    # that file is under the process temp path, which follows TEMP.
    try {
        Restore-InstallEnvironment
    }
    catch {
        Write-Warning "Unable to restore TEMP or remove the protected temp directory. Error: $($_.Exception.Message)"
        Write-Log "FAIL restore install environment: $($_.Exception.Message)"
    }
    try {
        Restore-InstallGuards
    }
    catch {
        Write-Warning "Unable to restore cmd.exe AutoRun or remove the integrity labels. Error: $($_.Exception.Message)"
        Write-Log "FAIL restore at end: $($_.Exception.Message)"
    }
}

Write-Host ""
Write-Host "Install run complete." -ForegroundColor Cyan
Write-Log "Install run complete. Failures: $($failedPackages.Count)"

if ($failedPackages.Count -gt 0) {
    $failedList = $failedPackages -join ', '
    Write-Warning "Some package installs failed: $failedList"
    Write-Host "Review output above and retry failed packages individually." -ForegroundColor Yellow

    if ($UseLogging) {
        Write-Host "Log file: $LogPath" -ForegroundColor Yellow
        Write-Log "Failed packages: $failedList"
    }
}
else {
    Write-Host "✅ All packages installed successfully." -ForegroundColor Green
    if ($UseLogging) {
        Write-Host "Log file: $LogPath" -ForegroundColor Green
    }
}
