require "config.options"
require "config.keymaps"
require "config.plugins"
require "config.colorscheme"
require "config.cmp"
require "config.telescope"
require "config.treesitter"
require "config.autopairs"
require "config.gitsigns"
require "config.comment"
require "config.harpoon"
require "config.pair_follow"

vim.cmd("source ~/.config/nvim/coc.vim")
-- Set gofmt command to goimports
vim.g.go_fmt_command = 'goimports'
-- Enable auto-format on save
vim.g.go_fmt_autosave = 1
