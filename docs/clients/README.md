# How to connect (for members)

[← Contents](../../README.md)

You received an **invitation link**. It is for one person and valid for a limited time.

## 1. Registration (once, with the link)
Clicked the wrong thing? At the bottom of the page — **"Start over"**. Until registration is finished, the invitation link works again.
Chose "passkey" but want an authenticator app (or the other way round) — **"Other sign-in method"** at the bottom of the page.
Open the link in a normal browser on a phone or a computer. One page:
- **Username:** Latin letters, e.g. `anna`. This becomes your address `@anna:example.com` and cannot be changed.
- **Display name:** any name.
- **Password:** at least 12 characters. A phrase of several words is easy. It is needed only if a passkey is unavailable.

Then choose **"Passkey"**: the phone or computer asks for a fingerprint, face or PIN. That is your login; you will not need the password.
If the device cannot use passkeys — "Authenticator app" (Aegis, Google Authenticator), then save the recovery codes.

After that the chat **matrix.example.com** opens.

## 2. Login
- **Phone:** [Element X](element-x.md) -> "Sign in" -> server `example.com`.
- **Computer:** in a browser **[matrix.example.com](element-web.md)** or [Element Desktop](element-desktop.md).

"Sign in" -> your name -> fingerprint, face or PIN. That is all.
No passkey on this device — the browser offers to sign in with your phone (a QR code on the screen), or use the password.

**Another device:** in an already signed-in Element X: Settings -> "Link new device" -> scan the QR code.

## 3. Recovery key (required)
Element offers "Set up recovery". **Do it** and store the key in a password manager or on paper.
Without it, old conversations will not open on a new phone.

## Tips
- Add a **second passkey** on another device (phone + computer). Lose one — log in with the other.
  Where: `https://id.example.com/if/user/` (your login page) -> "MFA devices" -> add.
- In Element: Settings -> Security -> "Never send encrypted messages to unverified sessions".

People can be found by their address `@name:example.com`. Calls: the phone and camera buttons in a chat; in a room with
several people — a group call; on a computer — screen sharing.
Lost all devices with a passkey — write to the administrator.
