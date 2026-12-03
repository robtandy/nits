import CoreGraphics
import Foundation

/// Atomic persistence for captured issues in `<outputDir>/NNN-YYYYMMDD-HHMMSS/`
/// plus an auto-generated `<outputDir>/README.md` for coding agents.
enum IssueStore {

    struct ScreenshotInput {
        let filename: String
        let displayID: CGDirectDisplayID
        let widthPoints: Int
        let heightPoints: Int
        let scale: CGFloat
        let pngData: Data
    }

    struct SavedIssueResult {
        let id: String
        let directoryURL: URL
        let markdownURL: URL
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
        struct DisplayInfo: Codable {
            let screenshot: String
            let displayID: UInt32
            let widthPoints: Int
            let heightPoints: Int
            let scale: Double
        }
        struct Overall: Codable {
            let textNote: String
            let audioFile: String?
            let audioDurationSeconds: Double?
            let transcript: String
            let transcriptError: String?
        }
        struct Region: Codable {
            let id: String
            let number: Int
            let screenshot: String
            let textNote: String
            let audioFile: String?
            let audioDurationSeconds: Double?
            let transcript: String
            let transcriptError: String?
            let bounds: Bounds
            let points: [Point]
        }
        struct Files: Codable {
            let markdown: String
            let json: String
            let screenshots: [String]
            let audio: [String]
        }

        let id: String
        let createdAt: String
        let frontmostApp: FrontmostAppInfo?
        let displays: [DisplayInfo]
        let overall: Overall
        let regions: [Region]
        let files: Files
    }

    static let directoryReadmeContent = """
    # nits-found

    This directory was created by **[Nits](https://github.com/robtandy/nits)**, a macOS screen-annotation app for lassoing UI areas, attaching voice/text notes, and handing visual feedback to coding agents.

    ## Directory layout

    Each numbered subdirectory is one captured issue, sorted chronologically:

    ```text
    nits-found/
    ├── README.md                  # This file
    ├── 001-YYYYMMDD-HHMMSS/
    │   ├── issue.md               # Start here: summary, transcripts, typed notes, coordinates
    │   ├── issue.json             # Full structured metadata
    │   ├── screenshot.png         # Annotated Retina screenshot with numbered red lassos (1, 2, ...)
    │   ├── audio-overall.wav      # Optional overall voice recording
    │   └── audio-region-1.wav     # Optional per-lasso voice recording(s)
    └── 002-YYYYMMDD-HHMMSS/
        └── ...
    ```

    ## How to interpret this directory (for coding agents)

    1. **Read `issue.md` first** inside each `NNN-*/` folder. It lists:
       - The **active application** and display dimensions at capture time.
       - Any **Overall Note** (on-device voice transcript and/or typed note).
       - Numbered **`### Region N`** entries corresponding to each lasso drawn on the screen, including its voice transcript, typed note, and top-left pixel/point bounds.
    2. **Inspect `screenshot.png`** alongside `issue.md`. Each red lasso has a numbered circle (`1`, `2`, `3`, …) that maps directly to `### Region 1`, `### Region 2`, `### Region 3`, etc.
    3. **Use `issue.json`** if you need exact stroke points or structured bounds.
    4. **Ignore `.wav` files** unless a transcript appears unclear or failed speech recognition.
    5. **Apply the requested edits** to the relevant source files and summarize what you changed per issue ID.
    """

