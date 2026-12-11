import Foundation

/// A deterministic vocabulary: unknown words never change the recipe.
enum RecipeParser {
    static func apply(_ text: String, to settings: inout Settings, dualLayer: inout DualLayerMode) -> String? {
        let tokens = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var receipts: [String] = []
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            let next = i + 1 < tokens.count ? tokens[i + 1] : ""
            if next == "cols", let columns = Int(token) {
                settings.cols = min(500, max(24, columns))
                receipts.append("\(settings.cols) columns")
                i += 2
                continue
            }
            switch token {
            case "poster", "banner", "reaction":
                let job: Job = token == "poster" ? .poster : token == "banner" ? .banner : .reaction
                settings = Settings.defaults(for: job)
                receipts.append(job.rawValue)
            case "clean", "reset":
                settings = Settings.defaults(for: settings.job)
                dualLayer = .off
                receipts.append("Reset to defaults")
            case "subject" where next == "ascii", "bg" where next == "ascii":
                dualLayer = token == "subject" ? .subjectAscii : .bgAscii
                receipts.append(dualLayer.rawValue)
                i += 1
            case "normal": dualLayer = .off; receipts.append("Normal")
            case "blue" where next == "noise":
                settings.binChoice = .blueNoise; receipts.append("Blue noise"); i += 1
            case "fs", "floyd": settings.binChoice = .fs; receipts.append("FS")
            case "dark", "paper": settings.dark = token == "dark"; receipts.append(token.capitalized)
            case "invert": settings.invert.toggle(); receipts.append(settings.invert ? "Inverted" : "Ink restored")
            default:
                if let dialect = DialectChoice.allCases.first(where: { $0.rawValue.lowercased() == token }) {
                    settings.dialect = dialect; receipts.append(dialect.rawValue)
                } else if let bin = BinChoice.allCases.first(where: { $0.rawValue.lowercased() == token }) {
                    settings.binChoice = bin; receipts.append(bin.rawValue)
                } else if let colour = ColourChoice.allCases.first(where: { $0.rawValue.lowercased() == token }) {
                    settings.colour = colour; receipts.append(colour.rawValue + " colour")
                } else if let destination = Destination.allCases.first(where: { $0.rawValue.lowercased() == token }) {
                    settings.destination = destination
                    if let delivery = destination.delivery { settings.delivery = delivery }
                    if let format = destination.format { settings.textFormat = format }
                    receipts.append(destination.rawValue)
                } else if let columns = Int(token), next == "cols" || [80, 160, 300, 500].contains(columns) {
                    settings.cols = min(500, max(24, columns))
                    receipts.append("\(settings.cols) columns")
                    if next == "cols" { i += 1 }
                }
            }
            i += 1
        }
        return receipts.isEmpty ? nil : receipts.joined(separator: ", ")
    }
}
