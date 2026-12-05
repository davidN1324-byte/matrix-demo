# Element Desktop (Windows, macOS, Linux)

[← How to connect](README.md)

1. Download Element Desktop from element.io (Download).
2. "Sign in" -> "Edit" (server) -> `example.com` -> "Continue" -> login in the browser at `id.example.com`
   (passkey: Windows Hello / Touch ID, or a QR code from the phone; or password + second factor) -> back to the app.
3. Confirm the new login from your phone or with the recovery key.

Screen sharing: during a call — the "Share screen" button.

**"Unable to connect to integration manager".** Element Desktop has the Element integration manager on by default
(`scalar.vector.im`, widgets and stickers). It cannot reach a private server without federation, hence the error.
Chats and calls are not affected. To get rid of it:
- for your account: Settings -> Security & Privacy -> "Integration manager" — turn the switch off
  (an account setting: applies to Element Web and Desktop);
- on this computer entirely: close Element, create `%APPDATA%\Element\config.json` (Windows) with the text below, open it again.
  If the file exists — add these keys to it and leave the rest alone.
  ```json
  { "integrations_ui_url": null, "integrations_rest_url": null, "integrations_widgets_urls": [] }
  ```
In Element Web (`matrix.example.com`) the integration manager is already off in the server config.
