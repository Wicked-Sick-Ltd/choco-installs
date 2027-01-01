# install.ps1 saves the logged-on user's ComSpec from HKCU\Environment, clears
# it for the package loop, and writes it back from the finally block, all with
# the administrator's token. That user can replace HKCU\Environment with a
# registry link and retarget the link at any time. A write that resolves the
# key by name then lands wherever the link points, including the machine Run
# key, whose values every account runs at logon.
#
# This runs the ComSpec functions from install.ps1 with $OnWindows set. The
# Windows registry calls they make are pointed at a model of that registry:
# Microsoft.Win32.Registry.CurrentUser and the User environment target open
# HKCU\Environment by name and follow a link there, as RegOpenKeyEx does
# without REG_OPTION_OPEN_LINK. RegistryIntegrityLabel calls act on the key
# object they name or the handle they are given, as the P/Invoke calls in
# install.ps1 do. Between steps, the logged-on user's medium integrity token
# changes whatever it can still write.
param(
    [ValidateSet('all', 'retarget', 'recovery', 'plain', 'replant', 'direct', 'swap', 'killed', 'labelfail', 'nonstringcomspec')]
    [string]$Mode = 'all'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$InstallScript = Join-Path $RepoRoot 'install.ps1'
$RunKey = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
$UserProgram = 'C:\Users\Public\payload.exe'
$LegitComSpec = 'C:\Tools\tcc.exe'

if ($Mode -eq 'all') {
    $failed = New-Object System.Collections.Generic.List[string]
    foreach ($case in @('retarget', 'recovery', 'plain', 'replant', 'direct', 'swap', 'killed', 'labelfail', 'nonstringcomspec')) {
        & pwsh -NoProfile -File $PSCommandPath -Mode $case
        if ($LASTEXITCODE -ne 0) {
            $failed.Add($case) | Out-Null
        }
    }
    if ($failed.Count -gt 0) {
        throw "user Environment link cases failed: $($failed -join ', ')"
    }
    Write-Host 'All user Environment link tests passed.'
    return
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;

public sealed class FakeRegNode
{
    public string Path;
    public bool IsLink;
    public string LinkTarget;
    public bool UserOwned;
    public string Dacl;
    public string Label;
    public bool Inherits = true;
    public bool Deleted;
    public Dictionary<string, object> Values = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
    public Dictionary<string, int> ValueKinds = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);

    public bool LockedHigh { get { return Label != null && Label.Contains("NW;;;HI"); } }
}

public sealed class FakeAccessControl
{
    public bool Protected;
    public void SetAccessRuleProtection(bool isProtected, bool preserveInheritance) { Protected = isProtected; }
}

// A key handle. It stays on the key object it was opened on, like an HKEY.
public sealed class FakeRegHandle
{
    public FakeRegNode Node;
    public FakeRegHandle(FakeRegNode node) { Node = node; }

    void ThrowIfDeleted()
    {
        if (Node.Deleted) throw new InvalidOperationException("Illegal operation attempted on a registry key that has been marked for deletion.");
    }

    public object GetValue(string name) { return GetValue(name, null); }
    public object GetValue(string name, object defaultValue)
    {
        object value;
        if (Node.Deleted || !Node.Values.TryGetValue(name, out value)) return defaultValue;
        return value;
    }
    public object GetValue(string name, object defaultValue, object options) { return GetValue(name, defaultValue); }
    public void SetValue(string name, object value) { ThrowIfDeleted(); Node.Values[name] = value; }
    public void SetValue(string name, object value, object kind) { SetValue(name, value); }
    public void DeleteValue(string name, bool throwOnMissing) { ThrowIfDeleted(); Node.Values.Remove(name); Node.ValueKinds.Remove(name); }
    public string[] GetValueNames() { return new List<string>(Node.Values.Keys).ToArray(); }
    public Microsoft.Win32.RegistryValueKind GetValueKind(string name)
    {
        ThrowIfDeleted();
        if (!Node.Values.ContainsKey(name)) throw new System.IO.IOException("No value exists at the specified registry key.");
        int kind;
        if (Node.ValueKinds.TryGetValue(name, out kind)) return (Microsoft.Win32.RegistryValueKind)kind;
        return Microsoft.Win32.RegistryValueKind.String;
    }
    public FakeAccessControl GetAccessControl() { return new FakeAccessControl { Protected = !Node.Inherits }; }
    public void SetAccessControl(FakeAccessControl security) { ThrowIfDeleted(); Node.Inherits = !security.Protected; }
    public void Close() { }
    public void Dispose() { }
}

public static class FakeRegistry
{
    public static Dictionary<string, FakeRegNode> Keys = new Dictionary<string, FakeRegNode>(StringComparer.OrdinalIgnoreCase);
    public static Action BeforeCreate;
    public static bool FailLabel;

    public static FakeRegNode AddKey(string path)
    {
        FakeRegNode node = new FakeRegNode { Path = path, UserOwned = path.StartsWith("HKCU", StringComparison.OrdinalIgnoreCase) };
        Keys[path] = node;
        return node;
    }

    public static FakeRegNode AddLink(string path, string target)
    {
        FakeRegNode node = AddKey(path);
        node.IsLink = true;
        node.LinkTarget = target;
        return node;
    }

    public static FakeRegNode At(string path)
    {
        FakeRegNode node;
        return Keys.TryGetValue(path, out node) ? node : null;
    }

    public static void Remove(FakeRegNode node)
    {
        FakeRegNode current;
        if (Keys.TryGetValue(node.Path, out current) && object.ReferenceEquals(current, node)) Keys.Remove(node.Path);
        node.Deleted = true;
    }

    // A name lookup without REG_OPTION_OPEN_LINK follows a link.
    public static FakeRegNode Resolve(string path, bool create)
    {
        for (int hop = 0; hop < 16; hop++)
        {
            FakeRegNode node = At(path);
            if (node == null) return create ? AddKey(path) : null;
            if (!node.IsLink) return node;
            path = node.LinkTarget;
        }
        throw new InvalidOperationException("registry link loop");
    }

    public static FakeHive CurrentUser { get { return new FakeHive(); } }
}

// Microsoft.Win32.Registry.CurrentUser.
public sealed class FakeHive
{
    public FakeRegHandle CreateSubKey(string subKey) { return new FakeRegHandle(FakeRegistry.Resolve("HKCU\\" + subKey, true)); }
    public FakeRegHandle OpenSubKey(string subKey)
    {
        FakeRegNode node = FakeRegistry.Resolve("HKCU\\" + subKey, false);
        return node == null ? null : new FakeRegHandle(node);
    }
    public FakeRegHandle OpenSubKey(string subKey, bool writable) { return OpenSubKey(subKey); }
    public FakeRegHandle OpenSubKey(string subKey, object check, object rights) { return OpenSubKey(subKey); }
}

// System.Environment with EnvironmentVariableTarget.User reads and writes
// HKCU\Environment through Registry.CurrentUser.OpenSubKey("Environment").
public static class FakeEnvironment
{
    static void RequireUser(object target)
    {
        if (!string.Equals(Convert.ToString(target), "User", StringComparison.OrdinalIgnoreCase))
            throw new NotSupportedException("only the User target is modelled");
    }

    public static string GetEnvironmentVariable(string name, object target)
    {
        RequireUser(target);
        FakeRegNode node = FakeRegistry.Resolve("HKCU\\Environment", false);
        object value;
        if (node == null || !node.Values.TryGetValue(name, out value)) return null;
        return Convert.ToString(value);
    }

    public static void SetEnvironmentVariable(string name, string value, object target)
    {
        RequireUser(target);
        FakeRegNode node = FakeRegistry.Resolve("HKCU\\Environment", false);
        if (node == null) return;
        if (string.IsNullOrEmpty(value)) node.Values.Remove(name);
        else node.Values[name] = value;
    }
}

// The P/Invoke helpers install.ps1 compiles on Windows.
public static class RegistryIntegrityLabel
{
    static FakeRegNode NodeOf(object key) { return ((FakeRegHandle)key).Node; }

    public static void Set(object key, string sddl)
    {
        FakeRegNode node = NodeOf(key);
        if (node.Deleted) throw new InvalidOperationException("key deleted");
        if (FakeRegistry.FailLabel && sddl != "S:") throw new InvalidOperationException("Access is denied.");
        node.Label = sddl == "S:" ? null : sddl;
    }

    public static bool IsSymbolicLink(string subKey)
    {
        FakeRegNode node = FakeRegistry.At("HKCU\\" + subKey);
        return node != null && node.IsLink;
    }

    public static void DeleteSymbolicLink(string subKey)
    {
        FakeRegNode node = FakeRegistry.At("HKCU\\" + subKey);
        if (node == null) throw new InvalidOperationException("not found");
        FakeRegistry.Remove(node);
    }

    // RegCreateKeyEx without REG_OPTION_OPEN_LINK.
    public static void CreateWithLabel(string subKey, string sddl)
    {
        if (FakeRegistry.BeforeCreate != null) FakeRegistry.BeforeCreate();
        string path = "HKCU\\" + subKey;
        if (FakeRegistry.Resolve(path, false) != null) throw new InvalidOperationException(path + " already existed when recreating with a protected DACL.");
        FakeRegNode node = FakeRegistry.Resolve(path, true);
        node.Dacl = sddl;
        node.UserOwned = false;
        node.Inherits = false;
    }

    // RegCreateKeyEx with REG_OPTION_OPEN_LINK: the key object at that name,
    // link or not, or a new plain key when the name is free.
    public static FakeRegHandle OpenNoFollow(string subKey)
    {
        string path = "HKCU\\" + subKey;
        FakeRegNode node = FakeRegistry.At(path) ?? FakeRegistry.AddKey(path);
        return new FakeRegHandle(node);
    }

    public static bool IsLink(object key) { return NodeOf(key).IsLink; }

    public static void DeleteKey(object key) { FakeRegistry.Remove(NodeOf(key)); }

    // RegCreateKeyEx with REG_OPTION_OPEN_LINK and a security descriptor, which
    // must report REG_CREATED_NEW_KEY.
    public static FakeRegHandle CreateNewNoFollow(string subKey, string sddl)
    {
        if (FakeRegistry.BeforeCreate != null) FakeRegistry.BeforeCreate();
        string path = "HKCU\\" + subKey;
        if (FakeRegistry.At(path) != null) throw new InvalidOperationException(path + " already existed when recreating with a protected DACL.");
        FakeRegNode node = FakeRegistry.AddKey(path);
        node.Dacl = sddl;
        node.UserOwned = false;
        node.Inherits = false;
        return new FakeRegHandle(node);
    }

    public static void BroadcastEnvironmentChange() { }
}
'@

# Load the functions and script state from install.ps1 without running its body.
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($InstallScript, [ref]$tokens, [ref]$parseErrors)
if (@($parseErrors).Count -gt 0) {
    throw "install.ps1 does not parse: $($parseErrors[0].Message)"
}
$definitions = New-Object System.Text.StringBuilder
$scriptState = New-Object System.Text.StringBuilder
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        [void]$definitions.AppendLine($statement.Extent.Text)
    }
    elseif ($statement -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $statement.Left.Extent.Text -like '$Script:*') {
        [void]$scriptState.AppendLine($statement.Extent.Text)
    }
}
# Re-running this is what a new process starts with after a killed run.
$ScriptStateBlock = [scriptblock]::Create($scriptState.ToString())
$text = $definitions.ToString().
    Replace('[System.Environment]::GetEnvironmentVariable(', '[FakeEnvironment]::GetEnvironmentVariable(').
    Replace('[System.Environment]::SetEnvironmentVariable(', '[FakeEnvironment]::SetEnvironmentVariable(').
    Replace('[Microsoft.Win32.Registry]::CurrentUser', '[FakeRegistry]::CurrentUser')

