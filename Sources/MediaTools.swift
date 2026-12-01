import AppKit
import SwiftUI

@MainActor
final class WorkInfoModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var document = ""
    @Published private(set) var savedURL: URL?
    @Published private(set) var matches = [WorkRecord]()
    @Published private(set) var busy = false
    @Published private(set) var status = "작품 정보를 볼 영상을 먼저 열어 주세요."
    @Published private(set) var error = ""
    private(set) var movie: URL?
    private var identity: WorkIdentity?
    private var task: Task<Void, Never>?
    private let api: MediaAPI
    private let key: () throws -> String?
    private let preferences: OpenAIPreferences
    private var matchedArticle: URL?

    init(api: MediaAPI = MediaAPI(), key: @escaping () throws -> String? = OpenAIKey.read, preferences: OpenAIPreferences) {
        self.api = api
        self.key = key
        self.preferences = preferences
    }

    var wikiURL: URL? {
        if let matchedArticle, !document.isEmpty { return matchedArticle }
        if let identity, query == identity.search {
            return NamuWiki.url(for: identity.title, season: identity.season, year: identity.year)
        }
        return NamuWiki.url(for: query)
    }

    func cancel() {
        task?.cancel()
        task = nil
        if busy { status = "조회를 취소했습니다." }
        busy = false
    }

    private func run(_ status: String, _ operation: @escaping @MainActor () async throws -> Void) {
        cancel()
        self.status = status
        error = ""
        busy = true
        task = Task {
            do { try await operation() } catch {
                if !Task.isCancelled {
                    self.status = ""
                    self.error = error.localizedDescription
                }
            }
            if !Task.isCancelled { self.busy = false }
        }
    }

    func open(movie: URL?) {
        guard self.movie != movie else { return }
        cancel()
        self.movie = movie
        identity = nil
        matchedArticle = nil
        document = ""
        savedURL = nil
        matches = []
        query = ""
        error = ""
        guard let movie else {
            status = "작품 정보를 볼 영상을 먼저 열어 주세요."
            return
        }
        run("저장된 작품 정보 읽는 중") {
            let (id, cache) = try await Task.detached(priority: .userInitiated) {
                let dir = movie.deletingLastPathComponent()
                let siblings =
                    (try? FileManager.default.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                let id = WorkIdentity(
                    movie: movie, siblings: siblings.filter { LocalMedia.videoExtensions.contains($0.pathExtension.lowercased()) })
                for path in id.cacheFiles {
                    if let text = try SidecarFile.read(path) { return (id, (path, text) as (URL, String)?) }
                }
                return (id, nil)
            }.value
            try Task.checkCancellation()
            self.identity = id
            self.query = id.search
            if let (path, text) = cache {
                self.savedURL = path
                self.document = text
                self.status = ""
                return
            }
            guard !id.title.isEmpty else {
                self.status = "검색할 작품명을 입력해 주세요."
                return
            }
            try await self.lookup(id.search, scope: .namuWiki)
        }
    }

    func search(_ scope: WorkLookup.Scope) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard identity != nil, !text.isEmpty else { return }
        matches = []
        run("작품 찾는 중") { try await self.lookup(text, scope: scope) }
    }

    private func lookup(_ query: String, scope: WorkLookup.Scope) async throws {
        guard let identity else { return }
        let credential = try key()
        let model = preferences.model
        var results: [WorkRecord]
        var searched = query
        if let credential {
            var webQuery = (query == identity.search ? identity.year : nil).map { query + " " + String($0) } ?? query
            if scope == .namuWiki, let article = wikiURL, NamuWiki.isArticle(article) {
                webQuery += "\n나무위키 문서 후보 " + article.absoluteString
            }
            status = "작성 중"
            results = try await WorkLookup.web(query: webQuery, scope: scope, season: identity.season, key: credential, model: model, api: api)
        } else {
            guard scope == .web else {
                status = "나무위키 원문을 바로 열 수 있습니다. 소개를 작성하려면 OpenAI 설정에 API 키를 등록해 주세요."
                return
            }
            status = "AniList에서 작품 찾는 중"
            results = try await WorkLookup.anime(query: query, api: api)
            if results.isEmpty, query.range(of: #"[가-힣]"#, options: .regularExpression) != nil {
                let base = query == identity.search ? identity.title : query
                if let native = try? await WorkLookup.japaneseTitle(for: base, api: api) {
                    try Task.checkCancellation()
                    let suffix = query == identity.search ? String(query.dropFirst(base.count)) : ""
                    searched = native + suffix
                    results = try await WorkLookup.anime(query: searched, api: api)
                }
            }
        }
        try Task.checkCancellation()
        matches = results
        if let match = WorkLookup.exact(results, query: searched, year: identity.year)
            ?? (results.count == 1 && !results[0].fromCatalogue && (identity.year == nil || identity.year == results[0].year)
                ? results[0] : nil)
        {
            try await finish(match, credential: credential, model: model)
        } else if results.isEmpty && scope == .namuWiki {
            status = "나무위키에서 작품 내용을 확인하지 못했습니다. 원문을 열거나 웹 검색을 선택해 주세요."
        } else {
            status = results.isEmpty ? "일치하는 작품을 찾지 못했습니다. 원제나 영문 제목으로도 검색할 수 있습니다." : "영상에 해당하는 작품과 시즌을 선택하세요."
        }
    }

    func choose(_ record: WorkRecord, original: Bool = false) {
        run("작성 중") { try await self.finish(record, credential: original ? nil : try self.key(), model: self.preferences.model) }
    }

    private func finish(_ record: WorkRecord, credential: String?, model: OpenAIModel) async throws {
        guard let identity else { return }
        let target = identity.document
        var selected = record
        if selected.guide == nil, let credential {
            status = "작성 중"
            selected.guide = try await WorkLookup.guide(for: record, season: identity.season, key: credential, model: model, api: api)
        }
        try Task.checkCancellation()
        let content = selected.markdown(season: identity.season)
        do {
            // A concurrent lookup or a user's own Markdown takes precedence at publication.
            let saved = try await Task.detached(priority: .userInitiated) {
                if try SidecarFile.create(content, at: target) { return content }
                return try SidecarFile.read(target) ?? content
            }.value
            try Task.checkCancellation()
            matchedArticle = saved == content ? selected.sources.first(where: NamuWiki.isArticle) : nil
            document = saved
            savedURL = target
            matches = []
            status = ""
        } catch {
            try Task.checkCancellation()
            matchedArticle = selected.sources.first(where: NamuWiki.isArticle)
            document = content
            matches = []
            self.error = "작품 정보를 저장할 수 없습니다. " + error.localizedDescription
            status = ""
        }
    }
}

