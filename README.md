# Agent Notch Plus

Agent Notch Plus puts Claude, Codex, Grok, and Antigravity usage in the Mac notch.

<p align="center">
  <img src="docs/hover.gif" alt="Hovering the closed notch opens the usage circles" width="460" />
</p>

[Agent Notch Plus](https://github.com/neeeeeeessa/agent-notch-plus) is developed by [Vanessa Simões](https://x.com/enchantedcode). Forked from [Agent Notch](https://github.com/itslucadev/AgentNotch) by Luca Becker.

## What it does

The circles sit on the edge of the screen. Hover one for its detail card. Click one to refresh that circle only.

You choose which assistants appear. Each one has a single switch in Settings. When it is on, the app reads that assistant's usage and shows its circle. When it is off, the circle leaves the notch and nothing is read. With every switch off, the notch shows a **Choose assistants** button that opens Settings.

The Antigravity circle follows your Gemini 5-hour limit. Its card lists the Gemini and the Claude + GPT limits, each with a 5-hour and a weekly window and its reset time.

Settings groups each provider’s usage access and linked accounts in one card. Claude, ChatGPT and Grok show the existing tool-owned account, with Refresh and Manage account guidance. Additional sign-ins for those providers are not supported in Notch.

To add an Antigravity account, enable its usage access and choose **Settings → Accounts → Antigravity → Add account**. Give the account a name, sign in with Google, and paste the code or returned URL into Notch. Repeat for your second account. The official Antigravity CLI (1.5.22 or later) handles sign-in and reads quota without a model session, including for exhausted accounts. Switch between Antigravity accounts using the tabs in the existing usage card behind one Antigravity icon; names are labels you choose, not verified Google email addresses. Added connections use Notch-owned profiles rather than T3 Code profiles. The CLI still uses its default credential backend; a working macOS Keychain may be required, and multiple independently added CLI sign-ins are not yet verified.

**Find accounts** also discovers already-running local Antigravity sessions. Multiple detected sessions with the same email share one account entry. Added connections are separate from detected sessions, so hide or remove its detected account entry if you add the same Google account here. Inactive connections retain a dated last reading. Removing an added account deletes its Notch profile and requires signing in again; removing a detected account entry does not sign out its owning tool and **Find accounts** can restore it. Turning usage access off stops reads and clears saved quota readings, while keeping added sign-ins for when you turn access back on.

You can put the notch on the right, left, top, or bottom edge. It can stay open, collapse to a pill that opens when you reach it, or stay hidden. The app icon can live in the Dock, in the menu bar, or nowhere.

Notch does not create provider accounts. It can connect an existing Google account through the official Antigravity sign-in. Claude uses the sign-in Claude Code already saved. Codex uses the sign-in Codex already saved. Grok uses the sign-in the Grok CLI already saved. Antigravity can use an added account or a locally running Antigravity app.

The Antigravity ring and usage card show the selected account. Click its account tab to switch; the selection is remembered. Rename accounts in Settings → Accounts → Antigravity → … → Rename. Each account keeps its own quota windows, resets and refresh control.

## Changes from Agent Notch

Agent Notch's third circle is Cursor, and its rings turn green, yellow, and red as a limit fills. This fork changes that, and a few behaviors around it.

- The circles are Claude, Codex, Grok, and Antigravity, and you pick which ones show. Cursor is a row on the Grok card. That card is one weekly allowance shared by Grok Build, Grok Bot, and Cursor, with the per-product split the server reports.
- Added Antigravity accounts are read through the official CLI, which makes its own Google requests and manages its own sign-ins. Detected sessions are read locally over `127.0.0.1`. Notch never reads Antigravity token files.
- Each provider has a fixed color. The color stays put as usage rises.
- Usage access starts off. Each assistant switch enables usage access and shows its circle. A token goes only to that provider's usage host. The app never refreshes a token itself. When the Grok sign-in expires, it asks the Grok CLI to renew its own sign-in.
- After a restart, each circle shows its last reading, dimmed and dated, until a new one arrives. When Claude Code's or Codex's sign-in has expired, the card says the numbers update when you next use that tool. Detected Antigravity cards update when their local runtime is available; accounts added in Notch refresh independently.
- Claude waits at least two minutes between automatic reads; the other assistants poll every minute. Repeated rate-limit responses increase the retry wait up to 15 minutes, then polling resumes automatically. The last good reading stays bright for five minutes before dimming.
- A click refreshes only the circle you hit.
- The mascot stays still while you are away.
- Downloads from this fork's Releases update themselves from this fork's own feed. Builds you make yourself in Xcode do not check for updates.

## Requirements

macOS 26 or later, and Xcode to build. Sign in to Claude Code, Codex, the Grok CLI, or Antigravity (tested with Antigravity 2.35) before you expect live numbers. Download the latest signed and notarized build from [Releases](https://github.com/neeeeeeessa/agent-notch-plus/releases); it keeps itself up to date.

## Build

```bash
git clone https://github.com/neeeeeeessa/agent-notch-plus.git
cd agent-notch-plus
open AgentNotch.xcodeproj
```

Select the AgentNotch target, open Signing & Capabilities, and choose your own Team.

Then use Product, Run.

A local build that skips team signing:

```bash
xcodebuild -project AgentNotch.xcodeproj -scheme AgentNotch -configuration Debug -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
```

Xcode prints the path of `Agent Notch Plus.app` near the end of that log.

## First launch

A new install starts with every assistant switch off. Click **Choose assistants** in the notch to open Settings. Turning on an assistant allows usage reads and shows its circle.

Open Settings from the menu bar icon, or from the Dock icon if you left the app there.

- Claude asks macOS for permission to read the Claude Code keychain item.
- Claude's limit resets are not in Anthropic's usage API for this app. They come from a copy of claude.ai's usage page that `Scripts/claude-resets-capture.py` saves; the card shows when that copy was checked.
- Codex reads `~/.codex/auth.json` when that file is readable. Otherwise it asks for the Codex Auth keychain item.
- Grok reads `~/.grok/auth.json`. Sign in with the Grok CLI before you turn that switch on.
- Antigravity needs no permission prompt. It reads usage from the Antigravity app while it runs, so open Antigravity and sign in. When Antigravity is closed, its circle keeps the last reading, dimmed, and updates again once you reopen it. After 15 minutes without an update, or once that limit's reset time has passed, the circle shows the reading's age (for example `1h`) instead of an old percentage. This applies to every assistant.

## Releasing

Maintainers publish a signed, notarized build with `Scripts/release.sh v1.3.0`. The script lists its one-time setup at the top. When `docs/releases/<tag>.md` exists, it becomes the release page's notes and the "What's new" text in the in-app update window. The signing certificate, notary credentials and update key stay in the maintainer's keychain, and the team ID lives in an uncommitted `.env`.
