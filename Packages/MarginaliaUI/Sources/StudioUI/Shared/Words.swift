import Foundation

extension Date {
    var ago: String { timeIntervalSinceNow > -60 ? String(localized: "just now") : formatted(.relative(presentation: .named)) }
}

extension String {
    var capitalizedFirst: String { prefix(1).localizedUppercase + dropFirst() }
}
