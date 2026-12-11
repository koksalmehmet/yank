// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Yank.Core;

public static class ClipSync
{
    public const string Clips = "clips";
    public const string Snippets = "snippets";
    public const string Quicklinks = "quicklinks";
    public const string Settings = "settings";
    public const string Devices = "devices";
    public const string Notices = "notices";
    public const string Saved = SavedRecord.Collection;
    public const string Account = "account";
    public static readonly byte[] FixedId = new byte[SyncCrypto.IdSize];

    public static string AccountMarker() => "{\"v\":1}";

    public static string CollectionOf(SavedKind kind) => kind == SavedKind.Link ? Quicklinks : Snippets;

    public static void VerifyMarkerRecord(StoredRecord record, AccountKeys keys)
    {
        if (record.Collection != Account || !string.Equals(record.Id, SyncCrypto.Hex(FixedId), StringComparison.OrdinalIgnoreCase) || record.Position == 0)
        {
            throw new FormatException("The account marker record is invalid.");
        }

        var json = Sealing.OpenRecord(keys, Account, FixedId, record.Salt, record.Ciphertext);
        var node = JsonNode.Parse(json) as JsonObject ?? throw new FormatException("The account marker is empty.");
        var version = node["v"]?.GetValue<int>() ?? throw new FormatException("The account marker is missing its version.");
        if (version != SyncCrypto.Version)
        {
            throw new FormatException("The account marker version is not supported.");
        }
    }
}

public static class ClipWire
{
    private const long MergeBumpMilliseconds = 10;

    private static readonly HashSet<string> KnownClipKeys =
    [
        "type", "timestamp", "sourceApp", "textContent", "hasTextFile", "hasImageFile", "hasRichFile",
        "hasRichContent", "isPinned", "isBookmarked", "tags", "ocrText", "isTruncated", "originalSizeBytes",
        "searchIndex", "aiTags", "aiTitle", "aiEnrichedAt", "modifiedAt", "deviceOrigin", "deviceName", "annotationClocks", "source",
    ];

    private static readonly HashSet<string> KnownClockKeys = ["pinnedAt", "bookmarkedAt", "tagsAt"];
    private static readonly HashSet<string> KnownSourceKeys = ["address", "changedAt"];

    public static JsonObject EncodeItem(ClipRecord clip, bool hasTextFile, bool hasImageFile, bool hasRichFile)
    {
        if (clip.Deleted)
        {
            var deletedObj = new JsonObject
            {
                ["deletedAt"] = clip.DeletedAt,
            };
            MergeExtrasInto(deletedObj, clip.ExtrasJson, excludeClip: true);
            return deletedObj;
        }

        var isImage = clip.Kind == "image";
        var effectivePinnedAt = clip.PinnedAt > 0 ? clip.PinnedAt : clip.Changed;
        var effectiveBookmarkedAt = clip.BookmarkedAt > 0 ? clip.BookmarkedAt : clip.Changed;
        var effectiveTagsAt = clip.TagsAt > 0 ? clip.TagsAt : clip.Changed;

        var live = new JsonObject
        {
            ["type"] = isImage ? "image" : "text",
            ["timestamp"] = clip.Created,
            ["hasTextFile"] = !isImage && hasTextFile,
            ["hasImageFile"] = isImage && hasImageFile,
            ["hasRichFile"] = hasRichFile,
            ["hasRichContent"] = clip.HasRichContent,
            ["isPinned"] = clip.Pinned,
            ["isBookmarked"] = clip.Bookmarked,
            ["tags"] = ParseStringArray(clip.TagsJson),
            ["isTruncated"] = clip.IsTruncated,
            ["aiTags"] = ParseStringArray(clip.AiTagsJson),
            ["modifiedAt"] = clip.Changed,
            ["deviceOrigin"] = clip.DeviceOrigin ?? "",
            ["annotationClocks"] = new JsonObject
            {
                ["bookmarkedAt"] = effectiveBookmarkedAt,
                ["pinnedAt"] = effectivePinnedAt,
                ["tagsAt"] = effectiveTagsAt,
            },
        };

        if (!string.IsNullOrEmpty(clip.SourceApp))
        {
            live["sourceApp"] = clip.SourceApp;
        }

        if (!isImage)
        {
            live["textContent"] = clip.Body;
        }

        if (clip.OcrText is not null)
        {
            live["ocrText"] = clip.OcrText;
        }

        if (DeviceNames.IsValid(clip.DeviceName))
        {
            live["deviceName"] = clip.DeviceName;
        }

        if (clip.OriginalSizeBytes is int originalSize)
        {
            live["originalSizeBytes"] = originalSize;
        }

        if (clip.SearchIndex is not null)
        {
            live["searchIndex"] = clip.SearchIndex;
        }

        if (clip.AiTitle is not null)
        {
            live["aiTitle"] = clip.AiTitle;
        }

        if (clip.AiEnrichedAt is long enrichedAt)
        {
            live["aiEnrichedAt"] = enrichedAt;
        }

        if (!string.IsNullOrWhiteSpace(clip.SourceJson) && JsonNode.Parse(clip.SourceJson) is JsonObject sourceObj)
        {
            live["source"] = sourceObj.DeepClone();
        }

        var root = new JsonObject { ["clip"] = live };
        MergeExtrasInto(root, clip.ExtrasJson, excludeClip: false);
        return root;
    }

    public static ClipRecord DecodeItem(
        string idHex,
        JsonObject itemObj,
        IReadOnlyDictionary<string, SyncFileDescriptor> files,
        byte[]? textFileBytes,
        byte[]? imageFileBytes)
    {
        var hasDeleted = itemObj.TryGetPropertyValue("deletedAt", out var deletedNode) && deletedNode is not null;
        var hasClip = itemObj.TryGetPropertyValue("clip", out var clipNode) && clipNode is not null;
        if (hasDeleted == hasClip)
        {
            throw new FormatException("A clip record must have either deletedAt or clip.");
        }

        if (hasDeleted)
        {
            if (files.Count != 0)
            {
                throw new FormatException("A deleted clip cannot name files.");
            }

            var deletedAt = deletedNode!.GetValue<long>();
            var tombstone = new ClipRecord
            {
                Id = idHex,
                Kind = "text",
                Title = "",
                Body = "",
            };
            tombstone.ApplyTombstone(deletedAt);
            tombstone.ExtrasJson = ExtractExtras(itemObj);
            return tombstone;
        }

        if (clipNode is not JsonObject clip)
        {
            throw new FormatException("Clip body must be a JSON object.");
        }

        var type = clip["type"]?.GetValue<string>() ?? throw new FormatException("Clip is missing type.");
        if (type is not ("text" or "image"))
        {
            throw new FormatException("Clip type is not supported.");
        }

        var timestamp = clip["timestamp"]?.GetValue<long>() ?? throw new FormatException("Clip is missing timestamp.");
        var modifiedAt = clip["modifiedAt"]?.GetValue<long>() ?? throw new FormatException("Clip is missing modifiedAt.");
        var hasTextFile = clip["hasTextFile"]?.GetValue<bool>() ?? false;
        var hasImageFile = clip["hasImageFile"]?.GetValue<bool>() ?? false;
        var hasRichFile = clip["hasRichFile"]?.GetValue<bool>() ?? false;
        var hasRichContent = clip["hasRichContent"]?.GetValue<bool>() ?? false;

        if ((hasTextFile && type != "text") || (hasImageFile && type != "image") || (hasRichFile && !hasRichContent))
        {
            throw new FormatException("Clip file flags do not match its type.");
        }

        var expectedFiles = new HashSet<string>(StringComparer.Ordinal);
        if (hasTextFile)
        {
            expectedFiles.Add("text");
        }

        if (hasImageFile)
        {
            expectedFiles.Add("image");
        }

        if (hasRichFile)
        {
            expectedFiles.Add("rich");
        }

        if (!expectedFiles.SetEquals(files.Keys))
        {
            throw new FormatException("Clip file descriptors do not match clip flags.");
        }

        var textContent = clip["textContent"]?.GetValue<string>();
        var sourceApp = clip["sourceApp"]?.GetValue<string>() ?? "";
        var isPinned = clip["isPinned"]?.GetValue<bool>() ?? false;
        var isBookmarked = clip["isBookmarked"]?.GetValue<bool>() ?? false;
        var tagsJson = CanonicalStringArray(clip["tags"] as JsonArray);
        var ocrText = clip["ocrText"]?.GetValue<string>();
        var isTruncated = clip["isTruncated"]?.GetValue<bool>() ?? false;
        int? originalSizeBytes = clip["originalSizeBytes"] is JsonValue origVal ? origVal.GetValue<int>() : null;
        var searchIndex = clip["searchIndex"]?.GetValue<string>();
        var aiTagsJson = CanonicalStringArray(clip["aiTags"] as JsonArray);
        var aiTitle = clip["aiTitle"]?.GetValue<string>();
        long? aiEnrichedAt = clip["aiEnrichedAt"] is JsonValue aiVal ? aiVal.GetValue<long>() : null;
        var deviceOrigin = clip["deviceOrigin"]?.GetValue<string>() ?? "";
        var deviceName = clip["deviceName"]?.GetValue<string>() ?? "";

        var pinnedAt = modifiedAt;
        var bookmarkedAt = modifiedAt;
        var tagsAt = modifiedAt;
        if (clip["annotationClocks"] is JsonObject clocks)
        {
            pinnedAt = clocks["pinnedAt"]?.GetValue<long>() ?? modifiedAt;
            bookmarkedAt = clocks["bookmarkedAt"]?.GetValue<long>() ?? modifiedAt;
            tagsAt = clocks["tagsAt"]?.GetValue<long>() ?? modifiedAt;
        }

        string? sourceJson = null;
        if (clip["source"] is JsonObject sourceObj)
        {
            sourceJson = CanonicalJson.Serialize(sourceObj);
        }

        var body = textContent ?? "";
        string kind;
        string title;
        if (type == "image")
        {
            kind = "image";
            title = !string.IsNullOrWhiteSpace(aiTitle) ? aiTitle : "Image";
        }
        else
        {
            var fullForClassification = textFileBytes is { Length: > 0 }
                ? Encoding.UTF8.GetString(textFileBytes)
                : body;
            kind = !hasTextFile && TextCapturePlan.IsLink(fullForClassification) ? "link" : "text";
            title = !string.IsNullOrWhiteSpace(aiTitle)
                ? aiTitle
                : TextCapturePlan.FirstLine(body.Length > 0 ? body : fullForClassification);
            if (title.Length == 0)
            {
                title = "Clip";
            }
        }

        return new ClipRecord
        {
            Id = idHex,
            Kind = kind,
            Title = title,
            Body = body,
            SourceApp = sourceApp,
            Created = timestamp,
            Changed = modifiedAt,
            Pinned = isPinned,
            PinnedAt = pinnedAt,
            Bookmarked = isBookmarked,
            BookmarkedAt = bookmarkedAt,
            TagsJson = tagsJson,
            TagsAt = tagsAt,
            Deleted = false,
            DeletedAt = 0,
            Image = imageFileBytes,
            TextBlob = textFileBytes,
            HasRichContent = hasRichContent,
            OcrText = ocrText,
            IsTruncated = isTruncated,
            OriginalSizeBytes = originalSizeBytes,
            SearchIndex = searchIndex,
            AiTagsJson = aiTagsJson,
            AiTitle = aiTitle,
            AiEnrichedAt = aiEnrichedAt,
            DeviceOrigin = deviceOrigin,
            DeviceName = DeviceNames.IsValid(deviceName) ? deviceName : "",
            SourceJson = sourceJson,
            ExtrasJson = ExtractExtras(itemObj),
            FromInbox = sourceApp.StartsWith("From ", StringComparison.Ordinal),
            InboxSource = sourceApp.StartsWith("From ", StringComparison.Ordinal) ? sourceApp : "",
        };
    }

