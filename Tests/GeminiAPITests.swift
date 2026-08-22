import Testing
import Foundation
@testable import stepkipper

@Suite(.serialized)
struct GeminiAPITests {
    private func makeAPI(retryDelays: [Duration] = []) -> GeminiAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeminiAPIStub.self]
        return GeminiAPI(session: URLSession(configuration: config), retryDelays: retryDelays)
    }
    private func reset() { GeminiAPIStub.shared.reset() }

    /// 번들 실물 자산으로 프롬프트 치환 검증 — 플레이스홀더가 남아 있으면 실패
    @Test func buildPromptResolvesAllPlaceholders() throws {
        let prompt = try makeAPI().buildPrompt(
            profile: "generic", duration: 754, language: "ko", maxGuides: 5)
        #expect(!prompt.contains("{{RULES}}"))
        #expect(!prompt.contains("{DURATION}"))
        #expect(!prompt.contains("{OUTPUT_LANGUAGE}"))
        #expect(!prompt.contains("{MAX_VISUAL_GUIDES}"))
        #expect(prompt.contains("12:34"))
    }

    @Test func loadSchemaStripsMetaKeys() throws {
        let schema = try makeAPI().loadSchema(profile: "recipe")
        #expect(schema["$schema"] == nil && schema["$comment"] == nil && schema["title"] == nil)
        #expect(schema["required"] != nil)   // 계약 본체는 유지
    }

    @Test func analyzeSendsStructuredRequestAndNormalizes() async throws {
        defer { reset() }
        let analysisText: [String: Any] = [
            "title": "직접 분석", "summary": "s", "category": "생활",
            "materials": [], "steps": [["id": 1, "summary": "a", "detail": "b",
                                        "t_start": "0:05", "t_end": "0:20"]],
            "visual_guides": [],
        ]
        let envelope: [String: Any] = ["candidates": [["content": ["parts": [
            ["text": String(data: try JSONSerialization.data(withJSONObject: analysisText),
                            encoding: .utf8)!]]]]]]
        // 브리프 원안은 `envelope`([String: Any])를 @Sendable 클로저 안에서 직렬화했으나,
        // Swift 6 엄격 동시성이 비Sendable 캡처를 컴파일 에러로 막는다 — 클로저 밖에서
        // Data로 미리 직렬화해 Sendable 값만 캡처하도록 적응(동작은 동일).
        let envelopeData = try JSONSerialization.data(withJSONObject: envelope)
        GeminiAPIStub.shared.handler = { _ in (200, envelopeData) }

        let result = try await makeAPI().analyze(
            videoURL: "https://m.youtube.com/watch?v=4ioPBiTWm3M",
            profile: "generic", language: "ko", duration: 120, geminiKey: "test-key")

        #expect(result.videoId == "4ioPBiTWm3M")
        #expect(result.analysis.steps[0].tStart == 5)          // normalize 적용
        #expect(result.analysis.duration == 120)               // 메타 주입
        let request = try #require(GeminiAPIStub.shared.capturedRequest)
        #expect(request.url?.absoluteString.contains(
            "models/gemini-3.5-flash-lite:generateContent") == true)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "test-key")
        let body = try JSONSerialization.jsonObject(
            with: try #require(GeminiAPIStub.shared.capturedBody)) as! [String: Any]
        let generation = body["generationConfig"] as! [String: Any]
        #expect(generation["response_mime_type"] as? String == "application/json")
        #expect(generation["response_json_schema"] != nil)
        let parts = ((body["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]])
        #expect((parts[0]["file_data"] as? [String: Any])?["file_uri"] as? String
                == "https://m.youtube.com/watch?v=4ioPBiTWm3M")
    }

    @Test func mapsRateLimitAndModelErrors() async throws {
        defer { reset() }
        GeminiAPIStub.shared.handler = { _ in (429, Data("{}".utf8)) }
        await #expect(throws: StepkipperAPIError.rateLimited) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "k")
        }
        GeminiAPIStub.shared.handler = { _ in (500, Data("{}".utf8)) }
        await #expect(throws: StepkipperAPIError.modelFailure("Gemini error (HTTP 500)")) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "k")
        }
        GeminiAPIStub.shared.handler = { _ in (200, Data(#"{"candidates": []}"#.utf8)) }
        await #expect(throws: StepkipperAPIError.invalidResponse) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "k")
        }
    }

    @Test func mapsRejectedKeyAndDirectNetworkErrors() async throws {
        defer { reset() }
        GeminiAPIStub.shared.handler = { _ in
            (400, Data(#"{"error":{"message":"API key not valid.","status":"INVALID_ARGUMENT"}}"#.utf8))
        }
        await #expect(throws: StepkipperAPIError.invalidKey) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "bad")
        }

        GeminiAPIStub.shared.handler = { _ in
            (403, Data(#"{"error":{"message":"Requests are blocked by API key restrictions.","status":"PERMISSION_DENIED"}}"#.utf8))
        }
        await #expect(throws: StepkipperAPIError.geminiPermission) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "restricted")
        }

        GeminiAPIStub.shared.handler = nil
        GeminiAPIStub.shared.networkError = URLError(.notConnectedToInternet)
        do {
            _ = try await makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "k")
            Issue.record("should throw")
        } catch let error as StepkipperAPIError {
            guard case .geminiNetwork = error else {
                Issue.record("wrong case: \(error)")
                return
            }
        }
    }

    /// 시간 초과는 연결 실패가 아니다 — 와이파이가 멀쩡한 사용자에게 "인터넷 연결을 확인하세요"가
    /// 나가면 정반대 안내다 (실기기 리뷰). 긴 영상에서 180초를 넘기면 그 사실을 말해야 한다.
    @Test func timeoutIsNotReportedAsANetworkFailure() async throws {
        defer { reset() }
        GeminiAPIStub.shared.networkError = URLError(.timedOut)
        await #expect(throws: StepkipperAPIError.geminiTimeout) {
            _ = try await self.makeAPI().analyze(
                videoURL: "https://youtu.be/4ioPBiTWm3M", profile: "generic",
                language: "ko", duration: 10, geminiKey: "k")
        }
    }

    /// 일시적 429는 코어(analyze.generate_json)처럼 물러났다 다시 시도한다 — 즉시 "한도 도달"
    /// 화면으로 보내지 않는다. 재시도 횟수는 retryDelays 길이, 한도를 넘기면 그때 rateLimited.
    @Test func transient429IsRetriedBeforeGivingUp() async throws {
        defer { reset() }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock(); private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
            var value: Int { lock.withLock { n } }
        }
        let calls = Counter()
        GeminiAPIStub.shared.handler = { _ in
            calls.next() < 3 ? (429, Data("{}".utf8))
                : (200, Data(#"{"candidates":[{"content":{"parts":[{"text":"{\"ok\":true}"}]}}]}"#.utf8))
        }
        let result = try await makeAPI(retryDelays: [.zero, .zero]).generateJSON(
            parts: [["text": "x"]], schema: ["type": "object"], geminiKey: "k")
        #expect(result["ok"] as? Bool == true)
        #expect(calls.value == 3)

        // 재시도를 다 써도 429면 그제야 한도 도달
        GeminiAPIStub.shared.handler = { _ in (429, Data("{}".utf8)) }
        await #expect(throws: StepkipperAPIError.rateLimited) {
            _ = try await self.makeAPI(retryDelays: [.zero]).generateJSON(
                parts: [["text": "x"]], schema: ["type": "object"], geminiKey: "k")
        }
    }
}

struct AssetDigestTests {
    /// 브랜딩(stepkipper)은 템플릿에만 닿아야 한다. 다이제스트 입력(rules·prompt·schema)에
    /// 브랜드가 섞이면 코어·확장과 값이 영구히 갈린다 — 한 번 그랬다.
    @Test func digestInputsAreNotBranded() throws {
        for profile in ["generic", "recipe"] {
            for (name, ext) in [("prompt", "md"), ("schema", "json")] {
                let url = try #require(Bundle.main.url(
                    forResource: name, withExtension: ext, subdirectory: "skill-core/\(profile)"))
                let text = try String(contentsOf: url, encoding: .utf8)
                #expect(!text.contains("stepkipper"), "\(profile)/\(name).\(ext)에 브랜드가 섞였다")
            }
        }
        let rules = try #require(Bundle.main.url(
            forResource: "rules", withExtension: "md", subdirectory: "skill-core/engine"))
        #expect(!(try String(contentsOf: rules, encoding: .utf8)).contains("stepkipper"))
    }

    /// 코어 analyze.asset_digest와 같은 알고리즘·순서(rules → prompt → schema). 교차 검증:
    /// 2026-08-22 python/node/Swift 세 구현이 generic cd4ee50a0f15 · recipe 1840e4b3e70d로 일치.
    /// (2026-07-31~08-21 사이에는 schema.json title 브랜딩 때문에 apple만 다른 값이었다 —
    /// 알고리즘이 아니라 입력 바이트가 갈렸다. 그래서 아래에 "브랜딩이 해시 입력을 건드리지
    /// 않는다"는 불변식을 따로 고정한다.)
    /// 자산이 sync로 바뀌면 값은 함께 바뀌므로 여기서는 계약(형식·결정성·구분)만 고정한다.
    @Test func digestIsDeterministicAndProfileSpecific() throws {
        let api = GeminiAPI()
        let generic = try #require(api.assetDigest(profile: "generic"))
        #expect(generic.count == 12)
        #expect(generic.allSatisfy { $0.isHexDigit })
        #expect(generic == api.assetDigest(profile: "generic"))          // 결정적
        #expect(generic != api.assetDigest(profile: "recipe"))           // 프로파일 구분
        #expect(api.assetDigest(profile: "no-such-profile") != nil)      // rules만으로도 계산됨
    }
}
