local opts = { noremap = true, silent = true }

-- Keep Harpoon anchored to the git repo root (prevents nested subdirs like cli/package.json
-- from splitting Harpoon marks across multiple project keys)
local function ensure_repo_cwd()
  local buf_path = vim.api.nvim_buf_get_name(0)
  local start_dir = (buf_path ~= "" and vim.bo.buftype == "" and vim.fn.filereadable(buf_path) == 1)
    and vim.fn.fnamemodify(buf_path, ":p:h")
    or vim.fn.getcwd()
  local git_marker = vim.fs.find(".git", { path = start_dir, upward = true })[1]
  if git_marker then
    local root = vim.fs.dirname(git_marker)
    if root and root ~= "" and vim.fn.isdirectory(root) == 1 and root ~= vim.fn.getcwd() then
      pcall(vim.cmd, "silent! cd " .. vim.fn.fnameescape(root))
    end
  end
end

local function with_repo(fn)
  return function()
    ensure_repo_cwd()
    fn()
  end
end

-- Remap space as leader key
vim.api.nvim_set_keymap("", "<Space>", "<Nop>", opts)
vim.g.mapleader = " "
vim.g.maplocalleader = " "

vim.keymap.set("n", "<leader>a", with_repo(function() require("harpoon.mark").add_file() end), opts)
vim.keymap.set("n", "<leader>m", with_repo(function() require("harpoon.ui").toggle_quick_menu() end), opts)
vim.keymap.set("n", "<leader>tc", with_repo(function() require("harpoon.cmd-ui").toggle_quick_menu() end), opts)

for i = 1, 9 do
  vim.keymap.set("n", "<leader>" .. i, with_repo(function() require("harpoon.ui").nav_file(i) end), opts)
end

vim.keymap.set("n", "<leader>nf", with_repo(function() require("harpoon.ui").nav_next() end), opts)
vim.keymap.set("n", "<leader>pf", with_repo(function() require("harpoon.ui").nav_prev() end), opts)


