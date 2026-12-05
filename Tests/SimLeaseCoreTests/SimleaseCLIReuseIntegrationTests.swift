import Darwin
import Foundation
@testable import SimLeaseCore
import Testing

extension SimleaseCLIIntegrationTests {
    @Test
    func runReusesAvailableSimulatorByDefaultAndLeavesItWarm() throws {
        let fixture = try Fixture()
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\
        {"udid":"WARM-UDID","name":"iPhone 17 Pro","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-17"}]}}
        """
        let result = try fixture.run(fakeDevicesJSON: devices)

        #expect(result.status == 0)
        let childLines = try String(contentsOf: fixture.childLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(childLines.count == 4)
        #expect(childLines[0] == "WARM-UDID")
        #expect(childLines[1] == "WARM-UDID")
        #expect(!childLines[2].isEmpty)
        #expect(result.stderr.contains("Reusing iPhone 17 Pro"))
        #expect(result.stderr.contains("Released iPhone 17 Pro"))

        let calls = try String(contentsOf: fixture.fakeLog, encoding: .utf8)
        #expect(!calls.contains("simctl create"))
        #expect(!calls.contains("simctl shutdown WARM-UDID"))
        #expect(!calls.contains("simctl delete WARM-UDID"))
        #expect(calls.contains("simctl rename WARM-UDID iPhone 17 Pro"))
        #expect(try RegistryStore.load(
            at: fixture.stateDirectory.appendingPathComponent("registry.json")).leases.isEmpty)
    }

    @Test
    func runWithFreshFlagCreatesDisposableSimulatorEvenWhenAvailableExists() throws {
        let fixture = try Fixture()
        let devices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\
        {"udid":"WARM-UDID","name":"iPhone 17 Pro","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-17"}]}}
        """
        let result = try fixture.run(extraArguments: ["--fresh"], fakeDevicesJSON: devices)

        #expect(result.status == 0)
        let childLines = try String(contentsOf: fixture.childLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(childLines[0] == "FAKE-SESSION-UDID")
        #expect(result.stderr.contains("Created private iPhone 17 Pro"))
        #expect(result.stderr.contains("Deleted private iPhone 17 Pro"))

        let calls = try String(contentsOf: fixture.fakeLog, encoding: .utf8)
        #expect(calls.contains("simctl create"))
        #expect(calls.contains("simctl delete FAKE-SESSION-UDID"))
    }

    @Test
    func sigkillOnReusedSessionKeepsDeviceLockedUntilSurvivingChildExits() throws {
        let fixture = try Fixture()
        let warmDevices = """
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[\
        {"udid":"WARM-UDID","name":"iPhone 17 Pro","state":"Booted","isAvailable":true,\
        "deviceTypeIdentifier":"dt-17"}]}}
        """
        let singleProcessScript = """
        #!/bin/sh
        set -eu
        printf '%s\\n' "$$" > "$SIMLEASE_CHILD_PID"
        : > "$SIMLEASE_CHILD_LOG"
        exec sleep 60
        """
        let process = try fixture.startLongRunning(
            fakeDevicesJSON: warmDevices,
            script: singleProcessScript)
        var survivingChildPID: Int32?
        defer {
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            if let pid = survivingChildPID { _ = Darwin.kill(pid, SIGKILL) }
        }

        let readyDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: fixture.childLog.path), Date() < readyDeadline {
            usleep(20_000)
        }
        #expect(FileManager.default.fileExists(atPath: fixture.childLog.path))
        let pidText = try String(contentsOf: fixture.childPID, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try #require(Int32(pidText))
        survivingChildPID = childPID

        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()

        let gcWhileAlive = try fixture.runGC(fakeDevicesJSON: warmDevices)
        #expect(gcWhileAlive.status == 0)
        #expect(gcWhileAlive.stderr.contains("freed 0 leases"))
        let secondRun = try fixture.run(fakeDevicesJSON: warmDevices)
        #expect(secondRun.status == 0)
        let secondChildLines = try String(contentsOf: fixture.childLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(secondChildLines.first == "FAKE-SESSION-UDID")

        _ = Darwin.kill(childPID, SIGKILL)
        survivingChildPID = nil
        let exitDeadline = Date().addingTimeInterval(5)
        while Darwin.kill(childPID, 0) == 0, Date() < exitDeadline {
            usleep(20_000)
        }

        let gcAfterExit = try fixture.runGC(fakeDevicesJSON: warmDevices)
        #expect(gcAfterExit.status == 0)
        #expect(gcAfterExit.stderr.contains("freed 1 lease"))
        let calls = try String(contentsOf: fixture.fakeLog, encoding: .utf8)
        #expect(calls.contains("simctl rename WARM-UDID iPhone 17 Pro"))
        #expect(!calls.contains("simctl delete WARM-UDID"))
    }
}