    public static (ClipRecord Merged, bool KeepDirty) Merge(ClipRecord? local, ClipRecord remote)
    {
        if (local is null)
        {
            return (remote.Clone(), false);
        }

        if (local.Deleted && remote.Deleted)
        {
            var deletedAt = Math.Max(local.DeletedAt, remote.DeletedAt);
            var merged = remote.Clone();
            merged.ApplyTombstone(deletedAt);
            merged.ExtrasJson = remote.DeletedAt >= local.DeletedAt ? remote.ExtrasJson : local.ExtrasJson;
            return (merged, merged.DeletedAt != remote.DeletedAt);
        }

        if (local.Deleted || remote.Deleted)
        {
            var dead = local.Deleted ? local : remote;
            var live = local.Deleted ? remote : local;
            if (DeleteOutranksLive(dead.DeletedAt, live))
            {
                var deletedAt = Math.Max(dead.DeletedAt, live.Changed);
                var tombstone = dead.Clone();
                tombstone.ApplyTombstone(deletedAt);
                tombstone.ExtrasJson = remote.Deleted ? remote.ExtrasJson : null;
                var dirty = !remote.Deleted || tombstone.DeletedAt != remote.DeletedAt;
                return (tombstone, dirty);
            }

            return (live.Clone(), remote.Deleted);
        }

        // Both copies are live: content follows the later change (remote on a tie), and pin, bookmark and tags merge on their own clocks.
        var winner = local.Changed > remote.Changed ? local.Clone() : remote.Clone();
        var localPinnedAt = EffectiveClock(local.PinnedAt, local.Changed);
        var remotePinnedAt = EffectiveClock(remote.PinnedAt, remote.Changed);
        var localBookmarkedAt = EffectiveClock(local.BookmarkedAt, local.Changed);
        var remoteBookmarkedAt = EffectiveClock(remote.BookmarkedAt, remote.Changed);
        var localTagsAt = EffectiveClock(local.TagsAt, local.Changed);
        var remoteTagsAt = EffectiveClock(remote.TagsAt, remote.Changed);

        var (pinned, pinnedAt) = PickField(local.Pinned, localPinnedAt, local.Changed, remote.Pinned, remotePinnedAt, remote.Changed);
        var (bookmarked, bookmarkedAt) = PickField(local.Bookmarked, localBookmarkedAt, local.Changed, remote.Bookmarked, remoteBookmarkedAt, remote.Changed);
        var (tagsJson, tagsAt) = PickField(local.TagsJson, localTagsAt, local.Changed, remote.TagsJson, remoteTagsAt, remote.Changed);

        var timestamp = Math.Max(local.Created, remote.Created);
        var changedAnnotations = pinned != winner.Pinned
            || bookmarked != winner.Bookmarked
            || !string.Equals(tagsJson, winner.TagsJson, StringComparison.Ordinal)
            || timestamp != winner.Created
            || pinnedAt != EffectiveClock(winner.PinnedAt, winner.Changed)
            || bookmarkedAt != EffectiveClock(winner.BookmarkedAt, winner.Changed)
            || tagsAt != EffectiveClock(winner.TagsAt, winner.Changed);

        winner.Pinned = pinned;
        winner.PinnedAt = pinnedAt;
        winner.Bookmarked = bookmarked;
        winner.BookmarkedAt = bookmarkedAt;
        winner.TagsJson = tagsJson;
        winner.TagsAt = tagsAt;
        winner.Created = timestamp;

        // A remote enrichment clock that is equal or later wins.
        if (remote.AiEnrichedAt is long remoteAi && (local.AiEnrichedAt is null || remoteAi >= local.AiEnrichedAt.Value))
        {
            winner.AiTitle = remote.AiTitle;
            winner.AiTagsJson = remote.AiTagsJson;
            winner.AiEnrichedAt = remote.AiEnrichedAt;
        }
        else if (local.AiEnrichedAt is long localAi && (remote.AiEnrichedAt is null || localAi > remote.AiEnrichedAt.Value))
        {
            winner.AiTitle = local.AiTitle;
            winner.AiTagsJson = local.AiTagsJson;
            winner.AiEnrichedAt = local.AiEnrichedAt;
        }

        winner.SourceJson = MergeSourceJson(local.SourceJson, remote.SourceJson);
        winner.ExtrasJson = remote.ExtrasJson ?? local.ExtrasJson;

        if (changedAnnotations)
        {
            winner.Changed = Math.Max(local.Changed, remote.Changed) + MergeBumpMilliseconds;
        }

        if (winner.Kind == "image" && winner.Image is not { Length: > 0 } && remote.Image is { Length: > 0 })
        {
            winner.Image = (byte[])remote.Image.Clone();
        }

        if (winner.Kind != "image" && winner.TextBlob is not { Length: > 0 } && remote.TextBlob is { Length: > 0 } && winner.Body == remote.Body)
        {
            winner.TextBlob = (byte[])remote.TextBlob.Clone();
        }

        var mergedJson = CanonicalJson.Serialize(EncodeItem(winner, winner.HasTextFile, winner.HasImageFile, hasRichFile: false));
        var remoteJson = CanonicalJson.Serialize(EncodeItem(remote, remote.HasTextFile, remote.HasImageFile, hasRichFile: false));
        var keepDirty = !string.Equals(mergedJson, remoteJson, StringComparison.Ordinal);
        return (winner, keepDirty);
    }

    public static bool DeleteOutranksLive(long deletedAt, ClipRecord live)
    {
        if (live.Created > deletedAt)
        {
            return false;
        }

        var isProtected = live.Pinned || live.Bookmarked || HasTags(live.TagsJson);
        if (!isProtected)
        {
            return true;
        }

        long protectionClock = long.MinValue;
        if (live.Pinned)
        {
            protectionClock = Math.Max(protectionClock, EffectiveClock(live.PinnedAt, live.Changed));
        }

        if (live.Bookmarked)
        {
            protectionClock = Math.Max(protectionClock, EffectiveClock(live.BookmarkedAt, live.Changed));
        }

        if (HasTags(live.TagsJson))
        {
            protectionClock = Math.Max(protectionClock, EffectiveClock(live.TagsAt, live.Changed));
        }

        return protectionClock <= deletedAt;
    }

    private static long EffectiveClock(long fieldClock, long modifiedAt) => fieldClock > 0 ? fieldClock : modifiedAt;

    private static (T Value, long Clock) PickField<T>(T localValue, long localClock, long localModified, T remoteValue, long remoteClock, long remoteModified)
    {
        if (localClock > remoteClock || (localClock == remoteClock && localModified > remoteModified))
        {
            return (localValue, localClock);
        }

        return (remoteValue, remoteClock);
    }

    private static bool HasTags(string tagsJson)
    {
        if (string.IsNullOrWhiteSpace(tagsJson) || tagsJson == "[]")
        {
            return false;
        }

        return JsonNode.Parse(tagsJson) is JsonArray array && array.Count > 0;
    }

    private static JsonArray ParseStringArray(string json)
    {
        var array = new JsonArray();
        if (string.IsNullOrWhiteSpace(json))
        {
            return array;
        }

        if (JsonNode.Parse(json) is JsonArray parsed)
        {
            foreach (var item in parsed)
            {
                if (item?.GetValue<string>() is string text)
                {
                    array.Add(text);
                }
            }
        }

        return array;
    }

    private static string CanonicalStringArray(JsonArray? array)
    {
        var result = new JsonArray();
        if (array is not null)
        {
            foreach (var item in array)
            {
                if (item?.GetValue<string>() is string text)
                {
                    result.Add(text);
                }
            }
        }

        return CanonicalJson.Serialize(result);
    }

    private static string? MergeSourceJson(string? localJson, string? remoteJson)
    {
        if (string.IsNullOrWhiteSpace(localJson))
        {
            return remoteJson;
        }

        if (string.IsNullOrWhiteSpace(remoteJson))
        {
            return localJson;
        }

        if (JsonNode.Parse(localJson) is not JsonObject localObj || JsonNode.Parse(remoteJson) is not JsonObject remoteObj)
        {
            return remoteJson;
        }

        var localAt = localObj["changedAt"]?.GetValue<long>() ?? 0;
        var remoteAt = remoteObj["changedAt"]?.GetValue<long>() ?? 0;
        if (localAt > remoteAt)
        {
            return CanonicalJson.Serialize(localObj);
        }

        if (remoteAt > localAt)
        {
            return CanonicalJson.Serialize(remoteObj);
        }

        var localAddr = localObj["address"]?.GetValue<string>();
        var remoteAddr = remoteObj["address"]?.GetValue<string>();
        if (localAddr is null)
        {
            return CanonicalJson.Serialize(localObj);
        }

        if (remoteAddr is null)
        {
            return CanonicalJson.Serialize(remoteObj);
        }

        return Utf8StringComparer.Instance.Compare(localAddr, remoteAddr) > 0
            ? CanonicalJson.Serialize(localObj)
            : CanonicalJson.Serialize(remoteObj);
    }

    private static string? ExtractExtras(JsonObject itemObj)
    {
        var extras = new JsonObject();
        foreach (var pair in itemObj)
        {
            if (pair.Key is "deletedAt" or "clip")
            {
                continue;
            }

            extras[pair.Key] = pair.Value?.DeepClone();
        }

        if (itemObj["clip"] is JsonObject clipObj)
        {
            var clipExtras = new JsonObject();
            foreach (var pair in clipObj)
            {
                if (!KnownClipKeys.Contains(pair.Key))
                {
                    clipExtras[pair.Key] = pair.Value?.DeepClone();
                }
            }

            if (clipObj["annotationClocks"] is JsonObject clocks)
            {
                var clockExtras = ExtractUnknown(clocks, KnownClockKeys);
                if (clockExtras.Count > 0)
                {
                    clipExtras["annotationClocks"] = clockExtras;
                }
            }

            if (clipObj["source"] is JsonObject source)
            {
                var sourceExtras = ExtractUnknown(source, KnownSourceKeys);
                if (sourceExtras.Count > 0)
                {
                    clipExtras["source"] = sourceExtras;
                }
            }

            if (clipExtras.Count > 0)
            {
                extras["clip"] = clipExtras;
            }
        }

        return extras.Count == 0 ? null : CanonicalJson.Serialize(extras);
    }

    private static JsonObject ExtractUnknown(JsonObject obj, HashSet<string> known)
    {
        var result = new JsonObject();
        foreach (var pair in obj)
        {
            if (!known.Contains(pair.Key))
            {
                result[pair.Key] = pair.Value?.DeepClone();
            }
        }

        return result;
    }

    private static void MergeExtrasInto(JsonObject target, string? extrasJson, bool excludeClip)
    {
        if (string.IsNullOrWhiteSpace(extrasJson))
        {
            return;
        }

        if (JsonNode.Parse(extrasJson) is not JsonObject extras)
        {
            return;
        }

        AddUnknownRecursive(target, extras, excludeClip);
    }

    private static void AddUnknownRecursive(JsonObject target, JsonObject extras, bool excludeClip)
    {
        foreach (var pair in extras)
        {
            if (excludeClip && pair.Key == "clip")
            {
                continue;
            }

            if (!target.ContainsKey(pair.Key))
            {
                target[pair.Key] = pair.Value?.DeepClone();
            }
            else if (target[pair.Key] is JsonObject targetSub && pair.Value is JsonObject extraSub)
            {
                AddUnknownRecursive(targetSub, extraSub, excludeClip: false);
            }
        }
    }
}

public static class SnippetWire
{
    private static readonly HashSet<string> KnownSnippetKeys = ["createdAt", "name", "keyword", "group", "text", "address", "deleted"];
    private static readonly HashSet<string> KnownFieldKeys = ["value", "changedAt"];

    public static JsonObject EncodeItem(SnippetRecord snippet)
    {
        var nameValue = snippet.Deleted ? "" : snippet.Name;
        var textValue = snippet.Deleted ? "" : snippet.Body;
        JsonNode? keywordValue = snippet.Deleted || string.IsNullOrEmpty(snippet.Keyword) ? null : JsonValue.Create(snippet.Keyword);
        JsonNode? groupValue = snippet.Deleted || string.IsNullOrEmpty(snippet.Group) ? null : JsonValue.Create(snippet.Group);
        var contentKey = snippet.Kind == SavedKind.Link ? "address" : "text";

        var root = new JsonObject
        {
            ["createdAt"] = snippet.CreatedAt,
            ["name"] = new JsonObject
            {
                ["changedAt"] = snippet.NameChangedAt,
                ["value"] = nameValue,
            },
            ["keyword"] = new JsonObject
            {
                ["changedAt"] = snippet.KeywordChangedAt,
                ["value"] = keywordValue,
            },
            ["group"] = new JsonObject
            {
                ["changedAt"] = snippet.GroupChangedAt,
                ["value"] = groupValue,
            },
            [contentKey] = new JsonObject
            {
                ["changedAt"] = snippet.TextChangedAt,
                ["value"] = textValue,
            },
            ["deleted"] = new JsonObject
            {
                ["changedAt"] = snippet.DeletedChangedAt,
                ["value"] = snippet.Deleted,
            },
        };

        if (!snippet.Deleted && !string.IsNullOrWhiteSpace(snippet.ExtrasJson) && JsonNode.Parse(snippet.ExtrasJson) is JsonObject extras)
        {
            AddUnknown(root, extras);
        }

        return root;
    }

