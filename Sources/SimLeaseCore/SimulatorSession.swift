import Foundation

public struct SessionRequest {
    public var agent: String
    public var deviceName: String?
    public var label: String
    public var reuseAvailable: Bool
    public var workdir: String

    public init(label: String, agent: String, workdir: String,
                deviceName: String? = nil, reuseAvailable: Bool = true) {
        self.agent = agent
        self.deviceName = deviceName
        self.label = label
        self.reuseAvailable = reuseAvailable
        self.workdir = workdir
    }
}

public enum SimulatorSessionError: Error, CustomStringConvertible {
    case ownershipLost(String)

    public var description: String {
        switch self {
        case .ownershipLost(let udid):
            return "simlease: session ownership metadata was replaced for simulator \(udid)"
        }
    }
}

public final class SimulatorSession {
    public let created: Bool
    public let deviceName: String
    public let id: String
    public let udid: String

    public var reused: Bool { !created }

    /// Open kernel-lock descriptor to inherit into the supervised child for
    /// reused sessions so ownership survives if the supervisor is `SIGKILL`ed.
    public var inheritedLockDescriptor: Int32? {
        created ? nil : deviceLock.fileDescriptor
    }

    private let deviceLock: FileLock
    private var finished = false
    private let paths: SimLeasePaths
    private let simctl: Simctl

    init(id: String, udid: String, deviceName: String, created: Bool,
         deviceLock: FileLock, paths: SimLeasePaths, simctl: Simctl) {
        self.created = created
        self.deviceLock = deviceLock
        self.deviceName = deviceName
        self.id = id
        self.paths = paths
        self.simctl = simctl
        self.udid = udid
    }

    /// Releases this session's simulator: created disposable simulators are
    /// shut down and deleted; reused existing simulators are renamed back and
    /// left warm for the next run.
    ///
    /// If cleanup fails, the registry entry and kernel lock remain in place so
    /// another claimant cannot mistake the simulator for a reusable device.
    public func finish() throws {
        guard !finished else { return }

        try mutateRegistry { registry in
            guard var lease = registry.leases[udid] else { return false }
            guard lease.sessionID == id else {
                throw SimulatorSessionError.ownershipLost(udid)
            }
            lease.sessionFailure = nil
            lease.sessionState = .cleaning
            registry.leases[udid] = lease
            return true
        }

        do {
            if created {
                try simctl.shutdownChecked(udid)
                try simctl.deleteChecked(udid)
            } else {
                try simctl.renameChecked(udid, to: deviceName, ignoreMissingDevice: true)
            }
        } catch {
            try? mutateRegistry { registry in
                guard var lease = registry.leases[udid], lease.sessionID == id else {
                    return false
                }
                lease.sessionFailure = String(describing: error)
                lease.sessionState = .quarantined
                registry.leases[udid] = lease
                return true
            }
            throw error
        }

        try mutateRegistry { registry in
            guard let lease = registry.leases[udid] else { return false }
            guard lease.sessionID == id else {
                throw SimulatorSessionError.ownershipLost(udid)
            }
            registry.leases.removeValue(forKey: udid)
            return true
        }
        finished = true
        deviceLock.release()
    }

    public func transition(to state: SessionState) throws {
        guard !finished else { return }

        try RegistryTransaction.withLock(paths: paths) {
            var registry = try RegistryStore.load(at: paths.registry)
            guard var lease = registry.leases[udid], lease.sessionID == id else {
                throw SimulatorSessionError.ownershipLost(udid)
            }
            lease.sessionFailure = nil
            lease.sessionState = state
            registry.leases[udid] = lease
            try RegistryStore.save(registry, to: paths.registry)
        }
    }

    deinit {
        deviceLock.release()
    }

    private func mutateRegistry(_ mutation: (inout Registry) throws -> Bool) throws {
        try RegistryTransaction.withLock(paths: paths) {
            var registry = try RegistryStore.load(at: paths.registry)
            if try mutation(&registry) {
                try RegistryStore.save(registry, to: paths.registry)
            }
        }
    }
}

