<p align="center">
  <img src="docs/images/run-my-ai.png" alt="Run My AI" width="720">
</p>

<p align="center"><b>The best local AI experience. Powered by <a href="https://github.com/runmyai/tokenwing">TokenWing</a>.</b></p>

<p align="center">
  <a href="https://runmyai.org">Website</a> ·
  <a href="https://runmyai.org/download">Download</a> ·
  <a href="https://github.com/runmyai/run-my-ai">⭐ Star us on GitHub</a> ·
  <a href="https://github.com/sponsors/HarinManiK">❤️ Sponsor</a>
</p>

<p align="center">
  <a href="https://github.com/runmyai">GitHub</a> ·
  <a href="https://runmyai.org/discord">Discord</a> ·
  <a href="https://www.youtube.com/@RunMyAI">YouTube</a> ·
  <a href="https://x.com/runmyai7">X</a> ·
  <a href="https://www.linkedin.com/company/run-my-ai">LinkedIn</a> ·
  <a href="https://huggingface.co/runmyai">Hugging Face</a>
</p>

<p align="center"><b>Download:</b> <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-x64.exe">Windows</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-arm64.exe">Windows on ARM</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-x64.AppImage">Linux</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-arm64.AppImage">Linux on ARM</a> · macOS is on the roadmap</p>

<p align="center"><img src="docs/images/demo-ling.gif" alt="Run My AI running Ling 3.0 Flash on a laptop" width="960" height="600"></p>

<p align="center"><b>Ling 3.0 Flash on a laptop</b><br>124B parameters, MXFP4 and 262k context, on a laptop with a 12 GB GPU and 32 GB of RAM. The model file is 70 GB.<br>~50 tokens per second decode, ~1,000 tokens per second prefill.</p>

