import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:omni_core_ui/omni_core_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'kickback_app_lock.dart';
import 'mastodon_share.dart';
import 'kickback_hub_settings.dart';
import 'identity_transfer.dart';
import 'mastodon_import.dart';
import 'mastodon_link_store.dart';
import 'bluesky_import.dart';
import 'bluesky_link_store.dart';
import 'peertube_import.dart';
import 'peertube_link_store.dart';
import 'omni_bug_report.dart';
import 'omni_consent_gate.dart';
import 'omni_fit.dart';
import 'kickback_platform.dart';
import 'kickback_secure_identity.dart';
import 'kickback_media.dart';

/// ============================================================================
/// THE KICKBACK SOCIAL NETWORK UI
/// ============================================================================
/// What is real here:
/// - Posts are signed with this install's Ed25519 identity (omni_core_ui
///   StargateIdentity, canonical int-ms "ts" form that matches the daemon's
///   Admin/omni_signing.py byte for byte) and stored in the on-device SQLite log
///   (LocalEventStore). The feed is loaded from that log on every start.
/// - Each post is then handed to the local Omni-Hub daemon over loopback
///   (POST 127.0.0.1:5000/api/events/append). The daemon re-signs it as the node
///   and relays it to peers; the app's own signature travels inside the payload.
/// - The header reads the daemon's real node-health telemetry
///   (GET 127.0.0.1:9100/api/v1/telemetry/node-health): reachable or not, peers.
/// - The app is locked behind fingerprint / face / device PIN (kickback_app_lock.dart).
///
/// - Other people's posts come from the daemon's event feed
///   (GET 127.0.0.1:5000/api/events/feed, daemon v8.6.0+): posts its peers sent
///   over P2P sync. They are merged with this device's log (deduped by the app
///   event id), refreshed every 5 s with ?since=<last row id> and on
///   pull-to-refresh. Each one is re-verified on this phone (Ed25519 over the
///   author's app envelope, or the relaying node's signature if there is none)
///   and marked Verified / Unverified; the daemon's own "verified" flag is not
///   trusted.
/// - If the daemon is offline or older than v8.6.0 (no feed endpoint, HTTP 404),
///   the app keeps showing this device's own posts and says why.
///
/// - Hub setting (Settings icon > Hub): "This phone" (default, 127.0.0.1) or
///   "Remote hub": another device's daemon (v8.7.0+, OMNI_HUB_REMOTE=1), e.g.
///   over the network, with a bearer token. Same feed and submit calls; posts are
///   still signed with this phone's key and the remote hub keeps that
///   signature. The header says connected / unauthorized / unreachable.
///   Stored in flutter_secure_storage (kickback_hub_settings.dart).
///
/// Not here yet (shown honestly instead of faked):
/// - Peers are only whoever the daemon syncs with; there is no account,
///   follow list or discovery in the app.
/// - Payments: "Payments coming soon". No purchase, no coin balance.
/// - Hardware attestation / Play Integrity: not implemented.
/// ============================================================================

const String kPostAction = 'KICKBACK_POST';
const String kFriendAction = 'KICKBACK_FRIEND';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Windows: sqflite via FFI with the DB in %APPDATA% (no-op on Android).
  await initKickBackPlatform();
  // Must be set before the identity is first loaded.
  StargateIdentity.seedStore = SecureStorageSeedStore();
  // Omni-Core-UI v0.3.0: storage is no longer implicit — point omni_core at
  // the same SQLite identity/event log the old package used.
  useSqliteCoreStorage();
  // Updates: ask the Omni Node on this device first, with its token from Settings > Hub.
  OmniOta.localTokenProvider = HubSettingsStore.localNodeToken;
  runApp(const KickBackApp());
}

class KickBackApp extends StatelessWidget {
  const KickBackApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'The KickBack',
      // Lets AppLock show the desktop app-PIN dialog when Windows Hello
      // fails at signing time (its call sites have no UI context).
      navigatorKey: AppLock.navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        primaryColor: const Color(0xFF6200EE),
        scaffoldBackgroundColor: const Color(0xFF121212),
        cardColor: const Color(0xFF1E1E1E),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFBB86FC),
          secondary: Color(0xFF03DAC6),
          surface: Color(0xFF1E1E1E),
        ),
      ),
      home: const OmniConsentGate(
        appName: 'KickBack',
        child: KickBackLockGate(child: KickBackMainScreen()),
      ),
    );
  }
}

class KickBackMainScreen extends StatefulWidget {
  const KickBackMainScreen({super.key});

  @override
  State<KickBackMainScreen> createState() => _KickBackMainScreenState();
}

class _KickBackMainScreenState extends State<KickBackMainScreen> {
  static const Color _teal = Color(0xFF03DAC6);
  static const Color _purple = Color(0xFFBB86FC);
  static const Color _amber = Color(0xFFFFC107);
  static const Color _red = Color(0xFFFF5370);

  final TextEditingController _postController = TextEditingController();
  final LocalEventStore _store = LocalEventStore();
  OmniHubClient _hub = const OmniHubClient();
  OmniNodeWiring? _wiring; // the standard node wiring, from Omni-Core-UI (K3): probe, feed, sync and the publish path route through it
  HubSettings _hubSettings = const HubSettings();
  HubConnection? _hubConn; // null = not checked yet
  int _hubGen = 0; // bumped when the Hub setting changes; drops answers from the old hub

  List<OmniEvent> _posts = [];
  final Map<String, bool> _sigOk = {};

  // Daemon feed (other phones' posts). One event per content-bound
  // HubFeedEvent.dedupeKey; Verified results are cached per content
  // fingerprint, so a reused post id never inherits another post's badge.
  HubFeedCache _hubFeed = HubFeedCache(maxEvents: 500); // replaced when the Hub setting changes
  int _hubCursor = 0; // highest daemon row id seen; 0 = not loaded yet
  HubFeedState? _feedState; // null = not checked yet
  String? _feedError;
  bool _loading = true;
  String? _loadError;
  bool _isPublishing = false;
  KickBackAsset? _selectedImage;
  List<OmniEvent> _friendEvents = [];
  List<dynamic> _hubFriendEvents = [];

