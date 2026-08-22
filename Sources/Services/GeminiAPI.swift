import CryptoKit
import Foundation

/// 직접 Gemini 분석 (BYOK, 서버 없이) — 확장 bg.js analyzeDirect 포팅.
/// 키는 x-goog-api-key 헤더 세팅 외 어디에도 쓰지 않는다.
final class GeminiAPI: Sendable {
    static let model = "gemini-3.5-flash-lite"   // v1 결정: 설정 비노출. latest 별칭 금지 —
    // 구글이 대상 모델을 바꾸면 품질 기준선이 조용히 무효가 된다 (재현성).
    private static let base = "https://generativelanguage.googleapis.com/v1beta/models"
    private let session: URLSession
    private let assets: Bundle
    /// 429 재시도 간격. 코어 analyze.generate_json과 같은 2회·5초→10초 — Retry-After가 오면
    /// 그 값을 우선한다. 예전에는 429를 즉시 실패로 던져, 코어가 흡수하는 일시적 한도가 앱에서는
    /// 곧장 "한도 도달" 화면이 됐다 (취소 안 된 이전 요청과 겹치면 특히 잦다).
    private let retryDelays: [Duration]

    init(session: URLSession = .shared, assets: Bundle = .main,
         retryDelays: [Duration] = [.seconds(5), .seconds(10)]) {
        self.session = session
        self.assets = assets
        self.retryDelays = retryDelays
    }

    struct AssetMissing: Error { let name: String }

