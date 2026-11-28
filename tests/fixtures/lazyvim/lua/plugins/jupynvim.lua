-- jupynvim as a user of lazy.nvim has it: the plugin loaded at start, setup
-- called with no options. dir is the checkout under test.
return {
  {
    name = "jupynvim",
    dir = vim.env.JNV_REPO,
    lazy = false,
    priority = 60,
    config = function()
      require("jupynvim").setup({})
    end,
  },
}