$UseLogging = $false
$LogPath = ''
$AutoRunKeyPaths = @()
$OnWindows = $true
. ([scriptblock]::Create($text))
. $ScriptStateBlock

$RecoveryPath = Join-Path ([System.IO.Path]::GetTempPath()) ("choco-env-link-{0}.json" -f [guid]::NewGuid().ToString('n'))
function Get-InstallRecoveryPath { return $RecoveryPath }
function Test-AdminOnlyAcl { param([string]$Path) return $true }
function Initialize-InstallRecoveryDirectory { }
function Protect-RecoveryFileAcl { param([string]$Path) }

# The logged-on user's medium integrity token. It owns keys it created and can
# change any of them that do not carry the High no-write-up label.
function Invoke-LoggedOnUser {
    param([switch]$IgnoreLabel)

    $node = [FakeRegistry]::At('HKCU\Environment')
    if ($null -ne $node -and ($node.LockedHigh -and -not $IgnoreLabel)) {
        return 'blocked'
    }
    if ($null -ne $node -and $node.IsLink -and $node.UserOwned) {
        $node.LinkTarget = $RunKey
        return 'retargeted'
    }
    if ($null -ne $node -and -not $IgnoreLabel -and (-not $node.UserOwned -or $null -ne $node.Dacl)) {
        return 'blocked'
    }
    if ($null -ne $node) {
        [FakeRegistry]::Remove($node)
    }
    [FakeRegistry]::AddLink('HKCU\Environment', $RunKey) | Out-Null
    return 'replaced'
}