@MainActor
final class OpenAISettingsController: NSObject, NSWindowDelegate {
    private let session: PlayerSession
    private(set) var window: NSWindow?
    init(session: PlayerSession) { self.session = session }

    func show() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let size = NSSize(width: 460, height: 255)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = "OpenAI 설정"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let settings = OpenAISettingsView(preferences: session.aiPreferences, close: { [weak window] in window?.close() })
        let host = NSHostingView(rootView: settings.buttonStyle(.bordered).preferredColorScheme(.dark))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 390, height: 245)
        window.setContentSize(size)
        window.center()
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.level = session.window?.level ?? .normal
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ note: Notification) { window = nil }
}

struct SidebarActions<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], alignment: .leading, spacing: 8) { content }
    }
}

struct SidebarButton: View {
    let title: String
    let expanded: Bool
    let action: () -> Void

    init(_ title: String, expanded: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.expanded = expanded
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 14, weight: .medium))
                .frame(maxWidth: expanded ? .infinity : nil, minHeight: 22)
        }
        .buttonStyle(.bordered).controlSize(.regular)
    }
}

struct SavedFileRow: View {
    let url: URL
    var label: String?

    var body: some View {
        HStack(spacing: 8) {
            if let label { Text(label).font(.caption.weight(.semibold)).fixedSize() }
            Text(url.lastPathComponent)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                .help(url.lastPathComponent)
            SidebarButton("Finder에서 보기", expanded: false) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .fixedSize()
                .accessibilityHint([label, url.lastPathComponent].compactMap { $0 }.joined(separator: " "))
        }
    }
}

private func workInfoText(_ line: String) -> Text {
    Text((try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line))
}

