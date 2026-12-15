# The KickBack — FAQ / Knowledge Base

## Desktop app lock (Windows)

### KickBack says "Windows Hello didn't unlock" and only offers Hello. Am I locked out?
No. This almost always means the **Windows Hello PIN on the PC itself** is broken, expired, or was never finished setting up — KickBack is asking Windows Hello, and Windows is refusing. Fix the Hello PIN first:

1. Open **Windows Settings > Accounts > Sign-in options**.
2. Under **PIN (Windows Hello)**, choose **I forgot my PIN** (or **Set up** if none exists) and complete the reset.
3. Reopen KickBack and tap **Unlock with Windows Hello** — enter the new Hello PIN.

Proven on a real laptop, Dec 14, 2026: Hello unlock failed repeatedly, resetting the Windows Hello PIN fixed it immediately, no KickBack change needed.

### How do I set an app PIN fallback so this never traps me again?
While KickBack is unlocked, go to **Settings > App lock** and set an app PIN (4–8 digits). After that, if Hello is cancelled or fails, the lock screen offers **Use app PIN instead**. The app PIN is stored only as a salted, iterated hash in secure storage, with lockout after repeated wrong tries. Set it once, while you can still get in — that is the whole point of a fallback.

### Why can't I set an app PIN from the locked screen before ever unlocking?
By design, setting a fallback PIN requires one successful unlock first (Hello, or the PIN-setup path offered after a Hello failure where available), so someone sitting at your unlocked PC can't quietly install their own fallback. If Hello itself is broken, reset the Hello PIN in Windows Settings (above) — that is the recovery path.

### Is the app lock encryption?
No — it is an app-level gate. Your identity seed lives in the platform secure storage (Windows credential storage / Android Keystore), not cryptographically bound to Hello or the app PIN. The lock stops casual access through the app; it is not a substitute for locking your Windows account.

### Android
Android uses your device biometrics with device PIN/pattern/password fallback. If biometrics fail, use the device credential the system prompt offers.
