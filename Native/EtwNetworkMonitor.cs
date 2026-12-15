using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace TM2 {
    public static class EtwNetworkMonitor {
        private const string SessionName = "TaskManager2_NetETW";
        private const uint WNODE_FLAG_TRACED_GUID = 0x00020000;
        private const uint EVENT_TRACE_REAL_TIME_MODE = 0x00000100;
        private const uint EVENT_TRACE_SYSTEM_LOGGER_MODE = 0x02000000;
        private const uint EVENT_TRACE_FLAG_NETWORK_TCPIP = 0x00010000;
        private const uint EVENT_TRACE_CONTROL_STOP = 1;
        private const uint PROCESS_TRACE_MODE_REAL_TIME = 0x00000100;
        private const uint PROCESS_TRACE_MODE_EVENT_RECORD = 0x10000000;
        private static readonly ulong INVALID_PROCESSTRACE_HANDLE = ulong.MaxValue;

        private static readonly Guid TcpIpGuid = new Guid("9a280ac0-c8e0-11d1-84e2-00c04fb998a2");
        private static readonly Guid UdpIpGuid = new Guid("bf3a50c5-a9c9-4988-a005-2df0b7c80f80");

        [StructLayout(LayoutKind.Sequential)]
        private struct WNODE_HEADER {
            public uint BufferSize;
            public uint ProviderId;
            public ulong HistoricalContext;
            public long TimeStamp;
            public Guid Guid;
            public uint ClientContext;
            public uint Flags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_TRACE_PROPERTIES {
            public WNODE_HEADER Wnode;
            public uint BufferSize;
            public uint MinimumBuffers;
            public uint MaximumBuffers;
            public uint MaximumFileSize;
            public uint LogFileMode;
            public uint FlushTimer;
            public uint EnableFlags;
            public int AgeLimit;
            public uint NumberOfBuffers;
            public uint FreeBuffers;
            public uint EventsLost;
            public uint BuffersWritten;
            public uint LogBuffersLost;
            public uint RealTimeBuffersLost;
            public IntPtr LoggerThreadId;
            public uint LogFileNameOffset;
            public uint LoggerNameOffset;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_DESCRIPTOR {
            public ushort Id;
            public byte Version;
            public byte Channel;
            public byte Level;
            public byte Opcode;
            public ushort Task;
            public ulong Keyword;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_HEADER {
            public ushort Size;
            public ushort HeaderType;
            public ushort Flags;
            public ushort EventProperty;
            public uint ThreadId;
            public uint ProcessId;
            public long TimeStamp;
            public Guid ProviderId;
            public EVENT_DESCRIPTOR EventDescriptor;
            public uint KernelTime;
            public uint UserTime;
            public Guid ActivityId;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ETW_BUFFER_CONTEXT {
            public byte ProcessorNumber;
            public byte Alignment;
            public ushort LoggerId;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_RECORD {
            public EVENT_HEADER EventHeader;
            public ETW_BUFFER_CONTEXT BufferContext;
            public ushort ExtendedDataCount;
            public ushort UserDataLength;
            public IntPtr ExtendedData;
            public IntPtr UserData;
            public IntPtr UserContext;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_TRACE_HEADER {
            public ushort Size;
            public ushort FieldTypeFlags;
            public uint Version;
            public uint ThreadId;
            public uint ProcessId;
            public long TimeStamp;
            public Guid Guid;
            public uint KernelTime;
            public uint UserTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct EVENT_TRACE {
            public EVENT_TRACE_HEADER Header;
            public uint InstanceId;
            public uint ParentInstanceId;
            public Guid ParentGuid;
            public IntPtr MofData;
            public uint MofLength;
            public uint ClientContext;
        }

        [StructLayout(LayoutKind.Sequential, Size = 172)]
        private struct TIME_ZONE_INFO_RAW {
            public int Bias;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct TRACE_LOGFILE_HEADER {
            public uint BufferSize;
            public uint Version;
            public uint ProviderVersion;
            public uint NumberOfProcessors;
            public long EndTime;
            public uint TimerResolution;
            public uint MaximumFileSize;
            public uint LogFileMode;
            public uint BuffersWritten;
            public Guid LogInstanceGuid;
            public IntPtr LoggerName;
            public IntPtr LogFileName;
            public TIME_ZONE_INFO_RAW TimeZone;
            public long BootTime;
            public long PerfFreq;
            public long StartTime;
            public uint ReservedFlags;
            public uint BuffersLost;
        }

        private delegate void EventRecordCallback(ref EVENT_RECORD eventRecord);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct EVENT_TRACE_LOGFILEW {
            [MarshalAs(UnmanagedType.LPWStr)] public string LogFileName;
            [MarshalAs(UnmanagedType.LPWStr)] public string LoggerName;
            public long CurrentTime;
            public uint BuffersRead;
            public uint ProcessTraceMode;
            public EVENT_TRACE CurrentEvent;
            public TRACE_LOGFILE_HEADER LogfileHeader;
            public IntPtr BufferCallback;
            public uint BufferSize;
            public uint Filled;
            public uint EventsLost;
            public EventRecordCallback EventRecordCallback;
            public uint IsKernelTrace;
            public IntPtr Context;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        private static extern uint StartTraceW(out ulong sessionHandle, string instanceName, IntPtr properties);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        private static extern uint ControlTraceW(ulong sessionHandle, string instanceName, IntPtr properties, uint controlCode);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        private static extern ulong OpenTraceW(ref EVENT_TRACE_LOGFILEW logFile);

        [DllImport("advapi32.dll")]
        private static extern uint ProcessTrace(ulong[] handleArray, uint handleCount, IntPtr startTime, IntPtr endTime);

        [DllImport("advapi32.dll")]
        private static extern uint CloseTrace(ulong traceHandle);

        private static readonly ConcurrentDictionary<int, long> _rxBytes = new ConcurrentDictionary<int, long>();
        private static readonly ConcurrentDictionary<int, long> _txBytes = new ConcurrentDictionary<int, long>();

        private static ulong _sessionHandle;
        private static ulong _traceHandle = INVALID_PROCESSTRACE_HANDLE;
        private static EventRecordCallback _pinnedCallback;
        private static volatile bool _active;
        private static volatile string _status = "INIT";

        public static bool IsActive { get { return _active; } }
        public static string Status { get { return _status; } }

        public static void Start() {
            Stop();
            StopStaleSession();

            int propSize = Marshal.SizeOf(typeof(EVENT_TRACE_PROPERTIES));
            int totalSize = propSize + 1024;
            IntPtr propPtr = Marshal.AllocHGlobal(totalSize);
            try {
                ZeroMemory(propPtr, totalSize);
                var props = new EVENT_TRACE_PROPERTIES();
                props.Wnode.BufferSize = (uint)totalSize;
                props.Wnode.Flags = WNODE_FLAG_TRACED_GUID;
                props.Wnode.ClientContext = 1; // QPC
                props.Wnode.Guid = Guid.NewGuid();
                props.LogFileMode = EVENT_TRACE_REAL_TIME_MODE | EVENT_TRACE_SYSTEM_LOGGER_MODE;
                props.EnableFlags = EVENT_TRACE_FLAG_NETWORK_TCPIP;
                props.BufferSize = 64;
                props.MinimumBuffers = 8;
                props.MaximumBuffers = 64;
                props.FlushTimer = 1;
                props.LoggerNameOffset = (uint)propSize;

                Marshal.StructureToPtr(props, propPtr, false);
                uint rc = StartTraceW(out _sessionHandle, SessionName, propPtr);
                if (rc != 0) {
                    _active = false;
                    _status = rc == 5 ? "ADMIN REQUIRED" : ("ERR:" + rc);
                    return;
                }
            } finally {
                Marshal.FreeHGlobal(propPtr);
            }

            _pinnedCallback = new EventRecordCallback(OnEventRecord);
            var logFile = new EVENT_TRACE_LOGFILEW {
                LoggerName = SessionName,
                ProcessTraceMode = PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD,
                EventRecordCallback = _pinnedCallback
            };

            _traceHandle = OpenTraceW(ref logFile);
            if (_traceHandle == INVALID_PROCESSTRACE_HANDLE) {
                StopStaleSession();
                _active = false;
                _status = "OPEN FAILED";
                return;
            }

            _active = true;
            _status = "ETW LIVE";

            var handleCopy = _traceHandle;
            Task.Factory.StartNew(() => {
                try {
                    ProcessTrace(new ulong[] { handleCopy }, 1, IntPtr.Zero, IntPtr.Zero);
                } catch {
                } finally {
                    _active = false;
                }
            }, TaskCreationOptions.LongRunning);
        }

        public static void Stop() {
            _active = false;
            if (_traceHandle != INVALID_PROCESSTRACE_HANDLE) {
                try { CloseTrace(_traceHandle); } catch { }
                _traceHandle = INVALID_PROCESSTRACE_HANDLE;
            }
            StopStaleSession();
            _sessionHandle = 0;
        }

        private static void StopStaleSession() {
            int propSize = Marshal.SizeOf(typeof(EVENT_TRACE_PROPERTIES));
            int totalSize = propSize + 1024;
            IntPtr ptr = Marshal.AllocHGlobal(totalSize);
            try {
                ZeroMemory(ptr, totalSize);
                var props = new EVENT_TRACE_PROPERTIES();
                props.Wnode.BufferSize = (uint)totalSize;
                props.LoggerNameOffset = (uint)propSize;
                Marshal.StructureToPtr(props, ptr, false);
                ControlTraceW(0, SessionName, ptr, EVENT_TRACE_CONTROL_STOP);
            } catch {
            } finally {
                Marshal.FreeHGlobal(ptr);
            }
        }

        private static void OnEventRecord(ref EVENT_RECORD rec) {
            if (rec.UserData == IntPtr.Zero || rec.UserDataLength < 8) return;
            Guid prov = rec.EventHeader.ProviderId;
            if (prov != TcpIpGuid && prov != UdpIpGuid) return;

            byte op = rec.EventHeader.EventDescriptor.Opcode;
            bool isTx = (op == 10 || op == 26); // SendIPv4 / SendIPv6
            bool isRx = (op == 11 || op == 27); // RecvIPv4 / RecvIPv6
            if (!isTx && !isRx) return;

            int pid = Marshal.ReadInt32(rec.UserData, 0);
            int size = Marshal.ReadInt32(rec.UserData, 4);
            if (pid < 0 || size <= 0) return;

            if (isTx) {
                _txBytes.AddOrUpdate(pid, size, (_, old) => old + size);
            } else {
                _rxBytes.AddOrUpdate(pid, size, (_, old) => old + size);
            }
        }

        public static void DrainRates(double elapsedSec, out Dictionary<int, double> rxBps, out Dictionary<int, double> txBps, out double totalRxKBs, out double totalTxKBs) {
            rxBps = new Dictionary<int, double>();
            txBps = new Dictionary<int, double>();
            double totRx = 0;
            double totTx = 0;
            if (elapsedSec <= 0.05) elapsedSec = 0.5;

            foreach (var k in _rxBytes.Keys) {
                long bytes;
                if (_rxBytes.TryRemove(k, out bytes) && bytes > 0) {
                    double rate = bytes / elapsedSec;
                    rxBps[k] = rate;
                    totRx += rate;
                }
            }
            foreach (var k in _txBytes.Keys) {
                long bytes;
                if (_txBytes.TryRemove(k, out bytes) && bytes > 0) {
                    double rate = bytes / elapsedSec;
                    txBps[k] = rate;
                    totTx += rate;
                }
            }
            totalRxKBs = totRx / 1024.0;
            totalTxKBs = totTx / 1024.0;
        }

        private static void ZeroMemory(IntPtr ptr, int size) {
            byte[] zeros = new byte[size];
            Marshal.Copy(zeros, 0, ptr, size);
        }
    }
}