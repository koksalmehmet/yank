// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Takes tracking out of a copied link. The rules are `docs/link-cleaning.json`, copied here as data: unwrap
/// known redirect wrappers first, then remove tracking parameters.
public enum LinkCleaner {
    private struct Wrapper {
        let hosts: [String]
        let pathPrefix: String
        let parameters: [String]
    }

    private struct HostRule {
        let hosts: [String]
        let names: Set<String>
        let prefixes: [String]
    }

    private static let maxUnwraps = 5

    private static let googleHosts = [
        "google.com", "google.co.uk", "google.de", "google.fr", "google.es", "google.it", "google.ca",
        "google.com.au", "google.co.jp", "google.nl", "google.com.br", "google.co.in", "google.com.tr"
    ]

    private static let amazonHosts = [
        "amazon.com", "amazon.co.uk", "amazon.de", "amazon.fr", "amazon.it", "amazon.es", "amazon.nl",
        "amazon.ca", "amazon.com.au", "amazon.co.jp", "amazon.in", "amazon.com.mx", "amazon.com.br"
    ]

    private static let commonNames: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "gbraid", "wbraid", "msclkid", "twclid", "ttclid", "yclid",
        "li_fat_id", "epik", "scid", "mc_cid", "mc_eid", "igshid", "_hsenc", "_hsmi", "__hssc", "__hstc",
        "__hsfp", "hsctatracking", "mkt_tok", "vero_id", "vero_conv", "oly_enc_id", "oly_anon_id", "_ga",
        "_gl", "s_cid", "icid", "pk_campaign", "pk_kwd", "pk_source", "pk_medium", "pk_content",
        "piwik_campaign", "piwik_kwd", "ml_subscriber", "ml_subscriber_hash", "rb_clickid", "sb_referrer"
    ]

    private static let commonPrefixes = ["utm_", "hsa_", "mtm_", "matomo_"]

    private static let hostRules: [HostRule] = [
        HostRule(hosts: ["youtube.com", "youtu.be", "youtube-nocookie.com"], names: ["si", "pp", "feature"], prefixes: []),
        HostRule(hosts: ["open.spotify.com", "spotify.link"], names: ["si", "nd", "dlsi"], prefixes: []),
        HostRule(hosts: ["twitter.com", "x.com"], names: ["s", "t", "ref_src", "ref_url", "cxt"], prefixes: []),
        HostRule(hosts: ["instagram.com"], names: ["igsh", "igshid", "img_index"], prefixes: []),
        HostRule(hosts: ["facebook.com", "messenger.com"],
                 names: ["mibextid", "rdid", "sfnsn", "__tn__", "__xts__", "refsrc"], prefixes: ["__cft__"]),
        HostRule(hosts: ["linkedin.com"],
                 names: ["trackingid", "refid", "originalsubdomain", "lipi", "midtoken", "midsig", "eid"],
                 prefixes: ["trk"]),
        HostRule(hosts: ["reddit.com", "redd.it"], names: ["share_id", "ref", "ref_source", "rdt"], prefixes: []),
        HostRule(hosts: ["tiktok.com"],
                 names: ["_r", "_t", "is_from_webapp", "is_copy_url", "sender_device", "sender_web_id",
                         "share_app_id", "share_link_id", "share_item_id", "tt_from", "u_code"],
                 prefixes: []),
        HostRule(hosts: amazonHosts, names: ["ref", "ref_"], prefixes: ["pf_rd_", "pd_rd_"]),
        HostRule(hosts: googleHosts,
                 names: ["ved", "ei", "gs_lcp", "gs_lp", "sxsrf", "sclient", "oq", "iflsig", "sourceid", "uact",
                         "usg", "sa"],
                 prefixes: []),
        HostRule(hosts: ["medium.com"], names: ["source", "sk"], prefixes: []),
        HostRule(hosts: ["nytimes.com"], names: ["smid", "smtyp", "referringsource", "partner"], prefixes: [])
    ]

    private static let wrappers: [Wrapper] = [
        Wrapper(hosts: googleHosts, pathPrefix: "/url", parameters: ["url", "q"]),
        Wrapper(hosts: ["l.facebook.com", "lm.facebook.com", "l.messenger.com"], pathPrefix: "/l.php", parameters: ["u"]),
        Wrapper(hosts: ["l.instagram.com"], pathPrefix: "/", parameters: ["u"]),
        Wrapper(hosts: ["out.reddit.com"], pathPrefix: "/", parameters: ["url"]),
        Wrapper(hosts: ["youtube.com"], pathPrefix: "/redirect", parameters: ["q"]),
        Wrapper(hosts: ["duckduckgo.com"], pathPrefix: "/l/", parameters: ["uddg"]),
        Wrapper(hosts: ["t.umblr.com"], pathPrefix: "/redirect", parameters: ["z"]),
        Wrapper(hosts: ["slack-redir.net"], pathPrefix: "/link", parameters: ["url"]),
        Wrapper(hosts: ["steamcommunity.com"], pathPrefix: "/linkfilter/", parameters: ["u", "url"]),
        Wrapper(hosts: ["safelinks.protection.outlook.com"], pathPrefix: "/", parameters: ["url"]),
        Wrapper(hosts: ["linkedin.com"], pathPrefix: "/safety/go", parameters: ["url"]),
        Wrapper(hosts: ["medium.com"], pathPrefix: "/m/global-identity", parameters: ["redirectUrl"]),
        Wrapper(hosts: ["statics.teams.cdn.office.net"], pathPrefix: "/evergreen-assets/safelinks/", parameters: ["url"])
    ]

    /// The clean address for a clip that is one http or https address, or `nil` when the text is anything else
    /// or there is nothing to take out.
    public static func cleaned(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace),
              var components = web(trimmed) else { return nil }
        for _ in 0..<maxUnwraps {
            guard let inner = unwrapped(components) else { break }
            components = inner
        }
        let host = components.host?.lowercased() ?? ""
        let rule = hostRules.first { matches(host, $0.hosts) }
        if let query = components.percentEncodedQuery {
            let kept = query.split(separator: "&", omittingEmptySubsequences: false).filter { pair in
                let name = (pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first)
                    .map { String($0).removingPercentEncoding ?? String($0) }?.lowercased() ?? ""
                return !isTracking(name, rule: rule)
            }
            components.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        }
        guard let result = components.string, result != trimmed else { return nil }
        return result
    }

    private static func web(_ text: String) -> URLComponents? {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        return components
    }

    private static func matches(_ host: String, _ listed: [String]) -> Bool {
        listed.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func isTracking(_ name: String, rule: HostRule?) -> Bool {
        if commonNames.contains(name) || commonPrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        guard let rule else { return false }
        return rule.names.contains(name) || rule.prefixes.contains { name.hasPrefix($0) }
    }

    private static func unwrapped(_ components: URLComponents) -> URLComponents? {
        let host = components.host?.lowercased() ?? ""
        for wrapper in wrappers where matches(host, wrapper.hosts) && components.path.hasPrefix(wrapper.pathPrefix) {
            for name in wrapper.parameters {
                guard let value = components.queryItems?.first(where: { $0.name == name })?.value,
                      let inner = web(value) else { continue }
                return inner
            }
        }
        return nil
    }
}