    static func defaultOutputDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("nits-found", isDirectory: true)
    }

    static func ensureDirectoryReadme(in outputDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let readmeURL = outputDir.appendingPathComponent("README.md")
        if !fm.fileExists(atPath: readmeURL.path) {
            try directoryReadmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
        }
    }

    static func nextIssueID(in outputDir: URL, date: Date = Date()) -> String {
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

    static func saveIssue(
        to outputDir: URL,
        frontmostApp: FrontmostAppInfo?,
        screenshots: [ScreenshotInput],
        screenshotNameByDisplay: [CGDirectDisplayID: String],
        overall: NoteAttachment,
        regions: [LassoRegion]
    ) throws -> SavedIssueResult {
        let fm = FileManager.default
        try ensureDirectoryReadme(in: outputDir)

        let now = Date()
        let issueID = nextIssueID(in: outputDir, date: now)
        let tmpDir = outputDir.appendingPathComponent(".tmp-\(issueID)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let finalDir = outputDir.appendingPathComponent(issueID, isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        do {
            var screenshotNames: [String] = []
            var displayInfos: [JSONRecord.DisplayInfo] = []
            for shot in screenshots {
                let dest = tmpDir.appendingPathComponent(shot.filename)
                try shot.pngData.write(to: dest, options: .atomic)
                screenshotNames.append(shot.filename)
                displayInfos.append(
                    JSONRecord.DisplayInfo(
                        screenshot: shot.filename,
                        displayID: shot.displayID,
                        widthPoints: shot.widthPoints,
                        heightPoints: shot.heightPoints,
                        scale: Double(shot.scale)
                    )
                )
            }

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

            var regionRecords: [JSONRecord.Region] = []
            for (index, region) in regions.enumerated() {
                let number = index + 1
                var audioFile: String?
                if let srcAudio = region.note.audioURL, fm.fileExists(atPath: srcAudio.path) {
                    let fname = "audio-region-\(number).wav"
                    try fm.copyItem(at: srcAudio, to: tmpDir.appendingPathComponent(fname))
                    audioFile = fname
                    audioNames.append(fname)
                }

                let tl = region.topLeftBounds
                let shotFile = screenshotNameByDisplay[region.displayID] ?? (screenshotNames.first ?? "screenshot.png")
                let pts = region.points.map { p in
                    JSONRecord.Point(
                        x: (Double(p.x) * 10).rounded() / 10,
                        y: (Double(region.screenSize.height - p.y) * 10).rounded() / 10
                    )
                }

                regionRecords.append(
                    JSONRecord.Region(
                        id: region.id,
                        number: number,
                        screenshot: shotFile,
                        textNote: region.note.textNote.trimmingCharacters(in: .whitespacesAndNewlines),
                        audioFile: audioFile,
                        audioDurationSeconds: audioFile != nil ? (region.note.audioDuration * 100).rounded() / 100 : nil,
                        transcript: region.note.transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                        transcriptError: region.note.transcriptError,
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
                id: issueID,
                createdAt: createdAt,
                frontmostApp: frontmostApp,
                displays: displayInfos,
                overall: overallRecord,
                regions: regionRecords,
                files: JSONRecord.Files(
                    markdown: "issue.md",
                    json: "issue.json",
                    screenshots: screenshotNames,
                    audio: audioNames
                )
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var jsonData = try encoder.encode(record)
            jsonData.append(0x0A)
            try jsonData.write(to: tmpDir.appendingPathComponent("issue.json"), options: .atomic)

            let markdown = renderMarkdown(record: record)
            try markdown.write(to: tmpDir.appendingPathComponent("issue.md"), atomically: true, encoding: .utf8)

            try fm.moveItem(at: tmpDir, to: finalDir)
            return SavedIssueResult(
                id: issueID,
                directoryURL: finalDir,
                markdownURL: finalDir.appendingPathComponent("issue.md")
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
        var lines: [String] = ["# Issue \(record.id)", ""]

        lines.append("- **Created:** `\(record.createdAt)`")
        if let app = record.frontmostApp {
            if let bid = app.bundleIdentifier {
                lines.append("- **Active app:** `\(app.name)` (`\(bid)`)")
            } else {
                lines.append("- **Active app:** `\(app.name)`")
            }
        }
        for d in record.displays {
            lines.append("- **Screenshot:** `\(d.screenshot)` (`\(d.widthPoints)x\(d.heightPoints)` pt @ \(Int(round(d.scale)))x — red lassos are numbered to match the regions below)")
        }

        let ov = record.overall
        if !ov.transcript.isEmpty || !ov.textNote.isEmpty || ov.audioFile != nil || ov.transcriptError != nil {
            lines.append("")
            lines.append("## Overall Note")
            lines.append("")
            if !ov.transcript.isEmpty {
                let label = ov.audioFile.map { "**Voice transcript** (`\($0)`):" } ?? "**Voice transcript:**"
                lines.append(label)
                lines.append(quoteBlock(ov.transcript))
                lines.append("")
            } else if let af = ov.audioFile {
                let suffix = ov.transcriptError.map { " — transcription note: \($0)" } ?? " — (empty transcript)"
                lines.append("**Voice audio:** `\(af)`\(suffix)")
                lines.append("")
            }
            if !ov.textNote.isEmpty {
                lines.append("**Typed note:**")
                lines.append(quoteBlock(ov.textNote))
                lines.append("")
            }
        }

        if !record.regions.isEmpty {
            lines.append("")
            lines.append("## Regions")
            lines.append("")
            for r in record.regions {
                lines.append("### Region \(r.number)")
                lines.append("")
                if !r.transcript.isEmpty {
                    let label = r.audioFile.map { "- **Voice transcript** (`\($0)`):" } ?? "- **Voice transcript:**"
                    lines.append(label)
                    for q in quoteBlock(r.transcript).split(separator: "\n", omittingEmptySubsequences: false) {
                        lines.append("  \(q)")
                    }
                } else if let af = r.audioFile {
                    let suffix = r.transcriptError.map { " (transcription note: \($0))" } ?? " (empty transcript)"
                    lines.append("- **Voice audio:** `\(af)`\(suffix)")
                }

                if !r.textNote.isEmpty {
                    lines.append("- **Typed note:**")
                    for q in quoteBlock(r.textNote).split(separator: "\n", omittingEmptySubsequences: false) {
                        lines.append("  \(q)")
                    }
                }

                if r.transcript.isEmpty && r.audioFile == nil && r.textNote.isEmpty {
                    lines.append("- *(Visual highlight only — no attached note)*")
                }

                lines.append("- **Bounds:** `x: \(r.bounds.minX)..\(r.bounds.maxX), y: \(r.bounds.minY)..\(r.bounds.maxY)` pt (top-left origin on `\(r.screenshot)`)")
                lines.append("")
            }
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    static func listIssues(in outputDir: URL) -> [SavedIssueSummary] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: outputDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [SavedIssueSummary] = []
        let decoder = JSONDecoder()

        for entry in entries.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let jsonURL = entry.appendingPathComponent("issue.json")
            let mdURL = entry.appendingPathComponent("issue.md")
            guard let data = try? Data(contentsOf: jsonURL),
                  let record = try? decoder.decode(JSONRecord.self, from: data) else {
                continue
            }

            let snippetCandidates: [String] = [
                record.overall.transcript,
                record.overall.textNote,
            ] + record.regions.flatMap { [$0.transcript, $0.textNote] }
            let firstSnippet = snippetCandidates
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "\(record.regions.count) visual highlight(s)"

            results.append(
                SavedIssueSummary(
                    id: record.id,
                    directoryURL: entry,
                    markdownURL: mdURL,
                    createdAt: record.createdAt,
                    regionCount: record.regions.count,
                    preview: firstSnippet
                )
            )
        }
        return results
    }
}
