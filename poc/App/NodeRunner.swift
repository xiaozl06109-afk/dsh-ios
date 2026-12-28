import Foundation

// NodeMobile exposes C entry: int node_start(int argc, char *argv[])
// Node can only be started ONCE per process; exit code returns here.
@_silgen_name("node_start")
func node_start(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

final class NodeRunner: ObservableObject {
    @Published var status = "starting node…"
    private var started = false
    private let t0 = Date()

    func start() {
        guard !started else { return }
        started = true
        guard let jsDir = Bundle.main.path(forResource: "js", ofType: nil) else {
            status = "js bundle missing"; return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        setenv("HOME", docs, 1)
        setenv("DSH_HOME", docs + "/.dsh", 1)
        setenv("DSH_WORKSPACE", docs + "/workspace", 1)
        setenv("DSH_PORT", "18788", 1)
        setenv("NODE_COMPILE_CACHE", NSTemporaryDirectory() + "node-compile-cache", 1)
        setenv("NODE_COMPILE_CACHE_PORTABLE", "1", 1)
        let entry = jsDir + "/main.js"
        let args = ["node", "--jitless", "--max-old-space-size=256", entry]
        status = "node thread launching"
        Thread.detachNewThread { [weak self] in
            var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            cargs.append(nil)
            let code = node_start(Int32(args.count), &cargs)
            DispatchQueue.main.async {
                self?.status = "node exited code=\(code) after \(Int(Date().timeIntervalSince(self?.t0 ?? Date())))s (restart app)"
            }
        }
    }
}
