//
//  Localization.swift
//  Bilingual localization helper (`en` + `zh-Hans`) compatible with both
//  Xcode and CommandLineTools app bundle builds.
//

import Foundation

enum L10n {
    static func tr(_ key: String, fallback: String? = nil) -> String {
        Bundle.main.localizedString(forKey: key, value: fallback ?? key, table: nil)
    }

    static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let format = tr(key)
        return String(format: format, locale: Locale.current, arguments: args)
    }
}