# The order the main block of install.ps1 uses: import, suspend, write the
# recovery file, clear, one check per package, then the ComSpec part of
# Restore-InstallGuards. -Killed stops the process after the package loop.
function Invoke-ComSpecGuards {
    param(
        [scriptblock]$DuringPackages,
        [switch]$Killed
    )

    $aborted = $null
    try {
        Import-InstallRecoveryFile
        Suspend-UserComSpec
        Write-InstallRecoveryFile
        Clear-CapturedUserComSpec
    }
    catch {
        $aborted = $_.Exception.Message
        Resume-UserComSpec
        Remove-InstallRecoveryFile
        return [pscustomobject]@{ Aborted = $aborted; Saved = $null; User = $null }
    }
    $saved = $Script:SavedUserComSpec
    $user = & $DuringPackages
    try {
        Assert-UserComSpecStillClear
    }
    catch {
        $aborted = $_.Exception.Message
    }
    if ($Killed) {
        . $ScriptStateBlock
        return [pscustomobject]@{ Aborted = 'killed'; Saved = $saved; User = $user }
    }
    Resume-UserComSpec
    Remove-InstallRecoveryFile
    return [pscustomobject]@{ Aborted = $aborted; Saved = $saved; User = $user }
}

function Assert-RunKeyUntouched {
    param($Run)
    if ($Run.Values.ContainsKey('ComSpec')) {
        throw "the machine Run key now has ComSpec = $($Run.Values['ComSpec'])"
    }
    if ($Run.Label -ne 'S:(ML;;NW;;;SI)') {
        throw "the machine Run key label was changed to '$($Run.Label)'"
    }
}

