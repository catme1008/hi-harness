using System;
using System.Diagnostics;
using System.IO;
using HH.Desktop.Windows;

var root = Path.Combine(Path.GetTempPath(), "hh-win-temp-check-" + Guid.NewGuid().ToString("N"));
Directory.CreateDirectory(root);
try
{
    var fakeLocalAppData = Path.Combine(root, "LocalAppData");
    var missingTemp = Path.Combine(fakeLocalAppData, "Temp");
    Directory.CreateDirectory(fakeLocalAppData);

    // 1. Missing LocalAppData\Temp must fail explicitly.
    try
    {
        PrivateStorage.SystemTemporaryDirectory(() => fakeLocalAppData);
        throw new Exception("Expected failure when Temp directory is missing");
    }
    catch (IOException error) when (error.Message == "system_temp_dir_unavailable") { }

    // 2. Empty or relative LocalAppData path must fail explicitly.
    foreach (var invalid in new[] { "", "   ", "relative\\path" })
    {
        try
        {
            PrivateStorage.SystemTemporaryDirectory(() => invalid);
            throw new Exception("Expected failure for invalid LocalAppData: " + invalid);
        }
        catch (IOException error) when (error.Message == "system_temp_dir_unavailable") { }
    }

    // 3. Regular file at LocalAppData\Temp must fail explicitly.
    File.WriteAllText(missingTemp, "not-a-directory");
    try
    {
        PrivateStorage.SystemTemporaryDirectory(() => fakeLocalAppData);
        throw new Exception("Expected failure when Temp path is a regular file");
    }
    catch (IOException error) when (error.Message == "system_temp_dir_unavailable") { }
    finally
    {
        File.Delete(missingTemp);
    }

    // 4. Directory junction (reparse point) at LocalAppData\Temp must fail explicitly.
    var junctionTarget = Path.Combine(root, "JunctionTarget");
    Directory.CreateDirectory(junctionTarget);
    using (var mklink = Process.Start(new ProcessStartInfo("cmd.exe", $"/c mklink /J \"{missingTemp}\" \"{junctionTarget}\"")
    {
        UseShellExecute = false,
        CreateNoWindow = true,
        RedirectStandardOutput = true,
        RedirectStandardError = true,
    })!)
    {
        mklink.WaitForExit();
        if (mklink.ExitCode != 0)
            throw new Exception($"mklink /J failed: {mklink.StandardError.ReadToEnd()}");
    }
    try
    {
        PrivateStorage.SystemTemporaryDirectory(() => fakeLocalAppData);
        throw new Exception("Expected failure when Temp path is a directory junction");
    }
    catch (IOException error) when (error.Message == "system_temp_dir_unavailable") { }
    finally
    {
        Directory.Delete(missingTemp);
    }

    // 5. Valid LocalAppData\Temp overrides inherited TEMP/TMP and removes TMPDIR in spawned child processes.
    Directory.CreateDirectory(missingTemp);
    var resolved = PrivateStorage.SystemTemporaryDirectory(() => fakeLocalAppData);
    if (!string.Equals(resolved, missingTemp, StringComparison.OrdinalIgnoreCase))
        throw new Exception($"Unexpected resolved temp directory: {resolved}");

    var start = new ProcessStartInfo("cmd.exe", "/c \"echo TEMP=%TEMP%&echo TMP=%TMP%&echo TMPDIR=%TMPDIR%\"")
    {
        UseShellExecute = false,
        CreateNoWindow = true,
        RedirectStandardOutput = true,
        RedirectStandardError = true,
    };
    start.Environment["TEMP"] = Path.Combine(root, "deleted-external-temp");
    start.Environment["TMP"] = Path.Combine(root, "deleted-external-tmp");
    start.Environment["TMPDIR"] = Path.Combine(root, "deleted-external-tmpdir");
    PrivateStorage.ApplySystemTempEnvironment(start, () => fakeLocalAppData);
    if (!string.Equals(start.Environment["TEMP"], missingTemp, StringComparison.OrdinalIgnoreCase) ||
        !string.Equals(start.Environment["TMP"], missingTemp, StringComparison.OrdinalIgnoreCase) ||
        start.Environment.ContainsKey("TMPDIR"))
        throw new Exception("ApplySystemTempEnvironment did not sanitize TEMP/TMP/TMPDIR");

    using (var child = Process.Start(start)!)
    {
        var output = child.StandardOutput.ReadToEnd();
        child.WaitForExit();
        if (child.ExitCode != 0)
            throw new Exception($"Child env probe failed: {child.StandardError.ReadToEnd()}");
        var lines = output.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length != 3 ||
            !string.Equals(lines[0], $"TEMP={missingTemp}", StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(lines[1], $"TMP={missingTemp}", StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(lines[2], "TMPDIR=%TMPDIR%", StringComparison.Ordinal))
            throw new Exception($"Unexpected child env output: {output}");
    }

    // 6. EnsureProcessTempEnvironment updates current process TEMP/TMP and clears TMPDIR.
    var ensured = PrivateStorage.EnsureProcessTempEnvironment(() => fakeLocalAppData);
    if (!string.Equals(ensured, missingTemp, StringComparison.OrdinalIgnoreCase) ||
        !string.Equals(Environment.GetEnvironmentVariable("TEMP"), missingTemp, StringComparison.OrdinalIgnoreCase) ||
        !string.Equals(Environment.GetEnvironmentVariable("TMP"), missingTemp, StringComparison.OrdinalIgnoreCase) ||
        Environment.GetEnvironmentVariable("TMPDIR") != null)
        throw new Exception("EnsureProcessTempEnvironment did not sanitize process env");

    // 7. Default OS provider succeeds on Windows.
    var systemTemp = PrivateStorage.SystemTemporaryDirectory();
    if (!Directory.Exists(systemTemp))
        throw new Exception($"Default system temp directory does not exist: {systemTemp}");
}
finally
{
    Directory.Delete(root, recursive: true);
}