  StargateIdentity? _identity;
  HubStatus? _hubStatus; // null = not checked yet
  int? _daemonEventCount;
  HubSyncResult? _lastSync;
  int _pending = 0;
  Timer? _timer;
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    _init();
    // Quiet update check on launch: only speaks up when a newer release exists.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) OmniOta.checkAndPrompt(context, silent: true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _postController.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      _hubSettings = await HubSettingsStore.load();
      _hub = _hubSettings.client();
      _identity = await StargateIdentity.load();
      _wiring = OmniNodeWiring(appContext: 'kickback', store: _store, hub: _hub);
      await _wiring!.initializeNode();
      await _loadFeed();
    } catch (e) {
      if (mounted) setState(() => _loadError = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
    await _pollHub();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _pollHub());
  }

  Future<void> _loadFeed() async {
    final posts = await _store.recent(limit: 200, action: kPostAction);
    final friends = await _store.recent(limit: 200, action: kFriendAction);
    final pending = await _store.pendingCount();
    for (final p in posts) {
      if (!_sigOk.containsKey(p.eventId)) {
        _sigOk[p.eventId] = await StargateIdentity.verify(p.toEnvelope());
      }
    }
    if (!mounted) return;
    setState(() {
      _posts = posts;
      _friendEvents = friends;
      _pending = pending;
    });
  }

  /// Pulls new posts from the daemon feed. Keeps what it already has when the
  /// daemon is offline, too old, or errors, so the local feed always shows.
  Future<void> _refreshHubFeed() async {
    final gen = _hubGen;
    final first = _hubCursor == 0;
    final r = first
        ? await _feedEvents(limit: 100, type: kPostAction)
        : await _feedEvents(limit: 200, since: _hubCursor, type: kPostAction);
    if (gen != _hubGen) return; // Hub setting changed while this was in flight
    if (r.state == HubFeedState.ok) {
      await _hubFeed.addAll(r.events);
      final top = r.maxEventId;
      if (top > _hubCursor) _hubCursor = top;
      if (first && _hubCursor == 0 && r.latestId > 0) _hubCursor = r.latestId;
    }
    if (!mounted) return;
    setState(() {
      _feedState = r.state;
      _feedError = r.error;
    });
    final friendFeed = await _feedEvents(limit: 200, type: kFriendAction);
    if (friendFeed.state == HubFeedState.ok) _hubFriendEvents = friendFeed.events;
  }

  Future<void> _refreshAll() async {
    await _pollHub();
    await _loadFeed();
  }

  /// Reads daemon health, pushes any posts still waiting, then pulls the feed.
  Future<void> _pollHub() async {
    if (_polling) return;
    _polling = true;
    final gen = _hubGen;
    try {
      final conn = await _probeConnection();
      if (gen != _hubGen) return;
      final status = conn.status;
      int? count;
      HubSyncResult? sync;
      if (status.online) {
        final stats = await _hub.eventStats();
        final n = stats?['total_events'];
        count = n is int ? n : int.tryParse('${n ?? ''}');
        if (await _store.pendingCount() > 0) {
          sync = await _syncToHub();
        }
      }
      if (!mounted || gen != _hubGen) return;
      setState(() {
        _hubConn = conn;
        _hubStatus = status;
        _daemonEventCount = count;
        if (sync != null) _lastSync = sync;
      });
      if (sync != null && sync.sent > 0) await _loadFeed();
      if (mounted) {
        final pending = await _store.pendingCount();
        if (mounted) setState(() => _pending = pending);
      }
      // Tried even when :9100 telemetry is down: the feed lives on :5000.
      await _refreshHubFeed();
    } catch (_) {
      // Never let one failed poll stop the timer from trying again.
    } finally {
      _polling = false;
    }
  }

  Future<void> _pickPostImage() async {
    try {
      final image = await KickBackMedia.pickImage();
      if (!mounted || image == null) return;
      await KickBackMedia.saveLocal(image);
      setState(() => _selectedImage = image);
    } catch (e) {
      _snack('$e', _red);
    }
  }

  /// The publish path, routed through the node wiring when it is up
  /// (K2). Before _init builds the wiring — or if it ever goes away —
  /// these fall back to the exact calls the app always made.
  Future<OmniEvent> _appendEvent(String action, Map<String, dynamic> payload) =>
      _wiring?.appendLocal(action, payload) ?? _store.append(action, payload);

  Future<HubSyncResult> _syncToHub() =>
      _wiring?.syncToNode() ?? _store.syncToHubDetailed(_hub);

  Future<HubConnection> _probeConnection() =>
      _wiring?.probeConnection() ?? _hub.connection();

  Future<HubFeedResult> _feedEvents({int limit = 50, int? since, String? type}) =>
      _wiring?.feed(limit: limit, since: since, type: type) ??
      _hub.eventsFeed(limit: limit, since: since, type: type);

  Future<void> _publishLocalPost() async {
    final text = _postController.text.trim();
    if ((text.isEmpty && _selectedImage == null) || _isPublishing) return;

    // Signing uses the identity key, so require a recent unlock first.
    final auth = await AppLock.ensureRecentUnlock('Confirm it\'s you to sign this post');
    if (!auth.ok) {
      _snack(auth.message ?? 'Post not signed: not unlocked', _red);
      return;
    }

    setState(() => _isPublishing = true);
    try {
      final image = _selectedImage;
      if (image != null) await KickBackMedia.upload(_hubSettings, image);
      final ev = await _appendEvent(kPostAction, {
        'text': text,
        'app': 'kickback',
        if (image != null) ...{
          'image_sha256': image.sha256,
          'image_mime': image.mimeType,
          'image_bytes': image.bytes.length,
        },
      });
      _postController.clear();
      if (mounted) setState(() => _selectedImage = null);
      await _loadFeed();

      final sync = await _syncToHub();
      final conn = sync.hubReachable
          ? await _probeConnection()
          : const HubConnection(HubConnectionState.unreachable);
      if (!mounted) return;
      setState(() {
        _lastSync = sync;
        _hubConn = conn;
        _hubStatus = conn.status;
      });
      await _loadFeed();
      final sent = _posts.any((p) => p.eventId == ev.eventId && p.synced);
      if (sent) {
        _snackWithAction(
          'Signed, saved on this device and sent to ${_hub.isRemote ? 'the remote hub' : 'the local daemon'}.',
          _teal,
          'Share to Mastodon',
          () => _shareToMastodon(text),
        );
      } else if (!sync.hubReachable) {
        _snack(
            _hub.isRemote
                ? 'Signed and saved on this device. Remote hub unreachable: it will be sent when it is back.'
                : 'Signed and saved on this device. Daemon offline: it will be sent when the daemon is running.',
            _amber);
      } else {
        _snack('Signed and saved on this device. The hub refused it: ${sync.error ?? 'unknown error'}', _red);
      }
    } catch (e) {
      _snack('Could not save the post: $e', _red);
    } finally {
      if (mounted) setState(() => _isPublishing = false);
    }
  }

  Future<void> _sendFriendEvent(String target, String state) async {
    if (_identity == null || target == _identity!.pubkeyHex) return;
    final auth = await AppLock.ensureRecentUnlock('Confirm it\'s you to update your friends');
    if (!auth.ok) {
      _snack(auth.message ?? 'Friend update not signed: not unlocked', _red);
      return;
    }
    try {
      await _appendEvent(kFriendAction, {
        'schema': 1,
        'target_pubkey': target,
        'state': state,
        'app': 'kickback',
      });
      await _loadFeed();
      await _syncToHub();
      _snack(state == 'accepted' ? 'Friend request accepted.' : 'Friend request sent.', _teal);
    } catch (e) {
      _snack('Could not update friends: $e', _red);
    }
  }

  /// Signs and stores posts imported from another platform, then pushes
  /// them to the hub like any other post. Returns an error string, or null
  /// on success. Importing signs with the identity key, so a recent unlock
  /// is required first - the same rule as publishing.
  Future<String?> _importExternalPosts(
      List<Map<String, dynamic>> payloads) async {
    final auth = await AppLock.ensureRecentUnlock(
        'Confirm it\'s you to import these posts');
    if (!auth.ok) return auth.message ?? 'Import not signed: not unlocked';
    try {
      for (final p in payloads) {
        await _appendEvent(kPostAction, p);
      }
      final sync = await _syncToHub();
      if (mounted) {
        setState(() => _lastSync = sync);
        await _loadFeed();
      }
      return null;
    } catch (e) {
      return 'Could not save the imported posts: $e';
    }
  }

  /// Payloads of the posts already in the local log, for import dedupe.
  Future<List<Map<String, dynamic>>> _existingPostPayloads() async {
    final posts = await _store.recent(limit: 500, action: kPostAction);
    return posts.map((p) => p.payload).toList();
  }

  void _snack(String msg, Color color) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg, style: const TextStyle(color: Colors.black)),
      backgroundColor: color,
      duration: const Duration(seconds: 3),
    ));
  }

  void _snackWithAction(String msg, Color color, String label, VoidCallback onPressed) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg, style: const TextStyle(color: Colors.black)),
      backgroundColor: color,
      duration: const Duration(seconds: 6),
      action: SnackBarAction(label: label, textColor: Colors.black, onPressed: onPressed),
    ));
  }

  /// First link out of the Omniverse: share a post to Mastodon via the web
  /// share intent. No API key or account in the app — the browser opens
  /// Mastodon's composer with the post text plus a link back to the tester
  /// page, and the user posts from their own Mastodon account.
  Future<void> _shareToMastodon(String text) async {
    final uri = buildMastodonShareUrl(text);
    bool opened = false;
    try {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      opened = false;
    }
    if (!mounted) return;
    if (opened) {
      _snack('Opening Mastodon — post it from your account to share it beyond the Omniverse.', _teal);
    } else {
      _snack('Could not open the browser for Mastodon.', _red);
    }
  }

  // ---------------------------------------------------------------------------
  // Header status (from node-health telemetry, never hardcoded)
  // ---------------------------------------------------------------------------
  ({String text, Color color}) _headerStatus() {
    final remote = _hub.isRemote;
    final c = _hubConn;
    final s = _hubStatus;
    if (c == null && s == null) {
      return (text: remote ? 'Checking remote hub…' : 'Checking local daemon…', color: Colors.grey);
    }
    switch (c?.state) {
      case HubConnectionState.unauthorized:
        return (text: 'Remote hub: unauthorized • check the token in Settings', color: _red);
      case HubConnectionState.forbidden:
        return (text: 'Hub is not in remote mode • posts stay on this device', color: _red);
      case HubConnectionState.unreachable:
        return (
          text: remote ? 'Remote hub unreachable • posts stay on this device' : 'Daemon offline • posts stay on this device',
          color: _amber
        );
      default:
        break;
    }
    if (s == null || !s.online) {
      return (
        text: remote ? 'Remote hub unreachable • posts stay on this device' : 'Daemon offline • posts stay on this device',
        color: _amber
      );
    }
    final peers = s.peers == 0 ? 'no peers yet' : '${s.peers} peer${s.peers == 1 ? '' : 's'}';
    final v = s.version != null ? ' v${s.version}' : '';
    return (text: remote ? 'Remote hub$v connected • $peers' : 'Daemon$v online • $peers', color: _teal);
  }

  /// Switches hubs: saves the setting, drops the old hub's feed and checks the new one.
  Future<void> _applyHubSettings(HubSettings next) async {
    await HubSettingsStore.save(next);
    if (!mounted) return;
    setState(() {
      _hubGen++;
      _hubSettings = next;
      _hub = next.client();
      _wiring?.hub = _hub;
      _hubConn = null;
      _hubStatus = null;
      _daemonEventCount = null;
      _hubFeed = HubFeedCache(maxEvents: 500); // drop the old hub's posts
      _hubCursor = 0;
      _feedState = null;
      _feedError = null;
    });
    _polling = false; // a poll against the old hub is ignored via _hubGen
    await _pollHub();
    if (!mounted) return;
    final c = _hubConn;
    switch (c?.state) {
      case HubConnectionState.connected:
        _snack(next.isRemote ? 'Connected to the remote hub.' : 'Using the daemon on this phone.', _teal);
      case HubConnectionState.unauthorized:
        _snack('The hub refused the token (unauthorized). Copy it again from the hub phone.', _red);
      case HubConnectionState.forbidden:
        _snack('That hub is not in remote mode. Start it with OMNI_HUB_REMOTE=1.', _red);
      case HubConnectionState.unreachable:
        _snack(
            next.isRemote
                ? 'Remote hub unreachable. Is the daemon running on the hub device, and can this phone reach it?'
                : 'No daemon on this phone right now. Posts stay on this device.',
            _amber);
      default:
        _snack('Hub answered with an error: ${c?.detail ?? 'unknown'}', _red);
    }
  }

  void _showHubSettings(BuildContext context) {
    var mode = _hubSettings.mode;
    final addr = TextEditingController(text: _hubSettings.host);
    final token = TextEditingController(text: _hubSettings.token);
    final ipc = TextEditingController(text: '${_hubSettings.ipcPort}');
    final tel = TextEditingController(text: '${_hubSettings.telemetryPort}');
    var hideToken = true;
    String? error;
    final transfer = TextEditingController();
    String? transferMsg;
    var transferOk = false;
    InputDecoration deco(String label, {String? hint, Widget? suffix}) => InputDecoration(
          labelText: label,
          hintText: hint,
          suffixIcon: suffix,
          filled: true,
          fillColor: const Color(0xFF2C2C2C),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
        );
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheet) => Padding(
          padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(sheetContext).viewInsets.bottom),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Hub', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
                const SizedBox(height: 4),
                const Text('Which Omni daemon this app uses for the shared feed and for sending posts.',
                    style: TextStyle(color: Colors.grey, fontSize: 12)),
                RadioGroup<HubMode>(
                  groupValue: mode,
                  onChanged: (v) {
                    if (v != null) setSheet(() => mode = v);
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RadioListTile<HubMode>(
                        value: HubMode.local,
                        title: Text(kickbackIsDesktop ? 'This PC' : 'This phone'),
                        subtitle: Text(kickbackIsDesktop
                            ? 'Daemon runs on this PC (127.0.0.1)'
                            : 'Daemon runs in Termux here (127.0.0.1)'),
                        contentPadding: EdgeInsets.zero,
                      ),
                      RadioListTile<HubMode>(
                        value: HubMode.remote,
                        title: const Text('Remote hub'),
                        subtitle: const Text('Another device runs the daemon (e.g. your PC at home)'),
                        contentPadding: EdgeInsets.zero,
                      ),
                    ],
                  ),
                ),
                if (mode == HubMode.remote) ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: addr,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    decoration: deco('Address', hint: 'IP address or host name'),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: token,
                    obscureText: hideToken,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: deco('Token',
                        hint: 'Omni Node > Connect apps, or ~/.omni/hub_token',
                        suffix: IconButton(
                          icon: Icon(hideToken ? Icons.visibility : Icons.visibility_off),
                          onPressed: () => setSheet(() => hideToken = !hideToken),
                        )),
                  ),
                  const SizedBox(height: 10),
                  Row(children: [
                    Expanded(
                        child: TextField(
                            controller: ipc,
                            keyboardType: TextInputType.number,
                            decoration: deco('Feed/post port'))),
                    const SizedBox(width: 10),
                    Expanded(
                        child: TextField(
                            controller: tel,
                            keyboardType: TextInputType.number,
                            decoration: deco('Health port'))),
                  ]),
                ],
                const Divider(height: 28, color: Colors.white12),
                const Text('Identity', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
                const SizedBox(height: 4),
                Text(
                  _identity == null
                      ? 'Your key on this app loads at startup.'
                      : 'This app currently signs as ${_identity!.shortId}. Import the transfer code from LPE to sign as your Halo identity instead - it replaces the key this app created for itself (posts already made stay signed by that old key). Restart the app afterwards.',
                  style: const TextStyle(color: Colors.grey, fontSize: 12),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: transfer,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: deco('Identity transfer code', hint: 'From LPE > Copy identity transfer code'),
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: () async {
                      final seed = seedFromIdentityTransferCode(transfer.text);
                      if (seed == null) {
                        setSheet(() {
                          transferOk = false;
                          transferMsg = 'That code does not check out - copy it again from LPE, complete and unchanged.';
                        });
                        return;
                      }
                      try {
                        // Derive before saving so the success message can name
                        // the identity this code carries - the same shortId
                        // LPE shows for it - and the import can be checked
                        // against the right key before restarting.
                        final imported = await StargateIdentity.fromSeed(seed);
                        await SecureStorageSeedStore().write(seed);
                        if (sheetContext.mounted) {
                          setSheet(() {
                            transferOk = true;
                            transferMsg =
                                'Identity saved: ${imported.shortId} - the same identity LPE shows. Restart KickBack to sign as your Halo identity.';
                          });
                        }
                      } catch (_) {
                        setSheet(() {
                          transferOk = false;
                          transferMsg = 'The code is valid but saving it failed on this device.';
                        });
                      }
                    },
                    child: const Text('Import identity'),
                  ),
                ),
                if (transferMsg != null) ...[
                  const SizedBox(height: 8),
                  Text(transferMsg!, style: TextStyle(color: transferOk ? Colors.greenAccent : _red, fontSize: 12)),
                ],
                const Divider(height: 28, color: Colors.white12),
                _MastodonImportSection(
                  verifyCode: _identity == null ? null : mastodonVerifyCode(_identity!.pubkeyHex),
                  existingPayloads: _existingPostPayloads,
                  onImport: _importExternalPosts,
                ),
                const Divider(height: 28, color: Colors.white12),
                _BlueskyImportSection(
                  verifyCode: _identity == null ? null : blueskyVerifyCode(_identity!.pubkeyHex),
                  existingPayloads: _existingPostPayloads,
                  onImport: _importExternalPosts,
                ),
                const Divider(height: 28, color: Colors.white12),
                _PeerTubeImportSection(
                  verifyCode: _identity == null ? null : peertubeVerifyCode(_identity!.pubkeyHex),
                  existingPayloads: _existingPostPayloads,
                  onImport: _importExternalPosts,
                ),
                const Divider(height: 28, color: Colors.white12),
                Row(children: [
                  Expanded(
                    child: Text(
                      OmniOta.currentBuild == 0 ? 'App updates • dev build' : 'App updates • build ${OmniOta.currentBuild}',
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.system_update),
                    label: const Text('Check for updates'),
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      OmniOta.checkAndPrompt(context);
                    },
                  ),
                ]),
                if (error != null) ...[
                  const SizedBox(height: 10),
                  Text(error!, style: const TextStyle(color: _red, fontSize: 12)),
                ],
                const SizedBox(height: 16),
                Row(children: [
                  Expanded(
                    child: TextButton(onPressed: () => Navigator.pop(sheetContext), child: const Text('Cancel')),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () {
                        HubSettings next;
                        if (mode == HubMode.local) {
                          next = HubSettings(
                            mode: HubMode.local,
                            host: _hubSettings.host,
                            ipcPort: _hubSettings.ipcPort,
                            telemetryPort: _hubSettings.telemetryPort,
                            token: _hubSettings.token,
                          );
                        } else {
                          final parsed = HubSettings.parseAddress(addr.text);
                          final ipcPort = parsed.port ?? int.tryParse(ipc.text.trim()) ?? HubSettings.defaultIpcPort;
                          final telPort = int.tryParse(tel.text.trim()) ?? HubSettings.defaultTelemetryPort;
                          final tok = token.text.trim();
                          if (parsed.host == null) {
                            setSheet(() => error = 'Enter the hub device\'s address, e.g. 192.168.1.42.');
                            return;
                          }
                          if (tok.isEmpty) {
                            setSheet(() => error = 'Paste the token: Omni Node > Connect apps on this phone, or ~/.omni/hub_token on a hub PC.');
                            return;
                          }
                          if (ipcPort < 1 || ipcPort > 65535 || telPort < 1 || telPort > 65535) {
                            setSheet(() => error = 'Ports must be 1-65535 (defaults 5000 and 9100).');
                            return;
                          }
                          next = HubSettings(
                            mode: HubMode.remote,
                            host: parsed.host!,
                            ipcPort: ipcPort,
                            telemetryPort: telPort,
                            token: tok,
                          );
                        }
                        Navigator.pop(sheetContext);
                        _applyHubSettings(next);
                      },
                      child: const Text('Save'),
                    ),
                  ),
                ]),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final header = _headerStatus();
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('The KickBack',
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            Text(
              _pending > 0 ? '${header.text} • $_pending waiting' : header.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: header.color, fontSize: 11, fontWeight: FontWeight.w500),
            ),
          ],
        ),
        backgroundColor: const Color(0xFF1F1F1F),
        elevation: 2,
        actions: fitAppBarActions(context, [
          IconButton(
            icon: const Icon(Icons.system_update, color: _teal),
            tooltip: 'Check for updates',
            onPressed: () => OmniOta.checkAndPrompt(context),
          ),
          IconButton(
            icon: const Icon(Icons.account_balance_wallet_outlined, color: _purple),
            tooltip: 'Wallet',
            onPressed: () => _showWalletModal(context),
          ),
          IconButton(
            icon: const Icon(Icons.people_outline, color: _teal),
            tooltip: 'Friends',
            onPressed: () => _showFriendsModal(context),
          ),
          IconButton(
            icon: const Icon(Icons.info_outline, color: _teal),
            tooltip: 'Identity & node',
            onPressed: () => _showNodeInfoModal(context),
          ),
          IconButton(
            icon: Icon(Icons.settings_outlined, color: _hub.isRemote ? _teal : Colors.grey),
            tooltip: 'Settings: Hub',
            onPressed: () => _showHubSettings(context),
          ),
          IconButton(
            icon: const Icon(Icons.bug_report_outlined, color: Colors.grey),
            tooltip: 'Report a bug',
            onPressed: () => showBugReportSheet(
              context,
              appName: 'KickBack',
              hub: _hubSettings.isRemote
                  ? BugReportHub(
                      host: _hubSettings.host,
                      ipcPort: _hubSettings.ipcPort,
                      token: _hubSettings.token)
                  : null,
            ),
          ),
        ]),
      ),
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            color: const Color(0xFF1E1E1E),
            child: Column(
              children: [
                if (_selectedImage != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(children: [
                        const Icon(Icons.image, color: _teal, size: 16),
                        const SizedBox(width: 6),
                        Expanded(child: Text('${_selectedImage!.bytes.length ~/ 1024} KB image attached',
                            style: const TextStyle(color: Colors.grey, fontSize: 12))),
                        IconButton(icon: const Icon(Icons.close, size: 18), onPressed: () => setState(() => _selectedImage = null)),
                      ]),
                    ),
                  ),
                Row(
                  children: [
                Expanded(
                  child: TextField(
                    controller: _postController,
                    minLines: 1,
                    maxLines: 5,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                    decoration: InputDecoration(
                      hintText: 'Share something…',
                      hintStyle: const TextStyle(color: Colors.grey),
                      filled: true,
                      fillColor: const Color(0xFF2C2C2C),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  icon: const Icon(Icons.image_outlined, color: _teal),
                  tooltip: 'Attach image',
                  onPressed: _isPublishing ? null : _pickPostImage,
                ),
                _isPublishing
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2, color: _purple),
                      )
                    : IconButton(
                        icon: const Icon(Icons.send_rounded, color: _purple),
                        tooltip: 'Sign & post',
                        onPressed: _publishLocalPost,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0xFF333333)),
          Expanded(child: _buildFeed()),
        ],
      ),
    );
  }

  Widget _buildFeed() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(color: _purple));
    }
    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text('Could not open the on-device feed:\n$_loadError',
              textAlign: TextAlign.center, style: const TextStyle(color: _red)),
        ),
      );
    }
    final entries = mergeFeed(_posts, _hubFeed.events);
    final notice = _feedNotice();
    if (entries.isEmpty) {
      // Pull-to-refresh works on the empty screen too.
      return RefreshIndicator(
        onRefresh: _refreshAll,
        child: LayoutBuilder(
          builder: (context, constraints) => ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: _buildZeroStateView(),
              ),
            ],
          ),
        ),
      );
    }
    final offset = notice == null ? 0 : 1;
    return RefreshIndicator(
      onRefresh: _refreshAll,
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(12),
        itemCount: entries.length + offset,
        itemBuilder: (context, index) {
          if (notice != null && index == 0) return _buildNotice(notice);
          final entry = entries[index - offset];
          final local = entry.local;
          if (local != null) return _buildEventCard(local);
          return _buildHubCard(entry.hub!);
        },
      ),
    );
  }

  /// Why other people's posts may be missing, or null when the feed is fine.
  ({String text, Color color})? _feedNotice() {
    switch (_feedState) {
      case HubFeedState.unsupported:
        return (
          text: 'The local daemon is too old to share posts (needs v8.6.0+). Showing this device\'s posts only.',
          color: _amber,
        );
      case HubFeedState.unreachable:
        return (
          text: '${_hub.isRemote ? 'Remote hub' : 'Local daemon'} not reachable. Showing this device\'s posts${_hubFeed.isEmpty ? '' : ' and posts already received'}.',
          color: _amber,
        );
      case HubFeedState.error:
        return (text: 'Could not read the shared feed: ${_feedError ?? 'unknown error'}', color: _red);
      default:
        return null;
    }
  }

  Widget _buildNotice(({String text, Color color}) n) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 14, color: n.color),
          const SizedBox(width: 6),
          Expanded(child: Text(n.text, style: TextStyle(fontSize: 11, color: n.color))),
        ],
      ),
    );
  }

  Widget _buildImagePreview(Map<dynamic, dynamic> payload) {
    final sha = '${payload['image_sha256'] ?? ''}';
    if (sha.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<Uint8List?>(
      future: KickBackMedia.fetch(_hubSettings, sha),
      builder: (context, snapshot) {
        if (snapshot.data == null) {
          return const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Image unavailable from the current hub.', style: TextStyle(color: Colors.grey, fontSize: 11)),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(top: 8),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.memory(snapshot.data!, fit: BoxFit.cover, width: double.infinity, height: 240),
          ),
        );
      },
    );
  }

  Widget _buildHubCard(HubFeedEvent e) {
    final key = e.displayAuthor;
    final mine = _identity != null && key == _identity!.pubkeyHex;
    final author = mine
        ? 'You (${_identity!.shortId})'
        : key.length > 8
            ? '${key.substring(0, 4)}…${key.substring(key.length - 4)}'
            : key;
    final v = _hubFeed.verificationOf(e);
    final bool ok = v == FeedVerification.appSigned || v == FeedVerification.nodeSigned;
    final String markText = v == null
        ? 'Checking…'
        : v == FeedVerification.appSigned
            ? 'Verified'
            : v == FeedVerification.nodeSigned
                ? 'Verified (relay)'
                : 'Unverified';
    final String markTip = v == FeedVerification.appSigned
        ? 'This phone checked the author\'s Ed25519 signature over this exact post'
        : v == FeedVerification.nodeSigned
            ? 'No author signature; the relaying daemon\'s Ed25519 signature checks out'
            : 'No valid signature for this content: it may have been altered';
    final Color markColor = v == null ? Colors.grey : (ok ? _teal : _red);
    final String origin = e.origin == 'local' ? 'Via this phone\'s daemon' : 'From a peer';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const CircleAvatar(
                  radius: 16,
                  backgroundColor: _teal,
                  child: Icon(Icons.person_outline, size: 18, color: Colors.black),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(author, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      Text(_formatTime(e.time), style: const TextStyle(fontSize: 10, color: Colors.grey)),
                    ],
                  ),
                ),
                Tooltip(
                  message: markTip,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(ok ? Icons.verified_user_outlined : Icons.gpp_bad_outlined, size: 14, color: markColor),
                    const SizedBox(width: 4),
                    Text(markText, style: TextStyle(fontSize: 10, color: markColor)),
                  ]),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(e.text, style: const TextStyle(fontSize: 14, color: Colors.white, height: 1.3)),
            _buildImagePreview(e.appPayload),
            if (e.appPayload['imported_from'] is Map) ...[
              const SizedBox(height: 6),
              Text(
                _importedFromLabel(e.appPayload['imported_from'] as Map),
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(Icons.hub_outlined, size: 13, color: Colors.grey),
                const SizedBox(width: 4),
                Expanded(child: Text(origin, style: const TextStyle(fontSize: 11, color: Colors.grey))),
                if (!mine)
                  TextButton(
                    onPressed: () => _sendFriendEvent(e.displayAuthor, 'pending'),
                    child: const Text('Add friend', style: TextStyle(fontSize: 11)),
                  ),
                InkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: e.dedupeKey));
                    _snack('Event hash copied', _teal);
                  },
                  child: Text(
                    _shortHash(e.dedupeKey),
                    style: const TextStyle(fontSize: 10, color: Colors.grey, fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildZeroStateView() {
    final daemonLine = _hubStatus == null
        ? 'Checking for the local daemon…'
        : _hubStatus!.online
            ? 'Local daemon is running${_daemonEventCount != null ? ' ($_daemonEventCount events in its log)' : ''}.'
            : 'Local daemon is not running. Posts will be saved on this device and sent when it starts.';
    final feedLine = switch (_feedState) {
      HubFeedState.ok => 'Posts from other phones on the mesh will show up here.',
      HubFeedState.unsupported => 'This daemon is too old to share posts (needs v8.6.0+).',
      HubFeedState.error => 'Could not read the shared feed: ${_feedError ?? 'unknown error'}',
      _ => '',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E1E),
                shape: BoxShape.circle,
                border: Border.all(color: _teal.withValues(alpha: 0.4), width: 2),
              ),
              child: const Icon(Icons.edit_note, size: 48, color: _teal),
            ),
            const SizedBox(height: 20),
            const Text(
              'No posts yet',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
            ),
            const SizedBox(height: 8),
            Text(
              'Posts you write are signed with this phone\'s key and kept in its local log.\n$daemonLine'
              '${feedLine.isEmpty ? '' : '\n$feedLine'}\nPull down to refresh.',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, color: Colors.grey, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }

  ({String text, Color color, IconData icon}) _postStatus(OmniEvent e) {
    if (e.synced) return (text: 'Sent to daemon', color: _teal, icon: Icons.cloud_done_outlined);
    if (_hubStatus != null && !_hubStatus!.online) {
      return (text: 'Saved on device • Daemon offline', color: _amber, icon: Icons.cloud_off);
    }
    if (_lastSync?.error != null) {
      return (text: 'Saved on device • daemon refused', color: _red, icon: Icons.error_outline);
    }
    return (text: 'Saved on device', color: Colors.grey, icon: Icons.phone_android);
  }

  String _shortHash(String h) => h.length > 18 ? '${h.substring(0, 10)}…${h.substring(h.length - 6)}' : h;

  String _formatTime(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }

  /// The provenance line for an imported post, read from the signed
  /// payload: where it was first posted, by which account, and when.
  String _importedFromLabel(Map<dynamic, dynamic> src) {
    final platform = '${src['platform'] ?? 'elsewhere'}';
    final account = '${src['account'] ?? ''}';
    final when = DateTime.tryParse('${src['posted_at'] ?? ''}')?.toLocal();
    return [
      platform == 'mastodon'
          ? 'via Mastodon'
          : platform == 'bluesky'
              ? 'via Bluesky'
              : platform == 'peertube'
                  ? 'via PeerTube'
                  : 'via $platform',
      if (account.isNotEmpty) account,
      if (when != null) _formatTime(when),
    ].join(' · ');
  }

  Widget _buildEventCard(OmniEvent e) {
    final mine = _identity != null && e.authorPubkey == _identity!.pubkeyHex;
    final author = mine
        ? 'You (${_identity!.shortId})'
        : '${e.authorPubkey.substring(0, 4)}…${e.authorPubkey.substring(e.authorPubkey.length - 4)}';
    final sigOk = _sigOk[e.eventId];
    final status = _postStatus(e);
    final text = '${e.payload['text'] ?? ''}';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const CircleAvatar(
                  radius: 16,
                  backgroundColor: _purple,
                  child: Icon(Icons.person, size: 18, color: Colors.black),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(author, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      Text(_formatTime(e.time), style: const TextStyle(fontSize: 10, color: Colors.grey)),
                    ],
                  ),
                ),
                // Backed by a real Ed25519 check of the stored envelope.
                if (sigOk != null)
                  Tooltip(
                    message: sigOk
                        ? 'Ed25519 signature checks out for this author key'
                        : 'Signature does not match the content',
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(sigOk ? Icons.verified_user_outlined : Icons.gpp_bad_outlined,
                          size: 14, color: sigOk ? _teal : _red),
                      const SizedBox(width: 4),
                      Text(sigOk ? 'Signed' : 'Bad signature',
                          style: TextStyle(fontSize: 10, color: sigOk ? _teal : _red)),
                    ]),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(text, style: const TextStyle(fontSize: 14, color: Colors.white, height: 1.3)),
            _buildImagePreview(e.payload),
            if (e.payload['imported_from'] is Map) ...[
              const SizedBox(height: 6),
              Text(
                _importedFromLabel(e.payload['imported_from'] as Map),
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(status.icon, size: 13, color: status.color),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(status.text, style: TextStyle(fontSize: 11, color: status.color)),
                ),
                IconButton(
                  icon: const Icon(Icons.share_outlined, size: 16, color: Colors.grey),
                  tooltip: 'Share to Mastodon',
                  constraints: const BoxConstraints(),
                  padding: const EdgeInsets.only(right: 8),
                  onPressed: () => _shareToMastodon(text),
                ),
                InkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: e.eventId));
                    _snack('Event hash copied', _teal);
                  },
                  child: Text(
                    _shortHash(e.eventId),
                    style: const TextStyle(fontSize: 10, color: Colors.grey, fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _showFriendsModal(BuildContext context) {
    final me = _identity?.pubkeyHex;
    final entries = <String, String>{};
    for (final e in _friendEvents) {
      final target = '${e.payload['target_pubkey'] ?? ''}';
      if (target.isEmpty) continue;
      final other = e.authorPubkey == me ? target : e.authorPubkey;
      entries[other] = '${e.payload['state'] ?? 'pending'}';
    }
    for (final e in _hubFriendEvents) {
      final target = '${e.payload['target_pubkey'] ?? ''}';
      final author = '${e.displayAuthor}';
      if (target.isEmpty || author.isEmpty) continue;
      final other = author == me ? target : author;
      entries[other] = '${e.payload['state'] ?? 'pending'}';
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Friends', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            const Text('Mutual adds are signed by both people and travel through the mesh.', style: TextStyle(color: Colors.grey, fontSize: 12)),
            const SizedBox(height: 12),
            if (entries.isEmpty) const Text('No friend requests yet.', style: TextStyle(color: Colors.grey)),
            ...entries.entries.map((entry) => ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text('${entry.key.substring(0, 8)}…'),
              subtitle: Text(entry.value),
              trailing: entry.value == 'pending' && entry.key != me
                  ? TextButton(onPressed: () => _sendFriendEvent(entry.key, 'accepted'), child: const Text('Accept'))
                  : null,
            )),
          ]),
        ),
      ),
    );
  }

  void _showWalletModal(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return SafeArea(
          child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Wallet',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFF2C2C2C),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.schedule, color: _amber),
                    SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Payments coming soon. Coins can\'t be bought yet and there is no coin balance.',
                        style: TextStyle(color: Colors.grey, fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              const SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: null, // disabled until real checkout exists
                  child: Text('Buy coins (coming soon)'),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ),
            ],
          ),
        ));
      },
    );
  }

  void _showNodeInfoModal(BuildContext context) {
    final s = _hubStatus;
    final c = _hubConn;
    String daemon;
    if (c?.state == HubConnectionState.unauthorized) {
      daemon = 'unauthorized: the hub refused the token (Settings > Hub)';
    } else if (c?.state == HubConnectionState.forbidden) {
      daemon = 'refused: hub is not in remote mode (OMNI_HUB_REMOTE=1)';
    } else if (s == null) {
      daemon = 'checking…';
    } else if (!s.online) {
      daemon = 'unreachable (nothing answering on ${_hub.address}:${_hub.telemetryPort})';
    } else {
      daemon = 'online${s.version != null ? ' v${s.version}' : ''}, ${s.peers} peer(s)'
          '${s.meshId != null ? ', mesh "${s.meshId}"' : ''}';
    }
    Widget row(String k, String v, {Color color = Colors.grey}) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 110, child: Text(k, style: const TextStyle(color: Colors.white70, fontSize: 12))),
            Expanded(child: SelectableText(v, style: TextStyle(color: color, fontSize: 12))),
          ]),
        );
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return SafeArea(
          child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Identity & node',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
              const SizedBox(height: 12),
              row('Your key', _identity?.pubkeyHex ?? 'loading…'),
              row('Key storage', kickbackIsDesktop
                  ? 'Windows-protected storage (flutter_secure_storage)'
                  : 'Android Keystore-encrypted storage (flutter_secure_storage)'),
              row('App lock', AppLock.unprotected
                  ? (kickbackIsDesktop
                      ? 'No Windows Hello or app PIN on this PC: app can\'t be locked'
                      : 'No screen lock on this $kickbackDeviceNoun: app can\'t be locked')
                  : (kickbackIsDesktop
                      ? (AppLock.helloSupported && AppLock.pinSet
                          ? 'Windows Hello + app PIN'
                          : AppLock.pinSet
                              ? 'App PIN (Windows Hello not set up)'
                              : 'Windows Hello (face / fingerprint / PIN), no app PIN set')
                      : 'Fingerprint / face / device PIN'),
                  color: AppLock.unprotected ? _amber : _teal),
              row('Hub setting', _hubSettings.label),
              row(_hub.isRemote ? 'Remote hub' : 'Local daemon', daemon, color: s?.online == true ? _teal : _amber),
              if (s?.nodeId != null) row('Daemon node', s!.nodeId!),
              if (_daemonEventCount != null) row('Daemon log', '$_daemonEventCount events'),
              row(
                'Shared feed',
                switch (_feedState) {
                  null => 'checking…',
                  HubFeedState.ok => '${_hubFeed.length} post(s) from the daemon feed',
                  HubFeedState.unsupported => 'daemon too old (needs v8.6.0+ for /api/events/feed)',
                  HubFeedState.unreachable => 'unreachable (nothing answering on ${_hub.address}:${_hub.ipcPort})',
                  HubFeedState.error => 'error: ${_feedError ?? 'unknown'}',
                },
                color: _feedState == HubFeedState.ok ? _teal : _amber,
              ),
              row('Waiting to send', '$_pending post(s)'),
              if (_lastSync?.error != null) row('Last refusal', _lastSync!.error!, color: _red),
              row('Attestation', 'Not implemented (no Play Integrity / hardware attestation yet)'),
              const SizedBox(height: 8),
            ],
          ),
        ));
      },
    );
  }
}
// -----------------------------------------------------------------------------
// Mastodon import section (Settings > Hub): link the account by its public
// verify code, then pull its recent public posts into the local log. The
// section owns the Mastodon side; appending and syncing the signed events
// stays with the screen state (onImport), which applies the AppLock rule.
// -----------------------------------------------------------------------------
class _MastodonImportSection extends StatefulWidget {
  /// This identity's public verify code, or null while the identity loads.
  final String? verifyCode;

