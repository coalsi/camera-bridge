#if canImport(Darwin)
import BridgeSupport
import CameraAdapters
import Foundation
import Synchronization
import TestSupport
import Testing
@testable import BridgeEngine

/// "Set up for Camera Bridge" through the engine, against a loopback fake Hikvision camera (never a real one): preview, one backup saved
/// before the first change, apply in order with read-back, idempotence, a refusal midway, restore, and folding in Clean picture.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CameraSetupEngineTests {
    /// The ISAPI documents of a camera that needs everything: another time zone, a time server on the internet, its own labels on, H.265
    /// with H.265+ and a long keyframe interval, UPnP and Hik-Connect on. `PUT` replaces a document; ONVIF is not answered.
    final class FakeHikvision: Sendable {
        static let ns = "xmlns=\"http://www.hikvision.com/ver20/XMLSchema\""
        static let originals: [String: String] = [
            "/ISAPI/System/time": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Time version=\"2.0\" \(ns)><timeMode>NTP</timeMode><localTime>2026-10-16T09:12:44+09:00</localTime><timeZone>CST-9:00:00</timeZone></Time>",
            "/ISAPI/System/time/ntpServers/1": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><NTPServer version=\"2.0\" \(ns)><id>1</id><addressingFormatType>hostname</addressingFormatType><hostName>time.windows.com</hostName><portNo>123</portNo><synchronizeInterval>1440</synchronizeInterval></NTPServer>",
            "/ISAPI/System/Network/capabilities": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><NetworkCap version=\"2.0\" \(ns)><isSupportUPnP>true</isSupportUPnP><isSupportEZVIZ>true</isSupportEZVIZ></NetworkCap>",
            "/ISAPI/System/Network/UPnP": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><UPnP version=\"2.0\" \(ns)><enabled>true</enabled><name>Gate</name></UPnP>",
            "/ISAPI/System/Network/EZVIZ": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><EZVIZ version=\"2.0\" \(ns)><enabled>true</enabled><registerStatus>true</registerStatus><verificationCode>QWERTY</verificationCode></EZVIZ>",
            "/ISAPI/System/Video/inputs/channels/1/overlays": "<?xml version=\"1.0\" encoding=\"UTF-8\"?><VideoOverlay version=\"2.0\" \(ns)><DateTimeOverlay><enabled>true</enabled><positionY>544</positionY></DateTimeOverlay><channelNameOverlay><enabled>true</enabled></channelNameOverlay></VideoOverlay>",
            "/ISAPI/Streaming/channels/101": channel("101", codec: "H.265", width: 3840, height: 2160, smart: true),
            "/ISAPI/Streaming/channels/102": channel("102", codec: "H.264", width: 640, height: 480, smart: false),
        ]

        static func channel(_ id: String, codec: String, width: Int, height: Int, smart: Bool) -> String {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><StreamingChannel version=\"2.0\" \(ns)><id>\(id)</id><Video><videoCodecType>\(codec)</videoCodecType>"
                + "<videoResolutionWidth>\(width)</videoResolutionWidth><videoResolutionHeight>\(height)</videoResolutionHeight><videoQualityControlType>CBR</videoQualityControlType>"
                + "<constantBitRate>4096</constantBitRate><maxFrameRate>2000</maxFrameRate><GovLength>50</GovLength><SmartCodec><enabled>\(smart)</enabled></SmartCodec></Video></StreamingChannel>"
        }

        let port: UInt16
        let documents = Box(FakeHikvision.originals)
        let refusePUT = Box<Set<String>>([])
        /// PUTs answered 403 with Hikvision's `lowPrivilege`: the account may not make that change (it signs in and reads).
        let forbidPUT = Box<Set<String>>([])
        /// PUTs taken with `statusCode` 7 ("Reboot Required"): the change applies when the camera restarts.
        let rebootRequired = Box<Set<String>>([])
        /// PUTs answered 401: the camera refuses the login for that change (its reads take it).
        let refuseLoginPUT = Box<Set<String>>([])
        /// PUTs never answered: the connection closes, as when the camera stops answering.
        let dropPUT = Box<Set<String>>([])
        /// A PUT to this path waits until `release` is set before it is answered (to hold a setup run or a restore at that change); `held`
        /// counts the PUTs that waited.
        let holdPUT = Box<String?>(nil)
        let release = Box(false)
        let held = Box(0)
        let puts = Box<[String]>([])
        private let listener: any TCPListener
        private let task = Mutex<Task<Void, Never>?>(nil)

        init() async throws {
            listener = try await PlatformNetworkTransport().listen(port: 0, loopbackOnly: true)
            port = listener.port
            let task = Task { [self] in
                for await connection in listener.connections { Task { await serve(connection) } }
            }
            self.task.withLock { $0 = task }
        }

        func stop() {
            listener.close()
            task.withLock { $0?.cancel() }
        }

        private static func status(_ code: Int, _ words: String, _ sub: String) -> String {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ResponseStatus version=\"2.0\" \(ns)><statusCode>\(code)</statusCode><statusString>\(words)</statusString><subStatusCode>\(sub)</subStatusCode></ResponseStatus>"
        }

        private func serve(_ connection: any TCPConnection) async {
            var parser = HTTPRequestParser(maxBodySize: 1 << 20)
            defer { connection.close() }
            while true {
                guard let data = try? await connection.receive(maximumLength: 65_536), let requests = try? parser.feed(data) else { return }
                for (head, body) in requests {
                    if head.method == "PUT", dropPUT.value.contains(head.path) {
                        puts.update { $0.append(head.path) }
                        return
                    }
                    if head.method == "PUT", head.path == holdPUT.value {
                        held.update { $0 += 1 }
                        while !release.value { try? await Task.sleep(for: .milliseconds(10)) }
                    }
                    let (status, text) = answer(head.method, head.path, String(decoding: body, as: UTF8.self))
                    let wire = HTTPSerializer.response(status: status, headers: HTTPHeaders([("Content-Type", "application/xml")]), body: Data(text.utf8))
                    guard (try? await connection.send(wire)) != nil else { return }
                }
            }
        }

        private func answer(_ method: String, _ path: String, _ body: String) -> (Int, String) {
            switch method {
            case "GET":
                guard let document = documents.value[path] else { return (404, Self.status(4, "Invalid Operation", "notSupport")) }
                return (200, document)
            case "PUT":
                puts.update { $0.append(path) }
                if path == CameraSetupEngineTests.rebootPath { return (200, Self.status(1, "OK", "ok")) }   // it restarts
                guard documents.value[path] != nil else { return (404, Self.status(4, "Invalid Operation", "notSupport")) }
                if refuseLoginPUT.value.contains(path) { return (401, "") }
                if refusePUT.value.contains(path) { return (403, Self.status(4, "Invalid Operation", "notSupport")) }
                if forbidPUT.value.contains(path) { return (403, Self.status(4, "Invalid Operation", "lowPrivilege")) }
                documents.update { $0[path] = body }
                if rebootRequired.value.contains(path) { return (200, Self.status(7, "Reboot Required", "rebootRequired")) }
                return (200, Self.status(1, "OK", "ok"))
            default:
                return (404, "")   // ONVIF's POSTs: this camera has no ONVIF user for the bridge
            }
        }
    }

    /// Where ISAPI restarts the camera.
    nonisolated static let rebootPath = "/ISAPI/System/reboot"

    private static let interfaces: @Sendable () -> [InterfaceAddress] = {
        [InterfaceAddress(interface: "lo0", address: "127.0.0.1", prefixLength: 8),
         InterfaceAddress(interface: "en0", address: "192.0.2.10", prefixLength: 24)]
    }

    private func fixture(servesTime: Bool = true) async throws -> (EngineFixture, FakeHikvision, CameraConfiguration) {
        var tuning = EngineTuning.testing
        tuning.interfaceAddresses = Self.interfaces
        let fixture = try await EngineFixture(tuning: tuning, servesTime: servesTime)
        let camera = try await FakeHikvision()
        var configuration = CameraConfiguration(name: "Gate", kind: .camera, vendor: .hikvision,
                                                endpoint: CameraEndpoint(host: "127.0.0.1", httpPort: Int(camera.port), onvifPort: Int(camera.port)),
                                                username: "admin")
        configuration.isEnabled = false   // no stream: only the settings are tried
        try await fixture.engine.addCamera(configuration, password: "pa55")
        return (fixture, camera, configuration)
    }

    private var bridgeZone: String? { PosixTimeZone.string(for: TimeZone.current.identifier) }

    private func stored(_ fixture: EngineFixture, _ id: UUID) -> CameraConfiguration? { fixture.engine.configurations.first { $0.id == id } }

    @Test func thePreviewReadsEveryStepAndChangesNothing() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }

        let report = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        let status = Dictionary(uniqueKeysWithValues: report.steps.map { ($0.id, $0.status) })
        #expect(report.steps.map(\.id) == CameraSetupStepID.allCases)
        if bridgeZone != nil { #expect(status[.timeZone] == .willChange) }
        #expect(status[.timeSource] == .willChange && status[.cleanPicture] == .willChange && status[.streams] == .willChange)
        #expect(status[.upnp] == .willChange && status[.cloud] == .willChange)
        let source = try #require(report.steps.first { $0.id == .timeSource })
        #expect(source.changes == [CameraSetupChange(label: "Time source", now: "NTP from time.windows.com", after: "NTP from the bridge (192.0.2.10)")])
        let streams = try #require(report.steps.first { $0.id == .streams })
        #expect(streams.changes.map(\.label) == ["Smart codec (H.264+ or H.265+)", "Main stream", "Sub stream"])
        #expect(streams.changes[1].now == "H.265, 3840×2160, 20 fps, 4.1 Mbit/s, keyframe every 2.5 s")
        #expect(streams.changes[1].after == "H.265, 3840×2160, 20 fps, 4.1 Mbit/s, keyframe every 2 s", "H.265 and full size kept, a keyframe every 2 s")
        #expect(camera.puts.value.isEmpty, "a preview never writes")
        #expect(!report.canRestore && stored(fixture, configuration.id)?.setupBackup == nil)
    }

    @Test func theSetupIsAppliedOnceThenChangesNothingAndIsRestoredExactly() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(report.stoppedAt == nil)
        let changed = report.steps.filter { $0.status == .done }.map(\.id)
        #expect(changed == (bridgeZone == nil ? [] : [.timeZone]) + [.timeSource, .cleanPicture, .streams, .upnp, .cloud])
        let documents = camera.documents.value
        #expect(documents["/ISAPI/System/time/ntpServers/1"]?.contains("<ipAddress>192.0.2.10</ipAddress>") == true)
        #expect(documents["/ISAPI/System/Network/UPnP"]?.contains("<enabled>false</enabled>") == true)
        #expect(documents["/ISAPI/System/Network/EZVIZ"]?.contains("<enabled>false</enabled>") == true)
        #expect(documents["/ISAPI/System/Video/inputs/channels/1/overlays"]?.contains("<enabled>true</enabled>") == false)
        #expect(documents["/ISAPI/Streaming/channels/101"]?.contains("<videoCodecType>H.265</videoCodecType>") == true, "the main stream keeps H.265")
        #expect(documents["/ISAPI/Streaming/channels/101"]?.contains("<GovLength>40</GovLength>") == true)
        #expect(documents["/ISAPI/Streaming/channels/101"]?.contains("<SmartCodec><enabled>false</enabled>") == true)

        // One backup, saved with the camera, nothing secret in it.
        let saved = try #require(stored(fixture, configuration.id))
        let backup = try #require(saved.setupBackup)
        #expect(backup.timeSource?.hostName == "time.windows.com" && backup.upnp?.enabled == true && backup.cloud?.enabled == true)
        #expect(backup.cleanPicture != nil && backup.streams?.mainEncoder?.encoding == "H265" && backup.streams?.mainSmartCodec == true)
        #expect(!String(decoding: try JSONEncoder().encode(backup), as: UTF8.self).contains("QWERTY"))
        #expect(saved.setupState?.isFinished == true && saved.setupState?.version == CameraSetupState.currentVersion)
        #expect(saved.cleanPictureBackup == nil)

        // Again: everything is right already, nothing is written, the original values stay saved.
        let writes = camera.puts.value.count
        let again = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(again.steps.allSatisfy { $0.status == .alreadyRight || $0.status == .notSupported || $0.status == .notOffered })
        #expect(camera.puts.value.count == writes)
        #expect(stored(fixture, configuration.id)?.setupBackup == backup)

        // Restore: every document as the camera had it, and the record is gone.
        let restored = try await fixture.engine.restoreCameraSetup(cameraID: configuration.id)
        #expect(restored.steps.allSatisfy { $0.status == .restored } && !restored.canRestore)
        let back = camera.documents.value
        for path in ["/ISAPI/System/Network/UPnP", "/ISAPI/System/Network/EZVIZ", "/ISAPI/System/Video/inputs/channels/1/overlays"] {
            #expect(back[path] == FakeHikvision.originals[path], "\(path) is back")
        }
        #expect(back["/ISAPI/System/time/ntpServers/1"]?.contains("<addressingFormatType>hostname</addressingFormatType>") == true)
        #expect(back["/ISAPI/Streaming/channels/101"]?.contains("<videoCodecType>H.265</videoCodecType>") == true)
        #expect(back["/ISAPI/Streaming/channels/101"]?.contains("<SmartCodec><enabled>true</enabled>") == true)
        if bridgeZone != nil { #expect(back["/ISAPI/System/time"]?.contains("<timeZone>CST-9:00:00</timeZone>") == true) }
        #expect(stored(fixture, configuration.id)?.setupBackup == nil && stored(fixture, configuration.id)?.setupState == nil)
    }

    @Test func aRefusalMidwayStopsTheRunAndRestoreUndoesWhatWasDone() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }
        camera.refusePUT.update { $0.insert("/ISAPI/System/Network/UPnP") }

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(report.stoppedAt == .upnp)
        let upnp = try #require(report.steps.first { $0.id == .upnp })
        #expect(upnp.status == .refused && upnp.detail == "Invalid Operation (notSupport)")
        #expect(report.steps.first { $0.id == .cloud }?.status == .notRun)
        #expect(report.steps.first { $0.id == .streams }?.status == .done, "the steps before it stay done")
        #expect(camera.documents.value["/ISAPI/System/Network/EZVIZ"] == FakeHikvision.originals["/ISAPI/System/Network/EZVIZ"], "the cloud is not touched")
        #expect(report.canRestore)

        let restored = try await fixture.engine.restoreCameraSetup(cameraID: configuration.id)
        #expect(restored.steps.allSatisfy { $0.status == .restored })
        #expect(camera.documents.value["/ISAPI/System/Video/inputs/channels/1/overlays"] == FakeHikvision.originals["/ISAPI/System/Video/inputs/channels/1/overlays"])
        #expect(stored(fixture, configuration.id)?.setupBackup == nil)
    }

    /// Review Oct 31 (adapters F5): Restore went on after the camera refused the login, one failed login per step: about seven in a few
    /// seconds, the default Hikvision threshold that locks every login (RTSP included) for 30 minutes. It stops at the first, as a run does.
    @Test func aRestoreStopsAtTheFirstRefusedLogin() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }
        _ = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        // The password was changed on the camera since: every change is refused the login.
        camera.refuseLoginPUT.set(Set(FakeHikvision.originals.keys))
        let before = camera.puts.value.count
        let restored = try await fixture.engine.restoreCameraSetup(cameraID: configuration.id)
        let refused = restored.steps.filter { $0.status == .refused }
        #expect(refused.count == 1 && refused.first?.detail == BridgeEngine.refusedLogin, "\(restored.steps.map { "\($0.id) \($0.status)" })")
        let notRun = restored.steps.filter { $0.status == .notRun }
        #expect(notRun.count == restored.steps.count - 1 && notRun.allSatisfy { $0.detail?.contains("refused the login") == true })
        #expect(Set(camera.puts.value.dropFirst(before)).count == 1, "only the first change was tried: \(camera.puts.value.dropFirst(before))")
        #expect(restored.canRestore, "everything is still saved to put back")
    }

    /// A Hikvision step answered 403 (`lowPrivilege`) is a change the account may not make, not a refused login: the step says to use an
    /// administrator account and the steps after it still run.
    @Test func aHikvisionStepTheAccountMayNotChangeStopsNothing() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }
        camera.forbidPUT.update { $0.insert("/ISAPI/System/Network/UPnP") }

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(report.stoppedAt == nil)
        let upnp = try #require(report.steps.first { $0.id == .upnp })
        #expect(upnp.status == .refused && upnp.detail == CameraAdapterError.notPermittedReason)
        #expect(report.steps.first { $0.id == .cloud }?.status == .done, "the step after it still ran")
    }

    /// A camera that takes a change "after it restarts" (ISAPI `statusCode` 7) is never restarted by the setup: the step says so, and "Restart
    /// the camera now" is offered. Only `restartCamera(id:)` restarts it, once, through ISAPI (a Hikvision's ONVIF users are a list of their
    /// own); then nothing waits for a restart: pressed again, or for a camera that needs none, it is refused without a request.
    @Test func theButtonRestartsOnlyWhenPressed() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }
        let id = configuration.id
        let restarts = { camera.puts.value.filter { $0 == Self.rebootPath }.count }
        await #expect(throws: CameraRestartNotNeeded.self) { try await fixture.engine.restartCamera(id: id) }
        #expect(camera.puts.value.isEmpty, "a camera that needs no restart is not asked anything")

        camera.rebootRequired.update { $0.insert("/ISAPI/System/Network/UPnP") }
        let report = try await fixture.engine.applyCameraSetup(cameraID: id)
        let upnp = try #require(report.steps.first { $0.id == .upnp })
        #expect(upnp.status == .done && upnp.needsRestart)
        #expect(restarts() == 0, "the setup never restarts the camera")
        #expect(BridgeEngine.offersCameraRestart(try #require(stored(fixture, id))))

        try await fixture.engine.restartCamera(id: id)
        #expect(restarts() == 1)
        let after = try #require(stored(fixture, id))
        #expect(!BridgeEngine.offersCameraRestart(after), "it restarted: nothing waits for it")
        #expect(after.setupState?.steps.first { $0.id == .upnp }?.status == .done, "what the setup did stays")
        await #expect(throws: CameraRestartNotNeeded.self) { try await fixture.engine.restartCamera(id: id) }
        #expect(restarts() == 1, "pressed once, restarted once")
        await #expect(throws: EngineError.unknownCamera) { try await fixture.engine.restartCamera(id: UUID()) }
    }

    @Test func cleanPictureFromItsSwitchIsFoldedIntoTheOneBackup() async throws {
        let (fixture, camera, configuration) = try await fixture(servesTime: false)
        defer { camera.stop(); fixture.directory.remove() }
        #expect(try await fixture.engine.setCleanPicture(cameraID: configuration.id, clean: true).succeeded)
        let switchBackup = try #require(stored(fixture, configuration.id)?.cleanPictureBackup)

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(report.steps.first { $0.id == .cleanPicture }?.status == .alreadyRight)
        #expect(report.steps.first { $0.id == .timeSource }?.status == .notOffered, "the Mac app does not serve time")
        #expect(stored(fixture, configuration.id)?.setupBackup?.cleanPicture == switchBackup)
        #expect(stored(fixture, configuration.id)?.cleanPictureBackup == nil)

        // The Clean picture switch still turns it back, from the setup's backup.
        #expect(try await fixture.engine.setCleanPicture(cameraID: configuration.id, clean: false).succeeded)
        #expect(camera.documents.value["/ISAPI/System/Video/inputs/channels/1/overlays"] == FakeHikvision.originals["/ISAPI/System/Video/inputs/channels/1/overlays"])
        #expect(stored(fixture, configuration.id)?.setupBackup?.cleanPicture == nil)
    }

    @Test func camerasTheSetupCannotReachAreRefusedPlainly() async throws {
        let fixture = try await EngineFixture()
        defer { fixture.directory.remove() }
        let demo = EngineFixture.demoCamera()
        try await fixture.engine.addCamera(demo, password: nil)
        await #expect(throws: EngineError.self) { try await fixture.engine.cameraSetupPreview(cameraID: demo.id) }
        await #expect(throws: EngineError.unknownCamera) { try await fixture.engine.applyCameraSetup(cameraID: UUID()) }
        await #expect(throws: EngineError.self) { try await fixture.engine.restoreCameraSetup(cameraID: demo.id) }
    }

    // MARK: Pure pieces

    @Test func theTimeServerIsTheBridgesAddressOnTheCamerasNetwork() {
        let interfaces = [InterfaceAddress(interface: "lo0", address: "127.0.0.1", prefixLength: 8),
                          InterfaceAddress(interface: "utun3", address: "10.8.0.2", prefixLength: 24),
                          InterfaceAddress(interface: "en0", address: "192.0.2.10", prefixLength: 24),
                          InterfaceAddress(interface: "en1", address: "198.51.100.7", prefixLength: 24),
                          InterfaceAddress(interface: "en0", address: "fe80::1", prefixLength: 64)]
        #expect(BridgeEngine.timeServerAddress(cameraHost: "198.51.100.40", interfaces: interfaces) == "198.51.100.7")
        #expect(BridgeEngine.timeServerAddress(cameraHost: "192.0.2.77", interfaces: interfaces) == "192.0.2.10")
        #expect(BridgeEngine.timeServerAddress(cameraHost: "camera.local", interfaces: interfaces) == "192.0.2.10")
        #expect(BridgeEngine.timeServerAddress(cameraHost: "192.0.2.77", interfaces: [interfaces[0]]) == nil)
    }

    @Test func theOldestValueOfEachStepWinsInTheBackup() {
        let created = Date(timeIntervalSince1970: 1_000)
        var existing = CameraSetupBackup(version: 1, created: created)
        existing.upnp = CameraFeatureBackup(path: "/ISAPI/System/Network/UPnP", enabled: true)
        var fresh = CameraSetupBackup(version: 1, created: Date())
        fresh.upnp = CameraFeatureBackup(path: "/ISAPI/System/Network/UPnP", enabled: false)
        fresh.cloud = CameraFeatureBackup(path: "/ISAPI/System/Network/EZVIZ", enabled: true)
        fresh.streams = CameraStreamsBackup(mainEncoder: CameraVideoEncoderSettings(token: "", name: "", encoding: "H264", iFrameInterval: 40))
        let original = CameraVideoEncoderSettings(token: "", name: "", encoding: "H265", iFrameInterval: 100)
        var optimization = HomeKitOptimizationSnapshot()
        optimization.mainEncoder = original
        let clean = CleanPictureBackup(method: .hikvisionISAPI, document: "<VideoOverlay/>")
        let readings: [CameraSetupStepID: CameraSetupReading] = [.upnp: .init(state: .willChange), .cloud: .init(state: .alreadyRight),
                                                                .streams: .init(state: .willChange)]

        let merged = BridgeEngine.mergedSetupBackup(existing: existing, fresh: fresh, readings: readings, cleanPicture: clean, optimization: optimization)
        #expect(merged.upnp?.enabled == true, "an earlier run's value is the original")
        #expect(merged.cloud == nil, "nothing to keep for a step that changes nothing")
        #expect(merged.streams?.mainEncoder == original, "Optimize's undo holds the camera's own settings")
        #expect(merged.cleanPicture == clean && merged.created == created)
    }

    /// A Reolink time-zone backup from a build before 2026-10-18 kept only the daylight-saving switch (`value`, no `reolinkTime`), which is
    /// all that build changed: the camera's offset and rule are still its own. The run now writes the offset and the whole rule, so the old
    /// backup gets the camera's `timeZone` and `Dst` as read now, with the old switch as `Dst.enable`: Restore puts the camera's own back.
    @Test func anOldReolinkTimeZoneBackupGetsTheZoneAndRuleTheCameraHasNow() {
        let created = Date(timeIntervalSince1970: 1_000)
        let now: [String: Int] = ["timeZone": 28_800, "Dst.enable": 0, "Dst.startMon": 3, "Dst.startWeek": 2, "Dst.startWeekday": 0, "Dst.startHour": 2,
                                  "Dst.endMon": 11, "Dst.endWeek": 1, "Dst.endWeekday": 0, "Dst.endHour": 2, "Dst.offset": 1]
        let fresh = CameraSetupBackup(version: 1, created: Date(), timeZone: CameraTimeZoneBackup(method: .reolinkAPI, value: "0", reolinkTime: now))
        let readings: [CameraSetupStepID: CameraSetupReading] = [.timeZone: .init(state: .willChange)]
        let old = CameraSetupBackup(version: 1, created: created, timeZone: CameraTimeZoneBackup(method: .reolinkAPI, value: "1"))

        let merged = BridgeEngine.mergedSetupBackup(existing: old, fresh: fresh, readings: readings, cleanPicture: nil, optimization: nil)
        var expected = now
        expected["Dst.enable"] = 1   // the switch as the old build found it
        #expect(merged.timeZone == CameraTimeZoneBackup(method: .reolinkAPI, value: "1", reolinkTime: expected))
        #expect(merged.created == created)

        let kept = CameraSetupBackup(version: 1, created: created, timeZone: CameraTimeZoneBackup(method: .reolinkAPI, value: "1", reolinkTime: ["timeZone": 0]))
        #expect(BridgeEngine.mergedSetupBackup(existing: kept, fresh: fresh, readings: readings, cleanPicture: nil, optimization: nil).timeZone
                == kept.timeZone, "a backup with the zone keeps its own")
        let onvif = CameraSetupBackup(version: 1, created: created, timeZone: CameraTimeZoneBackup(method: .onvifMinimal, value: "PST8PDT", daylightSavings: true))
        #expect(BridgeEngine.mergedSetupBackup(existing: onvif, fresh: fresh, readings: readings, cleanPicture: nil, optimization: nil).timeZone
                == onvif.timeZone, "another way's backup is left as it is")
    }

    /// A Reolink time-source backup an earlier build saved through ONVIF that names no server (the camera took it from DHCP, as ONVIF read
    /// it) gets the camera's own server, port and interval as `GetNtp` reads them now, when the run changes them (so they are not the
    /// bridge's): Restore can then put them back. One that names a server keeps its own.
    @Test func anONVIFTimeSourceBackupWithoutAServerGetsTheCamerasOwn() {
        let created = Date(timeIntervalSince1970: 1_000)
        let fresh = CameraSetupBackup(version: 1, created: Date(),
                                      timeSource: CameraTimeSourceBackup(method: .reolinkAPI, mode: "NTP", hostName: "time.example", port: "124", interval: 60))
        let readings: [CameraSetupStepID: CameraSetupReading] = [.timeSource: .init(state: .willChange)]
        let fromDHCP = CameraSetupBackup(version: 1, created: created,
                                         timeSource: CameraTimeSourceBackup(method: .onvifMinimal, mode: "NTP", fromDHCP: true, servers: []))
        let merged = BridgeEngine.mergedSetupBackup(existing: fromDHCP, fresh: fresh, readings: readings, cleanPicture: nil, optimization: nil)
        #expect(merged.timeSource == CameraTimeSourceBackup(method: .onvifMinimal, mode: "NTP", hostName: "time.example", port: "124", fromDHCP: true,
                                                            servers: [], interval: 60))

        let alreadyRight: [CameraSetupStepID: CameraSetupReading] = [.timeSource: .init(state: .alreadyRight)]
        #expect(BridgeEngine.mergedSetupBackup(existing: fromDHCP, fresh: fresh, readings: alreadyRight, cleanPicture: nil, optimization: nil).timeSource
                == fromDHCP.timeSource, "a camera that asks the bridge now: its server is the bridge's")
        let named = CameraSetupBackup(version: 1, created: created,
                                      timeSource: CameraTimeSourceBackup(method: .onvifMinimal, mode: "NTP", fromDHCP: false, servers: ["pool.ntp.org"]))
        #expect(BridgeEngine.mergedSetupBackup(existing: named, fresh: fresh, readings: readings, cleanPicture: nil, optimization: nil).timeSource
                == named.timeSource)
    }
}
#endif