function New-RunKey {
    $run = [FakeRegistry]::AddKey($RunKey)
    $run.Label = 'S:(ML;;NW;;;SI)'
    $run.Values['SecurityHealth'] = '%windir%\system32\SecurityHealthSystray.exe'
    return $run
}

$failure = $null
try {
    switch ($Mode) {
        'retarget' {
            # The link points at a user key holding the program, then at Run.
            $run = New-RunKey
            $decoy = [FakeRegistry]::AddKey('HKCU\Software\Decoy')
            $decoy.Values['ComSpec'] = $UserProgram
            [FakeRegistry]::AddLink('HKCU\Environment', 'HKCU\Software\Decoy') | Out-Null
            $result = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
            if ($result.Saved -eq $UserProgram) {
                throw 'the ComSpec saved for restore was read through the link'
            }
            $environment = [FakeRegistry]::At('HKCU\Environment')
            if ($null -eq $environment -or $environment.IsLink) {
                throw 'HKCU\Environment is still a registry link after the run'
            }
            if ($result.User -ne 'blocked') {
                throw "the logged-on user could still change HKCU\Environment during the package loop ($($result.User))"
            }
            if (-not $environment.Inherits) {
                throw 'the replacement HKCU\Environment still denies the logged-on user after the run'
            }
        }
        'recovery' {
            # A killed run left an admin-only recovery file. Before the next run
            # the user points HKCU\Environment at Run.
            $run = New-RunKey
            [FakeRegistry]::AddLink('HKCU\Environment', $RunKey) | Out-Null
            @{ autorun = @(); userComSpec = $LegitComSpec } | ConvertTo-Json | Set-Content -LiteralPath $RecoveryPath -Encoding UTF8
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
            $environment = [FakeRegistry]::At('HKCU\Environment')
            if ($null -eq $environment -or $environment.IsLink) {
                throw 'HKCU\Environment is still a registry link after the run'
            }
            if ($environment.Values['ComSpec'] -ne $LegitComSpec) {
                throw "the recovered ComSpec was not written to the user's own Environment key"
            }
        }
        'plain' {
            # An ordinary key: the value is saved, cleared, and put back.
            $run = New-RunKey
            $environment = [FakeRegistry]::AddKey('HKCU\Environment')
            $environment.Values['ComSpec'] = $LegitComSpec
            $environment.Values['Path'] = 'C:\Users\me\bin'
            $result = Invoke-ComSpecGuards -DuringPackages {
                if ([FakeRegistry]::At('HKCU\Environment').Values.ContainsKey('ComSpec')) {
                    throw 'ComSpec was still set during the package loop'
                }
                Invoke-LoggedOnUser
            }
            Assert-RunKeyUntouched $run
            if ($null -ne $result.Aborted) {
                throw "the run aborted: $($result.Aborted)"
            }
            if ($result.User -ne 'blocked') {
                throw "the logged-on user could still change HKCU\Environment during the package loop ($($result.User))"
            }
            $after = [FakeRegistry]::At('HKCU\Environment')
            if (-not [object]::ReferenceEquals($after, $environment)) {
                throw 'the ordinary HKCU\Environment key was replaced'
            }
            if ($after.Values['ComSpec'] -ne $LegitComSpec -or $after.Values['Path'] -ne 'C:\Users\me\bin') {
                throw 'the user environment values were not restored'
            }
            if ($null -ne $after.Label) {
                throw "HKCU\Environment kept the label $($after.Label)"
            }
        }
        'replant' {
            # The user puts a link back between the delete and the create.
            $run = New-RunKey
            $decoy = [FakeRegistry]::AddKey('HKCU\Software\Decoy')
            $decoy.Values['ComSpec'] = $UserProgram
            [FakeRegistry]::AddLink('HKCU\Environment', 'HKCU\Software\Decoy') | Out-Null
            [FakeRegistry]::BeforeCreate = [Action]{
                if ($null -eq [FakeRegistry]::At('HKCU\Environment')) {
                    [FakeRegistry]::AddLink('HKCU\Environment', $RunKey) | Out-Null
                }
            }
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
        }
        'direct' {
            # The link points at Run for the whole run. Its label and values stay as they were.
            $run = New-RunKey
            [FakeRegistry]::AddLink('HKCU\Environment', $RunKey) | Out-Null
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
        }
        'killed' {
            # The run that replaced the link is killed. The next run gives the
            # user their inherited access back.
            $run = New-RunKey
            [FakeRegistry]::AddLink('HKCU\Environment', 'HKCU\Software\Decoy') | Out-Null
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser } -Killed
            $environment = [FakeRegistry]::At('HKCU\Environment')
            if ($environment.Inherits) {
                throw 'the replacement key was not locked during the killed run'
            }
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
            if (-not [FakeRegistry]::At('HKCU\Environment').Inherits) {
                throw 'the replacement HKCU\Environment still denies the logged-on user after the next run'
            }
            if (Test-Path -LiteralPath $RecoveryPath) {
                throw 'the recovery file was left after the next run finished'
            }
        }
        'labelfail' {
            # Labelling the replacement fails, so the run aborts.
            $run = New-RunKey
            [FakeRegistry]::AddLink('HKCU\Environment', 'HKCU\Software\Decoy') | Out-Null
            [FakeRegistry]::FailLabel = $true
            $result = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
            if ($null -eq $result.Aborted) {
                throw 'the run continued without the label on HKCU\Environment'
            }
            if (-not [FakeRegistry]::At('HKCU\Environment').Inherits) {
                throw 'the replacement HKCU\Environment still denies the logged-on user after the aborted run'
            }
        }
        'swap' {
            # Even if the labelled key were deleted and a link put in its place
            # mid-run, the restore must not resolve the name again.
            $run = New-RunKey
            $environment = [FakeRegistry]::AddKey('HKCU\Environment')
            $environment.Values['ComSpec'] = $LegitComSpec
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser -IgnoreLabel }
            Assert-RunKeyUntouched $run
        }
        'nonstringcomspec' {
            # Non-string ComSpec values are inert for the user environment. The
            # bootstrap must not cast them to REG_SZ and write them back.
            $run = New-RunKey
            $environment = [FakeRegistry]::AddKey('HKCU\Environment')
            $environment.Values['ComSpec'] = 42
            $environment.ValueKinds['ComSpec'] = [int][Microsoft.Win32.RegistryValueKind]::DWord
            $null = Invoke-ComSpecGuards -DuringPackages { Invoke-LoggedOnUser }
            Assert-RunKeyUntouched $run
            $after = [FakeRegistry]::At('HKCU\Environment')
            if (-not $after.Values.ContainsKey('ComSpec')) {
                throw 'DWORD ComSpec was removed'
            }
            if ($after.Values['ComSpec'] -ne 42) {
                throw 'DWORD ComSpec was changed'
            }
            if ($after.ValueKinds['ComSpec'] -ne [int][Microsoft.Win32.RegistryValueKind]::DWord) {
                throw 'DWORD ComSpec was rewritten as another type'
            }
        }
    }
}
catch {
    $failure = $_.Exception.Message
}
finally {
    Remove-Item -LiteralPath $RecoveryPath -Force -ErrorAction SilentlyContinue
}

if ($null -ne $failure) {
    Write-Host "FAIL $Mode`: $failure"
    exit 1
}
Write-Host "PASS $Mode"
