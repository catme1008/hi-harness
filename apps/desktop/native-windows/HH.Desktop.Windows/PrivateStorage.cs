using System;
using System.Diagnostics;
using System.IO;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;

namespace HH.Desktop.Windows;

internal static class PrivateStorage
{
    internal static string SystemTemporaryDirectory(Func<string>? localAppDataProvider = null)
    {
        var localAppData = (localAppDataProvider ?? (() => Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData)))();
        if (string.IsNullOrWhiteSpace(localAppData) || !Path.IsPathFullyQualified(localAppData))
            throw new IOException("system_temp_dir_unavailable");
        var temp = Path.Combine(localAppData, "Temp");
        try
        {
            if (!Directory.Exists(temp))
                throw new IOException("system_temp_dir_unavailable");
            if ((File.GetAttributes(temp) & FileAttributes.ReparsePoint) != 0)
                throw new IOException("system_temp_dir_unavailable");
            var probe = Path.Combine(temp, ".hh-temp-check-" + Guid.NewGuid().ToString("N"));
            using var stream = new FileStream(probe, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1, FileOptions.DeleteOnClose);
            return temp;
        }
        catch (IOException error) when (error.Message == "system_temp_dir_unavailable")
        {
            throw;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            throw new IOException("system_temp_dir_unavailable", error);
        }
    }

    internal static void ApplySystemTempEnvironment(ProcessStartInfo start, Func<string>? localAppDataProvider = null)
    {
        var temp = SystemTemporaryDirectory(localAppDataProvider);
        start.Environment["TEMP"] = temp;
        start.Environment["TMP"] = temp;
        start.Environment.Remove("TMPDIR");
    }

    internal static string EnsureProcessTempEnvironment(Func<string>? localAppDataProvider = null)
    {
        var temp = SystemTemporaryDirectory(localAppDataProvider);
        Environment.SetEnvironmentVariable("TEMP", temp);
        Environment.SetEnvironmentVariable("TMP", temp);
        Environment.SetEnvironmentVariable("TMPDIR", null);
        return temp;
    }

    internal static string Root(bool installed)
    {
        var name = WindowsEdition.Workspace == "public" ? "hiharness" : "HH";
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            installed ? name : name + "-Development");
    }

    public static string PrepareWorkspace(string profile, bool installed = false)
    {
        var root = Root(installed);
        var parent = Path.Combine(root, "workspaces");
        foreach (var path in new[] { root, parent })
        {
            var info = Directory.CreateDirectory(path);
            if ((info.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("workspace_reparse_point");
        }
        var directory = new DirectoryInfo(Path.Combine(parent, profile));
        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User ?? throw new InvalidOperationException("current_user_required");
        var system = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
        var acl = new DirectorySecurity();
        acl.SetOwner(user);
        acl.SetAccessRuleProtection(true, false);
        foreach (var sid in new[] { user, system })
            acl.AddAccessRule(new FileSystemAccessRule(sid, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                PropagationFlags.None, AccessControlType.Allow));
        if (!directory.Exists)
        {
            directory.Create(acl);
            directory.Refresh();
        }
        if ((directory.Attributes & FileAttributes.ReparsePoint) != 0)
            throw new IOException("workspace_reparse_point");
        var actual = directory.GetAccessControl();
        if (!user.Equals(actual.GetOwner(typeof(SecurityIdentifier))) || !actual.AreAccessRulesProtected)
            throw new IOException("workspace_permissions_invalid");
        foreach (FileSystemAccessRule rule in actual.GetAccessRules(true, true, typeof(SecurityIdentifier)))
            if (rule.AccessControlType == AccessControlType.Allow &&
                !user.Equals(rule.IdentityReference) && !system.Equals(rule.IdentityReference))
                throw new IOException("workspace_permissions_invalid");
        return directory.FullName;
    }

    public static int Transform(bool protect, string entropy)
    {
        try
        {
            using var input = Console.OpenStandardInput();
            using var buffer = new MemoryStream();
            var chunk = new byte[8192];
            for (int read; (read = input.Read(chunk)) > 0;)
            {
                if (buffer.Length + read > 1024 * 1024) return 1;
                buffer.Write(chunk, 0, read);
            }
            var bytes = buffer.ToArray();
            var scope = Convert.FromHexString(entropy);
            var result = protect
                ? ProtectedData.Protect(bytes, scope, DataProtectionScope.CurrentUser)
                : ProtectedData.Unprotect(bytes, scope, DataProtectionScope.CurrentUser);
            using var output = Console.OpenStandardOutput();
            output.Write(result);
            return 0;
        }
        catch (CryptographicException) { return 1; }
    }
}
