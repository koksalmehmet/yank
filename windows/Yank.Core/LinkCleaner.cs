// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>Takes tracking parameters and redirect wrappers off a copied link, by the rules in docs/link-cleaning.json.</summary>
public static class LinkCleaner
{
    private const string ResourceName = "link-cleaning.json";
    private const int MaxUnwraps = 5;
    private static readonly Lazy<Rules> Loaded = new(LoadRules);

    private sealed record HostRule(IReadOnlyList<string> Hosts, IReadOnlyList<string> Names, IReadOnlyList<string> Prefixes);

    private sealed record Wrapper(IReadOnlyList<string> Hosts, string PathPrefix, IReadOnlyList<string> Parameters);

    private sealed record Rules(HostRule All, IReadOnlyList<HostRule> Hosts, IReadOnlyList<Wrapper> Wrappers);

    /// <summary>The clean address when the text is one link that carried tracking, or null when there is nothing to clean.</summary>
    public static string? Clean(string text)
    {
        var original = text.Trim();
        if (!TextCapturePlan.IsLink(original))
        {
            return null;
        }

        var rules = Loaded.Value;
        var address = original;
        for (var unwrapped = 0; unwrapped < MaxUnwraps; unwrapped++)
        {
            var inner = Unwrap(address, rules);
            if (inner is null)
            {
                break;
            }

            address = inner;
        }

        address = RemoveTracking(address, rules);
        return string.Equals(address, original, StringComparison.Ordinal) ? null : address;
    }

    private static string? Unwrap(string address, Rules rules)
    {
        if (!Uri.TryCreate(address, UriKind.Absolute, out var uri))
        {
            return null;
        }

        var query = Split(address).Query;
        foreach (var wrapper in rules.Wrappers)
        {
            if (!HostMatches(uri.Host, wrapper.Hosts) || !uri.AbsolutePath.StartsWith(wrapper.PathPrefix, StringComparison.Ordinal))
            {
                continue;
            }

            foreach (var parameter in wrapper.Parameters)
            {
                var part = query.FirstOrDefault(entry => string.Equals(NameOf(entry), parameter, StringComparison.Ordinal));
                if (part is null)
                {
                    continue;
                }

                var value = Decode(ValueOf(part));
                return Uri.TryCreate(value, UriKind.Absolute, out var inner) && inner.Scheme is "http" or "https" ? value : null;
            }
        }

        return null;
    }

    private static string RemoveTracking(string address, Rules rules)
    {
        var (before, query, fragment) = Split(address);
        if (query.Count == 0 || !Uri.TryCreate(address, UriKind.Absolute, out var uri))
        {
            return address;
        }

        var hostRules = rules.Hosts.Where(rule => HostMatches(uri.Host, rule.Hosts)).ToArray();
        var kept = query.Where(part => !IsTracking(NameOf(part), rules.All, hostRules)).ToArray();
        if (kept.Length == query.Count)
        {
            return address;
        }

        return before + (kept.Length == 0 ? "" : "?" + string.Join('&', kept)) + fragment;
    }

    private static bool IsTracking(string name, HostRule all, IReadOnlyList<HostRule> hostRules) =>
        Matches(name, all) || hostRules.Any(rule => Matches(name, rule));

    private static bool Matches(string name, HostRule rule) =>
        rule.Names.Contains(name, StringComparer.OrdinalIgnoreCase)
        || rule.Prefixes.Any(prefix => name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase));

    private static bool HostMatches(string host, IReadOnlyList<string> listed) =>
        listed.Any(entry => string.Equals(host, entry, StringComparison.OrdinalIgnoreCase)
            || host.EndsWith("." + entry, StringComparison.OrdinalIgnoreCase));

    /// <summary>The address without query and fragment, the raw query parts, and the fragment with its hash sign.</summary>
    private static (string Before, List<string> Query, string Fragment) Split(string address)
    {
        var hash = address.IndexOf('#', StringComparison.Ordinal);
        var fragment = hash < 0 ? "" : address[hash..];
        var withoutFragment = hash < 0 ? address : address[..hash];
        var mark = withoutFragment.IndexOf('?', StringComparison.Ordinal);
        if (mark < 0)
        {
            return (withoutFragment, [], fragment);
        }

        var query = withoutFragment[(mark + 1)..];
        return (withoutFragment[..mark], query.Length == 0 ? [] : [.. query.Split('&')], fragment);
    }

    private static string NameOf(string part)
    {
        var equals = part.IndexOf('=', StringComparison.Ordinal);
        return Decode(equals < 0 ? part : part[..equals]);
    }

    private static string ValueOf(string part)
    {
        var equals = part.IndexOf('=', StringComparison.Ordinal);
        return equals < 0 ? "" : part[(equals + 1)..];
    }

    private static string Decode(string text)
    {
        try
        {
            return Uri.UnescapeDataString(text);
        }
        catch (UriFormatException)
        {
            return text;
        }
    }

    private static Rules LoadRules()
    {
        using var stream = typeof(LinkCleaner).Assembly.GetManifestResourceStream(ResourceName)
            ?? throw new InvalidOperationException("The link cleaning list is missing from Yank.");
        var root = JsonNode.Parse(stream) as JsonObject ?? throw new FormatException("The link cleaning list is not an object.");
        var parameters = root["parameters"] as JsonObject ?? throw new FormatException("The link cleaning list has no parameters.");
        var all = ReadHostRule(parameters["all"], hosts: false);
        var hostRules = (parameters["hosts"] as JsonArray ?? throw new FormatException("The link cleaning list has no hosts.")).Select(static node => ReadHostRule(node, hosts: true)).ToArray();
        var wrappers = (root["wrappers"] as JsonArray ?? throw new FormatException("The link cleaning list has no wrappers.")).Select(static node =>
        {
            var entry = node as JsonObject ?? throw new FormatException("A link wrapper is not an object.");
            return new Wrapper(Strings(entry["hosts"]), entry["pathPrefix"]?.GetValue<string>() ?? "/", Strings(entry["parameters"]));
        }).ToArray();
        return new Rules(all, hostRules, wrappers);
    }

    private static HostRule ReadHostRule(JsonNode? node, bool hosts)
    {
        var entry = node as JsonObject ?? throw new FormatException("A link cleaning rule is not an object.");
        return new HostRule(hosts ? Strings(entry["hosts"]) : Array.Empty<string>(), Strings(entry["names"]), Strings(entry["prefixes"]));
    }

    private static string[] Strings(JsonNode? node) =>
        node is JsonArray array ? array.Select(static item => item!.GetValue<string>()).ToArray() : Array.Empty<string>();
}
