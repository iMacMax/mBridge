import AVFoundation

// Plays a PC's sound on this Mac. The PC streams whatever its speakers play on port 24803:
// one line "pcm <rate> 2", then 16-bit stereo samples. A short buffer smooths out the network.
// This Mac can send "mute 1" so the PC's own speakers stay quiet while it listens, and "udp <port>" to get the
// samples as small UDP packets instead: a lost one is just skipped, where TCP would hold everything up to resend it.

final class AudioPlayer {
    static let port: UInt16 = 24803

    private(set) var host: String?
    /// Keep the PC's own speakers quiet while the sound plays here.
    var mutesPC = false { didSet { if mutesPC != oldValue { sendMute() } } }
    private var generation = 0                // bumps on every start/stop, so an old reader thread quits
    private var socket: Int32 = -1
    private var udpSocket: Int32 = -1         // the UDP reader quits once this no longer matches its own
    private var engine: AVAudioEngine?
    private var engineRate = 0
    private var watchingOutput = false

    // samples waiting to be played, left and right interleaved
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: 2)
    private var readAt = 0
    private var stored = 0
    private var rate = 48000
    private var priming = true                // after running dry, wait for a little sound before playing again
    private var fade: Float = 1               // eases back in after running dry, so it never clicks
    // How much sound to keep in hand, set by the network: running dry adds 10 ms, a smooth minute takes 2 ms off.
    // Never under 15 ms: Windows hands over sound in 10 ms pieces, so less always runs dry between them.
    private var targetMs = 15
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
                DispatchQueue.main.sync { sendMute() }
                if current(mine) { receive(fd, generation: mine) }
                lock.lock(); socket = -1; lock.unlock()
                Darwin.close(fd)
            }
            if current(mine) { Thread.sleep(forTimeInterval: 2) }
        }
    }

    /// Main thread: tells the PC whether to keep its own speakers quiet.
    private func sendMute() {
        let line = Array((mutesPC ? "mute 1\n" : "mute 0\n").utf8)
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

        lock.lock()
        rate = newRate
        ring = [Float](repeating: 0, count: newRate * 2)   // one second
        readAt = 0
        stored = 0
        priming = true
        lock.unlock()
        DispatchQueue.main.sync { if generation == mine { startEngine(rate: newRate) } }
        startUDP(tcp: fd)
        defer { lock.lock(); udpSocket = -1; lock.unlock() }

        // While nothing plays, the PC sends nothing, so a quiet minute is fine: only a broken link ends this.
        var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 8192)
        var leftover: UInt8?
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            var bytes = Array(buf[0..<n])
            if let first = leftover { bytes.insert(first, at: 0); leftover = nil }
            if bytes.count % 2 == 1 { leftover = bytes.removeLast() }
            var samples = [Float](repeating: 0, count: bytes.count / 2)
            for i in 0..<samples.count {
                samples[i] = Float(Int16(bitPattern: UInt16(bytes[i * 2]) | UInt16(bytes[i * 2 + 1]) << 8)) / 32768
            }
            push(samples)
        }
    }

    /// Opens a UDP port and tells the PC to send the samples there. An older PC keeps using TCP, which still works.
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

        lock.lock()
        udpSocket = fd
        let line = Array("udp \(UInt16(bigEndian: addr.sin_port))\n".utf8)
        _ = write(tcp, line, line.count)
        lock.unlock()
        Thread.detachNewThread { [weak self] in self?.receiveUDP(fd) }
    }

    private func receiveUDP(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 2048)
        var last: UInt32?
        while true {
            lock.lock(); let mine = udpSocket == fd; lock.unlock()
            guard mine else { break }
            let n = recv(fd, &buf, buf.count, 0)
            guard n >= 6 else { continue }
            let count = UInt32(buf[0]) | UInt32(buf[1]) << 8 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 24
            if let last, Int32(bitPattern: count &- last) <= 0 { continue }   // late or repeated: already past it
            last = count
            var samples = [Float](repeating: 0, count: (n - 4) / 2)
            for i in 0..<samples.count {
                samples[i] = Float(Int16(bitPattern: UInt16(buf[4 + i * 2]) | UInt16(buf[5 + i * 2]) << 8)) / 32768
            }
            push(samples)
        }
        Darwin.close(fd)
    }

    private func startEngine(rate: Int) {
        engine?.stop()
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

    private func push(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        let capacity = ring.count
        for s in samples {
            ring[(readAt + stored) % capacity] = s
            if stored < capacity { stored += 1 } else { readAt = (readAt + 1) % capacity }
        }
        // the two clocks drift a little: if the delay grows well past the target, skip ahead to stay close to live
        let most = rate * 2 * (targetMs * 2 + 20) / 1000, keep = rate * 2 * targetMs / 1000   // in samples (two per frame)
        if stored > most {
            let skip = (stored - keep) & ~1   // whole frames, so left and right never swap
            readAt = (readAt + skip) % capacity
            stored -= skip
        }
    }

    /// Audio thread: hands the next samples to the speakers, or silence if none have arrived.
    private func pull(into list: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard list.count >= 2, let left = list[0].mData?.assumingMemoryBound(to: Float.self),
              let right = list[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        lock.lock()
        defer { lock.unlock() }
        if priming && stored < rate * 2 * targetMs / 1000 { fillSilence(left, right, from: 0, frames); return }
        if priming { fade = 0 }
        priming = false
        let capacity = ring.count
        let step = Float(1) / Float(max(rate / 200, 1))   // 5 ms from silent to full
        var i = 0
        while i < frames && stored >= 2 {
            fade = min(fade + step, 1)
            left[i] = ring[readAt] * fade
            right[i] = ring[(readAt + 1) % capacity] * fade
            readAt = (readAt + 2) % capacity
            stored -= 2
            i += 1
        }
        if i < frames {
            priming = true
            fillSilence(left, right, from: i, frames)
            targetMs = min(targetMs + 10, 120)   // the network hiccuped: keep more in hand
            smoothFrames = 0
        } else {
            smoothFrames += frames
            if smoothFrames > rate * 60 {          // a smooth minute: try a little less delay
                targetMs = max(targetMs - 2, 15)
                smoothFrames = 0
            }
        }
    }

    private func fillSilence(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from start: Int, _ end: Int) {
        for i in start..<end { left[i] = 0; right[i] = 0 }
    }
}
