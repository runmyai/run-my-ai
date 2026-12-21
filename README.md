<p align="center">
  <img src="docs/images/run-my-ai.png" alt="Run My AI" width="720">
</p>

<p align="center"><b>The best local AI experience. Powered by <a href="https://github.com/runmyai/tokenwing">TokenWing</a>.</b></p>

<p align="center">
  <a href="https://github.com/runmyai/run-my-ai/releases">Download</a> ·
  <a href="https://github.com/runmyai/run-my-ai">⭐ Star us on GitHub</a> ·
  <a href="https://github.com/sponsors/HarinManiK">❤️ Sponsor</a>
</p>

<p align="center">
  <a href="https://github.com/runmyai">GitHub</a> ·
  <a href="https://discord.gg/BfpvUFp58">Discord</a> ·
  <a href="https://www.youtube.com/@RunMyAI">YouTube</a> ·
  <a href="https://x.com/runmyai7">X</a> ·
  <a href="https://www.linkedin.com/company/run-my-ai">LinkedIn</a> ·
  <a href="https://huggingface.co/runmyai">Hugging Face</a>
</p>

<p align="center"><b>Download:</b> <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-x64.exe">Windows</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-arm64.exe">Windows on ARM</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-x64.AppImage">Linux</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-arm64.AppImage">Linux on ARM</a> · macOS coming soon</p>

<p align="center"><img src="docs/images/demo-ling.gif" alt="Run My AI running Ling 3.0 Flash on a laptop" width="960" height="600"></p>

<p align="center"><b>Ling 3.0 Flash on a laptop</b><br>124B parameters, MXFP4 and 262k context, on a laptop with a 12 GB GPU and 32 GB of RAM. The model file is 70 GB.</p>

## The model you want. On the machine you have.

- **The model you want.** Big models, not a smaller stand-in, on the computer you already have.
- **Fast enough to use.** Speeds you can work with every day.
- **Private.** Everything runs on your machine. Nothing you type leaves it.
- **No limits, no bill.** No usage caps, no subscription. Free.

## What's in the app

- **A simple desktop app.** No command line, no setup files: it sets up the engine for your PC, then you download a model and start chatting.
- **An AI that works on your PC.** It reads and edits files, runs commands and keeps long tasks going in the background. Project chats work in the folder you pick. When a command needs your password, it asks you, and it can save it for next time. One click takes back what it changed.
- **Skills.** Add skills from [skills.sh](https://skills.sh) in the Store, or from a link. The app installs what a skill needs with it, and saves the keys a skill asks for with your passwords.
- **Images.** Attach pictures and PDFs to your messages for models that can see them.
- **A model store.** Every supported model in one place, ready to download. A dropped connection picks up where it stopped.
- **Tuned to your PC.** After a model downloads, the autotuner measures your processor, graphics card and SSD, and picks the settings that run it fastest on your machine.
- **Your PC stays smooth.** The engine auto-adjusts to your free RAM: it gives memory back when your other apps need it and takes it again when they're done. Whatever doesn't fit is read from your SSD.
- **A benchmark for your PC.** Measure how fast each model replies and reads long prompts on your machine, at the context length and cache type you pick.
- **Serve mode.** Use the models from your own tools through an OpenAI-compatible API, protected with an API key.

## Get it

Download the file for your system from [Releases](https://github.com/runmyai/run-my-ai/releases) and open it. Setup looks at your machine and suggests the engine build for it. You can change that choice. Then pick a model: once it is downloaded, the app tunes itself to your PC, and you can start chatting.

## Models

| Model | What it is | File |
|---|---|---|
| [Flint 40B](https://huggingface.co/runmyai/Flint-40B-TokenWing) | Coding model by Recursive. 40B total, about 2.5B active per token. | UD-Q4_K_XL, about 25 GB |
| [Ling 3.0 Flash](https://huggingface.co/runmyai/Ling-3.0-Flash-TokenWing) | 124B total, 5.1B active per token, 262k context, by Ant Group | MXFP4, about 70 GB |
| [Qwen 3.8 Flash Next](https://huggingface.co/runmyai/Qwen3.8-Flash-Next-TokenWing) | 180B total, 6B active per token, 262k context, by Alibaba | 3.5 bpw by Grawnch, about 84 GB with its n-gram table |
| [Qwen4 35B A3B](https://huggingface.co/runmyai/Qwen4-35B-A3B-TokenWing) | 35B total, 3B active per token, up to 1M context, sees images, by Alibaba. Most of a long chat's memory can live on your SSD. | UD-Q4_K_XL by Unsloth, about 37 GB with its n-gram table |

## Roadmap

- **macOS on Apple Silicon.**
- **Connectors** to the services you use, and **packages** that add features such as web search, plan mode and a fully offline mode.
- **Video input.**
- **More models.** Next: Inkling 2 Mini.

## FAQ

**Does it change the model's answers or skip experts?**<br>
No. Every expert the model picks is computed, with its full weights in the file's own quantization: no expert skipping, no top-k cut. Computers round numbers slightly differently depending on the order they add them in, so no two engines give bit-identical results. Even llama.cpp gives slightly different results from itself when you only change its batch size. We measured ours against llama.cpp: the difference is no bigger than that.

**What SSD do I need?**<br>
We suggest an NVMe SSD on PCIe 3.0 or above.

**Will it wear out my SSD?**<br>
No. SSDs wear when they're written, not when they're read. That's why every SSD's endurance rating counts terabytes written (TBW) and nothing else. Running a model only reads.

**Can I use it with Hermes Agent, Pi or my own tools?**<br>
Yes. Run My AI has a serve mode with an OpenAI-compatible API. Hermes Agent, Pi, or any tool that can use an OpenAI-compatible endpoint can use the models it runs.

**Is it free?**<br>
Yes. No usage caps, no subscription, and the code is open source under the MIT licence.

**Does it send anything?**<br>
Your chats never leave your PC. The Store's lists of models and skills come from runmyai.org, and skills download from their own GitHub pages. If you leave "Share benchmark results and app stats" on (you can turn it off at first start or in Settings), the app and its engine each send a small anonymous record once a day: a random install id, the app and engine versions, the system, the processor and graphics cards, and the names of the models you downloaded. It also sends a note when a model or engine download finishes, and your Benchmark results when you run one. Once a day it asks runmyai.org whether a new version is out, sending only the app's version and system.

## Help with anything

Code, ideas, design, docs: improve or add whatever you'd like. See [Contributing](CONTRIBUTING.md).

## Build it yourself

[Building](docs/building.md) has the steps, and [App design](docs/app-design.md) explains how the code is put together.

## License

[MIT](LICENSE). The Run My AI and TokenWing names and logos are not part of the licence, so a fork needs its own name.
