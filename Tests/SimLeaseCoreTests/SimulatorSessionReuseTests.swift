import Foundation
@testable import SimLeaseCore
import Testing

extension SimulatorSessionTests {
    @Test
    func sessionReusesAvailableBootedSimulatorOverShutdownAndRestoresNameOnFinish() throws {
        let fixture = try Fixture()
        fixture.stubDevices([
            (udid: "SHUTDOWN-1", name: "iPhone 17 Pro", state: "Shutdown"),
            (udid: "BOOTED-1", name: "iPhone 17 Pro", state: "Booted"),
        ])

        let session = try fixture.manager().start(fixture.request())

        #expect(session.udid == "BOOTED-1")
        #expect(!session.created)
        #expect(session.reused)
        let lease = try #require(RegistryStore.load(at: fixture.paths.registry).leases["BOOTED-1"])
        #expect(!lease.created)
        #expect(lease.renamed)
        #expect(lease.originalName == "iPhone 17 Pro")
        #expect(lease.sessionID == session.id)
        #expect(!fixture.runner.calls.contains { $0.prefix(3) == ["xcrun", "simctl", "create"] })
        #expect(fixture.runner.calls.contains([
            "xcrun", "simctl", "rename", "BOOTED-1",
            "🔒 session-test [\(session.id.prefix(8))] · iPhone 17 Pro",
        ]))

        try session.finish()

        #expect(try RegistryStore.load(at: fixture.paths.registry).leases.isEmpty)
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "rename", "BOOTED-1", "iPhone 17 Pro"]))
        #expect(!fixture.runner.calls.contains(["xcrun", "simctl", "shutdown", "BOOTED-1"]))
        #expect(!fixture.runner.calls.contains(["xcrun", "simctl", "delete", "BOOTED-1"]))
    }

    @Test
    func sessionCreatesOverflowSimulatorWhenMatchingSimulatorIsBusy() throws {
        let fixture = try Fixture()
        fixture.stubDevices([(udid: "EXISTING-1", name: "iPhone 17 Pro", state: "Booted")])

        let first = try fixture.manager().start(fixture.request())
        let second = try fixture.manager().start(fixture.request())

        #expect(first.udid == "EXISTING-1")
        #expect(first.reused)
        #expect(second.udid == "SESSION-1")
        #expect(second.created)
        #expect(try RegistryStore.load(at: fixture.paths.registry).leases.count == 2)

        try second.finish()
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "delete", "SESSION-1"]))

        try first.finish()
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "rename", "EXISTING-1", "iPhone 17 Pro"]))
        #expect(!fixture.runner.calls.contains(["xcrun", "simctl", "delete", "EXISTING-1"]))
    }

    @Test
    func freshRequestCreatesDisposableSimulatorEvenWhenAvailableExists() throws {
        let fixture = try Fixture()
        fixture.stubDevices([(udid: "EXISTING-1", name: "iPhone 17 Pro", state: "Booted")])
        var request = fixture.request()
        request.reuseAvailable = false

        let session = try fixture.manager().start(request)

        #expect(session.udid == "SESSION-1")
        #expect(session.created)
        try session.finish()
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "delete", "SESSION-1"]))
    }

    @Test
    func sessionSkipsLockedNameAndExternallyLockedSimulators() throws {
        let fixture = try Fixture()
        fixture.stubDevices([
            (udid: "LOCKED-NAME", name: "🔒 other · iPhone 17 Pro", state: "Booted"),
            (udid: "FLOCKED-1", name: "iPhone 17 Pro", state: "Booted"),
            (udid: "FREE-1", name: "iPhone 17 Pro", state: "Shutdown"),
        ])
        let externalLock = FileLock(path: fixture.paths.deviceLock(for: "FLOCKED-1"))
        try externalLock.acquire(timeout: 0)
        defer { externalLock.release() }

        let session = try fixture.manager().start(fixture.request())

        #expect(session.udid == "FREE-1")
        #expect(session.reused)
        try session.finish()
    }

    @Test
    func abandonedReusedSessionRestoresOriginalNameWithoutDeletingOnGC() throws {
        let fixture = try Fixture()
        fixture.stubDevices([(udid: "EXISTING-1", name: "iPhone 17 Pro", state: "Booted")])
        var session: SimulatorSession? = try fixture.manager().start(fixture.request())
        let udid = try #require(session?.udid)
        #expect(udid == "EXISTING-1")
        session = nil
        fixture.stubDevices([(udid: udid, name: "🔒 abandoned · iPhone 17 Pro", state: "Booted")])

        #expect(try fixture.allocator().gc() == [udid])
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "rename", udid, "iPhone 17 Pro"]))
        #expect(!fixture.runner.calls.contains(["xcrun", "simctl", "delete", udid]))
        #expect(try RegistryStore.load(at: fixture.paths.registry).leases.isEmpty)
    }

    @Test
    func failedReusedCleanupQuarantinesAndRetriesNameRestore() throws {
        let fixture = try Fixture()
        fixture.stubDevices([(udid: "EXISTING-1", name: "iPhone 17 Pro", state: "Booted")])
        let session = try fixture.manager().start(fixture.request())
        fixture.runner.setResponse(
            "xcrun simctl rename EXISTING-1 iPhone 17 Pro",
            ProcessResult(status: 70, stdout: "", stderr: "busy"))

        do {
            try session.finish()
            Issue.record("Expected rename cleanup to fail")
        } catch {
            let lease = try #require(
                RegistryStore.load(at: fixture.paths.registry).leases["EXISTING-1"])
            #expect(lease.sessionState == .quarantined)
            #expect(lease.sessionFailure?.contains("busy") == true)
        }

        fixture.runner.setResponse(
            "xcrun simctl rename EXISTING-1 iPhone 17 Pro",
            ProcessResult(status: 0, stdout: "", stderr: ""))
        try session.finish()
        #expect(try RegistryStore.load(at: fixture.paths.registry).leases.isEmpty)
    }

    @Test
    func sessionMatchesDeviceTypeIdentifierLatestRuntimeAndReadyStatesOnly() throws {
        let fixture = try Fixture()
        let json = """
        {"devices":{\
        "com.apple.CoreSimulator.SimRuntime.tvOS-27-0":[\
        {"udid":"TVOS-1","name":"iPad Air 13-inch (M4)","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-ipad"}],\
        "com.apple.CoreSimulator.SimRuntime.iOS-18-0":[\
        {"udid":"OLD-IOS-BOOTED","name":"iPad Air 13-inch (M4)","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-ipad"}],\
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\
        {"udid":"RENAMED-IPHONE","name":"iPad Air 13-inch (M4)","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-17"},\
        {"udid":"TRANSITIONAL-IPAD","name":"iPad Air 13-inch (M4)","state":"Shutting Down","isAvailable":true,\
        "deviceTypeIdentifier":"dt-ipad"},\
        {"udid":"CUSTOM-IPAD","name":"My Custom iPad","state":"Shutdown","isAvailable":true,\
        "deviceTypeIdentifier":"dt-ipad"}]}}
        """
        fixture.runner.setResponse(
            "xcrun simctl list -j devices",
            ProcessResult(status: 0, stdout: json, stderr: ""))
        var request = fixture.request()
        request.deviceName = "iPad Air 13-inch (M4)"

        let session = try fixture.manager().start(request)

        #expect(session.udid == "CUSTOM-IPAD")
        #expect(session.reused)
        #expect(session.deviceName == "My Custom iPad")
        try session.finish()
        #expect(fixture.runner.calls.contains(["xcrun", "simctl", "rename", "CUSTOM-IPAD", "My Custom iPad"]))
    }

    @Test
    func failedStartupRollbackQuarantinesWhenCompensatingRenameFails() throws {
        let fixture = try Fixture()
        fixture.stubDevices([(udid: "EXISTING-1", name: "iPhone 17 Pro", state: "Booted")])
        fixture.runner.setResponse(
            "xcrun simctl rename",
            ProcessResult(status: 70, stdout: "", stderr: "simctl busy"))

        do {
            _ = try fixture.manager().start(fixture.request())
            Issue.record("Expected startup rename to fail")
        } catch {
            let lease = try #require(
                RegistryStore.load(at: fixture.paths.registry).leases["EXISTING-1"])
            #expect(lease.sessionState == .quarantined)
            #expect(lease.originalName == "iPhone 17 Pro")
            #expect(lease.sessionFailure?.contains("restore failed") == true)
        }
    }

    @Test
    func startRefreshesInventoryAfterReapAndRetriesDisappearedCandidate() throws {
        let fixture = try Fixture()
        try RegistryStore.save(
            Registry(schema: Registry.currentSchema, leases: [
                "REAPED-1": Lease(
                    label: "old",
                    agent: "codex",
                    workdir: fixture.directory.path,
                    originalName: "iPhone 17 Pro",
                    renamed: true,
                    created: false,
                    claimedAt: fixture.now.addingTimeInterval(-9_000),
                    expiresAt: fixture.now.addingTimeInterval(-100)),
            ]),
            to: fixture.paths.registry)
        fixture.stubDevices([
            (udid: "REAPED-1", name: "🔒 old · iPhone 17 Pro", state: "Booted"),
            (udid: "VANISHING-1", name: "iPhone 17 Pro", state: "Booted"),
        ])
        fixture.runner.setRunHook { arguments in
            if arguments == ["xcrun", "simctl", "rename", "REAPED-1", "iPhone 17 Pro"] {
                fixture.stubDevices([
                    (udid: "REAPED-1", name: "iPhone 17 Pro", state: "Booted"),
                    (udid: "VANISHING-1", name: "iPhone 17 Pro", state: "Booted"),
                ])
            }
        }
        fixture.runner.setResponse(
            "xcrun simctl rename REAPED-1 🔒",
            ProcessResult(status: 164, stdout: "", stderr: "Invalid device: REAPED-1"))

        let session = try fixture.manager().start(fixture.request())

        #expect(fixture.runner.calls.contains { call in
            call.count == 5
                && call.prefix(4) == ["xcrun", "simctl", "rename", "REAPED-1"]
                && call[4].hasPrefix("🔒")
        })
        #expect(session.udid == "VANISHING-1")
        #expect(session.reused)
        #expect(try RegistryStore.load(at: fixture.paths.registry).leases["REAPED-1"] == nil)
        try session.finish()
    }

    @Test
    func sessionRejectsMissingDeviceTypeIdentifierAndNeverCrossesDeviceTypesWithoutExplicitDevice() throws {
        let fixture = try Fixture()
        let json = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\
        {"udid":"NO-TYPE-IPHONE","name":"iPhone 17 Pro","state":"Booted","isAvailable":true},\
        {"udid":"READY-IPAD","name":"iPad Air 13-inch (M4)","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-ipad"}]}}
        """
        fixture.runner.setResponse(
            "xcrun simctl list -j devices",
            ProcessResult(status: 0, stdout: json, stderr: ""))

        var implicitRequest = fixture.request()
        implicitRequest.deviceName = nil
        let session = try fixture.manager().start(implicitRequest)

        #expect(session.udid == "SESSION-1")
        #expect(session.created)
        try session.finish()
    }
}
