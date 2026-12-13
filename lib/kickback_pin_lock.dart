import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// ============================================================================
/// KICKBACK APP PIN (desktop fallback for Windows Hello)
/// ============================================================================
/// What this really does:
/// - Lets a desktop user set a 4-8 digit app PIN as a fallback for Windows
///   Hello, so the desktop build can never seal itself behind a Hello
///   prompt that cannot complete.
/// - SECURITY RULE: unauthenticated PIN setup must never unlock an
///   existing lock. If Hello is supported and no PIN is set yet, the locked
///   screen offers Hello only — otherwise anyone at the unlocked PC could
///   cancel/fail Hello, set their own PIN, and walk in. PIN setup from the
///   locked screen is offered only when Hello is genuinely unavailable;
///   otherwise a PIN can be set from inside an unlocked session (after
///   unlocking once with Hello). See [decidePinAccess].
/// - Stores ONLY a salted, iterated SHA-256 hash of the PIN in
///   flutter_secure_storage (Windows-protected storage on desktop), in the
///   same style as the identity seed store (kickback_secure_identity.dart).
///   The PIN itself is never stored or logged.
/// - Rate-limits guessing: [failuresBeforeLockout] wrong PINs lock PIN entry
///   for 30 seconds, doubling per further failure up to 5 minutes. The
///   failure count and lockout deadline persist in secure storage, so
///   restarting the app does not reset them.
///
/// Honest limits:
/// - This is an APP-LEVEL GATE, same as the Hello/biometric prompt. The
///   identity seed sits in flutter_secure_storage and is NOT
///   cryptographically bound to the PIN: the PIN does not encrypt the seed.
///   It stops someone who sits down at an unlocked PC from opening KickBack
///   or posting as you; it does not stop an attacker with code execution
///   inside the app or access to the Windows user profile's protected
///   storage from reading the key. A 4-8 digit PIN is also a small secret —
///   the iterated hash and lockout slow guessing, they do not make a short
///   PIN strong against offline attack if the stored hash is extracted.
/// ============================================================================

/// Minimal key/value storage the PIN lock needs. Injectable so unit tests
/// can use an in-memory fake and never touch platform channels.
abstract class PinStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Production storage: flutter_secure_storage with default options, matching
/// SecureStorageSeedStore in kickback_secure_identity.dart.
class SecurePinStorage implements PinStorage {
  const SecurePinStorage();

  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

enum PinVerifyStatus { ok, wrong, lockedOut, noPinSet, invalidFormat }

class PinVerifyResult {
  final PinVerifyStatus status;

  /// Wrong attempts recorded so far (0 after a success).
  final int failedAttempts;

  /// How long PIN entry stays locked, when [status] is lockedOut or the
  /// wrong attempt just triggered a lockout.
  final Duration lockoutRemaining;

  const PinVerifyResult(
    this.status, {
    this.failedAttempts = 0,
    this.lockoutRemaining = Duration.zero,
  });

  bool get ok => status == PinVerifyStatus.ok;
}

/// What PIN UI may be offered in a given lock situation.
enum PinAccess {
  /// A PIN is already set: offer PIN entry (verification) as the fallback.
  pinEntry,

  /// No PIN is set and setting one now is safe: Hello is genuinely
  /// unavailable, or the user is already inside an unlocked session.
  pinSetup,

  /// Hello is supported and no PIN is set, on the locked screen: Hello
  /// unlock only. Offering PIN setup here would let anyone at the PC
  /// cancel/fail Hello, set their own PIN, and bypass the lock.
  helloOnly,
}

/// The one rule for which PIN UI is offered, shared by the lock gate and
/// the tests. Pure: no I/O, no platform state.
///
/// - PIN already set -> [PinAccess.pinEntry].
/// - No PIN, inside an unlocked session -> [PinAccess.pinSetup] (the user
///   has already authenticated, e.g. unlocked once with Hello).
/// - No PIN, locked screen, Hello genuinely unavailable ->
///   [PinAccess.pinSetup] (first run / no-Hello path; there is no existing
///   lock to bypass).
/// - No PIN, locked screen, Hello supported -> [PinAccess.helloOnly].
PinAccess decidePinAccess({
  required bool helloSupported,
  required bool pinSet,
  required bool inUnlockedSession,
}) {
  if (pinSet) return PinAccess.pinEntry;
  if (inUnlockedSession) return PinAccess.pinSetup;
  if (!helloSupported) return PinAccess.pinSetup;
  return PinAccess.helloOnly;
}

class KickBackPinLock {
  KickBackPinLock(
    this._storage, {
    DateTime Function()? clock,
    this.iterations = defaultIterations,
  }) : _clock = clock ?? DateTime.now;

  final PinStorage _storage;
  final DateTime Function() _clock;

  /// SHA-256 iterations for the stored hash. 20000 rounds of a tiny input
  /// costs a few tens of milliseconds in Dart — imperceptible at unlock,
  /// but it multiplies the cost of guessing every candidate PIN if the
  /// stored hash is ever extracted. (100k+ would start to feel laggy on
  /// low-end PCs for no proportional gain on a 4-8 digit secret; the
  /// lockout below is what throttles online guessing.)
  static const int defaultIterations = 20000;
  final int iterations;

  static const int minPinLength = 4;
  static const int maxPinLength = 8;

  /// Wrong PINs allowed before lockout starts.
  static const int failuresBeforeLockout = 5;
  static const Duration firstLockout = Duration(seconds: 30);
  static const Duration maxLockout = Duration(minutes: 5);

