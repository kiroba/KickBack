import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';

import 'kickback_pin_lock.dart';
import 'kickback_platform.dart';

/// ============================================================================
/// KICKBACK APP LOCK (fingerprint / face / device PIN / Windows Hello / app PIN)
/// ============================================================================
/// What this really does:
/// - Asks Android (BiometricPrompt via local_auth) for the owner's fingerprint,
///   face, or device PIN/pattern/password before the app UI is shown, and again
///   before a post is signed if the last unlock is older than [signGrace].
/// - On desktop it asks Windows Hello first (local_auth_windows), with an
///   app PIN fallback (kickback_pin_lock.dart) under one security rule:
///   unauthenticated PIN setup must never unlock an existing lock. If Hello
///   is supported and a PIN is set, PIN entry is offered when Hello is
///   cancelled or fails. If Hello is supported and NO PIN is set, the
///   locked screen offers Hello only — anyone at the PC could otherwise
///   cancel/fail Hello, set their own PIN, and walk in; a fallback PIN can
///   be set after unlocking once with Hello. PIN setup from the locked
///   screen is offered only when Hello is genuinely unavailable (probe says
///   unsupported, or authenticate threw NotAvailable / PasscodeNotSet /
///   NotEnrolled / MissingPlugin), so the desktop build still never seals
///   itself behind a Hello prompt that cannot complete (the Nov 22, 2026
///   "Not unlocked" trap). See decidePinAccess in kickback_pin_lock.dart.
/// - It is an APP-LEVEL GATE. The identity key is not cryptographically bound
///   to the biometric, Hello, or the app PIN: the seed sits in
///   flutter_secure_storage (Android Keystore-encrypted on Android,
///   Windows-protected storage on desktop), and that storage does not require
///   user authentication to use. So this stops someone who picks up an
///   unlocked phone or sits down at an unlocked PC from opening KickBack or
///   posting as you; it does not stop a rooted device or an attacker with
///   code execution inside the app from reading the key.
/// - If the phone has no screen lock and no enrolled biometrics, there is
///   nothing for Android to check. The app then opens in "unprotected" mode
///   and says so on screen rather than pretending to be locked. On a desktop
///   with no Windows Hello, first run offers setting an app PIN instead, with
///   an honest "Continue without a PIN" that keeps the unprotected banner.
/// ============================================================================

enum LockState { checking, locked, unlocked, unprotected, pinSetup }

class AuthOutcome {
  final bool ok;
  final String? message;
  const AuthOutcome(this.ok, [this.message]);
}

class AppLock {
  AppLock._();

  static final LocalAuthentication _auth = LocalAuthentication();

  /// Desktop app PIN fallback. Only used when [kickbackIsDesktop]; the
  /// Android biometric flow is unchanged.
  static final KickBackPinLock pinLock =
      KickBackPinLock(const SecurePinStorage());

  /// Lets [ensureRecentUnlock] show the PIN dialog from its context-free
  /// call sites in main.dart (signing a post, updating friends). Wired into
  /// MaterialApp.navigatorKey there.
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  static DateTime? _lastUnlock;
  static bool _unprotected = false;
  static bool _helloSupported = false;
  static bool _pinSet = false;
  static bool _pinDeclined = false;

  /// How long an unlock also covers signing a post without asking again.
  static const Duration signGrace = Duration(minutes: 2);

  /// How long the app may sit in the background before it locks again.
  static const Duration backgroundGrace = Duration(seconds: 30);

  /// True when there is nothing to authenticate with (no screen lock /
  /// biometrics, and on desktop no Windows Hello and no app PIN, or the user
  /// chose to continue without one). Set by [probe].
  static bool get unprotected => _unprotected;

  /// Desktop: Windows Hello can prompt on this PC (per [probe]).
  static bool get helloSupported => _helloSupported;

  /// Desktop: an app PIN has been set (per [probe] / [setPin]).
  static bool get pinSet => _pinSet;

  /// Plain copy for the Hello-supported-but-no-PIN case: there is no PIN
  /// form to point at, and setup is deliberately not offered on the locked
  /// screen (see the security rule in the file header).
  static const String helloOnlyHint =
      'Check your Hello PIN in Windows Settings > Accounts > Sign-in options. '
      'You can set an app PIN as a fallback after unlocking once with Hello.';

