-- Neovim 本体の実験的なメッセージ / コマンドライン UI（noice.nvim の代替）
local ok, ui2 = pcall(require, "vim._core.ui2")
if not ok then
  return
end

ui2.enable({
  enable = true,
  msg = {
    -- 通常のメッセージは cmdline 領域、進捗は msg ウィンドウへ
    targets = { default = "cmd", progress = "msg" },
  },
})

-- LSP の $/progress を Neovim 標準の progress メッセージとして表示する
-- （本体は LSP の進捗を自動では echo しないため。noice の lsp.progress の代替）
local ids = {} ---@type table<string, integer>

vim.api.nvim_create_autocmd("LspProgress", {
  group = vim.api.nvim_create_augroup("config.ui2.lsp_progress", { clear = true }),
  callback = function(ev)
    local value = ev.data.params.value
    if type(value) ~= "table" then
      return
    end
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    local key = ev.data.client_id .. ":" .. tostring(ev.data.params.token)
    local done = value.kind == "end"

    local opts = {
      kind = "progress",
      source = client and client.name or "lsp",
      title = value.title,
      status = done and "success" or "running",
      percent = done and 100 or value.percentage,
      id = ids[key],
    }
    local text = value.message or (done and "done" or value.title or "")
    ids[key] = vim.api.nvim_echo({ { text } }, false, opts)
    if done then
      ids[key] = nil
    end
  end,
})
