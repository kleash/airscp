import CPTY
import Darwin
import Foundation

/// A program on a pseudo-terminal, shown by a `TerminalScreen`: AirSCP's own terminal runs ssh there, riding the host's
/// master connection (no second login); on iPhone and iPad, which have no ssh, the program runs on the server's terminal
/// over the connection's transport instead (`init(transport:command:screen:)`). What the program writes goes to the
/// screen on the main queue; keys and pastes go back with `send`. The screen's answers (cursor position…) go back by
/// themselves.
public final class TerminalSession {
    public let screen: TerminalScreen
    /// Called on the main queue after the screen changed.
    public var onChange: () -> Void = {}
    /// Called on the main queue once the program has ended, with its exit status.
    public var onExit: (Int32) -> Void = { _ in }
    public private(set) var running = false
    /// The program's process on this Mac; 0 over a transport.
    public let pid: pid_t

    private let master: Int32
    private let reader: DispatchSourceRead?
    private let errorReader: DispatchSourceRead?
    private let exitWatch: DispatchSourceProcess?
    private let queue = DispatchQueue(label: "AirSCP terminal")
    /// What was typed before the switch to raw mode, nil once it is made (on `queue`): the terminal would echo it, and that
    /// echo would count as the first output.
    private var held: Data?
    /// Until then at most: a program that prints nothing before it reads must get its input too.
    private var holdUntil = DispatchTime.now()
    /// The server's terminal, over a transport; nil for a program on this Mac.
    private var shell: RemoteShell?

    /// Starts `argv` on a terminal of the screen's size. Throws when it can't start.
    public convenience init(_ argv: [String], environment: [String: String], screen: TerminalScreen) throws {
        #if APPSTORE
        try self.init(argv, environment: environment, screen: screen, setRawModeOnFirstOutput: true)
        #else
        try self.init(argv, environment: environment, screen: screen, setRawModeOnFirstOutput: false)
        #endif
    }

