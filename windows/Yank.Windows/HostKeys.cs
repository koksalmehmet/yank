// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Security.Cryptography;

namespace Yank.Windows;

/// <summary>The account key chain, recovery, device removal and pairing without typing.</summary>
internal sealed partial class Host
{
    private const string KeyWrapSecret = "sync.wrapSecret";
    private const string KeyPendingChain = "sync.pendingChain";
    private const string KeyPendingRecoveryPrefix = "sync.pendingRecovery.";
    private const string WindowsPlatform = "windows";
    private const string SyncCatchingUp = "Sync is catching up. Try again in a moment.";
    private const int DigitGroupSize = 3;

    /// <summary>
    /// Only one pass at a time changes the account key or the recovery key on the server: a device removal, a new
    /// recovery key, or the background pass of the sync. Without it a pass could read a recovery key that another one
    /// is replacing and drop the new one as "the server holds another".
    /// </summary>
    private readonly SemaphoreSlim _keyChainGate = new(1, 1);

    private readonly List<PairingHello> _hellos = [];
    private PairingHello? _pickedHello;

    public bool OfferPairingTwo { get; private set; }

    /// <summary>True when this PC answers a code that the new device shows, so there is nothing to scan here.</summary>
    public bool OfferScanned { get; private set; }
    public string OfferDigits { get; private set; } = "";
    public string JoinDigits { get; private set; } = "";
    public bool JoinPairingTwo { get; private set; }

    /// <summary>The names of the devices that answered this PC's pairing code and wait to be picked.</summary>
    public IReadOnlyList<string> OfferGuests => _hellos.Select(static hello => hello.Name).ToList();

    /// <summary>True when the account has a recovery key of its own, so a new one ends the old one.</summary>
    public bool HasOwnRecoveryKey => _serverDevices is { RecoveryData: not null };

