import Foundation

public enum SerialError: Error, CustomStringConvertible {
    case open(String, Int32), configure(String, Int32)
    public var description: String {
        switch self {
        case .open(let p, let e): return "cannot open \(p): \(String(cString: strerror(e)))"
        case .configure(let p, let e): return "cannot configure \(p): \(String(cString: strerror(e)))"
        }
    }
}

/// A raw 8N1 serial port (the USB-TTL adapter wired to the HID bridge's UART).
public final class SerialLink: HIDLink {
    private let lock = NSLock()
    private var handler: ((Data) -> Void)?
    private var closed = false
    /// Set from one thread and called from the link's own reader thread, hence the lock.
    public var onBytes: ((Data) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return handler }
        set { lock.lock(); handler = newValue; lock.unlock() }
    }
    /// True once the device has gone away (adapter unplugged). A closed link never recovers; open a new one.
    public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    private let fd: Int32
    private let readSource: DispatchSourceRead
    private let ioQueue = DispatchQueue(label: "matrix.serial")

    public init(path: String, baud: Int = 115_200) throws {
        fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw SerialError.open(path, errno) }
        var tio = termios()
        guard tcgetattr(fd, &tio) == 0 else { let e = errno; close(fd); throw SerialError.configure(path, e) }
        cfmakeraw(&tio)
        tio.c_cflag |= tcflag_t(CLOCAL | CREAD | CS8)
        tio.c_cflag &= ~tcflag_t(PARENB | CSTOPB | CRTSCTS)
        cfsetspeed(&tio, speed_t(baud))
        guard tcsetattr(fd, TCSANOW, &tio) == 0 else { let e = errno; close(fd); throw SerialError.configure(path, e) }
        tcflush(fd, TCIOFLUSH)
        readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        let fd = self.fd
        readSource.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 512)
            let n = read(fd, &buf, buf.count)
            if n > 0 { self?.onBytes?(Data(buf[0..<n])); return }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            // End of file or a hard error: the device is gone. Stop, or this handler would spin.
            guard let self else { return }
            self.lock.lock(); self.closed = true; self.lock.unlock()
            self.readSource.cancel()
        }
        readSource.setCancelHandler { close(fd) }
        readSource.resume()
    }

    deinit { readSource.cancel() }

    public func write(_ data: Data) {
        let fd = self.fd
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                var offset = 0, stalls = 0
                while offset < buf.count && stalls < 200 {
                    let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                    if n > 0 { offset += n; stalls = 0 }
                    else if n < 0 && errno != EAGAIN && errno != EINTR { return }
                    else { stalls += 1; usleep(500) }       // output buffer full: wait for the UART to drain
                }
            }
        }
    }
}
