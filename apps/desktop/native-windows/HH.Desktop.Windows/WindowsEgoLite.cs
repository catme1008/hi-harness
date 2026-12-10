using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace HH.Desktop.Windows;

internal sealed class WindowsEgoLite(string workspace)
{
    private const string InstallerUrl = "https://cdn.ego.app/setup/windows/x64/egoliteSetup-Y7MbxKIuhzFB.exe";
    private const long MaxInstallerBytes = 256L * 1024 * 1024;
    private static readonly HttpClient Downloads = new(new HttpClientHandler { AllowAutoRedirect = false });
    private string? phase;
    private int? percent;

    private static string? InstalledPath() => new[] {
        Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs")
    }.Where(Path.IsPathFullyQualified)
        .Select(root => Path.Combine(root, "Citro Labs", "ego lite", "Application", "ego.exe"))
        .FirstOrDefault(File.Exists);

    internal object Status() => phase != null
        ? new { state = "installing", phase, percent }
        : new { state = InstalledPath() == null ? "notInstalled" : "needsOpen" };

    internal async Task<object> Install(Func<bool> current)
    {
        if (phase != null) return Status();
        if (InstalledPath() != null) return Status();
        phase = "downloading";
        string? path = null;
        try
        {
            using var time = new CancellationTokenSource(TimeSpan.FromMinutes(5));
            using var response = await Downloads.GetAsync(InstallerUrl, HttpCompletionOption.ResponseHeadersRead, time.Token);
            response.EnsureSuccessStatusCode();
            var size = response.Content.Headers.ContentLength;
            if (size is <= 0 or > MaxInstallerBytes) throw new IOException("ego_download_failed");
            var destination = Path.Combine(workspace, "ego-lite-" + Guid.NewGuid().ToString("N") + ".exe");
            await using (var file = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                64 * 1024, useAsync: true))
            {
                path = destination;
                await using var input = await response.Content.ReadAsStreamAsync(time.Token);
                var buffer = new byte[64 * 1024];
                long received = 0;
                for (int read; (read = await input.ReadAsync(buffer, time.Token)) > 0;)
                {
                    if (!current()) throw new OperationCanceledException();
                    received += read;
                    if (received > MaxInstallerBytes || received > size) throw new IOException("ego_download_failed");
                    await file.WriteAsync(buffer.AsMemory(0, read), time.Token);
                    if (size.HasValue) percent = (int)(received * 100 / size.Value);
                }
                if (received == 0 || (size.HasValue && received != size)) throw new IOException("ego_download_failed");
            }
            phase = "installing";
            percent = null;
            using var installer = await LaunchVerified(path!, current);
            await installer.WaitForExitAsync();
            if (installer.ExitCode != 0 || InstalledPath() == null) throw new IOException("ego_install_failed");
        }
        finally
        {
            phase = null;
            percent = null;
            if (path != null)
                try { File.Delete(path); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                { Trace.TraceWarning("ego_installer_cleanup_failed: " + error.GetType().Name); }
        }
        return Status();
    }

    internal async Task<object> Open(Func<bool> current)
    {
        if (phase != null) return Status();
        var path = InstalledPath() ?? throw new IOException("ego_not_installed");
        using var browser = await LaunchVerified(path, current);
        return Status();
    }

    private static async Task<Process> LaunchVerified(string path, Func<bool> current)
    {
        using var original = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        var verifier = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true
        };
        foreach (var argument in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-Command",
            "$ErrorActionPreference = 'Stop'; $env:PSModulePath = Join-Path $PSHOME 'Modules'; " +
            "$s = Get-AuthenticodeSignature -LiteralPath $env:HH_EGO_LITE_FILE; " +
            "if ($s.Status -ne 'Valid' -or $s.SignerCertificate.GetNameInfo('SimpleName',$false) -ne 'CITRO LABS PTE. LIMITED' -or " +
            "$s.SignerCertificate.Subject -notmatch '(?:^|, )SERIALNUMBER=202543893M(?:,|$)') { exit 1 }; exit 0" })
            verifier.ArgumentList.Add(argument);
        verifier.Environment["HH_EGO_LITE_FILE"] = path;
        PrivateStorage.ApplySystemTempEnvironment(verifier);
        using var check = Process.Start(verifier) ?? throw new IOException("ego_signature_failed");
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(45));
        try { await check.WaitForExitAsync(deadline.Token); }
        catch (OperationCanceledException) { if (!check.HasExited) check.Kill(); throw new IOException("ego_signature_failed"); }
        if (check.ExitCode != 0) throw new IOException("ego_signature_failed");
        if (!current()) throw new OperationCanceledException();
        return Process.Start(new ProcessStartInfo(path) { UseShellExecute = true, WorkingDirectory = Path.GetDirectoryName(path)! })
            ?? throw new Win32Exception("ego_install_failed");
    }
}
