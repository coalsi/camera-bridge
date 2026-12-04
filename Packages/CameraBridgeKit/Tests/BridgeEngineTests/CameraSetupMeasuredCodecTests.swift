import CameraAdapters
import Testing
@testable import BridgeEngine

/// A camera's ONVIF can name the wrong codec: a Jennov JM800S5 answered H.264 for both streams while its RTSP streams were H.265 (the
/// bridge measured "hevc"). The main stream keeps its codec, H.264 or H.265 (the owner's choice, 2026-12-03), so only the sub stream, the
/// one browsers play live, is planned from the codec the bridge really receives: the streams step of "Set up for Camera Bridge" (and
/// Optimize, which plans the same way) makes it H.264, and the check after the setup says when the camera still sends something else.
@MainActor @Suite struct CameraSetupMeasuredCodecTests {
    private func settings(_ encoding: String, width: Int, height: Int, fps: Double = 20, bitrate: Int = 3000, gov: Int = 40) -> CameraVideoEncoderSettings {
        CameraVideoEncoderSettings(token: "enc", name: "enc", encoding: encoding, resolution: CameraResolution(width: width, height: height),
                                   frameRate: fps, bitrate: bitrate, iFrameInterval: gov)
    }

    /// An H.265 main stream that is right otherwise is left alone, even on a camera that offers H.264; one that needs another keyframe
    /// interval keeps H.265 in the change, and its codec is not written.
    @Test func anH265MainStreamKeepsItsCodec() throws {
        let sizes = [CameraResolution(width: 3840, height: 2160)]
        let both = [CameraVideoEncoderOptions(encoding: "H264", resolutions: sizes), CameraVideoEncoderOptions(encoding: "H265", resolutions: sizes)]
        let right = settings("H265", width: 3840, height: 2160)
        let profile = CameraVideoProfile(id: "p", name: "p", settings: right, options: both)
        #expect(BridgeEngine.plannedEncoderFixes(main: right, mainProfile: profile, sub: nil, subProfile: nil, mainHasBFrames: false).isEmpty)

        let plans = BridgeEngine.plannedEncoderFixes(main: settings("H265", width: 3840, height: 2160, gov: 80), mainProfile: profile, sub: nil,
                                                     subProfile: nil, mainHasBFrames: false)
        let plan = try #require(plans.first)
        #expect(plans.count == 1 && !plan.isSub)
        #expect(plan.fixes == ["keyframeInterval"])
        #expect(plan.edit.desired.encoding == "H265")
        #expect(plan.edit.desired.iFrameInterval == 40)
        #expect(!plan.edit.rewriteCodec)
    }

    @Test func aSubStreamThatSaysH264ButSendsH265IsPlannedAsACodecChange() {
        let sub = settings("H264", width: 720, height: 480)
        let plans = BridgeEngine.plannedEncoderFixes(main: nil, mainProfile: nil, sub: sub, subProfile: nil, mainHasBFrames: false,
                                                     subMeasuredCodec: "HEVC")
        #expect(plans.count == 1)
        #expect(plans.first?.isSub == true)
        #expect(plans.first?.edit.desired.encoding == "H264")
        #expect(plans.first?.before.encoding == "H264", "what Restore writes back stays what the camera reported")
        #expect(plans.first?.edit.rewriteCodec == true, "the codec is written although the camera already names it")
    }

