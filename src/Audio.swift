import AVFoundation
import Synchronization

// Plays a PC's sound on this Mac. The PC streams whatever its speakers play on port 24803:
// one line "pcm <rate> 2", then 16-bit stereo samples. A short buffer smooths out the network.
// This Mac then sends "udp <port> 24" to get the sound as small 24-bit UDP packets instead (a lost one is
// just skipped, where TCP would hold everything up to resend it), "mute 1" to keep the PC's own speakers quiet,
// and "smooth 1" for Send Sound Twice: every packet also carries the piece before it, so a single lost packet
// costs nothing. Smooth Clock Drift (this Mac only) plays a hair faster or slower to follow the PC's clock.

/// Samples waiting to be played. One thread puts them in, the audio thread takes them out, with no lock
/// between them, so the speakers never wait on the network.
final class SoundRing {
    static let capacity = 1 << 18   // frames: over five seconds at 48 kHz
    let samples = UnsafeMutablePointer<Float>.allocate(capacity: SoundRing.capacity * 2)   // left and right
    let written = Atomic<Int>(0)    // frames put in so far
    let taken = Atomic<Int>(0)      // frames taken out so far

    init() { samples.initialize(repeating: 0, count: SoundRing.capacity * 2) }

    /// Network thread. `stereo` is left, right, left, right…
    func put(_ stereo: UnsafeBufferPointer<Float>) {
        let frames = stereo.count / 2
        let w = written.load(ordering: .relaxed)
        guard w - taken.load(ordering: .acquiring) + frames <= SoundRing.capacity else { return }   // full: drop
        for i in 0..<frames {
            let at = ((w + i) & (SoundRing.capacity - 1)) * 2
            samples[at] = stereo[i * 2]
            samples[at + 1] = stereo[i * 2 + 1]
        }
        written.store(w + frames, ordering: .releasing)
    }
}

final class AudioPlayer {
    static let port: UInt16 = 24803

    private(set) var host: String?
    /// Keep the PC's own speakers quiet while the sound plays here.
    var mutesPC = false { didSet { if mutesPC != oldValue { sendSettings() } } }
    /// Every packet also carries the one before, so a single lost packet costs nothing.
    var sendTwice = true { didSet { if sendTwice != oldValue { sendSettings() } } }
    /// Follow the PC's clock by playing a hair faster or slower, instead of skipping ahead.
    var smoothDrift: Bool {
        get { smooth.load(ordering: .relaxed) }
        set { smooth.store(newValue, ordering: .relaxed) }
    }
    private let smooth = Atomic<Bool>(true)

    private var generation = 0                // bumps on every start/stop, so an old reader thread quits
    private var socket: Int32 = -1
    private var udpSocket: Int32 = -1         // the UDP reader quits once this no longer matches its own
    private let udpArrived = Atomic<Bool>(false)   // once UDP sound comes in, the TCP link carries none
    private let lock = NSLock()               // for the two sockets only, never on the audio thread
    private var engine: AVAudioEngine?
    private var engineRate = 0
    private var watchingOutput = false

    private let ring = SoundRing()
    private var rate = 48000

    // the audio thread's own state
    private var readFrame = 0                 // where it is in the ring
    private var fraction = 0.0                // and how far between that frame and the next
    private var priming = true                // after running dry, wait for a little sound before playing again
    private var fade: Float = 1               // eases back in after running dry, so it never clicks
    private var level = 0.0                   // how much sound is in hand, averaged, in frames
    // How much sound to keep in hand, set by the network: running dry adds 5 ms, a smooth minute takes 2 ms off.
    // Never under one and a half of the PC's mixing pieces (3 or 10 ms), or it runs dry between them.
    private var targetMs = 15
    private var floorMs = 15                  // the PC's mixing period and a half: less always runs dry
    private var smoothFrames = 0

    /// Plays the sound of the PC at `host`, or stops with nil. Main thread.
    func play(host newHost: String?) {
        guard newHost != host else { return }
        stop()
        guard let newHost else { return }
        host = newHost
        let mine = generation
        Thread.detachNewThread { [weak self] in self?.run(host: newHost, generation: mine) }
    }

    private func stop() {
        generation += 1
        host = nil
        lock.lock()
        if socket >= 0 { shutdown(socket, SHUT_RDWR) }
        lock.unlock()
        engine?.stop()
        engine = nil
    }

    private func current(_ mine: Int) -> Bool { DispatchQueue.main.sync { generation == mine } }