    /// Starts `argv` on a terminal of the screen's size. `setRawModeOnFirstOutput`: the App Store sandbox refuses
    /// ssh's own switch of its terminal to raw mode (an ioctl on the terminal's side), so the master sets ssh's raw
    /// mode instead — only after the first stdout byte arrives on the pty, once ssh has read the default cooked termios
    /// (including OPOST/ONLCR) to forward to the server in its pty-req. ssh's own banners and warnings go to stderr,
    /// which is read from a separate pipe so they still display without triggering raw mode early.
    init(_ argv: [String], environment: [String: String], screen: TerminalScreen, setRawModeOnFirstOutput: Bool) throws {
        self.screen = screen
        var environment = environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        var errRead: Int32 = -1, errWrite: Int32 = -1
        if setRawModeOnFirstOutput {
            var fds: [Int32] = [-1, -1]
            if Runner.makePipe(&fds) {
                (errRead, errWrite) = (fds[0], fds[1])
                _ = fcntl(errRead, F_SETFL, fcntl(errRead, F_GETFL) | O_NONBLOCK)
            }
        }
        do {
            (pid, master) = try Runner.spawnOnTerminal(argv, environment: environment, columns: screen.columns,
                                                       rows: screen.rows, stderr: errWrite)
        } catch {
            if errRead >= 0 { Darwin.close(errRead) }
            if errWrite >= 0 { Darwin.close(errWrite) }
            throw error
        }
        if errWrite >= 0 { Darwin.close(errWrite) }
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        running = true
        let reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        let errSource = errRead >= 0 ? DispatchSource.makeReadSource(fileDescriptor: errRead, queue: queue) : nil
        let exitWatch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        (self.reader, self.errorReader, self.exitWatch) = (reader, errSource, exitWatch)
        let fd = master
        if setRawModeOnFirstOutput {
            (held, holdUntil) = (Data(), .now() + 1)
            queue.asyncAfter(deadline: holdUntil) { [weak self] in if self?.held?.isEmpty == false { self?.release() } }
        }
        reader.setEventHandler { [weak self] in
            let arrived = Date()  // not when the main queue gets to it: a command's time comes from its marks'
            var buffer = [UInt8](repeating: 0, count: 65536)
            var data = Data()
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    data.append(contentsOf: buffer[0..<count])
                    if data.count >= 1 << 20 { break }
                } else {
                    break
                }
            }
            guard !data.isEmpty else { return }
            self?.release()
            DispatchQueue.main.async {
                guard let self else { return }
                self.screen.feed(data, arrived: arrived)
                self.onChange()
            }
        }
        if let errSource {
            var previousWasCR = false
            errSource.setEventHandler { [weak self] in
                let arrived = Date()
                var buffer = [UInt8](repeating: 0, count: 16384)
                var data = Data()
                var eof = false
                while true {
                    let count = read(errRead, &buffer, buffer.count)
                    if count > 0 {
                        // A pipe doesn't have the pty's ONLCR, so turn bare LF into CRLF for the screen.
                        for byte in buffer[0..<count] {
                            if byte == 0x0A && !previousWasCR { data.append(0x0D) }
                            data.append(byte)
                            previousWasCR = byte == 0x0D
                        }
                        if data.count >= 1 << 20 { break }
                    } else {
                        if count == 0 { eof = true }
                        break
                    }
                }
                if !data.isEmpty {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.screen.feed(data, arrived: arrived)
                        self.onChange()
                    }
                }
                if eof { errSource.cancel() }
            }
            errSource.setCancelHandler { Darwin.close(errRead) }
            errSource.resume()
        }
        let child = pid
        exitWatch.setEventHandler { [weak self] in
            var status: Int32 = 0
            waitpid(child, &status, 0)
            let code = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
            DispatchQueue.main.async {
                guard let self, self.running else { return }
                self.running = false
                self.onExit(code)
            }
            self?.exitWatch?.cancel()
        }
        screen.respond = { [weak self] data in self?.send(data) }
        reader.resume()
        exitWatch.resume()
    }

    /// `command` on a terminal of the screen's size on the server, over `transport` (`RemoteTransport.shell`), as
    /// `ssh -t host command` would run it here: AirSCP's own terminal (`OpenSSH.terminalShell`) on iPhone and iPad.
    /// Throws when it can't start.
    @MainActor public init(transport: RemoteTransport, command: String, screen: TerminalScreen) async throws {
        self.screen = screen
        pid = 0
        master = -1
        reader = nil
        errorReader = nil
        exitWatch = nil
        // On the main actor: what the server sends (main queue too) comes after `shell` is set.
        shell = try await transport.shell(command, columns: screen.columns, rows: screen.rows, output: { [weak self] data in
            let arrived = Date()
            DispatchQueue.main.async {
                guard let self else { return }
                self.screen.feed(data, arrived: arrived)
                self.onChange()
            }
        }, ended: { [weak self] status in
            DispatchQueue.main.async {
                guard let self, self.running else { return }
                self.running = false
                self.onExit(status)
            }
        })
        running = true
        screen.respond = { [weak self] data in self?.send(data) }
    }

    deinit { close() }

    /// Writes keys, a paste or an answer to the program.
    public func send(_ data: Data) {
        guard running, !data.isEmpty else { return }
        if let shell { return shell.write(data) }
        queue.async { [self] in
            guard held != nil else { return write(data) }
            held?.append(data)
            if .now() >= holdUntil { release() }
        }
    }

    /// On `queue`: sets raw mode and writes what was typed before it, once.
    private func release() {
        guard let typed = held else { return }
        held = nil
        Self.setRawMode(master)
        if !typed.isEmpty { write(typed) }
    }

    /// On `queue`.
    private func write(_ data: Data) {
        var offset = 0
        data.withUnsafeBytes { bytes in
            var waits = 0
            while offset < bytes.count {
                let written = Darwin.write(master, bytes.baseAddress! + offset, bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EAGAIN || errno == EINTR) && waits < 2000 {
                    waits += 1
                    usleep(1000)  // the program reads slower than a big paste comes
                } else {
                    return
                }
            }
        }
    }

    public func send(_ text: String) { send(Data(text.utf8)) }

    /// A paste: between the bracketed-paste marks when the program asked for them, and without escape characters (a
    /// pasted ESC [201~ would end the paste early and run the rest as typed).
    public func paste(_ text: String) {
        let clean = text.replacingOccurrences(of: "\u{1B}", with: "").replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        send(screen.bracketedPaste ? "\u{1B}[200~" + clean + "\u{1B}[201~" : clean)
    }

    /// A new size for the screen and the terminal (the program gets SIGWINCH).
    public func resize(columns: Int, rows: Int) {
        screen.resize(columns: columns, rows: rows)
        guard running else { return }
        if let shell { return shell.resize(columns: screen.columns, rows: screen.rows) }
        _ = cpty_resize(master, UInt16(clamping: screen.columns), UInt16(clamping: screen.rows))
    }

    /// Ends the program (a hangup, as closing a terminal window does) and lets the terminal go.
    public func close() {
        if let shell { return shell.close() }
        guard let reader, !reader.isCancelled else { return }
        if running { kill(pid, SIGHUP) }
        reader.cancel()
        if let errorReader, !errorReader.isCancelled { errorReader.cancel() }
        Darwin.close(master)
    }

    /// Switches the local pty to ssh's raw mode from the master's side.
    static func setRawMode(_ fd: Int32) {
        var tio = termios()
        guard tcgetattr(fd, &tio) == 0 else { return }
        tio.c_iflag = (tio.c_iflag | tcflag_t(IGNPAR)) & ~tcflag_t(ISTRIP | INLCR | IGNCR | ICRNL | IXON | IXANY | IXOFF)
        tio.c_lflag &= ~tcflag_t(ISIG | ICANON | ECHO | ECHOE | ECHOK | ECHONL | IEXTEN)
        tio.c_oflag &= ~tcflag_t(OPOST)
        tcsetattr(fd, TCSANOW, &tio)
    }
}

