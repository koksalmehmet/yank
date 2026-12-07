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
    /// <summary>16 keys is the most a chain holds, so no further rotation is possible.</summary>
    KeyChainFull,

    /// <summary>The account has no recovery key of its own, and a rotation seals the new chain to one.</summary>
    RecoveryUnavailable,

    /// <summary>The device to remove is not in the list the server returned.</summary>
    DeviceMissing,

    /// <summary>A device cannot remove itself.</summary>
    CurrentDevice,

    /// <summary>The server is at another key epoch than this device.</summary>
    EpochMismatch,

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
    /// Removes one device by moving the account to a new key. Every remaining device with a verified wrap key gets
    /// the new chain; the others are dropped and must pair again. Nothing is uploaded until every step has checked.
    /// An account without recovery data first gets a recovery key, which goes to <paramref name="keepRecovery"/> before it is sent.
    /// </summary>
    public async Task<RotationResult> RemoveDeviceAsync(string removedId, Action<byte[]> keepRecovery, CancellationToken cancellationToken)
    {
        await MaintainAsync(cancellationToken).ConfigureAwait(false);
        var registered = await RegisterWrapKeyAsync(cancellationToken).ConfigureAwait(false);
        var list = registered.List;
        if (list.Epoch != Keys.Epoch)
        {
            throw new KeyChainException(KeyChainFailure.EpochMismatch, "The server is at another key epoch than this device.");
        }

        if (Keys.Chain.Length >= SyncCrypto.SeedSize * AccountKeys.MaxChainKeys)
        {
            throw new KeyChainException(KeyChainFailure.KeyChainFull, "The key chain is full.");
        }

        if (list.RecoveryData is null)
        {
            var recovery = SyncCrypto.Random(SyncCrypto.SeedSize);
            keepRecovery(recovery);
            await UploadRecoveryAsync(recovery, false, cancellationToken).ConfigureAwait(false);
            list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
            if (list.RecoveryData is null || list.Epoch != Keys.Epoch)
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

        return await SendRotationAsync(removedId, registered.Pair, list, own, list.RecoveryData, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Makes a new recovery key and puts its data on the server without changing the account key. The key goes to
    /// <paramref name="keep"/> before anything is sent, so a crash cannot lose a key the server already trusts.
    /// </summary>
    public async Task NewRecoveryKeyAsync(Action<byte[]> keep, CancellationToken cancellationToken)
    {
        await MaintainAsync(cancellationToken).ConfigureAwait(false);
        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        if (list.Epoch != Keys.Epoch)
        {
            throw new KeyChainException(KeyChainFailure.EpochMismatch, "The server is at another key epoch than this device.");
        }

        var recovery = SyncCrypto.Random(SyncCrypto.SeedSize);
        keep(recovery);
        await UploadRecoveryAsync(recovery, list.Recovery, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Gives an account its first recovery data. Safe to repeat: an account that has some already is left as it is.</summary>
    public async Task EnsureRecoveryAsync(byte[] recovery, CancellationToken cancellationToken)
    {
        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        if (list.Recovery)
        {
            return;
        }

        try
        {
            await UploadRecoveryAsync(recovery, false, cancellationToken).ConfigureAwait(false);
        }
        catch (SyncException ex) when (ex.Status == ExistsStatus && ex.Code == ExistsCode)
        {
            // Another attempt stored the first recovery data between the list and the upload, which is the goal.
            return;
        }
    }

    /// <summary>Puts the recovery data of a recovery key on the server: the first data of an account, or a replacement.</summary>
    public async Task UploadRecoveryAsync(byte[] recovery, bool replace, CancellationToken cancellationToken)
    {
        var keys = KeyChain.RecoveryOf(recovery);
        var mac = KeyChain.RecoveryMac(Keys.DataKey, Keys.AccountId, keys.Handle, keys.AuthorityPublic, keys.SealPublic);
        var blob = KeyChain.SealRecoveryBlob(Keys.Chain, keys.Handle, keys.SealPublic);
        var upload = new RecoveryUpload(
            SyncCrypto.Base64Url(keys.Handle),
            SyncCrypto.Base64Url(keys.AuthorityPublic),
            SyncCrypto.Base64Url(keys.SealPublic),
            SyncCrypto.Base64Url(mac),
            SyncCrypto.Base64Url(blob));
        await _client.PutRecovery(upload, replace, cancellationToken).ConfigureAwait(false);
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

        if (wrap.Epoch <= Keys.Epoch)
        {
            await _client.AcknowledgeWrap(cancellationToken).ConfigureAwait(false);
            return;
        }

        var pair = WrapPair();
        AccountKeys adopted;
        try
        {
            var chain = OpenSentWrap(wrap, pair);
            adopted = AccountKeys.FromChain(chain);
            await CheckOwnMacAsync(adopted, pair, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException or ArgumentException or KeyChainException)
        {
            await _client.AcknowledgeWrap(cancellationToken).ConfigureAwait(false);
            throw;
        }

        _store.SaveChain(adopted.Chain);
        Keys = adopted;
        await _client.AcknowledgeWrap(cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Opens a wrap after checking that its sender is a device of this account, by the mac this device's newest data
    /// key makes over the sender's entry, and that the chain this device holds is the start of the one received.
    /// </summary>
    private byte[] OpenSentWrap(SelfWrap wrap, DeviceWrapKeys pair)
    {
        if (wrap.Sender.Macs.Count != wrap.Epoch || Keys.Epoch >= wrap.Epoch)
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap does not follow this device's key.");
        }

        var thumbprint = DecodeFixed(wrap.Sender.Thumbprint, SyncCrypto.KeySize);
        var senderKey = DecodeFixed(wrap.Sender.WrapKey, SyncCrypto.KeySize);
        var senderMac = DecodeFixed(wrap.Sender.Macs[Keys.Epoch], SyncCrypto.KeySize);
        var expected = KeyChain.DeviceMac(Keys.DataKey, Keys.AccountId, thumbprint, senderKey, wrap.Sender.Name, wrap.Sender.Kind);
        if (!SyncCrypto.FixedTimeEquals(expected, senderMac))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap was not sent by a device of this account.");
        }

        var chain = KeyChain.OpenWrap(SyncCrypto.FromBase64Url(wrap.Wrapped), wrap.Epoch, Keys.AccountId, pair, senderKey);
        if (!chain.AsSpan().StartsWith(Keys.Chain))
        {
            throw new KeyChainException(KeyChainFailure.Unverified, "The key wrap does not continue this device's key chain.");
        }

        return chain;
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

    /// <summary>After a rotation this device sent but did not see finish: adopts the new chain if the server is at the next epoch and holds this device's entry made with the new key, and drops it otherwise.</summary>
    private async Task SettleRotationAsync(CancellationToken cancellationToken)
    {
        var next = _store.LoadPendingChain();
        if (next is null)
        {
            return;
        }

        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        if (next.Length == Keys.Chain.Length + SyncCrypto.SeedSize && next.AsSpan().StartsWith(Keys.Chain) && list.Epoch == Keys.Epoch + 1)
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

    private async Task<RotationResult> SendRotationAsync(string removedId, DeviceWrapKeys pair, ServerDeviceList list, ServerDevice own, ServerRecoveryData recoveryData, CancellationToken cancellationToken)
    {
        var epoch = Keys.Epoch + 1;
        var chain = SyncCrypto.Concat(Keys.Chain, SyncCrypto.Random(SyncCrypto.SeedSize));
        var newKeys = AccountKeys.FromChain(chain);
        var (recoveryMac, recoveryBlob) = RotatedRecovery(recoveryData, chain, newKeys);
        var thumbprint = _client.DeviceThumbprint();
        var senderMacs = new List<string>(epoch);
        for (var index = 0; index < epoch; index++)
        {
            senderMacs.Add(SyncCrypto.Base64Url(KeyChain.DeviceMac(Keys.DataKeysByEpoch[index], Keys.AccountId, thumbprint, pair.PublicKey, own.Name, own.Kind)));
        }

        var sender = new WrapSender(SyncCrypto.Base64Url(thumbprint), SyncCrypto.Base64Url(pair.PublicKey), senderMacs, own.Name, own.Kind);
        var wraps = new List<RotationWrap>();
        var dropped = new List<ServerDevice>();
        foreach (var device in list.Devices.Where(listed => listed.Id != removedId))
        {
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
            Keys.Epoch,
            epoch,
            removedId,
            SyncCrypto.Base64Url(newKeys.AuthorityPublic),
            recoveryMac,
            recoveryBlob,
            sender,
            wraps,
            dropped.Select(static device => device.Id).ToList());
        _store.SavePendingChain(chain);
        await _client.Rotate(request, cancellationToken).ConfigureAwait(false);
        _store.SaveChain(chain);
        _store.ClearPendingChain();
        Keys = newKeys;
        return new RotationResult(newKeys, dropped.Select(static device => device.Name).ToList());
    }

    /// <summary>
    /// The recovery data after a rotation: the new chain sealed to the same recovery seal key and the mac under the
    /// new data key. The seal key is checked against its mac first, because the server could otherwise swap in a key of its own.
    /// </summary>
    private (string Mac, string Blob) RotatedRecovery(ServerRecoveryData data, byte[] chain, AccountKeys newKeys)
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

        var next = KeyChain.RecoveryMac(newKeys.DataKey, newKeys.AccountId, handle, authorityPublic, sealPublic);
        return (SyncCrypto.Base64Url(next), SyncCrypto.Base64Url(KeyChain.SealRecoveryBlob(chain, handle, sealPublic)));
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
