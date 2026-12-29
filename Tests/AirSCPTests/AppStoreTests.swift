import Foundation
import Testing
@testable import AirSCPCore

// What the App Store version adds that the default build has too: its `#if APPSTORE` parts only switch these on.

/// A folder the person chose in an Open panel opens again at the next launch: kept as a security-scoped bookmark, one
/// per folder, and dropped once the folder is gone.
@Test func chosenFoldersAreKeptAndOpenedAgainAtLaunch() throws {
    let defaults = try #require(MemoryDefaults(suiteName: nil))
    let keys = try scratch(), mac = try scratch()
    #expect(FolderAccess.remember(URL(fileURLWithPath: keys, isDirectory: true), in: defaults))
    #expect(FolderAccess.remember(URL(fileURLWithPath: keys, isDirectory: true), in: defaults))  // again: still one
    #expect(FolderAccess.remember(URL(fileURLWithPath: mac, isDirectory: true), in: defaults))
    #expect((defaults.values[FolderAccess.key] as? [Data])?.count == 2)

    let opened = FolderAccess.restore(from: defaults)
    #expect(FolderAccess.covers(keys + "/id_ed25519", in: opened) && FolderAccess.covers(mac, in: opened))
    try FileManager.default.removeItem(atPath: mac)
    FolderAccess.restore(from: defaults)
    #expect((defaults.values[FolderAccess.key] as? [Data])?.count == 1)
}

/// A path is in a folder when it is the folder or below it, however its links are spelled (/tmp is /private/tmp).
@Test func aFolderCoversWhatIsBelowItOnly() throws {
    #expect(FolderAccess.covers("/a/b", in: ["/a/b"]) && FolderAccess.covers("/a/b/c/d", in: ["/a/b"]))
    #expect(!FolderAccess.covers("/a/bc", in: ["/a/b"]) && !FolderAccess.covers("/a", in: ["/a/b"]))
    #expect(FolderAccess.covers("/anything", in: ["/"]) && !FolderAccess.covers("/a/b", in: []))
    let folder = try scratch()
    let spelled = folder.hasPrefix("/private/") ? String(folder.dropFirst("/private".count)) : "/private" + folder
    #expect(FolderAccess.covers(spelled + "/x", in: [folder]))
}

/// The App Store version's SSH folder when it isn't ~/.ssh: ssh gets its config (or none, never the real one), its
/// default keys that exist, in ssh's order, for a host without a key of its own, and its known_hosts.
@Test func sshCommandsNameTheChosenSSHFolder() throws {
    let folder = try scratch() + "/my keys"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    #expect(OpenSSH.folderConfig(folder) == ["-F", "none", "-o", "IdentityFile=none"])
    for name in ["config", "id_ed25519", "id_rsa", "id_ed25519.pub"] {
        try "x".write(toFile: folder + "/" + name, atomically: true, encoding: .utf8)
    }
    #expect(OpenSSH.folderConfig(folder) == ["-F", folder + "/config", "-o", "IdentityFile=none"])

    var host = SSHHost()
    host.hostname = "example.com"
    #expect(OpenSSH.folderDefaults(folder, for: host) == [
        "-o", "IdentityFile=\"\(folder)/id_rsa\"", "-o", "IdentityFile=\"\(folder)/id_ed25519\"",
        "-o", "UserKnownHostsFile=\"\(folder)/known_hosts\"",
    ])
    host.auth = .keyFile
    host.keyFile = "/elsewhere/deploy_key"
    #expect(OpenSSH.folderDefaults(folder, for: host) == ["-o", "UserKnownHostsFile=\"\(folder)/known_hosts\""])
    // ssh reads % in these as its tokens.
    #expect(OpenSSH.folderDefaults("/k%h", for: host) == ["-o", "UserKnownHostsFile=/k%%h/known_hosts"])
}

