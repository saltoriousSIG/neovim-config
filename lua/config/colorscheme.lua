-- "rice" is linked in by the dotfiles theme (colors/rice.lua); elsewhere use catppuccin
local colorscheme = #vim.api.nvim_get_runtime_file("colors/rice.lua", false) > 0 and "rice" or "catppuccin"

local status_ok, _ = pcall(vim.cmd,"colorscheme " .. colorscheme)

if not status_ok then
  vim.notify("colorscheme " .. colorscheme ..  "is not found")
  return
end

vim.cmd "hi Normal guibg=none ctermbg=NONE" 
