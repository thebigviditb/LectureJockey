# Setting up LectureJockey

These steps are written for a coding agent (Claude Code or similar) setting LectureJockey up on the user's Mac. Follow them in order, run the checks, and stop to ask the user where a step says so. Tell the user what you are doing as you go.

Ground rules:
- Never ask the user to paste an API key into the chat. Keys go into the macOS Keychain through a command the user runs themselves (step 5).
- Do not read the contents of Wispr Flow's database. Step 1 only checks that it exists; it holds the user's private dictation history.
- Ask before installing anything the user did not choose, and check free disk space before any download.

## 0. Tell the user what to expect

Before starting, tell the user (in your own words) that you will do almost everything, and that they will be asked to:

1. pick the model (step 4), and paste an API key into a Terminal prompt if they choose their own Anthropic key;
2. turn on one Chrome setting (step 3);
3. near the end (step 5), allow the macOS permissions LectureJockey needs to work: controlling Chrome and QuickTime Player (to pause, seek and change speed), System Audio Recording (to lower the video while they talk and to transcribe videos without captions), and possibly Speech Recognition. They all come up together, once, and all of them are needed. While the audio permission is tested they may hear a brief, faint hiss; that is the only sound LectureJockey ever makes.

If Xcode's command line tools or Homebrew are missing, there is one more installer or password prompt for each. That is everything: after setup, nothing else asks for permission, including after updates.

## 1. Check the machine

| Check | Command | Needed |
|---|---|---|
| macOS 26 or later | `sw_vers -productVersion` | 26.0+ (the on-device speech recognizer needs it) |
| Swift 6.2 or later | `swift --version` | if missing: `xcode-select --install`, then rerun |
| Homebrew | `brew --version` | if missing, ask the user before installing it from https://brew.sh |
| Wispr Flow, used at least once | `test -f "$HOME/Library/Application Support/Wispr Flow/flow.sqlite" && echo ok` | `ok`; if not, the user installs Wispr Flow and dictates once |
| Google Chrome | `test -d "/Applications/Google Chrome.app" && echo ok` | for web videos (QuickTime works without it) |
| Free disk space | `df -h ~` | a few hundred MB; 6 GB more if the user picks the local model |

If macOS is older than 26, stop: LectureJockey does not run there.

## 2. Build

```sh
git clone https://github.com/thebigviditb/LectureJockey.git   # skip if the repo is already here
cd LectureJockey
brew install media-control      # controls videos embedded from other sites (SproutVideo, Vimeo)
swift build -c release          # a minute or two
.build/release/lecturejockey parse "go back 30 seconds"         # should print: seek -30s
```

## 3. Chrome setting (the user does this)

Ask the user to open Chrome and turn on **View > Developer > Allow JavaScript from Apple Events**. LectureJockey needs it to control videos in Chrome tabs. It cannot be switched on from outside Chrome.

## 4. Choose the model (ask the user)

Common commands ("2x", "go back 30 seconds", "pause", "go to the middle") need no model. A model is used only for everything else: other phrasings, "skip the intro", "go back to where he explains X". Ask the user this, in your own words, and wait for the answer:

> LectureJockey needs a model for commands its built-in phrases don't cover. Which would you like?
>
> 1. **Your own Anthropic API key (recommended).** Most accurate: Claude Haiku got all 28 of 28 test phrases right. Cost: about $0.0002 to $0.0014 per command the built-in phrases miss, usually under $1 a month even with heavy use. You'll need a key from https://console.anthropic.com.
> 2. **Amazon Bedrock (also recommended),** if you already have an AWS account with Claude enabled. Same accuracy and similar cost, billed through AWS.
> 3. **A free local model (the default if you have no key).** Qwen3 4B Instruct runs on your Mac: no account, nothing leaves the computer. It's noticeably less accurate (24 of 28 test phrases; weaker at "skip the intro" and jumping to a topic), downloads 2.5 GB, and uses about 4-5 GB of memory while you're giving commands (freed after 5 idle minutes).
> 4. **No model.** Only the built-in phrases work.

The choice is written to `~/Library/Application Support/LectureJockey/config` as `KEY=VALUE` lines.

### Option 1: Anthropic API key

```sh
mkdir -p "$HOME/Library/Application Support/LectureJockey"
printf 'LJ_BACKEND=anthropic\nLJ_MODEL=claude-haiku-5-5\n' > "$HOME/Library/Application Support/LectureJockey/config"
```

Then ask the user to run this themselves in Terminal and paste their key at the prompt (it is not shown, and you never see it):

```sh
security add-generic-password -U -s LectureJockey -a anthropic -w
```

### Option 2: Amazon Bedrock

Ask which AWS CLI profile and region to use, and which Claude Haiku model their account can call. Check it answers before writing the config:

```sh
aws bedrock-runtime converse --profile PROFILE --region REGION --model-id MODEL \
  --messages '[{"role":"user","content":[{"text":"Reply with just: ok"}]}]' --inference-config '{"maxTokens":5}'
printf 'LJ_BACKEND=bedrock\nLJ_AWS_PROFILE=PROFILE\nLJ_AWS_REGION=REGION\nLJ_MODEL=MODEL\n' > "$HOME/Library/Application Support/LectureJockey/config"
```

