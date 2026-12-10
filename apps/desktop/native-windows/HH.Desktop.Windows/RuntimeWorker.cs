using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

namespace HH.Desktop.Windows;

internal static class RuntimeWorker
{
    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimits
    {
        public long PerProcessUserTime, PerJobUserTime;
        public uint Flags;
        public nuint MinWorkingSet, MaxWorkingSet;
        public uint ActiveProcesses;
        public nuint Affinity;
        public uint PriorityClass, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public BasicLimits Basic;
        public ulong ReadOperations, WriteOperations, OtherOperations;
        public ulong ReadBytes, WriteBytes, OtherBytes;
        public nuint ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern SafeFileHandle CreateJobObjectW(IntPtr attributes, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(SafeFileHandle job, int type, ref ExtendedLimits limits, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeProcessHandle process);

    internal static SafeFileHandle CreateJob()
    {
        var job = CreateJobObjectW(IntPtr.Zero, IntPtr.Zero);
        var limits = new ExtendedLimits { Basic = new BasicLimits { Flags = 0x2000 } }; // KILL_ON_JOB_CLOSE
        if (job.IsInvalid || !SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>()))
        {
            var error = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(error);
        }

        return job;
    }

    // stdin 由开发启动器持有；关闭管道后先让 worker 自行落盘，再清退它的子进程。
    public static async Task<int> Run(string node, string gate, string entry, string data, string resources, string nonce)
    {
        using var job = CreateJob();
        var start = new ProcessStartInfo(node) { UseShellExecute = false, RedirectStandardInput = true };
        start.Environment["HH_WINDOWS_SECRET_HELPER"] = Environment.ProcessPath;
        start.Environment.Remove("NODE_OPTIONS");
        start.Environment.Remove("NODE_PATH");
        PrivateStorage.ApplySystemTempEnvironment(start);
        start.ArgumentList.Add("--import");
        start.ArgumentList.Add(new Uri(Path.GetFullPath(gate)).AbsoluteUri);
        foreach (var arg in new[] { entry, "serve", data, resources, nonce })
            start.ArgumentList.Add(arg);
        using var worker = Process.Start(start) ?? throw new InvalidOperationException("worker_start_failed");
        try
        {
            if (!AssignProcessToJobObject(job, worker.SafeHandle))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            await worker.StandardInput.BaseStream.WriteAsync(new byte[] { 1 });
            await worker.StandardInput.BaseStream.FlushAsync();
            var exited = worker.WaitForExitAsync();
            var lifeline = Task.Run(() => Console.OpenStandardInput().ReadByte());
            if (await Task.WhenAny(exited, lifeline) == lifeline)
            {
                worker.StandardInput.Close();
                if (await Task.WhenAny(exited, Task.Delay(10_000)) != exited) return 1;
            }
            await exited;
            return worker.ExitCode;
        }
        finally
        {
            // 即使加入 Job 失败，gate 也只会收到 EOF，业务入口不会开始执行。
            worker.StandardInput.Close();
        }
    }
}
