-- WSL のクリップボード連携。Emacs の my/clipboard-setup (lisp/my-os.el) と
-- 同じ方針で設定する:
--   * WSLg の Wayland⇔Windows クリップボード中継（wl-copy 等が通る経路）は
--     途中で止まることがあるため経由しない。
--   * Windows 標準コマンドで直接読み書きする（win32yank 等は使わない）。
--       コピー   : clip.exe へ UTF-16LE (BOM 付き) で渡す
--       ペースト : powershell.exe の Get-Clipboard で取得し、BOM/CR を除去
--   * コマンドが無い環境（macOS 等）では何も設定せず、Neovim の標準的な
--     プロバイダ自動検出（pbcopy など）に委ねる。
--
-- ペーストが遅い問題の対策:
-- powershell.exe の起動に毎回 ~265ms かかる。さらに clip.exe のコピージョブは
-- 書き込み直後に終了するため provider の owner キャッシュ（xclip が selection を
-- 保持し続ける前提の仕組み）は空振りし、自分の yank のペーストでも毎回
-- powershell が起動していた。そこで paste をファンクション（Funcref）にし、
-- クリップボード内容を自前でキャッシュして遅延を隠す:
--   * FocusGained（他のアプリから戻った直後）に非同期プリフェッチ
--   * ペースト時にキャッシュが新しければ即座に返す（~1ms）
--   * TextYankPost で自分の yank 内容もキャッシュし、yank→p も即座に効かせる
--   * キャッシュは 5 秒で失効し、そのときだけ同期読み取り（~265ms）に落ちる。
--     注意: キャッシュ保持中に nvim 外でクリップボードが書き換わった場合は
--     最大 5 秒の旧内容を返しうる（FocusGained で必ず最新化しているため、
--     通常はアプリ間の移動時に解消される）。

local M = {}

local function is_wsl()
  if vim.env.WSL_DISTRO_NAME and vim.env.WSL_DISTRO_NAME ~= "" then
    return true
  end
  local uname = (vim.uv or vim.loop).os_uname() or {}
  local release = uname.release or ""
  return release:lower():find("microsoft", 1, true) ~= nil
end

-- Emacs の my/resolve-command に相当: コマンド名、次に候補パスを順に探す
local function resolve(command, ...)
  if vim.fn.executable(command) == 1 then
    return command
  end
  for _, path in ipairs({ ... }) do
    if vim.fn.executable(path) == 1 then
      return path
    end
  end
  return nil
end