  static const String _hashKey = 'kickback_app_pin_hash_v1';
  static const String _failuresKey = 'kickback_app_pin_failures_v1';
  static const String _declinedKey = 'kickback_app_pin_declined_v1';

  static bool isValidPinFormat(String pin) =>
      pin.length >= minPinLength &&
      pin.length <= maxPinLength &&
      pin.codeUnits.every((c) => c >= 0x30 && c <= 0x39);

  /// Pure lockout schedule: no lockout below [failuresBeforeLockout], then
  /// 30s doubling per extra failure, capped at [maxLockout].
  static Duration lockoutForFailures(int failures) {
    if (failures < failuresBeforeLockout) return Duration.zero;
    final doublings = failures - failuresBeforeLockout;
    // Cap the shift so the arithmetic can never overflow on a huge count.
    final seconds = firstLockout.inSeconds << (doublings > 4 ? 4 : doublings);
    final capped =
        seconds > maxLockout.inSeconds ? maxLockout.inSeconds : seconds;
    return Duration(seconds: capped);
  }

  /// Iterated salted SHA-256: sha256(salt || pin), then repeatedly
  /// sha256(previous || salt). Pure and deterministic for a given salt.
  static List<int> hashPin(String pin, List<int> salt, int iterations) {
    var digest = sha256.convert([...salt, ...utf8.encode(pin)]).bytes;
    for (var i = 1; i < iterations; i++) {
      digest = sha256.convert([...digest, ...salt]).bytes;
    }
    return digest;
  }

  /// Constant-time byte comparison, so verify timing does not leak how
  /// much of a guessed hash matched.
  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  Future<bool> hasPin() async => await _storage.read(_hashKey) != null;

  /// True when the user explicitly chose "Continue without a PIN" on a PC
  /// with no Windows Hello, so we stop prompting on every launch. The
  /// unprotected banner still offers setting one later.
  Future<bool> pinDeclined() async => await _storage.read(_declinedKey) == '1';

  Future<void> setPinDeclined(bool declined) async {
    if (declined) {
      await _storage.write(_declinedKey, '1');
    } else {
      await _storage.delete(_declinedKey);
    }
  }

  /// Sets (or replaces) the app PIN. Throws [ArgumentError] on a PIN that
  /// is not 4-8 digits. Clears any failure/lockout state and the declined
  /// flag: a fresh PIN starts clean.
  Future<void> setPin(String pin) async {
    if (!isValidPinFormat(pin)) {
      throw ArgumentError('PIN must be $minPinLength-$maxPinLength digits.');
    }
    final random = Random.secure();
    final salt = List<int>.generate(16, (_) => random.nextInt(256));
    final hash = hashPin(pin, salt, iterations);
    // v1:<iterations>:<base64 salt>:<base64 hash> — never the PIN itself.
    await _storage.write(
      _hashKey,
      'v1:$iterations:${base64Encode(salt)}:${base64Encode(hash)}',
    );
    await _storage.delete(_failuresKey);
    await _storage.delete(_declinedKey);
  }

  Future<({int count, DateTime? lockedUntil})> _readFailures() async {
    final raw = await _storage.read(_failuresKey);
    if (raw == null) return (count: 0, lockedUntil: null);
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final ms = map['lockedUntilMs'] as int?;
      return (
        count: map['count'] as int? ?? 0,
        lockedUntil:
            ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms),
      );
    } catch (_) {
      // Corrupt failure state must not trap the user out of PIN entry.
      return (count: 0, lockedUntil: null);
    }
  }

  Future<void> _writeFailures(int count, DateTime? lockedUntil) async {
    await _storage.write(
      _failuresKey,
      jsonEncode({
        'count': count,
        'lockedUntilMs': lockedUntil?.millisecondsSinceEpoch,
      }),
    );
  }

  /// Checks [pin] against the stored hash, applying the lockout schedule.
  /// A correct PIN during an active lockout is still refused until the
  /// lockout expires; a success resets the failure count.
  Future<PinVerifyResult> verify(String pin) async {
    if (!isValidPinFormat(pin)) {
      return const PinVerifyResult(PinVerifyStatus.invalidFormat);
    }
    final stored = await _storage.read(_hashKey);
    if (stored == null) {
      return const PinVerifyResult(PinVerifyStatus.noPinSet);
    }
    final now = _clock();
    final failures = await _readFailures();
    final lockedUntil = failures.lockedUntil;
    if (lockedUntil != null && lockedUntil.isAfter(now)) {
      return PinVerifyResult(
        PinVerifyStatus.lockedOut,
        failedAttempts: failures.count,
        lockoutRemaining: lockedUntil.difference(now),
      );
    }

    final parts = stored.split(':');
    var matches = false;
    if (parts.length == 4 && parts[0] == 'v1') {
      final storedIterations = int.tryParse(parts[1]) ?? iterations;
      final salt = base64Decode(parts[2]);
      final expected = base64Decode(parts[3]);
      matches = constantTimeEquals(
        hashPin(pin, salt, storedIterations),
        expected,
      );
    }

    if (matches) {
      await _storage.delete(_failuresKey);
      return const PinVerifyResult(PinVerifyStatus.ok);
    }

    final count = failures.count + 1;
    final lockout = lockoutForFailures(count);
    await _writeFailures(
      count,
      lockout == Duration.zero ? null : now.add(lockout),
    );
    return PinVerifyResult(
      PinVerifyStatus.wrong,
      failedAttempts: count,
      lockoutRemaining: lockout,
    );
  }
}
