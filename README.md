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
  <a href="https://runmyai.org/discord">Discord</a> ·
  <a href="https://www.youtube.com/@RunMyAI">YouTube</a> ·
  <a href="https://x.com/runmyai7">X</a> ·
  <a href="https://www.linkedin.com/company/run-my-ai">LinkedIn</a> ·
  <a href="https://huggingface.co/runmyai">Hugging Face</a>
</p>

<p align="center"><b>Download:</b> <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-x64.exe">Windows</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-windows-arm64.exe">Windows on ARM</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-x64.AppImage">Linux</a> · <a href="https://github.com/runmyai/run-my-ai/releases/latest/download/RunMyAI-linux-arm64.AppImage">Linux on ARM</a> · macOS coming soon</p>

## What is Run My AI?

Run My AI is a simple desktop app that aims to give you the best local AI experience. It's easy to use, fast and nice to look at, with a lightweight harness you can personalize. A model store, our TokenWing engine and an autotuner are built in, so you just open the app, download a model and start using it. Private, free and unlimited.

- **Fast enough to use.** Speeds you can work with every day.
- **Private.** Everything runs on your machine. Nothing you type leaves it.
- **No limits, no bill.** No usage caps, no subscription. Free.

## Runs models larger than your memory

Inside is [TokenWing](https://github.com/runmyai/tokenwing), the inference engine we built. It keeps a large part of the model on your SSD, and streams the routed experts to memory just before they're needed. So a model doesn't have to fit in your memory, and it still runs without a huge speed hit. [How it works →](https://runmyai.org/developers)

## What's in the app

- **TokenWing engine.** The inference engine inside. It runs models larger than your memory.
- **Chat.** Ask anything, and add images, documents and other files.
- **Harness.** Agentic work, right in the app. Based on Pi.
- **Store.** Models and skills in one place. Packages and connectors are coming.
- **Autotuner.** Measures your PC and picks the best settings for it.
- **Hosting.** Use your model in your apps and on your other devices. Host it on localhost, over Wi-Fi or over the internet, in a few clicks.

[See everything in the app →](https://runmyai.org/features)

<p align="center"><img src="docs/images/demo-ling.gif" alt="Run My AI running Ling 3.0 Flash on a laptop" width="960" height="600"></p>

<p align="center"><b>Ling 3.0 Flash on a laptop</b><br>124B parameters, MXFP4 and 262k context, on a laptop with a 12 GB GPU and 32 GB of RAM. The model file is 70 GB.</p>

## How to use it

1. **Open the app.** [Download it](https://runmyai.org/download) for Windows or Linux. The first setup looks at your PC and suggests the right engine build for it.
2. **Download a model** from the Store. The autotuner then picks the best settings for your PC.
3. **Just start using it.**

## Supported models

| Model | By | Size | Context | Input | File |
|---|---|---|---|---|---|
| [Qwen4 35B A3B](https://huggingface.co/runmyai/Qwen4-35B-A3B-TokenWing) | Alibaba | 35B total, 3B active | 1M | Text and images | UD-Q4_K_XL by Unsloth, about 37 GB with its n-gram table |
| [Qwen 3.8 Flash Next](https://huggingface.co/runmyai/Qwen3.8-Flash-Next-TokenWing) | Alibaba | 125B + 51B n-gram, 6B active | 262k | Text and images | 3.5 bpw by Grawnch, about 84 GB with its n-gram table |
| [Ling 3.0 Flash](https://huggingface.co/runmyai/Ling-3.0-Flash-TokenWing) | Ant Group | 124B total, 5.1B active | 262k | Text | MXFP4, about 70 GB |
| [Flint 40B](https://huggingface.co/runmyai/Flint-40B-TokenWing) | Recursive | 40B total, about 2.5B active | 262k | Text | UD-Q4_K_XL by Unsloth, about 25 GB |

## Where we're going

We want to provide the best local AI experience with Run My AI: simple, fast, private, and no usage limits. Coming next: video input, more packages and connectors, and support for macOS. [See the plan →](https://runmyai.org/roadmap#run-my-ai)

## Contributing

Pick something from the [checklists](https://runmyai.org/roadmap#run-my-ai) or build your own idea, and send a PR to [TokenWing](https://github.com/runmyai/tokenwing/blob/main/.github/CONTRIBUTING.md#how-a-change-gets-in) or [Run My AI](.github/CONTRIBUTING.md#how-a-change-gets-in) on GitHub. The checklists show what we'd love to have next, and with your help, we'll get there sooner. If there's something you think Run My AI should have, you're welcome to build it. Good work that fits our direction gets accepted, and we continue building on it.

## Learn more

| | |
|---|---|
| [Features](https://runmyai.org/features) | Everything in the app, part by part |
| [How it works](https://runmyai.org/developers) | How TokenWing runs models larger than your memory |
| [FAQ](https://runmyai.org/faq) | Memory, SSDs, quality and other common questions |
| [What people say](https://runmyai.org/what-people-say) | Tests, articles and projects by others |
| [What's shared](https://runmyai.org/data) | What the app sends, and what you can choose |
| [Terms of use](https://runmyai.org/terms) | What we do, what's up to you, and what we're not responsible for |
| [Building](docs/building.md) | Build it yourself |
| [App design](docs/app-design.md) | How the code is put together |
| [Security](.github/SECURITY.md) | Report a security problem |

## License

[MIT](LICENSE). The Run My AI and TokenWing names and logos are not included, so a fork needs its own name.
