using System;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// Sends what this PC's speakers play to a Mac it is connected to, so the sound comes out there.
// Uses Windows' own loopback recording (WASAPI). On port 24803: one line "pcm <rate> 2", then 16-bit stereo samples.
// The Mac can send "mute 1" to silence this PC's speakers while it listens ("mute 0" undoes it), and
// "udp <port>": from then on the samples go there as small UDP packets, which never wait on a lost one.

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

    void Stream(TcpClient c)
    {
        IAudioClient client = null;
        SoundOut sound = null;
        timeBeginPeriod(1);   // waits of 1-2 ms really are 1-2 ms, not Windows' usual 15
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
                        int port;
                        if (line.StartsWith("udp ") && int.TryParse(line.Substring(4), out port)) { so.UseUdp(new IPEndPoint(mac, port)); continue; }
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

            byte[] header = Encoding.ASCII.GetBytes("pcm " + rate + " 2\n");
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
                    if (output.Length < n * 4) output = new byte[n * 4];
                    if ((flags & 2) != 0 || channels < 1) Array.Clear(output, 0, n * 4);   // AUDCLNT_BUFFERFLAGS_SILENT
                    else
                    {
                        if (raw.Length < n * frameBytes) raw = new byte[n * frameBytes];
                        Marshal.Copy(data, raw, 0, n * frameBytes);
                        for (int i = 0; i < n; i++)
                        {
                            for (int ch = 0; ch < 2; ch++)
                            {
                                int at = i * frameBytes + Math.Min(ch, channels - 1) * sampleBytes;   // mono plays on both sides
                                int s;
                                if (isFloat && sampleBytes == 4) s = (int)(Math.Max(-1f, Math.Min(1f, BitConverter.ToSingle(raw, at))) * 32767);
                                else if (sampleBytes == 2) s = BitConverter.ToInt16(raw, at);
                                else if (sampleBytes == 3) s = (short)(raw[at + 1] | (raw[at + 2] << 8));
                                else if (sampleBytes == 4) s = BitConverter.ToInt32(raw, at) >> 16;
                                else s = 0;
                                output[i * 4 + ch * 2] = (byte)s;
                                output[i * 4 + ch * 2 + 1] = (byte)(s >> 8);
                            }
                        }
                    }
                    capture.ReleaseBuffer(frames);
                    sound.Write(output, n * 4);
                    quiet.Reset(); quiet.Start();
                    filled = 0;
                    capture.GetNextPacketSize(out packet);
                }
                long owed = quiet.ElapsedTicks * rate / Stopwatch.Frequency - rate / 100 - filled;   // keeps 10 ms behind
                if (owed > 0)
                {
                    int bytes = (int)Math.Min(owed, rate) * 4;
                    if (zeros.Length < bytes) zeros = new byte[bytes];
                    sound.Write(zeros, bytes);
                    filled += bytes / 4;
                }
            }
        }
        catch (Exception e) { App.Log("audio: " + e.Message); }
        finally
        {
            if (client != null) { try { client.Stop(); } catch { } }
            if (sound != null) sound.Close();
            timeEndPeriod(1);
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

/// Sends sound over UDP once the Mac says where, otherwise down the TCP link.
/// Each packet: a 4-byte count (so the Mac can drop late ones), then up to 5 ms of samples.
class SoundOut
{
    const int Chunk = 960;   // 240 stereo frames, 5 ms at 48 kHz
    readonly NetworkStream net;
    readonly UdpClient udp = new UdpClient();
    readonly byte[] packet = new byte[4 + Chunk];
    volatile IPEndPoint target;
    uint count;

    public SoundOut(NetworkStream net) { this.net = net; }

    public void UseUdp(IPEndPoint to) { target = to; }

    public void Write(byte[] data, int length)
    {
        IPEndPoint to = target;
        if (to == null) { net.Write(data, 0, length); return; }
        for (int at = 0; at < length; at += Chunk)
        {
            int n = Math.Min(Chunk, length - at);
            count++;
            packet[0] = (byte)count;
            packet[1] = (byte)(count >> 8);
            packet[2] = (byte)(count >> 16);
            packet[3] = (byte)(count >> 24);
            Buffer.BlockCopy(data, at, packet, 4, n);
            udp.Send(packet, 4 + n, to);
        }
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
