using System;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// Sends what this PC's speakers play to a Mac it is connected to, so the sound comes out there.
// Uses Windows' own loopback recording (WASAPI). On port 24803: one line "pcm <rate> 2 <period frames>", then
// 16-bit stereo samples. A silent stream asks Windows to mix in its smallest pieces (often 3 ms instead of 10),
// so the sound is handed over sooner; the period tells the Mac how little it can safely keep in hand.
// The Mac can send "mute 1" to silence this PC's speakers while it listens ("mute 0" undoes it), and
// "udp <port> 24": from then on the samples go there as small 24-bit UDP packets, which never wait on a lost one
// (an older Mac sends "udp <port>" and gets 16-bit ones). "smooth 1" adds a backup copy of the piece before
// to every packet, so a single lost packet costs nothing.

class AudioServer
{
    public const int Port = 24803;
    readonly App app;
    volatile TcpClient current;

    public AudioServer(App app)
    {
        this.app = app;
        Thread t = new Thread(Listen);
        t.IsBackground = true;
        t.Start();
    }

    void Listen()
    {
        TcpListener listener = new TcpListener(IPAddress.Any, Port);
        try { listener.Start(); }
        catch (Exception e) { App.Log("audio port: " + e.Message); return; }
        while (true)
        {
            TcpClient c;
            try { c = listener.AcceptTcpClient(); } catch { continue; }
            // only the computer this PC is connected to (either way round) may listen
            string ip = ((IPEndPoint)c.Client.RemoteEndPoint).Address.ToString();
            if (!app.IsConnectedTo(ip)) { try { c.Close(); } catch { } continue; }
            TcpClient old = current;
            current = c;
            if (old != null) { try { old.Close(); } catch { } }
            Thread t = new Thread(delegate() { Stream(c); });   // a new thread is MTA, which the sound system needs
            t.IsBackground = true;
            t.Start();
        }
    }

    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);
    [DllImport("avrt.dll", CharSet = CharSet.Unicode)] static extern IntPtr AvSetMmThreadCharacteristics(string task, ref uint index);
    [DllImport("avrt.dll")] static extern bool AvRevertMmThreadCharacteristics(IntPtr handle);

    void Stream(TcpClient c)
    {
        IAudioClient client = null;
        IAudioClient3 quick = null;
        SoundOut sound = null;
        timeBeginPeriod(1);   // waits of 1-2 ms really are 1-2 ms, not Windows' usual 15
        uint taskIndex = 0;
        IntPtr proAudio = IntPtr.Zero;
        try { proAudio = AvSetMmThreadCharacteristics("Pro Audio", ref taskIndex); } catch { }   // first in line for the processor, like music apps
        IAudioEndpointVolume volume = null;
        bool wasMuted = false, muting = false;
        object muteLock = new object();
        try
        {
            c.NoDelay = true;
            c.SendTimeout = 2000;
            NetworkStream net = c.GetStream();
            sound = new SoundOut(net);
            SoundOut so = sound;
            IPAddress mac = ((IPEndPoint)c.Client.RemoteEndPoint).Address;

            IMMDeviceEnumerator devices = (IMMDeviceEnumerator)new MMDeviceEnumerator();
            IMMDevice device;
            devices.GetDefaultAudioEndpoint(0, 0, out device);   // speakers (eRender), default (eConsole)
            Guid clientId = typeof(IAudioClient).GUID;
            object o;
            device.Activate(ref clientId, 23, IntPtr.Zero, out o);   // CLSCTX_ALL
            client = (IAudioClient)o;

            Guid volumeId = typeof(IAudioEndpointVolume).GUID;
            object vo;
            device.Activate(ref volumeId, 23, IntPtr.Zero, out vo);
            volume = (IAudioEndpointVolume)vo;
            IAudioEndpointVolume v = volume;
            Thread commands = new Thread(delegate()
            {
                try
                {
                    System.IO.StreamReader reader = new System.IO.StreamReader(net, Encoding.ASCII);
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        string[] f = line.Split(' ');
                        int port;
                        if (f[0] == "udp" && f.Length >= 2 && int.TryParse(f[1], out port)) { so.UseUdp(new IPEndPoint(mac, port), f.Length >= 3 && f[2] == "24"); continue; }
                        if (line == "smooth 1" || line == "smooth 0") { so.Backup = line == "smooth 1"; continue; }
                        if (line != "mute 1" && line != "mute 0") continue;
                        bool want = line == "mute 1";
                        lock (muteLock)
                        {
                            if (want == muting) continue;
                            Guid none = Guid.Empty;
                            if (want) { v.GetMute(out wasMuted); v.SetMute(true, ref none); }
                            else v.SetMute(wasMuted, ref none);
                            muting = want;
                        }
                    }
                }
                catch { }
            });
            commands.IsBackground = true;
            commands.Start();

            // A silent stream with the smallest period this device allows: while it runs, Windows mixes (and so
            // hands loopback sound over) in pieces that small. Drivers that can't do it keep their usual 10 ms.
            int periodFrames = 0;
            try
            {
                Guid quickId = typeof(IAudioClient3).GUID;
                object qo;
                device.Activate(ref quickId, 23, IntPtr.Zero, out qo);
                quick = (IAudioClient3)qo;
                IntPtr quickFormat;
                quick.GetMixFormat(out quickFormat);
                uint normal, fundamental, smallest, largest;
                quick.GetSharedModeEnginePeriod(quickFormat, out normal, out fundamental, out smallest, out largest);
                quick.InitializeSharedAudioStream(0, smallest, quickFormat, IntPtr.Zero);
                quick.Start();
                IntPtr currentFormat;
                uint period;
                quick.GetCurrentSharedModeEnginePeriod(out currentFormat, out period);
                Marshal.FreeCoTaskMem(currentFormat);
                Marshal.FreeCoTaskMem(quickFormat);
                periodFrames = (int)period;
                App.Log("audio: engine period " + period + " frames (smallest " + smallest + ", normal " + normal + ")");
            }
            catch (Exception e) { App.Log("audio: no small period: " + e.Message); quick = null; }

            IntPtr format;
            client.GetMixFormat(out format);
            int tag = Marshal.ReadInt16(format, 0) & 0xFFFF;
            int channels = Marshal.ReadInt16(format, 2);
            int rate = Marshal.ReadInt32(format, 4);
            int bits = Marshal.ReadInt16(format, 14);
            bool isFloat = tag == 3 || (tag == 0xFFFE && Marshal.ReadInt16(format, 24) == 3);   // IEEE float, plain or extensible
            // Woken by Windows the moment sound is ready (Windows 10 and later); older ones are checked every millisecond.
            AutoResetEvent ready = new AutoResetEvent(false);
            bool evented = true;
            try { client.Initialize(0, 0x00020000 | 0x00040000, 300000, 0, format, IntPtr.Zero); }   // shared, loopback + event, 30 ms buffer
            catch
            {
                evented = false;
                device.Activate(ref clientId, 23, IntPtr.Zero, out o);   // a fresh one: a failed start can't be retried
                client = (IAudioClient)o;
                client.Initialize(0, 0x00020000, 300000, 0, format, IntPtr.Zero);
            }
            if (evented) client.SetEventHandle(ready.SafeWaitHandle.DangerousGetHandle());
            Marshal.FreeCoTaskMem(format);

            Guid captureId = typeof(IAudioCaptureClient).GUID;
            object co;
            client.GetService(ref captureId, out co);
            IAudioCaptureClient capture = (IAudioCaptureClient)co;

            if (periodFrames <= 0) periodFrames = rate / 100;   // the usual 10 ms
            byte[] header = Encoding.ASCII.GetBytes("pcm " + rate + " 2 " + periodFrames + "\n");
            net.Write(header, 0, header.Length);
            client.Start();
            App.Log("audio: sending " + rate + " Hz, " + channels + " channels, " + bits + " bit" + (isFloat ? " float" : ""));

            int sampleBytes = bits / 8, frameBytes = channels * sampleBytes;
            byte[] raw = new byte[0], output = new byte[0], zeros = new byte[0];
            // When nothing plays (a paused video), Windows sends nothing at all. Silence is sent instead,
            // so the Mac never runs dry and clicks when the sound stops and starts again.
            Stopwatch quiet = Stopwatch.StartNew();   // time since the last real sound was sent
            long filled = 0;                           // silence sent since then, in frames
            while (current == c)
            {
                if (evented) ready.WaitOne(3); else Thread.Sleep(1);   // the timeout keeps silence flowing while nothing plays
                uint packet;
                capture.GetNextPacketSize(out packet);
                while (packet > 0)
                {
                    IntPtr data;
                    uint frames, flags;
                    ulong position, clock;
                    capture.GetBuffer(out data, out frames, out flags, out position, out clock);
                    int n = (int)frames;
                    if (output.Length < n * 6) output = new byte[n * 6];
                    if ((flags & 2) != 0 || channels < 1) Array.Clear(output, 0, n * 6);   // AUDCLNT_BUFFERFLAGS_SILENT
                    else
                    {
                        if (raw.Length < n * frameBytes) raw = new byte[n * frameBytes];
                        Marshal.Copy(data, raw, 0, n * frameBytes);
                        for (int i = 0; i < n; i++)
                        {
                            for (int ch = 0; ch < 2; ch++)
                            {
                                int at = i * frameBytes + Math.Min(ch, channels - 1) * sampleBytes;   // mono plays on both sides
                                int s;   // 24-bit
                                if (isFloat && sampleBytes == 4) s = (int)(Math.Max(-1f, Math.Min(1f, BitConverter.ToSingle(raw, at))) * 8388607);
                                else if (sampleBytes == 2) s = BitConverter.ToInt16(raw, at) << 8;
                                else if (sampleBytes == 3) s = raw[at] | (raw[at + 1] << 8) | ((sbyte)raw[at + 2] << 16);
                                else if (sampleBytes == 4) s = BitConverter.ToInt32(raw, at) >> 8;
                                else s = 0;
                                int pos = i * 6 + ch * 3;
                                output[pos] = (byte)s;
                                output[pos + 1] = (byte)(s >> 8);
                                output[pos + 2] = (byte)(s >> 16);
                            }
                        }
                    }
                    capture.ReleaseBuffer(frames);
                    sound.Write(output, n);
                    quiet.Reset(); quiet.Start();
                    filled = 0;
                    capture.GetNextPacketSize(out packet);
                }
                long owed = quiet.ElapsedTicks * rate / Stopwatch.Frequency - rate / 100 - filled;   // keeps 10 ms behind
                if (owed > 0)
                {
                    int count = (int)Math.Min(owed, rate);
                    if (zeros.Length < count * 6) zeros = new byte[count * 6];
                    sound.Write(zeros, count);
                    filled += count;
                }
            }
        }
        catch (Exception e) { App.Log("audio: " + e.Message); }
        finally
        {
            if (client != null) { try { client.Stop(); } catch { } }
            if (quick != null) { try { quick.Stop(); } catch { } }
            if (sound != null) sound.Close();
            timeEndPeriod(1);
            if (proAudio != IntPtr.Zero) { try { AvRevertMmThreadCharacteristics(proAudio); } catch { } }
            lock (muteLock)   // the PC's own speakers come back as they were
            {
                if (muting && volume != null) { try { Guid none = Guid.Empty; volume.SetMute(wasMuted, ref none); } catch { } }
                muting = false;
            }
            try { c.Close(); } catch { }
            if (current == c) current = null;
        }
    }
}

