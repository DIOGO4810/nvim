-- Remote development via SSHFS (same lazy.nvim spec pattern as the other plugins/* files)
return {
  'nosduco/remote-sshfs.nvim',
  dependencies = {
    'nvim-telescope/telescope.nvim',
    'nvim-lua/plenary.nvim',
  },
  opts = {
    connections = {
      -- Only user configs: /etc/ssh/ssh_config adds a bogus "*" wildcard host to the picker
      ssh_configs = {
        vim.fn.expand '$HOME' .. '/.ssh/config',
      },
      sshfs_args = {
        '-o reconnect',
        '-o ConnectTimeout=5',
      },
    },
    mounts = {
      base_dir = vim.fn.expand '$HOME' .. '/.sshfs/',
      unmount_on_exit = true,
    },
    handlers = {
      on_connect = {
        change_dir = true, -- LSP root detection starts at the mount point
      },
      on_disconnect = {
        clean_mount_folders = false, -- avoid permission errors on non-empty mounts
      },
    },
    ui = {
      confirm = {
        -- Selecting the host in the picker IS the confirmation; keeping this
        -- true shows a y/n prompt where any answer but "y" silently aborts.
        connect = false,
        change_dir = false,
      },
    },
    -- Temporary diagnostic logging (log file at :echo stdpath('cache') .. '/remote-sshfs.log').
    -- Disable once the connection works.
    log = {
      enabled = true,
      truncate = true,
      types = {
        all = true,
      },
    },
  },
  config = function(_, opts)
    require('remote-sshfs').setup(opts)

    -- Register the Telescope extension (pcall so startup never breaks if Telescope loads later)
    pcall(require('telescope').load_extension, 'remote-sshfs')

    -- Smart local/remote keymaps: when connected to a remote host, search
    -- the remote over SSH; otherwise fall back to the local Telescope
    -- pickers. This preserves the original <leader>sf / <leader>sg mappings
    -- from lua/plugins/telescope.lua while disconnected.
    local ssh_api = require 'remote-sshfs.api'
    local ssh_connections = require 'remote-sshfs.connections'
    local builtin = require 'telescope.builtin'

    -- Tearing down the old sshfs job (remount) flushes its stdout+stderr, and
    -- the plugin reports each flush as "Connection failed" -- two stale
    -- notifications with their own hit-enter prompts, even though the
    -- disconnect is intentional. Mute just that message inside explicit
    -- remount windows (see :Cdp); everything else passes through untouched.
    local cdp_mute_until = 0
    local orig_notify = vim.notify
    vim.notify = function(msg, level, nopts)
      if
        type(msg) == 'string'
        and msg:find('Connection failed', 1, true)
        and (vim.uv or vim.loop).now() < cdp_mute_until
      then
        return
      end
      return orig_notify(msg, level, nopts)
    end
    vim.keymap.set('n', '<leader>sc', function()
      ssh_api.connect()
    end, { desc = '[S]SH [C]onnect' })
    vim.keymap.set('n', '<leader>sd', function()
      ssh_api.disconnect()
    end, { desc = '[S]SH [D]isconnect' })
    vim.keymap.set('n', '<leader>sf', function()
      if ssh_connections.is_connected() then
        ssh_api.find_files()
      else
        builtin.find_files()
      end
    end, { desc = '[S]earch [F]iles (auto local/remote)' })
    vim.keymap.set('n', '<leader>sg', function()
      if ssh_connections.is_connected() then
        ssh_api.live_grep()
      else
        builtin.live_grep()
      end
    end, { desc = '[S]earch by [G]rep (auto local/remote)' })

    -- :!cmd always runs LOCALLY (sshfs only mirrors files, not execution).
    -- :Remote runs on the connected host instead: `:Remote ls /projects`
    -- runs remotely, plain `:Remote` opens an interactive ssh shell.
    vim.api.nvim_create_user_command('Remote', function(opts)
      if not ssh_connections.is_connected() then
        vim.notify('[remote-sshfs] Not connected to any host', vim.log.levels.WARN)
        return
      end
      local host = ssh_connections.get_current_host()
      local target = (type(host) == 'table' and (host['Name'] or host['HostName'])) or host
      local cmd = 'ssh ' .. vim.fn.shellescape(target)
      if opts.args ~= '' then
        cmd = cmd .. ' ' .. opts.args
      end
      vim.cmd('split | terminal ' .. cmd)
      vim.cmd 'startinsert'
    end, { nargs = '*', desc = 'Run a command on the connected remote host (or open remote shell)' })
    vim.keymap.set('n', '<leader>rt', '<cmd>Remote<CR>', { desc = '[R]emote [T]erminal (ssh)' })

    -- Shared remount helper for :Cdp / :Home: step out of the mount (cwd
    -- inside it makes fusermount fail busy), mute the expected teardown
    -- noise, unmount, then connect the new host over the same mount point.
    local function remount(new_host, fail_label)
      vim.cmd('cd ' .. vim.fn.fnameescape(vim.fn.expand '~'))
      cdp_mute_until = (vim.uv or vim.loop).now() + 4000
      ssh_connections.unmount_host()
      vim.defer_fn(function()
        ssh_connections.connect(new_host)
        vim.defer_fn(function()
          if not ssh_connections.is_connected() then
            vim.notify('[remote-sshfs] Remount into ' .. fail_label .. ' failed; see :messages', vim.log.levels.ERROR)
          else
            pcall(vim.cmd, 'Neotree focus')
          end
        end, 2500)
      end, 1000)
    end

    -- :Cdp mirrors the remote `cdp` project picker: list the project dirs in
    -- /projects on the connected host over ssh, choose one, and remount the
    -- current host straight into it (default connect stays on home; :Cdp
    -- jumps into the project view). cwd follows via change_dir + bind_to_cwd.
    vim.api.nvim_create_user_command('Cdp', function()
      if not ssh_connections.is_connected() then
        vim.notify('[remote-sshfs] Not connected to any host', vim.log.levels.WARN)
        return
      end
      local host = ssh_connections.get_current_host()
      local name = (type(host) == 'table' and (host['Name'] or host['HostName'])) or host
      -- NOTE: no `-printf '%f\n'` here: ssh joins argv without quoting and
      -- the remote shell eats the backslash, so find would print a literal
      -- `n`. `-print` needs no format string; we basename locally instead.
      local out =
        vim.fn.system { 'ssh', name, 'find', '/projects', '-maxdepth', '1', '-mindepth', '1', '-type', 'd', '-print' }
      if vim.v.shell_error ~= 0 then
        vim.notify('[remote-sshfs] Could not list /projects on ' .. name, vim.log.levels.ERROR)
        return
      end
      local projects = {}
      for line in out:gmatch '[^\n]+' do
        local base = line:match '([^/]+)/?$'
        if base and base ~= '' then
          projects[#projects + 1] = base
        end
      end
      if #projects == 0 then
        vim.notify('[remote-sshfs] No projects found in /projects on ' .. name, vim.log.levels.WARN)
        return
      end
      table.sort(projects)
      vim.ui.select(projects, { prompt = 'Projeto:' }, function(choice)
        if not choice then
          return
        end
        local base = (type(host) == 'table' and host or {})
        local new_host = vim.tbl_extend('force', base, { Path = '/projects/' .. choice })
        if not new_host.Name then
          new_host.Name = name
        end
        remount(new_host, '/projects/' .. choice)
      end)
    end, { desc = 'Pick a remote project in /projects (like cdp) and remount into it' })
    vim.keymap.set('n', '<leader>rp', '<cmd>Cdp<CR>', { desc = '[R]emote [P]roject (cdp)' })

    -- :Home does the reverse: remount the current host back to its home
    -- (drop Path so sshfs mounts user@host: with no subpath).
    vim.api.nvim_create_user_command('Home', function()
      if not ssh_connections.is_connected() then
        vim.notify('[remote-sshfs] Not connected to any host', vim.log.levels.WARN)
        return
      end
      local host = ssh_connections.get_current_host()
      local name = (type(host) == 'table' and (host['Name'] or host['HostName'])) or host
      local base = (type(host) == 'table' and host or {})
      local new_host = vim.tbl_extend('force', base, {})
      new_host.Path = nil
      if not new_host.Name then
        new_host.Name = name
      end
      remount(new_host, 'home')
    end, { desc = 'Remount the current host back to home' })
    vim.keymap.set('n', '<leader>rh', '<cmd>Home<CR>', { desc = '[R]emote [H]ome (remount)' })

    -- LSP/permission guard for SSHFS mounts:
    -- Files are seen locally after mounting, so LSPs work transparently and
    -- FindFiles/LiveGrep run remotely over SSH (no local indexing loop).
    -- This only disables swap/backup/undo inside the mount to avoid FUSE
    -- permission/latency issues (global options already disable swap/backup).
    local sshfs_base = vim.fn.expand '$HOME' .. '/.sshfs'
    local guard = vim.api.nvim_create_augroup('RemoteSSHFSGuard', { clear = true })
    vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile' }, {
      group = guard,
      callback = function(args)
        local fname = vim.api.nvim_buf_get_name(args.buf)
        if fname:find(sshfs_base, 1, true) == 1 then
          vim.opt_local.swapfile = false
          vim.opt_local.backup = false
          vim.opt_local.writebackup = false
          vim.opt_local.undofile = false
        end
      end,
      desc = 'Avoid swap/backup/undo permission issues on SSHFS mounts',
    })

    -- Optional: fully detach LSP on remote buffers (uncomment if a server
    -- indexes the whole mount and causes loops/high CPU):
    -- vim.api.nvim_create_autocmd('LspAttach', {
    --   group = guard,
    --   callback = function(args)
    --     local fname = vim.api.nvim_buf_get_name(args.buf)
    --     if fname:find(sshfs_base, 1, true) == 1 then
    --       for _, client in ipairs(vim.lsp.get_clients { bufnr = args.buf }) do
    --         vim.lsp.buf_detach_client(args.buf, client.id)
    --       end
    --     end
    --   end,
    --   desc = 'Detach LSP on SSHFS mounts',
    -- })
  end,
}
