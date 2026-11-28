-- Nothing installs while a test runs: no treesitter parser, no mason tool, no
-- language server through mason. The parsers come from JNV_TS_SITE_DIR, the
-- servers the bootstrap put in mason's directory are started by lspconfig
-- itself. Each list is cleared in a function because LazyVim merges these
-- lists (opts_extend), and a plain table would only add to them. The builds of
-- treesitter (:TSUpdate, which would fetch a tree-sitter CLI) and mason
-- (:MasonUpdate, which fetches the registry) are off, and so is mason's own
-- refresh of the registry at startup: the bootstrap installs what the test needs
-- by name, after one :MasonUpdate. (Two registry updates at once, mason's
-- refresh at startup and a blocking one from a command or a build, can wait for
-- each other for good: nothing runs and the process never ends.)
return {
  {
    "nvim-treesitter/nvim-treesitter",
    build = false,
    opts = function(_, opts)
      opts.ensure_installed = {}
      -- LazyVim's treesitter features follow the parsers of install_dir
      local site = vim.env.JNV_TS_SITE_DIR
      if site and site ~= "" then
        opts.install_dir = site
      end
    end,
  },
  {
    "mason-org/mason.nvim",
    build = false,
    opts = function(_, opts)
      opts.ensure_installed = {}
      -- mason downloads its registry again once a day, at startup, unless told
      -- not to; the bootstrap updates it once with :MasonUpdate
      opts.registry_cache = vim.tbl_deep_extend("force", opts.registry_cache or {}, { refresh = false })
    end,
  },
  {
    "mason-org/mason-lspconfig.nvim",
    opts = function(_, opts)
      opts.ensure_installed = {}
    end,
  },
  {
    "neovim/nvim-lspconfig",
    opts = function(_, opts)
      for name, cfg in pairs(opts.servers or {}) do
        if name ~= "*" and cfg ~= false then
          if cfg == true then
            cfg = {}
          end
          cfg.mason = false
          opts.servers[name] = cfg
        end
      end
    end,
  },
}
