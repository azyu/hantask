import Foundation

public enum LogTailResult: Sendable, Equatable {
    case missing
    case empty
    case content(String, truncated: Bool)
    case unreadable(String)
}

public enum LogTailReader {
    public static func readTail(
        at url: URL,
        maxLines: Int = 200,
        maxBytes: Int = 262_144
    ) -> LogTailResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let fileSize = try handle.seekToEnd()
            guard fileSize > 0 else { return .empty }
            let byteBudget = UInt64(max(1, maxBytes))
            let startOffset = fileSize > byteBudget ? fileSize - byteBudget : 0
            if maxLines == 0 { return .content("", truncated: fileSize > startOffset) }
            try handle.seek(toOffset: startOffset)
            var data = try handle.readToEnd() ?? Data()
            if startOffset > 0, let newline = data.firstIndex(of: 0x0A) {
                data.removeSubrange(...newline)
            }
            let text = String(decoding: data, as: UTF8.self)
            var trimmed = text.components(separatedBy: "\n")
            if trimmed.last == "" { trimmed.removeLast() }
            let lines = trimmed.suffix(max(0, maxLines))
            guard !lines.isEmpty else { return .empty }
            return .content(lines.joined(separator: "\n"), truncated: startOffset > 0 || trimmed.count > maxLines)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}