    @Test func aMeasuredH264OrNoMeasurementPlansAsBefore() {
        let sub = settings("H264", width: 720, height: 480)
        for measured in ["H264", nil] as [String?] {
            #expect(BridgeEngine.plannedEncoderFixes(main: nil, mainProfile: nil, sub: sub, subProfile: nil, mainHasBFrames: false,
                                                     subMeasuredCodec: measured).isEmpty, "\(measured ?? "not measured")")
        }
    }

    @Test func aCameraWithoutH264IsNotAskedForItBecauseOfTheMeasurement() {
        let options = [CameraVideoEncoderOptions(encoding: "H265", resolutions: [CameraResolution(width: 720, height: 480)])]
        let sub = settings("H265", width: 720, height: 480, gov: 80)
        let profile = CameraVideoProfile(id: "p", name: "p", settings: sub, options: options)
        let plans = BridgeEngine.plannedEncoderFixes(main: nil, mainProfile: nil, sub: sub, subProfile: profile, mainHasBFrames: false,
                                                     subMeasuredCodec: "HEVC")
        #expect(plans.count == 1, "only the keyframe interval changes")
        #expect(plans.first?.edit.desired.encoding == "H265")
        #expect(plans.first?.edit.rewriteCodec == false)
    }

    @Test func thePreviewShowsTheCodecTheCameraReallySends() {
        #expect(BridgeEngine.measuredCodecMismatch(reported: "H264", measured: "HEVC") == "H.265")
        #expect(BridgeEngine.measuredCodecMismatch(reported: "H.264", measured: "H264") == nil)
        #expect(BridgeEngine.measuredCodecMismatch(reported: "H264", measured: nil) == nil)
        #expect(BridgeEngine.measuredCodecMismatch(reported: "H265", measured: "HEVC") == nil)
        #expect(BridgeEngine.measuredCodecMismatch(reported: "H265", measured: "H264") == "H.264")
    }

    @Test func theCheckAfterTheSetupSaysWhenTheSubStreamStillSendsH265() {
        let main = settings("H264", width: 3840, height: 2160)
        let sub = settings("H264", width: 720, height: 480)
        let plans = BridgeEngine.plannedEncoderFixes(main: main, mainProfile: nil, sub: sub, subProfile: nil, mainHasBFrames: false,
                                                     subMeasuredCodec: "HEVC")
        #expect(plans.map(\.isSub) == [true], "the main stream keeps its codec")
        #expect(BridgeEngine.streamsStillWrong(planned: plans, measuredMain: "HEVC", measuredSub: "H264") == nil)
        #expect(BridgeEngine.streamsStillWrong(planned: plans, measuredMain: "HEVC", measuredSub: "HEVC")
            == "The camera says its sub stream is H.264 but still sends H.265.")
        #expect(BridgeEngine.streamsStillWrong(planned: plans, measuredMain: nil, measuredSub: nil) == nil, "nothing measured yet: not a failure")
    }

    @Test func theCheckIgnoresStreamsThatWereNotChanged() {
        let main = settings("H264", width: 3840, height: 2160, gov: 80)   // only the keyframe interval changes
        let plans = BridgeEngine.plannedEncoderFixes(main: main, mainProfile: nil, sub: nil, subProfile: nil, mainHasBFrames: false)
        #expect(plans.count == 1)
        #expect(BridgeEngine.streamsStillWrong(planned: plans, measuredMain: "H264", measuredSub: "HEVC") == nil)
    }
}

#if canImport(Darwin)
import BridgeSupport
import Foundation
import Synchronization

