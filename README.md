# Neovim Config — Agent Pair-Programming Dotfiles

A Neovim 0.10+ configuration built for working live alongside coding agents (**Claude Code**, **Antigravity (`agy`)**, **Codex**). Watch agent edits stream into your editor in real time, flip through touched files via Harpoon, review clean side-by-side diffs, ask questions or get explanations on any line asynchronously, and apply targeted live steers without breaking your flow.

## Highlights

- **Live Agent Follow (`<Space>pp`)** — Watches your repo via `uv` `fs_event` + async `git status` fallback, opens the latest edited file automatically, pulses only newly written lines for 2.2s, and shows a compact top-right **Live Pass Card** HUD.
- **Per-Pass Harpoon Sync** — Automatically adds files touched during an agent run to Harpoon (`<Space>1`–`9`) and clears previous slots when a new implementation pass starts (new commit or idle gap). `vim-rooter` and Harpoon are anchored strictly to `.git` so nested `package.json` subdirectories never split your Harpoon list.
- **Full-Path + Treesitter Breadcrumbs** — Displays `repo › path › file › symbol` in the winbar while following so you always know where you are in the codebase.
- **Live NERDTree Sync** — Automatically refreshes NERDTree in the background when files or folders are created, renamed, or deleted on disk (even when PairFollow is off) and reveals newly created nested files.
- **Ask, Explain & Live Steer (`pa` / `pe` / `ps`)** —
  - `<Space>pa` **Ask** any question about a line or visual selection (async, read-only with `Read`/`Grep`/`Glob` codebase lookup).
  - `<Space>pe` **Explain** what a line/selection/diff hunk does and flag edge cases.
  - `<Space>ps` **Steer** live — applies a focused edit asynchronously to disk and reloads cleanly so `u` undoes it (or press `<C-s>` to queue / send to a tmux pane).
  - Switch harness & model anytime via `:Pair model` (or `m` inside the Pair Hub / Explain popup).
- **Catppuccin Mocha Diffview Review (`<Space>pr`)** — Side-by-side review via `diffview.nvim` (auto-detects working tree changes → branch diff → last commit). Brand-new files keep full Treesitter syntax colors with zero green haze; modified files use soft rose/green diff tints.
- **JS/TS Go-to-Definition (`gd` / `gy`)** — Preconfigured `coc.nvim` + `coc-tsserver` with local workspace `tsdk` support for `.ts`, `.tsx`, `.mts`, and `.mjs` repos.

## Quick Start

### Prerequisites