    private func asset(_ name: String, ext: String, subdirectory: String) throws -> String {
        guard let url = assets.url(forResource: name, withExtension: ext,
                                   subdirectory: subdirectory) else {
            throw AssetMissing(name: "\(subdirectory)/\(name).\(ext)")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// 코어 analyze.asset_digest와 동일 — rules.md + prompt.md + schema.json 원본 바이트의
    /// sha256 앞 12자. 이 분석이 어떤 프롬프트·스키마로 만들어졌는지 추적하는 근거 (리뷰 #6).
    /// 순서·대상 파일이 코어와 다르면 digest가 갈라져 무의미해진다 — 바꿀 때 코어와 함께.
    func assetDigest(profile: String) -> String? {
        var hasher = SHA256()
        guard let rules = assets.url(forResource: "rules", withExtension: "md",
                                     subdirectory: "skill-core/engine"),
              let rulesData = try? Data(contentsOf: rules) else { return nil }
        hasher.update(data: rulesData)
        for (name, ext) in [("prompt", "md"), ("schema", "json")] {
            if let url = assets.url(forResource: name, withExtension: ext,
                                    subdirectory: "skill-core/\(profile)"),
               let data = try? Data(contentsOf: url) {
                hasher.update(data: data)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined().prefix(12)
            .lowercased()
    }

    /// bg.js buildPrompt와 동일 치환 (전체 치환)
    func buildPrompt(profile: String, duration: Int, language: String,
                     maxGuides: Int) throws -> String {
        let rules = try asset("rules", ext: "md", subdirectory: "skill-core/engine")
        let prompt = try asset("prompt", ext: "md", subdirectory: "skill-core/\(profile)")
        return prompt
            .replacingOccurrences(of: "{{RULES}}", with: rules)
            .replacingOccurrences(of: "{DURATION}", with: MarkdownBuilder.hms(duration))
            .replacingOccurrences(of: "{OUTPUT_LANGUAGE}", with: language)
            .replacingOccurrences(of: "{MAX_VISUAL_GUIDES}", with: String(maxGuides))
    }

    /// bg.js loadSchema와 동일 — 메타 키 제거
    func loadSchema(profile: String) throws -> [String: Any] {
        let text = try asset("schema", ext: "json", subdirectory: "skill-core/\(profile)")
        guard var schema = try JSONSerialization.jsonObject(with: Data(text.utf8))
            as? [String: Any] else {
            throw AssetMissing(name: "skill-core/\(profile)/schema.json (parse failed)")
        }
        schema.removeValue(forKey: "$schema")
        schema.removeValue(forKey: "$comment")
        schema.removeValue(forKey: "title")
        return schema
    }

    /// 구조화 출력 요청 1회 — analyze()와 autoPick()이 공유한다 (에러 매핑·응답 해석 동일).
    func generateJSON(parts: [[String: Any]], schema: [String: Any],
                      geminiKey: String) async throws -> [String: Any] {
        var request = URLRequest(
            url: URL(string: "\(Self.base)/\(Self.model):generateContent")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(geminiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "contents": [["parts": parts]],
            "generationConfig": [
                "response_mime_type": "application/json",
                "response_json_schema": schema,
                "temperature": 0.2,
            ],
        ])

        var data: Data
        var response: URLResponse
        var attempt = 0
        while true {
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                // 시간 초과는 "인터넷 연결을 확인하세요"가 아니다 — 와이파이가 멀쩡한 사용자에게
                // 정반대 안내가 나가 "그냥 안 되는 앱"으로 읽힌다 (실기기 리뷰). 긴 영상·느린
                // 무료 티어에서 180초를 넘기면 그 사실을 그대로 말한다.
                if (error as? URLError)?.code == .timedOut {
                    throw StepkipperAPIError.geminiTimeout
                }
                throw StepkipperAPIError.geminiNetwork(String(describing: error))
            }
            guard (response as? HTTPURLResponse)?.statusCode == 429,
                  attempt < retryDelays.count else { break }
            let retryAfter = (response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            try await Task.sleep(for: retryAfter.map { .seconds($0) } ?? retryDelays[attempt])
            attempt += 1
        }
        guard let http = response as? HTTPURLResponse else {
            throw StepkipperAPIError.invalidResponse
        }
        if http.statusCode == 429 { throw StepkipperAPIError.rateLimited }
        let errorText = String(data: data, encoding: .utf8)?.lowercased() ?? ""
        let explicitlyInvalidKey = errorText.contains("api_key_invalid")
            || errorText.contains("api key not valid")
            || errorText.contains("invalid api key")
        if http.statusCode == 401
            || (http.statusCode == 400
                && (errorText.contains("api key") || explicitlyInvalidKey))
            || (http.statusCode == 403 && explicitlyInvalidKey) {
            throw StepkipperAPIError.invalidKey
        }
        if http.statusCode == 403 {
            throw StepkipperAPIError.geminiPermission
        }
        guard (200...299).contains(http.statusCode) else {
            throw StepkipperAPIError.modelFailure("Gemini error (HTTP \(http.statusCode))")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = object["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let responseParts = content["parts"] as? [[String: Any]],
              let text = responseParts.first?["text"] as? String,
              let decoded = try? JSONSerialization.jsonObject(with: Data(text.utf8))
                  as? [String: Any]
        else { throw StepkipperAPIError.invalidResponse }
        return decoded
    }

    func analyze(videoURL: String, profile: String, language: String,
                 maxGuides: Int = Settings.maxGuides, duration: Int,
                 geminiKey: String) async throws -> AnalyzeResult {
        let prompt = try buildPrompt(profile: profile, duration: duration,
                                     language: language, maxGuides: maxGuides)
        let schema = try loadSchema(profile: profile)
        var rawObject = try await generateJSON(
            parts: [["file_data": ["file_uri": videoURL]], ["text": prompt]],
            schema: schema, geminiKey: geminiKey)
        if let digest = assetDigest(profile: profile) {
            rawObject["_asset_digest"] = digest    // 코어·서버와 같은 메타 (리뷰 #6)
        }
        guard let videoId = YouTubeURL.videoID(from: videoURL) else {
            throw StepkipperAPIError.invalidResponse
        }

        let (analysis, raw) = try AnalysisNormalizer.normalized(
            rawObject: rawObject, duration: duration, profile: profile, language: language)
        return AnalyzeResult(videoId: videoId, analysis: analysis, rawAnalysis: raw)
    }
}

/// 코어 autopick.py 포팅 — 가이드별 후보 3장을 Gemini vision에 보내 하나(또는 none)를 고르게 한다.
/// 프롬프트·스키마는 코어와 동일하게 유지하되, 사용자에게 보여줄 reason만 문서 언어로 받는다.
extension GeminiAPI {
    struct AutoPick: Sendable, Equatable {
        var slot: String     // "before" | "center" | "after" | "none"
        var reason: String
    }

    static let autoPickPrompt = """
    당신은 시각 가이드용 대표 프레임을 고르는 검수자입니다.
    각 가이드마다 후보 3장(before/center/after)이 순서대로 첨부됩니다.
    가이드의 '보여야 할 것'이 실제로 가장 명확하게 보이는 후보 하나를 고르세요.
    동작을 보여야 하는 가이드는 동작이 수행되는 중인 순간이 담긴 후보를 고르세요 — 완성된 결과물만 보이는 후보는 그 동작을 보여주지 못한 것입니다.
    가이드가 특정 도구나 재료를 요구하면 그것이 실제로 보이는 후보만 유효합니다 — 어느 후보에도 보이지 않으면 "none"입니다.
    세 장 모두에서 그것이 보이지 않으면 반드시 "none"을 고르세요 — 억지로 고르지 않습니다.
    각 선택에 한 문장 근거(reason)를 답하세요. JSON만 출력합니다.
    """

    /// 코어 autopick.VERIFY_PROMPT와 동일 문구 유지.
    static let autoPickVerifyPrompt = """
    당신은 선택된 프레임을 검증하는 검수자입니다.
    아래 '보여야 할 것'과 이 프레임을 비교하세요.
    요구된 대상·도구·동작이 프레임에 **아예 없을 때만** shows=false입니다.
    각도가 아쉽거나 일부가 가려졌거나 동작의 앞뒤 순간이더라도, 그 내용을 알아볼 수 있으면 shows=true입니다.
    이 판정은 문서에 넣을 사진을 버리는 결정이므로, 확신이 없으면 shows=true를 고르세요. JSON만 출력합니다.
    """

    static var autoPickVerifySchema: [String: Any] { [
        "type": "object",
        "required": ["shows"],
        "properties": [
            "shows": ["type": "boolean"],
            "reason": ["type": "string"],
        ],
    ] }

    /// [String: Any]는 non-Sendable이라 static let으로 둘 수 없다 (Swift 6) — 호출마다 조립
    static var autoPickSchema: [String: Any] { [
        "type": "object",
        "required": ["picks"],
        "properties": ["picks": [
            "type": "array",
            "items": [
                "type": "object",
                "required": ["guide_id", "slot", "reason"],
                "properties": [
                    "guide_id": ["type": "string"],
                    "slot": ["enum": ["before", "center", "after", "none"]],
                    "reason": ["type": "string"],
                ],
            ],
        ]],
    ] }

    /// 후보가 하나도 없는 가이드는 질문에서 빼고, 모델이 빠뜨린 가이드는 "none"으로 채운다
    /// (코어와 동일한 안전 기본값 — 억지 선택 대신 링크 폴백).
    /// 가이드별 **독립 호출** (외부 리뷰 P2-4): 묶음 호출에서는 앞 가이드의 장면이 뒤
    /// 가이드 근거에 새어 들어왔다 (실측 ㄱ20). 이미지 수는 같아 토큰 총량은 동일하고
    /// 요청 횟수만 늘어난다. 다른 가이드를 참칭하는 응답 항목은 무시한다.
    func autoPick(captures: [(guideId: String, phrase: String, whatToShow: String,
                              guideText: String, candidates: [(slot: String, jpeg: Data)])],
                  language: String, geminiKey: String) async throws -> [String: AutoPick] {
        var picks: [String: AutoPick] = [:]
        let valid: Set<String> = ["before", "center", "after", "none"]
        for capture in captures where capture.candidates.count == 3 {
            var parts: [[String: Any]] = [
                ["text": Self.autoPickPrompt + "\nreason은 \(language) 언어로 작성하세요."],
                ["text": """
                [\(capture.guideId)] 표현: \(capture.phrase)
                보여야 할 것: \(capture.whatToShow)
                가이드: \(capture.guideText)
                """],
            ]
            for candidate in capture.candidates {
                parts.append(["text": "\(capture.guideId) 후보 \(candidate.slot):"])
                parts.append(["inline_data": ["mime_type": "image/jpeg",
                                              "data": candidate.jpeg.base64EncodedString()]])
            }
            let object = try await generateJSON(parts: parts, schema: Self.autoPickSchema,
                                                geminiKey: geminiKey)
            for item in (object["picks"] as? [[String: Any]]) ?? [] {
                guard let id = item["guide_id"] as? String, id == capture.guideId,
                      let slot = item["slot"] as? String, valid.contains(slot) else { continue }
                picks[id] = AutoPick(slot: slot, reason: (item["reason"] as? String) ?? "")
            }
            if picks[capture.guideId] == nil {
                picks[capture.guideId] = AutoPick(slot: "none", reason: "")
            }
            // 자기 검증 패스: 고른 한 장만 다시 보여 "정말 보이는가"를 묻는다 —
            // 후보 비교의 "그중 제일 낫다" 편향을 끊는다 (실측 #6: 렌치가 어느
            // 후보에도 없는데 center를 골랐다).
            if let picked = picks[capture.guideId], picked.slot != "none",
               let frame = capture.candidates.first(where: { $0.slot == picked.slot }) {
                let verdict = try await generateJSON(parts: [
                    ["text": Self.autoPickVerifyPrompt
                        + "\nreason은 \(language) 언어로 작성하세요."],
                    ["text": "보여야 할 것: \(capture.whatToShow)"],
                    ["inline_data": ["mime_type": "image/jpeg",
                                     "data": frame.jpeg.base64EncodedString()]],
                ], schema: Self.autoPickVerifySchema, geminiKey: geminiKey)
                if (verdict["shows"] as? Bool) != true {
                    picks[capture.guideId] = AutoPick(
                        slot: "none", reason: (verdict["reason"] as? String) ?? "")
                }
            }
        }
        return picks
    }
}
