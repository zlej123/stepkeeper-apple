import Testing
import Foundation
@testable import stepkipper

@Suite(.serialized)
@MainActor
struct AppModelTests {
    private func makeModel(root: URL, linkMode: Bool = false, key: String? = "test-key",
                           serverURL: String? = "http://stub.local:8787") -> AppModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppModelStub.self]
        let session = URLSession(configuration: config)
        let keychain = InMemorySecretStore(key)
        let defaults = UserDefaults(suiteName: "stepkipper.tests.appmodel")!
        defaults.removePersistentDomain(forName: "stepkipper.tests.appmodel")
        Settings.registerDefaults(defaults)
        if let serverURL {
            defaults.set(serverURL, forKey: Settings.serverURLKey)
        } else {
            defaults.set("", forKey: Settings.serverURLKey)
        }
        defaults.set(linkMode, forKey: Settings.linkModeKey)
        return AppModel(
            keychain: keychain,
            documentStore: DocumentStore(root: root),
            defaults: defaults,
            makeAPI: { StepkipperAPI(baseURL: $0, session: session) },
            makeGeminiAPI: { GeminiAPI(session: session, retryDelays: []) })
    }

    @Test func detectsRecipeProfileFromTitle() {
        #expect(AppModel.detectProfile(title: "돼지고기 김치볶음 레시피 - YouTube") == "recipe")
        #expect(AppModel.detectProfile(title: "Easy pasta cooking guide") == "recipe")
        #expect(AppModel.detectProfile(title: "요리 초보 탈출") == "recipe")
        #expect(AppModel.detectProfile(title: "선반 조립 하우투") == "generic")
    }

    @Test func performAnalysisLinkModeSavesDocument() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // linkMode: true — Task 11이 캡처 분기를 추가해도 이 테스트는 링크 경로를 검증한다
        let model = makeModel(root: root, linkMode: true)
        let fixture = try Bundle.fixtureData("analyze-response")
        AppModelStub.shared.handler = { _ in (200, fixture) }
        defer { AppModelStub.shared.handler = nil }

        await model.performAnalysis(videoId: "dQw4w9WgXcQ", duration: 90)

        guard case .done(let meta) = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
        let doc = model.document(id: meta.id)
        #expect(doc != nil)
        #expect(doc!.markdown.contains("▶ [영상 0:30에서 직접 확인](https://youtu.be/dQw4w9WgXcQ?t=30)"))
        #expect(doc!.picks.isEmpty)                    // 링크 모드: 픽 없음
        #expect(model.documents().count == 1)
    }

    @Test func performAnalysisMapsErrorToFailedStage() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        AppModelStub.shared.handler = { _ in (429, Data(#"{"detail": "quota"}"#.utf8)) }
        defer { AppModelStub.shared.handler = nil }

        await model.performAnalysis(videoId: "dQw4w9WgXcQ", duration: 90)

        guard case .failed(let message) = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
        #expect(message.contains("한도"))
        #expect(message.recovery == .retryAnalysis)
    }

    /// v1.3: 서버 URL이 비면 StepkipperAPI(서버)가 아니라 GeminiAPI(직접)로 라우팅된다.
    /// 핸들러 내부 #expect 금지(v1 교훈) — 요청을 캡처만 하고, 단언은 테스트 본문에서 한다.
    @Test func emptyServerURLRoutesToDirectGemini() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root, linkMode: true, serverURL: nil)   // 빈 URL → 직접
        let analysisText: [String: Any] = [
            "title": "직접", "summary": "s", "category": "c", "materials": [],
            "steps": [["id": 1, "summary": "a", "detail": "b",
                       "t_start": "0:05", "t_end": "0:20"]],
            "visual_guides": [],
        ]
        let envelope: [String: Any] = ["candidates": [["content": ["parts": [
            ["text": String(data: try JSONSerialization.data(withJSONObject: analysisText),
                            encoding: .utf8)!]]]]]]
        // GeminiAPITests(T1)와 동일 적응: 비Sendable [String: Any]를 @Sendable 핸들러 클로저 밖에서
        // Data로 미리 직렬화해 Sendable 값만 캡처(Swift 6 엄격 동시성이 강제, 동작은 동일).
        let envelopeData = try JSONSerialization.data(withJSONObject: envelope)
        AppModelStub.shared.handler = { _ in (200, envelopeData) }
        defer { AppModelStub.shared.handler = nil }

        await model.performAnalysis(videoId: "dQw4w9WgXcQ", duration: 90)

        guard case .done = model.stage else { Issue.record("stage=\(model.stage)"); return }
        // 직접 모드 증명: 요청이 서버가 아니라 Gemini 호스트로 갔다.
        #expect(AppModelStub.shared.capturedRequest?.url?.host == "generativelanguage.googleapis.com")
    }

    @Test func startRejectsInvalidURLWithoutTouchingPlayer() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        await model.start(urlString: "https://example.com/not-youtube")
        guard case .failed(let message) = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
        #expect(message.contains("유튜브"))
        #expect(message.recovery == .closeOnly)

        let failureStage = model.stage
        await model.retry()
        #expect(model.stage == failureStage)
    }

    @Test func startInvalidatesInFlightFlowState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root)
        let fixture = try Bundle.fixtureData("analyze-response")
        let envelope = try JSONDecoder().decode(AnalyzeEnvelope.self, from: fixture)
        model.pendingResult = AnalyzeResult(videoId: envelope.videoId,
                                            analysis: envelope.analysis, rawAnalysis: fixture)
        model.captures = [GuideCapture(guide: envelope.analysis.visualGuides[0], candidates: [])]

        await model.start(urlString: "not-a-youtube-url")   // 유효성 실패해도 무효화는 선행돼야 한다

        #expect(model.captures.isEmpty)
        #expect(model.pendingResult == nil)
    }

    @Test func startingNewURLClearsPreviousProfileOverrideBeforeOtherValidation() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root, key: nil)
        model.detectedProfile = "generic"
        model.profileOverride = "recipe"

        // 유효한 새 URL이지만 키가 없는 경로. 플레이어 진입 전 실패하더라도 영상 단위 선택은
        // 이미 초기화돼야, 이후 키를 추가하고 재시도할 때 이전 영상의 선택이 새 영상에 새지 않는다.
        await model.start(urlString: "https://youtu.be/dQw4w9WgXcQ")

        #expect(model.profileOverride == nil)
        #expect(model.profile == "generic")
        guard case .failed = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
    }

    @Test func retryPreservesProfileOverrideForTheSameVideo() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = makeModel(root: root, key: nil)

        await model.start(urlString: "https://youtu.be/dQw4w9WgXcQ")
        model.profileOverride = "recipe"
        await model.retry()

        #expect(model.profileOverride == "recipe")
        #expect(model.profile == "recipe")
        guard case .failed = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
    }

    @Test func configurationFailuresOfferSettingsAndRetry() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let noKey = makeModel(root: root, key: nil)
        await noKey.start(urlString: "https://youtu.be/dQw4w9WgXcQ")
        guard case .failed(let keyFailure) = noKey.stage else {
            Issue.record("stage=\(noKey.stage)"); return
        }
        #expect(keyFailure.recovery == .settingsAndRetry)
        #expect(keyFailure.recovery.showsSettings)
        #expect(keyFailure.recovery.showsRetry)

        let badServer = makeModel(root: root, serverURL: "not a URL")
        await badServer.performAnalysis(videoId: "dQw4w9WgXcQ", duration: 90)
        guard case .failed(let serverFailure) = badServer.stage else {
            Issue.record("stage=\(badServer.stage)"); return
        }
        #expect(serverFailure.recovery == .settingsAndRetry)
    }

    /// 모델이 같은 guide id를 두 번 주면 예전 defaultPicks()가 uniqueKeysWithValues로 트랩해,
    /// 분석·캡처를 다 마친 뒤 픽커 진입에서 앱이 죽었다 (코어 contract.py가 실측한 계약 위반).
    @Test func duplicateGuideIDsDoNotCrashTheDefaultPicks() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("appmodel-dup-\(UUID().uuidString)")
        let model = makeModel(root: root)
        let guide = VisualGuide(
            id: "vg-1", stepId: 1, sourcePhrase: "s", phrase: "p", type: "state",
            whatToShow: "w", bestVisualTimestamp: 10, guideText: "g", importance: 0.5)
        model.captures = [
            GuideCapture(guide: guide, candidates: [
                CaptureCandidate(slot: "center", time: 10, jpeg: Data([0xFF]))]),
            GuideCapture(guide: guide, candidates: [
                CaptureCandidate(slot: "center", time: 10, jpeg: nil)]),
        ]
        let picks = model.defaultPicks()
        #expect(picks.count == 1)
        #expect(picks["vg-1"] == "center")      // 첫 항목이 남는다
    }

    /// 세대 가드는 늦게 온 결과를 무시할 뿐 요청을 멈추지 못했다 — reset()은 플로우 Task를
    /// 취소해 진행 중인 Gemini 요청·캡처 await를 협조적으로 끊는다.
    @Test func resetCancelsTheFlowTask() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("appmodel-cancel-\(UUID().uuidString)")
        let model = makeModel(root: root)
        await model.finishPicking(picks: [:])           // 공개 진입점 → 소유 Task 생성
        #expect(model.flowTask != nil)
        #expect(model.flowTask?.isCancelled == false)
        model.reset()
        #expect(model.flowTask?.isCancelled == true)
    }

    @Test func APIAndPlayerErrorsMapToTheIntendedRecovery() {
        #expect(AppModel.flowFailure(for: StepkipperAPIError.invalidKey).recovery
                == .settingsAndRetry)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.geminiPermission).recovery
                == .settingsAndRetry)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.network("offline")).recovery
                == .settingsAndRetry)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.geminiNetwork("offline")).recovery
                == .retryAnalysis)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.rateLimited).recovery
                == .retryAnalysis)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.modelFailure("bad output")).recovery
                == .retryAnalysis)
        #expect(AppModel.flowFailure(for: PlayerError.metadataTimeout).recovery
                == .retryAnalysis)
        #expect(AppModel.flowFailure(for: StepkipperAPIError.geminiTimeout).recovery
                == .retryAnalysis)
    }

    /// 실기기에서 화면이 잠기면 앱이 서스펜드되고 Gemini 연결이 끊긴다. 그 실패를 "인터넷 연결을
    /// 확인하세요"로 보여주면 사용자는 원인을 알 수 없다 — 백그라운드에 다녀온 뒤의 연결 실패·시간
    /// 초과는 중단이 원인이라고 말한다. 키 오류처럼 서스펜드와 무관한 실패는 덮어쓰지 않는다.
    @Test func backgroundInterruptionExplainsConnectionFailures() {
        let cut = String(localized: "Analysis was cut off when the screen locked or the app went to the background — keep this screen open and try again")
        for error: StepkipperAPIError in [.geminiNetwork("reset"), .geminiTimeout, .network("x")] {
            let failure = AppModel.flowFailure(for: error, interrupted: true)
            #expect(failure.message == cut, "\(error)")
            #expect(failure.recovery == .retryAnalysis)
        }
        let key = AppModel.flowFailure(for: StepkipperAPIError.invalidKey, interrupted: true)
        #expect(key.recovery == .settingsAndRetry)
        #expect(key.message != cut)
        // 중단이 없었으면 원래 문구 그대로
        #expect(AppModel.flowFailure(for: StepkipperAPIError.geminiNetwork("x")).message != cut)
    }

    @Test func longRunningStagesAreTheWaitingOnes() {
        #expect(FlowStage.analyzing(duration: 10).isLongRunning)
        #expect(FlowStage.capturing(current: 1, total: 3).isLongRunning)
        #expect(FlowStage.autoPicking.isLongRunning)
        #expect(FlowStage.building.isLongRunning)
        #expect(!FlowStage.idle.isLongRunning)
        #expect(!FlowStage.loadingPlayer.isLongRunning)
        #expect(!FlowStage.readyToAnalyze(duration: 10, title: "t").isLongRunning)
        #expect(!FlowStage.picking.isLongRunning)
    }

    @Test func backgroundIsOnlyRecordedWhileWaiting() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("appmodel-bg-\(UUID().uuidString)")
        let model = makeModel(root: root)
        model.noteEnteredBackground()
        #expect(!model.wentToBackgroundDuringRun)          // idle — 기록 안 함
        model.stage = .analyzing(duration: 30)
        model.noteEnteredBackground()
        #expect(model.wentToBackgroundDuringRun)
    }

    @Test func saveFailureRetriesOnlyThePreservedBuildPayload() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stepkipper-appmodel-build-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // root 자리에 파일을 만들어 DocumentStore의 폴더 생성을 의도적으로 실패시킨다.
        try Data("block directory creation".utf8).write(to: root)
        let model = makeModel(root: root, linkMode: true)
        let fixture = try Bundle.fixtureData("analyze-response")
        let expected = try JSONDecoder().decode(AnalyzeEnvelope.self, from: fixture)
        AppModelStub.shared.handler = { _ in (200, fixture) }
        defer { AppModelStub.shared.handler = nil }

        await model.performAnalysis(videoId: "dQw4w9WgXcQ", duration: 90)

        guard case .failed(let failure) = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
        #expect(failure.recovery == .retryBuild)

        // 네트워크 재호출이라면 실패하게 바꾼 뒤 저장소만 복구한다. retry가 보존된 payload로
        // build만 실행하면 원래 분석 결과가 그대로 저장되고 done에 도달한다.
        AppModelStub.shared.handler = { _ in (500, Data("must not re-analyze".utf8)) }
        try FileManager.default.removeItem(at: root)
        await model.retry()

        guard case .done(let meta) = model.stage else {
            Issue.record("stage=\(model.stage)"); return
        }
        #expect(meta.videoId == "dQw4w9WgXcQ")
        #expect(model.document(id: meta.id)?.analysis.title == expected.analysis.title)
    }
}

