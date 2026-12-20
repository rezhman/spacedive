<p align="center"><img src="docs/icon.png" width="128" alt="Spacedive app icon"></p>

<h1 align="center">Spacedive</h1>

<p align="center"><b>Control your Mac by voice. An open-source alternative to OpenAI Skydive.</b></p>

https://github.com/user-attachments/assets/b80554f0-6ddf-4db2-a511-815ace16a1aa

Spacedive is a real-time AI voice agent for macOS. Tell it what you want and it does it on your screen: it clicks, types, scrolls, drags, opens apps and websites, and shows text replies under the pointer. It is a native Swift app that does computer use with a local llama.cpp server, OpenAI Responses via MacPaw or the [Gemini Live API](https://ai.google.dev/gemini-api/docs/live) (`gemini-4-live`) with your own API key.

- **Talk or type.** Speech in and out, in the language you speak, or a text box over any app.
- **Works across Mac apps.** It sees the screen, and macOS Accessibility tells it exactly where the buttons and fields are.
- **You stay in charge.** Move the mouse or press Esc and it stops.
- **Yours.** No account with us and no server in between. The key stays in your Keychain.

[**Download for Mac**](https://github.com/abuzar0013/spacedive/releases/latest) · [Build from source](#build-from-source) · [Compared with Skydive](#spacedive-and-openai-skydive)

## Try saying

- "Open YouTube and play some lofi."
- "Find the cheapest direct flight from Delhi to Mumbai on Friday."
- "Message Rahul on LinkedIn that I'm running late."
- "Take a cropped screenshot of the photo on the left."
- "Where is the export button?"
- "Go to the desktop and turn the volume down."

## Download

Needs macOS 14 or later, on Apple Silicon or Intel.

1. Get the `.dmg` from the [latest release](https://github.com/abuzar0013/spacedive/releases/latest), open it and drag Spacedive onto Applications.
2. Open Spacedive. macOS blocks it the first time, because the app isn't notarized by Apple.
3. Go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway**. On macOS 14, Control-click the app and choose **Open** instead.

If you would rather not run a build you didn't make, [build it yourself](#build-from-source).

Then follow [First launch](#first-launch).

## Build from source

You need macOS 14 or later and Apple's command line tools with Swift 6 (tested with 6.1). Xcode itself isn't needed, and there are no other dependencies.

1. Fork this repository on GitHub, then clone your fork:

   ```sh
   git clone https://github.com/YOUR-NAME/spacedive.git
   cd spacedive
   git clone https://github.com/MacPaw/OpenAI.git OpenAI
   ```

2. Install the command line tools, if you don't have them:

   ```sh
   xcode-select --install
   ```

3. Create a certificate to sign your builds with. Do this once:

   ```sh
   ./scripts/make-signing-cert.sh
   ```

   It stays in your own keychain. Without it the app still works, but every build counts as a new app and macOS asks for its permissions again. If macOS asks whether `codesign` may use the key, choose **Always Allow**.

4. Build, install and open it:

   ```sh
   ./scripts/build.sh
   open /Applications/Spacedive.app
   ```

After a change, run step 4 again. It quits a running Spacedive and replaces it. There is no `.env` or config file to fill in: the app asks for the API key itself.

### Tests

```sh
swift test
```

Tests that need Screen Recording or Accessibility are skipped when your terminal doesn't have that permission. One test goes online to check that Gemini rejects a made-up key.

### Publishing your own version

Change the bundle identifier `com.spacedive.app` in `scripts/Info.plist`, `Agent.swift` and `Settings.swift`, so your app doesn't share permissions and the saved key with this one. To pack a disk image for Apple Silicon and Intel:

```sh
./scripts/make-dmg.sh   # writes dist/Spacedive-<version>.dmg
```

The version comes from `scripts/Info.plist`.

## First launch

### Local setup

1. Start llama.cpp's `llama-server` on this Mac with a model that supports function calls. For screen images, use a vision model and its matching projector. Example with local files:

   ```sh
   llama-server -m /path/to/model.gguf --mmproj /path/to/mmproj.gguf --jinja --host 127.0.0.1 --port 8080
   ```

2. Open **Model & API key**, select **llama.cpp**, and leave the model ID blank to detect a single model via `/v1/models`. If multiple models are loaded, enter the desired ID. For text-only models omit the projector and turn off screenshots. The agent can still use accessibility information returned by its tools.
3. Choose **Whisper Tiny** and press **Continue**. WhisperKit downloads the multilingual Core ML model on first setup. The files are cached in `~/Library/Application Support/Spacedive/Whisper`. The app does not download the llama.cpp model or start the server.
4. Use **Speech recognition → Change** to switch between local Whisper and OpenAI transcription for llama.cpp or OpenAI. Confirm the settings with **Continue**. Gemini Live uses its own audio input. All providers show text replies.

With llama.cpp and Whisper Tiny, commands, audio and screenshots are processed locally. The local server must accept unauthenticated loopback requests. Choosing cloud transcription sends voice segments to OpenAI and requires an OpenAI API key even with local planning.

### Cloud setup

Choose **Model & API key** to switch providers. The local Swift package in `OpenAI/` requires Swift 5.10 or later and downloads Apple’s Swift OpenAPI Runtime on first build.

OpenAI supports typed commands and spoken commands transcribed by Whisper Tiny or `gpt-4o-mini-transcribe`. Replies appear as captions. The presets use `gpt-6.3-astra` and `gpt-6.2-sol` with medium reasoning and `gpt-6-luna` with default reasoning. You can edit each model ID before saving. Use an OpenAI API key with model access. The app checks the selected ID before saving.

For Gemini Live, use a Gemini API key. Create one in [Google AI Studio](https://aistudio.google.com/apikey). Calls are billed to that key by Google, and since every step sends a new screenshot, long tasks cost more than short ones.

Then it needs these permissions:

| Permission | What for |
| --- | --- |
| Microphone | Hearing you |
| Accessibility | Clicking, typing and reading the controls on screen |
| Screen Recording | Seeing the screen |
| Speech Recognition | Only if you switch on "Hey Juno" |

After that there is a pointer next to your own and an icon in the menu bar.

## Use

The assistant is called Juno. Opening the app starts a call with it.

- **Disconnect / Connect** in the menu bar panel ends and starts calls without quitting. Saying goodbye ends one too.
- **Hold ⌘1 to talk** is on by default. While connected, hold Command and the number 1, speak when the pointer turns green, then release to send. Pauses do not split the command. Esc cancels recording. On release, the app checks the captured audio and boosts quiet speech. It shows a diagnostic if the mic delivered no data, the recording was too short, the input was silent or transcription returned no words. Recordings reaching two minutes are discarded. The shortcut takes precedence over other apps’ ⌘1 commands while registered. If unavailable, the menu shows a warning. The wake word is disabled in this mode.
- Turn **Hold ⌘1 to talk** off for hands-free listening. Speech during transcription, planning and tool execution is ignored. Use Esc to stop a task before giving a new command.
- Disconnecting turns the mic off. With **"Hey Juno" to connect** switched on, the mic stays on instead and saying the name starts a call; a request in the same breath is carried over. macOS shows its mic indicator for as long as that is on. It needs the Speech Recognition permission.
- **Replies:** Text under the pointer.
- **Cloud indicator** — the cloud sits below the MacBook camera housing or below the menu bar on the primary display. It shows Listening during microphone input, working during processing and Pause when stopped or waiting for ⌘1. It ignores mouse clicks and respects Reduce Motion.
- **Pointer** — blue when ready, green with level bars during speech, violet while transcribing, waiting for the model or performing an action. Both transcribers use the same four bars. In hands-free mode with OpenAI or llama.cpp, pause for about 0.8 seconds to finish a command. The recognized words briefly appear under the pointer.
- **Microphone** — open the menu during a call to check the live input meter and recognition stage. If you see “No mic data” or “No input signal”, check the selected input and input volume in System Settings → Sound → Input, and microphone access in Privacy & Security. “Thinking…” means transcription finished and the planner is responding.
- **Typing:** Option+Shift+Space opens a text box over any app. While no call is up it offers to connect instead. The mic button in the box turns the mic off, and replies then appear as text. Opening the box pauses a running task, and a task that starts closes the box.
- **Stopping:** Esc, or just move or click the mouse. The task stops and the screen is yours.
- **Sending, paying and deleting:** Juno asks first and waits for your yes. That is an instruction in the prompt, the app itself doesn't hold anything back.
- **Screenshots:** "take a screenshot of the photo on the left" saves that part as a file, where macOS puts its own screenshots.
- **Desktop:** "go to the desktop" works from full screen apps too. It hides the windows in front and closes nothing.
- **Speech language** sets the input language for both Whisper Tiny and gpt-4o-mini-transcribe. Choose Русский (default), English, Українська or Авто in the menu. The selection applies to the next voice command and persists across launches. Typed input is unaffected.

## Spacedive and OpenAI Skydive

[Skydive](https://openai.com/index/meet-skydive/) is OpenAI's voice-driven computer use for the Mac, launched on December 14, 2026. Spacedive has the same idea and is built independently, on a different model.

| | Spacedive | OpenAI Skydive |
| --- | --- | --- |
| What it is | Open-source Mac app | A feature of the ChatGPT app for Mac |
| Model | llama.cpp, OpenAI Responses or Gemini Live (`gemini-4-live`) | GPT-6.1 Terra |
| Access | Local inference or an OpenAI or Gemini API key that can use the model, billed by use | ChatGPT Pro and Business Premium at launch, not for Pro in the EEA, UK and Switzerland |
| Sees the screen as | A screenshot and the list of controls after each step | Live video of the desktop |
| Before sending or deleting | Asks for a yes, as an instruction to the model | Pauses |
| Takes over from it | Moving the mouse, or Esc | Moving the mouse, a stop button, or Esc twice |

The Skydive column is from launch coverage by [The Next Web](https://thenextweb.com/news/openai-skydive-chatgpt-mac-computer-use-voice) and [VentureBeat](https://venturebeat.com/orchestration/openai-unveils-skydive-a-persistent-audio-visual-agent-that-controls-your-entire-computer-by-voice-in-near-realtime). The two haven't been compared for speed or accuracy.

Spacedive is not affiliated with, or endorsed by, OpenAI or Google.

## What leaves the Mac

With cloud transcription, speech segments go to the OpenAI transcription endpoint. With OpenAI planning, commands, recent exchanges, screen images and tool results go to the Responses API with `store: false`. Keys are stored separately by provider.

With Gemini, the microphone is checked on the Mac and audio goes to Gemini only when there is sound, plus a tenth of a second every minute to keep the connection open. Screenshots are sent when someone starts speaking, when the screen changes while they speak, and after each action, along with the names of the controls on screen.

While disconnected nothing is sent, and the mic is off unless "Hey Juno" is switched on. The name is recognized on the Mac, and once it is heard, at most the last three seconds before it go along. The API key is stored in the Keychain.

## Questions

**Do I need a ChatGPT subscription?** No. The local llama.cpp and Whisper Tiny combination needs no API key.

**Can it use GPT, Claude or a local model?** GPT is available through OpenAI Responses. Local models are available through llama.cpp. Claude is unsupported.

**Does it run on Windows or Linux?** No, it is built on macOS frameworks.

**It can't click or see the screen, though the permission is on.** Switch Spacedive off and on again under System Settings > Privacy & Security, in Accessibility or Screen Recording, then reopen the app. This happens when another build was installed over it.

**Is it safe to leave alone?** Watch it. It controls the real mouse and keyboard, and like any AI agent it makes mistakes.

## Code

| File | Role |
| --- | --- |
| `Agent.swift` | Session lifecycle, tool loop, captions |
| `LiveClient.swift` | Live API WebSocket protocol |
| `WakeWord.swift` | "Hey Juno", recognized on the Mac |
| `AudioIO.swift` | Microphone capture, push-to-talk buffer and speech detection |
| `Toolbox.swift` | Tool declarations and dispatch |
| `Computer.swift`, `Desktop.swift` | Mouse, keyboard, apps, getting to the desktop |
| `Takeover.swift` | Tells the user reaching for the mouse from a nudge |
| `CommandBar.swift` | Text box and its global shortcut |
| `Screen.swift`, `UIElements.swift` | Screenshots, on-device OCR, exact positions of controls |
| `Overlay.swift`, `Panel.swift`, `Windows.swift` | Pointer and captions, menu bar panel, setup |
| `Brand.swift`, `scripts/make-icon.swift` | Pointer shape, colors, app icon |
| `Prompt.swift` | System instruction |

## Learned from testing against `gemini-4-live`

- A screenshot sent on the video stream during a tool call never reaches the model. It has to be in the tool response's `parts`.
- The model understands those images but misjudges positions in them, so every tool response also lists the on-screen controls with exact coordinates.
- It accepts only the `AUDIO` response modality; `TEXT`, alone or with `AUDIO`, is refused at setup. For Text replies the app asks for `TEXT` first and, when refused, shows the transcript of the audio instead, which is still billed as audio.
- Tool results pull replies toward English, and an example sentence in the prompt pulls them toward the example's language. Sending the user's own words back with each tool result fixes both.
- Every tool step bills the whole context again. Compressing at 25k tokens instead of 40k cut a heavy 14-step task from about 212k to 132k input tokens with the same result.
- Audio chunks of 30 ms were no faster than 100 ms, and macOS doesn't deliver less than 100 ms from a tap anyway.
- After a burst of buffered audio the server needs to hear about a second of silence; `audioStreamEnd` alone doesn't end the turn.
- macOS ignores its own shortcuts, like Ctrl+arrow between Spaces, when a posted arrow or F-key lacks the `fn` flag a real keyboard sends. Apps don't mind, so it looks as if the key worked.
- After an action the app waits until the screen has changed and come to rest, at most as long as the fixed waits it used before, or 1.5 s after Return, which often loads a page. One look takes about 60 ms. It is taken right before the click or Return itself, or hovering and typing on the way there would pass for the reaction.
- Accessibility lists thousands of rows that are scrolled out of view. Asking a table only for its visible rows, and skipping whatever lies outside its scroll area, took one reading from 1.5 s to 14 ms, and it found the rows on screen that it had missed before.
- `AXUIElementSetMessagingTimeout` on an app covers only the app element. Set on the system-wide element it covers everything.
- The pointer stays 5 points out of the exact corners of a screen, because a hot corner there would open Quick Note or Mission Control.

## License

[MIT](LICENSE)
