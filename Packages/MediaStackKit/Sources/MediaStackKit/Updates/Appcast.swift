import Foundation

/// Одна запись релиза из appcast Sparkle.
struct AppcastItem: Sendable, Equatable, Identifiable {
    var title: String
    /// Номер сборки (`sparkle:version`). Сравнивается именно это значение.
    var buildVersion: String
    /// Человекочитаемая версия (`sparkle:shortVersionString`), если есть.
    var shortVersion: String?
    var downloadURL: URL
    var releaseNotesURL: URL?
    var publishedAt: Date?
    var minimumSystemVersion: String?
    var channel: String?
    var edSignature: String?
    var length: Int?

    var id: String { buildVersion }
    var displayVersion: String { shortVersion ?? buildVersion }
}

enum AppcastError: Error, Equatable, Sendable, LocalizedError {
    case malformedXML(String)
    case missingChannelItem(String)
    case empty

    var errorDescription: String? {
        switch self {
        case let .malformedXML(message):
            return MSLocalization.text(
                "Не удалось разобрать appcast: \(message)",
                "Failed to parse the appcast: \(message)"
            )
        case let .missingChannelItem(version):
            return MSLocalization.text(
                "В appcast нет сборки \(version).",
                "The appcast has no build \(version)."
            )
        case .empty:
            return MSLocalization.text(
                "Appcast не содержит ни одной сборки.",
                "The appcast contains no builds."
            )
        }
    }
}

/// Минимальный читатель appcast из Sparkle 2.
///
/// Извлекаются только поля, которые приложение отображает и проверяет.
/// Неизвестные элементы игнорируются, поэтому парсер остаётся совместимым
/// с будущими расширениями Sparkle.
enum Appcast {
    static func parse(data: Data) throws -> [AppcastItem] {
        let document: XMLDocument
        do {
            document = try XMLDocument(data: data, options: [])
        } catch {
            throw AppcastError.malformedXML(error.localizedDescription)
        }
        let nodes: [XMLElement]
        if let items = try? document.nodes(forXPath: "//item") {
            nodes = items.compactMap { $0 as? XMLElement }
        } else {
            nodes = []
        }
        guard !nodes.isEmpty else { throw AppcastError.empty }

        return nodes.compactMap { item in
            guard let enclosure = item.elements(forName: "enclosure").first,
                  let urlString = value(of: enclosure, name: "url"),
                  let url = URL(string: urlString) else { return nil }

            let build = sparkleValue(item, name: "version")
                ?? value(of: item, name: "version")
                ?? item.elements(forName: "title").first?.stringValue
                ?? ""
            guard !build.isEmpty else { return nil }

            let downloadLength = value(of: enclosure, name: "length").flatMap(Int.init)
            let notes = sparkleValue(item, name: "releaseNotesLink")
                .flatMap(URL.init(string:))
                ?? value(of: item, name: "link").flatMap(URL.init(string:))

            return AppcastItem(
                title: item.elements(forName: "title").first?.stringValue ?? build,
                buildVersion: build,
                shortVersion: sparkleValue(item, name: "shortVersionString"),
                downloadURL: url,
                releaseNotesURL: notes,
                publishedAt: value(of: item, name: "pubDate").flatMap(parseDate),
                minimumSystemVersion: sparkleValue(item, name: "minimumSystemVersion"),
                channel: sparkleValue(item, name: "channel"),
                edSignature: value(of: enclosure, name: "sparkle:edSignature"),
                length: downloadLength
            )
        }
    }

    /// Самая новая запись для запрошенного канала, без учёта пререлизов,
    /// не относящихся к каналу stable.
    static func latest(
        in items: [AppcastItem],
        channel: UpdateChannel
    ) -> AppcastItem? {
        let filtered = items.filter { item in
            switch channel {
            case .stable:
                return item.channel == nil || item.channel == "stable"
                    || (item.shortVersion ?? item.buildVersion).contains("-") == false
            case .beta:
                return true
            }
        }
        return filtered.max { lhs, rhs in
            version(lhs) < version(rhs)
        }
    }

    static func version(_ item: AppcastItem) -> SemanticVersion {
        SemanticVersion(item.shortVersion ?? item.buildVersion)
            ?? SemanticVersion(item.buildVersion)
            ?? SemanticVersion("0.0.0")!
    }

    // MARK: - Вспомогательные функции XML

    private static func value(of element: XMLElement, name: String) -> String? {
        element.attribute(forName: name)?.stringValue
            ?? element.elements(forName: name).first?.stringValue
    }

    /// В этой версии Foundation атрибуты с пространством имён Sparkle хранятся
    /// с локальным именем, но полная форма сохраняется как запасной вариант.
    private static func sparkleValue(_ item: XMLElement, name: String) -> String? {
        let candidates = [
            "sparkle:\(name)",
            name,
        ]
        for attributeName in candidates {
            if let value = item.attribute(forName: attributeName)?.stringValue,
               !value.isEmpty {
                return value
            }
        }
        for childName in candidates {
            if let value = item.elements(forName: childName).first?.stringValue,
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "yyyy-MM-dd'T'HH:mm:ssZ",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
}

/// Результат проверки канала обновления приложения.
struct AppUpdate: Sendable, Equatable {
    var item: AppcastItem
    var installedVersion: String

    var isNewer: Bool {
        Appcast.version(item) > (SemanticVersion(installedVersion) ?? SemanticVersion("0.0.0")!)
    }
}

/// Загружает и сравнивает подписанный appcast. Транспорт внедряется,
/// поэтому UI и тесты не зависят от сети.
struct AppUpdateChecker: Sendable {
    var feedURL: URL
    var installedVersion: String
    var channel: UpdateChannel
    var transport: @Sendable (URL) async throws -> Data

    init(
        feedURL: URL,
        installedVersion: String,
        channel: UpdateChannel = .stable,
        transport: @escaping @Sendable (URL) async throws -> Data = { url in
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw HTTPError.status(code: http.statusCode, body: "")
            }
            return data
        }
    ) {
        self.feedURL = feedURL
        self.installedVersion = installedVersion
        self.channel = channel
        self.transport = transport
    }

    func check() async throws -> AppUpdate? {
        let data = try await transport(feedURL)
        let items = try Appcast.parse(data: data)
        guard let latest = Appcast.latest(in: items, channel: channel) else { return nil }
        let update = AppUpdate(item: latest, installedVersion: installedVersion)
        return update.isNewer ? update : nil
    }
}
