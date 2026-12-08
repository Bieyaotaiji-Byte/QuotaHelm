import Foundation

enum FileCursor {
    static let chunkSize = 256 * 1024
    static let maxLineBytes = 4 * 1024 * 1024
    static let anchorBytes = 256

    static func anchorHash(_ url: URL, endingAt offset: Int64) throws -> String {
        guard offset > 0 else { return "" }
        let length = Int(min(Int64(anchorBytes), offset))
        let start = UInt64(offset - Int64(length))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: start)
        let data = try handle.read(upToCount: length) ?? Data()
        return StableKey.hash(bytes: data)
    }

    static func validate(
        url: URL,
        checkpoint: Checkpoint,
        identity: FileIdentity
    ) throws -> (offset: Int64, reset: Bool) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard checkpoint.identity == identity.storageKey,
              checkpoint.offset >= 0,
              checkpoint.offset <= size else {
            return (0, true)
        }
        if checkpoint.offset > 0 {
            let expected = try anchorHash(url, endingAt: checkpoint.offset)
            guard expected == checkpoint.anchorHash else {
                return (0, true)
            }
        }
        return (checkpoint.offset, false)
    }

    /// Calls `line` only for complete newline-terminated records. A partial tail is
    /// deliberately left unread so an in-progress JSONL append is retried next time.
    static func scan(
        url: URL,
        startingAt offset: Int64,
        lineHandler: (Data, Int64) -> Void
    ) throws -> Int64 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))

        var buffer = Data()
        var consumed = offset
        var lastComplete = offset
        var discardingOversizedLine = false

        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let newline = buffer.firstIndex(of: 0x0a) {
                let lineEnd = buffer.index(after: newline)
                var lineData = Data(buffer[..<newline])
                if lineData.last == 0x0d { lineData.removeLast() }
                let lineStart = consumed
                let lineEndOffset = consumed + Int64(lineEnd - buffer.startIndex)

                if discardingOversizedLine {
                    discardingOversizedLine = false
                } else if !lineData.isEmpty {
                    lineHandler(lineData, lineStart)
                }

                consumed = lineEndOffset
                lastComplete = lineEndOffset
                buffer.removeSubrange(..<lineEnd)
            }

            if buffer.count > maxLineBytes {
                // The buffer holds the unread remainder of one line. Drop it, but
                // advance `consumed` by the dropped byte count so the line end
                // (when it finally arrives) maps back to the real file offset.
                // Without this, a checkpoint would land inside the discarded
                // line and the next scan would parse its tail as records.
                consumed += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: false)
                discardingOversizedLine = true
            }
        }

        return lastComplete
    }
}
