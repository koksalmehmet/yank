// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

/// <summary>What a device keeps in its protected store besides the account key chain.</summary>
public interface IKeyChainStore
{
    /// <summary>The 20-byte secret of this device's wrap key pair, or null before the first one is made.</summary>
    byte[]? LoadWrapSecret();

    void SaveWrapSecret(byte[] secret);

    /// <summary>The chain of a rotation that was sent and not yet seen to succeed.</summary>
    byte[]? LoadPendingChain();

    void SavePendingChain(byte[] chain);

    void ClearPendingChain();

    /// <summary>Replaces the stored account key chain with a longer one.</summary>
    void SaveChain(byte[] chain);
}

public enum KeyChainFailure
{
    /// <summary>The account has no recovery key of its own, and a rotation seals the new chain to one.</summary>
    RecoveryUnavailable,

    /// <summary>The device to remove is not in the list the server returned.</summary>
    DeviceMissing,

    /// <summary>A device cannot remove itself.</summary>
    CurrentDevice,

    /// <summary>This device does not hold the newest key of the account, so it cannot rotate it.</summary>
    EpochMismatch,

    /// <summary>The newest key of this device is no longer in the chain: more than 14 rotations passed while it was away.</summary>
    PairAgain,

    /// <summary>A key wrap, a mac or the recovery data did not check out.</summary>
    Unverified,

    NoAccountForRecoveryKey,
}

public sealed class KeyChainException : Exception
{
    public KeyChainException(KeyChainFailure failure, string message, Exception? inner = null) : base(message, inner)
    {
        Failure = failure;
    }

    public KeyChainFailure Failure { get; }
}

/// <summary>The result of removing one device: the key chain after the rotation and the devices that could not take it.</summary>
public sealed record RotationResult(AccountKeys Keys, IReadOnlyList<string> DroppedNames);

/// <summary>
/// Keeps this device's place in the account's key chain: publishes its wrap key, collects a key chain another device
/// sent, settles a rotation this device started, and removes a device by rotating the key. The signed-in client keeps
/// its old keys until its owner opens a new one from <see cref="Keys"/>.
/// </summary>
public sealed class KeyChainSync
{
    private const int ExistsStatus = 409;
    private const string ExistsCode = "exists";
    private const int EpochMismatchStatus = 409;
    private const string EpochMismatchCode = "epoch-mismatch";
    private const int NewRecoveryAttempts = 2;

    private readonly SyncClient _client;
    private readonly IKeyChainStore _store;
    private readonly byte[] _deviceId;
    private readonly Action<string, Exception>? _onError;

    public KeyChainSync(SyncClient client, IKeyChainStore store, byte[] deviceId, Action<string, Exception>? onError = null)
    {
        _onError = onError;
        _client = client;
        _store = store;
        _deviceId = deviceId;
        Keys = client.Keys;
    }

    /// <summary>The keys this device holds now. They differ from the client's keys after a rotation or a collected wrap.</summary>
    public AccountKeys Keys { get; private set; }

