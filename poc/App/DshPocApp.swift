import SwiftUI
import WebKit

@main
struct DshPocApp: App {
    @StateObject private var runner = NodeRunner()
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                HStack {
                    Text("dsh PoC").font(.headline)
                    Spacer()
                    Text(runner.status).font(.caption).foregroundColor(.secondary)
                }.padding(8)
                WebView(url: URL(string: "http://127.0.0.1:18787/")!)
            }
            .onAppear { runner.start() }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        // poll until node server is up (max ~30s), then load
        func attempt(_ n: Int) {
            URLSession.shared.dataTask(with: url) { _, resp, _ in
                DispatchQueue.main.async {
                    if (resp as? HTTPURLResponse)?.statusCode == 200 || n <= 0 {
                        wv.load(URLRequest(url: url))
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { attempt(n - 1) }
                    }
                }
            }.resume()
        }
        attempt(60)
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
