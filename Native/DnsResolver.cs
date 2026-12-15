using System;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;

namespace TM2 {
    public static class DnsResolver {
        private static readonly ConcurrentDictionary<string, string> _cache = new ConcurrentDictionary<string, string>();
        private static readonly ConcurrentDictionary<string, byte> _pending = new ConcurrentDictionary<string, byte>();
        private static readonly ConcurrentQueue<string> _queue = new ConcurrentQueue<string>();
        private static CancellationTokenSource _cts;

        public static void Start(int workers = 3) {
            Stop();
            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            for (int i = 0; i < workers; i++) {
                Task.Run(() => WorkerLoop(token), token);
            }
        }

        public static void Stop() {
            if (_cts != null) {
                _cts.Cancel();
                _cts.Dispose();
                _cts = null;
            }
        }

        public static string ResolveCached(string ip) {
            if (string.IsNullOrEmpty(ip) || ip == "0.0.0.0" || ip == "::") return "*";
            if (ip == "127.0.0.1" || ip == "::1") return "localhost";

            string hit;
            if (_cache.TryGetValue(ip, out hit)) return hit;

            if (IsPrivateOrLinkLocal(ip)) {
                _cache[ip] = "LAN";
                return "LAN";
            }

            if (_pending.TryAdd(ip, 1)) {
                _queue.Enqueue(ip);
            }
            return "...";
        }

        private static bool IsPrivateOrLinkLocal(string ipStr) {
            IPAddress addr;
            if (!IPAddress.TryParse(ipStr, out addr)) return false;
            if (addr.AddressFamily != AddressFamily.InterNetwork) return false;
            byte[] b = addr.GetAddressBytes();
            if (b[0] == 10) return true;
            if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
            if (b[0] == 192 && b[1] == 168) return true;
            if (b[0] == 169 && b[1] == 254) return true;
            if (b[0] >= 224) return true;
            return false;
        }

        private static async Task WorkerLoop(CancellationToken token) {
            while (!token.IsCancellationRequested) {
                string ip;
                if (!_queue.TryDequeue(out ip)) {
                    try { await Task.Delay(120, token); } catch { break; }
                    continue;
                }

                string resolved = "-";
                try {
                    var lookupTask = Dns.GetHostEntryAsync(ip);
                    var completed = await Task.WhenAny(lookupTask, Task.Delay(1200, token));
                    if (completed == lookupTask && !lookupTask.IsFaulted && !lookupTask.IsCanceled) {
                        var entry = lookupTask.Result;
                        if (entry != null && !string.IsNullOrWhiteSpace(entry.HostName) && entry.HostName != ip) {
                            resolved = entry.HostName;
                        }
                    }
                } catch {
                    resolved = "-";
                } finally {
                    _cache[ip] = resolved;
                    byte ignored;
                    _pending.TryRemove(ip, out ignored);
                }
            }
        }
    }
}