@Suite(.serialized)
@MainActor
struct AutoPickFlowTests {
    private func makeModel(autoPick: Bool, key: String = "test-key")
        -> (AppModel, UserDefaults) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppModelStub.self]
        let session = URLSession(configuration: config)
        let keychain = InMemorySecretStore(key.isEmpty ? nil : key)
        let suite = "stepkipper.tests.autopick"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Settings.registerDefaults(defaults)
        defaults.set(autoPick, forKey: Settings.autoPickKey)
        let model = AppModel(
            keychain: keychain,
            documentStore: DocumentStore(root: FileManager.default.temporaryDirectory
                .appendingPathComponent("stepkipper-autopick-\(UUID().uuidString)")),
            defaults: defaults,
            makeAPI: { StepkipperAPI(baseURL: $0, session: session) },
            makeGeminiAPI: { GeminiAPI(session: session, retryDelays: []) })
        model.captures = [
            GuideCapture(guide: VisualGuide(
                id: "vg-1", stepId: 1, sourcePhrase: "until golden brown",
                phrase: "crust", type: "color",
                whatToShow: "deep brown crust", bestVisualTimestamp: 30,
                guideText: "flip when browned", importance: 0.9),
                candidates: ["before", "center", "after"].map {
                    CaptureCandidate(slot: $0, time: 30, jpeg: Data([0xFF, 0xD8])) }),
        ]
        return (model, defaults)
    }

    @Test func offByDefaultLeavesPicksToTheUser() async {
        let (model, defaults) = makeModel(autoPick: false)
        #expect(defaults.bool(forKey: Settings.autoPickKey) == false)
        await model.runAutoPickIfEnabled()
        #expect(model.autoPicks.isEmpty)
        #expect(model.autoPickNotice == nil)
        #expect(model.suggestedPicks() == ["vg-1": "center"])   // 기본값 그대로
    }

    @Test func aiPickOverridesTheDefaultSelection() async {
        defer { AppModelStub.shared.reset() }
        AppModelStub.shared.handler = { request in
            // 선택 후 자기 검증 호출이 이어진다 — 검증에는 shows로 답한다
            if String(data: request.bodyData ?? Data(), encoding: .utf8)?
                .contains("선택된 프레임을 검증") == true {
                return (200, Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"shows\":true}"}]}}]}"#.utf8))
            }
            return (200, Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"picks\":[{\"guide_id\":\"vg-1\",\"slot\":\"after\",\"reason\":\"crust only visible here\"}]}"}]}}]}"#.utf8))
        }
        let (model, _) = makeModel(autoPick: true)
        await model.runAutoPickIfEnabled()
        #expect(model.autoPicks["vg-1"]?.slot == "after")
        #expect(model.suggestedPicks() == ["vg-1": "after"])
        #expect(model.autoPickNotice == nil)
    }

    @Test func failureKeepsTheFlowOnManualPicking() async {
        defer { AppModelStub.shared.reset() }
        AppModelStub.shared.handler = { _ in (429, Data("{}".utf8)) }
        let (model, _) = makeModel(autoPick: true)
        await model.runAutoPickIfEnabled()
        #expect(model.autoPicks.isEmpty)
        #expect(model.autoPickNotice != nil)                    // 이유를 알려주고
        #expect(model.suggestedPicks() == ["vg-1": "center"])   // 기본값으로 계속 진행
    }

    @Test func withoutKeyItExplainsInsteadOfFailingSilently() async {
        let (model, _) = makeModel(autoPick: true, key: "")
        await model.runAutoPickIfEnabled()
        #expect(model.autoPickNotice != nil)
        #expect(model.suggestedPicks() == ["vg-1": "center"])
    }
}

