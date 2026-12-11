# What jupynvim downloads, and how it is checked

jupynvim downloads three helper programs from its [releases page](https://github.com/sheng-tse/jupynvim/releases) and runs them on your machine. This page says how each download is checked first, what the messages mean, and how to avoid the downloads altogether.

To report a security problem, see [SECURITY.md](../SECURITY.md).

A few words used below:

- The **backend** is `jupynvim-core`, the program that reads notebooks and talks to kernels. The **library** is `libjupynvim`, which Neovim loads to draw images. The **web helper** is `jupynvim-web`, which draws outputs that need a browser.
- A **prebuilt** is one of those three, already built for your kind of computer. An **asset** is any file of a release.
- A **signature** is a small file that proves another file came from this project and wasn't changed since. It is made with a secret **key** that only the project's release process can use, and it is checked with the matching public key, which comes with the plugin.
- **SHA-256** is a checksum, a short fingerprint of a file that changes when the file does. **Ed25519** is the kind of key the signatures use.
- The **release workflow** is the script on GitHub that builds a release. An **attestation** is GitHub's own signed note saying which workflow built a file.

## How a download is checked

The installer, whether it runs from a build hook, `:JupynvimInstall` or the first time a notebook opens, downloads `jupynvim-core` and the library `libjupynvim` from the GitHub release over HTTPS, then runs or loads them. Every asset of a release is signed in the release workflow with an Ed25519 key kept in a protected GitHub environment, and its signature is published beside it as `<asset>.sig`. Before an asset is run or loaded, the installer checks its signature with `ssh-keygen -Y verify` against the keys in `keys/allowed_signers`, which comes with the plugin. A signature covers the asset's exact bytes and the release tag, so a file that was changed, a file from another release and a file another key signed all fail the check. A good install shows `jupynvim: signature verified`.

A missing or bad signature is refused, and so is every download on a machine that cannot check one: one with no `ssh-keygen`, or one older than OpenSSH 8.1. A refused `jupynvim-core` is then built from source with cargo by the build hook or `:JupynvimInstall`, unless a Ctrl-C stopped the download of its signature; otherwise you get a message that names the release and what failed. A refused library is not installed, and jupynvim runs without it.

Each release also publishes `SHA256SUMS`, the SHA-256 of every asset, and its signature, `SHA256SUMS.sig`, for people who compare checksums by hand. The installer does not use them: each asset's own signature already covers its bytes. A release also carries a GitHub build provenance attestation, so the GitHub CLI can confirm that a file was built by this repository's release workflow:

```sh
gh attestation verify <file> --repo sheng-tse/jupynvim
```

## Check a file yourself

To check a downloaded asset yourself, put its `.sig` beside it and run this in the plugin's directory, with `<version>` the release's version without the `v` (`0.5.0` for `v0.5.0`) and `<asset>` the downloaded file:

```sh
ssh-keygen -Y verify -f keys/allowed_signers -I jupynvim-release -n jupynvim-release-v<version> -s <asset>.sig < <asset>
```

A good signature prints `Good "jupynvim-release-v<version>" signature for jupynvim-release with ED25519 key SHA256:...` and exits 0; any other answer means the file is not the one the release signed.

The release key is rotated in `keys/allowed_signers`: the key that signs new releases goes on a plain line with no option (OpenSSH 8.1 to 8.6 skip a line that has one), and a retired key keeps its line with a `valid-before` date, after which nothing it signed verifies.

## Run only what you built

If you would rather not run the prebuilt `jupynvim-core`, point `core_path` at a binary you built yourself, or build from source (the installer falls back to `cargo build` on unsupported platforms). `core_path` covers only `jupynvim-core`: the library prebuilt still comes with every core, from build hooks, `:JupynvimInstall`, the first notebook open and a feature's first use. To run no prebuilt code at all, set `auto_install = false` and either build both with `cargo build --release` in `core/` (and skip the build hook and `:JupynvimInstall`, which fetch the prebuilts), or point `core_path` at your own build and turn the library off with `native = false`. A remote then runs only what you put there, or what `dev_core` or `local_core` uploads.

## The library

The library prebuilt, `libjupynvim`, loads into Neovim's own process, so once its signature verifies it must also load in a separate Neovim and report the plugin's version and a compatible interface before it is moved into place. A library that fails any of these checks is never installed, jupynvim runs without it, and a refusal by the background install is shown in a one-line notice.

On a machine that cannot check signatures at all (an `ssh-keygen` older than OpenSSH 8.1, or none), the library is not downloaded, and the first notebook says so once: `jupynvim: libjupynvim not checked here; build it, or native = false`. There are two ways on: build the library yourself with `cargo build --release` in `core/`, or turn it off with `native = false` in `setup()`; the editor works without it, with PNG images only. The verdict is kept with the `ssh-keygen` and the `keys/allowed_signers` it was found with, so later sessions say nothing, and the first notebook after either of them changes (an OpenSSH upgrade, for example) checks again. `:JupynvimInstall` asks again whatever is kept.

## The web helper

The web engine's helper prebuilt, `jupynvim-web`, is checked the same way: its signature must verify against `keys/allowed_signers` and it must report the plugin's version before it is moved into place; one that fails is never installed, and only the web engine goes without it. A refusal by the background install is shown in a one-line notice, and on a machine that cannot check signatures the web engine's first use says so once: `jupynvim: jupynvim-web not checked here; build it or disable web` (build it with `cargo build --release -p jupynvim-web` in `core/`, or set `web = { enabled = false }` in `setup()`).

## What the messages mean

`<asset>` is the file, `<tag>` the release, and `<why>` the reason. `:checkhealth jupynvim` puts the most important one first, `prebuilt downloads are refused: <why>`, with a line of advice.

### Your computer can't check downloads

The message is `jupynvim: release downloads cannot be checked here (<why>). Refusing <asset> from <tag>.` These are the reasons:

| Reason | What to do |
|---|---|
| `ssh-keygen not found; it comes with OpenSSH 8.1 or newer` | Install OpenSSH |
| `this ssh-keygen cannot check signatures; OpenSSH 8.1 or newer is needed, and it said: <its first line>` | Update OpenSSH |
| `ssh-keygen gave no answer within <N> ms` | The computer was too busy. Run `:JupynvimInstall` again |
| `the signature self-test could not write its files in <dir>` | The folder for temporary files is full or can't be written to. Free some space, or set `TMPDIR` to another folder |
| One that names `keys/allowed_signers` | The plugin's list of keys is missing or was changed. Install the plugin again |

### A file isn't accepted

| Message | What it means |
|---|---|
| `jupynvim: <tag> publishes no signature for <asset>. Refusing it.` | The release has no signature for this file |
| `jupynvim: <asset> from <tag> failed its signature check (<why>). Refusing it.` | The file isn't the one this project published. If it happens again, please [report it](../SECURITY.md) |
| `jupynvim: the signature of <asset> from <tag> could not be downloaded (<why>). Refusing it.` | The connection failed. Try again |
| `could not store <asset> in <dir>: <curl's line>` | The disk is full, or the folder can't be written to |
| `jupynvim: could not store <asset>.sig from <tag> in <dir>: <curl's line>. Refusing <asset>.` | The same, for the signature |

### The backend wasn't installed

| Message | What to do |
|---|---|
| `jupynvim: could not install the prebuilt jupynvim-core of <tag> (<why>). Run :JupynvimInstall to build it with cargo, or set core_path.` | Run `:JupynvimInstall`. It builds the backend on your computer, which needs [Rust](https://rustup.rs) |
| `jupynvim: no prebuilt jupynvim-core of <tag> could be installed (<why>) and cargo is not on PATH. Install a Rust toolchain and run :JupynvimInstall, or set core_path.` | Install Rust, then run `:JupynvimInstall` |

### You pressed Ctrl-C

Stopping the download of the backend or its signature stops the whole install. Nothing is built, and the library and the web helper aren't downloaded either. Run `:JupynvimInstall` when you want to go on.

| Message | When you see it |
|---|---|
| `jupynvim: the download of <asset>.sig from <tag> was interrupted. Refusing <asset>.` | Right away, when it was the signature |
| `jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>). Run :JupynvimInstall to install it, or set core_path.` | When you open a notebook |
| `jupynvim: the prebuilt jupynvim-core of <tag> was not installed (<why>); the install stopped there.` | From `:JupynvimInstall` or your plugin manager |

There, `<why>` is `the download of <asset> was interrupted` or `the download of <asset>.sig was interrupted`.