private struct WorkRatingLabel: View {
    let rating: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: rating == nil ? "star" : "star.fill")
                .foregroundStyle(rating == nil ? Color.secondary : Color.yellow).accessibilityHidden(true)
            if let rating {
                Text("평점").fixedSize().foregroundStyle(.secondary)
                workInfoText(rating).fontWeight(.semibold)
            } else {
                Text("평점 \(WorkInfoDocument.noRating)").foregroundStyle(.secondary)
            }
        }.accessibilityElement(children: .combine)
    }
}

struct WorkInfoView: View {
    @ObservedObject var model: WorkInfoModel
    let settings: () -> Void
    @Environment(\.openURL) private var openURL

    private static let titleFont = Font.system(size: 24, weight: .bold)
    private static let headingFont = Font.system(size: 20, weight: .semibold)

    private func lines(_ content: [String]) -> some View {
        ForEach(Array(content.enumerated()), id: \.offset) { _, line in
            if line.hasPrefix("# ") {
                Text(String(line.dropFirst(2))).font(Self.titleFont)
            } else if line.hasPrefix("## ") {
                Text(String(line.dropFirst(3))).font(Self.headingFont).padding(.top, 7)
            } else if !line.isEmpty {
                workInfoText(line.hasPrefix("- ") ? String(line.dropFirst(2)) : line)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.movie == nil {
                    Text(model.status).foregroundStyle(.secondary)
                } else if model.savedURL != nil || !model.document.isEmpty {
                    savedDocument
                } else {
                    search
                }
                if !model.error.isEmpty { Text(model.error).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .id(model.document)
        .font(.system(size: 15))
        .buttonStyle(.bordered).controlSize(.regular)
    }

    @ViewBuilder private var savedDocument: some View {
        let document = WorkInfoDocument(model.document)
        VStack(alignment: .leading, spacing: 7) {
            if let title = document.title {
                Text(verbatim: title).font(Self.titleFont)
                WorkRatingLabel(rating: document.rating).font(.system(size: 17, weight: .medium)).padding(.bottom, 4)
            }
            lines(document.bodyLines)
            if document.spoilerLines.contains(where: { !$0.isEmpty }) {
                Divider().padding(.top, 7)
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 7) { lines(document.spoilerLines) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("스포일러 주의").font(Self.headingFont)
                }
            }
        }
        .font(.system(size: 18)).lineSpacing(4)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
        SidebarActions { wikiButton }
        if let url = model.savedURL {
            Divider()
            SavedFileRow(url: url)
        }
    }

    @ViewBuilder private var search: some View {
        TextField("작품명 또는 원제", text: $model.query).onSubmit { model.search(.namuWiki) }
        SidebarActions {
            wikiButton
            SidebarButton("소개 작성") { model.search(.namuWiki) }.disabled(model.query.isEmpty)
            SidebarButton("웹 검색") { model.search(.web) }.disabled(model.query.isEmpty)
            SidebarButton("OpenAI 설정", action: settings)
        }
        if model.busy {
            progress
        } else {
            if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
            ForEach(model.matches) { record in
                Button {
                    model.choose(record)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.title).font(.system(size: 17, weight: .semibold))
                        if let rating = record.rating { WorkRatingLabel(rating: rating) }
                        if !record.detail.isEmpty { Text(record.detail).foregroundStyle(.secondary) }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                }
                if !model.error.isEmpty && record.fromCatalogue {
                    SidebarButton("AniList 원문으로 저장", expanded: false) { model.choose(record, original: true) }
                }
            }
        }
    }

    @ViewBuilder private var wikiButton: some View {
        if let url = model.wikiURL { SidebarButton("나무위키 열기") { openURL(url) } }
    }

    private var progress: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(model.status).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            SidebarButton("취소", expanded: false, action: model.cancel)
        }
    }
}

private struct OpenAISettingsView: View {
    let preferences: OpenAIPreferences
    let close: () -> Void
    private enum Choice { case appDefault, recommended, custom }
    @Environment(\.openURL) private var openURL
    @ViewState private var input = ""
    @ViewState private var choice = Choice.appDefault
    @ViewState private var modelID = ""
    @ViewState private var showsModels = false
    @ViewState private var hasKey = false
    @ViewState private var error = ""