if is_wsl() then
  local clip = resolve("clip.exe", "/mnt/c/Windows/System32/clip.exe")
  local ps = resolve(
    "powershell.exe",
    "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
  )

  if clip and ps then
    local copy = {
      "sh",
      "-c",
      "(printf '\\xff\\xfe'; iconv -f UTF-8 -t UTF-16LE) | " .. clip,
    }

    local paste_cmd = {
      ps,
      "-NoProfile",
      "-NonInteractive",
      "-Command",
      "[Console]::OutputEncoding=[Text.Encoding]::UTF8;$c=Get-Clipboard -Raw;"
        .. 'if($c){if([int]$c[0] -eq 65279){$c=$c.Substring(1)};'
        .. '$c=$c -replace "`r`n","`n";[Console]::Out.Write($c)}',
    }

    -- --- ペーストのキャッシュ層 ---
    local cache = nil -- { lines = {...}, time = ms, seq = n } 形式
    local seq = 0

    local function now_ms()
      return (vim.uv or vim.loop).hrtime() / 1e6
    end

    local function store_cache(lines)
      seq = seq + 1
      cache = { lines = lines, time = now_ms(), seq = seq }
    end

    -- 同期読み取り（キャッシュ無し時のみ。powershell.exe 起動で ~265ms）
    local function sync_read()
      local out = vim.fn.systemlist(paste_cmd)
      if vim.v.shell_error ~= 0 then
        return nil
      end
      return out
    end

    -- provider が paste で呼ぶファンクション。返り値は provider の
    -- try_cmd (systemlist) と同じ形: 行のリスト、失敗時は 0
    local function paste_fn()
      local t = now_ms()
      if cache and t - cache.time < 5000 then
        cache.time = t -- 連続ペースト中は延命して遅延を出さない
        return cache.lines
      end
      local ok, lines = pcall(sync_read)
      if ok and lines then
        store_cache(lines)
        return lines
      end
      return 0
    end

    -- 非同期プリフェッチ（FocusGained 時と起動直後）。
    -- powershell.exe は起動完了後に初めて Get-Clipboard を実行するため、読み取り
    -- 結果の反映が遅延する。この遅延中に yank / ペーストが走ると古い内容で
    -- 新しいキャッシュを上書きしてしまうので、書き込みに seq を付け、
    -- プリフェッチ開始後に別の書き込みが先行していたら結果を破棄する。
    local prefetching = false
    local function prefetch()
      if prefetching then
        return
      end
      prefetching = true
      local myseq = seq -- 開始時点の序列。先行する新しい書き込みを検知する
      local committed = false

      local function commit(lines)
        if committed or seq ~= myseq then
          return -- 新しい書き込み（yank / ペースト）が先行していたら破棄
        end
        committed = true
        store_cache(lines)
      end

      local job = vim.fn.jobstart(paste_cmd, {
        stdout_buffered = true,
        detach = true,
        on_stdout = function(_, data)
          if type(data) == "table" then
            -- stdout_buffered で一度に届く。末尾の空要素は systemlist の
            -- 返り値（末尾改行を落とす）と揃える
            if data[#data] == "" then
              data[#data] = nil
            end
            commit(data)
          end
        end,
        on_exit = function()
          if not committed then
            commit({}) -- クリップボードが空 (出力なし) の場合
          end
          prefetching = false
        end,
      })
      if not (type(job) == "number" and job > 0) then
        prefetching = false
      end
    end

    -- 自分の yank もキャッシュする: yank→p が即座に効くように
    -- （clip.exe のコピージョブは即終了するため provider の owner キャッシュ
    --  が空振りする。regtype 付きの yank 内容は provider 側の照合
    --  (provider/clipboard.vim の get) で regtype ごと返される）
    local function cache_yank()
      local ev = vim.v.event
      if not ev.regcontents then
        return
      end
      local regname = ev.regname or ""
      local unnamed_syncs = vim.o.clipboard:find("unnamed", 1, true) ~= nil
      local affects_clipboard = (unnamed_syncs and (regname == "" or regname == '"'))
        or regname == "+"
        or regname == "*"
      if affects_clipboard then
        local lines = vim.deepcopy(ev.regcontents)
        local rt = ev.regtype or ""
        -- 行単位 (V) の yank では v:event.regcontents が末尾改行マーカー '' を
        -- 含まないが、provider の set に渡る行リストは含む。regtype 保持のため
        -- の照合（provider/clipboard.vim の get）に合わせて足す。
        if rt:sub(1, 1) == "V" then
          lines[#lines + 1] = ""
        end
        store_cache(lines)
      end
    end

    vim.g.clipboard = {
      name = "WSLClipboard",
      copy = { ["+"] = copy, ["*"] = copy },
      paste = { ["+"] = paste_fn, ["*"] = paste_fn },
      cache_enabled = true,
    }

    local aug = vim.api.nvim_create_augroup("WSLClipboard", { clear = true })
    vim.api.nvim_create_autocmd("FocusGained", { group = aug, callback = prefetch })
    vim.api.nvim_create_autocmd("TextYankPost", { group = aug, callback = cache_yank })
    vim.defer_fn(prefetch, 50) -- 起動直後の最初のペースト向け

    M.prefetch = prefetch
    M._reset = function()
      cache = nil
    end
    M._cache = function()
      return cache
    end
  end
end

return M