  /// Desktop first run with no Hello, no PIN, and no earlier "continue
  /// without" choice: offer PIN setup instead of silently unprotected.
  static bool get needsPinSetupOffer =>
      kickbackIsDesktop &&
      !_pinDeclined &&
      decidePinAccess(
            helloSupported: _helloSupported,
            pinSet: _pinSet,
            inUnlockedSession: false,
          ) ==
          PinAccess.pinSetup;

  /// Works out whether the device can authenticate the owner at all.
  /// isDeviceSupported() is true when there is biometric hardware or a secure
  /// lock screen (PIN/pattern/password; Windows Hello on desktop). On
  /// desktop an app PIN also counts as lockable.
  static Future<bool> probe() async {
    var supported = false;
    try {
      supported = await _auth.isDeviceSupported();
    } on PlatformException {
      supported = false;
    } on MissingPluginException {
      supported = false;
    }
    _helloSupported = supported;
    if (kickbackIsDesktop) {
      _pinSet = await pinLock.hasPin();
      _pinDeclined = await pinLock.pinDeclined();
      _unprotected = !supported && !_pinSet;
    } else {
      _unprotected = !supported;
    }
    return !_unprotected;
  }

  static void lock() => _lastUnlock = null;

  static bool unlockedWithin(Duration d) =>
      _lastUnlock != null && DateTime.now().difference(_lastUnlock!) < d;

  static void _markUnlocked() {
    _lastUnlock = DateTime.now();
    _unprotected = false;
  }

  /// Sets the desktop app PIN (see kickback_pin_lock.dart for storage and
  /// honest limits) and counts it as an unlock, so [signGrace] applies the
  /// same as after a Hello/biometric unlock.
  static Future<void> setPin(String pin) async {
    await pinLock.setPin(pin);
    _pinSet = true;
    _pinDeclined = false;
    _markUnlocked();
  }

  /// Records the desktop "Continue without a PIN" choice. The app stays in
  /// honest unprotected-banner mode; the banner still offers setting a PIN.
  static Future<void> declinePin() async {
    await pinLock.setPinDeclined(true);
    _pinDeclined = true;
    _unprotected = true;
  }

  /// Verifies a desktop app PIN. Success marks the same [_lastUnlock]
  /// timestamp a Hello/biometric unlock would, so [ensureRecentUnlock] and
  /// [signGrace] behave identically whichever path unlocked.
  static Future<PinVerifyResult> unlockWithPin(String pin) async {
    final result = await pinLock.verify(pin);
    if (result.ok) _markUnlocked();
    return result;
  }

