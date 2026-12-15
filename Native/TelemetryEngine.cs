using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace TM2 {
    public static class TelemetryEngine {
        private const uint IOCTL_DISK_PERFORMANCE = 0x00070020;
        private const uint FILE_SHARE_READ_WRITE = 0x00000003;
        private const uint OPEN_EXISTING = 3;
        private static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

        [StructLayout(LayoutKind.Sequential)]
        private struct SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION {
            public long IdleTime;
            public long KernelTime;
            public long UserTime;
            public long DpcTime;
            public long InterruptTime;
            public uint InterruptCount;
            public uint Reserved;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
        private struct MEMORYSTATUSEX {
            public uint dwLength;
            public uint dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MIB_TCPROW_OWNER_PID {
            public uint state;
            public uint localAddr;
            public uint localPort;
            public uint remoteAddr;
            public uint remotePort;
            public int owningPid;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IO_COUNTERS {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        private struct ProcPrevSample {
            public long CpuTicks;
            public ulong ReadBytes;
            public ulong WriteBytes;
        }

        [DllImport("ntdll.dll")]
        private static extern uint NtQuerySystemInformation(int infoClass, IntPtr info, int length, out int returnLength);

        [DllImport("ntdll.dll")]
        private static extern int NtSuspendProcess(IntPtr processHandle);

        [DllImport("ntdll.dll")]
        private static extern int NtResumeProcess(IntPtr processHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool QueryFullProcessImageName(IntPtr hProcess, int dwFlags, StringBuilder lpExeName, ref int lpdwSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessTimes(IntPtr hProcess, out long creation, out long exit, out long kernel, out long user);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetProcessIoCounters(IntPtr hProcess, out IO_COUNTERS ioCounters);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode, IntPtr lpInBuffer, uint nInBufferSize, byte[] lpOutBuffer, uint nOutBufferSize, out uint lpBytesReturned, IntPtr lpOverlapped);

        [DllImport("iphlpapi.dll", SetLastError = true)]
        private static extern uint GetExtendedTcpTable(IntPtr pTcpTable, ref int dwOutBufLen, bool sort, int ipVersion, int tblClass, uint reserved);

        private static readonly string[] TcpStates = {
            "UNK", "CLOSED", "LISTEN", "SYN_S", "SYN_R", "ESTAB",
            "FIN_W1", "FIN_W2", "CLOSEW", "CLOSING", "LAST_A", "TIME_W", "DELETE"
        };

        private static SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION[] _prevCores;
        private static Dictionary<int, ProcPrevSample> _prevProcs = new Dictionary<int, ProcPrevSample>();
        private static readonly ConcurrentDictionary<int, bool> _suspendedPids = new ConcurrentDictionary<int, bool>();

        private static long _prevDiskReadBytes;
        private static long _prevDiskWriteBytes;
        private static bool _hasDiskBaseline;
        private static Stopwatch _sampleClock = new Stopwatch();
        private static CancellationTokenSource _cts;
        private static volatile TelemetrySnapshot _latest;
        private static long _tick;

        public static TelemetrySnapshot Latest { get { return _latest; } }

        public static void Start(int pollMs = 500) {
            Stop();
            _prevCores = ReadCoreRaw();
            _prevProcs.Clear();
            _hasDiskBaseline = TryReadPhysicalDiskBytes(out _prevDiskReadBytes, out _prevDiskWriteBytes);
            _sampleClock.Restart();

            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            Task.Run(() => {
                while (!token.IsCancellationRequested) {
                    try {
                        _latest = CollectSnapshot();
                    } catch { }
                    Thread.Sleep(pollMs);
                }
            }, token);
        }

        public static void Stop() {
            if (_cts != null) {
                _cts.Cancel();
                _cts.Dispose();
                _cts = null;
            }
        }

        private static SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION[] ReadCoreRaw() {
            int count = Environment.ProcessorCount;
            int structSize = Marshal.SizeOf(typeof(SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION));
            int totalSize = count * structSize;
            IntPtr ptr = Marshal.AllocHGlobal(totalSize);
            try {
                int retLen;
                uint status = NtQuerySystemInformation(8, ptr, totalSize, out retLen);
                var arr = new SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION[count];
                if (status == 0) {
                    for (int i = 0; i < count; i++) {
                        IntPtr row = IntPtr.Add(ptr, i * structSize);
                        arr[i] = (SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION)Marshal.PtrToStructure(row, typeof(SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION));
                    }
                }
                return arr;
            } finally {
                Marshal.FreeHGlobal(ptr);
            }
        }

        private static bool TryReadPhysicalDiskBytes(out long totalRead, out long totalWrite) {
            totalRead = 0;
            totalWrite = 0;
            int hits = 0;
            byte[] buf = new byte[256];

            for (int d = 0; d < 4; d++) {
                IntPtr h = CreateFileW("\\\\.\\PhysicalDrive" + d, 0, FILE_SHARE_READ_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
                if (h == IntPtr.Zero || h == INVALID_HANDLE_VALUE) continue;
                try {
                    uint returned;
                    if (DeviceIoControl(h, IOCTL_DISK_PERFORMANCE, IntPtr.Zero, 0, buf, (uint)buf.Length, out returned, IntPtr.Zero) && returned >= 16) {
                        totalRead += BitConverter.ToInt64(buf, 0);
                        totalWrite += BitConverter.ToInt64(buf, 8);
                        hits++;
                    }
                } finally {
                    CloseHandle(h);
                }
            }
            return hits > 0;
        }

        private static TelemetrySnapshot CollectSnapshot() {
            double elapsedSec = _sampleClock.Elapsed.TotalSeconds;
            if (elapsedSec < 0.05) elapsedSec = 0.5;
            _sampleClock.Restart();

            var snap = new TelemetrySnapshot {
                TickId = Interlocked.Increment(ref _tick),
                Timestamp = DateTime.Now,
                EtwActive = EtwNetworkMonitor.IsActive,
                EtwStatus = EtwNetworkMonitor.Status
            };

            // 1. Per-Core CPU
            var currCores = ReadCoreRaw();
            int cores = currCores.Length;
            snap.CoreUsage = new double[cores];
            double cpuSum = 0;
            for (int i = 0; i < cores; i++) {
                long idle = currCores[i].IdleTime - _prevCores[i].IdleTime;
                long kernel = currCores[i].KernelTime - _prevCores[i].KernelTime;
                long user = currCores[i].UserTime - _prevCores[i].UserTime;
                long total = kernel + user;
                double pct = total > 0 ? Math.Max(0, Math.Min(100, (double)(total - idle) / total * 100.0)) : 0;
                snap.CoreUsage[i] = pct;
                cpuSum += pct;
            }
            _prevCores = currCores;
            snap.TotalCpu = cores > 0 ? cpuSum / cores : 0;

            // 2. RAM
            var mem = new MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX)) };
            if (GlobalMemoryStatusEx(ref mem)) {
                snap.RamTotalGB = mem.ullTotalPhys / 1073741824.0;
                snap.RamUsedGB = (mem.ullTotalPhys - mem.ullAvailPhys) / 1073741824.0;
                snap.RamLoadPct = mem.dwMemoryLoad;
            }

            // 3. ETW Net Rates
            Dictionary<int, double> pidRx, pidTx;
            double totRxKBs, totTxKBs;
            EtwNetworkMonitor.DrainRates(elapsedSec, out pidRx, out pidTx, out totRxKBs, out totTxKBs);
            snap.NetRxKBs = totRxKBs;
            snap.NetTxKBs = totTxKBs;

            // 4. Processes (CPU%, RAM, Per-PID Disk I/O, Per-PID Net)
            var procList = new List<ProcessEntry>();
            var procNames = new Dictionary<int, string>();
            var nextPrev = new Dictionary<int, ProcPrevSample>();
            double fallbackReadBps = 0;
            double fallbackWriteBps = 0;

            var procs = Process.GetProcesses();
            foreach (var p in procs) {
                try {
                    int pid = p.Id;
                    string name = p.ProcessName;
                    procNames[pid] = name;

                    double memMb = 0;
                    int threads = 0;
                    try { memMb = p.WorkingSet64 / 1048576.0; } catch { }
                    try { threads = p.Threads.Count; } catch { }

                    double pCpu = 0;
                    double pReadBps = 0;
                    double pWriteBps = 0;

                    IntPtr h = OpenProcess(0x1000, false, pid); // PROCESS_QUERY_LIMITED_INFORMATION
                    if (h != IntPtr.Zero) {
                        try {
                            long cr, ex, kt, ut;
                            long cpuTicks = 0;
                            if (GetProcessTimes(h, out cr, out ex, out kt, out ut)) {
                                cpuTicks = kt + ut;
                            }

                            IO_COUNTERS io;
                            ulong rBytes = 0, wBytes = 0;
                            if (GetProcessIoCounters(h, out io)) {
                                rBytes = io.ReadTransferCount;
                                wBytes = io.WriteTransferCount;
                            }

                            ProcPrevSample prev;
                            if (_prevProcs.TryGetValue(pid, out prev)) {
                                long dCpu = cpuTicks - prev.CpuTicks;
                                if (dCpu > 0) {
                                    pCpu = Math.Min(100.0, (dCpu / (elapsedSec * 10000000.0 * cores)) * 100.0);
                                }
                                if (rBytes >= prev.ReadBytes) pReadBps = (rBytes - prev.ReadBytes) / elapsedSec;
                                if (wBytes >= prev.WriteBytes) pWriteBps = (wBytes - prev.WriteBytes) / elapsedSec;
                            }

                            nextPrev[pid] = new ProcPrevSample {
                                CpuTicks = cpuTicks,
                                ReadBytes = rBytes,
                                WriteBytes = wBytes
                            };
                        } finally {
                            CloseHandle(h);
                        }
                    }

                    fallbackReadBps += pReadBps;
                    fallbackWriteBps += pWriteBps;

                    double rx = 0, tx = 0;
                    pidRx.TryGetValue(pid, out rx);
                    pidTx.TryGetValue(pid, out tx);

                    bool susp;
                    _suspendedPids.TryGetValue(pid, out susp);

                    procList.Add(new ProcessEntry {
                        Pid = pid,
                        Name = name,
                        CpuPct = pCpu,
                        MemoryMB = memMb,
                        DiskReadBps = pReadBps,
                        DiskWriteBps = pWriteBps,
                        NetRxBps = rx,
                        NetTxBps = tx,
                        Threads = threads,
                        IsSuspended = susp
                    });
                } catch {
                } finally {
                    p.Dispose();
                }
            }
            _prevProcs = nextPrev;
            snap.Processes = procList;

            // 5. Physical Disk Throughput (IOCTL_DISK_PERFORMANCE, fallback to Process I/O sum)
            long curDiskR, curDiskW;
            if (TryReadPhysicalDiskBytes(out curDiskR, out curDiskW)) {
                if (_hasDiskBaseline) {
                    snap.DiskReadMBs = Math.Max(0, (curDiskR - _prevDiskReadBytes) / elapsedSec / 1048576.0);
                    snap.DiskWriteMBs = Math.Max(0, (curDiskW - _prevDiskWriteBytes) / elapsedSec / 1048576.0);
                }
                _prevDiskReadBytes = curDiskR;
                _prevDiskWriteBytes = curDiskW;
                _hasDiskBaseline = true;
                snap.DiskSource = "IOCTL";
            } else {
                snap.DiskReadMBs = fallbackReadBps / 1048576.0;
                snap.DiskWriteMBs = fallbackWriteBps / 1048576.0;
                snap.DiskSource = "PROC-IO";
            }

            // 6. Live IPv4 TCP Sockets + Async Reverse-DNS + ETW Throughput
            snap.Connections = GetTcpRows(procNames, pidRx, pidTx);
            return snap;
        }

        private static List<TcpEntry> GetTcpRows(Dictionary<int, string> procNames, Dictionary<int, double> pidRx, Dictionary<int, double> pidTx) {
            var list = new List<TcpEntry>();
            int buffSize = 0;
            GetExtendedTcpTable(IntPtr.Zero, ref buffSize, true, 2, 5, 0);
            buffSize += 4096;
            IntPtr buff = Marshal.AllocHGlobal(buffSize);
            try {
                if (GetExtendedTcpTable(buff, ref buffSize, true, 2, 5, 0) != 0) return list;
                int rowCount = Marshal.ReadInt32(buff);
                int rowSize = Marshal.SizeOf(typeof(MIB_TCPROW_OWNER_PID));
                IntPtr rowPtr = IntPtr.Add(buff, 4);

                for (int i = 0; i < rowCount; i++) {
                    var row = (MIB_TCPROW_OWNER_PID)Marshal.PtrToStructure(rowPtr, typeof(MIB_TCPROW_OWNER_PID));
                    rowPtr = IntPtr.Add(rowPtr, rowSize);

                    string pName;
                    if (!procNames.TryGetValue(row.owningPid, out pName)) {
                        pName = row.owningPid == 0 ? "System Idle" : ("PID:" + row.owningPid);
                    }

                    string remoteIp = new IPAddress((long)row.remoteAddr).ToString();
                    string state = row.state < TcpStates.Length ? TcpStates[row.state] : row.state.ToString();

                    double rx = 0, tx = 0;
                    pidRx.TryGetValue(row.owningPid, out rx);
                    pidTx.TryGetValue(row.owningPid, out tx);

                    list.Add(new TcpEntry {
                        Pid = row.owningPid,
                        ProcessName = pName,
                        LocalAddr = new IPAddress((long)row.localAddr).ToString(),
                        LocalPort = (ushort)IPAddress.NetworkToHostOrder((short)(row.localPort & 0xFFFF)),
                        RemoteAddr = remoteIp,
                        RemotePort = (ushort)IPAddress.NetworkToHostOrder((short)(row.remotePort & 0xFFFF)),
                        RemoteHost = DnsResolver.ResolveCached(remoteIp),
                        State = state,
                        NetRxBps = rx,
                        NetTxBps = tx
                    });
                }
            } finally {
                Marshal.FreeHGlobal(buff);
            }
            return list;
        }

        public static string GetProcessPath(int pid) {
            IntPtr h = OpenProcess(0x1000, false, pid);
            if (h == IntPtr.Zero) return null;
            try {
                var sb = new StringBuilder(1024);
                int size = sb.Capacity;
                return QueryFullProcessImageName(h, 0, sb, ref size) ? sb.ToString() : null;
            } finally {
                CloseHandle(h);
            }
        }

        public static bool SuspendProcess(int pid) {
            IntPtr h = OpenProcess(0x0800, false, pid);
            if (h == IntPtr.Zero) return false;
            try {
                bool ok = NtSuspendProcess(h) == 0;
                if (ok) _suspendedPids[pid] = true;
                return ok;
            } finally {
                CloseHandle(h);
            }
        }

        public static bool ResumeProcess(int pid) {
            IntPtr h = OpenProcess(0x0800, false, pid);
            if (h == IntPtr.Zero) return false;
            try {
                bool ok = NtResumeProcess(h) == 0;
                if (ok) {
                    bool ignored;
                    _suspendedPids.TryRemove(pid, out ignored);
                }
                return ok;
            } finally {
                CloseHandle(h);
            }
        }
    }
}