Run My AI is a simple desktop app that brings powerful AI models to your own machine. Private, free and unlimited. Inside is [TokenWing](https://github.com/runmyai/tokenwing), the inference engine we built to run models larger than your memory.

## Why we built it

**Cloud models:** You pay for a subscription, but get limited usage per week. Use it a lot, and you hit the limit. Use it a little, and you still pay for the whole month. Either way, you give up your privacy: your chats, photos, files and code all leave your machine.

**The solution is local AI:** No usage limits, completely free, full privacy, works offline.

But it has two catches, and we built a solution for both.

| The catch | What we built |
|---|---|
| To run really good AI models, you need lots of RAM and VRAM. | **TokenWing:** an inference engine that keeps a large part of the model on your SSD instead, without a huge speed hit. |
| You have to set it all up yourself. Download a model, connect it to an inference engine, tune it for your machine, then find a harness, set it up and get it all working together. | **Run My AI:** a simple desktop app that has everything. A store to download models from, our fast TokenWing engine, an autotuner and a harness. |

## Get started

1. **Open Run My AI.** [Download it](https://runmyai.org/download) for Windows or Linux. On Windows, open the `.exe`: it installs itself and starts. On Linux, make the AppImage executable (`chmod +x`) and open it.
2. **Download a model** from the Store. Right after, the autotuner measures your PC and picks the settings.
3. **Start using it.** Chat, or give it work to do.

## What's in the app

- **TokenWing engine.** Runs models larger than your memory. It predicts which experts the model needs next, and loads them from your SSD before they're needed.
- **Chat.** Add images, documents and other files. Pause a reply and resume it from the same word. Old chats go on without the model reading all of them again.
- **Harness.** Agentic work, right in the app. It's based on [Pi](https://pi.dev) and minimal on purpose: it reads and edits files, runs commands, and keeps long jobs going in the background. Open a folder as a project, and rewind when you want to take changes back.
- **Skills.** From [skills.sh](https://skills.sh), right in the Store. What a skill needs is installed with it.
- **Store.** Every supported model in one place. If the connection drops, a download goes on where it stopped.
- **Autotuner.** Measures your PC and picks the best settings for it.
- **Elastic RAM consumption.** When your other apps need more RAM, the engine gives some back, and takes it again when it's free. Your PC stays responsive while the model runs.
- **Hosting.** Use your model in your own apps and on your other devices, on localhost, over Wi-Fi or over the internet, through an OpenAI-compatible API protected with a key.
- **Command line.** `runmyai` manages and hosts models from the terminal.

[See everything in the app](https://runmyai.org/features)

## Models

| Model | By | Size | Context | Input | File |
|---|---|---|---|---|---|
| [Qwen4 35B A3B](https://huggingface.co/runmyai/Qwen4-35B-A3B-TokenWing) | Alibaba | 35B total, 3B active | 1M | Text and images | UD-Q4_K_XL by Unsloth, about 37 GB with its n-gram table |
| [Qwen 3.8 Flash Next](https://huggingface.co/runmyai/Qwen3.8-Flash-Next-TokenWing) | Alibaba | 180B total, 6B active | 262k | Text and images | 3.5 bpw by Grawnch, about 84 GB with its n-gram table |
| [Ling 3.0 Flash](https://huggingface.co/runmyai/Ling-3.0-Flash-TokenWing) | Ant Group | 124B total, 5.1B active | 262k | Text | MXFP4, about 70 GB |
| [Flint 40B](https://huggingface.co/runmyai/Flint-40B-TokenWing) | Recursive | 40B total, about 2.5B active | 262k | Text | UD-Q4_K_XL by Unsloth, about 25 GB |

## Where we're going

We want to provide the best local AI experience: simple, fast, private, and no usage limits. The app grows with what people need, so there's no strict order. The harness stays light and minimal, and you add what you need: a package gives it a new ability, and a connector links it to a service you already use. The Store opens for both in an update, and anyone can build one, anytime.

What we'd love to have next:

- **App and harness:** video input, moving chats to another PC, a live engine view, adding skills, packages and connectors from a link, better context management, better pause, resume and steering, undo and branches, macOS.
- **Packages:** web search, plan mode and build mode, to-do lists, ask questions, browser use, computer use, remote control, voice chat, memory across chats, scheduled tasks, offline mode.
- **Connectors:** mail, calendar, notes, cloud storage, GitHub, messaging, tasks and projects, smart home, and any other service you use.

The full checklist is on [Build it with us](https://runmyai.org/roadmap). The engine's own plans are in the [TokenWing](https://github.com/runmyai/tokenwing#where-were-going) repository.

## FAQ

**Why is it fast even when the model is bigger than my memory?**<br>
Because of predictive prefetching. TokenWing, the engine inside, works out which parts of the model come next and loads them from your SSD into memory ahead of time. When the model gets to them, they're already there.

**Does it change the model's answers?**<br>
No. We run the model the way it should be run. No expert skipping, and no other shortcuts that lower the quality. Our bar for quality is high: our speed doesn't come from shrinking models all the way down to 2-bit.

**How much memory do I need?**<br>
These are the minimum requirements we suggest for usable speeds. With less, it still runs, only slower. With more, any model gets faster.

| Model size | RAM | Graphics card |
|---|---|---|
| 35-40B | 16 GB | Not needed |
| 120B-class | 24 GB | 6 to 8 GB |

**What SSD do I need?**<br>
We suggest an NVMe SSD on PCIe 3.0 or above.

**Which systems are supported?**<br>
Windows and Linux, on x64 and ARM, with NVIDIA or AMD graphics cards, one or several, or without a graphics card. macOS on Apple Silicon is not supported yet. It is on the roadmap.

**Will it wear out my SSD?**<br>
No. SSDs wear from writing, negligibly from reading. TokenWing only reads experts from your SSD, and barely writes anything to it.

**Can I use it with other harnesses or my own apps?**<br>
Yes. You can host a model right from the app or from its command line. Any harness or app that works with an OpenAI-compatible API can then use it.

**Is it free and open source?**<br>
Yes, both the app and the engine.

**Does it send anything from my PC?**<br>
We never see your chats or what you use your AI for. Only if you approve, the app shares performance data, usage data and crash reports. It asks you at the first start, nothing is ticked for you by default, and you can change it anytime in Settings. It always sends that it was used today, so we know how many people use it. All of it is anonymous, and the full list is on [What's shared](https://runmyai.org/data).

**Where can I get help or give feedback?**<br>
Join our [Discord](https://runmyai.org/discord), [write to us](https://runmyai.org/community), or use the Send feedback button in the app's title bar.

## Contributing

Pick something from the [checklists](https://runmyai.org/roadmap) or build your own idea, and send a PR. The checklists show what we'd love to have next, and with your help, we'll get there sooner. If there's something you think Run My AI should have, you're welcome to build it. Good work that fits our direction gets accepted, and we continue building on it.

[Contributing](CONTRIBUTING.md) has the details, [Building](docs/building.md) has the steps to build the app yourself, and [App design](docs/app-design.md) explains how the code is put together.

## License

[MIT](LICENSE), and what you send is shared under the same license. The Run My AI and TokenWing names and logos are not included, so a fork needs its own name.