    public static SnippetRecord DecodeItem(string idHex, JsonObject itemObj, IReadOnlyDictionary<string, SyncFileDescriptor> files, SavedKind kind)
    {
        if (files.Count != 0)
        {
            throw new FormatException("Snippets cannot carry files.");
        }

        var createdAt = itemObj["createdAt"]?.GetValue<long>() ?? throw new FormatException("Snippet is missing createdAt.");
        var (name, nameAt) = ReadStringField(itemObj, "name");
        var (keyword, keywordAt) = ReadOptionalStringField(itemObj, "keyword");
        var (group, groupAt) = ReadOptionalStringField(itemObj, "group");
        var (text, textAt) = ReadStringField(itemObj, kind == SavedKind.Link ? "address" : "text");
        var (deleted, deletedAt) = ReadBoolField(itemObj, "deleted");

        if (deleted && (name.Length > 0 || keyword.Length > 0 || group.Length > 0 || text.Length > 0))
        {
            throw new FormatException("A deleted snippet must clear its content.");
        }

        return new SnippetRecord
        {
            Id = idHex,
            Kind = kind,
            CreatedAt = createdAt,
            Name = name,
            NameChangedAt = nameAt,
            Body = text,
            TextChangedAt = textAt,
            Keyword = keyword,
            KeywordChangedAt = keywordAt,
            Group = group,
            GroupChangedAt = groupAt,
            Deleted = deleted,
            DeletedChangedAt = deletedAt,
            ExtrasJson = ExtractExtras(itemObj),
        };
    }

    public static (SnippetRecord Merged, bool KeepDirty) Merge(SnippetRecord? local, SnippetRecord remote)
    {
        if (local is null)
        {
            return (remote.Clone(), false);
        }

        var createdAt = local.CreatedAt == 0
            ? remote.CreatedAt
            : remote.CreatedAt == 0
                ? local.CreatedAt
                : Math.Min(local.CreatedAt, remote.CreatedAt);

        bool localDeletionWins;
        if (local.DeletedChangedAt != remote.DeletedChangedAt)
        {
            localDeletionWins = local.DeletedChangedAt > remote.DeletedChangedAt;
        }
        else if (local.Deleted != remote.Deleted)
        {
            localDeletionWins = local.Deleted;
        }
        else
        {
            localDeletionWins = false;
        }

        var sameGeneration = local.DeletedChangedAt == remote.DeletedChangedAt && local.Deleted == remote.Deleted;
        SnippetRecord merged;
        if (!sameGeneration)
        {
            merged = localDeletionWins ? local.Clone() : remote.Clone();
            merged.CreatedAt = createdAt;
        }
        else if (local.Deleted)
        {
            merged = remote.Clone();
            merged.CreatedAt = createdAt;
            merged.NameChangedAt = Math.Max(local.NameChangedAt, remote.NameChangedAt);
            merged.KeywordChangedAt = Math.Max(local.KeywordChangedAt, remote.KeywordChangedAt);
            merged.GroupChangedAt = Math.Max(local.GroupChangedAt, remote.GroupChangedAt);
            merged.TextChangedAt = Math.Max(local.TextChangedAt, remote.TextChangedAt);
            merged.ApplyTombstone(merged.DeletedChangedAt);
        }
        else
        {
            var (name, nameAt) = MergeString(local.Name, local.NameChangedAt, remote.Name, remote.NameChangedAt);
            var (keyword, keywordAt) = MergeOptionalString(local.Keyword, local.KeywordChangedAt, remote.Keyword, remote.KeywordChangedAt);
            var (group, groupAt) = MergeOptionalString(local.Group, local.GroupChangedAt, remote.Group, remote.GroupChangedAt);
            var (text, textAt) = MergeString(local.Body, local.TextChangedAt, remote.Body, remote.TextChangedAt);
            merged = new SnippetRecord
            {
                Id = local.Id,
                Kind = remote.Kind,
                CreatedAt = createdAt,
                Name = name,
                NameChangedAt = nameAt,
                Body = text,
                TextChangedAt = textAt,
                Keyword = keyword,
                KeywordChangedAt = keywordAt,
                Group = group,
                GroupChangedAt = groupAt,
                Deleted = false,
                DeletedChangedAt = remote.DeletedChangedAt,
                ExtrasJson = remote.ExtrasJson ?? local.ExtrasJson,
            };
        }

        var mergedJson = CanonicalJson.Serialize(EncodeItem(merged));
        var remoteJson = CanonicalJson.Serialize(EncodeItem(remote));
        return (merged, !string.Equals(mergedJson, remoteJson, StringComparison.Ordinal));
    }

    private static (string Value, long ChangedAt) ReadStringField(JsonObject obj, string key)
    {
        var field = obj[key] as JsonObject ?? throw new FormatException("Snippet is missing " + key + ".");
        var value = field["value"]?.GetValue<string>() ?? throw new FormatException("Snippet field " + key + " is missing value.");
        var changedAt = field["changedAt"]?.GetValue<long>() ?? throw new FormatException("Snippet field " + key + " is missing changedAt.");
        return (value, changedAt);
    }

    private static (string Value, long ChangedAt) ReadOptionalStringField(JsonObject obj, string key)
    {
        if (obj[key] is null)
        {
            return ("", 0);
        }

        var field = obj[key] as JsonObject ?? throw new FormatException("Snippet field " + key + " is not an object.");
        var value = field["value"]?.GetValue<string>() ?? "";
        var changedAt = field["changedAt"]?.GetValue<long>() ?? throw new FormatException("Snippet field " + key + " is missing changedAt.");
        return (value, changedAt);
    }

    private static (bool Value, long ChangedAt) ReadBoolField(JsonObject obj, string key)
    {
        var field = obj[key] as JsonObject ?? throw new FormatException("Snippet is missing " + key + ".");
        var value = field["value"]?.GetValue<bool>() ?? throw new FormatException("Snippet field " + key + " is missing value.");
        var changedAt = field["changedAt"]?.GetValue<long>() ?? throw new FormatException("Snippet field " + key + " is missing changedAt.");
        return (value, changedAt);
    }

    private static (string Value, long ChangedAt) MergeString(string localVal, long localAt, string remoteVal, long remoteAt)
    {
        if (localAt > remoteAt)
        {
            return (localVal, localAt);
        }

        if (remoteAt > localAt)
        {
            return (remoteVal, remoteAt);
        }

        return Utf8StringComparer.Instance.Compare(localVal, remoteVal) > 0
            ? (localVal, localAt)
            : (remoteVal, remoteAt);
    }

    private static (string Value, long ChangedAt) MergeOptionalString(string localVal, long localAt, string remoteVal, long remoteAt)
    {
        if (localAt > remoteAt)
        {
            return (localVal, localAt);
        }

        if (remoteAt > localAt)
        {
            return (remoteVal, remoteAt);
        }

        if (localVal.Length == 0 && remoteVal.Length > 0)
        {
            return (remoteVal, remoteAt);
        }

        if (remoteVal.Length == 0 && localVal.Length > 0)
        {
            return (localVal, localAt);
        }

        return Utf8StringComparer.Instance.Compare(localVal, remoteVal) > 0
            ? (localVal, localAt)
            : (remoteVal, remoteAt);
    }

    private static string? ExtractExtras(JsonObject obj)
    {
        var extras = new JsonObject();
        foreach (var pair in obj)
        {
            if (!KnownSnippetKeys.Contains(pair.Key))
            {
                extras[pair.Key] = pair.Value?.DeepClone();
            }
            else if (pair.Value is JsonObject fieldObj)
            {
                var fieldExtras = new JsonObject();
                foreach (var fp in fieldObj)
                {
                    if (!KnownFieldKeys.Contains(fp.Key))
                    {
                        fieldExtras[fp.Key] = fp.Value?.DeepClone();
                    }
                }

                if (fieldExtras.Count > 0)
                {
                    extras[pair.Key] = fieldExtras;
                }
            }
        }

        return extras.Count == 0 ? null : CanonicalJson.Serialize(extras);
    }

    private static void AddUnknown(JsonObject target, JsonObject extras)
    {
        foreach (var pair in extras)
        {
            if (!target.ContainsKey(pair.Key))
            {
                target[pair.Key] = pair.Value?.DeepClone();
            }
            else if (target[pair.Key] is JsonObject targetSub && pair.Value is JsonObject extraSub)
            {
                AddUnknown(targetSub, extraSub);
            }
        }
    }
}