@Suite(.serialized)
@MainActor
struct AutoPickStatsTests {
    private func makeModel() -> (AppModel, UserDefaults) {
        let suite = "stepkipper.tests.autopickstats"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        Settings.registerDefaults(defaults)
        let model = AppModel(keychain: InMemorySecretStore("k"),
                             documentStore: DocumentStore(root: FileManager.default
                                 .temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                             defaults: defaults)
        return (model, defaults)
    }

    @Test func countsKeptAndChangedPicksLocally() {
        let (model, defaults) = makeModel()
        model.autoPicks = ["vg-1": .init(slot: "after", reason: "r"),
                           "vg-2": .init(slot: "center", reason: "r"),
                           "vg-3": .init(slot: "none", reason: "r")]
        // vg-1 유지, vg-2 변경, vg-3 변경
        model.recordAutoPickAgreement(finalPicks: ["vg-1": "after", "vg-2": "before", "vg-3": "center"])
        #expect(defaults.integer(forKey: Settings.autoPickOfferedKey) == 3)
        #expect(defaults.integer(forKey: Settings.autoPickChangedKey) == 2)

        // 누적된다
        model.autoPicks = ["vg-9": .init(slot: "center", reason: "")]
        model.recordAutoPickAgreement(finalPicks: ["vg-9": "center"])
        #expect(defaults.integer(forKey: Settings.autoPickOfferedKey) == 4)
        #expect(defaults.integer(forKey: Settings.autoPickChangedKey) == 2)
    }

    @Test func countsNothingWhenAutoPickWasNotUsed() {
        let (model, defaults) = makeModel()
        model.autoPicks = [:]
        model.recordAutoPickAgreement(finalPicks: ["vg-1": "center"])
        #expect(defaults.integer(forKey: Settings.autoPickOfferedKey) == 0)
    }

    @Test func ignoresGuidesTheUserNeverSaw() {
        let (model, defaults) = makeModel()
        model.autoPicks = ["vg-1": .init(slot: "after", reason: ""),
                           "vg-2": .init(slot: "center", reason: "")]
        model.recordAutoPickAgreement(finalPicks: ["vg-1": "after"])   // vg-2는 픽커에 없었다
        #expect(defaults.integer(forKey: Settings.autoPickOfferedKey) == 1)
        #expect(defaults.integer(forKey: Settings.autoPickChangedKey) == 0)
    }
}