public struct SessionManager {
    private let now: () -> Date
    private let paths: SimLeasePaths
    private let preferred: [String]
    private let simctl: Simctl

    public init(simctl: Simctl = Simctl(), paths: SimLeasePaths = .default(),
                preferred: [String] = Allocator.defaultPreferred,
                now: @escaping () -> Date = { Date() }) {
        self.now = now
        self.paths = paths
        self.preferred = preferred
        self.simctl = simctl
    }

    /// Acquires an exclusive per-device lock for a matching available simulator
    /// on the latest compatible iOS runtime when `request.reuseAvailable` is
    /// enabled, or creates a private disposable simulator when none is free (or
    /// when `reuseAvailable` is false).
    public func start(_ request: SessionRequest) throws -> SimulatorSession {
        try RegistryTransaction.withLock(paths: paths) {
            var registry = try RegistryStore.load(at: paths.registry)
            let allocator = Allocator(
                simctl: simctl,
                paths: paths,
                preferred: preferred,
                now: now)
            var present = try simctl.devices(availableOnly: false)
            let registryBeforeReap = registry
            let freed = allocator.reap(&registry, present: present)
            if registry != registryBeforeReap {
                try RegistryStore.save(registry, to: paths.registry)
            }
            if !freed.isEmpty {
                present = try simctl.devices(availableOnly: false)
            }

            let requestedNames = request.deviceName.map { [$0] } ?? preferred
            guard let deviceType = try simctl.preferredDeviceType(
                from: requestedNames,
                allowFallback: request.deviceName == nil),
                  let runtimeID = try simctl.latestIOSRuntime(supporting: deviceType.id) else {
                throw AllocatorError.noDeviceAvailable("no matching device type or iOS runtime found")
            }

            if request.reuseAvailable,
               let reused = try startReusedSession(
                   request,
                   deviceType: deviceType,
                   runtimeID: runtimeID,
                   present: present,
                   registry: &registry) {
                return reused
            }

            return try startCreatedSession(
                request,
                deviceType: deviceType,
                runtimeID: runtimeID,
                registry: &registry)
        }
    }

    private func startReusedSession(
        _ request: SessionRequest,
        deviceType: (name: String, id: String),
        runtimeID: String,
        present: [Device],
        registry: inout Registry
    ) throws -> SimulatorSession? {
        let candidates = reusableCandidates(
            from: present,
            deviceType: deviceType,
            runtimeID: runtimeID,
            allowFallback: request.deviceName == nil,
            registry: registry)

        for device in candidates {
            let deviceLock = FileLock(path: paths.deviceLock(for: device.udid))
            do {
                try deviceLock.acquire(timeout: 0)
            } catch LockError.timedOut {
                continue
            }

            let id = UUID().uuidString
            let shortID = String(id.prefix(8))
            let displayLabel = "\(request.label) [\(shortID)]"
            let displayName = Allocator.lockedName(label: displayLabel, original: device.name)
            var savedLease = false

            do {
                registry.leases[device.udid] = Lease(
                    label: request.label,
                    agent: request.agent,
                    workdir: request.workdir,
                    originalName: device.name,
                    renamed: true,
                    created: false,
                    sessionID: id,
                    sessionState: .created,
                    claimedAt: now(),
                    expiresAt: now().addingTimeInterval(7200))
                try RegistryStore.save(registry, to: paths.registry)
                savedLease = true
                try simctl.renameChecked(device.udid, to: displayName)
            } catch SimctlError.missingDevice {
                if savedLease {
                    registry.leases.removeValue(forKey: device.udid)
                    try? RegistryStore.save(registry, to: paths.registry)
                }
                deviceLock.release()
                continue
            } catch {
                if savedLease {
                    rollbackFailedReuseStart(
                        udid: device.udid,
                        originalName: device.name,
                        startupError: error,
                        registry: &registry)
                }
                deviceLock.release()
                throw error
            }

            return SimulatorSession(
                id: id,
                udid: device.udid,
                deviceName: device.name,
                created: false,
                deviceLock: deviceLock,
                paths: paths,
                simctl: simctl)
        }

        return nil
    }

