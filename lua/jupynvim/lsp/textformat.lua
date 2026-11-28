-- A text-mode language server's formatting of a notebook (F24, D28).
--
-- A server that holds the notebook as one code view (lsp/codeview.lua) shows every row that is not source of a
-- code cell as a blank row. A formatter's result computed on that text (black's, styler's) changes the blank rows
-- between the cells, and a line diff of the two views can only guess which blank row was which cell's: a guess
-- wrote code twice, or moved it into the next cell. So the server is not asked about the notebook. It is asked
-- about a format document of its own, <the URI the server holds for the notebook>.jnvfmt-<n><extension>, that
-- holds the marked view (lsp/savehooks.lua, HK.view): the editable code rows as they are, and in place of every
-- other row a comment of the language that names its row. The document is opened right before the request and
-- closed after its answer, its error or its cancel (the R language server cancels a request of a document it
-- closes, so the close never goes before the answer or the cancel). The server's answer is applied to the marked
-- rows on a scratch buffer, and the rows it made go back to the cells through HK.result_edits: every mark is
-- there, in order, each alone on its row, or nothing is applied (one WARN). What the server publishes about the
-- format document never reaches Neovim (lsp/bridge.lua drops it).
--
--   TF.request(client, jnv, orig, b, st, method, params, handler, bufnr) -> ok, id
--       asked by the bridge for textDocument/formatting, rangeFormatting and rangesFormatting of a text-mode
--       notebook; answers nil when it does not take the request (the bridge goes on as before)
--   TF.cancelled(client, id)   a request of ours was cancelled: its format document is closed
--   TF.uri_for, TF.is_doc      the name of a format document, and whether a URI is one

local M = {}

local api = vim.api

local Log = require("jupynvim.log")
local CV = require("jupynvim.lsp.codeview")
local ED = require("jupynvim.lsp.edits")
local HK = require("jupynvim.lsp.savehooks")

local LEVELS = vim.log.levels

M.FORMAT = {
  ["textDocument/formatting"] = true,
  ["textDocument/rangeFormatting"] = true,
  ["textDocument/rangesFormatting"] = true,
}

-- whether `uri` names a format document
function M.is_doc(uri)
  return type(uri) == "string" and uri:find("%.jnvfmt%-%d+%.%w+$") ~= nil
end