extension TerminalSession {
    /// The keys a Mac key press sends to a terminal program, nil for one it doesn't take (⌘ shortcuts are the app's).
    /// `characters` is what the key types; `applicationCursor`: arrows as ESC O A… (the screen's DECCKM).
    public static func keys(keyCode: UInt16, characters: String?, control: Bool, option: Bool, shift: Bool,
                            applicationCursor: Bool) -> String? {
        let arrows: [UInt16: String] = [126: "A", 125: "B", 124: "C", 123: "D"]
        if let arrow = arrows[keyCode] {
            let modifier = (shift ? 1 : 0) + (option ? 2 : 0) + (control ? 4 : 0)
            if modifier > 0 { return "\u{1B}[1;\(modifier + 1)\(arrow)" }
            return (applicationCursor ? "\u{1B}O" : "\u{1B}[") + arrow
        }
        switch keyCode {
        case 36, 76: return "\r"  // Return, Enter
        case 48: return shift ? "\u{1B}[Z" : "\t"
        case 51: return option ? "\u{1B}\u{7F}" : "\u{7F}"  // Delete (backspace); ⌥ deletes a word
        case 53: return "\u{1B}"
        case 117: return "\u{1B}[3~"  // forward delete
        case 115: return applicationCursor ? "\u{1B}OH" : "\u{1B}[H"  // Home
        case 119: return applicationCursor ? "\u{1B}OF" : "\u{1B}[F"  // End
        case 116: return "\u{1B}[5~"  // Page Up
        case 121: return "\u{1B}[6~"  // Page Down
        default: break
        }
        let functionKeys: [UInt16: String] = [122: "\u{1B}OP", 120: "\u{1B}OQ", 99: "\u{1B}OR", 118: "\u{1B}OS",
                                              96: "\u{1B}[15~", 97: "\u{1B}[17~", 98: "\u{1B}[18~", 100: "\u{1B}[19~",
                                              101: "\u{1B}[20~", 109: "\u{1B}[21~", 103: "\u{1B}[23~", 111: "\u{1B}[24~"]
        if let function = functionKeys[keyCode] { return function }
        guard let characters, !characters.isEmpty else { return nil }
        if control, let scalar = characters.lowercased().unicodeScalars.first {
            // Ctrl+A…Z and Ctrl+@ [ \ ] ^ _ (and Ctrl+Space, Ctrl+/ as most terminals send them).
            switch scalar.value {
            case 0x61...0x7A: return String(UnicodeScalar(UInt8(scalar.value - 0x60)))
            case 0x40, 0x20, 0x32: return "\u{0}"
            case 0x5B, 0x33: return "\u{1B}"
            case 0x5C, 0x34: return "\u{1C}"
            case 0x5D, 0x35: return "\u{1D}"
            case 0x5E, 0x36: return "\u{1E}"
            case 0x5F, 0x2F, 0x37: return "\u{1F}"
            default: break
            }
        }
        return characters
    }
}

/// A host's command history for the Terminal tab: the commands its shells marked (`TerminalScreen.onCommand`), newest
/// first, each once, at most 1000. A command typed after a space isn't kept, as the shells keep it out of theirs. Saved
/// in the settings folder, history/<host id>.json (folder 0700, file 0600): never in airscp.json, an export or a log.
public final class CommandHistory {
    public static let limit = 1000
    public private(set) var commands: [String]
    let file: URL

    public init(host: UUID, folder: URL = Store.directory) {
        file = folder.appendingPathComponent("history", isDirectory: true).appendingPathComponent(host.uuidString + ".json")
        commands = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    public func add(_ command: String) {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !command.hasPrefix(" ") else { return }
        commands.removeAll { $0 == line }
        commands.insert(line, at: 0)
        if commands.count > Self.limit { commands.removeLast(commands.count - Self.limit) }
        let files = FileManager.default
        try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        guard (try? JSONEncoder().encode(commands).write(to: file, options: .atomic)) != nil else { return }
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Forgets every command (Clear History; the host deleted).
    public func clear() {
        commands = []
        try? FileManager.default.removeItem(at: file)
    }
}
