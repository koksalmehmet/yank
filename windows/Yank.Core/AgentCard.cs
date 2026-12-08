// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>A button on a card that copies text. It cannot do anything else.</summary>
public sealed record AgentCardAction(string Title, string Copy);

public sealed record AgentCardItem(string Title, string? Detail);

public sealed record AgentCardPoint(string Label, double Value);

/// <summary>What an agent's answer shows: the shape is docs/AGENT-CARDS.md. An answer that is not a valid card is a text card.</summary>
public abstract record AgentCardBody
{
    public sealed record Table(IReadOnlyList<string> Columns, IReadOnlyList<IReadOnlyList<string>> Rows) : AgentCardBody;

    public sealed record ItemList(IReadOnlyList<AgentCardItem> Items) : AgentCardBody;

    public sealed record Chart(bool IsLine, IReadOnlyList<AgentCardPoint> Points) : AgentCardBody;

    public sealed record Text(string Value) : AgentCardBody;
}

public sealed record AgentCard(string? Title, string? Footer, AgentCardBody Body, IReadOnlyList<AgentCardAction> Actions)
{
    public const int MaxTitle = 80;
    public const int MaxFooter = 120;
    public const int MaxActions = 3;
    public const int MaxActionTitle = 32;
    public const int MaxColumns = 6;
    public const int MaxRows = 50;
    public const int MaxItems = 50;
    public const int MaxPoints = 60;

    private const string JsonFence = "```json";
    private const string Fence = "```";

    /// <summary>The answer as plain text, for copying.</summary>
    public string PlainText => Body switch
    {
        AgentCardBody.Text text => text.Value,
        AgentCardBody.Table table => string.Join('\n', new[] { table.Columns }.Concat(table.Rows).Select(static row => string.Join('\t', row))),
        AgentCardBody.ItemList list => string.Join('\n', list.Items.Select(static item => item.Detail is null ? item.Title : item.Title + ": " + item.Detail)),
        AgentCardBody.Chart chart => string.Join('\n', chart.Points.Select(static point => point.Label + "\t" + point.Value.ToString(CultureInfo.InvariantCulture))),
        _ => "",
    };

    /// <summary>Reads an agent's answer. Anything that is not a valid card comes back as a text card, so the answer is never lost.</summary>
    public static AgentCard Parse(string answer)
    {
        var trimmed = answer.Trim();
        if (ObjectIn(trimmed) is { } card && BodyOf(card) is { } body)
        {
            return new AgentCard(Limited(card["title"], MaxTitle), Limited(card["footer"], MaxFooter), body, ActionsOf(card["actions"]));
        }

        return new AgentCard(null, null, new AgentCardBody.Text(trimmed), []);
    }

    /// <summary>The same card with a line under it, such as where the answer came from.</summary>
    public AgentCard WithFooter(string footer) => this with { Footer = TextLimits.Cut(footer, MaxFooter) };

    private static JsonObject? ObjectIn(string text)
    {
        var candidate = text;
        var open = text.IndexOf(JsonFence, StringComparison.Ordinal);
        if (open >= 0)
        {
            var start = open + JsonFence.Length;
            var close = text.IndexOf(Fence, start, StringComparison.Ordinal);
            if (close >= 0)
            {
                candidate = text[start..close];
            }
        }

        try
        {
            return JsonNode.Parse(candidate.Trim()) as JsonObject;
        }
        catch (Exception ex) when (ex is JsonException or ArgumentException)
        {
            return null;
        }
    }

    private static AgentCardBody? BodyOf(JsonObject card)
    {
        switch (Text(card["card"]))
        {
            case "table":
            {
                var columns = Strings(card["columns"], MaxColumns);
                if (columns is not { Count: > 0 } || card["rows"] is not JsonArray rows)
                {
                    return null;
                }

                var cells = rows.Take(MaxRows).Select(row => (IReadOnlyList<string>)Enumerable.Range(0, columns.Count)
                    .Select(index => row is JsonArray values && index < values.Count ? Cell(values[index]) : "")
                    .ToArray()).ToArray();
                return new AgentCardBody.Table(columns, cells);
            }

            case "list":
            {
                if (card["items"] is not JsonArray items)
                {
                    return null;
                }

                var list = items.Take(MaxItems)
                    .Select(static item => item as JsonObject)
                    .Where(static item => item is not null && Text(item["title"]) is { Length: > 0 })
                    .Select(static item => new AgentCardItem(Text(item!["title"])!, Text(item!["detail"])))
                    .ToArray();
                return list.Length == 0 ? null : new AgentCardBody.ItemList(list);
            }

            case "chart":
            {
                if (card["points"] is not JsonArray points)
                {
                    return null;
                }

                var values = new List<AgentCardPoint>();
                foreach (var node in points.Take(MaxPoints))
                {
                    if (node is JsonObject point
                        && Text(point["label"]) is { } label
                        && point["value"] is JsonValue number
                        && number.TryGetValue<double>(out var value)
                        && double.IsFinite(value))
                    {
                        values.Add(new AgentCardPoint(label, value));
                    }
                }

                return values.Count == 0 ? null : new AgentCardBody.Chart(Text(card["kind"]) == "line", values);
            }

            case "text":
                return Text(card["text"]) is { } text ? new AgentCardBody.Text(text) : null;

            default:
                return null;
        }
    }

    private static IReadOnlyList<AgentCardAction> ActionsOf(JsonNode? node)
    {
        if (node is not JsonArray list)
        {
            return [];
        }

        var actions = new List<AgentCardAction>();
        foreach (var entry in list.Take(MaxActions))
        {
            if (entry is JsonObject action && Limited(action["title"], MaxActionTitle) is { } title && Text(action["copy"]) is { } copy)
            {
                actions.Add(new AgentCardAction(title, copy));
            }
        }

        return actions;
    }

    private static IReadOnlyList<string>? Strings(JsonNode? node, int limit) =>
        node is JsonArray array ? array.Take(limit).Select(Cell).ToArray() : null;

    private static string? Limited(JsonNode? node, int limit) =>
        Text(node) is { Length: > 0 } text ? TextLimits.Cut(text, limit) : null;

    private static string? Text(JsonNode? node) =>
        node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static string Cell(JsonNode? node)
    {
        if (node is not JsonValue value)
        {
            return "";
        }

        if (value.TryGetValue<string>(out var text))
        {
            return text;
        }

        return value.TryGetValue<double>(out var number) ? number.ToString(CultureInfo.InvariantCulture) : "";
    }
}
