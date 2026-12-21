# Project Pet

A pet for Claude Desktop on macOS that keeps an eye on every Claude Code session you run in parallel: which ones need you, which are running or just finished, which subagents are at work, which sessions use a costly model, and how much of your usage limits is left. It lives in a pane inside Claude, and as a small pet floating on your desktop.

[Tiếng Việt](README.vi.md)

![The project list and the floating pet on the desktop](docs/screenshot.png)

## Features

- **Every session in one place**, grouped as Needs you, Running, Just done and Idle, with sessions started by another one indented under it. Click a row to open that session.
- **A mini pet for every subagent.** When a session spawns subagents, a smaller pet works beside the main one for each of them, and the session's row counts them, until they finish.
- **Usage always visible**: the 5-hour, weekly and Fable limits sit right under the pet, no click needed.
- **Costly model warnings**: sessions running Opus or Fable are flagged, and the Project pet pane can switch them to Sonnet in one click.
- **macOS notifications** when a session needs you or has just finished.
- **Ask the pet, or start a new session**, straight from the desktop panel.
- **Four pets**: orange bear, gray cat, green slime and orange crab.
- **English and Vietnamese**, chosen in Settings.

![Subagents working beside the pet, and counted on their session's row](docs/subagents.png)

![The four pets asleep, busy, happy and asking for you](docs/species.png)

## Requirements

- macOS 14 or later.
- **Claude Desktop, Code tab.** The plugin reads your sessions through the Claude Desktop app's session tools, which Claude Code in a terminal doesn't have, so there the pet only shows an error. The pet can't see Cowork or regular chats.
- For the floating desktop pet: Xcode Command Line Tools, to build the app on your Mac. Install them with `xcode-select --install`.

## Install

### 1. The plugin (required)

In Claude Desktop: click **+** next to the message box, choose **Plugins**, then **Add marketplace**, enter `minhhaiphan/project-pet`, and **Add plugin** `project-pet`.

Or type this in a Claude Code session:

```
/plugin install project-pet --marketplace minhhaiphan/project-pet
```

Or from Terminal:

```bash
claude plugin install project-pet --marketplace minhhaiphan/project-pet
```

Answer `y` when asked whether to add the marketplace, and choose the user scope.

Then open a new session in the Code tab. The first session that loads the plugin becomes the pet's **home**: it reads every session's state every 5 seconds, and the Project pet pane opens there. Type `/pet` to bring the pane back, or `/pet home` to move the home to another session. If the home session stops, another session with the plugin takes over within about a minute.

### 2. The floating desktop pet (optional)

Run this in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/minhhaiphan/project-pet/main/desktop/install.sh | zsh
```

Or, from a clone of this repository: `zsh desktop/install.sh`.

The script downloads the source, builds the app for both Apple silicon and Intel Macs, installs it to `~/Applications/ProjectPet.app` and opens it. Later, find it with Spotlight by typing "ProjectPet". Turn on **Open at login** in the panel to start the pet with your Mac. Run the command again to update.

The app is built on your Mac because it has no Apple Developer ID signature: macOS blocks a downloaded `.app` like that from opening, but not one you built yourself.

## Using the desktop pet

- **Click the pet** to open the project list. Click a row to open that session in Claude.
- **Drag the pet** to move it. **Right-click** it to open the chat with the pet, choose a pet, change the language, move the pet back to a screen corner, show or hide the Dock icon, or quit.
- **Dock icon**: click it to bring the pet forward and open the project list, right-click it for quick actions. Its badge shows how many sessions are waiting for you.
- **Ask pet**: type your question and press Return (⌥Return for a new line). It goes to the pet's own **Chat with the pet** session, made on first use with the cheap model (Sonnet by default), never into one of your project sessions. Click **See reply** to open it.
- **New session**: describe the task, adding a folder if it needs one. The pet starts a new session for it, and the session shows up in the list.
- **Settings**: the ⚙︎ menu at the bottom of the panel changes the pet and the language, and turns the Dock icon on or off.

## Language

The pet speaks English and Vietnamese. The default, **Auto**, follows your macOS language. Change it in any of these places; the others follow:

- The desktop panel: **⚙︎ Settings → Language**, or right-click the pet → **Ngôn ngữ / Language**.
- The Project pet pane in Claude: the language buttons beside the notification switch.
- Type `/pet lang en`, `/pet lang vi` or `/pet lang auto` in a session.

## How it works

- The home session calls Claude Desktop's session tools every 5 seconds and writes the result to `~/.claude/project-pet/status.json`.
- Every session with the plugin writes its running subagents to `~/.claude/project-pet/agents/`.
- The desktop app only reads those files. When you use Ask pet or New session, the app writes a request file to `~/.claude/project-pet/inbox/`, and the home session passes it on to the pet's chat session within seconds.

### Another config folder

If Claude's config folder isn't `~/.claude`, tell the app where it is:

```bash
defaults write local.projectpet.app dataDir /path/to/your/config/project-pet
```

## Privacy

The pet has no server and sends nothing off your Mac. The files in `~/.claude/project-pet` hold your session names, folder names, models and usage limits; deleting that folder deletes all of it.

## Uninstall

1. Right-click the pet, choose **Quit Project Pet**, and delete `~/Applications/ProjectPet.app`.
2. Remove the plugin: `/plugin uninstall project-pet`, or under **+ → Plugins** in Claude Desktop.
3. Delete its data if you like: `rm -rf ~/.claude/project-pet` and `defaults delete local.projectpet.app`.

## Development

- Plugin: `hooks/register.tsx`. Check it with `claude plugin validate .` and `claude plugin test .`.
- Run the plugin from this folder while you work on it: `claude --plugin-dir .`.
- App: `desktop/main.swift`, built with `zsh desktop/build.sh [destination]`. For a quicker build for one kind of chip: `ARCHS=arm64 zsh desktop/build.sh`.
- `ProjectPet --snapshot out.png [--dark] [--data-dir folder] [--lang en|vi]` draws the whole interface to an image, handy for reviewing changes.

## Note

This is a personal project, not affiliated with or endorsed by Anthropic. "Claude" is a trademark of Anthropic.

## License

[MIT](LICENSE)
