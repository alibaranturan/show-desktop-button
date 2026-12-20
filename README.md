# Show Desktop Button

A tiny macOS menu-bar-less app that adds a Windows-style **Show Desktop** button to the
bottom-right corner of the screen, styled like the Dock. It is meant for an **auto-hidden Dock**:
the button appears when the Dock does and disappears with it.

- Click: minimizes every open window (same as pressing each yellow button).
- Click again: restores exactly the windows it minimized.
- No network access, no data collection, no dependencies. A single Swift file in `main.swift`.

## Install

Requires macOS and the Xcode command line tools (`xcode-select --install`).

```bash
./install.sh     # builds, copies to ~/Applications, starts at login
./uninstall.sh   # removes everything
```

Or just `./build.sh` and open `ShowDesktopButton.app`.

## Permissions

The app uses the **Accessibility** API to minimize other apps' windows, so macOS will ask for
the Accessibility permission (System Settings → Privacy & Security → Accessibility). That
permission is powerful; read `main.swift` before granting it. The code only reads each app's
window list and sets the "minimized" attribute. Because the app is ad-hoc signed, rebuilding it
may require granting the permission again.

## Notes

- Full-screen windows cannot be minimized and are left alone.
- Dock visibility is approximated from the cursor position (bottom edge reveals, leaving the
  Dock zone hides). It does not detect a Dock shown via keyboard shortcut.
- The button size follows your Dock's `tilesize` setting; it targets a bottom Dock.

## Built with Claude

This project was written with [Claude Code](https://claude.com/claude-code) (Anthropic's AI coding assistant).

## License

MIT
