import 'package:flutter_test/flutter_test.dart';
import 'package:kickback/kickback_pin_lock.dart';

/// In-memory PinStorage fake: tests never touch platform channels.
class FakePinStorage implements PinStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  late FakePinStorage storage;
  late DateTime now;
  late KickBackPinLock pinLock;

  setUp(() {
    storage = FakePinStorage();
    now = DateTime(2026, 12, 13, 14, 30);
    // Low iteration count keeps the suite fast; production default is
    // KickBackPinLock.defaultIterations and is covered by format checks.
    pinLock = KickBackPinLock(storage, clock: () => now, iterations: 100);
  });

  group('decidePinAccess (unauthenticated setup must not bypass Hello)', () {
    test('supported Hello + no PIN + locked screen = helloOnly (bypass case)',
        () {
      expect(
        decidePinAccess(
            helloSupported: true, pinSet: false, inUnlockedSession: false),
        PinAccess.helloOnly,
      );
    });

    test('unsupported Hello + no PIN + locked screen = pinSetup', () {
      expect(
        decidePinAccess(
            helloSupported: false, pinSet: false, inUnlockedSession: false),
        PinAccess.pinSetup,
      );
    });

    test('supported Hello + PIN set + locked screen = pinEntry', () {
      expect(
        decidePinAccess(
            helloSupported: true, pinSet: true, inUnlockedSession: false),
        PinAccess.pinEntry,
      );
    });

    test('unlocked session + no PIN = pinSetup allowed', () {
      expect(
        decidePinAccess(
            helloSupported: true, pinSet: false, inUnlockedSession: true),
        PinAccess.pinSetup,
      );
      expect(
        decidePinAccess(
            helloSupported: false, pinSet: false, inUnlockedSession: true),
        PinAccess.pinSetup,
      );
    });

    test('PIN set always means entry, never setup', () {
      expect(
        decidePinAccess(
            helloSupported: false, pinSet: true, inUnlockedSession: false),
        PinAccess.pinEntry,
      );
      expect(
        decidePinAccess(
            helloSupported: true, pinSet: true, inUnlockedSession: true),
        PinAccess.pinEntry,
      );
    });
  });

  group('PIN format validation', () {
    test('accepts 4-8 digits', () {
      expect(KickBackPinLock.isValidPinFormat('1234'), isTrue);
      expect(KickBackPinLock.isValidPinFormat('12345678'), isTrue);
      expect(KickBackPinLock.isValidPinFormat('0000'), isTrue);
    });

    test('rejects short, long, and non-digit PINs', () {
      expect(KickBackPinLock.isValidPinFormat('123'), isFalse);
      expect(KickBackPinLock.isValidPinFormat('123456789'), isFalse);
      expect(KickBackPinLock.isValidPinFormat('12a4'), isFalse);
      expect(KickBackPinLock.isValidPinFormat(''), isFalse);
      expect(KickBackPinLock.isValidPinFormat(' 1234'), isFalse);
    });

    test('setPin throws on an invalid PIN and stores nothing', () async {
      await expectLater(pinLock.setPin('12'), throwsArgumentError);
      expect(await pinLock.hasPin(), isFalse);
    });
  });

  group('hash and verify', () {
    test('roundtrip: correct PIN verifies, wrong PIN is rejected', () async {
      await pinLock.setPin('4821');
      expect(await pinLock.hasPin(), isTrue);
      expect((await pinLock.verify('4821')).status, PinVerifyStatus.ok);
      expect((await pinLock.verify('4822')).status, PinVerifyStatus.wrong);
    });

    test('verify with no PIN set reports noPinSet', () async {
      expect((await pinLock.verify('4821')).status, PinVerifyStatus.noPinSet);
    });

    test('verify rejects malformed PINs without counting a failure', () async {
      await pinLock.setPin('4821');
      final result = await pinLock.verify('48');
      expect(result.status, PinVerifyStatus.invalidFormat);
      // A following correct PIN still works and no lockout was recorded.
      expect((await pinLock.verify('4821')).ok, isTrue);
    });

    test('same PIN stored twice gives different values (random salt)',
        () async {
      final other = FakePinStorage();
      final otherLock =
          KickBackPinLock(other, clock: () => now, iterations: 100);
      await pinLock.setPin('4821');
      await otherLock.setPin('4821');
      expect(storage.values.values.single,
          isNot(equals(other.values.values.single)));
      // Both still verify against their own stored hash.
      expect((await pinLock.verify('4821')).ok, isTrue);
      expect((await otherLock.verify('4821')).ok, isTrue);
    });

    test('stored value never contains the PIN', () async {
      await pinLock.setPin('4821');
      for (final value in storage.values.values) {
        expect(value.contains('4821'), isFalse);
      }
      // Stored shape is v1:<iterations>:<salt>:<hash>.
      final stored = storage.values.values.single;
      expect(stored.startsWith('v1:100:'), isTrue);
      expect(stored.split(':'), hasLength(4));
    });

    test('hashPin is deterministic per salt and differs across salts', () {
      final a = KickBackPinLock.hashPin('4821', [1, 2, 3], 100);
      final b = KickBackPinLock.hashPin('4821', [1, 2, 3], 100);
      final c = KickBackPinLock.hashPin('4821', [4, 5, 6], 100);
      expect(a, equals(b));
      expect(a, isNot(equals(c)));
      expect(KickBackPinLock.constantTimeEquals(a, b), isTrue);
      expect(KickBackPinLock.constantTimeEquals(a, c), isFalse);
      expect(KickBackPinLock.constantTimeEquals(a, [1, 2]), isFalse);
    });
  });

  group('lockout', () {
    test('schedule: none below 5, then 30s doubling capped at 5 minutes', () {
      expect(KickBackPinLock.lockoutForFailures(0), Duration.zero);
      expect(KickBackPinLock.lockoutForFailures(4), Duration.zero);
      expect(
          KickBackPinLock.lockoutForFailures(5), const Duration(seconds: 30));
      expect(
          KickBackPinLock.lockoutForFailures(6), const Duration(seconds: 60));
      expect(
          KickBackPinLock.lockoutForFailures(7), const Duration(seconds: 120));
      expect(
          KickBackPinLock.lockoutForFailures(8), const Duration(seconds: 240));
      expect(KickBackPinLock.lockoutForFailures(9), const Duration(minutes: 5));
      expect(
          KickBackPinLock.lockoutForFailures(50), const Duration(minutes: 5));
    });

    test('5 wrong PINs lock entry; correct PIN refused until it expires',
        () async {
      await pinLock.setPin('4821');
      for (var i = 1; i <= 4; i++) {
        final result = await pinLock.verify('9999');
        expect(result.status, PinVerifyStatus.wrong);
        expect(result.failedAttempts, i);
        expect(result.lockoutRemaining, Duration.zero);
      }
      final fifth = await pinLock.verify('9999');
      expect(fifth.status, PinVerifyStatus.wrong);
      expect(fifth.lockoutRemaining, const Duration(seconds: 30));

      // Even the correct PIN is refused during the lockout.
      final during = await pinLock.verify('4821');
      expect(during.status, PinVerifyStatus.lockedOut);
      expect(during.lockoutRemaining, const Duration(seconds: 30));

      now = now.add(const Duration(seconds: 29));
      expect((await pinLock.verify('4821')).status, PinVerifyStatus.lockedOut);

      now = now.add(const Duration(seconds: 2));
      expect((await pinLock.verify('4821')).ok, isTrue);
    });

    test('lockout escalates on further failures and resets on success',
        () async {
      await pinLock.setPin('4821');
      for (var i = 0; i < 5; i++) {
        await pinLock.verify('9999');
      }
      now = now.add(const Duration(seconds: 31));
      // Sixth failure: 60 second lockout.
      final sixth = await pinLock.verify('9999');
      expect(sixth.failedAttempts, 6);
      expect(sixth.lockoutRemaining, const Duration(seconds: 60));

      now = now.add(const Duration(seconds: 61));
      expect((await pinLock.verify('4821')).ok, isTrue);

      // Success reset the count: one wrong PIN is just a wrong PIN again.
      final after = await pinLock.verify('9999');
      expect(after.failedAttempts, 1);
      expect(after.lockoutRemaining, Duration.zero);
    });

    test('failure state persists across instances (app restart)', () async {
      await pinLock.setPin('4821');
      for (var i = 0; i < 5; i++) {
        await pinLock.verify('9999');
      }
      final restarted =
          KickBackPinLock(storage, clock: () => now, iterations: 100);
      expect(
          (await restarted.verify('4821')).status, PinVerifyStatus.lockedOut);
    });

    test('setting a new PIN clears lockout and the declined flag', () async {
      await pinLock.setPinDeclined(true);
      expect(await pinLock.pinDeclined(), isTrue);
      await pinLock.setPin('4821');
      expect(await pinLock.pinDeclined(), isFalse);
      for (var i = 0; i < 5; i++) {
        await pinLock.verify('9999');
      }
      await pinLock.setPin('7350');
      expect((await pinLock.verify('7350')).ok, isTrue);
      expect((await pinLock.verify('4821')).status, PinVerifyStatus.wrong);
    });
  });
}