/// The App Store version's pty keeps its default cooked termios (OPOST/ONLCR/ECHO) while stderr prints banners or
/// warnings, then switches to raw mode once the first stdout output arrives on the pty.
@MainActor @Test func deferredRawModeKeepsCookedTermiosUntilFirstOutput() async throws {
    let screen = TerminalScreen(columns: 120, rows: 20)
    // Print to stderr first (like ssh banners/warnings), wait so the parent can observe stderr without triggering raw
    // mode, then print termios to stdout, wait for a single byte, and print termios again.
    let script = """
    python3 -c '
    import sys, termios, time
    def flags():
        a = termios.tcgetattr(0)
        return f"opost={int(bool(a[1] & termios.OPOST))} onlcr={int(bool(a[1] & termios.ONLCR))} echo={int(bool(a[3] & termios.ECHO))} icanon={int(bool(a[3] & termios.ICANON))}"
    sys.stderr.write("BANNER-1\\nBANNER-2\\n")
    sys.stderr.flush()
    time.sleep(1)
    sys.stdout.write("BEFORE:" + flags() + "\\n")
    sys.stdout.flush()
    sys.stdin.read(1)
    sys.stdout.write("AFTER:" + flags() + "\\r\\n")
    sys.stdout.flush()
    '
    """
    let session = try TerminalSession(["/bin/sh", "-c", script], environment: [:], screen: screen,
                                      setRawModeOnFirstOutput: true)
    defer { session.close() }
    #expect(await eventually(timeout: 10) { screen.text.contains("BANNER-2") }, "\(screen.text)")
    // Bare LFs on stderr are normalized to CRLF so banners/warnings are left-aligned too.
    #expect(screen.lines.map(\.text).contains("BANNER-1") && screen.lines.map(\.text).contains("BANNER-2"), "\(screen.text)")
    // Still in cooked mode after stderr.
    #expect(await eventually(timeout: 10) { screen.text.contains("BEFORE:") }, "\(screen.text)")
    #expect(screen.text.contains("BEFORE:opost=1 onlcr=1 echo=1 icanon=1"), "\(screen.text)")
    session.send("x")
    #expect(await eventually(timeout: 10) { screen.text.contains("AFTER:") }, "\(screen.text)")
    #expect(screen.text.contains("AFTER:opost=0 onlcr=1 echo=0 icanon=0"), "\(screen.text)")
}

/// Real ssh -tt against a server with a login banner and a new host key ("Permanently added …"): banners and warnings
/// still appear on screen, while the remote pty still receives cooked termios (OPOST/ONLCR) so output does not
/// staircase.
@MainActor @Test func deferredRawModeWithBannerAndNewHostDoesNotStaircase() async throws {
    var options = TestServer.Options()
    options.noise = true
    try await withServer(options) { @MainActor server in
        let knownHosts = try server.scratch() + "/known_hosts"
        let screen = TerminalScreen(columns: 120, rows: 30)
        let argv = [
            OpenSSH.ssh, "-F", "none", "-o", "IdentityFile=none",
            "-o", "Port=\(server.port)", "-o", "User=\(NSUserName())",
            "-o", "IdentityFile=" + Quote.configValue(server.plainKey), "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=" + Quote.configValue(knownHosts),
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "BatchMode=yes",
            "-tt", "127.0.0.1", "printf 'ROW-ONE\\nROW-TWO\\n'; stty -a",
        ]
        let terminal = try TerminalSession(argv, environment: [:], screen: screen, setRawModeOnFirstOutput: true)
        defer { terminal.close() }
        #expect(await eventually(timeout: 20) { !terminal.running && screen.text.contains("ROW-TWO") }, "\(screen.text)")
        let lines = screen.lines.map(\.text) + screen.scrollback.map(\.text)
        #expect(screen.text.contains("Hello from the banner"), "banner missing: \(screen.text)")
        #expect(screen.text.contains("Permanently added"), "new-host warning missing: \(screen.text)")
        // Both lines must start at column 0 (no staircasing).
        #expect(lines.contains("ROW-ONE") && lines.contains("ROW-TWO"), "\(lines)")
        #expect(!screen.text.contains("-opost"), "remote pty got -opost: \(screen.text)")
    }
}

/// Keys typed before ssh has read the terminal's modes (an agent types in the moment the tab opens) must not switch it to
/// raw mode by their echo: they wait for the first output, and are shown once, by the program.
@MainActor @Test func keysTypedAtOnceDontSetRawModeEarly() async throws {
    let screen = TerminalScreen(columns: 120, rows: 20)
    let session = try TerminalSession(["/bin/sh", "-c", "sleep 0.4; stty -a | grep -ow -e -opost -e opost; read x; echo \"got $x\""],
                                      environment: [:], screen: screen, setRawModeOnFirstOutput: true)
    defer { session.close() }
    session.send("early\n")
    #expect(await eventually(timeout: 10) { screen.text.contains("got early") }, "\(screen.text)")
    #expect(screen.lines.map(\.text).contains("opost"), "\(screen.text)")
    #expect(screen.text.components(separatedBy: "early").count == 2, "\(screen.text)")
}

/// A program that prints nothing before it reads still gets what is typed, and ⌃C as a key (ssh passes it on): not as a
/// signal that ends ssh itself.
@MainActor @Test func aSilentProgramGetsItsInput() async throws {
    let screen = TerminalScreen(columns: 120, rows: 20)
    let session = try TerminalSession(["/bin/sh", "-c", "read x; printf 'got %s' \"$x\" | od -An -c"], environment: [:],
                                      screen: screen, setRawModeOnFirstOutput: true)
    defer { session.close() }
    session.send("a\u{03}b\n")
    #expect(await eventually(timeout: 10) { screen.text.contains("g   o   t       a 003   b") }, "\(screen.text)")
}
