import Foundation

struct RecorderSpeechRuntime: Sendable {
    let environment: [String: String]
    let applicationRoots: [URL]

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         applicationRoots: [URL] = FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask])) {
        self.environment = environment
        self.applicationRoots = applicationRoots
    }

    private func configured(_ key: String) -> URL? {
        guard let value = environment[key], !value.isEmpty else { return nil }
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
    }

    private func python(in bin: URL) -> URL? {
        let files = FileManager.default
        let names = ((try? files.contentsOfDirectory(atPath: bin.path)) ?? [])
            .filter { $0.range(of: #"^python3\.[0-9]+$"#, options: .regularExpression) != nil }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        return (["python3"] + names + ["python"]).map { bin.appendingPathComponent($0) }
            .first { files.isExecutableFile(atPath: $0.path) }
    }

    func captionPython(root: URL) -> URL? {
        if let override = configured("RECORDER_CAPTION_PYTHON") {
            return FileManager.default.isExecutableFile(atPath: override.path) ? override : nil
        }
        return python(in: root.appendingPathComponent("python/bin"))
    }

    func captionModel(root: URL, engine: LiveTranscriptEngine) -> URL {
        let large = engine == .qwenHK17
        return configured(large ? "RECORDER_CAPTION_MODEL_17" : "RECORDER_CAPTION_MODEL_06") ??
            root.deletingLastPathComponent().appendingPathComponent(large ? "Qwen HK 1.7B v2.1" : "Qwen HK 0.6B 1")
    }

    struct Alignment {
        let python: URL
        let packages: URL?
        let model: URL
    }

    func alignment(support: URL) -> Alignment? {
        let files = FileManager.default
        let model = configured("RECORDER_ALIGNMENT_MODEL") ??
            support.appendingPathComponent("Alignment Models/" + QwenTranscriptReviewAligner.modelName)
        guard files.isReadableFile(atPath: model.appendingPathComponent("config.json").path) else { return nil }
        let packages = configured("RECORDER_ALIGNMENT_PACKAGES")
        if let packages, !files.isReadableFile(atPath: packages.path) { return nil }
        if let explicit = configured("RECORDER_ALIGNMENT_PYTHON") {
            return files.isExecutableFile(atPath: explicit.path) ? Alignment(python: explicit, packages: packages, model: model) : nil
        }
        if let local = python(in: support.appendingPathComponent("Alignment Runtime/bin")) {
            return Alignment(python: local, packages: packages, model: model)
        }
        for root in applicationRoots {
            let runtimes = root.appendingPathComponent("oMLX.app/Contents/Resources/Python")
            let names = (try? files.contentsOfDirectory(atPath: runtimes.path)) ?? []
            for name in names.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending })
                where name.range(of: #"^cpython-3\.[0-9]+$"#, options: .regularExpression) != nil {
                let version = name.dropFirst("cpython-".count)
                let modules = packages ?? runtimes.appendingPathComponent("framework-mlx-base/lib/python" + version + "/site-packages")
                if let executable = python(in: runtimes.appendingPathComponent(name + "/bin")),
                   files.isReadableFile(atPath: modules.path) {
                    return Alignment(python: executable, packages: modules, model: model)
                }
            }
        }
        return nil
    }
}
