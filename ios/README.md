# Kura for iPhone

Simulator: `just ios`. Your phone, with a free Apple ID (TestFlight needs the paid account):

1. In Xcode's Settings, Accounts, add your Apple ID.
2. On the phone, turn on Settings → Privacy & Security → Developer Mode (it restarts).
3. Plug the phone in and run `just ios-phone`. If the bundle ID is taken, run
   `KURA_BUNDLE_ID=com.you.kura just ios-phone` with any unique ID.
4. The first time, the phone won't open the app until you trust yourself:
   Settings → General → VPN & Device Management → your Apple ID → Trust.

A free install stops opening after 7 days: plug in and run `just ios-phone`. Your library stays.

## Tests

`just ios-test` builds the app and uses it in the simulator the way a person would, on sample
images and sample devices. No window opens. It checks what needs a phone's screen; the rules
behind it are tested by `just mac-test`, which shares the code.

`just screens <folder> ios` takes pictures of every screen. Take them only when a
pull request needs a before and after. They test nothing.

## Share to Kura

Share › Kura in Photos, Safari, Files and others adds the images. Kura imports them the next
time it opens.

## Syncing with a Linux machine

With the Tailscale app connected on the phone, a Linux machine signed in as
you already reaches the phone's Kura and trusts it. The phone has to trust it once: in
Settings › Pair › Set Up Manually, enter the machine's Tailscale name or address. Without
Tailscale, run `kura sync pair` there and scan the QR code it prints.

The phone syncs while Kura is open, and for about 30 seconds after you leave it. After that iOS
wakes Kura for a sync now and then, at times it picks, mostly while the phone charges. It stops
doing that when you swipe Kura away in the app switcher, until you open it again.