    private func rollbackFailedReuseStart(
        udid: String,
        originalName: String,
        startupError: Error,
        registry: inout Registry
    ) {
        do {
            try simctl.renameChecked(udid, to: originalName, ignoreMissingDevice: true)
            registry.leases.removeValue(forKey: udid)
            try? RegistryStore.save(registry, to: paths.registry)
        } catch {
            if var lease = registry.leases[udid] {
                lease.sessionFailure = "startup rename failed (\(startupError)); restore failed (\(error))"
                lease.sessionState = .quarantined
                registry.leases[udid] = lease
                try? RegistryStore.save(registry, to: paths.registry)
            }
        }
    }

    private func startCreatedSession(
        _ request: SessionRequest,
        deviceType: (name: String, id: String),
        runtimeID: String,
        registry: inout Registry
    ) throws -> SimulatorSession {
        let id = UUID().uuidString
        let shortID = String(id.prefix(8))
        let displayLabel = "\(request.label) [\(shortID)]"
        let displayName = Allocator.lockedName(label: displayLabel, original: deviceType.name)
        let udid = try simctl.create(
            name: displayName,
            deviceTypeID: deviceType.id,
            runtimeID: runtimeID)
        let deviceLock = FileLock(path: paths.deviceLock(for: udid))

        do {
            try deviceLock.acquire(timeout: 0)
            registry.leases[udid] = Lease(
                label: request.label,
                agent: request.agent,
                workdir: request.workdir,
                originalName: deviceType.name,
                renamed: true,
                created: true,
                sessionID: id,
                sessionState: .created,
                claimedAt: now(),
                expiresAt: now().addingTimeInterval(7200))
            try RegistryStore.save(registry, to: paths.registry)
        } catch {
            deviceLock.release()
            try? simctl.shutdownChecked(udid)
            try? simctl.deleteChecked(udid)
            throw error
        }

        return SimulatorSession(
            id: id,
            udid: udid,
            deviceName: deviceType.name,
            created: true,
            deviceLock: deviceLock,
            paths: paths,
            simctl: simctl)
    }

    private func reusableCandidates(
        from present: [Device],
        deviceType: (name: String, id: String),
        runtimeID: String,
        allowFallback: Bool,
        registry: Registry
    ) -> [Device] {
        let free = present.filter { device in
            device.isAvailable
                && device.runtime == runtimeID
                && (device.state == "Booted" || device.state == "Shutdown")
                && registry.leases[device.udid] == nil
                && !device.name.hasPrefix("🔒")
        }
        let sortCandidates: ([Device]) -> [Device] = { devices in
            devices.sorted { lhs, rhs in
                let lhsBooted = lhs.state == "Booted"
                let rhsBooted = rhs.state == "Booted"
                if lhsBooted != rhsBooted { return lhsBooted }
                return lhs.udid < rhs.udid
            }
        }
        let exactMatches = sortCandidates(free.filter { device in
            if let identifier = device.deviceTypeIdentifier {
                return identifier == deviceType.id
            }
            return device.name == deviceType.name
        })
        guard allowFallback else { return exactMatches }

        var ordered: [Device] = []
        var seen: Set<String> = []
        for device in exactMatches where seen.insert(device.udid).inserted {
            ordered.append(device)
        }
        let iphones = sortCandidates(free.filter { device in
            if let identifier = device.deviceTypeIdentifier {
                return identifier.contains("iPhone")
            }
            return device.name.contains("iPhone")
        })
        for device in iphones where seen.insert(device.udid).inserted {
            ordered.append(device)
        }
        for device in sortCandidates(free) where seen.insert(device.udid).inserted {
            ordered.append(device)
        }
        return ordered
    }
}
