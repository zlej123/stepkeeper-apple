import SwiftUI

struct ContentView: View {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            HomeView(model: model)
        }
        .task {
            #if DEBUG
            if let url = ProcessInfo.processInfo.environment["STEPKIPPER_E2E_URL"] {
                if let server = ProcessInfo.processInfo.environment["STEPKIPPER_SERVER_URL"] {
                    UserDefaults.standard.set(server, forKey: Settings.serverURLKey)
                }
                // 실키 E2E: SIMCTL_CHILD_STEPKIPPER_E2E_KEY로 실제 Gemini 경로를 검증한다.
                // 값이 없으면 종전대로 스텁 — 서버 목킹 E2E가 깨지지 않는다.
                let e2eKey = ProcessInfo.processInfo.environment["STEPKIPPER_E2E_KEY"]
                try? KeychainStore.geminiKey.save(e2eKey ?? "e2e-stub-key")
                if ProcessInfo.processInfo.environment["STEPKIPPER_LINK_MODE"] == "1" {
                    UserDefaults.standard.set(true, forKey: Settings.linkModeKey)
                }
                model.autoContinue = true
                await model.start(urlString: url)
            }
            #endif
            // 콜드 스타트 픽업: onChange(initial: false)는 첫 렌더 시점의 .active를 놓친다 (리뷰 반영)
            pickupSharedURL()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { pickupSharedURL() }
            if phase == .background { model.noteEnteredBackground() }
        }
    }

    private func pickupSharedURL() {
        model.startNextShared(trigger: .automatic)
    }
}

#Preview {
    ContentView()
}
