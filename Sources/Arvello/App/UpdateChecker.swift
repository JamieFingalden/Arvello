import Foundation
import Observation

enum ReleaseVersion {
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let next = parse(candidate), let installed = parse(current) else { return false }
        if next.numbers != installed.numbers {
            return installed.numbers.lexicographicallyPrecedes(next.numbers)
        }
        if next.suffix.isEmpty || installed.suffix.isEmpty {
            return next.suffix.isEmpty && !installed.suffix.isEmpty
        }
        return next.suffix.compare(installed.suffix, options: .numeric) == .orderedDescending
    }

    fileprivate static func parse(_ version: String) -> (numbers: [Int], suffix: String)? {
        var value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        let parts = value.prefix { $0 != "+" }.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        var numbers: [Int] = []
        for component in parts[0].split(separator: ".", omittingEmptySubsequences: false) {
            guard let number = Int(component), number >= 0 else { return nil }
            numbers.append(number)
        }
        // 省略的末尾版本位按零处理，例如 1.2 与 1.2.0 等价。
        while numbers.last == 0 { numbers.removeLast() }
        let suffix = parts.count == 2 ? parts[1].lowercased() : ""
        guard parts.count == 1 || !suffix.isEmpty else { return nil }
        return (numbers, suffix)
    }
}

@MainActor
@Observable
final class UpdateChecker {
    enum Status: Equatable, Sendable {
        case idle, checking
        case upToDate(current: String)
        case available(latest: String, url: URL, notes: String)
        case failed(String)
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlURL: URL
        let body: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case body
        }
    }

    let currentVersion: String
    private(set) var status: Status = .idle
    private let requestData: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(requestData: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
        try await URLSession.shared.data(for: $0)
    }) {
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        currentVersion = version.isEmpty ? "0.3.0" : version
        self.requestData = requestData
    }

    func checkForUpdates() async {
        guard status != .checking else { return }
        status = .checking
        let url = URL(string: "https://api.github.com/repos/JamieFingalden/Arvello/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Arvello/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await requestData(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                status = .failed(String(localized: "GitHub 未能返回最新版本，请稍后重试。"))
                return
            }
            guard let release = try? JSONDecoder().decode(Release.self, from: data),
                  ReleaseVersion.parse(release.tagName) != nil,
                  release.htmlURL.scheme == "https", release.htmlURL.host == "github.com",
                  release.htmlURL.path.lowercased().hasPrefix("/jamiefingalden/arvello/releases/") else {
                status = .failed(String(localized: "GitHub 返回的版本信息或下载地址无效。"))
                return
            }
            if ReleaseVersion.isNewer(release.tagName, than: currentVersion) {
                status = .available(latest: release.tagName, url: release.htmlURL, notes: release.body ?? "")
            } else {
                status = .upToDate(current: currentVersion)
            }
        } catch {
            status = .failed(String(localized: "无法连接 GitHub，请检查网络后重试。"))
        }
    }
}