public sealed record SyncDeviceRecord(
    byte[] Id,
    string Name,
    ulong NameChangedAt,
    string Platform,
    ulong PlatformChangedAt,
    byte[]? PushHandle,
    ulong PushHandleChangedAt,
    byte[]? RequestHash,
    ulong RequestHashChangedAt,
    bool? ReceivesClips,
    ulong? ReceivesClipsChangedAt)
{
    public string IdHex => SyncCrypto.Hex(Id);

    public static string PlatformLabel(string platform) => platform switch
    {
        "macOS" => "Mac",
        "iOS" => "iPhone",
        "windows" => "Windows",
        "android" => "Android",
        "linux" => "Linux",
        "web" => "Browser",
        "" => "Device",
        _ => platform,
    };

    public JsonObject EncodeItem()
    {
        var obj = new JsonObject
        {
            ["id"] = Convert.ToBase64String(Id),
            ["name"] = new JsonObject
            {
                ["changedAt"] = NameChangedAt,
                ["value"] = Name,
            },
            ["platform"] = new JsonObject
            {
                ["changedAt"] = PlatformChangedAt,
                ["value"] = Platform,
            },
            ["pushHandle"] = new JsonObject
            {
                ["changedAt"] = PushHandleChangedAt,
                ["value"] = PushHandle is null ? null : JsonValue.Create(Convert.ToBase64String(PushHandle)),
            },
            ["requestHash"] = new JsonObject
            {
                ["changedAt"] = RequestHashChangedAt,
                ["value"] = RequestHash is null ? null : JsonValue.Create(Convert.ToBase64String(RequestHash)),
            },
            ["v"] = (int)SyncCrypto.Version,
        };

        if (ReceivesClips is bool receives && ReceivesClipsChangedAt is ulong receivesAt)
        {
            obj["receivesClips"] = new JsonObject
            {
                ["changedAt"] = receivesAt,
                ["value"] = receives,
            };
        }

        return obj;
    }

    public static SyncDeviceRecord DecodeItem(string expectedIdHex, JsonObject obj, IReadOnlyDictionary<string, SyncFileDescriptor> files)
    {
        if (files.Count != 0)
        {
            throw new FormatException("Device records cannot carry files.");
        }

        var version = obj["v"]?.GetValue<int>() ?? throw new FormatException("Device record is missing version.");
        if (version != SyncCrypto.Version)
        {
            throw new FormatException("Device record version is not supported.");
        }

        var idText = obj["id"]?.GetValue<string>() ?? throw new FormatException("Device record is missing id.");
        var id = Convert.FromBase64String(idText);
        if (id.Length != SyncCrypto.IdSize || !string.Equals(SyncCrypto.Hex(id), expectedIdHex, StringComparison.OrdinalIgnoreCase))
        {
            throw new FormatException("Device record ID does not match record key.");
        }

        var nameObj = obj["name"] as JsonObject ?? throw new FormatException("Device record is missing name.");
        var name = nameObj["value"]?.GetValue<string>() ?? throw new FormatException("Device name is missing.");
        var nameAt = Seconds(nameObj["changedAt"]?.GetValue<ulong>()) ?? throw new FormatException("Device name changedAt is missing.");

        var platformObj = obj["platform"] as JsonObject ?? throw new FormatException("Device record is missing platform.");
        var platform = platformObj["value"]?.GetValue<string>() ?? throw new FormatException("Device platform is missing.");
        var platformAt = Seconds(platformObj["changedAt"]?.GetValue<ulong>()) ?? throw new FormatException("Device platform changedAt is missing.");

        var pushObj = obj["pushHandle"] as JsonObject ?? throw new FormatException("Device record is missing pushHandle.");
        var pushText = pushObj["value"]?.GetValue<string>();
        var pushHandle = pushText is null ? null : Convert.FromBase64String(pushText);
        if (pushHandle is not null && pushHandle.Length != SyncCrypto.KeySize)
        {
            throw new FormatException("Device pushHandle has the wrong length.");
        }

        var pushAt = Seconds(pushObj["changedAt"]?.GetValue<ulong>()) ?? throw new FormatException("Device pushHandle changedAt is missing.");

        var hashObj = obj["requestHash"] as JsonObject ?? throw new FormatException("Device record is missing requestHash.");
        var hashText = hashObj["value"]?.GetValue<string>();
        var requestHash = hashText is null ? null : Convert.FromBase64String(hashText);
        if (requestHash is not null && requestHash.Length != SyncCrypto.KeySize)
        {
            throw new FormatException("Device requestHash has the wrong length.");
        }

        var hashAt = Seconds(hashObj["changedAt"]?.GetValue<ulong>()) ?? throw new FormatException("Device requestHash changedAt is missing.");

        bool? receivesClips = null;
        ulong? receivesAt = null;
        if (obj["receivesClips"] is JsonObject recObj)
        {
            receivesClips = recObj["value"]?.GetValue<bool>() ?? false;
            receivesAt = Seconds(recObj["changedAt"]?.GetValue<ulong>()) ?? 0;
        }

        return new SyncDeviceRecord(id, name, nameAt, platform, platformAt, pushHandle, pushAt, requestHash, hashAt, receivesClips, receivesAt);
    }

    private const ulong MillisecondThreshold = 100_000_000_000;
    private const ulong MillisecondsPerSecond = 1000;

    /// <summary>Another client may write a device record time in milliseconds; a value of 1e11 or more is read as one.</summary>
    private static ulong? Seconds(ulong? value) =>
        value is { } time && time >= MillisecondThreshold ? time / MillisecondsPerSecond : value;

    public SyncDeviceRecord Merge(SyncDeviceRecord other)
    {
        var (name, nameAt) = PickString(Name, NameChangedAt, other.Name, other.NameChangedAt);
        var (platform, platformAt) = PickString(Platform, PlatformChangedAt, other.Platform, other.PlatformChangedAt);
        var (push, pushAt) = PickBytes(PushHandle, PushHandleChangedAt, other.PushHandle, other.PushHandleChangedAt);
        var (hash, hashAt) = PickBytes(RequestHash, RequestHashChangedAt, other.RequestHash, other.RequestHashChangedAt);

        bool? receives = ReceivesClips;
        ulong? receivesAt = ReceivesClipsChangedAt;
        if (other.ReceivesClips is bool otherRec && other.ReceivesClipsChangedAt is ulong otherRecAt)
        {
            if (receives is null || receivesAt is null || otherRecAt > receivesAt.Value || (otherRecAt == receivesAt.Value && otherRec && !receives.Value))
            {
                receives = otherRec;
                receivesAt = otherRecAt;
            }
        }

        return new SyncDeviceRecord(Id, name, nameAt, platform, platformAt, push, pushAt, hash, hashAt, receives, receivesAt);
    }

    private static (string Value, ulong At) PickString(string left, ulong leftAt, string right, ulong rightAt)
    {
        if (rightAt > leftAt)
        {
            return (right, rightAt);
        }

        if (leftAt > rightAt)
        {
            return (left, leftAt);
        }

        return Utf8StringComparer.Instance.Compare(right, left) >= 0 ? (right, rightAt) : (left, leftAt);
    }

    private static (byte[]? Value, ulong At) PickBytes(byte[]? left, ulong leftAt, byte[]? right, ulong rightAt)
    {
        if (rightAt > leftAt)
        {
            return (right, rightAt);
        }

        if (leftAt > rightAt)
        {
            return (left, leftAt);
        }

        var leftSpan = left ?? ReadOnlySpan<byte>.Empty;
        var rightSpan = right ?? ReadOnlySpan<byte>.Empty;
        return rightSpan.SequenceCompareTo(leftSpan) >= 0 ? (right, rightAt) : (left, leftAt);
    }
}

public sealed record SyncPassResult(int Pulled, int Pushed, int InboxImported, IReadOnlyList<string> Issues);

public sealed partial class SyncEngine
{
    private const long InventoryIntervalSeconds = 7 * 24 * 60 * 60;
    private const int MaxConflictAttempts = 3;
    private const int InboxFileIdAttempts = 2;
    private const string RichFileName = "rich";

    private readonly YankDatabase _database;
    private readonly SyncClient _client;
    private readonly string _scope;
    private readonly byte[] _deviceId;
    private readonly string _deviceName;
    private readonly Action<string, Exception>? _onError;
    private readonly HashSet<string> _reportedUnopenableInbox = new(StringComparer.Ordinal);

    public SyncEngine(YankDatabase database, SyncClient client, string? deviceName = null, Action<string, Exception>? onError = null)
    {
        _database = database;
        _client = client;
        _scope = YankDatabase.AccountScope(client.Origin, client.Keys.AccountId);
        _deviceId = database.DeviceId();
        _deviceName = string.IsNullOrWhiteSpace(deviceName) ? Environment.MachineName : deviceName;
        _onError = onError;
    }

    public string Scope => _scope;
    public byte[] DeviceId => _deviceId;

    public static async Task WriteAccountMarkerAsync(SyncClient client, CancellationToken cancellationToken)
    {
        var salt = SyncCrypto.Random(SyncCrypto.KeySize);
        var ciphertext = Sealing.SealRecord(client.Keys.DataKey, client.Keys.AccountId, ClipSync.Account, ClipSync.FixedId, salt, ProtocolJson.Utf8(ClipSync.AccountMarker()));
        try
        {
            await client.PutRecord(ClipSync.Account, ClipSync.FixedId, salt, ciphertext, null, cancellationToken).ConfigureAwait(false);
        }
        catch (SyncException ex) when (ex.Status == 412 && ex.ConflictRecord is not null)
        {
            ClipSync.VerifyMarkerRecord(ex.ConflictRecord, client.Keys);
        }
    }

    public static async Task VerifyAccountMarkerAsync(SyncClient client, CancellationToken cancellationToken)
    {
        var marker = await client.GetRecord(ClipSync.Account, SyncCrypto.Hex(ClipSync.FixedId), cancellationToken).ConfigureAwait(false);
        if (marker is null)
        {
            throw new InvalidOperationException("No account exists for that recovery key.");
        }

        ClipSync.VerifyMarkerRecord(marker, client.Keys);
    }

    public async Task RegisterDeviceAsync(byte[]? requestHash, CancellationToken cancellationToken)
    {
        var now = (ulong)Math.Max(0, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        var deviceIdHex = SyncCrypto.Hex(_deviceId);
        var desired = new SyncDeviceRecord(
            _deviceId,
            _deviceName,
            now,
            "windows",
            now,
            null,
            now,
            requestHash,
            now,
            false,
            now);

        var recordState = _database.GetSyncRecordState(_scope, ClipSync.Devices, deviceIdHex);
        ulong? basedOn = recordState is { RemotePosition: > 0 } ? recordState.RemotePosition : null;
        var current = desired;

        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            var envelope = new SyncRecordEnvelope(current.EncodeItem(), new Dictionary<string, SyncFileDescriptor>());
            var envelopeBytes = envelope.Encode();
            var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            if (recordState is not null && string.Equals(recordState.EnvelopeDigest, digest, StringComparison.Ordinal))
            {
                MarkDeviceRegistered(deviceIdHex, CanonicalJson.Serialize(current.EncodeItem()));
                return;
            }

            var salt = SyncCrypto.Random(SyncCrypto.KeySize);
            var ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, ClipSync.Devices, _deviceId, salt, envelopeBytes);
            try
            {
                var position = await _client.PutRecord(ClipSync.Devices, _deviceId, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                _database.SaveSyncRecordState(_scope, ClipSync.Devices, deviceIdHex, new SyncRecordState(position, digest, "{}", "", ""));
                MarkDeviceRegistered(deviceIdHex, CanonicalJson.Serialize(current.EncodeItem()));
                return;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    basedOn = null;
                    continue;
                }

                var remotePlain = Sealing.OpenRecord(_client.Keys, ClipSync.Devices, _deviceId, ex.ConflictRecord.Salt, ex.ConflictRecord.Ciphertext);
                var remoteEnv = SyncRecordEnvelope.Decode(remotePlain);
                var remoteDevice = SyncDeviceRecord.DecodeItem(deviceIdHex, remoteEnv.Item, remoteEnv.Files);
                var remoteDigest = SyncCrypto.Hex(SyncCrypto.Sha256(remoteEnv.Encode()));
                _database.SaveSyncRecordState(_scope, ClipSync.Devices, deviceIdHex, new SyncRecordState(ex.ConflictRecord.Position, remoteDigest, "{}", "", ""));
                basedOn = ex.ConflictRecord.Position;

                var merged = remoteDevice.Merge(current);
                if (requestHash is not null && (merged.RequestHash is null || !SyncCrypto.FixedTimeEquals(merged.RequestHash, requestHash)))
                {
                    var nextTime = Math.Max(now, merged.RequestHashChangedAt + 1);
                    merged = merged with { RequestHash = requestHash, RequestHashChangedAt = nextTime };
                }

                current = merged;
                recordState = new SyncRecordState(ex.ConflictRecord.Position, remoteDigest, "{}", "", "");
            }
        }