    private var hasNewKey: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func selectedModel() throws -> OpenAIPreferences.Selection {
        switch choice {
        case .appDefault: return .appDefault
        case .recommended: return .recommended
        case .custom:
            guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MediaToolError("사용할 모델 ID를 입력해 주세요.")
            }
            return .custom(try OpenAIModel(modelID))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("API 키").font(.headline)
                SecureField(hasKey ? "새 API 키" : "OpenAI API 키", text: $input).accessibilityLabel("OpenAI API 키")
                Text("키는 Mac 키체인에 저장되며, 사용료는 연결한 OpenAI 계정에 청구됩니다.").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Picker("작품 정보 · 자막 번역 모델", selection: $choice) {
                    Text("앱 기본값 · \(OpenAIModel.standard.id)").tag(Choice.appDefault)
                    Text("OpenAI 추천 · \(OpenAIModel.recommended.id)").tag(Choice.recommended)
                    Text("직접 선택").tag(Choice.custom)
                }.pickerStyle(.menu)
                if choice == .custom {
                    HStack {
                        TextField("모델 ID", text: $modelID).accessibilityLabel("공통 모델 ID")
                        Button("모델 목록") { showsModels = true }.disabled(!hasKey && !hasNewKey)
                            .popover(isPresented: $showsModels) {
                                AccountModelList(selected: modelID, fetch: availableModels) { id in
                                    modelID = id
                                    showsModels = false
                                }
                            }
                    }
                    Text("웹 검색과 구조화된 출력을 지원하는 텍스트 모델을 선택하세요.").font(.caption).foregroundStyle(.secondary)
                } else if choice == .recommended {
                    Link("OpenAI 모델 가이드", destination: URL(string: "https://developers.openai.com/api/docs/models")!)
                        .font(.caption)
                }
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2).help(error) }
            Spacer(minLength: 0)
            HStack {
                if hasKey {
                    Button("저장된 키 삭제", action: deleteKey)
                } else {
                    Button { openURL(URL(string: "https://platform.openai.com/api-keys")!) } label: {
                        Label("API 키 발급", systemImage: "arrow.up.right")
                    }
                }
                Spacer()
                Button("저장", action: save).keyboardShortcut(.defaultAction)
                    .disabled(!hasNewKey && (try? selectedModel()) == preferences.selection)
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear {
                switch preferences.selection {
                case .appDefault: choice = .appDefault
                case .recommended: choice = .recommended
                case .custom(let model):
                    choice = .custom
                    modelID = model.id
                }
                do { hasKey = try OpenAIKey.read() != nil } catch { self.error = error.localizedDescription }
            }
    }

    private func availableModels() async throws -> [String] {
        let key = try hasNewKey ? OpenAIKey.normalized(input) : OpenAIKey.read()
        guard let key else { throw MediaToolError("모델 목록을 불러오려면 API 키를 입력해 주세요.") }
        return try await MediaAPI().availableModelIDs(key: key)
    }

    private func save() {
        do {
            let selection = try selectedModel()
            if hasNewKey { try OpenAIKey.save(input) }
            preferences.selection = selection
            close()
        } catch { self.error = error.localizedDescription }
    }

    private func deleteKey() {
        do {
            try OpenAIKey.save("")
            close()
        } catch { self.error = error.localizedDescription }
    }
}

private struct AccountModelList: View {
    let selected: String
    let fetch: () async throws -> [String]
    let choose: (String) -> Void
    @ViewState private var ids: [String]?
    @ViewState private var query = ""
    @ViewState private var error = ""
    @ViewState private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("모델 ID 검색", text: $query)
            if !error.isEmpty {
                Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                Button("다시 시도") { attempt += 1 }
            } else if let ids {
                let matches = query.isEmpty ? ids : ids.filter { $0.localizedCaseInsensitiveContains(query) }
                if matches.isEmpty { Text("표시할 모델이 없습니다.").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(matches, id: \.self) { id in
                            Button {
                                choose(id)
                            } label: {
                                HStack {
                                    Text(verbatim: id).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if id == selected { Image(systemName: "checkmark") }
                                }.frame(maxWidth: .infinity)
                            }.help(id)
                        }
                    }
                }
            } else {
                ProgressView("계정 모델 조회 중").controlSize(.small)
            }
        }
        .padding(12).frame(width: 305, height: 235, alignment: .topLeading).buttonStyle(.bordered)
        .task(id: attempt) {
            error = ""
            ids = nil
            do {
                let models = try await fetch()
                try Task.checkCancellation()
                ids = models
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
