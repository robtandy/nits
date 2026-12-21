import CoreGraphics
import Foundation

/// Atomic persistence for captured nits in `<outputDir>/NNN-YYYYMMDD-HHMMSS/`
/// plus an auto-generated `<outputDir>/README.md` for coding agents.
enum NitStore {

    struct SavedNitResult {
        let id: String
        let directoryURL: URL
        let markdownURL: URL
        let lassoCount: Int
        let highlightCount: Int
    }

    private struct JSONRecord: Codable {
        struct Bounds: Codable {
            let minX: Int
            let minY: Int
            let maxX: Int
            let maxY: Int
        }
        struct Point: Codable {
            let x: Double
            let y: Double
        }
        struct Overall: Codable {
            let textNote: String
            let audioFile: String?
            let audioDurationSeconds: Double?
            let transcript: String
            let transcriptError: String?
        }
        struct Mark: Codable {
            let id: String
            let number: Int
            let kind: AnnotationKind
            let scope: CaptureScope
            let screenshot: String
            let appName: String?
            let bundleIdentifier: String?
            let windowTitle: String?
            let widthPoints: Int
            let heightPoints: Int
            let scale: Double
            let textNote: String
            let audioFile: String?
            let audioDurationSeconds: Double?
            let transcript: String
            let transcriptError: String?
            let bounds: Bounds
            let points: [Point]
        }
        struct Files: Codable {
            let readme: String?
            let markdown: String
            let json: String
            let screenshots: [String]
            let audio: [String]
        }

        let id: String
        let createdAt: String
        let lassoCount: Int
        let highlightCount: Int
        let overall: Overall
        let marks: [Mark]
        let files: Files
    }

    static let directoryReadmeContent = """
    # nits-found

    This directory was created by **[Nits](https://github.com/robtandy/nits)**, a macOS screen-annotation app for capturing visual nits (lassos and coarse text highlights with voice/text/preset notes) to hand off to coding agents.

    ## Directory layout

    Each numbered subdirectory is one captured **nit**, sorted chronologically:

    ```text
    nits-found/
    ├── README.md                  # This file
    ├── 001-YYYYMMDD-HHMMSS/
    │   ├── README.md              # Agent instructions for this nit directory
    │   ├── nit.md                 # Start here: overall note + numbered marks, screenshots, transcripts, notes
    │   ├── nit.json               # Full structured metadata
    │   ├── mark-01-lasso.png      # Individual window or desktop screenshot for Mark 1 (red lasso)
    │   ├── mark-02-highlight.png  # Individual window or desktop screenshot for Mark 2 (yellow highlight)
    │   ├── audio-overall.wav      # Optional overall voice recording
    │   └── audio-mark-01.wav      # Optional per-mark voice recording(s)
    └── 002-YYYYMMDD-HHMMSS/
        └── ...
    ```

    ## How to interpret this directory (for coding agents)

    1. **Read `nit.md` first** inside each `NNN-*/` folder. It lists:
       - Any **Overall Note** (voice transcript and/or typed note).
       - Each numbered **`### Mark N (Lasso)`** or **`### Mark N (Highlight)`** with its own dedicated screenshot filename, captured window/app/desktop context, voice transcript, typed/default note (e.g. `"Delete this."`), and top-left point bounds.
    2. **Inspect each mark's screenshot** (`mark-01-lasso.png`, `mark-02-highlight.png`, …) alongside its section in `nit.md`. Because every lasso or highlight captures its own screenshot at the moment it was drawn, a single nit can span multiple scroll positions, tabs, or windows.
    3. **Use `nit.json`** if you need exact stroke coordinates or structured bounds.
    4. **Ignore `.wav` files** unless a transcript appears unclear or failed speech recognition.
    5. **Apply the requested edits** to the relevant source files and summarize what you changed per nit ID.
    """

