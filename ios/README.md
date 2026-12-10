# Kura for iPhone

kura-server runs inside the app (the `kura-ios` crate); the screens reuse the
Mac app's Swift (the "Shared with the Mac" group). `ios/genproj.py` writes
`ios/Kura.xcodeproj`, and `ios/build.sh` runs it first, so add a new Swift file
there rather than in Xcode. The project's first phase, `ios/rust.sh`, builds
the Rust library. It's an iPhone-only app: the Mac app lives in `mac/`.

- Simulator: `ios/build.sh --run` (or `just ios`).
- Your phone, with a free Apple ID: below. TestFlight needs the paid account.

## On your phone

1. Open `ios/Kura.xcodeproj` in Xcode. In Xcode's Settings, Accounts, add your Apple ID.
2. Select the Kura target, Signing & Capabilities, and pick your "(Personal Team)"
   as Team. If Xcode says the bundle ID is taken, run `KURA_BUNDLE_ID=com.you.kura ios/build.sh`
   (or `just ios-phone`) with any unique ID: the project is generated, and the
   Share extension (`.share`) and App Group (`group.` plus the ID) follow it.
3. On the phone, turn on Settings → Privacy & Security → Developer Mode (it restarts).
4. Plug the phone in, pick it as the run destination, and press ⌘R.
5. The first time, the phone won't open the app until you trust yourself:
   Settings → General → VPN & Device Management → your Apple ID → Trust.

A free install stops opening after 7 days: plug in and run `just ios-phone`
(or press ⌘R in Xcode). Your library stays.

## Share to Kura

Share › Kura in Photos, Safari, Files and others adds the images. The extension
copies them into the App Group's `Inbox` and closes; Kura imports and deletes
them the next time it opens or becomes active. Free Apple IDs can use App Groups
for development. A simulator build made with `CODE_SIGNING_ALLOWED=NO` has no
App Group, so sharing does nothing there; sign it ad hoc with
`CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual`.

## Syncing with a Linux machine

With the Tailscale app connected on the phone, a Linux machine signed in as
you already reaches the phone's Kura and trusts it. The phone has to trust it once:

1. On the Linux machine, run `kura sync pair`. It prints a QR code, an address and a code.
2. On the phone, Settings › Devices › Add Device, and scan the QR code. Or
   enter the address and code.

The phone syncs while Kura is open.
