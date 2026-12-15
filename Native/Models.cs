using System;
using System.Collections.Generic;

namespace TM2 {
    public class ProcessEntry {
        public int Pid;
        public string Name;
        public double CpuPct;
        public double MemoryMB;
        public double DiskReadBps;
        public double DiskWriteBps;
        public double NetRxBps;
        public double NetTxBps;
        public int Threads;
        public bool IsSuspended;
    }

    public class TcpEntry {
        public int Pid;
        public string ProcessName;
        public string LocalAddr;
        public int LocalPort;
        public string RemoteAddr;
        public int RemotePort;
        public string RemoteHost;
        public string State;
        public double NetRxBps;
        public double NetTxBps;
    }

    public class TelemetrySnapshot {
        public long TickId;
        public DateTime Timestamp;
        public double[] CoreUsage;
        public double TotalCpu;
        public double RamUsedGB;
        public double RamTotalGB;
        public uint RamLoadPct;
        public double DiskReadMBs;
        public double DiskWriteMBs;
        public string DiskSource;
        public double NetRxKBs;
        public double NetTxKBs;
        public bool EtwActive;
        public string EtwStatus;
        public List<ProcessEntry> Processes;
        public List<TcpEntry> Connections;
    }
}