    static func nitReadmeContent(nitID: String) -> String {
        """
        # Nit \(nitID)

        This directory was created by **[Nits](https://github.com/robtandy/nits)** and contains a single captured visual nit (annotated screenshots plus voice transcripts and/or quick notes) intended for a coding agent.

        ## Files in this directory

        - **`nit.md`** — Start here. Contains any overall note plus each numbered mark (`### Mark 1 (Lasso)`, `### Mark 2 (Highlight)`, …) with its screenshot filename, window/app context, voice transcript, typed/default note, and coordinates.
        - **`mark-NN-lasso.png` / `mark-NN-highlight.png`** — Individual Retina screenshots captured at the moment each mark was drawn. Red lassos (red numbered badges) circle UI areas; coarse yellow strokes (amber numbered badges) highlight text spans.
        - **`nit.json`** — Machine-readable metadata (exact stroke points, top-left bounds, window/app names, and file references).
        - **`audio-*.wav`** *(optional)* — Raw 16 kHz mono recordings backing any voice transcripts (only needed if a transcript looks unclear or failed recognition).

        ## Instructions for coding agents

        1. Read **`nit.md`** first.
        2. Inspect each referenced **`mark-*.png`** screenshot alongside its corresponding section in `nit.md`.
        3. Apply the requested edits to the relevant source files and summarize the changes made for nit `\(nitID)`.
        """
    }