  /// Payloads of the posts already in the local log, for dedupe.
  final Future<List<Map<String, dynamic>>> Function() existingPayloads;

  /// Signs, stores and syncs the imported payloads; returns an error
  /// string, or null on success.
  final Future<String?> Function(List<Map<String, dynamic>> payloads)
      onImport;

  const _MastodonImportSection({
    required this.verifyCode,
    required this.existingPayloads,
    required this.onImport,
  });

  @override
  State<_MastodonImportSection> createState() =>
      _MastodonImportSectionState();
}

class _MastodonImportSectionState extends State<_MastodonImportSection> {
  static const Color _red = Color(0xFFFF5370);

  final TextEditingController _acct = TextEditingController();
  final MastodonClient _client = MastodonClient();
  MastodonLink? _link;
  bool _loading = true;
  bool _busy = false;
  String? _msg;
  bool _msgOk = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _acct.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final link = await MastodonLinkStore.load();
    if (!mounted) return;
    setState(() {
      _link = link;
      if (link != null) _acct.text = link.acct.full;
      _loading = false;
    });
  }

  void _say(String msg, bool ok) {
    if (!mounted) return;
    setState(() {
      _msg = msg;
      _msgOk = ok;
    });
  }

  Future<void> _verify() async {
    final code = widget.verifyCode;
    if (code == null) {
      _say('Your key on this app loads at startup - reopen Settings once it has.', false);
      return;
    }
    final acct = parseMastodonAcct(_acct.text);
    if (acct == null) {
      _say('That does not look like a Mastodon address - use @you@mastodon.social (or your own instance).', false);
      return;
    }
    setState(() => _busy = true);
    try {
      final account = await _client.lookupAccount(acct);
      if (!mastodonAccountClaimsCode(account, code)) {
        _say('The code is not in that account\'s bio or profile fields yet. Add it on Mastodon, save, then verify again.', false);
        return;
      }
      final link = MastodonLink(acct, account['id'] as String);
      await MastodonLinkStore.save(link);
      if (mounted) setState(() => _link = link);
      _say('Linked ${acct.full}. Its public posts can now be imported.', true);
    } on MastodonImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong checking that account. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final link = _link;
    if (link == null) return;
    setState(() => _busy = true);
    try {
      final statuses =
          await _client.recentStatuses(link.acct, link.accountId);
      final already =
          importedMastodonStatusIds(await widget.existingPayloads());
      // The API answers newest first; appending oldest first keeps the
      // imported run in its original order in the log and the feed.
      final fresh = statuses
          .where((s) => !already.contains(s.id))
          .toList()
          .reversed
          .toList();
      if (fresh.isEmpty) {
        _say('Nothing new: the recent public posts from ${link.acct.full} are already in KickBack.', true);
        return;
      }
      final payloads =
          fresh.map((s) => mastodonImportPayload(s, link.acct)).toList();
      final err = await widget.onImport(payloads);
      if (err != null) {
        _say(err, false);
        return;
      }
      _say('Imported ${payloads.length} post${payloads.length == 1 ? '' : 's'} from ${link.acct.full} - signed by your key here and marked as Mastodon imports.', true);
    } on MastodonImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong during the import. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unlink() async {
    await MastodonLinkStore.clear();
    if (!mounted) return;
    setState(() {
      _link = null;
      _msg = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration deco(String label, {String? hint}) => InputDecoration(
          labelText: label,
          hintText: hint,
          filled: true,
          fillColor: const Color(0xFF2C2C2C),
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Mastodon',
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Colors.white)),
        const SizedBox(height: 4),
        const Text(
          'Bring your public Mastodon posts into KickBack. They land in your log signed by your key here, marked with where they came from. Only posts - no boosts, no replies.',
          style: TextStyle(color: Colors.grey, fontSize: 12),
        ),
        const SizedBox(height: 10),
        if (_loading)
          const Text('Loading…',
              style: TextStyle(color: Colors.grey, fontSize: 12))
        else if (_link == null) ...[
          TextField(
            controller: _acct,
            autocorrect: false,
            enableSuggestions: false,
            decoration:
                deco('Mastodon account', hint: '@you@mastodon.social'),
          ),
          const SizedBox(height: 10),
          const Text(
            'Prove it is yours: put this code in your Mastodon bio (Profile > Appearance) or a profile field, save, then tap Verify. The code is public - it links the accounts, it is not a password.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  widget.verifyCode ?? '…',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontFamily: 'monospace'),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 18),
                onPressed: widget.verifyCode == null
                    ? null
                    : () => Clipboard.setData(
                        ClipboardData(text: widget.verifyCode!)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: _busy ? null : _verify,
              child: Text(_busy ? 'Checking…' : 'Verify and link'),
            ),
          ),
        ] else ...[
          Text(
            'Linked: ${_link!.acct.full}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              OutlinedButton(
                onPressed: _busy ? null : _import,
                child: Text(_busy ? 'Working…' : 'Import recent posts'),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _busy ? null : _unlink,
                child: const Text('Unlink'),
              ),
            ],
          ),
        ],
        if (_msg != null) ...[
          const SizedBox(height: 8),
          Text(_msg!,
              style: TextStyle(
                  color: _msgOk ? Colors.greenAccent : _red, fontSize: 12)),
        ],
      ],
    );
  }
}

