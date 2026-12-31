import Foundation

@main
struct SafeCBZHarness {
    static func main() {
        let args = CommandLine.arguments
        let exporting = args.count > 3 && args[1] == "--export"
        guard args.count == 3 || exporting else {
            fputs("Uso: validate_cbz <zip> <destination>\n", stderr)
            exit(2)
        }
        do {
            if exporting {
                try SafeCBZArchive.write(
                    pageURLs: args.dropFirst(3).map { URL(fileURLWithPath: $0) },
                    to: URL(fileURLWithPath: args[2]),
                    convertToPNG: { _ in nil }
                )
                return
            }
            let output = URL(fileURLWithPath: CommandLine.arguments[2])
            try FileManager.default.createDirectory(
                at: output, withIntermediateDirectories: true, attributes: nil
            )
            let result = try SafeCBZArchive.extract(
                archiveURL: URL(fileURLWithPath: CommandLine.arguments[1]),
                into: output
            )
            print("OK:" + String(result.count))
            for entry in result { print(entry) }
        } catch {
            fputs("ERRO: \(error.localizedDescription)\n", stderr)
            exit(3)
        }
    }
}