        throw new InvalidOperationException("Device registration conflicted too many times.");
    }

    public async Task<string?> FindPairedDeviceAsync(byte[] expectedRequestHash, CancellationToken cancellationToken)
    {
        var ownIdHex = SyncCrypto.Hex(_deviceId);
        string? cursor = null;
        while (true)
        {
            var page = await _client.ListRecords(cursor, cancellationToken).ConfigureAwait(false);
            foreach (var entry in page.Records)
            {
                if (entry.Collection != ClipSync.Devices || string.Equals(entry.Id, ownIdHex, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                var recordState = _database.GetSyncRecordState(_scope, ClipSync.Devices, entry.Id);
                if (recordState is null || entry.Position > recordState.RemotePosition)
                {
                    var remote = await _client.GetRecord(ClipSync.Devices, entry.Id, cancellationToken).ConfigureAwait(false);
                    if (remote is not null)
                    {
                        TryStoreRemoteDevice(remote);
                    }
                }
            }

            if (!page.More)
            {
                break;
            }

            if (string.Equals(page.Next, cursor, StringComparison.Ordinal))
            {
                throw new InvalidOperationException("The server returned a stalled inventory cursor.");
            }

            cursor = page.Next;
        }

        string? matchedDeviceId = null;
        foreach (var (deviceIdHex, json) in _database.ListDeviceRecords(_scope))
        {
            if (string.Equals(deviceIdHex, ownIdHex, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            if (JsonNode.Parse(json) is not JsonObject obj)
            {
                continue;
            }

            var device = SyncDeviceRecord.DecodeItem(deviceIdHex, obj, new Dictionary<string, SyncFileDescriptor>());
            if (device.RequestHash is not null && SyncCrypto.FixedTimeEquals(device.RequestHash, expectedRequestHash))
            {
                if (matchedDeviceId is not null)
                {
                    return null;
                }

                matchedDeviceId = deviceIdHex;
            }
        }

        return matchedDeviceId;
    }

    public async Task<SyncPassResult> SyncOnceAsync(CancellationToken cancellationToken)
    {
        var issues = new List<string>();
        var pulled = 0;
        var pushed = 0;
        var inboxImported = 0;

        var info = await _client.Info(cancellationToken).ConfigureAwait(false);
        var accountState = _database.GetSyncAccountState(_scope);
        if (!accountState.MarkerReady)
        {
            await WriteAccountMarkerAsync(_client, cancellationToken).ConfigureAwait(false);
            accountState = accountState with { MarkerReady = true };
            _database.SaveSyncAccountState(_scope, accountState);
        }

        accountState = await RegisterInboxKeyAsync(cancellationToken).ConfigureAwait(false);

        if (!accountState.DeviceRegistered)
        {
            await RegisterDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            accountState = _database.GetSyncAccountState(_scope);
        }

        var nowSeconds = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        if (accountState.NeedsInventory || nowSeconds - accountState.LastInventory >= InventoryIntervalSeconds)
        {
            pulled += await ReconcileInventoryAsync(info, issues, cancellationToken).ConfigureAwait(false);
        }

        var (pullCount, inboxCount) = await PullAsync(info, issues, cancellationToken).ConfigureAwait(false);
        pulled += pullCount;

        if (inboxCount > 0)
        {
            inboxImported += await ImportInboxAsync(info, issues, cancellationToken).ConfigureAwait(false);
            if (inboxImported > 0)
            {
                var (extraPull, _) = await PullAsync(info, issues, cancellationToken).ConfigureAwait(false);
                pulled += extraPull;
            }
        }

        foreach (var clip in _database.DirtyClips(_scope))
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                if (await PushClipAsync(clip, info, cancellationToken).ConfigureAwait(false))
                {
                    pushed++;
                }
            }
            catch (Exception ex) when (IsItemLevelFailure(ex))
            {
                issues.Add("Clip " + clip.Id[..8] + ": " + ex.Message);
                MarkNeedsInventory();
            }
        }

        foreach (var snippet in _database.DirtySnippets(_scope))
        {
            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                if (await PushSnippetAsync(snippet, info, cancellationToken).ConfigureAwait(false))
                {
                    pushed++;
                }
            }
            catch (Exception ex) when (IsItemLevelFailure(ex))
            {
                issues.Add("Snippet " + snippet.Id[..8] + ": " + ex.Message);
                MarkNeedsInventory();
            }
        }

        ExpireNotices();
        pushed += await PushJsonRecordsAsync(info, issues, cancellationToken).ConfigureAwait(false);
        pushed += await PushSavedAsync(info, issues, cancellationToken).ConfigureAwait(false);

        try
        {
            if (await PushSettingsAsync(info, cancellationToken).ConfigureAwait(false))
            {
                pushed++;
            }
        }
        catch (Exception ex) when (IsItemLevelFailure(ex))
        {
            issues.Add("Settings: " + ex.Message);
        }

        await DeleteRemovedFilesAsync(cancellationToken).ConfigureAwait(false);
        return new SyncPassResult(pulled, pushed, inboxImported, issues);
    }

    public async Task<int> ReconcileInventoryAsync(ServerInfo info, List<string> issues, CancellationToken cancellationToken)
    {
        string? cursor = null;
        var applied = 0;
        var hadError = false;
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var page = await _client.ListRecords(cursor, cancellationToken).ConfigureAwait(false);
            foreach (var entry in page.Records)
            {
                if (entry.Collection is not (ClipSync.Clips or ClipSync.Snippets or ClipSync.Quicklinks or ClipSync.Settings or ClipSync.Devices or ClipSync.Notices or ClipSync.Saved))
                {
                    continue;
                }

                var existing = _database.GetSyncRecordState(_scope, entry.Collection, entry.Id);
                if (existing is not null && existing.RemotePosition >= entry.Position)
                {
                    continue;
                }

                try
                {
                    var remote = await _client.GetRecord(entry.Collection, entry.Id, cancellationToken).ConfigureAwait(false);
                    if (remote is not null && await ApplyRemoteRecordAsync(remote, info, cancellationToken).ConfigureAwait(false))
                    {
                        applied++;
                    }
                }
                catch (Exception ex) when (IsItemLevelFailure(ex))
                {
                    hadError = true;
                    issues.Add(entry.Collection + "/" + entry.Id[..Math.Min(8, entry.Id.Length)] + ": " + ex.Message);
                }
            }

            if (!page.More)
            {
                var state = _database.GetSyncAccountState(_scope);
                _database.SaveSyncAccountState(_scope, state with
                {
                    NeedsInventory = hadError,
                    LastInventory = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                });
                return applied;
            }

            if (string.Equals(page.Next, cursor, StringComparison.Ordinal))
            {
                throw new InvalidOperationException("The server returned a stalled inventory cursor.");
            }

            cursor = page.Next;
        }
    }

    public async Task<(int Applied, int InboxCount)> PullAsync(ServerInfo info, List<string> issues, CancellationToken cancellationToken)
    {
        var accountState = _database.GetSyncAccountState(_scope);
        var after = accountState.Bookmark;
        var applied = 0;
        var canAdvance = true;
        var inboxCount = 0;

        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var page = await _client.Changes(after, cancellationToken).ConfigureAwait(false);
            inboxCount = page.Inbox;
            var pageHadError = false;

            foreach (var record in page.Records)
            {
                if (record.Collection is not (ClipSync.Clips or ClipSync.Snippets or ClipSync.Quicklinks or ClipSync.Settings or ClipSync.Devices or ClipSync.Notices or ClipSync.Saved))
                {
                    continue;
                }

                var existing = _database.GetSyncRecordState(_scope, record.Collection, record.Id);
                if (existing is not null && existing.RemotePosition >= record.Position)
                {
                    continue;
                }

                try
                {
                    if (await ApplyRemoteRecordAsync(record, info, cancellationToken).ConfigureAwait(false))
                    {
                        applied++;
                    }
                }
                catch (Exception ex) when (IsItemLevelFailure(ex))
                {
                    pageHadError = true;
                    issues.Add(record.Collection + "/" + record.Id[..Math.Min(8, record.Id.Length)] + ": " + ex.Message);
                    MarkNeedsInventory();
                }
            }

            canAdvance = canAdvance && !pageHadError;
            if (canAdvance && page.Next > after)
            {
                var freshState = _database.GetSyncAccountState(_scope);
                _database.SaveSyncAccountState(_scope, freshState with { Bookmark = page.Next });
            }

            if (!page.More)
            {
                return (applied, inboxCount);
            }

            if (page.Next <= after)
            {
                throw new InvalidOperationException("The server returned a stalled changes cursor.");
            }

            after = page.Next;
        }
    }

    public async Task<bool> PushClipAsync(ClipRecord snapshot, ServerInfo info, CancellationToken cancellationToken)
    {
        if (snapshot.Kind == "files")
        {
            return false;
        }

        var idBytes = SyncCrypto.FromHex(snapshot.Id);
        var current = snapshot;

        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            var recordState = _database.GetSyncRecordState(_scope, ClipSync.Clips, current.Id);
            var agreedFiles = SyncRecordEnvelope.DeserializeDescriptors(recordState?.FilesJson ?? "{}");
            var pending = PendingUpload.Deserialize(recordState?.PendingJson, _onError);

            var localFiles = new Dictionary<string, byte[]>(StringComparer.Ordinal);
            if (!current.Deleted)
            {
                if (current.Kind == "image" && current.Image is { Length: > 0 })
                {
                    localFiles["image"] = current.Image;
                }
                else if (current.Kind != "image" && current.TextBlob is { Length: > 0 })
                {
                    localFiles["text"] = current.TextBlob;
                }
            }

            var keepsRich = !current.Deleted && current.HasRichContent && agreedFiles.ContainsKey(RichFileName);
            var itemObj = ClipWire.EncodeItem(current, localFiles.ContainsKey("text"), localFiles.ContainsKey("image"), keepsRich);
            var localFingerprint = ComputeLocalFingerprint(itemObj, localFiles, info);
            if (recordState is not null && string.Equals(recordState.RejectedDigest, localFingerprint, StringComparison.Ordinal))
            {
                return false;
            }

            var targetFiles = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
            var pendingUploaded = pending is not null ? new HashSet<string>(pending.UploadedFileIds, StringComparer.Ordinal) : new HashSet<string>(StringComparer.Ordinal);
            var toUpload = new List<(string Name, SyncFileDescriptor Descriptor, byte[] Plaintext)>();
            if (keepsRich)
            {
                targetFiles[RichFileName] = agreedFiles[RichFileName];
            }

            foreach (var pair in localFiles.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
            {
                var sha = SyncCrypto.Sha256(pair.Value);
                if (agreedFiles.TryGetValue(pair.Key, out var agreed) && agreed.MatchesContent(pair.Value.Length, sha))
                {
                    targetFiles[pair.Key] = agreed;
                    continue;
                }

                var sealedBytesCount = SyncCrypto.FileSealedSize(pair.Value.Length);
                if (sealedBytesCount > info.MaxFileBytes || pair.Value.Length > info.MaxFileBytes)
                {
                    RememberRejected(ClipSync.Clips, current.Id, localFingerprint);
                    throw new InvalidOperationException("Clip file exceeds the server file size limit.");
                }

                if (pending is not null && pending.Files.TryGetValue(pair.Key, out var staged) && staged.MatchesContent(pair.Value.Length, sha))
                {
                    targetFiles[pair.Key] = staged;
                    if (!pendingUploaded.Contains(staged.IdHex))
                    {
                        toUpload.Add((pair.Key, staged, pair.Value));
                    }
                }
                else
                {
                    var fileId = SyncCrypto.Random(SyncCrypto.IdSize);
                    var fileKey = SyncCrypto.Random(SyncCrypto.KeySize);
                    var descriptor = new SyncFileDescriptor(
                        fileId,
                        fileKey,
                        (ulong)pair.Value.Length,
                        (ulong)SyncCrypto.FileChunkCount(pair.Value.Length),
                        sha);
                    targetFiles[pair.Key] = descriptor;
                    toUpload.Add((pair.Key, descriptor, pair.Value));
                }
            }

            var envelope = new SyncRecordEnvelope(itemObj, targetFiles);
            var envelopeBytes = envelope.Encode();
            var envelopeDigest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            var removedFileIds = UnreferencedFileIds(agreedFiles.Values.Select(d => d.IdHex).Concat(pendingUploaded), targetFiles);

            if (recordState is not null && string.Equals(recordState.EnvelopeDigest, envelopeDigest, StringComparison.Ordinal))
            {
                _database.CommitClipUpload(_scope, current.Id, current.LocalRevision, recordState.RemotePosition, envelopeDigest, SyncRecordEnvelope.SerializeDescriptors(targetFiles), removedFileIds);
                return false;
            }

            var paddedRecordSize = 1 + SyncCrypto.PaddedLength(envelopeBytes.Length) + SyncCrypto.GcmTagSize;
            if (paddedRecordSize > info.MaxRecordBytes)
            {
                RememberRejected(ClipSync.Clips, current.Id, localFingerprint);
                throw new InvalidOperationException("Clip record exceeds the server record size limit.");
            }

            byte[] salt;
            byte[] ciphertext;
            if (pending is not null && string.Equals(pending.EnvelopeDigest, envelopeDigest, StringComparison.Ordinal))
            {
                salt = SyncCrypto.FromBase64Url(pending.WriteSalt);
                ciphertext = SyncCrypto.FromBase64Url(pending.Ciphertext);
            }
            else
            {
                salt = SyncCrypto.Random(SyncCrypto.KeySize);
                ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, ClipSync.Clips, idBytes, salt, envelopeBytes);
            }

            if (ciphertext.Length > info.MaxRecordBytes)
            {
                RememberRejected(ClipSync.Clips, current.Id, localFingerprint);
                throw new InvalidOperationException("Clip record exceeds the server record size limit.");
            }

            var activePending = new PendingUpload(
                envelopeDigest,
                SyncCrypto.Base64Url(salt),
                SyncCrypto.Base64Url(ciphertext),
                targetFiles,
                [.. pendingUploaded]);
            SavePending(ClipSync.Clips, current.Id, recordState, activePending);

            foreach (var (_, descriptor, plaintext) in toUpload)
            {
                var sealedFile = Sealing.SealFile(descriptor.Id, descriptor.Key, plaintext);
                try
                {
                    await _client.UploadFile(descriptor.IdHex, sealedFile, info.ResumableUpload, cancellationToken).ConfigureAwait(false);
                }
                catch (SyncException ex) when (ex.Status == 409)
                {
                    var rest = targetFiles.Where(pair => pair.Value.IdHex != descriptor.IdHex).ToDictionary(static pair => pair.Key, static pair => pair.Value, StringComparer.Ordinal);
                    SavePending(ClipSync.Clips, current.Id, recordState, activePending with { EnvelopeDigest = "", WriteSalt = "", Ciphertext = "", Files = rest });
                    throw new InvalidOperationException("Your server already holds a different file with this id.", ex);
                }

                pendingUploaded.Add(descriptor.IdHex);
                activePending = activePending with { UploadedFileIds = [.. pendingUploaded] };
                SavePending(ClipSync.Clips, current.Id, recordState, activePending);
            }

            ulong? basedOn = recordState is { RemotePosition: > 0 } ? recordState.RemotePosition : null;

            try
            {
                var position = await _client.PutRecord(ClipSync.Clips, idBytes, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                _database.CommitClipUpload(
                    _scope,
                    current.Id,
                    current.LocalRevision,
                    position,
                    envelopeDigest,
                    SyncRecordEnvelope.SerializeDescriptors(targetFiles),
                    removedFileIds);
                return true;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    // The record is gone, so its files are released only after this device writes it again.
                    pendingUploaded.UnionWith(agreedFiles.Values.Select(d => d.IdHex));
                    var carried = activePending with { UploadedFileIds = [.. pendingUploaded] };
                    _database.SaveSyncRecordState(_scope, ClipSync.Clips, current.Id, new SyncRecordState(0, "", "{}", carried.Serialize(), ""));
                    current = _database.FindClip(current.Id) ?? current;
                    continue;
                }

                if (ex.ConflictRecord.Position > (basedOn ?? 0)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Salt, salt)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Ciphertext, ciphertext))
                {
                    _database.CommitClipUpload(
                        _scope,
                        current.Id,
                        current.LocalRevision,
                        ex.ConflictRecord.Position,
                        envelopeDigest,
                        SyncRecordEnvelope.SerializeDescriptors(targetFiles),
                        removedFileIds);
                    return true;
                }

                var (merged, keepDirty) = await ApplyRemoteClipRecordAsync(ex.ConflictRecord, info, cancellationToken).ConfigureAwait(false);
                if (!keepDirty)
                {
                    return false;
                }

                current = merged;
            }
            catch (SyncException ex) when (ex.Status == 413)
            {
                RememberRejected(ClipSync.Clips, current.Id, localFingerprint);
                throw;
            }
        }

        throw new InvalidOperationException("Clip sync conflicted too many times.");
    }

    public async Task<bool> PushSnippetAsync(SnippetRecord snapshot, ServerInfo info, CancellationToken cancellationToken)
    {
        var idBytes = SyncCrypto.FromHex(snapshot.Id);
        var current = snapshot;
        var collection = ClipSync.CollectionOf(snapshot.Kind);

        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            var recordState = _database.GetSyncRecordState(_scope, collection, current.Id);
            var itemObj = SnippetWire.EncodeItem(current);
            var envelope = new SyncRecordEnvelope(itemObj, new Dictionary<string, SyncFileDescriptor>());
            var envelopeBytes = envelope.Encode();
            var envelopeDigest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));

            if (recordState is not null && string.Equals(recordState.EnvelopeDigest, envelopeDigest, StringComparison.Ordinal))
            {
                _database.CommitSnippetUpload(_scope, collection, current.Id, current.LocalRevision, recordState.RemotePosition, envelopeDigest);
                return false;
            }

            var paddedRecordSize = 1 + SyncCrypto.PaddedLength(envelopeBytes.Length) + SyncCrypto.GcmTagSize;
            if (paddedRecordSize > info.MaxRecordBytes)
            {
                throw new InvalidOperationException("Snippet record exceeds the server record size limit.");
            }

            var salt = SyncCrypto.Random(SyncCrypto.KeySize);
            var ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, collection, idBytes, salt, envelopeBytes);
            ulong? basedOn = recordState is { RemotePosition: > 0 } ? recordState.RemotePosition : null;

            try
            {
                var position = await _client.PutRecord(collection, idBytes, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                _database.CommitSnippetUpload(_scope, collection, current.Id, current.LocalRevision, position, envelopeDigest);
                return true;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    _database.SaveSyncRecordState(_scope, collection, current.Id, new SyncRecordState(0, "", "{}", "", ""));
                    current = _database.FindSnippet(current.Id) ?? current;
                    continue;
                }

                if (ex.ConflictRecord.Position > (basedOn ?? 0)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Salt, salt)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Ciphertext, ciphertext))
                {
                    _database.CommitSnippetUpload(_scope, collection, current.Id, current.LocalRevision, ex.ConflictRecord.Position, envelopeDigest);
                    return true;
                }

                var (merged, keepDirty) = ApplyRemoteSnippetRecord(ex.ConflictRecord);
                if (!keepDirty)
                {
                    return false;
                }

                current = merged;
            }
        }

        throw new InvalidOperationException("Snippet sync conflicted too many times.");
    }

    public async Task<SyncAccountState> RegisterInboxKeyAsync(CancellationToken cancellationToken)
    {
        var state = _database.GetSyncAccountState(_scope);
        var includeXWing = PostQuantum.XWingWorks;
        if (state.InboxReady && (state.InboxXWingSettled || !includeXWing))
        {
            return state;
        }

        try
        {
            await _client.PutInboxKey(cancellationToken).ConfigureAwait(false);
            state = state with { InboxReady = true, InboxXWingSettled = includeXWing };
        }
        catch (SyncException ex) when (ex.Status == 409 && ex.Code == "inbox-key-downgrade")
        {
            state = state with { InboxReady = true, InboxXWingSettled = true };
        }

        _database.SaveSyncAccountState(_scope, state);
        return state;
    }

    public async Task<int> ImportInboxAsync(ServerInfo info, List<string> issues, CancellationToken cancellationToken)
    {
        string? after = null;
        var imported = 0;
        var toldUnopenable = false;

        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var page = await _client.ListInbox(after, cancellationToken).ConfigureAwait(false);
            foreach (var item in page.Items)
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    var result = await ImportSingleInboxItemAsync(item, info, cancellationToken).ConfigureAwait(false);
                    if (result == InboxOutcome.Created)
                    {
                        imported++;
                        await SafeDeleteInboxAsync(item.Id, cancellationToken).ConfigureAwait(false);
                    }
                    else if (result == InboxOutcome.Already)
                    {
                        await SafeDeleteInboxAsync(item.Id, cancellationToken).ConfigureAwait(false);
                    }
                }
                catch (InboxNeedsAnotherDeviceException)
                {
                    if (_reportedUnopenableInbox.Add(item.Id) && !toldUnopenable)
                    {
                        toldUnopenable = true;
                        issues.Add(InboxNeedsAnotherDeviceException.Notice);
                    }
                }
                catch (Exception ex) when (ex is UnimportableInboxItemException or SyncException { Status: SyncException.TooLargeStatus, Code: SyncException.TooLargeCode })
                {
                    // An item this build can never import is no use to anyone, so it is removed from the server; waiting would only repeat the failure.
                    // Every other failure keeps the item queued, because it may pass; a full account (quota-exceeded) clears when space is freed.
                    _onError?.Invoke("Inbox", new InvalidOperationException("Inbox " + item.Id[..Math.Min(8, item.Id.Length)] + " cannot be imported and was deleted: " + ex.Message, ex));
                    await SafeDeleteInboxAsync(item.Id, cancellationToken).ConfigureAwait(false);
                }
                catch (Exception ex) when (IsItemLevelFailure(ex))
                {
                    issues.Add("Inbox " + item.Id[..Math.Min(8, item.Id.Length)] + ": " + ex.Message);
                }
            }

            if (!page.More)
            {
                return imported;
            }

            if (string.Equals(page.Next, after, StringComparison.Ordinal))
            {
                throw new InvalidOperationException("The server returned a stalled inbox cursor.");
            }

            after = page.Next;
        }
    }

    public sealed record CreatedShare(byte[] Id, string Link);

    public async Task<CreatedShare> Share(ClipRecord clip, string webClientOrigin, TimeSpan lifetime, bool oneView, CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(webClientOrigin))
        {
            throw new InvalidOperationException("Set a web client address in Sync settings before sharing links.");
        }

        if (Sealing.IsApiHostCoveredByClient(webClientOrigin, _client.Origin))
        {
            throw new InvalidOperationException(Sealing.SeparateWebClientHostError);
        }

        if (clip.Deleted)
        {
            throw new InvalidOperationException("A deleted clip cannot be shared.");
        }

        string shareJson;
        if (clip.Kind == "image")
        {
            if (clip.Image is not { Length: > 0 })
            {
                throw new InvalidOperationException("That image is no longer stored.");
            }

            shareJson = Sealing.ImageShareJson(clip.Image, clip.Title);
        }
        else if (clip.Kind is "text" or "link")
        {
            shareJson = Sealing.TextShareJson(clip.FullText, clip.Title);
        }
        else
        {
            throw new InvalidOperationException("That clip kind cannot be shared.");
        }

        var id = SyncCrypto.Random(SyncCrypto.IdSize);
        var (key, ciphertext) = Sealing.SealShare(id, ProtocolJson.Utf8(shareJson), ReadOnlySpan<byte>.Empty);
        var expires = DateTimeOffset.UtcNow.Add(lifetime).ToUnixTimeSeconds();
        await _client.CreateShare(id, ciphertext, expires, oneView, cancellationToken).ConfigureAwait(false);
        return new CreatedShare(id, Sealing.ShareLink(webClientOrigin, _client.Origin, id, key));
    }

    public Task DeleteShare(byte[] id, CancellationToken cancellationToken)
        => _client.DeleteShare(id, cancellationToken);

    private enum InboxOutcome { Created, Already, Skipped }

    /// <summary>An inbox item that cannot be opened, read, fitted into the server's limits or accepted by any version of this client, whatever else changes.</summary>
    private sealed class UnimportableInboxItemException(string message, Exception? inner = null) : Exception(message, inner);

    private async Task<InboxOutcome> ImportSingleInboxItemAsync(InboxItem item, ServerInfo info, CancellationToken cancellationToken)
    {
        byte[] itemIdBytes;
        InboxPlain plain;
        try
        {
            itemIdBytes = SyncCrypto.FromHex(item.Id);
            if (itemIdBytes.Length != SyncCrypto.IdSize)
            {
                throw new FormatException("Inbox item ID is invalid.");
            }

            plain = _client.ReadInbox(item);
        }
        catch (Exception ex) when (ex is FormatException or CryptographicException or JsonException)
        {
            throw new UnimportableInboxItemException(ex.Message, ex);
        }

        if (plain.Save is not null)
        {
            return ImportSavedFromInbox(itemIdBytes, plain);
        }

        var whenMs = (plain.ReceivedAt > 0 ? plain.ReceivedAt : DateTimeOffset.UtcNow.ToUnixTimeSeconds()) * 1000L;
        var source = InboxSourceLabel(plain);
        var clipsToWrite = BuildInboxClips(itemIdBytes, plain, source, whenMs);
        if (clipsToWrite.Count == 0)
        {
            throw new UnimportableInboxItemException("The item has nothing to make a clip from.");
        }

        var anyCreated = false;
        var allAlready = true;
        foreach (var (clipIdBytes, clip, textFile, imageFile) in clipsToWrite)
        {
            var clipId = SyncCrypto.Hex(clipIdBytes);
            var recordState = _database.GetSyncRecordState(_scope, ClipSync.Clips, clipId);
            var pending = PendingUpload.Deserialize(recordState?.PendingJson, _onError);
            var existing = await _client.GetRecord(ClipSync.Clips, clipId, cancellationToken).ConfigureAwait(false);
            if (existing is not null)
            {
                if (!await ReconcileInboxStageAsync(clipIdBytes, existing, pending, cancellationToken).ConfigureAwait(false))
                {
                    throw new InvalidOperationException("The inbox clip is already stored but its files could not be checked.");
                }

                continue;
            }

            var stagedFiles = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
            if (pending is not null)
            {
                foreach (var pair in pending.Files)
                {
                    stagedFiles[pair.Key] = pair.Value;
                }
            }

            var uploaded = new HashSet<string>(pending?.UploadedFileIds ?? [], StringComparer.Ordinal);
            var files = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
            if (textFile is { Length: > 0 })
            {
                files["text"] = await StageInboxFileAsync(clipId, "text", textFile, recordState, pending, stagedFiles, uploaded, info, cancellationToken).ConfigureAwait(false);
            }

            if (imageFile is { Length: > 0 })
            {
                files["image"] = await StageInboxFileAsync(clipId, "image", imageFile, recordState, pending, stagedFiles, uploaded, info, cancellationToken).ConfigureAwait(false);
            }

            var itemObj = ClipWire.EncodeItem(clip, files.ContainsKey("text"), files.ContainsKey("image"), hasRichFile: false);
            var envelope = new SyncRecordEnvelope(itemObj, files);
            var envelopeBytes = envelope.Encode();
            var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            byte[] salt;
            byte[] ciphertext;
            if (pending is not null
                && string.Equals(pending.EnvelopeDigest, digest, StringComparison.Ordinal)
                && pending.WriteSalt.Length > 0
                && pending.Ciphertext.Length > 0)
            {
                salt = SyncCrypto.FromBase64Url(pending.WriteSalt);
                ciphertext = SyncCrypto.FromBase64Url(pending.Ciphertext);
            }
            else
            {
                salt = SyncCrypto.Random(SyncCrypto.KeySize);
                ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, ClipSync.Clips, clipIdBytes, salt, envelopeBytes);
            }

            if (ciphertext.Length > info.MaxRecordBytes)
            {
                await CleanupUploadedFilesAsync(uploaded.ToList(), cancellationToken).ConfigureAwait(false);
                ClearClipPending(clipId);
                throw new UnimportableInboxItemException("It is bigger than the server's record limit.");
            }

            pending = new PendingUpload(digest, SyncCrypto.Base64Url(salt), SyncCrypto.Base64Url(ciphertext), files, uploaded.ToList());
            SavePending(ClipSync.Clips, clipId, recordState, pending);
            try
            {
                await _client.PutRecord(ClipSync.Clips, clipIdBytes, salt, ciphertext, null, cancellationToken).ConfigureAwait(false);
                await ReleaseUnreferencedInboxFilesAsync(uploaded, files, cancellationToken).ConfigureAwait(false);
                ClearClipPending(clipId);
                anyCreated = true;
                allAlready = false;
            }
            catch (SyncException ex) when (IsRecordWriteRefused(ex.Status))
            {
                // A lost create can surface as a conflict once the record exists. Files that record
                // names stay; only a refusal that proves the record was not stored drops the uploads.
                if (ex.Status == 409 || (ex.Status == 412 && ex.ConflictRecord is not null))
                {
                    var conflict = ex.ConflictRecord ?? await _client.GetRecord(ClipSync.Clips, clipId, cancellationToken).ConfigureAwait(false);
                    if (conflict is not null)
                    {
                        if (!await ReconcileInboxStageAsync(clipIdBytes, conflict, pending, cancellationToken).ConfigureAwait(false))
                        {
                            throw new InvalidOperationException("The inbox clip is already stored but its files could not be checked.");
                        }

                        continue;
                    }
                }

                await CleanupUploadedFilesAsync(uploaded.ToList(), cancellationToken).ConfigureAwait(false);
                ClearClipPending(clipId);
                throw;
            }
        }

        return anyCreated ? InboxOutcome.Created : (allAlready ? InboxOutcome.Already : InboxOutcome.Skipped);
    }

    private async Task<SyncFileDescriptor> StageInboxFileAsync(
        string clipId,
        string name,
        byte[] bytes,
        SyncRecordState? recordState,
        PendingUpload? pending,
        Dictionary<string, SyncFileDescriptor> stagedFiles,
        HashSet<string> uploaded,
        ServerInfo info,
        CancellationToken cancellationToken)
    {
        if (SyncCrypto.FileSealedSize(bytes.Length) > info.MaxFileBytes || bytes.Length > info.MaxFileBytes)
        {
            throw new UnimportableInboxItemException("An attachment is bigger than the server's file limit.");
        }

        var sha = SyncCrypto.Sha256(bytes);
        SyncFileDescriptor? chosen = null;
        if (stagedFiles.TryGetValue(name, out var existing) && existing.MatchesContent(bytes.Length, sha))
        {
            chosen = existing;
        }

        for (var attempt = 0; attempt < InboxFileIdAttempts; attempt++)
        {
            if (chosen is null)
            {
                chosen = new SyncFileDescriptor(
                    SyncCrypto.Random(SyncCrypto.IdSize),
                    SyncCrypto.Random(SyncCrypto.KeySize),
                    (ulong)bytes.Length,
                    (ulong)SyncCrypto.FileChunkCount(bytes.Length),
                    sha);
                stagedFiles[name] = chosen;
            }

            if (uploaded.Contains(chosen.IdHex))
            {
                return chosen;
            }

            SaveInboxStage(clipId, recordState, pending, stagedFiles, uploaded);
            var sealedFile = Sealing.SealFile(chosen.Id, chosen.Key, bytes);
            try
            {
                await _client.UploadFile(chosen.IdHex, sealedFile, info.ResumableUpload, cancellationToken).ConfigureAwait(false);
                uploaded.Add(chosen.IdHex);
                SaveInboxStage(clipId, recordState, pending, stagedFiles, uploaded);
                return chosen;
            }
            catch (SyncException ex) when (ex.Status == 409 && ex.Code == "exists" && attempt + 1 < InboxFileIdAttempts)
            {
                chosen = null;
            }
        }

        throw new InvalidOperationException("Could not allocate a unique file ID for an inbox attachment.");
    }

    private async Task<bool> ReconcileInboxStageAsync(byte[] clipIdBytes, StoredRecord record, PendingUpload? pending, CancellationToken cancellationToken)
    {
        if (pending is null)
        {
            return true;
        }

        HashSet<string> referenced;
        try
        {
            var plain = Sealing.OpenRecord(_client.Keys, ClipSync.Clips, clipIdBytes, record.Salt, record.Ciphertext);
            var envelope = SyncRecordEnvelope.Decode(plain);
            referenced = new HashSet<string>(envelope.Files.Values.Select(descriptor => descriptor.IdHex), StringComparer.Ordinal);
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException or JsonException or InvalidOperationException)
        {
            _onError?.Invoke("InboxFile", ex);
            return false;
        }

        var orphans = pending.UploadedFileIds.Where(fileId => !referenced.Contains(fileId)).ToList();
        await CleanupUploadedFilesAsync(orphans, cancellationToken).ConfigureAwait(false);
        ClearClipPending(SyncCrypto.Hex(clipIdBytes));
        return true;
    }

    private async Task ReleaseUnreferencedInboxFilesAsync(
        HashSet<string> uploaded,
        IReadOnlyDictionary<string, SyncFileDescriptor> kept,
        CancellationToken cancellationToken)
    {
        var keptIds = new HashSet<string>(kept.Values.Select(descriptor => descriptor.IdHex), StringComparer.Ordinal);
        var orphans = uploaded.Where(fileId => !keptIds.Contains(fileId)).ToList();
        if (orphans.Count > 0)
        {
            await CleanupUploadedFilesAsync(orphans, cancellationToken).ConfigureAwait(false);
        }
    }

    private void SaveInboxStage(
        string clipId,
        SyncRecordState? recordState,
        PendingUpload? pending,
        Dictionary<string, SyncFileDescriptor> files,
        HashSet<string> uploaded)
    {
        var stage = new PendingUpload(
            pending?.EnvelopeDigest ?? "",
            pending?.WriteSalt ?? "",
            pending?.Ciphertext ?? "",
            files,
            uploaded.ToList());
        SavePending(ClipSync.Clips, clipId, recordState, stage);
    }

    private void ClearClipPending(string id)
    {
        var current = _database.GetSyncRecordState(_scope, ClipSync.Clips, id);
        if (current is null || current.PendingJson.Length == 0)
        {
            return;
        }

        _database.SaveSyncRecordState(_scope, ClipSync.Clips, id, current with { PendingJson = "" });
    }

    private static bool IsRecordWriteRefused(int status) =>
        status is 400 or 401 or 403 or 404 or 409 or 412 or 413 or 429;

    private static List<(byte[] Id, ClipRecord Clip, byte[]? TextFile, byte[]? ImageFile)> BuildInboxClips(
        byte[] itemIdBytes,
        InboxPlain plain,
        string source,
        long whenMs)
    {
        var result = new List<(byte[], ClipRecord, byte[]?, byte[]?)>();
        if (plain.Kind != "email")
        {
            var textClip = CreateInboxTextClip(itemIdBytes, plain.Text, plain.Title, source, whenMs);
            result.Add((itemIdBytes, textClip, textClip.TextBlob, null));
            return result;
        }

        var otherNotes = new List<string>();
        var attachmentClips = new List<(byte[], ClipRecord, byte[]?, byte[]?)>();
        for (var index = 0; index < plain.Attachments.Count; index++)
        {
            var attachment = plain.Attachments[index];
            var clipIdBytes = SyncCrypto.InboxAttachmentId(itemIdBytes, index);
            var mime = attachment.Mime.ToLowerInvariant();
            if (mime.StartsWith("image/", StringComparison.Ordinal))
            {
                var imageClip = new ClipRecord
                {
                    Id = SyncCrypto.Hex(clipIdBytes),
                    Kind = "image",
                    Title = string.IsNullOrWhiteSpace(attachment.Name) ? "Image" : attachment.Name,
                    Body = "",
                    SourceApp = source,
                    Created = whenMs,
                    Changed = whenMs,
                    Image = attachment.Data,
                    FromInbox = true,
                    InboxSource = source,
                };
                attachmentClips.Add((clipIdBytes, imageClip, null, attachment.Data));
            }
            else if (mime.StartsWith("text/", StringComparison.Ordinal) || mime == "application/json")
            {
                var text = TryDecodeUtf8(attachment.Data);
                if (!string.IsNullOrWhiteSpace(text))
                {
                    var textClip = CreateInboxTextClip(clipIdBytes, text, attachment.Name, source, whenMs);
                    attachmentClips.Add((clipIdBytes, textClip, textClip.TextBlob, null));
                }
                else
                {
                    otherNotes.Add($"[Attachment: {attachment.Name} ({attachment.Mime})]");
                }
            }
            else
            {
                otherNotes.Add($"[Attachment: {attachment.Name} ({attachment.Mime})]");
            }
        }

        var sections = new List<string>();
        if (!string.IsNullOrWhiteSpace(plain.Title))
        {
            sections.Add(plain.Title.Trim());
        }

        var trimmedBody = plain.Text.Trim();
        if (trimmedBody.Length > 0)
        {
            sections.Add(trimmedBody);
        }

        if (otherNotes.Count > 0)
        {
            sections.Add(string.Join('\n', otherNotes));
        }

        if (sections.Count > 0)
        {
            var bodyClip = CreateInboxTextClip(itemIdBytes, string.Join("\n\n", sections), plain.Title, source, whenMs);
            result.Add((itemIdBytes, bodyClip, bodyClip.TextBlob, null));
        }

        result.AddRange(attachmentClips);
        return result;
    }

    private static ClipRecord CreateInboxTextClip(byte[] clipIdBytes, string text, string? title, string source, long whenMs)
    {
        var clip = new ClipRecord
        {
            Id = SyncCrypto.Hex(clipIdBytes),
            Kind = TextCapturePlan.IsLink(text) ? "link" : "text",
            Title = !string.IsNullOrWhiteSpace(title) ? title.Trim() : TextCapturePlan.FirstLine(text),
            Body = "",
            SourceApp = source,
            Created = whenMs,
            Changed = whenMs,
            FromInbox = true,
            InboxSource = source,
        };
        TextCapturePlan.Apply(clip, text);
        if (clip.Title.Length == 0)
        {
            clip.Title = "Clip";
        }

        return clip;
    }

    private static string InboxSourceLabel(InboxPlain plain)
    {
        if (plain.Kind == "email")
        {
            return string.IsNullOrWhiteSpace(plain.Sender)
                ? "From email"
                : "From email · " + plain.Sender.Trim();
        }

        return "From " + plain.Kind + " · " + plain.Source;
    }

    private static string? TryDecodeUtf8(byte[] data)
    {
        try
        {
            var strict = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);
            return strict.GetString(data);
        }
        catch (DecoderFallbackException)
        {
            return null;
        }
    }

    private async Task<bool> ApplyRemoteRecordAsync(StoredRecord record, ServerInfo info, CancellationToken cancellationToken)
    {
        if (record.Collection == ClipSync.Clips)
        {
            await ApplyRemoteClipRecordAsync(record, info, cancellationToken).ConfigureAwait(false);
            return true;
        }

        if (record.Collection is ClipSync.Snippets or ClipSync.Quicklinks)
        {
            ApplyRemoteSnippetRecord(record);
            return true;
        }

        if (record.Collection == ClipSync.Settings)
        {
            ApplyRemoteRetention(record);
            return true;
        }

        if (record.Collection == ClipSync.Devices)
        {
            TryStoreRemoteDevice(record);
            return true;
        }

        if (JsonCollections.ContainsKey(record.Collection))
        {
            ApplyRemoteJsonRecord(record);
            return true;
        }

        if (record.Collection == ClipSync.Saved)
        {
            ApplyRemoteSavedRecord(record);
            return true;
        }

        return false;
    }

    private async Task<(ClipRecord Merged, bool KeepDirty)> ApplyRemoteClipRecordAsync(StoredRecord record, ServerInfo info, CancellationToken cancellationToken)
    {
        if (record.Ciphertext.Length > info.MaxRecordBytes)
        {
            throw new InvalidOperationException("Remote clip record exceeds server size limit.");
        }

        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys, ClipSync.Clips, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelope.Encode()));

        var existingLocal = _database.FindClip(record.Id);
        byte[]? textBytes = null;
        byte[]? imageBytes = null;

        if (envelope.Files.TryGetValue("text", out var textDesc))
        {
            if (existingLocal?.TextBlob is { Length: > 0 } localText && textDesc.MatchesContent(localText.Length, SyncCrypto.Sha256(localText)))
            {
                textBytes = localText;
            }
            else
            {
                textBytes = await DownloadFileAsync(textDesc, YankDatabase.MaxTextBytes, info, cancellationToken).ConfigureAwait(false);
            }
        }

        if (envelope.Files.TryGetValue("image", out var imageDesc))
        {
            if (existingLocal?.Image is { Length: > 0 } localImage && imageDesc.MatchesContent(localImage.Length, SyncCrypto.Sha256(localImage)))
            {
                imageBytes = localImage;
            }
            else
            {
                imageBytes = await DownloadFileAsync(imageDesc, YankDatabase.MaxImageBytes, info, cancellationToken).ConfigureAwait(false);
            }
        }

        var remoteClip = ClipWire.DecodeItem(record.Id, envelope.Item, envelope.Files, textBytes, imageBytes);
        var filesJson = SyncRecordEnvelope.SerializeDescriptors(envelope.Files);
        var priorState = _database.GetSyncRecordState(_scope, ClipSync.Clips, record.Id);
        var priorAgreed = SyncRecordEnvelope.DeserializeDescriptors(priorState?.FilesJson ?? "{}");
        var stagedJson = priorState?.PendingJson ?? "";
        var staged = PendingUpload.Deserialize(stagedJson, _onError);
        var remoteIds = new HashSet<string>(envelope.Files.Values.Select(descriptor => descriptor.IdHex), StringComparer.Ordinal);
        var retired = new HashSet<string>(StringComparer.Ordinal);
        var agreedDropped = new List<string>();
        foreach (var descriptor in priorAgreed.Values)
        {
            if (!remoteIds.Contains(descriptor.IdHex))
            {
                retired.Add(descriptor.IdHex);
                agreedDropped.Add(descriptor.IdHex);
            }
        }

        var uploadedDropped = new List<string>();
        if (staged is not null)
        {
            foreach (var fileId in staged.UploadedFileIds)
            {
                if (!remoteIds.Contains(fileId))
                {
                    retired.Add(fileId);
                    uploadedDropped.Add(fileId);
                }
            }
        }

        var retained = remoteIds.ToList();
        var keepDirtyResult = false;
        var merged = _database.CommitClipMerge(
            _scope,
            record.Id,
            latestLocal =>
            {
                var (combined, keepDirty) = ClipWire.Merge(latestLocal, remoteClip);
                keepDirtyResult = keepDirty;
                return (combined, keepDirty);
            },
            record.Position,
            digest,
            filesJson,
            ReusablePendingJson(staged, stagedJson, retired),
            uploadedDropped,
            agreedDropped,
            retained);
        return (merged, keepDirtyResult);
    }

    private (SnippetRecord Merged, bool KeepDirty) ApplyRemoteSnippetRecord(StoredRecord record)
    {
        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys, record.Collection, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelope.Encode()));
        var kind = record.Collection == ClipSync.Quicklinks ? SavedKind.Link : SavedKind.Text;
        var remoteSnippet = SnippetWire.DecodeItem(record.Id, envelope.Item, envelope.Files, kind);
        var keepDirtyResult = false;
        var merged = _database.CommitSnippetMerge(
            _scope,
            record.Collection,
            record.Id,
            latestLocal =>
            {
                var (combined, keepDirty) = SnippetWire.Merge(latestLocal, remoteSnippet);
                keepDirtyResult = keepDirty;
                return (combined, keepDirty);
            },
            record.Position,
            digest);
        return (merged, keepDirtyResult);
    }

    private void TryStoreRemoteDevice(StoredRecord record)
    {
        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys, ClipSync.Devices, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        var device = SyncDeviceRecord.DecodeItem(record.Id, envelope.Item, envelope.Files);
        var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelope.Encode()));
        _database.SaveDeviceRecord(_scope, record.Id, CanonicalJson.Serialize(device.EncodeItem()));
        _database.SaveSyncRecordState(_scope, ClipSync.Devices, record.Id, new SyncRecordState(record.Position, digest, "{}", "", ""));
    }

    private async Task<byte[]> DownloadFileAsync(SyncFileDescriptor descriptor, int maxAllowedBytes, ServerInfo info, CancellationToken cancellationToken)
    {
        if (descriptor.Length > (ulong)maxAllowedBytes || SyncCrypto.FileSealedSize((long)descriptor.Length) > info.MaxFileBytes)
        {
            throw new InvalidOperationException("Remote file exceeds size limits.");
        }

        var stored = await _client.GetFile(descriptor.IdHex, cancellationToken).ConfigureAwait(false)
            ?? throw new InvalidOperationException("The server has no file for a clip.");
        return Sealing.OpenFile(descriptor.Id, descriptor.Key, stored, (int)descriptor.Length, descriptor.Sha256);
    }

    private async Task DeleteRemovedFilesAsync(CancellationToken cancellationToken)
    {
        foreach (var fileId in _database.ListFileRemovals(_scope))
        {
            cancellationToken.ThrowIfCancellationRequested();
            await _client.DeleteFile(fileId, cancellationToken).ConfigureAwait(false);
            _database.RemoveFileRemoval(_scope, fileId);
        }
    }

    private async Task CleanupUploadedFilesAsync(IReadOnlyList<string> fileIds, CancellationToken cancellationToken)
    {
        foreach (var fileId in fileIds)
        {
            try
            {
                await _client.DeleteFile(fileId, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _onError?.Invoke("FileCleanup", ex);
            }
        }
    }

    private async Task SafeDeleteInboxAsync(string id, CancellationToken cancellationToken)
    {
        try
        {
            await _client.DeleteInbox(id, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _onError?.Invoke("InboxDelete", ex);
        }
    }

    private void MarkDeviceRegistered(string deviceIdHex, string recordJson)
    {
        _database.SaveDeviceRecord(_scope, deviceIdHex, recordJson);
        var accountState = _database.GetSyncAccountState(_scope);
        if (!accountState.DeviceRegistered)
        {
            _database.SaveSyncAccountState(_scope, accountState with { DeviceRegistered = true });
        }
    }

    private void MarkNeedsInventory()
    {
        var state = _database.GetSyncAccountState(_scope);
        if (!state.NeedsInventory)
        {
            _database.SaveSyncAccountState(_scope, state with { NeedsInventory = true });
        }
    }

    private void SavePending(string collection, string id, SyncRecordState? existing, PendingUpload pending)
    {
        var updated = (existing ?? new SyncRecordState(0, "", "{}", "", "")) with { PendingJson = pending.Serialize() };
        _database.SaveSyncRecordState(_scope, collection, id, updated);
    }

    private void RememberRejected(string collection, string id, string localFingerprint)
    {
        var current = _database.GetSyncRecordState(_scope, collection, id) ?? new SyncRecordState(0, "", "{}", "", "");
        _database.SaveSyncRecordState(_scope, collection, id, current with { RejectedDigest = localFingerprint });
    }

    private static string ReusablePendingJson(PendingUpload? staged, string stagedJson, HashSet<string> retired)
    {
        if (staged is null)
        {
            return "";
        }

        if (retired.Count == 0)
        {
            return stagedJson;
        }

        var files = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
        var changed = false;
        foreach (var pair in staged.Files)
        {
            if (retired.Contains(pair.Value.IdHex))
            {
                changed = true;
                continue;
            }

            files[pair.Key] = pair.Value;
        }

        var uploaded = new List<string>(staged.UploadedFileIds.Count);
        foreach (var fileId in staged.UploadedFileIds)
        {
            if (retired.Contains(fileId))
            {
                changed = true;
                continue;
            }

            uploaded.Add(fileId);
        }

        if (!changed)
        {
            return stagedJson;
        }

        if (files.Count == 0 && uploaded.Count == 0)
        {
            return "";
        }

        return new PendingUpload(staged.EnvelopeDigest, staged.WriteSalt, staged.Ciphertext, files, uploaded).Serialize();
    }

    private static List<string> UnreferencedFileIds(IEnumerable<string> candidates, IReadOnlyDictionary<string, SyncFileDescriptor> kept)
    {
        var keptIds = new HashSet<string>(kept.Values.Select(d => d.IdHex), StringComparer.Ordinal);
        return candidates.Where(id => !keptIds.Contains(id)).Distinct(StringComparer.Ordinal).ToList();
    }

    private static string ComputeLocalFingerprint(JsonObject itemObj, IReadOnlyDictionary<string, byte[]> localFiles, ServerInfo info)
    {
        var obj = new JsonObject
        {
            ["item"] = itemObj.DeepClone(),
            ["maxFileBytes"] = info.MaxFileBytes,
            ["maxRecordBytes"] = info.MaxRecordBytes,
        };
        var filesObj = new JsonObject();
        foreach (var pair in localFiles.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
        {
            filesObj[pair.Key] = new JsonObject
            {
                ["length"] = pair.Value.Length,
                ["sha256"] = SyncCrypto.Hex(SyncCrypto.Sha256(pair.Value)),
            };
        }

        obj["files"] = filesObj;
        return SyncCrypto.Hex(SyncCrypto.Sha256(CanonicalJson.SerializeToUtf8Bytes(obj)));
    }

    private static bool IsItemLevelFailure(Exception ex) => ex switch
    {
        OperationCanceledException => false,
        HttpRequestException => false,
        SyncException syncEx => syncEx is not AccountUnknownException
            && syncEx.Status is 400 or 404 or 413
            && syncEx.Code is not ("invalid_dpop_proof" or "use_dpop_nonce" or "invalid_grant"),
        FormatException => true,
        CryptographicException => true,
        JsonException => true,
        InvalidOperationException => true,
        _ => false,
    };

    private sealed record PendingUpload(
        string EnvelopeDigest,
        string WriteSalt,
        string Ciphertext,
        Dictionary<string, SyncFileDescriptor> Files,
        List<string> UploadedFileIds)
    {
        public string Serialize()
        {
            var filesObj = new JsonObject();
            foreach (var pair in Files.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
            {
                filesObj[pair.Key] = pair.Value.ToJson();
            }

            var uploaded = new JsonArray();
            foreach (var id in UploadedFileIds)
            {
                uploaded.Add(id);
            }

            var root = new JsonObject
            {
                ["ciphertext"] = Ciphertext,
                ["envelopeDigest"] = EnvelopeDigest,
                ["files"] = filesObj,
                ["uploaded"] = uploaded,
                ["writeSalt"] = WriteSalt,
            };
            return CanonicalJson.Serialize(root);
        }

        public static PendingUpload? Deserialize(string? json, Action<string, Exception>? onError)
        {
            if (string.IsNullOrWhiteSpace(json))
            {
                return null;
            }

            try
            {
                if (JsonNode.Parse(json) is not JsonObject root)
                {
                    return null;
                }

                var digest = root["envelopeDigest"]?.GetValue<string>() ?? "";
                var salt = root["writeSalt"]?.GetValue<string>() ?? "";
                var ciphertext = root["ciphertext"]?.GetValue<string>() ?? "";
                var sealedParts = (digest.Length > 0 ? 1 : 0) + (salt.Length > 0 ? 1 : 0) + (ciphertext.Length > 0 ? 1 : 0);
                if (sealedParts is not (0 or 3))
                {
                    throw new FormatException("Pending upload is missing part of its sealed record.");
                }

                var files = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
                if (root["files"] is JsonObject filesObj)
                {
                    foreach (var pair in filesObj)
                    {
                        if (pair.Value is JsonObject desc)
                        {
                            files[pair.Key] = SyncFileDescriptor.FromJson(desc);
                        }
                    }
                }

                var uploaded = new List<string>();
                if (root["uploaded"] is JsonArray uploadedArr)
                {
                    foreach (var item in uploadedArr)
                    {
                        if (item?.GetValue<string>() is string id)
                        {
                            uploaded.Add(id);
                        }
                    }
                }

                if (sealedParts == 0 && files.Count == 0 && uploaded.Count == 0)
                {
                    return null;
                }

                return new PendingUpload(digest, salt, ciphertext, files, uploaded);
            }
            catch (Exception ex) when (ex is JsonException or FormatException or InvalidOperationException)
            {
                onError?.Invoke("PendingState", ex);
                return null;
            }
        }
    }
}