class _BlueskyImportSection extends StatefulWidget {
  /// This identity's public verify code, or null while the identity loads.
  final String? verifyCode;

  /// Payloads of the posts already in the local log, for dedupe.
  final Future<List<Map<String, dynamic>>> Function() existingPayloads;

  /// Signs, stores and syncs the imported payloads; returns an error
  /// string, or null on success.
  final Future<String?> Function(List<Map<String, dynamic>> payloads)
      onImport;

  const _BlueskyImportSection({
    required this.verifyCode,
    required this.existingPayloads,
    required this.onImport,
  });

  @override
  State<_BlueskyImportSection> createState() => _BlueskyImportSectionState();
}

class _BlueskyImportSectionState extends State<_BlueskyImportSection> {
  static const Color _red = Color(0xFFFF5370);

  final TextEditingController _handle = TextEditingController();
  final BlueskyClient _client = BlueskyClient();
  BlueskyLink? _link;
  bool _loading = true;
  bool _busy = false;
  String? _msg;
  bool _msgOk = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _handle.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final link = await BlueskyLinkStore.load();
    if (!mounted) return;
    setState(() {
      _link = link;
      if (link != null) _handle.text = link.handle.handle;
      _loading = false;
    });
  }

  void _say(String msg, bool ok) {
    if (!mounted) return;
    setState(() {
      _msg = msg;
      _msgOk = ok;
    });
  }

  Future<void> _verify() async {
    final code = widget.verifyCode;
    if (code == null) {
      _say('Your key on this app loads at startup - reopen Settings once it has.', false);
      return;
    }
    final handle = parseBlueskyHandle(_handle.text);
    if (handle == null) {
      _say('That does not look like a Bluesky handle - use you.bsky.social (or your own domain).', false);
      return;
    }
    setState(() => _busy = true);
    try {
      final did = await _client.resolveHandle(handle);
      final profile = await _client.lookupProfile(handle);
      if (!blueskyProfileClaimsCode(profile, code)) {
        _say('The code is not in that account\'s bio yet. Add it on Bluesky, save, then verify again.', false);
        return;
      }
      final link = BlueskyLink(handle, did);
      await BlueskyLinkStore.save(link);
      if (mounted) setState(() => _link = link);
      _say('Linked ${handle.full}. Its public posts can now be imported.', true);
    } on BlueskyImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong checking that account. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final link = _link;
    if (link == null) return;
    setState(() => _busy = true);
    try {
      final posts =
          await _client.recentPosts(link.did, link.handle.handle);
      final already =
          importedBlueskyPostUris(await widget.existingPayloads());
      // The API answers newest first; appending oldest first keeps the
      // imported run in its original order in the log and the feed.
      final fresh = posts
          .where((p) => !already.contains(p.uri))
          .toList()
          .reversed
          .toList();
      if (fresh.isEmpty) {
        _say('Nothing new: the recent public posts from ${link.handle.full} are already in KickBack.', true);
        return;
      }
      final payloads =
          fresh.map((p) => blueskyImportPayload(p, link.handle)).toList();
      final err = await widget.onImport(payloads);
      if (err != null) {
        _say(err, false);
        return;
      }
      _say('Imported ${payloads.length} post${payloads.length == 1 ? '' : 's'} from ${link.handle.full} - signed by your key here and marked as Bluesky imports.', true);
    } on BlueskyImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong during the import. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unlink() async {
    await BlueskyLinkStore.clear();
    if (!mounted) return;
    setState(() {
      _link = null;
      _msg = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration deco(String label, {String? hint}) => InputDecoration(
          labelText: label,
          hintText: hint,
          filled: true,
          fillColor: const Color(0xFF2C2C2C),
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Bluesky',
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Colors.white)),
        const SizedBox(height: 4),
        const Text(
          'Bring your public Bluesky posts into KickBack. They land in your log signed by your key here, marked with where they came from. Only posts - no reposts, no replies.',
          style: TextStyle(color: Colors.grey, fontSize: 12),
        ),
        const SizedBox(height: 10),
        if (_loading)
          const Text('Loading…',
              style: TextStyle(color: Colors.grey, fontSize: 12))
        else if (_link == null) ...[
          TextField(
            controller: _handle,
            autocorrect: false,
            enableSuggestions: false,
            decoration: deco('Bluesky handle', hint: 'you.bsky.social'),
          ),
          const SizedBox(height: 10),
          const Text(
            'Prove it is yours: put this code in your Bluesky bio (Edit profile > Bio), save, then tap Verify. The code is public - it links the accounts, it is not a password.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  widget.verifyCode ?? '…',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontFamily: 'monospace'),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 18),
                onPressed: widget.verifyCode == null
                    ? null
                    : () => Clipboard.setData(
                        ClipboardData(text: widget.verifyCode!)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: _busy ? null : _verify,
              child: Text(_busy ? 'Checking…' : 'Verify and link'),
            ),
          ),
        ] else ...[
          Text(
            'Linked: ${_link!.handle.full}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              OutlinedButton(
                onPressed: _busy ? null : _import,
                child: Text(_busy ? 'Working…' : 'Import recent posts'),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _busy ? null : _unlink,
                child: const Text('Unlink'),
              ),
            ],
          ),
        ],
        if (_msg != null) ...[
          const SizedBox(height: 8),
          Text(_msg!,
              style: TextStyle(
                  color: _msgOk ? Colors.greenAccent : _red, fontSize: 12)),
        ],
      ],
    );
  }
}