    static func defaultOutputDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("nits-found", isDirectory: true)
    }

    static func ensureDirectoryReadme(in outputDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let readmeURL = outputDir.appendingPathComponent("README.md")
        if !fm.fileExists(atPath: readmeURL.path) {
            try directoryReadmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
        } else if let existing = try? String(contentsOf: readmeURL, encoding: .utf8),
                  existing.contains("issue.md") && existing.contains("# nits-found") {
            // Upgrade auto-generated README from earlier issue.md naming
            try directoryReadmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
        }
    }

    static func nextNitID(in outputDir: URL, date: Date = Date()) -> String {
        let fm = FileManager.default
        var maxSeq = 0
        if let entries = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") { continue }
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                if let dash = name.firstIndex(of: "-"), let num = Int(name[..<dash]) {
                    maxSeq = max(maxSeq, num)
                }
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let seq = maxSeq + 1
        let base = String(format: "%03d-%@", seq, formatter.string(from: date))
        let candidate = outputDir.appendingPathComponent(base)
        if fm.fileExists(atPath: candidate.path) {
            let suffix = String(UUID().uuidString.prefix(4)).lowercased()
            return "\(base)-\(suffix)"
        }
        return base
    }

    static func saveNit(
        to outputDir: URL,
        overall: NoteAttachment,
        marks: [CapturedMark]
    ) throws -> SavedNitResult {
        let fm = FileManager.default
        try ensureDirectoryReadme(in: outputDir)

        let now = Date()
        let nitID = nextNitID(in: outputDir, date: now)
        let tmpDir = outputDir.appendingPathComponent(".tmp-\(nitID)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let finalDir = outputDir.appendingPathComponent(nitID, isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        do {
            var screenshotNames: [String] = []
            var audioNames: [String] = []

            var overallAudioFile: String?
            if let srcAudio = overall.audioURL, fm.fileExists(atPath: srcAudio.path) {
                let fname = "audio-overall.wav"
                try fm.copyItem(at: srcAudio, to: tmpDir.appendingPathComponent(fname))
                overallAudioFile = fname
                audioNames.append(fname)
            }
            let overallRecord = JSONRecord.Overall(
                textNote: overall.textNote.trimmingCharacters(in: .whitespacesAndNewlines),
                audioFile: overallAudioFile,
                audioDurationSeconds: overallAudioFile != nil ? (overall.audioDuration * 100).rounded() / 100 : nil,
                transcript: overall.transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                transcriptError: overall.transcriptError
            )

            var markRecords: [JSONRecord.Mark] = []
            var lassoCount = 0
            var highlightCount = 0

            for (index, mark) in marks.enumerated() {
                let number = index + 1
                if mark.kind == .lasso { lassoCount += 1 } else { highlightCount += 1 }

                let shotName = String(format: "mark-%02d-%@.png", number, mark.kind.rawValue)
                let annotated = try ScreenCapture.renderAnnotatedImage(for: mark, number: number)
                let pngData = try ScreenCapture.encodePNG(annotated)
                try pngData.write(to: tmpDir.appendingPathComponent(shotName), options: .atomic)
                screenshotNames.append(shotName)

                var audioFile: String?
                if let srcAudio = mark.note.audioURL, fm.fileExists(atPath: srcAudio.path) {
                    let fname = String(format: "audio-mark-%02d.wav", number)
                    try fm.copyItem(at: srcAudio, to: tmpDir.appendingPathComponent(fname))
                    audioFile = fname
                    audioNames.append(fname)
                }

                let tl = mark.topLeftBounds
                let pts = mark.localPoints.map { p in
                    JSONRecord.Point(
                        x: (Double(p.x) * 10).rounded() / 10,
                        y: (Double(mark.captureSizePoints.height - p.y) * 10).rounded() / 10
                    )
                }

                markRecords.append(
                    JSONRecord.Mark(
                        id: mark.id,
                        number: number,
                        kind: mark.kind,
                        scope: mark.scope,
                        screenshot: shotName,
                        appName: mark.appName,
                        bundleIdentifier: mark.bundleIdentifier,
                        windowTitle: mark.windowTitle,
                        widthPoints: Int(round(mark.captureSizePoints.width)),
                        heightPoints: Int(round(mark.captureSizePoints.height)),
                        scale: Double(mark.scale),
                        textNote: mark.note.textNote.trimmingCharacters(in: .whitespacesAndNewlines),
                        audioFile: audioFile,
                        audioDurationSeconds: audioFile != nil ? (mark.note.audioDuration * 100).rounded() / 100 : nil,
                        transcript: mark.note.transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                        transcriptError: mark.note.transcriptError,
                        bounds: JSONRecord.Bounds(
                            minX: Int(round(tl.minX)),
                            minY: Int(round(tl.minY)),
                            maxX: Int(round(tl.maxX)),
                            maxY: Int(round(tl.maxY))
                        ),
                        points: pts
                    )
                )
            }

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let createdAt = iso.string(from: now)

            let record = JSONRecord(
                id: nitID,
                createdAt: createdAt,
                lassoCount: lassoCount,
                highlightCount: highlightCount,
                overall: overallRecord,
                marks: markRecords,
                files: JSONRecord.Files(
                    readme: "README.md",
                    markdown: "nit.md",
                    json: "nit.json",
                    screenshots: screenshotNames,
                    audio: audioNames
                )
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var jsonData = try encoder.encode(record)
            jsonData.append(0x0A)
            try jsonData.write(to: tmpDir.appendingPathComponent("nit.json"), options: .atomic)

            let markdown = renderMarkdown(record: record)
            try markdown.write(to: tmpDir.appendingPathComponent("nit.md"), atomically: true, encoding: .utf8)

            try nitReadmeContent(nitID: nitID).write(
                to: tmpDir.appendingPathComponent("README.md"),
                atomically: true,
                encoding: .utf8
            )

            try fm.moveItem(at: tmpDir, to: finalDir)
            return SavedNitResult(
                id: nitID,
                directoryURL: finalDir,
                markdownURL: finalDir.appendingPathComponent("nit.md"),
                lassoCount: lassoCount,
                highlightCount: highlightCount
            )
        } catch {
            try? fm.removeItem(at: tmpDir)
            throw error
        }
    }

    private static func quoteBlock(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> \(line)" }
            .joined(separator: "\n")
    }

    private static func renderMarkdown(record: JSONRecord) -> String {
        var lines: [String] = ["# Nit \(record.id)", ""]

        lines.append("- **Created:** `\(record.createdAt)`")
        lines.append("- **Inventory:** \(record.lassoCount) lasso(s), \(record.highlightCount) highlight(s)")

        let ov = record.overall
        if !ov.transcript.isEmpty || !ov.textNote.isEmpty || ov.audioFile != nil || ov.transcriptError != nil {
            lines.append("")
            lines.append("## Overall Note")
            lines.append("")
            if !ov.textNote.isEmpty {
                let label = ov.audioFile.map { "**Note** (from `\($0)`):" } ?? "**Note:**"
                lines.append(label)
                lines.append(quoteBlock(ov.textNote))
                lines.append("")
            } else if !ov.transcript.isEmpty {
                let label = ov.audioFile.map { "**Voice transcript** (`\($0)`):" } ?? "**Voice transcript:**"
                lines.append(label)
                lines.append(quoteBlock(ov.transcript))
                lines.append("")
            } else if let af = ov.audioFile {
                let suffix = ov.transcriptError.map { " — transcription note: \($0)" } ?? " — (empty transcript)"
                lines.append("**Voice audio:** `\(af)`\(suffix)")
                lines.append("")
            }
        }

        if !record.marks.isEmpty {
            lines.append("")
            lines.append("## Marks")
            lines.append("")
            for m in record.marks {
                lines.append("### Mark \(m.number) (\(m.kind.displayName))")
                lines.append("")
                lines.append("- **Screenshot:** `\(m.screenshot)` (\(m.scope.displayName) capture, `\(m.widthPoints)x\(m.heightPoints)` pt @ \(Int(round(m.scale)))x)")

                var ctxParts: [String] = []
                if let app = m.appName, !app.isEmpty {
                    if let bid = m.bundleIdentifier, !bid.isEmpty {
                        ctxParts.append("`\(app)` (`\(bid)`)")
                    } else {
                        ctxParts.append("`\(app)`")
                    }
                }
                if let wt = m.windowTitle, !wt.isEmpty {
                    ctxParts.append("window `\(wt)`")
                }
                if !ctxParts.isEmpty {
                    lines.append("- **Context:** \(ctxParts.joined(separator: " — "))")
                }

                if !m.textNote.isEmpty {
                    let label = m.audioFile.map { "- **Note** (`\($0)`):" } ?? "- **Note:**"
                    lines.append(label)
                    for q in quoteBlock(m.textNote).split(separator: "\n", omittingEmptySubsequences: false) {
                        lines.append("  \(q)")
                    }
                    if !m.transcript.isEmpty && !m.textNote.contains(m.transcript) {
                        lines.append("- **Voice transcript:**")
                        for q in quoteBlock(m.transcript).split(separator: "\n", omittingEmptySubsequences: false) {
                            lines.append("  \(q)")
                        }
                    }
                } else if !m.transcript.isEmpty {
                    let label = m.audioFile.map { "- **Voice transcript** (`\($0)`):" } ?? "- **Voice transcript:**"
                    lines.append(label)
                    for q in quoteBlock(m.transcript).split(separator: "\n", omittingEmptySubsequences: false) {
                        lines.append("  \(q)")
                    }
                } else if let af = m.audioFile {
                    let suffix = m.transcriptError.map { " (transcription note: \($0))" } ?? " (empty transcript)"
                    lines.append("- **Voice audio:** `\(af)`\(suffix)")
                } else {
                    lines.append("- *(Visual highlight only — no attached note)*")
                }

                if !m.points.isEmpty {
                    lines.append("- **Bounds:** `x: \(m.bounds.minX)..\(m.bounds.maxX), y: \(m.bounds.minY)..\(m.bounds.maxY)` pt (top-left origin on `\(m.screenshot)`)")
                }
                lines.append("")
            }
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    static func listNits(in outputDir: URL) -> [SavedNitSummary] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: outputDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [SavedNitSummary] = []
        let decoder = JSONDecoder()

        for entry in entries.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let jsonURL = entry.appendingPathComponent("nit.json")
            let mdURL = entry.appendingPathComponent("nit.md")
            guard let data = try? Data(contentsOf: jsonURL),
                  let record = try? decoder.decode(JSONRecord.self, from: data) else {
                continue
            }

            let snippetCandidates: [String] = [
                record.overall.transcript,
                record.overall.textNote,
            ] + record.marks.flatMap { [$0.transcript, $0.textNote] }
            let firstSnippet = snippetCandidates
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "\(record.marks.count) mark(s)"

            results.append(
                SavedNitSummary(
                    id: record.id,
                    directoryURL: entry,
                    markdownURL: mdURL,
                    createdAt: record.createdAt,
                    lassoCount: record.lassoCount,
                    highlightCount: record.highlightCount,
                    preview: firstSnippet
                )
            )
        }
        return results
    }
}
