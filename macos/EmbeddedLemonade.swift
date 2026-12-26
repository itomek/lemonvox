import Foundation

enum EmbeddedLemonade {
    static func configure() {
        guard let resources = Bundle.main.resourceURL,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let helper = resources.appendingPathComponent("Lemonade/lemond")
        let data = support.appendingPathComponent("\(AppIdentity.running.name)/Lemonade", isDirectory: true)
        lv_lemonade_configure(helper.path, data.path)
    }

    static func route(_ original: URLRequest) async throws -> URLRequest {
        guard let url = original.url,
              url.absoluteString.hasPrefix(DictationConfig.builtInBase + "/") else { return original }
        let connection = await Task.detached {
            var key = [CChar](repeating: 0, count: Int(LV_LEMONADE_KEY_SIZE))
            let port = lv_lemonade_connect(&key)
            return (port, String(cString: key))
        }.value
        try Task.checkCancellation()
        let suffix = url.absoluteString.dropFirst(DictationConfig.builtInBase.count)
        guard connection.0 != 0, let destination = URL(string: "http://127.0.0.1:\(connection.0)/v1\(suffix)") else {
            throw DictationError.serverUnavailable
        }
        var request = original
        request.url = destination
        request.setValue("Bearer \(connection.1)", forHTTPHeaderField: "Authorization")
        return request
    }
}