class _PeerTubeImportSection extends StatefulWidget {
  /// This identity's public verify code, or null while the identity loads.
  final String? verifyCode;

  /// Payloads of the posts already in the local log, for dedupe.
  final Future<List<Map<String, dynamic>>> Function() existingPayloads;

  /// Signs, stores and syncs the imported payloads; returns an error
  /// string, or null on success.
  final Future<String?> Function(List<Map<String, dynamic>> payloads)
      onImport;

  const _PeerTubeImportSection({
    required this.verifyCode,
    required this.existingPayloads,
    required this.onImport,
  });

  @override
  State<_PeerTubeImportSection> createState() => _PeerTubeImportSectionState();
}

class _PeerTubeImportSectionState extends State<_PeerTubeImportSection> {
  static const Color _red = Color(0xFFFF5370);

  final TextEditingController _account = TextEditingController();
  final PeerTubeClient _client = PeerTubeClient();
  PeerTubeLink? _link;
  bool _loading = true;
  bool _busy = false;
  String? _msg;
  bool _msgOk = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _account.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final link = await PeerTubeLinkStore.load();
    if (!mounted) return;
    setState(() {
      _link = link;
      if (link != null) _account.text = link.account.full;
      _loading = false;
    });
  }

  void _say(String msg, bool ok) {
    if (!mounted) return;
    setState(() {
      _msg = msg;
      _msgOk = ok;
    });
  }

  Future<void> _verify() async {
    final code = widget.verifyCode;
    if (code == null) {
      _say('Your key on this app loads at startup - reopen Settings once it has.', false);
      return;
    }
    final acct = parsePeerTubeAccount(_account.text);
    if (acct == null) {
      _say('That does not look like a PeerTube account - use you@instance (your account address, with the instance that hosts it).', false);
      return;
    }
    setState(() => _busy = true);
    try {
      final account = await _client.lookupAccount(acct);
      var claimed = peertubeAccountClaimsCode(account, const [], code);
      if (!claimed) {
        final channels = await _client.listChannels(acct);
        claimed = peertubeAccountClaimsCode(account, channels, code);
      }
      if (!claimed) {
        _say('The code is not in that account\'s or its channels\' descriptions yet. Add it on PeerTube, save, then verify again.', false);
        return;
      }
      final link = PeerTubeLink(acct);
      await PeerTubeLinkStore.save(link);
      if (mounted) setState(() => _link = link);
      _say('Linked ${acct.full}. Its public videos can now be imported.', true);
    } on PeerTubeImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong checking that account. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final link = _link;
    if (link == null) return;
    setState(() => _busy = true);
    try {
      final videos = await _client.recentVideos(link.account);
      final already =
          importedPeerTubeVideoUuids(await widget.existingPayloads());
      // The API answers newest first; appending oldest first keeps the
      // imported run in its original order in the log and the feed.
      final fresh = videos
          .where((v) => !already.contains(v.uuid))
          .toList()
          .reversed
          .toList();
      if (fresh.isEmpty) {
        _say('Nothing new: the recent public videos from ${link.account.full} are already in KickBack.', true);
        return;
      }
      final payloads =
          fresh.map((v) => peertubeImportPayload(v, link.account)).toList();
      final err = await widget.onImport(payloads);
      if (err != null) {
        _say(err, false);
        return;
      }
      _say('Imported ${payloads.length} video${payloads.length == 1 ? '' : 's'} from ${link.account.full} - signed by your key here and marked as PeerTube imports.', true);
    } on PeerTubeImportException catch (e) {
      _say(e.message, false);
    } catch (_) {
      _say('Something went wrong during the import. Try again.', false);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unlink() async {
    await PeerTubeLinkStore.clear();
    if (!mounted) return;
    setState(() {
      _link = null;
      _msg = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration deco(String label, {String? hint}) => InputDecoration(
          labelText: label,
          hintText: hint,
          filled: true,
          fillColor: const Color(0xFF2C2C2C),
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('PeerTube',
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Colors.white)),
        const SizedBox(height: 4),
        const Text(
          'Bring your public PeerTube videos into KickBack. They land in your log signed by your key here, marked with where they came from. Only public videos from your account.',
          style: TextStyle(color: Colors.grey, fontSize: 12),
        ),
        const SizedBox(height: 10),
        if (_loading)
          const Text('Loading…',
              style: TextStyle(color: Colors.grey, fontSize: 12))
        else if (_link == null) ...[
          TextField(
            controller: _account,
            autocorrect: false,
            enableSuggestions: false,
            decoration: deco('PeerTube account', hint: 'you@instance'),
          ),
          const SizedBox(height: 10),
          const Text(
            'Prove it is yours: put this code in your PeerTube account or channel description (Edit profile > About, or your channel > Description), save, then tap Verify. The code is public - it links the accounts, it is not a password.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  widget.verifyCode ?? '…',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontFamily: 'monospace'),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.copy, size: 18),
                onPressed: widget.verifyCode == null
                    ? null
                    : () => Clipboard.setData(
                        ClipboardData(text: widget.verifyCode!)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              onPressed: _busy ? null : _verify,
              child: Text(_busy ? 'Checking…' : 'Verify and link'),
            ),
          ),
        ] else ...[
          Text(
            'Linked: ${_link!.account.full}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              OutlinedButton(
                onPressed: _busy ? null : _import,
                child: Text(_busy ? 'Working…' : 'Import recent videos'),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _busy ? null : _unlink,
                child: const Text('Unlink'),
              ),
            ],
          ),
        ],
        if (_msg != null) ...[
          const SizedBox(height: 8),
          Text(_msg!,
              style: TextStyle(
                  color: _msgOk ? Colors.greenAccent : _red, fontSize: 12)),
        ],
      ],
    );
  }
}