-- the name of format document `n` of a notebook the server holds as `server_uri`, a file of extension `ext`
function M.uri_for(server_uri, ext, n)
  ext = ext or ""
  if ext ~= "" and server_uri:sub(-#ext) == ext then server_uri = server_uri:sub(1, -#ext - 1) end
  return server_uri .. ".jnvfmt-" .. n .. ext
end

-- a new name for every request
local seq = 0
-- client id -> { [request id] = the function that ends the request when it is cancelled }
local pending = {}

local function warn(msg)
  Log.warn("textformat: " .. msg)
  vim.schedule(function() vim.notify(msg, LEVELS.WARN) end)
end

-- the position `p` of Neovim's request, a row of the notebook, as a row of the format document: the marked view has a
-- row more after a comment row that ends a code cell (v.vrow), a position on a mark row is its start or, for the end of
-- a range, its end, and one past the last row is the end of the last row
local function position(client, v, marks, p, is_end)
  if type(p) ~= "table" or type(p.line) ~= "number" or type(p.character) ~= "number" then return p end
  local r = p.line + 1
  if r > v.n then
    local last = #v.rows
    local text = v.rows[last] or ""
    local ok, n = pcall(vim.str_utfindex, text, client.offset_encoding or "utf-16")
    return { line = math.max(last - 1, 0), character = ok and n or #text }
  end
  local vr = v.vrow[r]
  if not vr then return p end
  if marks[r] or v.pad[r] then
    return { line = vr - 1, character = is_end and #v.rows[vr] or 0 }
  end
  if vr ~= r then return { line = vr - 1, character = p.character } end
  return p
end

-- Ask `client` (bridge state `jnv`; `orig`: its own request function) for `method` about notebook buffer `b` (bridge
-- state `st`, a text-mode one) through a format document. `handler` is what the bridge gives the request's answer.
function M.request(client, jnv, orig, b, st, method, params, handler, bufnr)
  local v = HK.view(b)
  if not v then return nil end
  local key0 = CV.code_key(v.lay)
  local tick0 = api.nvim_buf_get_changedtick(b)
  seq = seq + 1
  local ext = require("jupynvim.lsp.bridge")._document_ext(client) or HK.extension(b)
  local uri = M.uri_for(st.server_uri or st.uri, ext, seq)
  local lang = client.get_language_id and client.get_language_id(b, vim.bo[b].filetype) or vim.bo[b].filetype
  local sent = jnv.send(client, "textDocument/didOpen", {
    textDocument = { uri = uri, languageId = lang, version = 0, text = table.concat(v.rows, "\n") .. "\n" },
  })
  if sent == false then return nil end

  -- the request is about the format document, with Neovim's options; a range names rows of the notebook, which are
  -- rows of the marked view
  local p2 = vim.deepcopy(params)
  p2.textDocument = { uri = uri }
  local marks = {}
  for _, r in ipairs(v.marks) do marks[r] = true end
  local function ranged(rg)
    if type(rg) ~= "table" then return rg end
    local out = vim.deepcopy(rg)
    out.start = position(client, v, marks, rg.start, false)
    out["end"] = position(client, v, marks, rg["end"], true)
    return out
  end
  if type(p2.range) == "table" then p2.range = ranged(p2.range) end
  if type(p2.ranges) == "table" then
    for i, rg in ipairs(p2.ranges) do p2.ranges[i] = ranged(rg) end
  end

  local done, cancelled = false, false
  local rid
  local function finish()
    if done then return end
    done = true
    if rid ~= nil and pending[client.id] then pending[client.id][rid] = nil end
    jnv.send(client, "textDocument/didClose", { textDocument = { uri = uri } })
  end

  local function h2(err, result, ctx, cfg)
    finish()
    local inner = handler or client.handlers[method] or vim.lsp.handlers[method]
    if not inner then return end
    local ctx2 = vim.tbl_extend("force", type(ctx) == "table" and ctx or {}, {
      method = method, client_id = client.id, bufnr = b, params = params, version = vim.lsp.util.buf_versions[b],
    })
    -- (an answer that comes after a cancel, or for a notebook that is gone, is applied to nothing)
    if cancelled or not api.nvim_buf_is_valid(b) or not require("jupynvim.notebook").get(b) then
      return inner(err, nil, ctx2, cfg)
    end
    if err or type(result) ~= "table" or next(result) == nil then return inner(err, result, ctx2, cfg) end
    local ok, rows1 = pcall(ED.applied_to, v.rows, result, client.offset_encoding, vim.lsp.util.apply_text_edits)
    if not ok then
      Log.error("textformat: the answer of " .. tostring(client.name) .. " could not be applied to the format document: " .. tostring(rows1))
      warn(("jupynvim: the formatting of %s could not be read; it was not applied"):format(client.name))
      return inner(nil, nil, ctx2, cfg)
    end
    local now
    if api.nvim_buf_get_changedtick(b) ~= tick0 then
      -- (the plugin's own drawing moves rows; a change of the code is a change of the program the server formatted)
      now = CV.layout(b)
      if not now or CV.code_key(now) ~= key0 then
        warn(HK.changed_message(client.name))
        return inner(nil, nil, ctx2, cfg)
      end
    end
    local edits, why = HK.result_edits(b, v, rows1, now)
    if not edits then
      warn(why == "changed" and HK.changed_message(client.name) or HK.apart_message(client.name))
      return inner(nil, nil, ctx2, cfg)
    end
    return inner(nil, #edits > 0 and edits or nil, ctx2, cfg)
  end

  local ok, id = orig(client, method, p2, h2, bufnr)
  if not ok then
    finish()
    return ok, id
  end
  rid = id
  if id ~= nil and not done then
    pending[client.id] = pending[client.id] or {}
    pending[client.id][id] = function()
      cancelled = true
      finish()
    end
  end
  return ok, id
end

-- request `id` of `client` was cancelled (and the cancel sent): the format document of it is closed now
function M.cancelled(client, id)
  local per = pending[client.id]
  local fin = per and per[id]
  if fin then
    per[id] = nil
    fin()
  end
end

return M
