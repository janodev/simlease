import Darwin
import Foundation

struct SpawnError: Error, CustomStringConvertible {
    let code: Int32
    let executable: String

    var description: String {
        "simlease: could not spawn \(executable): \(String(cString: strerror(code)))"
    }
}

func spawnSupervisedChild(
    arguments: [String],
    environment: [String: String],
    inheritedDescriptor: Int32?
) throws -> Int32 {
    var actions: posix_spawn_file_actions_t?
    try checkSpawnStatus(posix_spawn_file_actions_init(&actions), executable: "/usr/bin/env")
    defer { posix_spawn_file_actions_destroy(&actions) }

    var descriptors = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO]
    if let inheritedDescriptor { descriptors.append(inheritedDescriptor) }
    for descriptor in descriptors {
        try checkSpawnStatus(
            posix_spawn_file_actions_addinherit_np(&actions, descriptor),
            executable: "/usr/bin/env")
    }

    var attributes: posix_spawnattr_t?
    try checkSpawnStatus(posix_spawnattr_init(&attributes), executable: "/usr/bin/env")
    defer { posix_spawnattr_destroy(&attributes) }
    try checkSpawnStatus(
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)),
        executable: "/usr/bin/env")

    let pid = try launchEnvChild(
        arguments: arguments,
        environment: environment,
        actions: &actions,
        attributes: &attributes)
    return try waitForSupervisedChild(pid: pid, executable: arguments[0])
}

private func checkSpawnStatus(_ status: Int32, executable: String) throws {
    guard status == 0 else {
        throw SpawnError(code: status, executable: executable)
    }
}

private func launchEnvChild(
    arguments: [String],
    environment: [String: String],
    actions: inout posix_spawn_file_actions_t?,
    attributes: inout posix_spawnattr_t?
) throws -> pid_t {
    var argv: [UnsafeMutablePointer<CChar>?] = (["/usr/bin/env"] + arguments).map { strdup($0) }
    argv.append(nil)
    defer { argv.forEach { if let pointer = $0 { free(pointer) } } }

    var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer { envp.forEach { if let pointer = $0 { free(pointer) } } }

    var pid: pid_t = 0
    try checkSpawnStatus(
        posix_spawn(&pid, "/usr/bin/env", &actions, &attributes, argv, envp),
        executable: arguments[0])
    return pid
}

private func waitForSupervisedChild(pid: pid_t, executable: String) throws -> Int32 {
    let signalRelay = ChildSignalRelay(pid: pid)
    var waitStatus: Int32 = 0
    while true {
        let waited = waitpid(pid, &waitStatus, 0)
        if waited == pid { break }
        if waited == -1, errno == EINTR { continue }
        _ = signalRelay.stop()
        throw SpawnError(code: errno, executable: executable)
    }
    if let forwardedSignal = signalRelay.stop() {
        return 128 + forwardedSignal
    }
    let signalNumber = waitStatus & 0x7f
    return signalNumber == 0 ? (waitStatus >> 8) & 0xff : 128 + signalNumber
}

private final class ChildSignalRelay {
    private var active = true
    private var forwardedSignal: Int32?
    private let pid: pid_t
    private let queue = DispatchQueue(label: "simlease.child-signal-relay")
    private var sources: [DispatchSourceSignal] = []

    init(pid: pid_t) {
        self.pid = pid
        for signalNumber in [SIGINT, SIGTERM] {
            Darwin.signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: queue)
            source.setEventHandler { [weak self] in
                self?.forward(signalNumber)
            }
            source.resume()
            sources.append(source)
        }
    }

    func stop() -> Int32? {
        queue.sync {
            active = false
            sources.forEach { $0.cancel() }
        }
        Darwin.signal(SIGINT, SIG_DFL)
        Darwin.signal(SIGTERM, SIG_DFL)
        return forwardedSignal
    }

    deinit {
        if active { _ = stop() }
    }

    private func forward(_ signalNumber: Int32) {
        guard active else { return }
        if forwardedSignal == nil { forwardedSignal = signalNumber }
        _ = Darwin.kill(pid, signalNumber)
    }
}