  /// Shows the system prompt. Biometrics first; Android offers the device
  /// PIN/pattern/password as the fallback (biometricOnly: false). On desktop
  /// this is the Windows Hello prompt; every failure returns a plain
  /// explanation, and PIN entry/setup is offered only where
  /// [decidePinAccess] allows it — never a bare "Not unlocked", and never
  /// unauthenticated PIN setup past a supported Hello lock.
  static Future<AuthOutcome> authenticate(String reason) async {
    if (_unprotected) return const AuthOutcome(true);
    if (kickbackIsDesktop && !_helloSupported) {
      // No Hello to prompt with. If a PIN exists that is the unlock path;
      // if none exists the lock screen offers setting one. Either way do
      // not call the plugin and do not silently let the user in.
      return AuthOutcome(
        false,
        _pinSet
            ? 'Windows Hello is not set up on this PC. Use your app PIN.'
            : 'Windows Hello is not set up on this PC. Set an app PIN to lock KickBack, or set up Hello in Windows Settings > Accounts > Sign-in options.',
      );
    }
    try {
      final ok = await _auth.authenticate(
        localizedReason: reason,
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
          useErrorDialogs: true,
          sensitiveTransaction: true,
        ),
      );
      if (ok) _markUnlocked();
      if (ok) return const AuthOutcome(true);
      return AuthOutcome(
        false,
        kickbackIsDesktop
            ? (_pinSet
                ? 'Windows Hello didn\'t unlock (cancelled, or Hello is not set up on this PC). Use your app PIN below, or try Hello again.'
                : 'Windows Hello didn\'t unlock. Try Hello again. $helloOnlyHint')
            : 'Not unlocked',
      );
    } on PlatformException catch (e) {
      switch (e.code) {
        case 'NotAvailable':
        case 'PasscodeNotSet':
        case 'NotEnrolled':
          if (kickbackIsDesktop) {
            // Hello cannot check anything here. The PIN path (entry, or
            // setting one on the spot) is the way in — never trap, and
            // never silently drop to unprotected once a lock was expected.
            _helloSupported = false;
            return AuthOutcome(
              false,
              _pinSet
                  ? 'Windows Hello is not available on this PC (${e.code}). Use your app PIN.'
                  : 'Windows Hello is not set up on this PC (${e.code}). Set an app PIN below to lock KickBack, or set up Hello in Windows Settings > Accounts > Sign-in options.',
            );
          }
          // Nothing to check against. Re-probe: if the device really has no
          // lock at all, fall back to unprotected mode instead of trapping the user.
          final hasLock = await probe();
          if (!hasLock) return const AuthOutcome(true);
          return AuthOutcome(false,
              'Set up a fingerprint, face or screen lock in Android Settings (${e.code}).');
        case 'LockedOut':
          return AuthOutcome(
            false,
            kickbackIsDesktop
                ? (_pinSet
                    ? 'Windows Hello is locked out after too many attempts. Use your app PIN, or wait and try Hello again.'
                    : 'Windows Hello is locked out after too many attempts. Wait, then try Hello again. $helloOnlyHint')
                : 'Too many attempts. Wait 30 seconds and try again.',
          );
        case 'PermanentlyLockedOut':
          return AuthOutcome(
            false,
            kickbackIsDesktop
                ? (_pinSet
                    ? 'Windows Hello is locked. Use your app PIN, or unlock Windows with your Hello PIN first.'
                    : 'Windows Hello is locked. Unlock Windows with your Hello PIN first, then try again. $helloOnlyHint')
                : 'Biometrics locked. Unlock the phone with your PIN first, then try again.',
          );
        default:
          return AuthOutcome(
            false,
            kickbackIsDesktop
                ? (_pinSet
                    ? 'Windows Hello couldn\'t unlock (${e.message ?? e.code}). Use your app PIN below, or try Hello again.'
                    : 'Windows Hello couldn\'t unlock (${e.message ?? e.code}). Try Hello again. $helloOnlyHint')
                : e.message ?? e.code,
          );
      }
    } on MissingPluginException {
      if (kickbackIsDesktop) {
        _helloSupported = false;
        return AuthOutcome(
          false,
          _pinSet
              ? 'Windows Hello is not available in this build. Use your app PIN.'
              : 'Windows Hello is not available in this build. Set an app PIN below to lock KickBack.',
        );
      }
      // No local_auth implementation on this platform: don't trap the user.
      _unprotected = true;
      return const AuthOutcome(true);
    }
  }

  /// Used right before signing: passes if the user unlocked recently,
  /// otherwise prompts again. On desktop, if Hello fails the app PIN dialog
  /// is shown through [navigatorKey] (the main.dart call sites have no UI
  /// context to pass), including setting a PIN on the spot if none exists —
  /// the user is already inside an unlocked session at that point.
  static Future<AuthOutcome> ensureRecentUnlock(String reason) async {
    if (_unprotected || unlockedWithin(signGrace)) {
      return const AuthOutcome(true);
    }
    final result = await authenticate(reason);
    if (result.ok || !kickbackIsDesktop) return result;
    final context = navigatorKey.currentContext;
    if (context == null || !context.mounted) {
      return AuthOutcome(
        false,
        _pinSet
            ? '${result.message ?? 'Windows Hello didn\'t unlock.'} Lock and reopen KickBack to use your app PIN, then try again.'
            : result.message ?? 'Windows Hello didn\'t unlock.',
      );
    }
    final pinOk = await showDialog<bool>(
      context: context,
      builder: (_) => const _PinUnlockDialog(),
    );
    if (pinOk == true) return const AuthOutcome(true);
    return AuthOutcome(
      false,
      _pinSet
          ? 'Not unlocked. Try again and use your app PIN if Hello keeps failing.'
          : 'Not unlocked. Set an app PIN when prompted if Hello keeps failing.',
    );
  }
}