- **Neovim** `>= 0.10`
- **Git** & **ripgrep** (for Telescope live grep)
- **Node.js** `>= 18` (for `coc.nvim` / `coc-tsserver`)
- *(Optional)* One or more AI CLIs on `PATH`: `claude`, `agy`, or `codex` (for `<Space>pa`, `<Space>pe`, `<Space>ps`)
- *(Optional)* A [Nerd Font](https://www.nerdfonts.com/) for icons

### Install

```bash
# Back up any existing config
mv ~/.config/nvim ~/.config/nvim.bak

# Clone this repo
git clone https://github.com/saltoriousSIG/neovim-config ~/.config/nvim

# Launch Neovim — packer.nvim bootstraps and installs plugins automatically
nvim
```

On first launch, let Packer finish installing plugins, then restart Neovim (`coc.nvim` will automatically install `coc-tsserver` via `g:coc_global_extensions`).

## Keymaps

Leader key is `<Space>`.

### Live Pair-Programming (`<Space>p*`)

| Key | Mode | Action |
| --- | --- | --- |
| `<Space>pp` | Normal | Toggle live agent follow ON / OFF |
| `<Space>pt` | Normal | Open interactive **Pair Hub** (touched files, steer notes, pause, model picker, tmux target, clear) |
| `<Space>pr` | Normal | Toggle side-by-side **Diffview** review |
| `<Space>pa` | Normal / Visual | **Ask** the async sidekick about the current line or selection |
| `<Space>pe` | Normal / Visual | **Explain** the current line, selection, or diff hunk |
| `<Space>ps` | Normal / Visual | **Steer** the current line or selection with a live async edit |

Everything is also accessible through `:Pair` with tab completion:

```vim
:Pair                  " Toggle live follow
:Pair hub              " Open Pair Hub
:Pair review [ref]     " Open Diffview (auto-detects working tree / branch / HEAD~1..HEAD)
:Pair model [cli mdl]  " Pick or set AI CLI & model (e.g. :Pair model claude sonnet)
:Pair ask              " Ask about current line
:Pair explain          " Explain current line
:Pair steer            " Steer current line
:Pair pause            " Pause / resume auto-jump while still tracking files
:Pair clear            " Clear current pass, Harpoon marks, and steer notes
```

### Navigation, Files & LSP

| Key | Mode | Action |
| --- | --- | --- |
| `<Space>e` | Normal | Toggle NERDTree file sidebar |
| `<Space>f` | Normal | Telescope find files |
| `<C-t>` | Normal | Telescope live grep |
| `<Space>m` | Normal | Harpoon quick menu |
| `<Space>a` | Normal | Harpoon mark current file |
| `<Space>1`–`9` | Normal | Jump to Harpoon slot 1–9 |
| `<Space>nf` / `<Space>pf` | Normal | Next / previous Harpoon file |
| `gd` / `gy` | Normal | Go to definition (`coc.nvim`) |
| `gw` / `gr` | Normal | Type definition / references (`coc.nvim`) |
| `K` | Normal | Hover documentation |
| `[g` / `]g` | Normal | Previous / next diagnostic |
| `<Space>lr` / `<Space>lf` | Normal | Rename symbol / format selection (`coc.nvim`) |
| `<Space>u` | Normal | Toggle Undotree |
| `<Space>gs` | Normal | Git status (`vim-fugitive`) |
| `jk` | Insert | Exit Insert mode |

## Structure

```text
.
├── init.lua                   # Entrypoint
├── coc.vim                    # CoC keymaps & auto-installed extensions
├── coc-settings.json          # tsserver config (local tsdk, 4GB heap, ESM defaults)
└── lua/config/
    ├── pair_follow.lua        # Live agent follower, HUD, Hub, Ask/Explain/Steer, Diffview, NERDTree sync
    ├── plugins.lua            # Packer plugin declarations
    ├── options.lua            # Editor options & .git-anchored vim-rooter
    ├── keymaps.lua            # Core navigation, Telescope, Undotree, Fugitive maps
    ├── harpoon.lua            # Git-root-anchored Harpoon keymaps
    ├── colorscheme.lua        # Catppuccin (transparent Normal)
    ├── treesitter.lua         # Treesitter highlighting & indent
    ├── telescope.lua          # Telescope defaults & mappings
    ├── gitsigns.lua           # Git gutter signs
    ├── cmp.lua                # nvim-cmp & LuaSnip completion
    ├── autopairs.lua          # nvim-autopairs
    └── comment.lua            # Comment.nvim
```

## Credits & Attribution

This configuration was originally forked from and inspired by:

- **[LunarVim/Neovim-from-scratch](https://github.com/LunarVim/Neovim-from-scratch)** by [Chris@Machine](https://github.com/ChristianChiarulli) — foundational modular Lua setup (`options`, `keymaps`, `plugins`, `cmp`, `telescope`, `treesitter`, `gitsigns`, `autopairs`, `comment`).
- **[ThePrimeagen/init.lua](https://github.com/ThePrimeagen/init.lua)** & **[ThePrimeagen/harpoon](https://github.com/ThePrimeagen/harpoon)** by [ThePrimeagen](https://github.com/ThePrimeagen) — Harpoon workflow, Undotree, Fugitive, and LSP keybinding inspiration.

Built on top of great community plugins including [catppuccin/nvim](https://github.com/catppuccin/nvim), [sindrets/diffview.nvim](https://github.com/sindrets/diffview.nvim), [neoclide/coc.nvim](https://github.com/neoclide/coc.nvim) (+ [coc-tsserver](https://github.com/neoclide/coc-tsserver)), [preservim/nerdtree](https://github.com/preservim/nerdtree), [airblade/vim-rooter](https://github.com/airblade/vim-rooter), [nvim-telescope/telescope.nvim](https://github.com/nvim-telescope/telescope.nvim), [nvim-treesitter/nvim-treesitter](https://github.com/nvim-treesitter/nvim-treesitter), and [lewis6991/gitsigns.nvim](https://github.com/lewis6991/gitsigns.nvim).