    /// Background thread: connect, read, and reconnect (the PC's sound device can change) until stopped.
    private func run(host: String, generation mine: Int) {
        while current(mine) {
            if let fd = openSocket(host: host, port: AudioPlayer.port) {
                lock.lock(); socket = fd; lock.unlock()
                sendSettings()
                if current(mine) { receive(fd, generation: mine) }
                lock.lock(); socket = -1; lock.unlock()
                Darwin.close(fd)
            }
            if current(mine) { Thread.sleep(forTimeInterval: 2) }
        }
    }

    /// Tells the PC whether to keep its own speakers quiet and whether to send backup copies.
    private func sendSettings() {
        let line = Array("mute \(mutesPC ? 1 : 0)\nsmooth \(sendTwice ? 1 : 0)\n".utf8)
        lock.lock()
        if socket >= 0 { _ = write(socket, line, line.count) }
        lock.unlock()
    }

    private func receive(_ fd: Int32, generation mine: Int) {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // header: "pcm 48000 2"
        var line = [UInt8]()
        var byte: UInt8 = 0
        while line.count < 64 {
            guard read(fd, &byte, 1) == 1 else { return }
            if byte == 10 { break }
            line.append(byte)
        }
        let f = String(decoding: line, as: UTF8.self).split(separator: " ")
        guard f.count >= 2, f[0] == "pcm", let newRate = Int(f[1]), newRate > 0 else { return }

        // the PC mixes in pieces of this many frames (10 ms from older PCs, which don't say)
        let period = f.count >= 4 ? Int(f[3]) ?? newRate / 100 : newRate / 100
        let floor = max(4, period * 1000 * 3 / 2 / newRate + 1)
        DispatchQueue.main.sync {
            guard generation == mine else { return }
            floorMs = floor
            targetMs = floor
            startEngine(rate: newRate)
        }
        udpArrived.store(false, ordering: .relaxed)
        startUDP(tcp: fd)
        defer { lock.lock(); udpSocket = -1; lock.unlock() }

        // 16-bit sound down the TCP link, until UDP takes over (or for good, from an older PC).
        // While nothing plays it may stay quiet a long time: only a broken link ends this.
        var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 8192)
        var pending = [UInt8]()
        var stereo = [Float]()
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            if udpArrived.load(ordering: .relaxed) { continue }
            pending.append(contentsOf: buf[0..<n])
            let usable = pending.count / 4 * 4   // whole frames only
            stereo.removeAll(keepingCapacity: true)
            for i in stride(from: 0, to: usable, by: 2) {
                stereo.append(Float(Int16(bitPattern: UInt16(pending[i]) | UInt16(pending[i + 1]) << 8)) / 32768)
            }
            pending.removeFirst(usable)
            stereo.withUnsafeBufferPointer { ring.put($0) }
        }
    }

    /// Opens a UDP port and tells the PC to send 24-bit sound there. An older PC keeps using TCP, which still works.
    private func startUDP(tcp: Int32) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard ok else { Darwin.close(fd); return }
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)   // wakes up now and then to see if it should stop
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var big: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))

        lock.lock()
        udpSocket = fd
        let line = Array("udp \(UInt16(bigEndian: addr.sin_port)) 24\n".utf8)
        _ = write(tcp, line, line.count)
        lock.unlock()
        let thread = Thread { [weak self] in self?.receiveUDP(fd) }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// A packet: 4-byte count, 2-byte length of its piece, the piece (24-bit stereo), then maybe the piece before.
    private func receiveUDP(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 2048)
        var stereo = [Float]()
        var last: UInt32?
        while true {
            lock.lock(); let mine = udpSocket == fd; lock.unlock()
            guard mine else { break }
            let n = recv(fd, &buf, buf.count, 0)
            guard n >= 6 else { continue }
            let count = UInt32(buf[0]) | UInt32(buf[1]) << 8 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 24
            let main = Int(buf[4]) | Int(buf[5]) << 8
            guard 6 + main <= n else { continue }
            let gap = last.map { Int(Int32(bitPattern: count &- $0)) } ?? 1
            if gap <= 0 { continue }   // late or repeated: already past it
            last = count
            udpArrived.store(true, ordering: .relaxed)

            stereo.removeAll(keepingCapacity: true)
            if gap >= 2 && n > 6 + main { decode24(buf, from: 6 + main, to: n, into: &stereo) }   // the lost one, from its backup
            decode24(buf, from: 6, to: 6 + main, into: &stereo)
            stereo.withUnsafeBufferPointer { ring.put($0) }
        }
        Darwin.close(fd)
    }

    private func decode24(_ buf: [UInt8], from start: Int, to end: Int, into stereo: inout [Float]) {
        let usable = (end - start) / 6 * 6
        for i in stride(from: start, to: start + usable, by: 3) {
            let v = Int32(bitPattern: UInt32(buf[i]) << 8 | UInt32(buf[i + 1]) << 16 | UInt32(buf[i + 2]) << 24) >> 8
            stereo.append(Float(v) / 8_388_608)
        }
    }

    private func startEngine(rate: Int) {
        engine?.stop()
        engine = nil
        // nothing plays now, so the audio thread's state can be reset safely
        self.rate = rate
        readFrame = ring.written.load(ordering: .acquiring)
        ring.taken.store(readFrame, ordering: .releasing)
        fraction = 0
        priming = true

        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frames, list -> OSStatus in
            self?.pull(into: UnsafeMutableAudioBufferListPointer(list), frames: Int(frames))
            return noErr
        }
        engineRate = rate
        watchOutputDevice()
        let newEngine = AVAudioEngine()
        // play on whatever this Mac's sound output is set to (AirPods, a monitor, …), not always the built-in speakers
        if let unit = newEngine.outputNode.audioUnit, var device = defaultOutputDevice() {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        // ask the speakers for small chunks (128 frames, about 3 ms) instead of the usual ~11 ms
        if let unit = newEngine.outputNode.audioUnit {
            var frames: UInt32 = 128
            AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
        }
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        do { try newEngine.start(); engine = newEngine } catch { NSLog("mBridge audio: \(error)") }
    }

    private func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    /// Main thread: when the sound output changes in Control Center or Settings, move over to it.
    private func watchOutputDevice() {
        guard !watchingOutput else { return }
        watchingOutput = true
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main) { [weak self] _, _ in
            guard let self, self.engine != nil else { return }
            self.startEngine(rate: self.engineRate)
        }
    }

    /// Audio thread: hands the next samples to the speakers, or silence if none have arrived.
    private func pull(into list: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard list.count >= 2, let left = list[0].mData?.assumingMemoryBound(to: Float.self),
              let right = list[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        let written = ring.written.load(ordering: .acquiring)
        let target = rate * targetMs / 1000
        var inHand = written - readFrame

        if priming {
            if inHand < target { fillSilence(left, right, from: 0, frames); return }
            priming = false
            fade = 0
            level = Double(inHand)
        }

        // Clocks drift and Wi-Fi bunches packets up. Smooth: play a hair faster or slower (at most half a percent,
        // too little to hear) to stay at the target. Otherwise, or if far behind, jump ahead.
        let smooth = smoothDrift
        let most = smooth ? target * 4 + rate * 40 / 1000 : target * 2 + rate * 20 / 1000
        if inHand > most {
            readFrame = written - target
            fraction = 0
            inHand = target
        }
        var speed = 1.0
        if smooth {
            level += (Double(inHand) - level) * 0.01   // averaged over about a quarter second
            speed = 1 + min(max((level - Double(target)) / Double(max(target, 1)) * 0.003, -0.005), 0.005)
        }

        let mask = SoundRing.capacity - 1
        let samples = ring.samples
        let step = Float(1) / Float(max(rate / 200, 1))   // 5 ms from silent to full
        var i = 0
        while i < frames && readFrame + 1 < written {
            let a = (readFrame & mask) * 2, b = ((readFrame + 1) & mask) * 2
            let t = Float(fraction)
            fade = min(fade + step, 1)
            left[i] = (samples[a] + (samples[b] - samples[a]) * t) * fade
            right[i] = (samples[a + 1] + (samples[b + 1] - samples[a + 1]) * t) * fade
            fraction += speed
            let whole = Int(fraction)
            readFrame += whole
            fraction -= Double(whole)
            i += 1
        }
        ring.taken.store(readFrame, ordering: .releasing)

        if i < frames {
            priming = true
            fillSilence(left, right, from: i, frames)
            targetMs = min(targetMs + 5, 120)    // the network hiccuped: keep more in hand
            smoothFrames = 0
        } else {
            smoothFrames += frames
            if smoothFrames > rate * 60 {          // a smooth minute: try a little less delay
                targetMs = max(targetMs - 2, floorMs)
                smoothFrames = 0
            }
        }
    }

    private func fillSilence(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from start: Int, _ end: Int) {
        for i in start..<end { left[i] = 0; right[i] = 0 }
    }
}
