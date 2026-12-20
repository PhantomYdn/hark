import CryptoKit
import Darwin
import Foundation

extension GigaAMModel {
    private var assets: [(name: String, sha256: String)] {
        switch self {
        case .rnnt:
            [
                ("encoder.onnx", "ef1de77ba7dc19ce14a730d537a2fef877b5eefbb6f14abd1d2a991cab638d43"),
                ("decoder.onnx", "0125e5301e7993c766149dccaad4c8fdda9581e728bdd1ffecc00c2cb79712a0"),
                ("joiner.onnx", "7f827da91e0663858b729100c6ee729ed6ad767d3d5f558cae2a9eafda77bd37"),
                ("tokens.txt", "4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923"),
            ]
        case .ctc:
            [
                ("model.int8.onnx", "0f61ec8ca69517cb68e24531c5000053b80ab84cf7071cc294571edfae493462"),
                ("tokens.txt", "c6a37fab667d53c37e66835c90083808daa116c3993c5e93ce518b5a3896de6e"),
            ]
        }
    }

    private var source: URL {
        let base = "https://huggingface.co/"
        switch self {
        case .rnnt:
            return URL(string: base + "maxsyomin/gigaam-v4-e2e-rnnt-sherpa-onnx-fp32"
                + "/resolve/4f3cccf3e7b36d191471824898142e5b6e8cb180/")!
        case .ctc:
            return URL(string: base + "ai-babai/gigaam-v4-onnx"
                + "/resolve/d39e2a200f596315acef7003d246b65a73e9a327/ctc-e2e/")!
        }
    }

    var directory: URL {
        let root = ProcessInfo.processInfo.environment["HARK_GIGAAM_MODELS"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? ModelRegistry.modelsDirectory.appendingPathComponent("gigaam", isDirectory: true)
        return root.appendingPathComponent(rawValue, isDirectory: true)
    }

    var isInstalled: Bool {
        assets.allSatisfy {
            let url = directory.appendingPathComponent($0.name)
            let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return info?.isRegularFile == true && (info?.fileSize ?? 0) > 0
                && FileManager.default.isReadableFile(atPath: url.path)
        }
    }

    func localModel(current: GigaAMModel?) -> LocalModel? {
        guard isInstalled else { return nil }
        let size = assets.reduce(0) { total, asset in
            let info = try? directory.appendingPathComponent(asset.name).resourceValues(forKeys: [.fileSizeKey])
            return total + (info?.fileSize ?? 0)
        }
        return LocalModel(name: rawValue, path: directory.path, sizeBytes: size, engine: "gigaam",
            current: current == self)
    }

    func download(force: Bool) throws {
        let fileManager = FileManager.default
        let destination = directory
        if !force && isInstalled {
            Log.notice("\(rawValue) already present at \(destination.path) (use --force to re-download)")
            return
        }

        let stage = destination.deletingLastPathComponent()
            .appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stage) }
        for asset in assets {
            let name = "\(rawValue)/\(asset.name)"
            Log.notice("downloading \(name)")
            let file = try ModelDownloader.fetch(source.appendingPathComponent(asset.name), modelName: name)
            defer { try? fileManager.removeItem(at: file) }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                hash.update(data: data)
            }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == asset.sha256 else {
                throw HarkError.ioError("checksum mismatch for GigaAM model file '\(name)'.")
            }
            try fileManager.moveItem(at: file, to: stage.appendingPathComponent(asset.name))
        }
        // Publish the entire bundle at once, including on forced replacement.
        if renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else {
                throw HarkError.ioError("could not install GigaAM model in '\(destination.path)'.")
            }
            if !force && isInstalled { return }
            guard renamex_np(stage.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw HarkError.ioError("could not replace GigaAM model in '\(destination.path)'.")
            }
        }
        Log.notice("saved \(destination.path)")
    }
}
