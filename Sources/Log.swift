import Foundation

// 진단 로그 — 탭 등장/사라짐/제거 전환을 파일로 남겨 나중에 원인 추적.
// ~/Library/Logs/IndexTab/tracker.log (KST 타임스탬프, 1MB 넘으면 초기화)
enum Log {
    private static let queue = DispatchQueue(label: "com.blackcore.indextab.log")

    static let fileURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/IndexTab", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tracker.log")
    }()

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "Asia/Seoul")   // KST 고정
        return f
    }()

    static func tracker(_ msg: String) {
        queue.async {
            let line = "\(fmt.string(from: Date()))  \(msg)\n"
            guard let data = line.data(using: .utf8) else { return }
            let url = fileURL
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                let size = (try? h.seekToEnd()) ?? 0
                if size > 1_000_000 {           // 용량 캡: 넘으면 리셋
                    try? h.truncate(atOffset: 0)
                    try? h.seek(toOffset: 0)
                }
                h.write(data)
            } else {
                try? data.write(to: url)        // 파일 없으면 새로 생성
            }
        }
    }
}