/// Sends sound over UDP once the Mac says where, otherwise down the TCP link (16-bit there).
/// A 24-bit packet: a 4-byte count (so the Mac can drop late ones), the 2-byte length of its piece, the piece
/// (2.5 ms), then with Backup on the piece before it again. Both still fit in one Wi-Fi frame.
class SoundOut
{
    const int ChunkFrames = 120;   // 2.5 ms at 48 kHz
    readonly NetworkStream net;
    readonly UdpClient udp = new UdpClient();
    readonly byte[] packet = new byte[6 + 2 * ChunkFrames * 6];
    readonly byte[] previous = new byte[ChunkFrames * 6];
    int previousLength;
    byte[] narrow = new byte[0];
    volatile IPEndPoint target;
    volatile bool full;            // 24-bit packets (newer Macs) instead of plain 16-bit ones
    public volatile bool Backup;   // carry the piece before too, so a single lost packet costs nothing
    uint count;

    public SoundOut(NetworkStream net) { this.net = net; }

    public void UseUdp(IPEndPoint to, bool full24) { full = full24; target = to; }

    /// `data` is 24-bit stereo: 6 bytes a frame.
    public void Write(byte[] data, int frames)
    {
        IPEndPoint to = target;
        if (to != null && full) { WriteFull(data, frames, to); return; }

        // 16-bit, for the TCP link and older Macs: the top two bytes of each sample
        int length = frames * 4;
        if (narrow.Length < length) narrow = new byte[length];
        for (int i = 0; i < frames * 2; i++) { narrow[i * 2] = data[i * 3 + 1]; narrow[i * 2 + 1] = data[i * 3 + 2]; }
        if (to == null) { net.Write(narrow, 0, length); return; }
        for (int at = 0; at < length; at += 960)
        {
            int n = Math.Min(960, length - at);
            PutCount();
            Buffer.BlockCopy(narrow, at, packet, 4, n);
            udp.Send(packet, 4 + n, to);
        }
    }