`MODEL` is a Bedrock inference profile such as `us.anthropic.claude-haiku-5-5`. If the call says the model is "not available for this account", the user has to accept its AWS Marketplace offer in the Bedrock console first.

### Option 3: Local model

Check at least 6 GB are free, then:

```sh
brew install ollama
brew services start ollama          # starts at login; uses memory only while a model is loaded
ollama pull qwen3:4b-instruct        # 2.5 GB
printf 'LJ_BACKEND=ollama\nLJ_MODEL=qwen3:4b-instruct\n' > "$HOME/Library/Application Support/LectureJockey/config"
```

### Option 4: No model

```sh
printf 'LJ_BACKEND=none\n' > "$HOME/Library/Application Support/LectureJockey/config"
```

## 5. Install the app and start it at login

LectureJockey runs as a small background app (no window, no Dock icon) that starts at login and works while Wispr Flow is running.

```sh
scripts/make-signing-cert.sh    # once per Mac: a local signing certificate, so updates keep their permissions
scripts/build-app.sh            # builds, signs and installs ~/Applications/LectureJockey.app
open ~/Applications/LectureJockey.app
~/Applications/LectureJockey.app/Contents/MacOS/lecturejockey login-item on
~/Applications/LectureJockey.app/Contents/MacOS/lecturejockey log      # first lines: which model is on, Wispr Flow running
```

Then bring up all the permissions together, so none interrupts a video later. Let the user know a few macOS prompts are about to appear, that LectureJockey needs all of them to work, and that clicking **Allow** on each is all it takes. QuickTime Player opens for a moment and closes again, and they may hear a brief, faint hiss while the audio permission is tested.

```sh
open -n -W --stdout /tmp/lj-permissions.txt --stderr /tmp/lj-permissions.txt \
  ~/Applications/LectureJockey.app --args permissions
cat /tmp/lj-permissions.txt
```

It must run through `open` like this, so macOS asks on LectureJockey's behalf. Each line says `ok` or `FAIL` with where to fix it in System Settings, and the last line is `all permissions granted` when everything is in place. macOS does not let apps read the System Audio Recording setting, so the check plays that faint test signal once and listens for it. For anything marked `FAIL`, the user can switch it on at the place named, and you run the check again.

The log's first line names the model, for example `model anthropic claude-haiku-5-5`. If it says `model off: ...`, fix what it names (usually the key or the AWS profile), then restart the app: `pkill -f LectureJockey.app; open ~/Applications/LectureJockey.app`.

The permissions it asks for (remembered across updates, because every build is signed with the same local certificate; if Chrome or QuickTime control turns out to be missing later, LectureJockey asks for it again):
- **LectureJockey wants to control Google Chrome** (and **QuickTime Player**): to pause, seek and change speed.
- **System Audio Recording**: for lowering videos embedded from other sites while the user talks, and for transcribing videos without captions. It hears the browser's or player's own sound, never the microphone.
- Possibly **Speech Recognition**, the first time a video is transcribed on the Mac.

To update later: `git pull && scripts/build-app.sh` (it quits the running app), then `open ~/Applications/LectureJockey.app`. To stop starting at login: `... lecturejockey login-item off`.

For debugging, `.build/release/lecturejockey watch` runs it in a terminal instead (quit the app first; only one copy can run).

## 6. Check it works

1. Play any YouTube video in Chrome. Within a few seconds the log shows `transcript: youtube:... N lines`.
2. With Chrome in front, dictate **"2x"** with Wispr Flow. The video speeds up and the log shows `rate 2x (grammar)`.
3. Dictate **"skip the intro"**. With a model configured, the log shows `(model ... ms, transcript)` and the video jumps.
4. Dictate **"go back to where I was"**. It returns.

If a step fails, the log says why (`~/Applications/LectureJockey.app/Contents/MacOS/lecturejockey log`). Common causes:

| Log line | Fix |
|---|---|
| `Chrome blocks JavaScript from AppleScript` | step 3 |
| `skip: target app ... is not a supported player` | dictate with Chrome or QuickTime in front |
| `skip: not a command` | the phrase was not understood; try a plainer one, or check a model is on |
| `model off: no AWS credentials for profile ...` | the AWS profile name in the config |
| `Anthropic HTTP 401` | the Keychain key: rerun the `security add-generic-password` command |
| `Ollama HTTP` / connection refused | `brew services start ollama` |

## What it reads and sends

- It reads new rows of Wispr Flow's local history database to see what was just dictated. Everything stays on the Mac.
- When a dictation into Chrome or QuickTime isn't one of the built-in phrases, that one sentence, the player's position and the video's transcript go to the chosen model (Anthropic or AWS), unless the model is local.
- Transcripts are saved in `~/Library/Application Support/LectureJockey/transcripts/`.