    /// <summary>Settles an unfinished rotation, collects a waiting wrap and makes sure the server holds this device's wrap key.</summary>
    public async Task MaintainAsync(CancellationToken cancellationToken)
    {
        await SettleRotationAsync(cancellationToken).ConfigureAwait(false);
        await CollectWrapAsync(cancellationToken).ConfigureAwait(false);
        await RegisterWrapKeyAsync(cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Collects any newer key chain and checks that the chain held here is the newest one, by this device's own entry on the server.
    /// A device that approves another with a stale chain sends it a chain the account no longer accepts. Throws
    /// <see cref="KeyChainFailure.EpochMismatch"/> when the chain is not the newest.
    /// </summary>
    public async Task<AccountKeys> EnsureCurrentAsync(CancellationToken cancellationToken)
    {
        await MaintainAsync(cancellationToken).ConfigureAwait(false);
        var registered = await RegisterWrapKeyAsync(cancellationToken).ConfigureAwait(false);
        EnsureHoldsNewestKey(registered.List, registered.Pair);
        return Keys;
    }

    /// <summary>
    /// Removes one device by moving the account to a new key and a new recovery key. Every remaining device with a verified wrap
    /// key gets the new chain; the others are dropped and must pair again. Nothing is uploaded until every step has checked.
    /// The new recovery key goes to <paramref name="keepRecovery"/> before the rotation is sent, because a removed device may hold the
    /// old one. After the rotation the one that matches the server stays kept and the others are dropped by <paramref name="discardRecovery"/>.
    /// An account without recovery data first gets a first recovery key, which the rotation needs and then replaces.
    /// </summary>
    public async Task<RotationResult> RemoveDeviceAsync(string removedId, byte[]? earlierRecovery, Action<byte[]> keepRecovery, Action discardRecovery, CancellationToken cancellationToken)
    {
        await MaintainAsync(cancellationToken).ConfigureAwait(false);
        var registered = await RegisterWrapKeyAsync(cancellationToken).ConfigureAwait(false);
        var list = registered.List;
        EnsureHoldsNewestKey(list, registered.Pair);
        var candidates = new List<byte[]>();
        if (earlierRecovery is not null)
        {
            candidates.Add(earlierRecovery);
        }

        try
        {
            if (list.RecoveryData is null)
            {
                var first = SyncCrypto.Random(SyncCrypto.SeedSize);
                candidates.Add(first);
                keepRecovery(first);
                try
                {
                    await _client.PutRecovery(MakeRecoveryUpload(first, Keys), cancellationToken).ConfigureAwait(false);
                }
                catch (SyncException ex) when (ex.Status == ExistsStatus && ex.Code == ExistsCode)
                {
                    // Another device stored recovery data first: the removal goes on with what the server holds.
                }

                list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
                if (list.RecoveryData is null)
                {
                    throw new KeyChainException(KeyChainFailure.RecoveryUnavailable, "The server did not keep the new recovery key.");
                }
            }

            var own = list.Devices.FirstOrDefault(static device => device.Current) ?? throw new KeyChainException(KeyChainFailure.DeviceMissing, "This device is not in the account's device list.");
            if (own.Id == removedId)
            {
                throw new KeyChainException(KeyChainFailure.CurrentDevice, "A device cannot remove itself.");
            }

            if (!list.Devices.Any(device => device.Id == removedId))
            {
                throw new KeyChainException(KeyChainFailure.DeviceMissing, "That device is no longer in the account's device list.");
            }

            var recovery = SyncCrypto.Random(SyncCrypto.SeedSize);
            candidates.Add(recovery);
            return await SendRotationAsync(removedId, registered.Pair, list, own, list.RecoveryData, recovery, keepRecovery, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            await SettleRecoveryKeyAsync(candidates, keepRecovery, discardRecovery, cancellationToken).ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>
    /// Makes a new recovery key and puts its data on the server without changing the account key. The key goes to
    /// <paramref name="keep"/> before anything is sent, so a crash cannot lose a key the server already trusts. The upload names
    /// the epoch of the chain it seals; when another device moved the account on meanwhile, the new key is collected and the upload is tried once more.
    /// </summary>
    public async Task NewRecoveryKeyAsync(byte[]? earlierRecovery, Action<byte[]> keep, Action discard, CancellationToken cancellationToken)
    {
        var candidates = new List<byte[]>();
        if (earlierRecovery is not null)
        {
            candidates.Add(earlierRecovery);
        }

        try
        {
            for (var attempt = 0; attempt < NewRecoveryAttempts; attempt++)
            {
                await MaintainAsync(cancellationToken).ConfigureAwait(false);
                var registered = await RegisterWrapKeyAsync(cancellationToken).ConfigureAwait(false);
                EnsureHoldsNewestKey(registered.List, registered.Pair);
                var recovery = SyncCrypto.Random(SyncCrypto.SeedSize);
                candidates.Add(recovery);
                keep(recovery);
                try
                {
                    var upload = MakeRecoveryUpload(recovery, Keys);
                    if (registered.List.Recovery)
                    {
                        await _client.ReplaceRecovery(upload, registered.List.Epoch, cancellationToken).ConfigureAwait(false);
                    }
                    else
                    {
                        await _client.PutRecovery(upload, cancellationToken).ConfigureAwait(false);
                    }

                    return;
                }
                catch (SyncException ex) when (ex.Status == EpochMismatchStatus && ex.Code == EpochMismatchCode && attempt + 1 < NewRecoveryAttempts)
                {
                    _onError?.Invoke("Recovery", ex);
                }
            }
        }
        catch
        {
            await SettleRecoveryKeyAsync(candidates, keep, discard, cancellationToken).ConfigureAwait(false);
            throw;
        }
    }

    /// <summary>
    /// After a rotation or a replacement that failed or whose result is not known: keeps the unconfirmed recovery key whose handle is the
    /// server's current one, and deletes the others. Does nothing when the server cannot be asked; the next sync settles it the same way.
    /// </summary>
    private async Task SettleRecoveryKeyAsync(IReadOnlyList<byte[]> candidates, Action<byte[]> keep, Action discard, CancellationToken cancellationToken)
    {
        try
        {
            var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
            var match = candidates.LastOrDefault(candidate => list.RecoveryData is { } data && data.Handle == SyncCrypto.Base64Url(KeyChain.RecoveryOf(candidate).Handle));
            if (match is null)
            {
                discard();
            }
            else
            {
                keep(match);
            }
        }
        catch (Exception ex) when (ex is SyncException or HttpRequestException)
        {
            _onError?.Invoke("Recovery", ex);
        }
    }

    /// <summary>
    /// Gives an account its first recovery data. Safe to repeat: an account that has some already is left as it is.
    /// When the server holds the recovery data of another key, <paramref name="recovery"/> is useless and
    /// <paramref name="discardRecovery"/> drops it.
    /// </summary>
    public async Task EnsureRecoveryAsync(byte[] recovery, Action discardRecovery, CancellationToken cancellationToken)
    {
        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        if (list.Recovery)
        {
            if (HoldsOtherRecovery(list, recovery))
            {
                discardRecovery();
            }

            return;
        }

        try
        {
            await _client.PutRecovery(MakeRecoveryUpload(recovery, Keys), cancellationToken).ConfigureAwait(false);
        }
        catch (SyncException ex) when (ex.Status == ExistsStatus && ex.Code == ExistsCode)
        {
            // Another attempt stored the first recovery data between the list and the upload. It is the goal only if it was this key.
            if (HoldsOtherRecovery(await _client.ListDevices(cancellationToken).ConfigureAwait(false), recovery))
            {
                discardRecovery();
            }
        }
    }

    /// <summary>True when the server's recovery data belongs to another recovery key than this one.</summary>
    private static bool HoldsOtherRecovery(ServerDeviceList list, byte[] recovery) =>
        list.RecoveryData is { } data && data.Handle != SyncCrypto.Base64Url(KeyChain.RecoveryOf(recovery).Handle);

    /// <summary>The recovery data of a recovery key: its seal public key holds the whole chain of <paramref name="keys"/>, and the mac is made under their newest data key.</summary>
    private static RecoveryUpload MakeRecoveryUpload(byte[] recovery, AccountKeys keys)
    {
        var recoveryKeys = KeyChain.RecoveryOf(recovery);
        var mac = KeyChain.RecoveryMac(keys.DataKey, keys.AccountId, recoveryKeys.Handle, recoveryKeys.AuthorityPublic, recoveryKeys.SealPublic);
        var blob = KeyChain.SealRecoveryBlob(keys.Chain, recoveryKeys.Handle, recoveryKeys.SealPublic);
        return new RecoveryUpload(
            SyncCrypto.Base64Url(recoveryKeys.Handle),
            SyncCrypto.Base64Url(recoveryKeys.AuthorityPublic),
            SyncCrypto.Base64Url(recoveryKeys.SealPublic),
            SyncCrypto.Base64Url(mac),
            SyncCrypto.Base64Url(blob));
    }

    /// <summary>The key chain that a recovery key opens on the server, with the key that signs a device in with it. Null when no account has this recovery key.</summary>
    public static async Task<(AccountKeys Keys, byte[] AuthorityKey)?> RecoverAsync(SyncClient client, byte[] recovery, CancellationToken cancellationToken)
    {
        var keys = KeyChain.RecoveryOf(recovery);
        var stored = await client.FetchRecoveryBlob(keys.Handle, cancellationToken).ConfigureAwait(false);
        if (stored is null)
        {
            return null;
        }

        var chain = KeyChain.OpenRecoveryBlob(SyncCrypto.FromBase64Url(stored.Blob), keys);
        var account = AccountKeys.FromChain(chain);
        if (!SyncCrypto.FixedTimeEquals(SyncCrypto.FromHex(stored.Account), account.AccountId))
        {
            throw new KeyChainException(KeyChainFailure.NoAccountForRecoveryKey, "That recovery key opens another account.");
        }

        return (account, keys.AuthorityKey);
    }

    private DeviceWrapKeys WrapPair()
    {
        var secret = _store.LoadWrapSecret();
        if (secret is null)
        {
            secret = SyncCrypto.Random(SyncCrypto.SeedSize);
            _store.SaveWrapSecret(secret);
        }

        return KeyChain.WrapKeysOf(secret);
    }

    private async Task<(DeviceWrapKeys Pair, ServerDeviceList List)> RegisterWrapKeyAsync(CancellationToken cancellationToken)
    {
        var pair = WrapPair();
        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        var own = list.Devices.FirstOrDefault(static device => device.Current) ?? throw new KeyChainException(KeyChainFailure.DeviceMissing, "This device is not in the account's device list.");
        if (own.WrapKey == SyncCrypto.Base64Url(pair.PublicKey) && own.Mac is not null)
        {
            return (pair, list);
        }

        var mac = KeyChain.DeviceMac(Keys.DataKey, Keys.AccountId, _client.DeviceThumbprint(), pair.PublicKey, own.Name, own.Kind);
        await _client.SetWrapKey(pair.PublicKey, mac, KeyChain.DeviceRef(_deviceId), cancellationToken).ConfigureAwait(false);
        return (pair, await _client.ListDevices(cancellationToken).ConfigureAwait(false));
    }

    private async Task CollectWrapAsync(CancellationToken cancellationToken)
    {
        var wrap = await _client.FetchWrap(cancellationToken).ConfigureAwait(false);
        if (wrap is null)
        {
            return;
        }

        var pair = WrapPair();
        AccountKeys? adopted = null;
        try
        {
            var chain = OpenSentWrap(wrap, pair);
            if (chain is not null)
            {
                adopted = AccountKeys.FromChain(chain);
                await CheckOwnMacAsync(adopted, pair, cancellationToken).ConfigureAwait(false);
            }
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException or ArgumentException or KeyChainException)
        {
            await _client.AcknowledgeWrap(cancellationToken).ConfigureAwait(false);
            throw;
        }

        if (adopted is not null)
        {
            _store.SaveChain(adopted.Chain);
            Keys = adopted;
        }

        await _client.AcknowledgeWrap(cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Opens a wrap and returns its chain, or null when the wrap is to be ignored. A wrap is ignored, in this order,
    /// when its first key is not this account's first key, when this device already holds every key in it (an old
    /// wrap) and when it holds nothing newer than this device's newest key. Only after those, a chain without this
    /// device's newest key means the device was away for more than 14 rotations, so it pairs again. Then the sender
    /// is checked by position: its mac under the data key of the key where this device's newest key sits in the new
    /// chain must match what that key makes over the sender's entry.
    /// </summary>
    private byte[]? OpenSentWrap(SelfWrap wrap, DeviceWrapKeys pair)
    {
        var thumbprint = DecodeFixed(wrap.Sender.Thumbprint, SyncCrypto.KeySize);
        var senderKey = DecodeFixed(wrap.Sender.WrapKey, SyncCrypto.KeySize);
        var chain = KeyChain.OpenWrap(SyncCrypto.FromBase64Url(wrap.Wrapped), wrap.Epoch, Keys.AccountId, pair, senderKey);
        var received = KeysOf(chain);
        var held = KeysOf(Keys.Chain);
        if (!received[0].AsSpan().SequenceEqual(held[0]) || received.All(key => held.Any(own => own.AsSpan().SequenceEqual(key))))
        {
            return null;
        }

        var position = received.FindIndex(key => key.AsSpan().SequenceEqual(held[^1]));
        if (position < 0)
        {
            throw new KeyChainException(KeyChainFailure.PairAgain, "This device missed too many changes of the account key.");
        }

        if (position == received.Count - 1)
        {
            return null;
        }

        if (wrap.Sender.Macs.Count != received.Count - 1)
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap names the wrong number of sender macs.");
        }

        var senderMac = DecodeFixed(wrap.Sender.Macs[position], SyncCrypto.KeySize);
        var expected = KeyChain.DeviceMac(Keys.DataKey, Keys.AccountId, thumbprint, senderKey, wrap.Sender.Name, wrap.Sender.Kind);
        if (!SyncCrypto.FixedTimeEquals(expected, senderMac))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap was not sent by a device of this account.");
        }

        if (!ContinuesHeldChain(received.GetRange(0, position + 1), held))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap does not continue this device's key chain.");
        }

        return chain;
    }

    /// <summary>True when the keys start with the first held key and each of them is a held key, in the order held.</summary>
    private static bool ContinuesHeldChain(IReadOnlyList<byte[]> keys, IReadOnlyList<byte[]> held)
    {
        if (keys.Count == 0 || !keys[0].AsSpan().SequenceEqual(held[0]))
        {
            return false;
        }

        var next = 0;
        foreach (var key in keys)
        {
            var index = -1;
            for (var candidate = next; candidate < held.Count && index < 0; candidate++)
            {
                if (key.AsSpan().SequenceEqual(held[candidate]))
                {
                    index = candidate;
                }
            }

            if (index < 0)
            {
                return false;
            }

            next = index + 1;
        }

        return true;
    }

    private static List<byte[]> KeysOf(byte[] chain)
    {
        var keys = new List<byte[]>(chain.Length / SyncCrypto.SeedSize);
        for (var position = 0; position < chain.Length / SyncCrypto.SeedSize; position++)
        {
            keys.Add(AccountKeys.KeyOf(chain, position));
        }

        return keys;
    }

    /// <summary>The own entry of this device carries a mac under the newest data key only if the chain held here is the newest one.</summary>
    private void EnsureHoldsNewestKey(ServerDeviceList list, DeviceWrapKeys pair)
    {
        var own = list.Devices.FirstOrDefault(static device => device.Current) ?? throw new KeyChainException(KeyChainFailure.DeviceMissing, "This device is not in the account's device list.");
        var stored = own.Mac is null ? null : TryDecodeFixed(own.Mac, SyncCrypto.KeySize);
        var expected = KeyChain.DeviceMac(Keys.DataKey, Keys.AccountId, _client.DeviceThumbprint(), pair.PublicKey, own.Name, own.Kind);
        if (stored is null || !SyncCrypto.FixedTimeEquals(expected, stored))
        {
            throw new KeyChainException(KeyChainFailure.EpochMismatch, "Another device changed the account key.");
        }
    }

    /// <summary>The rotating device made this device's entry with the new data key. Seeing that mac proves the key just opened is the one the account now uses.</summary>
    private async Task CheckOwnMacAsync(AccountKeys candidate, DeviceWrapKeys pair, CancellationToken cancellationToken)
    {
        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        var own = list.Devices.FirstOrDefault(static device => device.Current);
        if (own?.Mac is null)
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The server holds no mac for this device.");
        }

        var expected = KeyChain.DeviceMac(candidate.DataKey, candidate.AccountId, _client.DeviceThumbprint(), pair.PublicKey, own.Name, own.Kind);
        if (!SyncCrypto.FixedTimeEquals(expected, DecodeFixed(own.Mac, SyncCrypto.KeySize)))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The new key does not match this device's entry on the server.");
        }
    }

    /// <summary>After a rotation this device sent but did not see finish: adopts the new chain if the server holds this device's entry made with the new key, and drops it otherwise.</summary>
    private async Task SettleRotationAsync(CancellationToken cancellationToken)
    {
        var next = _store.LoadPendingChain();
        if (next is null)
        {
            return;
        }

        if (AccountKeys.IsChainSize(next.Length) && next.AsSpan().SequenceEqual(AccountKeys.ChainAfter(Keys.Chain, AccountKeys.KeyOf(next, next.Length / SyncCrypto.SeedSize - 1))))
        {
            var candidate = AccountKeys.FromChain(next);
            try
            {
                await CheckOwnMacAsync(candidate, WrapPair(), cancellationToken).ConfigureAwait(false);
                _store.SaveChain(candidate.Chain);
                Keys = candidate;
            }
            catch (KeyChainException ex) when (ex.Failure == KeyChainFailure.Unverified)
            {
                _onError?.Invoke("Key chain", ex);
            }
        }

        _store.ClearPendingChain();
    }

    private async Task<RotationResult> SendRotationAsync(string removedId, DeviceWrapKeys pair, ServerDeviceList list, ServerDevice own, ServerRecoveryData recoveryData, byte[] newRecovery, Action<byte[]> keepRecovery, CancellationToken cancellationToken)
    {
        var epoch = list.Epoch + 1;
        var chain = AccountKeys.ChainAfter(Keys.Chain, SyncCrypto.Random(SyncCrypto.SeedSize));
        if (Keys.KeyCount != AccountKeys.KeysInChain(list.Epoch) || chain.Length != SyncCrypto.SeedSize * AccountKeys.KeysInChain(epoch))
        {
            throw new KeyChainException(KeyChainFailure.EpochMismatch, "The key chain held here does not match the server's key epoch.");
        }

        var slides = Keys.KeyCount == AccountKeys.MaxChainKeys;
        if (slides)
        {
            await RecordReseal.RunAsync(_client, Keys, cancellationToken).ConfigureAwait(false);
        }

        var newKeys = AccountKeys.FromChain(chain);
        VerifyStoredRecovery(recoveryData);
        var recoveryUpload = MakeRecoveryUpload(newRecovery, newKeys);
        var thumbprint = _client.DeviceThumbprint();
        var senderMacs = new List<string>(newKeys.KeyCount - 1);
        for (var position = 0; position < newKeys.KeyCount - 1; position++)
        {
            senderMacs.Add(SyncCrypto.Base64Url(KeyChain.DeviceMac(newKeys.DataKeys[position], newKeys.AccountId, thumbprint, pair.PublicKey, own.Name, own.Kind)));
        }

        var sender = new WrapSender(SyncCrypto.Base64Url(thumbprint), SyncCrypto.Base64Url(pair.PublicKey), senderMacs, own.Name, own.Kind);
        var wraps = new List<RotationWrap>();
        var dropped = new List<ServerDevice>();
        foreach (var device in list.Devices)
        {
            if (device.Id == removedId)
            {
                continue;
            }

            var entry = device.Current ? (Thumbprint: thumbprint, WrapKey: pair.PublicKey) : VerifiedEntry(device);
            if (entry is null)
            {
                dropped.Add(device);
                continue;
            }

            var mac = KeyChain.DeviceMac(newKeys.DataKey, newKeys.AccountId, entry.Value.Thumbprint, entry.Value.WrapKey, device.Name, device.Kind);
            var wrapped = device.Current
                ? Array.Empty<byte>()
                : KeyChain.SealWrap(chain, epoch, newKeys.AccountId, entry.Value.WrapKey, pair);
            wraps.Add(new RotationWrap(device.Id, SyncCrypto.Base64Url(entry.Value.WrapKey), SyncCrypto.Base64Url(mac), SyncCrypto.Base64Url(wrapped)));
        }

        var request = new RotationRequest(
            list.Epoch,
            epoch,
            removedId,
            SyncCrypto.Base64Url(newKeys.AuthorityPublic),
            recoveryUpload,
            sender,
            wraps,
            dropped.Select(static device => device.Id).ToList());
        if (slides)
        {
            // The list is read once more just before sending, to catch what another device wrote under the key that goes.
            await RecordReseal.RunAsync(_client, Keys, cancellationToken).ConfigureAwait(false);
        }

        keepRecovery(newRecovery);
        _store.SavePendingChain(chain);
        await _client.Rotate(request, cancellationToken).ConfigureAwait(false);
        _store.SaveChain(chain);
        _store.ClearPendingChain();
        Keys = newKeys;
        return new RotationResult(newKeys, dropped.Select(static device => device.Name).ToList());
    }

    /// <summary>
    /// The recovery data on the server must carry this account's mac under the data key held here: another device that holds an older
    /// chain may have replaced it, and a rotation made on top of that would leave the recovery data unreadable to every later rotation.
    /// </summary>
    private void VerifyStoredRecovery(ServerRecoveryData data)
    {
        var handle = DecodeFixed(data.Handle, KeyChain.RecoveryHandleSize);
        var authorityPublic = DecodeFixed(data.Key, SyncCrypto.KeySize);
        var sealPublic = DecodeFixed(data.SealKey, SyncCrypto.KeySize);
        var stored = DecodeFixed(data.Mac, SyncCrypto.KeySize);
        var current = KeyChain.RecoveryMac(Keys.DataKey, Keys.AccountId, handle, authorityPublic, sealPublic);
        if (!SyncCrypto.FixedTimeEquals(current, stored))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The recovery data on the server does not carry this account's mac.");
        }
    }

    /// <summary>The device's thumbprint and wrap key, when its mac is valid under the account's current data key. Null for a device that cannot be trusted to receive a new key.</summary>
    private (byte[] Thumbprint, byte[] WrapKey)? VerifiedEntry(ServerDevice device)
    {
        if (device.Thumbprint is null || device.WrapKey is null || device.Mac is null)
        {
            return null;
        }

        var thumbprint = TryDecodeFixed(device.Thumbprint, SyncCrypto.KeySize);
        var wrapKey = TryDecodeFixed(device.WrapKey, SyncCrypto.KeySize);
        var mac = TryDecodeFixed(device.Mac, SyncCrypto.KeySize);
        if (thumbprint is null || wrapKey is null || mac is null)
        {
            return null;
        }

        var expected = KeyChain.DeviceMac(Keys.DataKey, Keys.AccountId, thumbprint, wrapKey, device.Name, device.Kind);
        return SyncCrypto.FixedTimeEquals(expected, mac) ? (thumbprint, wrapKey) : null;
    }

    private static byte[] DecodeFixed(string text, int length)
    {
        var bytes = SyncCrypto.FromBase64Url(text);
        if (bytes.Length != length)
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "A value from the server has the wrong length.");
        }

        return bytes;
    }

    private static byte[]? TryDecodeFixed(string text, int length)
    {
        try
        {
            return DecodeFixed(text, length);
        }
        catch (Exception ex) when (ex is FormatException or KeyChainException)
        {
            return null;
        }
    }
}
