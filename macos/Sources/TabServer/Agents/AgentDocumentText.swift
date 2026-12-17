import Foundation
import TabCore

/// Plain text from office documents, notebooks and books an agent can't read itself, written
/// next to the document as `<path>.txt` so a prompt can point at it.
///
/// Word, Excel and PowerPoint files, OpenDocument files and EPUB books are ZIP archives of
/// XML, read with `/usr/bin/unzip` and `XMLParser`; RTF is read by a small parser of its own
/// and notebooks with `JSONSerialization`. Nothing else is run: no Node and no third-party
/// code. A document over `maxInputBytes`, or one that takes past `timeout`, gets no text.
enum AgentDocumentText {
    static let extensions: Set<String> = ["docx", "xlsx", "pptx", "odt", "ods", "odp", "rtf", "epub", "ipynb"]
    /// Larger documents aren't read.
    static let maxInputBytes = 16 * 1024 * 1024
    /// The most text kept, in UTF-8 bytes.
    static let maxOutputBytes = 4 * 1024 * 1024
    /// The most one archive member may expand to.
    static let maxMemberBytes = 64 * 1024 * 1024
    /// How long one document may take.
    static let timeout: TimeInterval = 15
    /// At most two documents are read at once, which bounds the memory their XML takes.
    private static let slots = DispatchSemaphore(value: 2)

    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Whether `url` names a document this reads, by its extension.
    static func handles(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// Where `url`'s text goes.
    static func sidecar(_ url: URL) -> URL { URL(fileURLWithPath: url.path + ".txt") }

    /// The text sidecar of `url`, written now unless it already exists; nil for a document
    /// this doesn't read or couldn't. Blocks, so call it off the sessions queue.
    @discardableResult
    static func ensure(_ url: URL) -> URL? {
        guard handles(url) else { return nil }
        let output = sidecar(url)
        if FileManager.default.fileExists(atPath: output.path) { return output }
        slots.wait()
        defer { slots.signal() }
        if FileManager.default.fileExists(atPath: output.path) { return output }
        do {
            let text = try extract(url)
            try Data(bounded(text).utf8).write(to: output, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
            return output
        } catch {
            ServerLog.error("Couldn't read the text of a .\(url.pathExtension.lowercased()) attachment: \(error.localizedDescription)")
            return nil
        }
    }

    /// `url`'s text.
    static func extract(_ url: URL) throws -> String {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maxInputBytes else { throw Failure("The document is larger than 16 MiB.") }
        let deadline = Date().addingTimeInterval(timeout)
        switch url.pathExtension.lowercased() {
        case "ipynb": return try notebook(Data(contentsOf: url))
        case "rtf": return RTF.text(try Data(contentsOf: url))
        case "docx":
            let archive = Archive(url: url, deadline: deadline)
            let names = try archive.names()
            let parts = ["word/document.xml"] + names.filter { $0.hasPrefix("word/footnotes") || $0.hasPrefix("word/endnotes") }.sorted()
            return try parts.filter(names.contains).map { try XMLText.read(archive.member($0), style: .word) }
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        case "pptx":
            let archive = Archive(url: url, deadline: deadline)
            let slides = try archive.names().filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
                .sorted { number(in: $0) < number(in: $1) }
            return try slides.enumerated().map { index, name in
                "Slide \(index + 1)\n" + (try XMLText.read(archive.member(name), style: .presentation))
            }.joined(separator: "\n\n")
        case "xlsx": return try spreadsheet(Archive(url: url, deadline: deadline))
        case "odt", "ods", "odp":
            return try XMLText.read(Archive(url: url, deadline: deadline).member("content.xml"), style: .openDocument)
        case "epub": return try book(Archive(url: url, deadline: deadline))
        default: throw Failure("Unsupported document type.")
        }
    }

    /// `text` cut to `maxOutputBytes`, at a character boundary.
    static func bounded(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count > maxOutputBytes else { return trimmed }
        return AgentSessions.utf8Prefix(trimmed, bytes: maxOutputBytes - 64) + "\n[The rest of the document was cut.]"
    }

    /// `text`'s first `limit` UTF-8 bytes at most, cut at a character boundary.
    static func bounded(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        return text.utf8.count <= limit ? text : AgentSessions.utf8Prefix(text, bytes: limit)
    }

    private static func number(in name: String) -> Int {
        Int(name.filter(\.isNumber)) ?? 0
    }

    // MARK: Formats

    /// A Jupyter notebook's cells in order, each headed by its kind, with code cells' text output.
    static func notebook(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cells = json["cells"] as? [[String: Any]] else { throw Failure("The notebook has no cells.") }
        func joined(_ value: Any?) -> String {
            if let text = value as? String { return text }
            return (value as? [Any])?.compactMap { $0 as? String }.joined() ?? ""
        }
        return cells.enumerated().map { index, cell in
            let kind = cell["cell_type"] as? String ?? "cell"
            var lines = ["# In [\(index + 1)] (\(kind))", joined(cell["source"])]
            for output in cell["outputs"] as? [[String: Any]] ?? [] {
                let data = output["data"] as? [String: Any]
                let text = output["text"] ?? data?["text/plain"]
                let value = joined(text)
                if !value.isEmpty { lines.append("# Out:\n" + value) }
                if let name = output["ename"] as? String { lines.append("# Error: \(name): \(output["evalue"] as? String ?? "")") }
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Every sheet's rows, cells separated by tabs.
    private static func spreadsheet(_ archive: Archive) throws -> String {
        let names = try archive.names()
        var shared: [String] = []
        if names.contains("xl/sharedStrings.xml") {
            shared = XMLText.sharedStrings(try archive.member("xl/sharedStrings.xml"))
        }
        let sheets = names.filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
            .sorted { number(in: $0) < number(in: $1) }
        return try sheets.enumerated().map { index, name in
            "Sheet \(index + 1)\n" + XMLText.sheet(try archive.member(name), shared: shared)
        }.joined(separator: "\n\n")
    }

    /// An EPUB's chapters in reading order, from its package's spine.
    private static func book(_ archive: Archive) throws -> String {
        let container = try archive.member("META-INF/container.xml")
        guard let package = XMLText.attribute("full-path", of: "rootfile", in: container) else {
            throw Failure("The book names no package.")
        }
        let base = (package as NSString).deletingLastPathComponent
        let opf = try archive.member(package)
        let manifest = XMLText.manifest(opf)
        let names = Set(try archive.names())
        var chapters: [String] = []
        for idref in XMLText.spine(opf) {
            guard let href = manifest[idref]?.removingPercentEncoding else { continue }
            let path = base.isEmpty ? href : base + "/" + href
            guard names.contains(path) else { continue }
            let text = XMLText.read(try archive.member(path), style: .html)
            if !text.isEmpty { chapters.append(text) }
        }
        return chapters.joined(separator: "\n\n")
    }

    // MARK: ZIP

    /// A ZIP archive read with `/usr/bin/unzip`, never extracted to disk.
    struct Archive {
        let url: URL
        let deadline: Date

        private func run(_ arguments: [String]) throws -> Data {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw Failure("Reading the document took too long.") }
            let output = try ProcessRunner.run("/usr/bin/unzip", arguments, environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"],
                                               timeout: left, outputLimit: AgentDocumentText.maxMemberBytes)
            guard output.succeeded else { throw Failure("The document isn't a readable archive.") }
            return output.stdout
        }

        /// The members' names.
        func names() throws -> [String] {
            String(decoding: try run(["-Z1", url.path]), as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        }

        /// One member's bytes. Wildcards in `name` are escaped, so it reads only that member.
        func member(_ name: String) throws -> Data {
            let escaped = name.replacingOccurrences(of: #"([\[\]*?\\])"#, with: #"\\$1"#, options: .regularExpression)
            return try run(["-p", "-qq", url.path, escaped])
        }
    }
}

// MARK: XML

/// Text from the XML of office documents and XHTML, by element names without their prefix.
enum XMLText {
    enum Style { case word, presentation, openDocument, html }

    /// The document's text, paragraphs on lines of their own.
    static func read(_ data: Data, style: Style) -> String {
        let reader = Reader(style: style)
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        // A reader that reached `maxOutputBytes` aborts the parse, which is no malformed XML.
        if parser.parse() || reader.full { return reader.finished }
        // XHTML that isn't well-formed XML, such as one using HTML's named entities.
        return stripped(String(decoding: data, as: UTF8.self))
    }

    /// The most spaces one OpenDocument `text:s` element stands for.
    static let maxSpaceRun = 1024

    /// The spaces of an OpenDocument `<text:s text:c="…"/>`: one by default, at most `maxSpaceRun`.
    static func spaces(_ count: String?) -> Int {
        guard let count else { return 1 }
        return min(max(Int(count) ?? 1, 0), maxSpaceRun)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        let style: Style
        private(set) var text = ""
        /// Whether the text reached `AgentDocumentText.maxOutputBytes`, after which the rest is left out.
        private(set) var full = false
        private var bytes = 0
        private var capturing = 0
        private var skipping = 0
        private weak var parser: XMLParser?

        init(style: Style) { self.style = style }

        /// Adds `string`, as far as `maxOutputBytes` allows; past it, the parse stops.
        private func append(_ string: String) {
            guard !full, !string.isEmpty else { return }
            let size = string.utf8.count
            if bytes + size > AgentDocumentText.maxOutputBytes {
                text += AgentDocumentText.bounded(string, limit: AgentDocumentText.maxOutputBytes - bytes)
                bytes = AgentDocumentText.maxOutputBytes
                full = true
                parser?.abortParsing()
                return
            }
            text += string
            bytes += size
        }

        /// The text with each line's trailing spaces and tabs dropped and at most one blank line
        /// in a row, in one pass: a pattern for trailing spaces would retry every space of a long run.
        var finished: String {
            var lines: [Substring] = []
            var blank = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                var end = line.endIndex
                while end > line.startIndex, [" ", "\t"].contains(line[line.index(before: end)]) { end = line.index(before: end) }
                let trimmed = line[..<end]
                if trimmed.isEmpty, blank { continue }
                blank = trimmed.isEmpty
                lines.append(trimmed)
            }
            return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init)?.lowercased() ?? name }

        private func newline() { if !text.isEmpty, !text.hasSuffix("\n") { append("\n") } }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            self.parser = parser
            guard !full else { return }
            let element = local(name)
            switch style {
            case .word:
                if element == "t" { capturing += 1 }
                if element == "tab" { append("\t") }
                if element == "br" || element == "cr" { append("\n") }
            case .presentation:
                if element == "t" { capturing += 1 }
                if element == "br" { append("\n") }
            case .openDocument:
                if element == "tab" { append("\t") }
                if element == "s" { append(String(repeating: " ", count: XMLText.spaces(attributes["text:c"]))) }
                if element == "line-break" { append("\n") }
                if element == "table-cell", !text.isEmpty, !text.hasSuffix("\n") { append("\t") }
            case .html:
                if ["script", "style", "head"].contains(element) { skipping += 1 }
                if ["p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section", "blockquote", "pre"].contains(element) {
                    newline()
                }
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard !full else { return }
            let element = local(name)
            switch style {
            case .word, .presentation:
                if element == "t" { capturing = max(0, capturing - 1) }
                if element == "p" { append("\n") }
            case .openDocument:
                if element == "p" || element == "h" { newline() }
                if element == "table-row" { append("\n") }
            case .html:
                if ["script", "style", "head"].contains(element) { skipping = max(0, skipping - 1) }
                if ["p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section", "blockquote", "pre"].contains(element) {
                    newline()
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            self.parser = parser
            guard !full else { return }
            switch style {
            case .word, .presentation: if capturing > 0 { append(string) }
            case .openDocument: append(string)
            case .html:
                guard skipping == 0 else { return }
                let collapsed = string.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                if collapsed == " ", text.isEmpty || text.hasSuffix("\n") || text.hasSuffix(" ") { return }
                append(collapsed)
            }
        }
    }

    /// Markup with its tags taken out and common entities read.
    static func stripped(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"(?is)<(script|style|head)\b.*?</\1\s*>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)<(br|/p|/div|/li|/h[1-6]|/tr)\b[^>]*>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        for (entity, value) in ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&amp;": "&"] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        return text.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n\s*\n\s*\n+"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An `.xlsx` shared strings table, each string's runs joined.
    static func sharedStrings(_ data: Data) -> [String] {
        let collector = Collector { element, _ in element == "si" ? .item : element == "t" ? .capture : .none }
        collector.parse(data)
        return collector.items
    }

    /// An `.xlsx` sheet's rows, cells separated by tabs, shared strings looked up.
    static func sheet(_ data: Data, shared: [String]) -> String {
        final class Sheet: NSObject, XMLParserDelegate {
            let shared: [String]
            var rows: [String] = []
            var cells: [String] = []
            var value = ""
            var type = ""
            var capturing = false
            var bytes = 0
            init(shared: [String]) { self.shared = shared }
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                        attributes: [String: String] = [:]) {
                switch name.split(separator: ":").last.map(String.init) ?? name {
                case "row": cells = []
                case "c": type = attributes["t"] ?? ""; value = ""
                case "v", "t": capturing = true
                default: break
                }
            }
            func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                switch name.split(separator: ":").last.map(String.init) ?? name {
                case "v", "t": capturing = false
                case "c":
                    if type == "s", let index = Int(value), shared.indices.contains(index) { cells.append(shared[index]) } else { cells.append(value) }
                case "row":
                    while cells.last?.isEmpty == true { cells.removeLast() }
                    guard !cells.isEmpty else { break }
                    let row = cells.joined(separator: "\t")
                    rows.append(row)
                    bytes += row.utf8.count + 1
                    // Past `maxOutputBytes` the rest would be cut anyway.
                    if bytes > AgentDocumentText.maxOutputBytes { parser.abortParsing() }
                default: break
                }
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if capturing, value.utf8.count < AgentDocumentText.maxOutputBytes { value += string }
            }
        }
        let reader = Sheet(shared: shared)
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return reader.rows.joined(separator: "\n")
    }

    /// The `name` attribute of the first `element`.
    static func attribute(_ name: String, of element: String, in data: Data) -> String? {
        let collector = Collector { candidate, attributes in
            candidate == element && attributes[name] != nil ? .attribute(attributes[name] ?? "") : .none
        }
        collector.parse(data)
        return collector.items.first
    }

    /// An EPUB package's manifest: each item's ID and file.
    static func manifest(_ data: Data) -> [String: String] {
        let collector = Collector { element, attributes in
            guard element == "item", let id = attributes["id"], let href = attributes["href"] else { return .none }
            return .attribute(id + "\u{0}" + href)
        }
        collector.parse(data)
        return Dictionary(collector.items.compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "\u{0}", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }, uniquingKeysWith: { first, _ in first })
    }

    /// An EPUB package's spine: its chapters' item IDs in reading order.
    static func spine(_ data: Data) -> [String] {
        let collector = Collector { element, attributes in
            element == "itemref" ? attributes["idref"].map { .attribute($0) } ?? .none : .none
        }
        collector.parse(data)
        return collector.items
    }

    /// Collects attribute values, or the text of items, as `rule` says for each element.
    private final class Collector: NSObject, XMLParserDelegate {
        enum Action { case none, attribute(String), item, capture }
        let rule: (String, [String: String]) -> Action
        var items: [String] = []
        private var current: String?
        private var capturing = 0

        init(rule: @escaping (String, [String: String]) -> Action) { self.rule = rule }

        func parse(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.shouldResolveExternalEntities = false
            parser.parse()
        }

        private func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            switch rule(local(name), attributes) {
            case .attribute(let value): items.append(value)
            case .item: current = ""
            case .capture: capturing += 1
            case .none: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch rule(local(name), [:]) {
            case .item: if let current { items.append(current) }; current = nil
            case .capture: capturing = max(0, capturing - 1)
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capturing > 0, current != nil { current? += string }
        }
    }
}

// MARK: RTF

/// The text of an RTF document: groups, control words for paragraphs, tabs and characters,
/// and destinations such as the font table and pictures left out.
enum RTF {
    /// Destinations whose text isn't the document's.
    private static let ignored: Set<String> = ["fonttbl", "colortbl", "stylesheet", "info", "pict", "header", "footer",
                                               "headerl", "headerr", "footerl", "footerr", "listtable", "listoverridetable",
                                               "rsidtbl", "generator", "xmlnstbl", "themedata", "colorschememapping",
                                               "latentstyles", "datastore", "fldinst", "object", "filetbl", "revtbl"]

    static func text(_ data: Data) -> String {
        let bytes = [UInt8](data)
        var output: [UInt8] = []
        var scalars = String.UnicodeScalarView()
        func flush() {
            // Bytes not written as `\u` are Windows-1252, RTF's default code page.
            if !output.isEmpty {
                scalars.append(contentsOf: (String(data: Data(output), encoding: .windowsCP1252) ?? "").unicodeScalars)
                output.removeAll()
            }
        }
        struct Group { var skipping: Bool; var unicodeSkip: Int }
        var stack: [Group] = []
        var state = Group(skipping: false, unicodeSkip: 1)
        var pendingSkip = 0
        var index = 0
        func emitByte(_ byte: UInt8) {
            if pendingSkip > 0 { pendingSkip -= 1; return }
            if !state.skipping { output.append(byte) }
        }
        func emitScalar(_ scalar: Unicode.Scalar) {
            guard !state.skipping else { return }
            flush()
            scalars.append(scalar)
        }
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "{"):
                stack.append(state); pendingSkip = 0; index += 1
            case UInt8(ascii: "}"):
                state = stack.popLast() ?? state; pendingSkip = 0; index += 1
            case UInt8(ascii: "\\"):
                index += 1
                guard index < bytes.count else { break }
                let next = bytes[index]
                if next == UInt8(ascii: "'"), index + 2 < bytes.count,
                   let value = UInt8(String(decoding: bytes[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                    emitByte(value); index += 3
                } else if next == UInt8(ascii: "*") {
                    state.skipping = true; index += 1
                } else if (next >= 97 && next <= 122) || (next >= 65 && next <= 90) {
                    var end = index
                    while end < bytes.count, (bytes[end] >= 97 && bytes[end] <= 122) || (bytes[end] >= 65 && bytes[end] <= 90) { end += 1 }
                    let word = String(decoding: bytes[index..<end], as: UTF8.self)
                    var numberEnd = end
                    if numberEnd < bytes.count, bytes[numberEnd] == UInt8(ascii: "-") { numberEnd += 1 }
                    while numberEnd < bytes.count, bytes[numberEnd] >= 48, bytes[numberEnd] <= 57 { numberEnd += 1 }
                    let parameter = Int(String(decoding: bytes[end..<numberEnd], as: UTF8.self))
                    index = numberEnd
                    if index < bytes.count, bytes[index] == UInt8(ascii: " ") { index += 1 }
                    if pendingSkip > 0 { pendingSkip -= 1; continue }
                    switch word {
                    case "par", "line", "sect", "page", "row": emitScalar("\n")
                    case "tab", "cell": emitScalar("\t")
                    case "emdash": emitScalar("\u{2014}")
                    case "endash": emitScalar("\u{2013}")
                    case "bullet": emitScalar("\u{2022}")
                    case "lquote": emitScalar("\u{2018}")
                    case "rquote": emitScalar("\u{2019}")
                    case "ldblquote": emitScalar("\u{201C}")
                    case "rdblquote": emitScalar("\u{201D}")
                    case "uc": state.unicodeSkip = max(0, parameter ?? 1)
                    case "u":
                        if var value = parameter {
                            if value < 0 { value += 65536 }
                            if let scalar = Unicode.Scalar(UInt32(value)) { emitScalar(scalar) }
                            pendingSkip = state.unicodeSkip
                        }
                    default:
                        if ignored.contains(word) { state.skipping = true }
                    }
                } else {
                    // An escaped `\`, `{` or `}`, or a control symbol such as `\~`.
                    if next == UInt8(ascii: "~") { emitScalar("\u{00A0}") } else if next == 10 || next == 13 { emitScalar("\n") }
                    else if next != UInt8(ascii: "-"), next != UInt8(ascii: "_") { emitByte(next) }
                    index += 1
                }
            case 10, 13:
                index += 1
            default:
                emitByte(byte); index += 1
            }
        }
        flush()
        return String(scalars).replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