String _pinFailureMessage(PinVerifyResult result) {
  switch (result.status) {
    case PinVerifyStatus.ok:
      return '';
    case PinVerifyStatus.invalidFormat:
      return 'PIN must be ${KickBackPinLock.minPinLength}-${KickBackPinLock.maxPinLength} digits.';
    case PinVerifyStatus.noPinSet:
      return 'No app PIN is set yet. Set one below.';
    case PinVerifyStatus.lockedOut:
      return 'Too many wrong PINs. Try again in ${result.lockoutRemaining.inSeconds + 1} seconds.';
    case PinVerifyStatus.wrong:
      if (result.lockoutRemaining > Duration.zero) {
        return 'Wrong PIN. PIN entry is locked for ${result.lockoutRemaining.inSeconds} seconds.';
      }
      final left =
          KickBackPinLock.failuresBeforeLockout - result.failedAttempts;
      return left > 0
          ? 'Wrong PIN. $left ${left == 1 ? 'try' : 'tries'} left before a lockout.'
          : 'Wrong PIN.';
  }
}

/// PIN entry / PIN setup form, shared by the lock screen and the signing
/// dialog. When no PIN is set yet it collects enter + confirm and sets one;
/// otherwise it verifies. Calls [onUnlocked] after a successful set/verify.
class _PinForm extends StatefulWidget {
  final VoidCallback onUnlocked;
  const _PinForm({required this.onUnlocked});

  @override
  State<_PinForm> createState() => _PinFormState();
}

class _PinFormState extends State<_PinForm> {
  final TextEditingController _pin = TextEditingController();
  final TextEditingController _confirm = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _pin.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!AppLock.pinSet) {
        if (!KickBackPinLock.isValidPinFormat(_pin.text)) {
          setState(() => _error =
              'PIN must be ${KickBackPinLock.minPinLength}-${KickBackPinLock.maxPinLength} digits.');
          return;
        }
        if (_pin.text != _confirm.text) {
          setState(
              () => _error = 'PINs don\'t match. Enter the same PIN twice.');
          return;
        }
        await AppLock.setPin(_pin.text);
      } else {
        final result = await AppLock.unlockWithPin(_pin.text);
        if (!result.ok) {
          setState(() => _error = _pinFailureMessage(result));
          return;
        }
      }
      if (mounted) widget.onUnlocked();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(TextEditingController controller, String label) {
    return TextField(
      controller: controller,
      obscureText: true,
      keyboardType: TextInputType.number,
      maxLength: KickBackPinLock.maxPinLength,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: const TextStyle(color: Colors.grey),
        counterText: '',
        enabledBorder: const OutlineInputBorder(
          borderSide: BorderSide(color: Colors.grey),
        ),
        focusedBorder: const OutlineInputBorder(
          borderSide: BorderSide(color: Color(0xFFBB86FC)),
        ),
      ),
      onSubmitted: (_) => _submit(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settingUp = !AppLock.pinSet;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _field(
          _pin,
          settingUp
              ? 'Set an app PIN (${KickBackPinLock.minPinLength}-${KickBackPinLock.maxPinLength} digits)'
              : 'App PIN',
        ),
        if (settingUp) ...[
          const SizedBox(height: 12),
          _field(_confirm, 'Confirm app PIN'),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 13),
          ),
        ],
        const SizedBox(height: 16),
        ElevatedButton.icon(
          onPressed: _busy ? null : _submit,
          icon: const Icon(Icons.lock_open),
          label: Text(settingUp ? 'Set PIN and unlock' : 'Unlock with PIN'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF6200EE),
            foregroundColor: Colors.white,
          ),
        ),
      ],
    );
  }
}

/// Signing-time PIN dialog (desktop, Hello failed). Pops true on unlock.
/// This runs inside an already-unlocked session, so PIN setup is allowed
/// here even when Hello is supported (decidePinAccess with
/// inUnlockedSession: true) — unlike the locked screen.
class _PinUnlockDialog extends StatelessWidget {
  const _PinUnlockDialog();