    /// <summary>What the recovery row says: not saved while the key shown is unconfirmed or the account has none of its own, else the day it was set.</summary>
    public string RecoveryStatus =>
        RecoveryKey is not null || _serverDevices is not { RecoveryData: not null }
            ? "Not saved yet"
            : _serverDevices.RecoverySetAt > 0
                ? "Saved " + DateTimeOffset.FromUnixTimeSeconds(_serverDevices.RecoverySetAt).LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture)
                : "Saved";

    /// <summary>The devices that cannot take the new account key when this one is removed, so they pair again.</summary>
    public IReadOnlyList<string> DevicesToPairAgain(string removedId) =>
        !_serverRotatesKeys || _serverDevices is null
            ? []
            : _serverDevices.Devices.Where(device => !device.Current && device.Id != removedId && device.WrapKey is null).Select(static device => device.Name).ToList();

    /// <summary>Names as a sentence part in the person's language: "A", "A and B", "A, B and C".</summary>
    public static string JoinNames(IReadOnlyList<string> names) => ListFormat.Join(names);

    public string OfferGuestName => _pickedHello?.Name ?? "";

    private sealed class HostKeyChainStore(YankDatabase database) : IKeyChainStore
    {
        public byte[]? LoadWrapSecret() => Load(KeyWrapSecret);

        public void SaveWrapSecret(byte[] secret) => database.SetSetting(KeyWrapSecret, Secrets.Protect(secret));

        public byte[]? LoadPendingChain() => Load(KeyPendingChain);

        public void SavePendingChain(byte[] chain) => database.SetSetting(KeyPendingChain, Secrets.Protect(chain));

        public void ClearPendingChain() => database.DeleteSetting(KeyPendingChain);

        public void SaveChain(byte[] chain) => database.SetSetting(KeyProtected, Secrets.Protect(chain));

        private byte[]? Load(string key)
        {
            var stored = database.GetSetting(key);
            return string.IsNullOrEmpty(stored) ? null : Secrets.Unprotect(stored);
        }
    }

    private string? RecoveryKeyText()
    {
        if (_keys is null)
        {
            return null;
        }

        if (PendingRecovery(_keys.AccountId) is { } pending)
        {
            // While a removal or an upload is running, the key is kept but not shown: the server may still refuse it.
            return SyncBusy ? null : KeyChain.FormatRecovery(pending);
        }

        return Database.GetSetting(KeyRecoverySeen) == "1" ? null : KeyChain.FormatRecovery(_keys.Chain.AsSpan(0, SyncCrypto.SeedSize));
    }

    private static string PendingRecoveryKey(byte[] accountId) => KeyPendingRecoveryPrefix + SyncCrypto.Hex(accountId);

    /// <summary>The recovery key the person has not yet confirmed saving. It is the one place a device holds the recovery key.</summary>
    private byte[]? PendingRecovery(byte[] accountId)
    {
        var stored = Database.GetSetting(PendingRecoveryKey(accountId));
        return string.IsNullOrEmpty(stored) ? null : Secrets.Unprotect(stored);
    }

    private void KeepPendingRecovery(byte[] accountId, byte[] recovery)
    {
        Database.SetSetting(PendingRecoveryKey(accountId), Secrets.Protect(recovery));
        Database.SetSetting(KeyRecoverySeen, "0");
    }

    /// <summary>The server holds the recovery key of another device, so the one made here is useless and is never shown for saving.</summary>
    private void DiscardPendingRecovery(byte[] accountId)
    {
        Database.DeleteSetting(PendingRecoveryKey(accountId));
        Database.SetSetting(KeyRecoverySeen, "1");
    }

    /// <summary>A change of recovery key failed and the server holds none of the keys made for it: they are dropped, and whether the person has saved the earlier one is as it was.</summary>
    private void RestorePendingRecovery(byte[] accountId, string? seenBefore)
    {
        Database.DeleteSetting(PendingRecoveryKey(accountId));
        if (seenBefore is null)
        {
            Database.DeleteSetting(KeyRecoverySeen);
        }
        else
        {
            Database.SetSetting(KeyRecoverySeen, seenBefore);
        }
    }

    private void ClearPendingRecovery()
    {
        if (_keys is not null)
        {
            Database.DeleteSetting(PendingRecoveryKey(_keys.AccountId));
        }
    }

    private async Task HoldKeyChainGate(Func<Task> work)
    {
        await _keyChainGate.WaitAsync().ConfigureAwait(false);
        try
        {
            await work().ConfigureAwait(false);
        }
        finally
        {
            _keyChainGate.Release();
        }
    }

    /// <summary>Runs the action on the interface thread and finishes once it has run, so the key-chain gate stays held until then.</summary>
    private Task RunOnUiAsync(Action action)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!_queue.TryEnqueue(() =>
        {
            try
            {
                action();
            }
            finally
            {
                done.SetResult();
            }
        }))
        {
            done.SetResult();
        }

        return done.Task;
    }

    private KeyChainSync NewKeyChain(SyncClient client, SyncEngine engine) =>
        new(client, new HostKeyChainStore(Database), engine.DeviceId, Log.Write);

    /// <summary>The account moved to keys that this device now holds: use them from here on.</summary>
    private void AdoptKeys(AccountKeys keys)
    {
        _keys = keys;
        Connect();
        Changed?.Invoke();
    }

    /// <summary>
    /// Publishes this device's wrap key, collects a key chain another device sent and settles a rotation this device
    /// started. Returns the new keys when the chain changed, so the caller reconnects before syncing.
    /// </summary>
    private async Task<AccountKeys?> MaintainKeysAsync(SyncClient client, SyncEngine engine, long generation, CancellationToken token)
    {
        await _keyChainGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            return generation == _accountGeneration ? await MaintainKeysHoldingGateAsync(client, engine, token).ConfigureAwait(false) : null;
        }
        finally
        {
            _keyChainGate.Release();
        }
    }

    private async Task<AccountKeys?> MaintainKeysHoldingGateAsync(SyncClient client, SyncEngine engine, CancellationToken token)
    {
        var chain = NewKeyChain(client, engine);
        try
        {
            var info = await client.Info(token).ConfigureAwait(false);
            if (!info.RotatesKeys)
            {
                return null;
            }

            await chain.MaintainAsync(token).ConfigureAwait(false);
            if (PendingRecovery(client.Keys.AccountId) is { } recovery)
            {
                await chain.EnsureRecoveryAsync(recovery, () => DiscardPendingRecovery(client.Keys.AccountId), token).ConfigureAwait(false);
            }
        }
        catch (Exception ex) when (ex is SyncException or HttpRequestException or KeyChainException or CryptographicException or FormatException)
        {
            Log.Write("Key chain", ex);
            if (ex is KeyChainException { Failure: KeyChainFailure.PairAgain })
            {
                _queue.TryEnqueue(() =>
                {
                    SyncError = KeyErrorText(ex);
                    Changed?.Invoke();
                });
            }
        }

        return ReferenceEquals(chain.Keys, client.Keys) ? null : chain.Keys;
    }

    /// <summary>Removes one device. The account moves to a new key and a new recovery key, so the removed device cannot sign in again, with a key or with the old recovery key. The new recovery key is shown once, as "Make a new one…" shows it.</summary>
    public void RemoveDevice(string id, string name)
    {
        if (_client is not { } client || _engine is not { } engine || _keys is not { } keys || SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        var seenBefore = Database.GetSetting(KeyRecoverySeen);
        _ = Task.Run(() => HoldKeyChainGate(async () =>
        {
            var chain = NewKeyChain(client, engine);
            try
            {
                var result = await chain.RemoveDeviceAsync(id, PendingRecovery(keys.AccountId), recovery => KeepPendingRecovery(keys.AccountId, recovery), () => RestorePendingRecovery(keys.AccountId, seenBefore), CancellationToken.None).ConfigureAwait(false);
                await RunOnUiAsync(() =>
                {
                    SyncBusy = false;
                    SyncError = "";
                    AdoptKeys(result.Keys);
                    ShowHud(RemovedNotice(name, result.DroppedNames), undo: false);
                    SyncNow();
                }).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Log.Write("Devices", ex);
                var changed = !ReferenceEquals(chain.Keys, client.Keys);
                await RunOnUiAsync(() =>
                {
                    if (changed)
                    {
                        AdoptKeys(chain.Keys);
                    }

                    SyncBusy = false;
                    SyncError = KeyErrorText(ex);
                    Changed?.Invoke();
                }).ConfigureAwait(false);
            }
        }));
    }

    private static string RemovedNotice(string name, IReadOnlyList<string> pairAgain) =>
        name + " removed." + (pairAgain.Count == 0 ? "" : " " + JoinNames(pairAgain) + " will need to pair again.");

    /// <summary>Makes a new recovery key and shows it once. The account key stays as it is, and the old recovery key stops working.</summary>
    public void MakeNewRecoveryKey()
    {
        if (_client is not { } client || _engine is not { } engine || _keys is not { } keys || SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        var seenBefore = Database.GetSetting(KeyRecoverySeen);
        _ = Task.Run(() => HoldKeyChainGate(async () =>
        {
            var chain = NewKeyChain(client, engine);
            try
            {
                await chain.NewRecoveryKeyAsync(PendingRecovery(keys.AccountId), recovery => KeepPendingRecovery(keys.AccountId, recovery), () => RestorePendingRecovery(keys.AccountId, seenBefore), CancellationToken.None).ConfigureAwait(false);
                await RunOnUiAsync(() =>
                {
                    if (!ReferenceEquals(chain.Keys, client.Keys))
                    {
                        AdoptKeys(chain.Keys);
                    }

                    SyncBusy = false;
                    Changed?.Invoke();
                }).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Log.Write("Recovery", ex);
                await RunOnUiAsync(() =>
                {
                    SyncBusy = false;
                    SyncError = KeyErrorText(ex);
                    Changed?.Invoke();
                }).ConfigureAwait(false);
            }
        }));
    }

    private static string KeyErrorText(Exception ex) => ex switch
    {
        KeyChainException { Failure: KeyChainFailure.PairAgain } => "This PC missed too many changes of the account key. Pair it again.",
        KeyChainException { Failure: KeyChainFailure.RecoveryUnavailable } => "The server did not keep the new recovery key. Try again.",
        KeyChainException { Failure: KeyChainFailure.DeviceMissing } => "That device is no longer in the list.",
        KeyChainException { Failure: KeyChainFailure.CurrentDevice } => "A device cannot remove itself.",
        KeyChainException { Failure: KeyChainFailure.EpochMismatch } => "Your devices are on different keys. Sync, then try again.",
        KeyChainException { Failure: KeyChainFailure.NoAccountForRecoveryKey } => "No account matches that recovery key.",
        KeyChainException => "A device could not be verified. Sync, then try again.",
        SyncException { Status: 403, Code: "device-not-approved" } => "This PC is not approved for the account. Pair it again.",
        SyncException { Status: 409, Code: "current-device" } => "A device cannot remove itself.",
        SyncException { Status: 409, Code: "epoch-mismatch" } => "Your devices are on different keys. Sync, then try again.",
        SyncException { Status: 409, Code: "devices-mismatch" } => "The device list changed. Try again.",
        SyncException { Status: 409, Code: "recovery-required" } => "The account has no recovery key yet. Try again.",
        SyncException { Status: 409, Code: "exists" } => "This account already has a recovery key.",
        _ => ex.Message,
    };

    private async Task EstablishRecoveryAsync(SyncClient client, SyncEngine engine, AccountKeys keys, CancellationToken token)
    {
        var info = await client.Info(token).ConfigureAwait(false);
        if (!info.RotatesKeys)
        {
            return;
        }

        var recovery = SyncCrypto.Random(SyncCrypto.SeedSize);
        KeepPendingRecovery(keys.AccountId, recovery);
        await NewKeyChain(client, engine).EnsureRecoveryAsync(recovery, () => DiscardPendingRecovery(keys.AccountId), token).ConfigureAwait(false);
    }

    private async Task RecoveryAsync(string server, string recovery, SyncProvider provider)
    {
        if (SyncBusy)
        {
            return;
        }

        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        SyncClient? client = null;
        AccountKeys? keys = null;
        try
        {
            var secret = KeyChain.ParseRecovery(recovery);
            await _privateSync.PrepareAsync(server, provider, CancellationToken.None).ConfigureAwait(false);
            AccountKeys account;
            byte[]? authority = null;
            using (var fetch = OpenAccountClient(server, AccountKeys.CreateNew()))
            {
                await fetch.Info(CancellationToken.None).ConfigureAwait(false);
                var recovered = await KeyChainSync.RecoverAsync(fetch, secret, CancellationToken.None).ConfigureAwait(false);
                if (recovered is { } found)
                {
                    account = found.Keys;
                    authority = found.AuthorityKey;
                }
                else
                {
                    account = AccountKeys.FromChain(secret);
                }
            }

            keys = account;
            client = OpenAccountClient(server, account);
            if (authority is null)
            {
                await client.SignIn(CancellationToken.None).ConfigureAwait(false);
            }
            else
            {
                await client.SignInWithRecovery(authority, CancellationToken.None).ConfigureAwait(false);
            }

            await SyncEngine.VerifyAccountMarkerAsync(client, CancellationToken.None).ConfigureAwait(false);
            var engine = new SyncEngine(Database, client, client.DeviceName, onError: Log.Write);
            await engine.RegisterDeviceAsync(null, CancellationToken.None).ConfigureAwait(false);
            var origin = client.Origin;
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = "";
                SaveAccount(origin, account, seen: true);
                SyncNow();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
            if (client is not null && keys is not null)
            {
                AbandonAttempt(client.Origin, keys);
            }

            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = KeyErrorText(ex);
                Changed?.Invoke();
            });
        }
        finally
        {
            client?.Dispose();
        }
    }

    private void ResetPairingTwo()
    {
        _hellos.Clear();
        _pickedHello = null;
        OfferPairingTwo = false;
        OfferScanned = false;
        OfferDigits = "";
        JoinDigits = "";
        JoinPairingTwo = false;
    }

    private static string GroupDigits(string digits) =>
        string.Join(' ', Enumerable.Range(0, (digits.Length + DigitGroupSize - 1) / DigitGroupSize)
            .Select(group => digits.Substring(group * DigitGroupSize, Math.Min(DigitGroupSize, digits.Length - group * DigitGroupSize))));

    /// <summary>The six digits both devices show, in two groups of three.</summary>
    public string OfferDigitsText => GroupDigits(OfferDigits);

    public string JoinDigitsText => GroupDigits(JoinDigits);

    /// <summary>Waits for devices that answer this PC's pairing code, and keeps the list of them current until the person picks one.</summary>
    private async Task PollOfferTwo(PairingOffer offer, CancellationToken token)
    {
        SyncClient? client = null;
        try
        {
            var keys = Pairing.KeysFor(offer.Commitment);
            client = OpenPairingClient(offer.ServerAddress);
            while (!token.IsCancellationRequested && NowSeconds() < offer.ExpiresAt)
            {
                var messages = await client.FetchPairing(SyncCrypto.Hex(keys.Id), "request", token).ConfigureAwait(false);
                var hellos = new List<PairingHello>();
                foreach (var message in messages)
                {
                    if (Pairing.OpenHello(offer, message) is { } hello && !hellos.Any(known => known.RequestHash.AsSpan().SequenceEqual(hello.RequestHash)))
                    {
                        hellos.Add(hello);
                    }
                }

                _queue.TryEnqueue(() =>
                {
                    if (token.IsCancellationRequested || !ReferenceEquals(_offer, offer) || _pickedHello is not null)
                    {
                        return;
                    }

                    if (hellos.Count != _hellos.Count || hellos.Where((hello, index) => !hello.RequestHash.AsSpan().SequenceEqual(_hellos[index].RequestHash)).Any())
                    {
                        _hellos.Clear();
                        _hellos.AddRange(hellos);
                        OfferStatus = hellos.Count == 0 ? "Waiting for the other device" : "Pick the device you are adding.";
                        Changed?.Invoke();
                    }
                });
                if (_pickedHello is not null)
                {
                    return;
                }

                await Task.Delay(Metrics.PairingPollMilliseconds, token).ConfigureAwait(false);
            }

            if (!token.IsCancellationRequested)
            {
                _queue.TryEnqueue(() =>
                {
                    if (ReferenceEquals(_offer, offer) && !OfferWaitingForDevice)
                    {
                        OfferStatus = "Expired";
                        OfferAwaitingConfirmation = false;
                        Changed?.Invoke();
                    }
                });
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            _queue.TryEnqueue(() =>
            {
                SyncError = ex.Message;
                Changed?.Invoke();
            });
        }
        finally
        {
            client?.Dispose();
        }
    }

    /// <summary>The person picked a device: answer its hello, so both devices show the same six digits.</summary>
    public void PickOfferGuest(int index)
    {
        if (_offer is not { } offer || _keys is not { } activeKeys || index < 0 || index >= _hellos.Count || _pickedHello is not null || SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        var hello = _hellos[index];
        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        var token = _pairing?.Token ?? CancellationToken.None;
        _ = Task.Run(async () =>
        {
            SyncClient? client = null;
            try
            {
                client = OpenAccountClient(offer.ServerAddress, activeKeys);
                var ack = Pairing.SealAck(offer, hello);
                await client.PostPairing("response", SyncCrypto.Hex(Pairing.KeysFor(offer.Commitment).Id), ack.Message, token).ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    if (ReferenceEquals(_offer, offer))
                    {
                        _pickedHello = hello;
                        OfferDigits = ack.Digits;
                        OfferAwaitingConfirmation = true;
                        OfferStatus = "";
                        SyncBusy = false;
                        Changed?.Invoke();
                    }
                });
            }
            catch (OperationCanceledException)
            {
                _queue.TryEnqueue(() =>
                {
                    SyncBusy = false;
                    Changed?.Invoke();
                });
            }
            catch (Exception ex)
            {
                Log.Write("Pairing", ex);
                _queue.TryEnqueue(() =>
                {
                    SyncBusy = false;
                    SyncError = ex.Message;
                    Changed?.Invoke();
                });
            }
            finally
            {
                client?.Dispose();
            }
        });
    }

    /// <summary>The person saw the same digits on both devices: admit the new device's key and send it the account key chain.</summary>
    public void ConfirmOfferGuest()
    {
        if (_offer is not { } offer || _keys is not { } activeKeys || _pickedHello is not { } hello || SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        SyncError = "";
        SyncBusy = true;
        Changed?.Invoke();
        var token = _pairing?.Token ?? CancellationToken.None;
        _ = SendOfferTwoAsync(offer, activeKeys, hello, token);
    }

    /// <summary>
    /// Collects any newer account key and checks that this PC holds the newest one before it approves a device: a stale chain would give
    /// the new device keys the account no longer accepts. Returns the keys to approve with.
    /// </summary>
    private async Task<AccountKeys> CurrentKeysForApprovalAsync(AccountKeys held, CancellationToken token)
    {
        if (_client is not { } client || _engine is not { } engine)
        {
            return held;
        }

        await _keyChainGate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if (!(await client.Info(token).ConfigureAwait(false)).RotatesKeys)
            {
                return held;
            }

            var chain = NewKeyChain(client, engine);
            AccountKeys current;
            try
            {
                current = await chain.EnsureCurrentAsync(token).ConfigureAwait(false);
            }
            catch (KeyChainException ex) when (ex.Failure == KeyChainFailure.EpochMismatch)
            {
                throw new InvalidOperationException(SyncCatchingUp, ex);
            }

            if (!ReferenceEquals(current, client.Keys))
            {
                _queue.TryEnqueue(() => AdoptKeys(current));
            }

            return current;
        }
        finally
        {
            _keyChainGate.Release();
        }
    }

    private async Task SendOfferTwoAsync(PairingOffer offer, AccountKeys heldKeys, PairingHello hello, CancellationToken token)
    {
        SyncClient? client = null;
        try
        {
            var activeKeys = await CurrentKeysForApprovalAsync(heldKeys, token).ConfigureAwait(false);
            client = OpenAccountClient(offer.ServerAddress, activeKeys);
            var keys = Pairing.KeysFor(offer.Commitment);
            var now = NowSeconds();
            if (now >= offer.ExpiresAt)
            {
                throw new InvalidOperationException("That pairing code has expired.");
            }

            if (!Database.TryConsumePairing("offer", SyncCrypto.Hex(keys.Id), offer.ExpiresAt, now))
            {
                throw new InvalidOperationException("That pairing code has already been used.");
            }

            var kind = hello.Platform == "web" ? BrowserKind : KeyChain.AppKind;
            var mac = KeyChain.DeviceMac(activeKeys.DataKey, activeKeys.AccountId, hello.Thumbprint, hello.WrapKey, hello.Name, kind);
            await client.ApproveDevice(hello.Thumbprint, hello.Name, kind, hello.WrapKey, mac, hello.RequestHash, token).ConfigureAwait(false);
            var ephemeral = SyncCrypto.Random(SyncCrypto.X25519Size);
            var sealedChain = Pairing.SealSeed(activeKeys.Chain, offer, keys, hello.PublicKey, hello.MlKemPublicKey, hello.Message, ephemeral);
            var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
            var response = Pairing.SealResponse(offer, keys, hello.PublicKey, hello.Message, sealedChain, nonce);
            if (NowSeconds() >= offer.ExpiresAt)
            {
                throw new InvalidOperationException("That pairing code has expired.");
            }

            await client.PostPairing("response", SyncCrypto.Hex(keys.Id), response, token).ConfigureAwait(false);
            await AwaitPairedDeviceAsync(client, offer, hello.RequestHash, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                Changed?.Invoke();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = KeyErrorText(ex);
                Changed?.Invoke();
            });
        }
        finally
        {
            client?.Dispose();
        }
    }

    /// <summary>The new device's side of pairing 2: sends a hello, shows the six digits the host proves, and accepts the key chain only after that proof checked.</summary>
    private async Task JoinTwoAsync(string server, string code, PairingCode parsed, CancellationToken token)
    {
        var keys = Pairing.KeysFor(parsed.Commitment);
        var now = NowSeconds();
        var expiresAt = now + SyncCrypto.PairingWindowSeconds;
        if (!Database.TryConsumePairing("join", SyncCrypto.Hex(keys.Id), expiresAt, now))
        {
            throw new InvalidOperationException("That pairing code has already been used.");
        }

        SyncClient? relay = null;
        SyncClient? accountClient = null;
        AccountKeys? joinedAccount = null;
        PairingGuest? guest = null;
        var joined = false;
        try
        {
            relay = OpenAccountClient(server, AccountKeys.CreateNew());
            var wrapKeys = KeyChain.WrapKeysOf(WrapSecret());
            guest = Pairing.StartGuest(code, server, relay.DeviceThumbprint(), WindowsPlatform, relay.DeviceName, wrapKeys.PublicKey);
            await relay.PostPairing("request", SyncCrypto.Hex(keys.Id), guest.Hello, token).ConfigureAwait(false);
            _queue.TryEnqueue(() =>
            {
                if (!token.IsCancellationRequested)
                {
                    SyncBusy = false;
                    JoinPairingTwo = true;
                    JoinExpiresAt = expiresAt;
                    Changed?.Invoke();
                }
            });

            var digitsShown = false;
            while (NowSeconds() < expiresAt && !token.IsCancellationRequested)
            {
                var messages = await relay.FetchPairing(SyncCrypto.Hex(keys.Id), "response", token).ConfigureAwait(false);
                if (Pairing.OpenAck(guest, messages) is { } digits && !digitsShown)
                {
                    digitsShown = true;
                    _queue.TryEnqueue(() =>
                    {
                        if (!token.IsCancellationRequested)
                        {
                            JoinDigits = digits;
                            Changed?.Invoke();
                        }
                    });
                }

                if (digitsShown && messages.Count > 1)
                {
                    var account = OpenGuestSeed(guest, messages);
                    joinedAccount = account;
                    accountClient = OpenAccountClient(server, account);
                    await accountClient.SignIn(token).ConfigureAwait(false);
                    await SyncEngine.VerifyAccountMarkerAsync(accountClient, token).ConfigureAwait(false);
                    var engine = new SyncEngine(Database, accountClient, accountClient.DeviceName, onError: Log.Write);
                    await engine.RegisterDeviceAsync(guest.RequestHash, token).ConfigureAwait(false);
                    var origin = accountClient.Origin;
                    joined = true;
                    _queue.TryEnqueue(() =>
                    {
                        SyncBusy = false;
                        SyncError = "";
                        ResetPairingTwo();
                        JoinExpiresAt = 0;
                        SaveAccount(origin, account, seen: true);
                        SyncNow();
                        ShowHud("Device added", undo: false);
                    });
                    return;
                }

                await Task.Delay(Metrics.PairingPollMilliseconds, token).ConfigureAwait(false);
            }

            if (!token.IsCancellationRequested)
            {
                _queue.TryEnqueue(() =>
                {
                    CancelPairing();
                    SyncError = "No device answered the pairing code.";
                    Changed?.Invoke();
                });
            }
        }
        finally
        {
            if (guest is not null)
            {
                CryptographicOperations.ZeroMemory(guest.PrivateKey);
                CryptographicOperations.ZeroMemory(guest.MlKemSeed);
            }

            if (!joined && accountClient is not null && joinedAccount is not null)
            {
                AbandonAttempt(accountClient.Origin, joinedAccount);
            }

            accountClient?.Dispose();
            relay?.Dispose();
        }
    }

    /// <summary>The host's key chain among the answers in the mailbox: the one answer that is not its proof.</summary>
    private static AccountKeys OpenGuestSeed(PairingGuest guest, IReadOnlyList<byte[]> messages)
    {
        foreach (var message in messages)
        {
            try
            {
                return Pairing.OpenGuestResponse(guest, message, NowSeconds());
            }
            catch (CryptographicException)
            {
                continue;
            }
        }

        throw new CryptographicException("The pairing answer could not be verified.");
    }

    private byte[] WrapSecret()
    {
        var store = new HostKeyChainStore(Database);
        var secret = store.LoadWrapSecret();
        if (secret is null)
        {
            secret = SyncCrypto.Random(SyncCrypto.SeedSize);
            store.SaveWrapSecret(secret);
        }

        return secret;
    }
}