/// The same through the engine, against the loopback fake Hikvision of `CameraSetupEngineTests` changed to report H.264 streams with a
/// keyframe every 2 s and no smart codec (right by their own settings), while the bridge measures H.265 on the main stream, which the setup
/// leaves as it is, and on the sub stream until the setup writes it (`EngineTuning.measuredStreamFacts`).
@MainActor @Suite(.timeLimit(.minutes(1))) struct CameraSetupMeasuredCodecEngineTests {
    typealias FakeHikvision = CameraSetupEngineTests.FakeHikvision

    /// `subSendsH265`: whether the sub stream arrives as H.265 before the setup writes its settings (else always H.264); `takesTheCodec`:
    /// whether it arrives as H.264 once the setup has written them (else it stays H.265); `lateBy`: how many measurements after the write
    /// still show H.265 (a camera that switches a few seconds later); `subSize`: the measured sub stream's size (nil: not measured).
    private func fixture(subSendsH265: Bool = true, takesTheCodec: Bool = true, lateBy: Int = 0, subSize: (Int, Int)? = (640, 480),
                         wait: Duration = .seconds(1)) async throws -> (EngineFixture, FakeHikvision, CameraConfiguration) {
        let camera = try await FakeHikvision()
        let afterWrite = Mutex(0)
        var tuning = EngineTuning.testing
        tuning.interfaceAddresses = { [InterfaceAddress(interface: "en0", address: "192.0.2.10", prefixLength: 24)] }
        tuning.cameraSetupMeasureWait = wait
        tuning.measuredStreamFacts = { _ in
            let written = camera.puts.value.contains { $0.contains("/ISAPI/Streaming/channels/102") }
            let seen = written ? afterWrite.withLock { count in count += 1; return count } : 0
            let h264 = !subSendsH265 || (written && takesTheCodec && seen > lateBy)
            return (MeasuredStreamFacts(codec: "HEVC", width: 3840, height: 2160),
                    MeasuredStreamFacts(codec: h264 ? "H264" : "HEVC", width: subSize?.0, height: subSize?.1))
        }
        let fixture = try await EngineFixture(tuning: tuning, servesTime: false)
        camera.documents.update {
            $0["/ISAPI/Streaming/channels/101"] = Self.twoSecondKeyframes(FakeHikvision.channel("101", codec: "H.264", width: 3840, height: 2160, smart: false))
            $0["/ISAPI/Streaming/channels/102"] = Self.twoSecondKeyframes(FakeHikvision.channel("102", codec: "H.264", width: 640, height: 480, smart: false))
        }
        var configuration = CameraConfiguration(name: "Gate", kind: .camera, vendor: .hikvision,
                                                endpoint: CameraEndpoint(host: "127.0.0.1", httpPort: Int(camera.port), onvifPort: Int(camera.port)),
                                                username: "admin")
        configuration.isEnabled = false
        try await fixture.engine.addCamera(configuration, password: "pa55")
        return (fixture, camera, configuration)
    }

    /// The fake's channel at 20 fps with a keyframe every 2 s (`FakeHikvision.channel` has one every 2.5 s).
    private static func twoSecondKeyframes(_ document: String) -> String {
        document.replacingOccurrences(of: "<GovLength>50</GovLength>", with: "<GovLength>40</GovLength>")
    }

    private func wroteChannel(_ camera: FakeHikvision, _ id: String) -> Bool {
        camera.puts.value.contains { $0.contains("/ISAPI/Streaming/channels/\(id)") }
    }

    @Test func aSubStreamThatIsRightByItsSettingsButSendsH265IsChangedAndThePreviewSaysWhy() async throws {
        let (fixture, camera, configuration) = try await fixture()
        defer { camera.stop(); fixture.directory.remove() }

        let preview = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        let streams = try #require(preview.steps.first { $0.id == .streams })
        #expect(streams.status == .willChange)
        #expect(streams.changes.map(\.label) == ["Sub stream"], "the main stream keeps the H.265 it sends")
        #expect(streams.changes.first?.now.hasPrefix("H.265, 640×480") == true, "the codec it really sends")
        #expect(streams.changes.first?.after.hasPrefix("H.264, 640×480") == true)
        #expect(streams.detail?.contains("The camera says its sub stream is H.264, but it sends H.265.") == true)

        // The camera takes the setting and the bridge then receives H.264: done.
        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        let done = report.steps.first { $0.id == .streams }
        #expect(done?.status == .done, "\(String(describing: done?.status)) \(done?.detail ?? "") puts: \(camera.puts.value)")
        #expect(done?.detail?.contains("but it sends") != true, "the note about the camera before the change goes once it is changed")
        #expect(!report.mayNeedRecordingReEnabled, "the recordings' codec, the main stream's, did not change")
        #expect(wroteChannel(camera, "102"), "the codec is written although the camera already names it")
        #expect(!wroteChannel(camera, "101"), "the main stream is not written")
    }

    @Test func aCameraThatSwitchesAFewSecondsLaterIsDone() async throws {
        let (fixture, camera, configuration) = try await fixture(lateBy: 2, wait: .seconds(10))
        defer { camera.stop(); fixture.directory.remove() }

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(report.steps.first { $0.id == .streams }?.status == .done)
    }

    @Test func aMeasurementOfAnotherSizeIsNotTakenForTheStream() async throws {
        // A camera whose profiles are matched to the wrong stream (Dahua's addresses differ only in their query): the measurement is
        // 3840×2160 while the planned sub stream is 640×480, so it says nothing about that stream.
        let (fixture, camera, configuration) = try await fixture(takesTheCodec: false, subSize: (3840, 2160))
        defer { camera.stop(); fixture.directory.remove() }

        let preview = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        #expect(preview.steps.first { $0.id == .streams }?.status == .alreadyRight)
    }

    @Test func noCodecChangeMeansNoWait() async throws {
        // Only the sub stream's keyframe interval changes, and the main stream keeps the H.265 it sends: nothing is waited for, even with
        // a long wait.
        let (fixture, camera, configuration) = try await fixture(subSendsH265: false, wait: .seconds(30))
        defer { camera.stop(); fixture.directory.remove() }
        camera.documents.update {
            $0["/ISAPI/Streaming/channels/102"] = FakeHikvision.channel("102", codec: "H.264", width: 640, height: 480, smart: false)
        }
        let started = ContinuousClock.now
        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(report.steps.first { $0.id == .streams }?.status == .done)
    }

    @Test func aCameraThatStillSendsH265AfterTheSetupIsReportedNotDone() async throws {
        let (fixture, camera, configuration) = try await fixture(takesTheCodec: false)
        defer { camera.stop(); fixture.directory.remove() }

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        let streams = try #require(report.steps.first { $0.id == .streams })
        #expect(streams.status == .refused)
        #expect(streams.detail == "The camera says its sub stream is H.264 but still sends H.265.")
        let saved = fixture.engine.configurations.first { $0.id == configuration.id }?.setupState
        #expect(saved?.steps.first { $0.id == .streams }?.status == .refused, "the camera page shows it too")
        #expect(report.canRestore, "the old settings are kept for Restore")
        #expect(!report.mayNeedRecordingReEnabled, "the recordings' codec did not change")
    }

    /// A main stream that says H.264 and sends H.265, with a keyframe every 2.5 s: the setup changes the interval and leaves the codec, so
    /// the preview shows H.265 on both sides of the change, and the run waits for no codec.
    @Test func aMainStreamThatSaysH264ButSendsH265KeepsItsCodec() async throws {
        let (fixture, camera, configuration) = try await fixture(subSendsH265: false, wait: .seconds(30))
        defer { camera.stop(); fixture.directory.remove() }
        camera.documents.update {
            $0["/ISAPI/Streaming/channels/101"] = FakeHikvision.channel("101", codec: "H.264", width: 3840, height: 2160, smart: false)
        }

        let preview = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        let streams = try #require(preview.steps.first { $0.id == .streams })
        #expect(streams.changes.map(\.label) == ["Main stream"])
        let main = try #require(streams.changes.first)
        #expect(main.now.hasPrefix("H.265, 3840×2160"), "now: \(main.now)")
        #expect(main.after.hasPrefix("H.265, 3840×2160"), "the codec it sends stays: \(main.after)")
        #expect(main.after.contains("keyframe every 2 s"), "after: \(main.after)")
        #expect(streams.detail?.contains("The camera says its main stream is H.264, but it sends H.265.") == true)

        let started = ContinuousClock.now
        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(ContinuousClock.now - started < .seconds(10), "the kept codec is not waited for")
        #expect(report.steps.first { $0.id == .streams }?.status == .done)
        #expect(!report.mayNeedRecordingReEnabled)
        let written = camera.documents.value["/ISAPI/Streaming/channels/101"] ?? ""
        #expect(written.contains("<GovLength>40</GovLength>"), "\(written)")
        #expect(written.contains("<videoCodecType>H.264</videoCodecType>"), "only the interval is written: \(written)")
    }

    @Test func anH265MainStreamThatIsRightOtherwiseIsLeftAsItIs() async throws {
        let (fixture, camera, configuration) = try await fixture(subSendsH265: false)
        defer { camera.stop(); fixture.directory.remove() }
        camera.documents.update {
            $0["/ISAPI/Streaming/channels/101"] = Self.twoSecondKeyframes(FakeHikvision.channel("101", codec: "H.265", width: 3840, height: 2160, smart: false))
        }

        let preview = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        #expect(preview.steps.first { $0.id == .streams }?.status == .alreadyRight)
    }

    /// Through ONVIF (the Jennov's way): the Tapo fake's streams say H.264 and the bridge measures H.265 on both. The main stream keeps the
    /// H.265 it sends; the sub stream, right by its settings, has its encoder configuration written with H.264 although the camera already
    /// names it.
    @Test func throughONVIFTheSubStreamsCodecIsWrittenAlthoughTheCameraAlreadyNamesIt() async throws {
        var tuning = EngineTuning.testing
        tuning.measuredStreamFacts = { _ in (MeasuredStreamFacts(codec: "HEVC"), MeasuredStreamFacts(codec: "HEVC")) }
        tuning.cameraSetupMeasureWait = .seconds(1)
        let fixture = try await EngineFixture(tuning: tuning)
        let camera = try await CameraSetupJPEGProfileTests.FakeTapo()
        defer { camera.stop(); fixture.directory.remove() }
        camera.encoders.update { $0["001"]?.gov = 30 }   // a keyframe every 2 s at 15 fps: right by its settings
        var configuration = CameraConfiguration(name: "Patio", kind: .camera, vendor: .onvif,
                                                endpoint: CameraEndpoint(host: "127.0.0.1", httpPort: Int(camera.port), onvifPort: Int(camera.port)),
                                                username: "admin")
        configuration.mainStreamURL = URL(string: "rtsp://127.0.0.1:554/stream1")
        configuration.subStreamURL = URL(string: "rtsp://127.0.0.1:554/stream2")
        configuration.isEnabled = false
        try await fixture.engine.addCamera(configuration, password: "pa55")

        let preview = try await fixture.engine.cameraSetupPreview(cameraID: configuration.id)
        let streams = try #require(preview.steps.first { $0.id == .streams })
        #expect(!streams.changes.contains { $0.label == "Main stream" }, "the main stream keeps its codec")
        let sub = try #require(streams.changes.first { $0.label == "Sub stream" })
        #expect(sub.now.hasPrefix("H.265, 640×360"), "now: \(sub.now)")
        #expect(sub.after.hasPrefix("H.264, 640×360"), "after: \(sub.after)")

        let report = try await fixture.engine.applyCameraSetup(cameraID: configuration.id)
        #expect(camera.encoderWrites.value.contains("001"), "the sub stream's configuration is written")
        #expect(!camera.encoderWrites.value.contains("000"), "the main stream's is not")
        // The fake keeps sending what the measurement says (H.265): the setup says so instead of "done".
        let step = report.steps.first { $0.id == .streams }
        #expect(step?.status == .refused)
        #expect(step?.detail == "The camera says its sub stream is H.264 but still sends H.265.")
    }
}
#endif