  @override
  Widget build(BuildContext context) {
    final access = decidePinAccess(
      helloSupported: AppLock.helloSupported,
      pinSet: AppLock.pinSet,
      inUnlockedSession: true,
    );
    return AlertDialog(
      backgroundColor: const Color(0xFF1E1E1E),
      title: Text(
        access == PinAccess.pinEntry ? 'Use your app PIN' : 'Set an app PIN',
        style: const TextStyle(color: Colors.white),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Windows Hello didn\'t unlock. Your app PIN confirms it\'s you for signing, same as Hello would.',
              style: TextStyle(color: Colors.grey, fontSize: 13),
            ),
            const SizedBox(height: 16),
            _PinForm(onUnlocked: () => Navigator.of(context).pop(true)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// Shows [child] only after the owner unlocks. Locks again after the app has
/// been in the background longer than [AppLock.backgroundGrace].
class KickBackLockGate extends StatefulWidget {
  final Widget child;
  const KickBackLockGate({super.key, required this.child});

  @override
  State<KickBackLockGate> createState() => _KickBackLockGateState();
}

class _KickBackLockGateState extends State<KickBackLockGate>
    with WidgetsBindingObserver {
  LockState _state = LockState.checking;
  String? _message;
  bool _prompting = false;
  bool _showPinForm = false;
  DateTime? _backgroundedAt;

  /// Which PIN UI the locked screen may offer right now. Recomputed on
  /// every build / unlock attempt because authenticate() can flip
  /// helloSupported to false (Hello genuinely unavailable), which is the
  /// only locked-screen case where PIN setup becomes allowed.
  PinAccess get _pinAccess => decidePinAccess(
        helloSupported: AppLock.helloSupported,
        pinSet: AppLock.pinSet,
        inUnlockedSession: false,
      );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (_prompting) return; // the system prompt itself pauses the activity
    if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden) {
      _backgroundedAt ??= DateTime.now();
    } else if (s == AppLifecycleState.resumed) {
      final away = _backgroundedAt;
      _backgroundedAt = null;
      if (_state == LockState.unlocked &&
          away != null &&
          DateTime.now().difference(away) > AppLock.backgroundGrace) {
        AppLock.lock();
        setState(() {
          _state = LockState.locked;
          _showPinForm = kickbackIsDesktop &&
              !AppLock.helloSupported &&
              _pinAccess != PinAccess.helloOnly;
        });
        if (!kickbackIsDesktop || AppLock.helloSupported) _unlock();
      }
    }
  }

  Future<void> _start() async {
    final canLock = await AppLock.probe();
    if (!mounted) return;
    if (AppLock.needsPinSetupOffer) {
      // Desktop, no Hello, no PIN yet: offer PIN setup up front instead of
      // silently opening unprotected. "Continue without a PIN" is offered
      // on that screen and keeps the honest unprotected banner.
      setState(() => _state = LockState.pinSetup);
      return;
    }
    if (!canLock) {
      setState(() => _state = LockState.unprotected);
      return;
    }
    setState(() {
      _state = LockState.locked;
      // PIN-only desktop (no Hello): go straight to PIN entry instead of
      // firing a Hello prompt that cannot complete.
      _showPinForm = kickbackIsDesktop &&
          !AppLock.helloSupported &&
          _pinAccess != PinAccess.helloOnly;
    });
    if (!kickbackIsDesktop || AppLock.helloSupported) {
      await _unlock(); // Hello / biometric first when it can prompt.
    }
  }

  Future<void> _unlock() async {
    if (_prompting) return;
    _prompting = true;
    final r = await AppLock.authenticate('Unlock The KickBack');
    _prompting = false;
    if (!mounted) return;
    setState(() {
      if (r.ok) {
        _state =
            AppLock.unprotected ? LockState.unprotected : LockState.unlocked;
        _message = null;
        _showPinForm = false;
      } else {
        _state = LockState.locked;
        _message = r.message;
        // Desktop: a Hello failure surfaces the PIN path immediately where
        // the rule allows it — entry if a PIN is set, setup only if Hello
        // turned out genuinely unavailable. Hello supported + no PIN stays
        // helloOnly: no PIN form, or anyone could set their own PIN here
        // and bypass the lock.
        if (kickbackIsDesktop) {
          _showPinForm = _pinAccess != PinAccess.helloOnly;
        }
      }
    });
  }

  void _onPinUnlocked() {
    if (!mounted) return;
    setState(() {
      _state = LockState.unlocked;
      _message = null;
      _showPinForm = false;
    });
  }

  Future<void> _continueWithoutPin() async {
    await AppLock.declinePin();
    if (!mounted) return;
    setState(() => _state = LockState.unprotected);
  }

  @override
  Widget build(BuildContext context) {
    switch (_state) {
      case LockState.unlocked:
        return widget.child;
      case LockState.unprotected:
        return Column(children: [
          Material(
            color: const Color(0xFF5C3B00),
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(children: [
                  const Icon(Icons.lock_open,
                      size: 16, color: Color(0xFFFFC107)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      kickbackIsDesktop
                          ? 'Windows Hello is not set up and no app PIN is set, so KickBack can\'t be locked on this PC.'
                          : 'No screen lock or biometrics on this phone, so KickBack can\'t be locked. Add one in Android Settings.',
                      style: const TextStyle(
                          fontSize: 11, color: Color(0xFFFFE082)),
                    ),
                  ),
                  if (kickbackIsDesktop)
                    TextButton(
                      onPressed: () =>
                          setState(() => _state = LockState.pinSetup),
                      child: const Text('Set app PIN'),
                    ),
                ]),
              ),
            ),
          ),
          Expanded(
              child: MediaQuery.removePadding(
                  context: context, removeTop: true, child: widget.child)),
        ]);
      case LockState.pinSetup:
        return Scaffold(
          backgroundColor: const Color(0xFF121212),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.pin, size: 72, color: Color(0xFFBB86FC)),
                  const SizedBox(height: 16),
                  const Text('Lock KickBack on this PC',
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Colors.white)),
                  const SizedBox(height: 8),
                  const Text(
                    'Windows Hello is not set up on this PC. Set an app PIN so only you can open KickBack and sign posts here. It\'s an app-level lock — your key stays in Windows-protected storage either way.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.grey, fontSize: 13),
                  ),
                  const SizedBox(height: 20),
                  _PinForm(onUnlocked: _onPinUnlocked),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: _continueWithoutPin,
                    child: const Text('Continue without a PIN'),
                  ),
                ]),
              ),
            ),
          ),
        );
      case LockState.checking:
      case LockState.locked:
        return Scaffold(
          backgroundColor: const Color(0xFF121212),
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(
                    kickbackIsDesktop ? Icons.lock : Icons.fingerprint,
                    size: 72,
                    color: const Color(0xFFBB86FC),
                  ),
                  const SizedBox(height: 16),
                  const Text('The KickBack is locked',
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Colors.white)),
                  const SizedBox(height: 8),
                  Text(
                    _message ??
                        (kickbackIsDesktop
                            ? (_pinAccess == PinAccess.helloOnly
                                ? 'Use Windows Hello to open the app. ${AppLock.helloOnlyHint}'
                                : _pinAccess == PinAccess.pinEntry
                                    ? 'Use Windows Hello, or your app PIN, to open the app.'
                                    : 'Windows Hello is not set up on this PC. Set an app PIN below to lock KickBack.')
                            : 'Use your fingerprint, face or device PIN to open the app.'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.grey, fontSize: 13),
                  ),
                  const SizedBox(height: 20),
                  if (_state == LockState.locked) ...[
                    if (!kickbackIsDesktop || AppLock.helloSupported)
                      ElevatedButton.icon(
                        onPressed: _prompting ? null : _unlock,
                        icon: const Icon(Icons.lock_open),
                        label: Text(kickbackIsDesktop
                            ? 'Unlock with Windows Hello'
                            : 'Unlock'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF6200EE),
                          foregroundColor: Colors.white,
                        ),
                      ),
                    // helloOnly (Hello supported, no PIN set): no PIN form
                    // and no set-PIN button here — setup is available
                    // after unlocking once with Hello. The hint copy above
                    // (or in the failure message) says so plainly.
                    if (kickbackIsDesktop &&
                        !_showPinForm &&
                        _pinAccess != PinAccess.helloOnly) ...[
                      const SizedBox(height: 12),
                      TextButton(
                        onPressed: () => setState(() => _showPinForm = true),
                        child: Text(_pinAccess == PinAccess.pinEntry
                            ? 'Use app PIN instead'
                            : 'Set an app PIN instead'),
                      ),
                    ],
                    if (kickbackIsDesktop &&
                        _showPinForm &&
                        _pinAccess != PinAccess.helloOnly) ...[
                      const SizedBox(height: 20),
                      _PinForm(onUnlocked: _onPinUnlocked),
                    ],
                  ] else
                    const CircularProgressIndicator(color: Color(0xFFBB86FC)),
                ]),
              ),
            ),
          ),
        );
    }
  }
}