    void WriteFull(byte[] data, int frames, IPEndPoint to)
    {
        for (int at = 0; at < frames; at += ChunkFrames)
        {
            int n = Math.Min(ChunkFrames, frames - at) * 6;
            PutCount();
            packet[4] = (byte)n;
            packet[5] = (byte)(n >> 8);
            Buffer.BlockCopy(data, at * 6, packet, 6, n);
            int size = 6 + n;
            if (Backup && previousLength > 0) { Buffer.BlockCopy(previous, 0, packet, size, previousLength); size += previousLength; }
            Buffer.BlockCopy(data, at * 6, previous, 0, n);
            previousLength = n;
            udp.Send(packet, size, to);
        }
    }

    void PutCount()
    {
        count++;
        packet[0] = (byte)count;
        packet[1] = (byte)(count >> 8);
        packet[2] = (byte)(count >> 16);
        packet[3] = (byte)(count >> 24);
    }

    public void Close() { try { udp.Close(); } catch { } }
}

// The few pieces of the Windows sound system that loopback recording needs. Methods are listed in their
// real order (COM finds them by position); failures arrive as exceptions.

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
class MMDeviceEnumerator { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator
{
    void EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    void GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice
{
    void Activate(ref Guid iid, int context, IntPtr parameters, [MarshalAs(UnmanagedType.IUnknown)] out object result);
}

[ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioClient
{
    void Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr session);
    void GetBufferSize(out uint frames);
    void GetStreamLatency(out long latency);
    void GetCurrentPadding(out uint frames);
    void IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
    void GetMixFormat(out IntPtr format);
    void GetDevicePeriod(out long normal, out long minimum);
    void Start();
    void Stop();
    void Reset();
    void SetEventHandle(IntPtr handle);
    void GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
}

// IAudioClient3 repeats IAudioClient's and IAudioClient2's methods first: COM finds them by position.
[ComImport, Guid("7ED4EE07-8E67-4CD4-8C1A-2B7A5987AD42"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioClient3
{
    void Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr session);
    void GetBufferSize(out uint frames);
    void GetStreamLatency(out long latency);
    void GetCurrentPadding(out uint frames);
    void IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
    void GetMixFormat(out IntPtr format);
    void GetDevicePeriod(out long normal, out long minimum);
    void Start();
    void Stop();
    void Reset();
    void SetEventHandle(IntPtr handle);
    void GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    void IsOffloadCapable(int category, [MarshalAs(UnmanagedType.Bool)] out bool capable);
    void SetClientProperties(IntPtr properties);
    void GetBufferSizeLimits(IntPtr format, [MarshalAs(UnmanagedType.Bool)] bool eventDriven, out long minimum, out long maximum);
    void GetSharedModeEnginePeriod(IntPtr format, out uint normal, out uint fundamental, out uint smallest, out uint largest);
    void GetCurrentSharedModeEnginePeriod(out IntPtr format, out uint period);
    void InitializeSharedAudioStream(int streamFlags, uint periodInFrames, IntPtr format, IntPtr session);
}

[ComImport, Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioCaptureClient
{
    void GetBuffer(out IntPtr data, out uint frames, out uint flags, out ulong position, out ulong clock);
    void ReleaseBuffer(uint frames);
    void GetNextPacketSize(out uint frames);
}

[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioEndpointVolume
{
    void RegisterControlChangeNotify(IntPtr notify);
    void UnregisterControlChangeNotify(IntPtr notify);
    void GetChannelCount(out uint count);
    void SetMasterVolumeLevel(float level, ref Guid context);
    void SetMasterVolumeLevelScalar(float level, ref Guid context);
    void GetMasterVolumeLevel(out float level);
    void GetMasterVolumeLevelScalar(out float level);
    void SetChannelVolumeLevel(uint channel, float level, ref Guid context);
    void SetChannelVolumeLevelScalar(uint channel, float level, ref Guid context);
    void GetChannelVolumeLevel(uint channel, out float level);
    void GetChannelVolumeLevelScalar(uint channel, out float level);
    void SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid context);
    void GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
}
